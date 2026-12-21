//! Hierarchical depth for occlusion culling: an R32 mip chain of the depth buffer where
//! each texel keeps the farthest depth (reverse-Z: the smallest) of the area it covers.
//! Built by depth_reduce.comp at the end of a frame and read by the next frame's
//! culling (CullPipeline). Each level is half the size of the one before, rounded down,
//! starting with level 0 at half the depth buffer's size; a texel of level L covers
//! 2^(L+1) depth pixels in each direction (the last row and column a little more).

const std = @import("std");

const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;
const VkMemory = @import("dvui_vulkan_renderer").VkMemory;
const DepthBuffer = @import("DepthBuffer.zig");
const VoxelPipeline = @import("VoxelPipeline.zig");
const Assets = @import("../Assets.zig");

const DepthPyramid = @This();

pub const format: vk.Format = .r32_sfloat;

/// enough for a 32768-pixel wide window
const max_levels = 16;

device: vk.DeviceProxy,
memory_types: VkMemory,
sampler: vk.Sampler,
set_layout: vk.DescriptorSetLayout,
layout: vk.PipelineLayout,
pipeline: vk.Pipeline,
descriptor_pool: vk.DescriptorPool,

image: vk.Image = .null,
memory: vk.DeviceMemory = .null,
/// every level, for sampling in CullPipeline
view: vk.ImageView = .null,
level_views: [max_levels]vk.ImageView = @splat(.null),
/// one per level: reads the level before it (or the depth buffer) and writes the level
sets: [max_levels]vk.DescriptorSet = undefined,
/// of level 0
extent: vk.Extent2D = .{ .width = 0, .height = 0 },
/// of the depth buffer it's built from
depth_extent: vk.Extent2D = .{ .width = 0, .height = 0 },
levels: u32 = 0,
/// the image is still in its initial (undefined) layout
fresh: bool = true,

pub fn init(
    device: vk.DeviceProxy,
    memory_types: VkMemory,
    assets: *const Assets,
    depth: *const DepthBuffer,
    extent: vk.Extent2D,
) !DepthPyramid {
    const sampler = try device.createSampler(&.{
        .mag_filter = .nearest,
        .min_filter = .nearest,
        .mipmap_mode = .nearest,
        .address_mode_u = .clamp_to_edge,
        .address_mode_v = .clamp_to_edge,
        .address_mode_w = .clamp_to_edge,
        .mip_lod_bias = 0,
        .anisotropy_enable = .false,
        .max_anisotropy = 1,
        .compare_enable = .false,
        .compare_op = .always,
        .min_lod = 0,
        .max_lod = vk.LOD_CLAMP_NONE,
        .border_color = .float_opaque_white,
        .unnormalized_coordinates = .false,
    }, null);
    errdefer device.destroySampler(sampler, null);

    const set_layout = try device.createDescriptorSetLayout(&.{
        .binding_count = 2,
        .p_bindings = &.{
            .{
                .binding = 0,
                .descriptor_type = .combined_image_sampler,
                .descriptor_count = 1,
                .stage_flags = .{ .compute = true },
            },
            .{
                .binding = 1,
                .descriptor_type = .storage_image,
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

    const pipeline = try createComputePipeline(device, assets, layout, "depth_reduce.comp");
    errdefer device.destroyPipeline(pipeline, null);

    const descriptor_pool = try device.createDescriptorPool(&.{
        .max_sets = max_levels,
        .pool_size_count = 2,
        .p_pool_sizes = &.{
            .{ .type = .combined_image_sampler, .descriptor_count = max_levels },
            .{ .type = .storage_image, .descriptor_count = max_levels },
        },
    }, null);
    errdefer device.destroyDescriptorPool(descriptor_pool, null);

    var self: DepthPyramid = .{
        .device = device,
        .memory_types = memory_types,
        .sampler = sampler,
        .set_layout = set_layout,
        .layout = layout,
        .pipeline = pipeline,
        .descriptor_pool = descriptor_pool,
    };
    var layouts: [max_levels]vk.DescriptorSetLayout = @splat(set_layout);
    try device.allocateDescriptorSets(&.{
        .descriptor_pool = descriptor_pool,
        .descriptor_set_count = max_levels,
        .p_set_layouts = &layouts,
    }, &self.sets);
    try self.create(depth, extent);
    return self;
}

pub fn deinit(self: *DepthPyramid) void {
    self.destroy();
    self.device.destroyDescriptorPool(self.descriptor_pool, null);
    self.device.destroyPipeline(self.pipeline, null);
    self.device.destroyPipelineLayout(self.layout, null);
    self.device.destroyDescriptorSetLayout(self.set_layout, null);
    self.device.destroySampler(self.sampler, null);
}

/// For a new depth buffer (after a resize). The GPU must be done with the old image;
/// CullPipeline.setPyramid must be called again.
pub fn recreate(self: *DepthPyramid, depth: *const DepthBuffer, extent: vk.Extent2D) !void {
    self.destroy();
    try self.create(depth, extent);
}

/// Hot reload: rebuilds the pipeline from the shader now in `assets`, keeping the old
/// one if that fails. The GPU must be idle.
pub fn reloadShaders(self: *DepthPyramid, assets: *const Assets, _: vk.Format, _: vk.Format) !void {
    const pipeline = try createComputePipeline(
        self.device,
        assets,
        self.layout,
        "depth_reduce.comp",
    );
    self.device.destroyPipeline(self.pipeline, null);
    self.pipeline = pipeline;
}

fn levelExtent(self: *const DepthPyramid, level: u32) vk.Extent2D {
    return .{
        .width = @max(self.extent.width >> @intCast(level), 1),
        .height = @max(self.extent.height >> @intCast(level), 1),
    };
}

fn create(self: *DepthPyramid, depth: *const DepthBuffer, extent: vk.Extent2D) !void {
    const device = self.device;
    self.extent = .{ .width = @max(extent.width / 2, 1), .height = @max(extent.height / 2, 1) };
    self.depth_extent = extent;
    self.levels = std.math.log2_int(u32, @max(self.extent.width, self.extent.height)) + 1;
    std.debug.assert(self.levels <= max_levels);
    self.fresh = true;

    self.image = try device.createImage(&.{
        .image_type = .@"2d",
        .format = format,
        .extent = .{
            .width = self.extent.width,
            .height = self.extent.height,
            .depth = 1,
        },
        .mip_levels = self.levels,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        .usage = .{ .sampled = true, .storage = true },
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null);
    errdefer self.destroy();

    const requirements = device.getImageMemoryRequirements(self.image);
    const type_index = self.memory_types.findMemoryType(
        requirements.memory_type_bits,
        .{ .device_local = true },
        .{},
    ) orelse
        return error.NoCompatibleMemoryType;
    self.memory = try device.allocateMemory(&.{
        .allocation_size = requirements.size,
        .memory_type_index = type_index,
    }, null);
    try device.bindImageMemory(self.image, self.memory, 0);

    self.view = try self.createView(0, self.levels);
    for (0..self.levels) |i| self.level_views[i] = try self.createView(@intCast(i), 1);

    var images: [max_levels * 2]vk.DescriptorImageInfo = undefined;
    var writes: [max_levels * 2]vk.WriteDescriptorSet = undefined;
    for (0..self.levels) |i| {
        images[2 * i] = if (i == 0) .{
            .sampler = self.sampler,
            .image_view = depth.view,
            .image_layout = .shader_read_only_optimal,
        } else .{
            .sampler = self.sampler,
            .image_view = self.level_views[i - 1],
            .image_layout = .general,
        };
        images[2 * i + 1] = .{
            .sampler = .null,
            .image_view = self.level_views[i],
            .image_layout = .general,
        };
        for (0..2) |binding| writes[2 * i + binding] = .{
            .dst_set = self.sets[i],
            .dst_binding = @intCast(binding),
            .dst_array_element = 0,
            .descriptor_count = 1,
            .descriptor_type = if (binding == 0) .combined_image_sampler else .storage_image,
            .p_image_info = images[2 * i + binding ..][0..1],
            .p_buffer_info = &.{},
            .p_texel_buffer_view = &.{},
        };
    }
    device.updateDescriptorSets(writes[0 .. self.levels * 2], &.{});
}

fn createView(self: *const DepthPyramid, base: u32, count: u32) !vk.ImageView {
    return self.device.createImageView(&.{
        .image = self.image,
        .view_type = .@"2d",
        .format = format,
        .components = .{
            .r = .identity,
            .g = .identity,
            .b = .identity,
            .a = .identity,
        },
        .subresource_range = .{
            .aspect_mask = .{ .color = true },
            .base_mip_level = base,
            .level_count = count,
            .base_array_layer = 0,
            .layer_count = 1,
        },
    }, null);
}

fn destroy(self: *DepthPyramid) void {
    for (&self.level_views) |*view| {
        if (view.* != .null) self.device.destroyImageView(view.*, null);
        view.* = .null;
    }
    if (self.view != .null) self.device.destroyImageView(self.view, null);
    if (self.image != .null) self.device.destroyImage(self.image, null);
    if (self.memory != .null) self.device.freeMemory(self.memory, null);
    self.view = .null;
    self.image = .null;
    self.memory = .null;
}

fn fullRange(self: *const DepthPyramid) vk.ImageSubresourceRange {
    return .{
        .aspect_mask = .{ .color = true },
        .base_mip_level = 0,
        .level_count = self.levels,
        .base_array_layer = 0,
        .layer_count = 1,
    };
}

/// Puts a new image in the layout culling samples it in, so it can be bound before
/// the first `build`. Record outside a rendering scope.
pub fn prepare(self: *DepthPyramid, cmd: vk.CommandBuffer) void {
    if (!self.fresh) return;
    self.fresh = false;
    self.device.cmdPipelineBarrier2(cmd, &.{
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = &.{.{
            .src_stage_mask = .{},
            .src_access_mask = .{},
            .dst_stage_mask = .{ .compute_shader = true },
            .dst_access_mask = .{ .shader_sampled_read = true },
            .old_layout = .undefined,
            .new_layout = .general,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = self.image,
            .subresource_range = self.fullRange(),
        }},
    });
}

/// Builds every level from `depth`, which this frame has finished drawing into (and
/// which is left in shader_read_only_optimal). Record outside a rendering scope, after
/// this frame's culling.
pub fn build(self: *DepthPyramid, cmd: vk.CommandBuffer, depth: *const DepthBuffer) void {
    const device = self.device;
    device.cmdPipelineBarrier2(cmd, &.{
        .image_memory_barrier_count = 2,
        .p_image_memory_barriers = &.{
            .{
                .src_stage_mask = .{ .early_fragment_tests = true, .late_fragment_tests = true },
                .src_access_mask = .{ .depth_stencil_attachment_write = true },
                .dst_stage_mask = .{ .compute_shader = true },
                .dst_access_mask = .{ .shader_sampled_read = true },
                .old_layout = .depth_attachment_optimal,
                .new_layout = .shader_read_only_optimal,
                .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .image = depth.image,
                .subresource_range = DepthBuffer.subresource_range,
            },
            .{
                // after this frame's culling read the previous pyramid
                .src_stage_mask = .{ .compute_shader = true },
                .src_access_mask = .{},
                .dst_stage_mask = .{ .compute_shader = true },
                .dst_access_mask = .{ .shader_storage_write = true },
                .old_layout = .undefined,
                .new_layout = .general,
                .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .image = self.image,
                .subresource_range = self.fullRange(),
            },
        },
    });
    self.fresh = false;

    device.cmdBindPipeline(cmd, .compute, self.pipeline);
    for (0..self.levels) |i| {
        const size = self.levelExtent(@intCast(i));
        device.cmdBindDescriptorSets(cmd, .compute, self.layout, 0, &.{self.sets[i]}, &.{});
        device.cmdDispatch(cmd, (size.width + 7) / 8, (size.height + 7) / 8, 1);
        // the next level (or the next frame's culling) reads this one
        device.cmdPipelineBarrier2(cmd, &.{
            .memory_barrier_count = 1,
            .p_memory_barriers = &.{.{
                .src_stage_mask = .{ .compute_shader = true },
                .src_access_mask = .{ .shader_storage_write = true },
                .dst_stage_mask = .{ .compute_shader = true },
                .dst_access_mask = .{ .shader_sampled_read = true },
            }},
        });
    }
}

pub fn createComputePipeline(
    device: vk.DeviceProxy,
    assets: *const Assets,
    layout: vk.PipelineLayout,
    shader: []const u8,
) !vk.Pipeline {
    const module = try VoxelPipeline.loadShaderModule(device, assets, shader);
    defer device.destroyShaderModule(module, null);
    var pipeline: vk.Pipeline = undefined;
    _ = try device.createComputePipelines(.null, &.{.{
        .stage = .{
            .stage = .{ .compute = true },
            .module = module,
            .p_name = "main",
        },
        .layout = layout,
        .base_pipeline_index = -1,
    }}, null, @ptrCast(&pipeline));
    return pipeline;
}
