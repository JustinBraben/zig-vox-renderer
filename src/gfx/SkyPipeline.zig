//! Sky: a full-screen triangle at the far plane shading a procedural sky gradient
//! (assets/shaders/sky_common.glsl). Shares the voxel pipeline's descriptor sets (the
//! scene uniforms) and is drawn after the terrain so only uncovered pixels are shaded.

const std = @import("std");

const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;
const VoxelPipeline = @import("VoxelPipeline.zig");
const Pipeline = @import("pipeline.zig");
const Camera = @import("../camera.zig").Camera;
const math = @import("../math.zig");
const Assets = @import("../Assets.zig");

const SkyPipeline = @This();

/// Camera basis scaled for reconstructing view rays; see sky.vert.
pub const PushConstants = extern struct {
    right: [4]f32,
    up: [4]f32,
    forward: [4]f32,
};

device: vk.DeviceProxy,
layout: vk.PipelineLayout,
pipeline: vk.Pipeline,

pub fn init(
    device: vk.DeviceProxy,
    assets: *const Assets,
    voxel: *const VoxelPipeline,
    color_format: vk.Format,
    depth_format: vk.Format,
) !SkyPipeline {
    const layout = try device.createPipelineLayout(&.{
        .set_layout_count = 1,
        .p_set_layouts = &.{voxel.set_layout},
        .push_constant_range_count = 1,
        .p_push_constant_ranges = &.{.{
            .stage_flags = .{ .vertex = true },
            .offset = 0,
            .size = @sizeOf(PushConstants),
        }},
    }, null);
    errdefer device.destroyPipelineLayout(layout, null);

    const pipeline = try createPipeline(device, assets, layout, color_format, depth_format);
    return .{
        .device = device,
        .layout = layout,
        .pipeline = pipeline,
    };
}

fn createPipeline(
    device: vk.DeviceProxy,
    assets: *const Assets,
    layout: vk.PipelineLayout,
    color_format: vk.Format,
    depth_format: vk.Format,
) !vk.Pipeline {
    return Pipeline.create(device, assets, layout, color_format, depth_format, .{
        .vert = "sky.vert",
        .frag = "sky.frag",
        .topology = .triangle_list,
        // reverse-Z: only passes where the depth is still at the cleared 0
        .depth_compare = .greater_or_equal,
    });
}

/// Hot reload: rebuilds the pipeline from the shaders now in `assets`, keeping the old
/// one if that fails. The GPU must be idle.
pub fn reloadShaders(
    self: *SkyPipeline,
    assets: *const Assets,
    color_format: vk.Format,
    depth_format: vk.Format,
) !void {
    const pipeline = try createPipeline(self.device, assets, self.layout, color_format, depth_format);
    self.device.destroyPipeline(self.pipeline, null);
    self.pipeline = pipeline;
}

pub fn deinit(self: *SkyPipeline) void {
    self.device.destroyPipeline(self.pipeline, null);
    self.device.destroyPipelineLayout(self.layout, null);
}

/// Draws the sky behind everything already rendered. Viewport and scissor are
/// expected to be set already (`VoxelPipeline.bind` does that).
pub fn draw(
    self: *const SkyPipeline,
    cmd: vk.CommandBuffer,
    voxel: *const VoxelPipeline,
    frame: usize,
    camera: *const Camera,
    fov_deg: f32,
    aspect: f32,
) void {
    const forward = camera.forward();
    const right = camera.right();
    const up = math.cross(right, forward);
    const tan_half = @tan(std.math.degreesToRadians(fov_deg) / 2);
    const push: PushConstants = .{
        .right = .{ right[0], right[1], right[2], tan_half * aspect },
        .up = .{ up[0], up[1], up[2], tan_half },
        .forward = .{ forward[0], forward[1], forward[2], 0 },
    };

    const device = self.device;
    device.cmdBindPipeline(cmd, .graphics, self.pipeline);
    device.cmdBindDescriptorSets(
        cmd,
        .graphics,
        self.layout,
        0,
        &.{voxel.descriptor_sets[frame]},
        &.{},
    );
    device.cmdPushConstants(
        cmd,
        self.layout,
        .{ .vertex = true },
        0,
        @sizeOf(PushConstants),
        &push,
    );
    device.cmdDraw(cmd, 3, 1, 0, 0);
}
