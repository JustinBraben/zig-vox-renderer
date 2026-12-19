//! Draws the CPU-built menu geometry of ui_batch.zig over everything, in window
//! pixels: one host-visible vertex buffer per frame in flight, refilled every frame,
//! and the font atlas in a descriptor set of its own.

const std = @import("std");

const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;
const VkMemory = @import("dvui_vulkan_renderer").VkMemory;
const VoxelPipeline = @import("VoxelPipeline.zig");
const Pipeline = @import("pipeline.zig");
const Buffer = @import("Buffer.zig");
const Texture = @import("Texture.zig");
const Assets = @import("../Assets.zig");
const ui_batch = @import("ui_batch.zig");
const Vertex = ui_batch.Vertex;

const UiPipeline = @This();

/// vertices per frame
const capacity = 1 << 15;

/// See ui.vert.
const PushConstants = extern struct {
    /// xy: 2 / window size in pixels
    params: [4]f32,
};

device: vk.DeviceProxy,
set_layout: vk.DescriptorSetLayout,
descriptor_pool: vk.DescriptorPool,
descriptor_set: vk.DescriptorSet,
layout: vk.PipelineLayout,
pipeline: vk.Pipeline,
buffers: [VoxelPipeline.max_frames]Buffer = undefined,
frame_count: usize,

pub fn init(
    device: vk.DeviceProxy,
    memory: VkMemory,
    assets: *const Assets,
    font: *const Texture,
    color_format: vk.Format,
    depth_format: vk.Format,
    frame_count: usize,
) !UiPipeline {
    std.debug.assert(frame_count <= VoxelPipeline.max_frames);

    const set_layout = try device.createDescriptorSetLayout(&.{
        .binding_count = 1,
        .p_bindings = &.{.{
            .binding = 0,
            .descriptor_type = .combined_image_sampler,
            .descriptor_count = 1,
            .stage_flags = .{ .fragment = true },
        }},
    }, null);
    errdefer device.destroyDescriptorSetLayout(set_layout, null);

    const descriptor_pool = try device.createDescriptorPool(&.{
        .max_sets = 1,
        .pool_size_count = 1,
        .p_pool_sizes = &.{.{ .type = .combined_image_sampler, .descriptor_count = 1 }},
    }, null);
    errdefer device.destroyDescriptorPool(descriptor_pool, null);

    var descriptor_set: vk.DescriptorSet = undefined;
    try device.allocateDescriptorSets(&.{
        .descriptor_pool = descriptor_pool,
        .descriptor_set_count = 1,
        .p_set_layouts = &.{set_layout},
    }, @ptrCast(&descriptor_set));
    device.updateDescriptorSets(&.{.{
        .dst_set = descriptor_set,
        .dst_binding = 0,
        .dst_array_element = 0,
        .descriptor_count = 1,
        .descriptor_type = .combined_image_sampler,
        .p_image_info = &.{.{
            .sampler = font.sampler,
            .image_view = font.view,
            .image_layout = .shader_read_only_optimal,
        }},
        .p_buffer_info = &.{},
        .p_texel_buffer_view = &.{},
    }}, &.{});

    const layout = try device.createPipelineLayout(&.{
        .set_layout_count = 1,
        .p_set_layouts = &.{set_layout},
        .push_constant_range_count = 1,
        .p_push_constant_ranges = &.{.{
            .stage_flags = .{ .vertex = true },
            .offset = 0,
            .size = @sizeOf(PushConstants),
        }},
    }, null);
    errdefer device.destroyPipelineLayout(layout, null);

    const pipeline = try createPipeline(device, assets, layout, color_format, depth_format);
    errdefer device.destroyPipeline(pipeline, null);

    var self: UiPipeline = .{
        .device = device,
        .set_layout = set_layout,
        .descriptor_pool = descriptor_pool,
        .descriptor_set = descriptor_set,
        .layout = layout,
        .pipeline = pipeline,
        .frame_count = frame_count,
    };
    var buffers: usize = 0;
    errdefer for (self.buffers[0..buffers]) |*buffer| buffer.deinit();
    for (self.buffers[0..frame_count]) |*buffer| {
        buffer.* = try Buffer.init(
            device,
            memory,
            capacity * @sizeOf(Vertex),
            .{ .vertex_buffer = true },
            .host_visible,
        );
        buffers += 1;
    }
    return self;
}

/// Vertex layout of `Vertex`.
const vertex_input: vk.PipelineVertexInputStateCreateInfo = .{
    .vertex_binding_description_count = 1,
    .p_vertex_binding_descriptions = &.{.{
        .binding = 0,
        .stride = @sizeOf(Vertex),
        .input_rate = .vertex,
    }},
    .vertex_attribute_description_count = 6,
    .p_vertex_attribute_descriptions = &.{
        .{
            .location = 0,
            .binding = 0,
            .format = .r32g32_sfloat,
            .offset = @offsetOf(Vertex, "pos"),
        },
        .{
            .location = 1,
            .binding = 0,
            .format = .r32g32_sfloat,
            .offset = @offsetOf(Vertex, "local"),
        },
        .{
            .location = 2,
            .binding = 0,
            .format = .r32g32b32a32_sfloat,
            .offset = @offsetOf(Vertex, "shape"),
        },
        .{
            .location = 3,
            .binding = 0,
            .format = .r8g8b8a8_unorm,
            .offset = @offsetOf(Vertex, "color"),
        },
        .{
            .location = 4,
            .binding = 0,
            .format = .r8g8b8a8_unorm,
            .offset = @offsetOf(Vertex, "border"),
        },
        .{
            .location = 5,
            .binding = 0,
            .format = .r32_uint,
            .offset = @offsetOf(Vertex, "mode"),
        },
    },
};

fn createPipeline(
    device: vk.DeviceProxy,
    assets: *const Assets,
    layout: vk.PipelineLayout,
    color_format: vk.Format,
    depth_format: vk.Format,
) !vk.Pipeline {
    return Pipeline.create(device, assets, layout, color_format, depth_format, .{
        .vert = "ui.vert",
        .frag = "ui.frag",
        .topology = .triangle_list,
        .depth_compare = .always,
        .depth_test = false,
        .blend = true,
        .vertex_input = &vertex_input,
    });
}

/// Hot reload: rebuilds the pipeline from the shaders now in `assets`, keeping the old
/// one if that fails. The GPU must be idle.
pub fn reloadShaders(
    self: *UiPipeline,
    assets: *const Assets,
    color_format: vk.Format,
    depth_format: vk.Format,
) !void {
    const pipeline = try createPipeline(self.device, assets, self.layout, color_format, depth_format);
    self.device.destroyPipeline(self.pipeline, null);
    self.pipeline = pipeline;
}

pub fn deinit(self: *UiPipeline) void {
    for (self.buffers[0..self.frame_count]) |*buffer| buffer.deinit();
    self.device.destroyPipeline(self.pipeline, null);
    self.device.destroyPipelineLayout(self.layout, null);
    self.device.destroyDescriptorPool(self.descriptor_pool, null);
    self.device.destroyDescriptorSetLayout(self.set_layout, null);
}

/// An empty batch over `frame`'s vertex buffer (whose previous use must have completed).
pub fn batch(self: *const UiPipeline, frame: usize) ui_batch.Batch {
    return .{ .vertices = self.buffers[frame].slice(Vertex) };
}

/// Draws the first `count` vertices of `frame`'s batch over the whole window.
/// Expects to be inside a rendering scope.
pub fn draw(
    self: *const UiPipeline,
    cmd: vk.CommandBuffer,
    frame: usize,
    extent: vk.Extent2D,
    count: u32,
) void {
    if (count == 0) return;
    const device = self.device;
    device.cmdBindPipeline(cmd, .graphics, self.pipeline);
    device.cmdSetViewport(cmd, 0, &.{.{
        .x = 0,
        .y = 0,
        .width = @floatFromInt(extent.width),
        .height = @floatFromInt(extent.height),
        .min_depth = 0,
        .max_depth = 1,
    }});
    device.cmdSetScissor(cmd, 0, &.{.{ .offset = .{ .x = 0, .y = 0 }, .extent = extent }});
    device.cmdBindDescriptorSets(
        cmd,
        .graphics,
        self.layout,
        0,
        &.{self.descriptor_set},
        &.{},
    );
    device.cmdBindVertexBuffers(cmd, 0, &.{self.buffers[frame].handle}, &.{0});
    const w: f32 = @floatFromInt(@max(extent.width, 1));
    const h: f32 = @floatFromInt(@max(extent.height, 1));
    const push: PushConstants = .{ .params = .{ 2 / w, 2 / h, 0, 0 } };
    device.cmdPushConstants(
        cmd,
        self.layout,
        .{ .vertex = true },
        0,
        @sizeOf(PushConstants),
        &push,
    );
    device.cmdDraw(cmd, count, 1, 0, 0);
}
