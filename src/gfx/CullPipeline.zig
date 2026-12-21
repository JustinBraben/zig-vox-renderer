//! GPU culling of the chunk draws VoxelPipeline queued (cull.comp): before the frame
//! draws, every queued draw's indirect command gets an instance count of 1 if its box
//! may be visible and 0 if not. Boxes are tested against the view frustum and against
//! the previous frame's DepthPyramid. Needs VulkanContext.multi_draw_indirect, so the
//! GPU decides what the indirect draws draw.

const std = @import("std");

const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;
const VkMemory = @import("dvui_vulkan_renderer").VkMemory;
const Buffer = @import("Buffer.zig");
const VoxelPipeline = @import("VoxelPipeline.zig");
const DepthPyramid = @import("DepthPyramid.zig");
const Assets = @import("../Assets.zig");
const math = @import("../math.zig");

const CullPipeline = @This();

const max_frames = VoxelPipeline.max_frames;
const group_size = 64;

/// std140 layout of `Params` in cull.comp.
const Params = extern struct {
    planes: [5][4]f32,
    prev_view_proj: math.Mat4,
    prev_offset: [4]f32,
    depth_size: [4]f32,
    flags: [4]u32,
};

/// Counts of the draws culled in a frame; `Stats` in cull.comp.
pub const Stats = extern struct {
    visible: u32 = 0,
    /// outside the view frustum
    outside: u32 = 0,
    /// behind the previous frame's depth
    occluded: u32 = 0,
};

/// The previous frame's view, which its depth pyramid was drawn with.
pub const History = struct {
    /// camera-relative, like `VoxelPipeline.Scene.view_proj`
    view_proj: math.Mat4,
    camera_pos: @Vector(3, f64),
};

device: vk.DeviceProxy,
set_layout: vk.DescriptorSetLayout,
descriptor_pool: vk.DescriptorPool,
layout: vk.PipelineLayout,
pipeline: vk.Pipeline,
params_buffers: [max_frames]Buffer = undefined,
stats_buffers: [max_frames]Buffer = undefined,
descriptor_sets: [max_frames]vk.DescriptorSet = undefined,
frame_count: usize,

pub fn init(
    device: vk.DeviceProxy,
    memory: VkMemory,
    assets: *const Assets,
    voxel: *const VoxelPipeline,
    pyramid: *const DepthPyramid,
    frame_count: usize,
) !CullPipeline {
    const set_layout = try device.createDescriptorSetLayout(&.{
        .binding_count = 5,
        .p_bindings = &.{
            .{
                .binding = 0,
                .descriptor_type = .storage_buffer,
                .descriptor_count = 1,
                .stage_flags = .{ .compute = true },
            },
            .{
                .binding = 1,
                .descriptor_type = .storage_buffer,
                .descriptor_count = 1,
                .stage_flags = .{ .compute = true },
            },
            .{
                .binding = 2,
                .descriptor_type = .uniform_buffer,
                .descriptor_count = 1,
                .stage_flags = .{ .compute = true },
            },
            .{
                .binding = 3,
                .descriptor_type = .storage_buffer,
                .descriptor_count = 1,
                .stage_flags = .{ .compute = true },
            },
            .{
                .binding = 4,
                .descriptor_type = .combined_image_sampler,
                .descriptor_count = 1,
                .stage_flags = .{ .compute = true },
            },
        },
    }, null);
    errdefer device.destroyDescriptorSetLayout(set_layout, null);

    const layout = try device.createPipelineLayout(&.{
        .set_layout_count = 1,
        .p_set_layouts = &.{set_layout},
    }, null);
    errdefer device.destroyPipelineLayout(layout, null);

    const pipeline = try DepthPyramid.createComputePipeline(device, assets, layout, "cull.comp");
    errdefer device.destroyPipeline(pipeline, null);

    const n: u32 = @intCast(frame_count);
    const descriptor_pool = try device.createDescriptorPool(&.{
        .max_sets = n,
        .pool_size_count = 3,
        .p_pool_sizes = &.{
            .{ .type = .storage_buffer, .descriptor_count = n * 3 },
            .{ .type = .uniform_buffer, .descriptor_count = n },
            .{ .type = .combined_image_sampler, .descriptor_count = n },
        },
    }, null);
    errdefer device.destroyDescriptorPool(descriptor_pool, null);

    var self: CullPipeline = .{
        .device = device,
        .set_layout = set_layout,
        .descriptor_pool = descriptor_pool,
        .layout = layout,
        .pipeline = pipeline,
        .frame_count = frame_count,
    };

    var created: usize = 0;
    errdefer for (0..created) |i| {
        self.params_buffers[i].deinit();
        self.stats_buffers[i].deinit();
    };
    for (0..frame_count) |i| {
        self.params_buffers[i] = try Buffer.init(
            device,
            memory,
            @sizeOf(Params),
            .{ .uniform_buffer = true },
            .host_visible,
        );
        errdefer self.params_buffers[i].deinit();
        self.stats_buffers[i] = try Buffer.init(
            device,
            memory,
            @sizeOf(Stats),
            .{ .storage_buffer = true },
            .host_visible,
        );
        self.stats_buffers[i].slice(Stats)[0] = .{};
        created += 1;

        try device.allocateDescriptorSets(&.{
            .descriptor_pool = descriptor_pool,
            .descriptor_set_count = 1,
            .p_set_layouts = &.{set_layout},
        }, @ptrCast(&self.descriptor_sets[i]));

        const buffers = [_]vk.DescriptorBufferInfo{
            .{ .buffer = voxel.draw_buffers[i].handle, .offset = 0, .range = vk.WHOLE_SIZE },
            .{ .buffer = voxel.indirect_buffers[i].handle, .offset = 0, .range = vk.WHOLE_SIZE },
            .{ .buffer = self.params_buffers[i].handle, .offset = 0, .range = vk.WHOLE_SIZE },
            .{ .buffer = self.stats_buffers[i].handle, .offset = 0, .range = vk.WHOLE_SIZE },
        };
        var writes: [buffers.len]vk.WriteDescriptorSet = undefined;
        for (&writes, 0..) |*w, binding| w.* = .{
            .dst_set = self.descriptor_sets[i],
            .dst_binding = @intCast(binding),
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = if (binding == 2) .uniform_buffer else .storage_buffer,
            .p_image_info = &.{},
            .p_buffer_info = buffers[binding..][0..1],
            .p_texel_buffer_view = &.{},
        };
        device.updateDescriptorSets(&writes, &.{});
    }
    self.setPyramid(pyramid);
    return self;
}

pub fn deinit(self: *CullPipeline) void {
    for (0..self.frame_count) |i| {
        self.params_buffers[i].deinit();
        self.stats_buffers[i].deinit();
    }
    self.device.destroyDescriptorPool(self.descriptor_pool, null);
    self.device.destroyPipeline(self.pipeline, null);
    self.device.destroyPipelineLayout(self.layout, null);
    self.device.destroyDescriptorSetLayout(self.set_layout, null);
}

/// Points every frame's set at `pyramid`'s image (again after it was recreated). No
/// frame using the sets may be in flight.
pub fn setPyramid(self: *CullPipeline, pyramid: *const DepthPyramid) void {
    const info: vk.DescriptorImageInfo = .{
        .sampler = pyramid.sampler,
        .image_view = pyramid.view,
        .image_layout = .general,
    };
    for (self.descriptor_sets[0..self.frame_count]) |set| {
        self.device.updateDescriptorSets(&.{.{
            .dst_set = set,
            .dst_binding = 4,
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = .combined_image_sampler,
            .p_image_info = (&info)[0..1],
            .p_buffer_info = &.{},
            .p_texel_buffer_view = &.{},
        }}, &.{});
    }
}

/// Hot reload: rebuilds the pipeline from the shader now in `assets`, keeping the old
/// one if that fails. The GPU must be idle.
pub fn reloadShaders(self: *CullPipeline, assets: *const Assets, _: vk.Format, _: vk.Format) !void {
    const pipeline = try DepthPyramid.createComputePipeline(
        self.device,
        assets,
        self.layout,
        "cull.comp",
    );
    self.device.destroyPipeline(self.pipeline, null);
    self.pipeline = pipeline;
}

/// The counts of the frame last culled in this slot, and starts the slot's counts
/// again; call after the slot's fence has signaled.
pub fn collect(self: *CullPipeline, frame: usize) Stats {
    const stats = &self.stats_buffers[frame].slice(Stats)[0];
    const result = stats.*;
    stats.* = .{};
    return result;
}

/// Culls the `count` draws `frame` queued in `voxel`: against `frustum` when given, and
/// against the previous frame's depth when `history` is given (`pyramid` then holds
/// that frame's depth). Record outside a rendering scope, before the draws.
pub fn dispatch(
    self: *CullPipeline,
    cmd: vk.CommandBuffer,
    frame: usize,
    count: u32,
    frustum: ?math.Frustum,
    history: ?History,
    camera_pos: @Vector(3, f64),
    pyramid: *DepthPyramid,
) void {
    if (count == 0) return;
    var params: Params = .{
        .planes = undefined,
        .prev_view_proj = if (history) |h| h.view_proj else .identity,
        .prev_offset = .{ 0, 0, 0, 0 },
        .depth_size = .{
            @floatFromInt(pyramid.depth_extent.width),
            @floatFromInt(pyramid.depth_extent.height),
            0,
            0,
        },
        .flags = .{ count, @intFromBool(frustum != null), @intFromBool(history != null), 0 },
    };
    if (frustum) |f| {
        for (&params.planes, f.planes) |*dst, p| dst.* = p;
    } else params.planes = @splat(.{ 0, 0, 0, 0 });
    if (history) |h| {
        const offset: math.Vec3 = @floatCast(camera_pos - h.camera_pos);
        params.prev_offset = .{ offset[0], offset[1], offset[2], 0 };
    }
    self.params_buffers[frame].slice(Params)[0] = params;

    pyramid.prepare(cmd);
    const device = self.device;
    device.cmdBindPipeline(cmd, .compute, self.pipeline);
    device.cmdBindDescriptorSets(cmd, .compute, self.layout, 0, &.{self.descriptor_sets[frame]}, &.{});
    device.cmdDispatch(cmd, (count + group_size - 1) / group_size, 1, 1);
    device.cmdPipelineBarrier2(cmd, &.{
        .memory_barrier_count = 1,
        .p_memory_barriers = &.{.{
            .src_stage_mask = .{ .compute_shader = true },
            .src_access_mask = .{ .shader_storage_write = true },
            .dst_stage_mask = .{ .draw_indirect = true, .host = true },
            .dst_access_mask = .{ .indirect_command_read = true, .host_read = true },
        }},
    });
}
