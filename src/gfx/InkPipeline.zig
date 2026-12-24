//! Ink outlines for cel-shaded texture packs (`texture_pack.Style.ink_edges`): a
//! full-screen triangle drawn over the finished world that reads its depth buffer and
//! blends lines in where the depth jumps (silhouettes) or bends (where two faces meet).
//! It reads only depth, never the color image, so it draws the same into the scaled
//! scene image as into the swapchain. Recorded outside the world's rendering scope:
//! see `App.drawInk`.

const std = @import("std");

const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;
const DepthBuffer = @import("DepthBuffer.zig");
const Pipeline = @import("pipeline.zig");
const Assets = @import("../Assets.zig");
const texture_pack = @import("texture_pack.zig");

const InkPipeline = @This();

/// See ink.frag.
pub const PushConstants = extern struct {
    /// rgb: line color (sRGB, as the swapchain stores it), a: how much the depth's
    /// slope must change to ink a crease
    color: [4]f32,
    /// x: line width in pixels, y: depth jump threshold, z: near plane, w: distance
    /// past which lines fade out
    params: [4]f32,
    /// x: strength of the lines where two faces meet, 0 to 1; the rest is unused
    crease: [4]f32,
};

device: vk.DeviceProxy,
sampler: vk.Sampler,
set_layout: vk.DescriptorSetLayout,
descriptor_pool: vk.DescriptorPool,
/// the depth buffer, sampled
set: vk.DescriptorSet,
layout: vk.PipelineLayout,
pipeline: vk.Pipeline,

pub fn init(
    device: vk.DeviceProxy,
    assets: *const Assets,
    depth: *const DepthBuffer,
    color_format: vk.Format,
) !InkPipeline {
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
        .max_lod = 0,
        .border_color = .float_opaque_black,
        .unnormalized_coordinates = .false,
    }, null);
    errdefer device.destroySampler(sampler, null);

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
    var set: vk.DescriptorSet = undefined;
    try device.allocateDescriptorSets(&.{
        .descriptor_pool = descriptor_pool,
        .descriptor_set_count = 1,
        .p_set_layouts = &.{set_layout},
    }, @ptrCast(&set));

    const layout = try device.createPipelineLayout(&.{
        .set_layout_count = 1,
        .p_set_layouts = &.{set_layout},
        .push_constant_range_count = 1,
        .p_push_constant_ranges = &.{.{
            .stage_flags = .{ .fragment = true },
            .offset = 0,
            .size = @sizeOf(PushConstants),
        }},
    }, null);
    errdefer device.destroyPipelineLayout(layout, null);

    var self: InkPipeline = .{
        .device = device,
        .sampler = sampler,
        .set_layout = set_layout,
        .descriptor_pool = descriptor_pool,
        .set = set,
        .layout = layout,
        .pipeline = try createPipeline(device, assets, layout, color_format),
    };
    self.setDepth(depth);
    return self;
}

fn createPipeline(
    device: vk.DeviceProxy,
    assets: *const Assets,
    layout: vk.PipelineLayout,
    color_format: vk.Format,
) !vk.Pipeline {
    // no depth attachment: the depth buffer is being read
    return Pipeline.create(device, assets, layout, color_format, .undefined, .{
        .vert = "ink.vert",
        .frag = "ink.frag",
        .topology = .triangle_list,
        .depth_compare = .always,
        .depth_test = false,
        .blend = true,
    });
}

/// Hot reload: rebuilds the pipeline from the shaders now in `assets`, keeping the old
/// one if that fails. The GPU must be idle.
pub fn reloadShaders(
    self: *InkPipeline,
    assets: *const Assets,
    color_format: vk.Format,
    _: vk.Format,
) !void {
    const pipeline = try createPipeline(self.device, assets, self.layout, color_format);
    self.device.destroyPipeline(self.pipeline, null);
    self.pipeline = pipeline;
}

pub fn deinit(self: *InkPipeline) void {
    self.device.destroyPipeline(self.pipeline, null);
    self.device.destroyPipelineLayout(self.layout, null);
    self.device.destroyDescriptorPool(self.descriptor_pool, null);
    self.device.destroyDescriptorSetLayout(self.set_layout, null);
    self.device.destroySampler(self.sampler, null);
}

/// Reads `depth` from now on (after a resize). The GPU must be idle.
pub fn setDepth(self: *InkPipeline, depth: *const DepthBuffer) void {
    self.device.updateDescriptorSets(&.{.{
        .dst_set = self.set,
        .dst_binding = 0,
        .dst_array_element = 0,
        .descriptor_count = 1,
        .descriptor_type = .combined_image_sampler,
        .p_image_info = &.{.{
            .sampler = self.sampler,
            .image_view = depth.view,
            .image_layout = .depth_read_only_optimal,
        }},
        .p_buffer_info = undefined,
        .p_texel_buffer_view = undefined,
    }}, &.{});
}

/// What `draw` needs to know of the frame.
pub const View = struct {
    /// the render scale, so lines keep their width on the window
    render_scale: f32,
    /// `Camera.near_plane`
    near: f32,
    /// how far the world is drawn: lines are gone by there, or nearer if the pack says so
    /// (`texture_pack.Style.ink_fade`)
    view_distance: f32,
    /// brightness of the ambient light relative to the day: the ink darkens with it, so
    /// lines don't glow at night
    light: f32,
    /// the angle one pixel of the drawn image spans: 2 tan(fov / 2) / height
    pixel_angle: f32,
};

/// Draws the lines of `style` into the color attachment of the current rendering
/// scope, which has no depth attachment: the depth buffer is in depth_read_only_optimal.
pub fn draw(self: *const InkPipeline, cmd: vk.CommandBuffer, style: texture_pack.Style, view: View) void {
    const width = @max(0.75, style.ink_width * view.render_scale);
    // the color is sRGB, the light linear
    const light = std.math.pow(f32, view.light, 1.0 / 2.2);
    const push: PushConstants = .{
        .color = .{
            style.ink_color[0] * light,
            style.ink_color[1] * light,
            style.ink_color[2] * light,
            // a kink in the depth that two faces meeting at a right angle make, about
            0.6 * width * view.pixel_angle,
        },
        .params = .{ width, style.ink_depth, view.near, style.inkFade(view.view_distance) },
        .crease = .{ style.ink_crease, 0, 0, 0 },
    };
    const device = self.device;
    device.cmdBindPipeline(cmd, .graphics, self.pipeline);
    device.cmdBindDescriptorSets(cmd, .graphics, self.layout, 0, &.{self.set}, &.{});
    device.cmdPushConstants(
        cmd,
        self.layout,
        .{ .fragment = true },
        0,
        @sizeOf(PushConstants),
        &push,
    );
    device.cmdDraw(cmd, 3, 1, 0, 0);
}

/// Moves `depth` between being drawn into (`depth_attachment_optimal`) and being read
/// by the ink pass (`depth_read_only_optimal`), and orders the color writes of the
/// rendering scopes before and after.
pub fn transitionDepth(
    device: vk.DeviceProxy,
    cmd: vk.CommandBuffer,
    depth: *const DepthBuffer,
    to_read: bool,
) void {
    const attachment_stages: vk.PipelineStageFlags2 = .{
        .early_fragment_tests = true,
        .late_fragment_tests = true,
    };
    const attachment_access: vk.AccessFlags2 = .{
        .depth_stencil_attachment_read = true,
        .depth_stencil_attachment_write = true,
    };
    const read_stages: vk.PipelineStageFlags2 = .{ .fragment_shader = true };
    const read_access: vk.AccessFlags2 = .{ .shader_sampled_read = true };
    device.cmdPipelineBarrier2(cmd, &.{
        .memory_barrier_count = 1,
        .p_memory_barriers = &.{.{
            .src_stage_mask = .{ .color_attachment_output = true },
            .src_access_mask = .{ .color_attachment_write = true },
            .dst_stage_mask = .{ .color_attachment_output = true },
            .dst_access_mask = .{ .color_attachment_read = true, .color_attachment_write = true },
        }},
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = &.{.{
            .src_stage_mask = if (to_read) attachment_stages else read_stages,
            .src_access_mask = if (to_read) attachment_access else .{},
            .dst_stage_mask = if (to_read) read_stages else attachment_stages,
            .dst_access_mask = if (to_read) read_access else attachment_access,
            .old_layout = if (to_read) .depth_attachment_optimal else .depth_read_only_optimal,
            .new_layout = if (to_read) .depth_read_only_optimal else .depth_attachment_optimal,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = depth.image,
            .subresource_range = DepthBuffer.subresource_range,
        }},
    });
}
