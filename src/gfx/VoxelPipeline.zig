//! Voxel pipelines: chunk meshes of packed quads (`mesher.Quad`), depth tested (reverse-Z),
//! lit by a per-frame scene uniform buffer. The solid pass writes depth and alpha-tests
//! cutout texels; the translucent pass blends over it without writing depth. Its descriptor
//! sets also hold the block textures (binding 1) and the player skins (binding 2), which
//! the sky pipeline shares, and for voxel.vert the mesh arena's quads (binding 3) and each
//! block's colors and texture layers (binding 4, `mesher.materials`).
//!
//! Chunk draws are queued per frame: each one's origin goes into a per-instance vertex
//! buffer (vertex binding 0, picked by the draw's firstInstance) and its draw command into
//! an indirect buffer, so `drawBatch` records a whole batch as one multi-draw indirect.
//! Between queueing and drawing, CullPipeline can zero the instance counts of the draws
//! that can't be seen.

const std = @import("std");

const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;
const VkMemory = @import("dvui_vulkan_renderer").VkMemory;
const Buffer = @import("Buffer.zig");
const MeshArena = @import("MeshArena.zig");
const Texture = @import("Texture.zig");
const Assets = @import("../Assets.zig");
const math = @import("../math.zig");
const mesher = @import("../world.zig").mesher;
const BlockId = @import("../world.zig").BlockId;

const VoxelPipeline = @This();

/// std140 layout of `Scene` in voxel.vert/frag. Colors are linear.
pub const Scene = extern struct {
    /// camera-relative: the view has no translation
    view_proj: math.Mat4,
    /// xyz: direction towards the sun
    sun_dir: [4]f32,
    /// rgb: sun color * intensity
    sun_color: [4]f32,
    /// rgb: ambient light from above
    sky_color: [4]f32,
    /// rgb: ambient light from below
    ground_color: [4]f32,
    /// rgb: fog color
    fog_color: [4]f32,
    /// x: fog start, y: fog end (0 = no fog), z: ao strength, w: 1 = fog towards the sky gradient
    params: [4]f32,
    /// rgb: block light color * intensity, w: brightness of the sky (daylight)
    light: [4]f32,
    /// x: steps the light is drawn in for cel shading (0 = smooth); see voxel.frag.
    /// y: blocks a spanning tile covers (texture_pack.Style.span); see voxel.vert
    toon: [4]f32,
    /// texture_pack.Style.spanning: which layers span `toon.y` blocks
    spanning: [8]u32,
    /// `Cutaway.Uniforms`: what the third-person camera sees through
    cut_axis: [4]f32 = @splat(0),
    cut_from: [4]f32 = @splat(0),
    cut_floor: [4]f32 = @splat(0),
    /// the blocks that are solid through and through
    filled: [8]u32 = filled_blocks,
};

const filled_blocks = blk: {
    @setEvalBranchQuota(10_000);
    var bits: [8]u32 = @splat(0);
    for (0..256) |i| {
        const id: BlockId = @fromBackingInt(@intCast(i));
        if (id.isOpaque()) bits[i / 32] |= 1 << (i % 32);
    }
    break :blk bits;
};

/// One per queued chunk draw: `in_origin` of voxel.vert, and `Draw` in cull.comp
pub const Draw = extern struct {
    /// xyz: mesh origin relative to the camera (the minimum of its box), w: size of a
    /// mesh unit in blocks
    origin: [4]f32,
    /// xyz: size of the mesh's box, for culling
    size: [4]f32,
};

/// Consecutive queued draws, from `endBatch`.
pub const Batch = struct {
    first: u32,
    count: u32,
};

pub const max_frames = 4;

/// Chunk draws one frame can queue; more are dropped. The largest render distance with
/// distant terrain stays well below this.
pub const max_draws = 64 * 1024;

pub const Pass = enum(u32) { solid, translucent };

device: vk.DeviceProxy,
set_layout: vk.DescriptorSetLayout,
descriptor_pool: vk.DescriptorPool,
layout: vk.PipelineLayout,
pipelines: std.EnumArray(Pass, vk.Pipeline),
scene_buffers: [max_frames]Buffer = undefined,
/// `Draw` per queued draw
draw_buffers: [max_frames]Buffer = undefined,
/// `vk.DrawIndexedIndirectCommand` per queued draw
indirect_buffers: [max_frames]Buffer = undefined,
descriptor_sets: [max_frames]vk.DescriptorSet = undefined,
/// the mesh arena's buffer each frame's descriptor set points at (binding 3)
mesh_buffers: [max_frames]vk.Buffer = @splat(.null),
/// `mesher.materials` (binding 4)
materials: Buffer,
frame_count: usize,
multi_draw_indirect: bool,
/// the frame whose buffers `queue` writes to, set by `begin`
frame: usize = 0,
/// draws queued this frame
queued: u32 = 0,
/// the first draw of the batch being queued
batch_start: u32 = 0,

pub fn init(
    device: vk.DeviceProxy,
    memory: VkMemory,
    assets: *const Assets,
    blocks: *const Texture,
    skins: *const Texture,
    color_format: vk.Format,
    depth_format: vk.Format,
    frame_count: usize,
    multi_draw_indirect: bool,
) !VoxelPipeline {
    std.debug.assert(frame_count <= max_frames);

    const set_layout = try device.createDescriptorSetLayout(&.{
        .binding_count = 5,
        .p_bindings = &.{
            .{
                .binding = 0,
                .descriptor_type = .uniform_buffer,
                .descriptor_count = 1,
                .stage_flags = .{ .vertex = true, .fragment = true },
            },
            .{
                .binding = 1,
                .descriptor_type = .combined_image_sampler,
                .descriptor_count = 1,
                .stage_flags = .{ .fragment = true },
            },
            .{
                .binding = 2,
                .descriptor_type = .combined_image_sampler,
                .descriptor_count = 1,
                .stage_flags = .{ .fragment = true },
            },
            .{
                .binding = 3,
                .descriptor_type = .storage_buffer,
                .descriptor_count = 1,
                .stage_flags = .{ .vertex = true },
            },
            .{
                .binding = 4,
                .descriptor_type = .storage_buffer,
                .descriptor_count = 1,
                .stage_flags = .{ .vertex = true },
            },
        },
    }, null);
    errdefer device.destroyDescriptorSetLayout(set_layout, null);

    const layout = try device.createPipelineLayout(&.{
        .set_layout_count = 1,
        .p_set_layouts = &.{set_layout},
    }, null);
    errdefer device.destroyPipelineLayout(layout, null);

    const solid = try createPipeline(device, assets, layout, color_format, depth_format, .solid);
    errdefer device.destroyPipeline(solid, null);
    const translucent = try createPipeline(
        device,
        assets,
        layout,
        color_format,
        depth_format,
        .translucent,
    );
    errdefer device.destroyPipeline(translucent, null);

    const descriptor_pool = try device.createDescriptorPool(&.{
        .max_sets = @intCast(frame_count),
        .pool_size_count = 3,
        .p_pool_sizes = &.{
            .{ .type = .uniform_buffer, .descriptor_count = @intCast(frame_count) },
            .{ .type = .combined_image_sampler, .descriptor_count = @intCast(frame_count * 2) },
            .{ .type = .storage_buffer, .descriptor_count = @intCast(frame_count * 2) },
        },
    }, null);
    errdefer device.destroyDescriptorPool(descriptor_pool, null);

    var materials = try Buffer.init(
        device,
        memory,
        @sizeOf(@TypeOf(mesher.materials)),
        .{ .storage_buffer = true },
        .host_visible,
    );
    errdefer materials.deinit();
    materials.slice(@TypeOf(mesher.materials))[0] = mesher.materials;

    var self: VoxelPipeline = .{
        .device = device,
        .set_layout = set_layout,
        .descriptor_pool = descriptor_pool,
        .layout = layout,
        .pipelines = .init(.{ .solid = solid, .translucent = translucent }),
        .materials = materials,
        .frame_count = frame_count,
        .multi_draw_indirect = multi_draw_indirect,
    };

    var created: usize = 0;
    errdefer for (0..created) |i| self.deinitFrameBuffers(i);
    for (0..frame_count) |i| {
        self.scene_buffers[i] = try Buffer.init(
            device,
            memory,
            @sizeOf(Scene),
            .{ .uniform_buffer = true },
            .host_visible,
        );
        errdefer self.scene_buffers[i].deinit();
        self.draw_buffers[i] = try Buffer.init(
            device,
            memory,
            max_draws * @sizeOf(Draw),
            .{ .vertex_buffer = true, .storage_buffer = true },
            .host_visible,
        );
        errdefer self.draw_buffers[i].deinit();
        self.indirect_buffers[i] = try Buffer.init(
            device,
            memory,
            max_draws * @sizeOf(vk.DrawIndexedIndirectCommand),
            .{ .indirect_buffer = true, .storage_buffer = true },
            .host_visible,
        );
        created += 1;

        try device.allocateDescriptorSets(&.{
            .descriptor_pool = descriptor_pool,
            .descriptor_set_count = 1,
            .p_set_layouts = &.{set_layout},
        }, @ptrCast(&self.descriptor_sets[i]));

        device.updateDescriptorSets(&.{
            .{
                .dst_set = self.descriptor_sets[i],
                .dst_binding = 0,
                .dst_array_element = 0,
                .descriptor_count = 1,
                .descriptor_type = .uniform_buffer,
                .p_image_info = &.{},
                .p_buffer_info = &.{.{
                    .buffer = self.scene_buffers[i].handle,
                    .offset = 0,
                    .range = @sizeOf(Scene),
                }},
                .p_texel_buffer_view = &.{},
            },
            storageWrite(self.descriptor_sets[i], 4, &.{
                .buffer = materials.handle,
                .offset = 0,
                .range = vk.WHOLE_SIZE,
            }),
        }, &.{});
    }
    self.setTextures(blocks, skins);

    return self;
}

/// Points every frame's descriptor set at `blocks` (binding 1) and the player `skins`
/// (binding 2). No frame using the sets may be in flight.
pub fn setTextures(
    self: *VoxelPipeline,
    blocks: *const Texture,
    skins: *const Texture,
) void {
    const blocks_info = imageInfo(blocks);
    const skins_info = imageInfo(skins);
    for (self.descriptor_sets[0..self.frame_count]) |set| {
        self.device.updateDescriptorSets(&.{
            textureWrite(set, 1, &blocks_info),
            textureWrite(set, 2, &skins_info),
        }, &.{});
    }
}

fn imageInfo(texture: *const Texture) vk.DescriptorImageInfo {
    return .{
        .sampler = texture.sampler,
        .image_view = texture.view,
        .image_layout = .shader_read_only_optimal,
    };
}

fn storageWrite(
    set: vk.DescriptorSet,
    binding: u32,
    info: *const vk.DescriptorBufferInfo,
) vk.WriteDescriptorSet {
    return .{
        .dst_set = set,
        .dst_binding = binding,
        .dst_array_element = 0,
        .descriptor_count = 1,
        .descriptor_type = .storage_buffer,
        .p_image_info = &.{},
        .p_buffer_info = info[0..1],
        .p_texel_buffer_view = &.{},
    };
}

fn textureWrite(
    set: vk.DescriptorSet,
    binding: u32,
    info: *const vk.DescriptorImageInfo,
) vk.WriteDescriptorSet {
    return .{
        .dst_set = set,
        .dst_binding = binding,
        .dst_array_element = 0,
        .descriptor_count = 1,
        .descriptor_type = .combined_image_sampler,
        .p_image_info = info[0..1],
        .p_buffer_info = &.{},
        .p_texel_buffer_view = &.{},
    };
}

/// Hot reload: rebuilds both passes' pipelines from the shaders now in `assets`,
/// keeping the old ones if that fails. The GPU must be idle.
pub fn reloadShaders(
    self: *VoxelPipeline,
    assets: *const Assets,
    color_format: vk.Format,
    depth_format: vk.Format,
) !void {
    const device = self.device;
    const solid = try createPipeline(device, assets, self.layout, color_format, depth_format, .solid);
    errdefer device.destroyPipeline(solid, null);
    const translucent = try createPipeline(
        device,
        assets,
        self.layout,
        color_format,
        depth_format,
        .translucent,
    );
    for (self.pipelines.values) |pipeline| device.destroyPipeline(pipeline, null);
    self.pipelines = .init(.{ .solid = solid, .translucent = translucent });
}

fn deinitFrameBuffers(self: *VoxelPipeline, frame: usize) void {
    self.scene_buffers[frame].deinit();
    self.draw_buffers[frame].deinit();
    self.indirect_buffers[frame].deinit();
}

pub fn deinit(self: *VoxelPipeline) void {
    for (0..self.frame_count) |i| self.deinitFrameBuffers(i);
    self.materials.deinit();
    self.device.destroyDescriptorPool(self.descriptor_pool, null);
    for (self.pipelines.values) |pipeline| self.device.destroyPipeline(pipeline, null);
    self.device.destroyPipelineLayout(self.layout, null);
    self.device.destroyDescriptorSetLayout(self.set_layout, null);
}

/// Writes the scene uniforms for `frame` (whose previous use must have completed).
pub fn setScene(self: *VoxelPipeline, frame: usize, scene: Scene) void {
    self.scene_buffers[frame].slice(Scene)[0] = scene;
}

/// Starts `frame`'s draw queue (whose previous use must have completed), drawing from
/// `arena`'s buffer: the one it has now, which `grow` may have replaced since that
/// frame's last use.
pub fn begin(self: *VoxelPipeline, frame: usize, arena: *const MeshArena) void {
    const quads = arena.gpu.?.quads.handle;
    if (self.mesh_buffers[frame] != quads) {
        self.device.updateDescriptorSets(&.{storageWrite(self.descriptor_sets[frame], 3, &.{
            .buffer = quads,
            .offset = 0,
            .range = vk.WHOLE_SIZE,
        })}, &.{});
        self.mesh_buffers[frame] = quads;
    }
    self.frame = frame;
    self.queued = 0;
    self.batch_start = 0;
}

/// Binds everything shared by the chunk draws of `pass`. Expects to be inside a rendering
/// scope. With `insides`, faces are drawn from behind too: the inside of rock that is cut
/// open (`Cutaway`).
pub fn bind(
    self: *const VoxelPipeline,
    cmd: vk.CommandBuffer,
    frame: usize,
    extent: vk.Extent2D,
    arena: *const MeshArena,
    pass: Pass,
    insides: bool,
) void {
    const device = self.device;
    device.cmdBindPipeline(cmd, .graphics, self.pipelines.get(pass));
    device.cmdSetViewport(cmd, 0, &.{.{
        .x = 0,
        .y = 0,
        .width = @floatFromInt(extent.width),
        .height = @floatFromInt(extent.height),
        .min_depth = 0,
        .max_depth = 1,
    }});
    device.cmdSetScissor(cmd, 0, &.{.{ .offset = .{ .x = 0, .y = 0 }, .extent = extent }});
    // water surfaces are seen from below too
    device.cmdSetCullMode(cmd, .{ .back = pass == .solid and !insides });
    device.cmdBindDescriptorSets(
        cmd,
        .graphics,
        self.layout,
        0,
        &.{self.descriptor_sets[frame]},
        &.{},
    );
    device.cmdBindVertexBuffers(
        cmd,
        0,
        &.{self.draw_buffers[frame].handle},
        &.{0},
    );
    device.cmdBindIndexBuffer(cmd, arena.gpu.?.indices.handle, 0, .uint32);
}

/// Queues a draw of the mesh at `range` into the current batch. `origin` and `size`
/// are its box, `scale` the size of a mesh unit in blocks: 1 for chunks, larger for
/// distant terrain tiles. Returns false (and draws nothing) when the frame's queue is full.
pub fn queue(
    self: *VoxelPipeline,
    origin: math.Vec3,
    size: math.Vec3,
    range: MeshArena.Range,
    scale: f32,
) bool {
    if (self.queued == max_draws) return false;
    const i = self.queued;
    self.draw_buffers[self.frame].slice(Draw)[i] = .{
        .origin = .{ origin[0], origin[1], origin[2], scale },
        .size = .{ size[0], size[1], size[2], 0 },
    };
    self.indirect_buffers[self.frame].slice(vk.DrawIndexedIndirectCommand)[i] = .{
        .index_count = range.count * 6,
        .instance_count = 1,
        .first_index = 0,
        // so voxel.vert's gl_VertexIndex / 4 is the quad in the arena
        .vertex_offset = @intCast(range.first * 4),
        .first_instance = i,
    };
    self.queued += 1;
    return true;
}

/// Ends the batch being queued, and starts the next.
pub fn endBatch(self: *VoxelPipeline) Batch {
    const batch: Batch = .{ .first = self.batch_start, .count = self.queued - self.batch_start };
    self.batch_start = self.queued;
    return batch;
}

/// Records `batch`'s draws, in order, with the pipeline bound by the last `bind`.
pub fn drawBatch(self: *const VoxelPipeline, cmd: vk.CommandBuffer, batch: Batch) void {
    const first = batch.first;
    const count = batch.count;
    if (count == 0) return;
    if (self.multi_draw_indirect) {
        self.device.cmdDrawIndexedIndirect(
            cmd,
            self.indirect_buffers[self.frame].handle,
            @as(vk.DeviceSize, first) * @sizeOf(vk.DrawIndexedIndirectCommand),
            count,
            @sizeOf(vk.DrawIndexedIndirectCommand),
        );
    } else {
        // firstInstance in direct draws needs no feature (and nothing culled on the GPU)
        const commands = self.indirect_buffers[self.frame].slice(vk.DrawIndexedIndirectCommand);
        for (commands[first..][0..count]) |c| self.device.cmdDrawIndexed(
            cmd,
            c.index_count,
            1,
            0,
            c.vertex_offset,
            c.first_instance,
        );
    }
}

fn createPipeline(
    device: vk.DeviceProxy,
    assets: *const Assets,
    layout: vk.PipelineLayout,
    color_format: vk.Format,
    depth_format: vk.Format,
    pass: Pass,
) !vk.Pipeline {
    const translucent = pass == .translucent;
    const vertex_module = try loadShaderModule(device, assets, "voxel.vert");
    defer device.destroyShaderModule(vertex_module, null);
    const fragment_module = try loadShaderModule(device, assets, "voxel.frag");
    defer device.destroyShaderModule(fragment_module, null);

    const rendering_info = vk.PipelineRenderingCreateInfo{
        .view_mask = 0,
        .color_attachment_count = 1,
        .p_color_attachment_formats = &.{color_format},
        .depth_attachment_format = depth_format,
        .stencil_attachment_format = .undefined,
    };

    var pipeline: vk.Pipeline = undefined;
    _ = try device.createGraphicsPipelines(.null, &.{.{
        .p_next = &rendering_info,
        .stage_count = 2,
        .p_stages = &.{
            .{
                .stage = .{ .vertex = true },
                .module = vertex_module,
                .p_name = "main",
            },
            .{
                .stage = .{ .fragment = true },
                .module = fragment_module,
                .p_name = "main",
                // constant_id 0 in voxel.frag
                .p_specialization_info = &.{
                    .map_entry_count = 1,
                    .p_map_entries = &.{.{
                        .constant_id = 0,
                        .offset = 0,
                        .size = @sizeOf(u32),
                    }},
                    .data_size = @sizeOf(u32),
                    .p_data = &@as(u32, @intFromBool(translucent)),
                },
            },
        },
        // the quads come from binding 3, by gl_VertexIndex
        .p_vertex_input_state = &.{
            .vertex_binding_description_count = 1,
            .p_vertex_binding_descriptions = &.{
                .{
                    .binding = 0,
                    .stride = @sizeOf(Draw),
                    .input_rate = .instance,
                },
            },
            .vertex_attribute_description_count = 1,
            .p_vertex_attribute_descriptions = &.{
                .{
                    .location = 0,
                    .binding = 0,
                    .format = .r32g32b32a32_sfloat,
                    .offset = @offsetOf(Draw, "origin"),
                },
            },
        },
        .p_input_assembly_state = &.{
            .topology = .triangle_list,
            .primitive_restart_enable = .false,
        },
        .p_viewport_state = &.{
            .viewport_count = 1,
            .scissor_count = 1,
        },
        .p_rasterization_state = &.{
            .depth_clamp_enable = .false,
            .rasterizer_discard_enable = .false,
            .polygon_mode = .fill,
            // set by `bind`
            .cull_mode = .{},
            .front_face = .counter_clockwise,
            .depth_bias_enable = .false,
            .depth_bias_constant_factor = 0,
            .depth_bias_clamp = 0,
            .depth_bias_slope_factor = 0,
            .line_width = 1,
        },
        .p_multisample_state = &.{
            .sample_shading_enable = .false,
            .rasterization_samples = .{ .@"1" = true },
            .min_sample_shading = 1,
            .alpha_to_coverage_enable = .false,
            .alpha_to_one_enable = .false,
        },
        .p_depth_stencil_state = &.{
            .depth_test_enable = .true,
            .depth_write_enable = if (translucent) .false else .true,
            // reverse-Z: larger depth is closer
            .depth_compare_op = .greater,
            .depth_bounds_test_enable = .false,
            .stencil_test_enable = .false,
            .front = std.mem.zeroes(vk.StencilOpState),
            .back = std.mem.zeroes(vk.StencilOpState),
            .min_depth_bounds = 0,
            .max_depth_bounds = 1,
        },
        .p_color_blend_state = &.{
            .logic_op_enable = .false,
            .logic_op = .copy,
            .attachment_count = 1,
            .p_attachments = &.{.{
                .blend_enable = if (translucent) .true else .false,
                .src_color_blend_factor = .src_alpha,
                .dst_color_blend_factor = .one_minus_src_alpha,
                .color_blend_op = .add,
                .src_alpha_blend_factor = .one,
                .dst_alpha_blend_factor = .zero,
                .alpha_blend_op = .add,
                .color_write_mask = .{
                    .r = true,
                    .g = true,
                    .b = true,
                    .a = true,
                },
            }},
            .blend_constants = .{ 0, 0, 0, 0 },
        },
        .p_dynamic_state = &.{
            .dynamic_state_count = 3,
            .p_dynamic_states = &.{ .viewport, .scissor, .cull_mode },
        },
        .layout = layout,
        .render_pass = .null,
        .subpass = 0,
        .base_pipeline_index = -1,
    }}, null, @ptrCast(&pipeline));
    return pipeline;
}

/// Shader module from `assets/shaders/<name>.spv`.
pub fn loadShaderModule(
    device: vk.DeviceProxy,
    assets: *const Assets,
    name: []const u8,
) !vk.ShaderModule {
    const spv = try assets.readShader(name);
    defer assets.gpa.free(spv);
    return createShaderModule(device, spv);
}

fn createShaderModule(
    device: vk.DeviceProxy,
    spv: []align(@alignOf(u32)) const u8,
) !vk.ShaderModule {
    return device.createShaderModule(&.{
        .code_size = spv.len,
        .p_code = @ptrCast(spv.ptr),
    }, null);
}
