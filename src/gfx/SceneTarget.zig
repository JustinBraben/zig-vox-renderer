//! The color image the world is drawn into below 100% render scale, at the scaled
//! extent, then blitted (upscaled) to the swapchain image, over which the HUD and the
//! menus are drawn at full resolution.

const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;
const VkMemory = @import("dvui_vulkan_renderer").VkMemory;
const Swapchain = @import("Swapchain.zig");

const SceneTarget = @This();

device: vk.DeviceProxy,
memory_types: VkMemory,
format: vk.Format,
extent: vk.Extent2D,
image: vk.Image = .null,
memory: vk.DeviceMemory = .null,
view: vk.ImageView = .null,

pub fn init(
    device: vk.DeviceProxy,
    memory_types: VkMemory,
    format: vk.Format,
    extent: vk.Extent2D,
) !SceneTarget {
    var self: SceneTarget = .{
        .device = device,
        .memory_types = memory_types,
        .format = format,
        .extent = extent,
    };
    errdefer self.deinit();
    try self.create();
    return self;
}

/// Caller must make sure the GPU is no longer using the image.
pub fn deinit(self: *SceneTarget) void {
    if (self.view != .null) self.device.destroyImageView(self.view, null);
    if (self.image != .null) self.device.destroyImage(self.image, null);
    if (self.memory != .null) self.device.freeMemory(self.memory, null);
    self.view = .null;
    self.image = .null;
    self.memory = .null;
}

fn create(self: *SceneTarget) !void {
    const device = self.device;
    self.image = try device.createImage(&.{
        .image_type = .@"2d",
        .format = self.format,
        .extent = .{
            .width = self.extent.width,
            .height = self.extent.height,
            .depth = 1,
        },
        .mip_levels = 1,
        .array_layers = 1,
        .samples = .{ .@"1" = true },
        .tiling = .optimal,
        // drawn into, then blitted to the swapchain image
        .usage = .{ .color_attachment = true, .transfer_src = true },
        .sharing_mode = .exclusive,
        .initial_layout = .undefined,
    }, null);

    const requirements = device.getImageMemoryRequirements(self.image);
    const type_index = self.memory_types.findMemoryType(
        requirements.memory_type_bits,
        .{ .device_local = true },
        .{},
    ) orelse return error.NoCompatibleMemoryType;
    self.memory = try device.allocateMemory(&.{
        .allocation_size = requirements.size,
        .memory_type_index = type_index,
    }, null);
    try device.bindImageMemory(self.image, self.memory, 0);

    self.view = try device.createImageView(&.{
        .image = self.image,
        .view_type = .@"2d",
        .format = self.format,
        .components = .{
            .r = .identity,
            .g = .identity,
            .b = .identity,
            .a = .identity,
        },
        .subresource_range = Swapchain.color_subresource_range,
    }, null);
}

/// Discards the image's contents and prepares it to be drawn into, once the previous
/// frame's blit has read it.
pub fn prepare(self: *const SceneTarget, cmd: vk.CommandBuffer) void {
    self.device.cmdPipelineBarrier2(cmd, &.{
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = &.{.{
            .src_stage_mask = .{ .blit = true, .color_attachment_output = true },
            .src_access_mask = .{},
            .dst_stage_mask = .{ .color_attachment_output = true },
            .dst_access_mask = .{ .color_attachment_write = true, .color_attachment_read = true },
            .old_layout = .undefined,
            .new_layout = .color_attachment_optimal,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = self.image,
            .subresource_range = Swapchain.color_subresource_range,
        }},
    });
}

/// Upscales the drawn scene into `dst`, a swapchain image in the undefined layout, and
/// leaves `dst` ready to draw over (color attachment).
pub fn blitTo(
    self: *const SceneTarget,
    cmd: vk.CommandBuffer,
    dst: vk.Image,
    dst_extent: vk.Extent2D,
) void {
    const device = self.device;
    device.cmdPipelineBarrier2(cmd, &.{
        .image_memory_barrier_count = 2,
        .p_image_memory_barriers = &.{
            .{
                .src_stage_mask = .{ .color_attachment_output = true },
                .src_access_mask = .{ .color_attachment_write = true },
                .dst_stage_mask = .{ .blit = true },
                .dst_access_mask = .{ .transfer_read = true },
                .old_layout = .color_attachment_optimal,
                .new_layout = .transfer_src_optimal,
                .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .image = self.image,
                .subresource_range = Swapchain.color_subresource_range,
            },
            .{
                // the acquire semaphore waits at color attachment output
                .src_stage_mask = .{ .color_attachment_output = true },
                .src_access_mask = .{},
                .dst_stage_mask = .{ .blit = true },
                .dst_access_mask = .{ .transfer_write = true },
                .old_layout = .undefined,
                .new_layout = .transfer_dst_optimal,
                .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
                .image = dst,
                .subresource_range = Swapchain.color_subresource_range,
            },
        },
    });
    const layers: vk.ImageSubresourceLayers = .{
        .aspect_mask = .{ .color = true },
        .mip_level = 0,
        .base_array_layer = 0,
        .layer_count = 1,
    };
    device.cmdBlitImage(
        cmd,
        self.image,
        .transfer_src_optimal,
        dst,
        .transfer_dst_optimal,
        &.{.{
            .src_subresource = layers,
            .src_offsets = .{
                .{ .x = 0, .y = 0, .z = 0 },
                .{ .x = @intCast(self.extent.width), .y = @intCast(self.extent.height), .z = 1 },
            },
            .dst_subresource = layers,
            .dst_offsets = .{
                .{ .x = 0, .y = 0, .z = 0 },
                .{ .x = @intCast(dst_extent.width), .y = @intCast(dst_extent.height), .z = 1 },
            },
        }},
        .linear,
    );
    device.cmdPipelineBarrier2(cmd, &.{
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = &.{.{
            .src_stage_mask = .{ .blit = true },
            .src_access_mask = .{ .transfer_write = true },
            .dst_stage_mask = .{ .color_attachment_output = true },
            .dst_access_mask = .{ .color_attachment_read = true, .color_attachment_write = true },
            .old_layout = .transfer_dst_optimal,
            .new_layout = .color_attachment_optimal,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = dst,
            .subresource_range = Swapchain.color_subresource_range,
        }},
    });
}

/// `extent` scaled by `scale`, at least 1×1.
pub fn scaledExtent(extent: vk.Extent2D, scale: f32) vk.Extent2D {
    const w: f32 = @floatFromInt(extent.width);
    const h: f32 = @floatFromInt(extent.height);
    return .{
        .width = @max(1, @as(u32, @intFromFloat(@round(w * scale)))),
        .height = @max(1, @as(u32, @intFromFloat(@round(h * scale)))),
    };
}
