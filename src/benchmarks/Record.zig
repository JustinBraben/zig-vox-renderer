//! `--record=title|fly|day --record-dir=<dir>`: plays one of the scenes shown in the
//! README and BUILD.md and saves its frames there as `0000.ppm`, `0001.ppm`, ..., for
//! `tools/make_gif.py`, then exits.
//!
//! Time doesn't pass on its own: every saved frame is `1 / fps` s after the one before,
//! and is only saved once the terrain seen from there has loaded. The recording plays
//! smoothly however long it took, and says nothing about real frame times.

const std = @import("std");
const vk = @import("../gfx.zig").VulkanContext.vk;
const Buffer = @import("../gfx.zig").Buffer;
const Swapchain = @import("../gfx.zig").Swapchain;
const VkMemory = @import("dvui_vulkan_renderer").VkMemory;
const Bench = @import("Bench.zig");

const Record = @This();

pub const Scene = enum {
    /// the title screen, turning around once
    title,
    /// the path of `--bench=fly`
    fly,
    /// a day and a night from one spot, noon to noon
    day,

    /// Frames saved. The title's change all over, so fewer keep its GIF small.
    fn frameCount(scene: Scene) u32 {
        return switch (scene) {
            .title => 75,
            .fly, .day => 100,
        };
    }
};

/// the window's size, in points
pub const window_size = [2]c_int{ 960, 540 };
pub const fps = 10;
/// frames drawn from a new view before it's saved, for the occlusion culling to catch up
const settle_frames = 3;
/// blocks above the spawn point the title screen is seen from: at the default seed, the
/// ground there is walled in
pub const title_height = 30;
/// toward the sunrise
const day_yaw = 285;

scene: Scene,
dir: []const u8,
/// the frame to save next
index: u32 = 0,
/// frames drawn of `index` with nothing left to load
settled: u32 = 0,
/// `index` moved on since the last frame drawn
stepped: bool = false,
/// where the frame's pixels are copied to
pixels: ?Buffer = null,

/// The recording `args` ask for, if any.
pub fn parseArgs(args: []const [:0]const u8) !?Record {
    var scene: ?Scene = null;
    var dir: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.startsWith(u8, arg, "--record=")) {
            scene = std.meta.stringToEnum(Scene, arg["--record=".len..]) orelse
                return error.BadArgument;
        } else if (std.mem.startsWith(u8, arg, "--record-dir=")) {
            dir = arg["--record-dir=".len..];
        }
    }
    return .{
        .scene = scene orelse return null,
        .dir = dir orelse {
            std.debug.print("record: --record needs --record-dir=<dir>\n", .{});
            return error.BadArgument;
        },
    };
}

pub fn deinit(self: *Record) void {
    if (self.pixels) |*buffer| buffer.deinit();
    self.pixels = null;
}

/// The time that passes in the frame about to be drawn, in ms.
pub fn takeStep(self: *Record) f32 {
    defer self.stepped = false;
    return if (self.stepped) 1000.0 / @as(f32, fps) else 0;
}

/// How far through the scene the frame is, from 0 to just under 1, so it loops.
fn progress(self: *const Record) f32 {
    const count: f32 = @floatFromInt(self.scene.frameCount());
    return @as(f32, @floatFromInt(self.index)) / count;
}

/// Where the camera looks.
pub fn yaw(self: *const Record) f32 {
    return switch (self.scene) {
        .title => self.progress() * 360,
        .fly => Bench.weaveYaw(@as(f32, @floatFromInt(self.index)) / fps),
        .day => day_yaw,
    };
}

pub fn timeOfDay(self: *const Record) ?f32 {
    return if (self.scene == .day) @mod(12 + self.progress() * 24, 24) else null;
}

/// Whether to save the frame about to be drawn.
pub fn ready(self: *Record, loading: bool) bool {
    self.settled = if (loading) 0 else self.settled + 1;
    return self.settled > settle_frames;
}

/// Copies the finished `image` out, and leaves it ready to present.
pub fn copy(
    self: *Record,
    device: vk.DeviceProxy,
    memory: VkMemory,
    cmd: vk.CommandBuffer,
    image: vk.Image,
    extent: vk.Extent2D,
) !void {
    const size = @as(vk.DeviceSize, extent.width) * extent.height * 4;
    // the GPU is done with the last copy: `save` waited for it
    if (self.pixels) |buffer| if (buffer.size != size) self.deinit();
    if (self.pixels == null) self.pixels = try .init(
        device,
        memory,
        size,
        .{ .transfer_dst = true },
        .host_visible,
    );
    const buffer = self.pixels.?.handle;

    device.cmdPipelineBarrier2(cmd, &.{
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = &.{.{
            .src_stage_mask = .{ .color_attachment_output = true },
            .src_access_mask = .{ .color_attachment_write = true },
            .dst_stage_mask = .{ .copy = true },
            .dst_access_mask = .{ .transfer_read = true },
            .old_layout = .color_attachment_optimal,
            .new_layout = .transfer_src_optimal,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = image,
            .subresource_range = Swapchain.color_subresource_range,
        }},
    });
    device.cmdCopyImageToBuffer(cmd, image, .transfer_src_optimal, buffer, &.{.{
        .buffer_offset = 0,
        .buffer_row_length = 0,
        .buffer_image_height = 0,
        .image_subresource = .{
            .aspect_mask = .{ .color = true },
            .mip_level = 0,
            .base_array_layer = 0,
            .layer_count = 1,
        },
        .image_offset = .{ .x = 0, .y = 0, .z = 0 },
        .image_extent = .{
            .width = extent.width,
            .height = extent.height,
            .depth = 1,
        },
    }});
    device.cmdPipelineBarrier2(cmd, &.{
        .buffer_memory_barrier_count = 1,
        .p_buffer_memory_barriers = &.{.{
            .src_stage_mask = .{ .copy = true },
            .src_access_mask = .{ .transfer_write = true },
            .dst_stage_mask = .{ .host = true },
            .dst_access_mask = .{ .host_read = true },
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .buffer = buffer,
            .offset = 0,
            .size = vk.WHOLE_SIZE,
        }},
        .image_memory_barrier_count = 1,
        .p_image_memory_barriers = &.{.{
            .src_stage_mask = .{ .copy = true },
            .src_access_mask = .{},
            .dst_stage_mask = .{},
            .dst_access_mask = .{},
            .old_layout = .transfer_src_optimal,
            .new_layout = .present_src_khr,
            .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
            .image = image,
            .subresource_range = Swapchain.color_subresource_range,
        }},
    });
}

/// Writes the frame `copy` took, once the GPU is done with it, and moves on to the
/// next. Returns true after the last one.
pub fn save(
    self: *Record,
    gpa: std.mem.Allocator,
    io: std.Io,
    extent: vk.Extent2D,
    format: vk.Format,
) !bool {
    const red: usize, const blue: usize = switch (format) {
        .b8g8r8a8_unorm, .b8g8r8a8_srgb => .{ 2, 0 },
        .r8g8b8a8_unorm, .r8g8b8a8_srgb => .{ 0, 2 },
        else => return error.UnsupportedSurfaceFormat,
    };
    const pixels = self.pixels.?.slice([4]u8);

    var header_buf: [64]u8 = undefined;
    const header = try std.fmt.bufPrint(
        &header_buf,
        "P6\n{d} {d}\n255\n",
        .{ extent.width, extent.height },
    );
    const data = try gpa.alloc(u8, header.len + pixels.len * 3);
    defer gpa.free(data);
    @memcpy(data[0..header.len], header);
    for (pixels, 0..) |pixel, i| {
        data[header.len + i * 3 ..][0..3].* = .{ pixel[red], pixel[1], pixel[blue] };
    }

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, self.dir);
    var dir = try cwd.openDir(io, self.dir, .{});
    defer dir.close(io);
    var name_buf: [16]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "{d:0>4}.ppm", .{self.index});
    try dir.writeFile(io, .{ .sub_path = name, .data = data });

    self.index += 1;
    self.settled = 0;
    self.stepped = true;
    if (self.index < self.scene.frameCount()) return false;
    std.debug.print("record: saved {d} frames to {s}\n", .{ self.index, self.dir });
    return true;
}
