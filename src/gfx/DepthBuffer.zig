//! Depth attachment matching the swapchain extent.

const std = @import("std");

const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;
const VkMemory = @import("dvui_vulkan_renderer").VkMemory;

const DepthBuffer = @This();

pub const format: vk.Format = .d32_sfloat;

pub const subresource_range: vk.ImageSubresourceRange = .{
    .aspect_mask = .{ .depth = true },
    .base_mip_level = 0,
    .level_count = 1,
    .base_array_layer = 0,
    .layer_count = 1,
};

device: vk.DeviceProxy,
memory_types: VkMemory,
image: vk.Image = .null,
memory: vk.DeviceMemory = .null,
view: vk.ImageView = .null,

pub fn init(device: vk.DeviceProxy, memory_types: VkMemory, extent: vk.Extent2D) !DepthBuffer {
    var self: DepthBuffer = .{ .device = device, .memory_types = memory_types };
    try self.create(extent);
    return self;
}

pub fn deinit(self: *DepthBuffer) void {
    self.destroy();
}

/// Caller must make sure the GPU is no longer using the old image.
pub fn recreate(self: *DepthBuffer, extent: vk.Extent2D) !void {
    self.destroy();
    try self.create(extent);
}

fn create(self: *DepthBuffer, extent: vk.Extent2D) !void {
    const device = self.device;
    self.image = try device.createImage(&.{
        .image_type = .@"2d",
        .format = format,
        .extent = .{
            .width = extent.width,
            .height = extent.height,
            .depth = 1,
        },
        .mip_levels = 1,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        // sampled: the depth pyramid is built from it
        .usage = .{ .depth_stencil_attachment = true, .sampled = true },
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null);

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

    self.view = try device.createImageView(&.{
        .image = self.image,
        .view_type = .@"2d",
        .format = format,
        .components = .{
            .r = .identity,
            .g = .identity,
            .b = .identity,
            .a = .identity,
        },
        .subresource_range = subresource_range,
    }, null);
}

fn destroy(self: *DepthBuffer) void {
    if (self.view != .null) self.device.destroyImageView(self.view, null);
    if (self.image != .null) self.device.destroyImage(self.image, null);
    if (self.memory != .null) self.device.freeMemory(self.memory, null);
    self.view = .null;
    self.image = .null;
    self.memory = .null;
}

/// Discards the previous contents and prepares the image for depth writes.
pub fn transition(self: *const DepthBuffer, cmd: vk.CommandBuffer) void {
    self.device.cmdPipelineBarrier2(cmd, &.{
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = &.{.{
            // wait for the previous frame's depth writes, and its depth pyramid's reads,
            // before reusing the image
            .src_stage_mask = .{ .late_fragment_tests = true, .compute_shader = true },
            .src_access_mask = .{ .depth_stencil_attachment_write = true },
            .dst_stage_mask = .{ .early_fragment_tests = true, .late_fragment_tests = true },
            .dst_access_mask = .{
                .depth_stencil_attachment_read = true,
                .depth_stencil_attachment_write = true,
            },
            .old_layout = .undefined,
            .new_layout = .depth_attachment_optimal,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = self.image,
            .subresource_range = subresource_range,
        }},
    });
}
