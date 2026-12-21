//! GPU frame timing with timestamp queries: a few marks written into each frame's
//! command buffer, read back once that frame's fence has signaled (so the results lag
//! `frames_in_flight` frames behind).

const std = @import("std");
const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;

const GpuTimer = @This();

pub const Mark = enum(u32) { start, uploads, cull, world, scene, ui, pyramid };
const marks: u32 = @typeInfo(Mark).@"enum".field_names.len;

/// GPU time between consecutive marks: uploads, culling the chunk draws, world (chunks
/// and distant terrain), the rest of the scene, the dvui UI, and the depth pyramid.
pub const Section = enum { uploads, cull, world, scene, ui, pyramid };
pub const section_count = marks - 1;
pub const Times = [section_count]f32;

device: vk.DeviceProxy,
/// null when the graphics queue can't write timestamps
pool: ?vk.QueryPool,
frames_in_flight: u32,
/// milliseconds per timestamp tick
ms_per_tick: f64,
valid_mask: u64,
/// which frame slots had their queries written since the last `collect`
written: [max_frames]bool = @splat(false),

const max_frames = 4;

pub fn init(ctx: *const VulkanContext, frames_in_flight: u32) !GpuTimer {
    std.debug.assert(frames_in_flight <= max_frames);
    const bits = ctx.timestamp_valid_bits;
    const supported = bits != 0 and ctx.properties.limits.timestamp_compute_and_graphics == .true;
    var self: GpuTimer = .{
        .device = ctx.device,
        .pool = null,
        .frames_in_flight = frames_in_flight,
        .ms_per_tick = @as(f64, ctx.properties.limits.timestamp_period) / std.time.ns_per_ms,
        .valid_mask = if (bits >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1,
    };
    if (!supported) {
        std.log.scoped(.vulkan).warn(
            "the graphics queue has no timestamps; GPU timing is off",
            .{},
        );
        return self;
    }
    self.pool = try ctx.device.createQueryPool(&.{
        .query_type = .timestamp,
        .query_count = frames_in_flight * marks,
    }, null);
    return self;
}

pub fn deinit(self: *GpuTimer) void {
    if (self.pool) |pool| self.device.destroyQueryPool(pool, null);
}

/// Resets the frame's queries and writes `start`; record outside a rendering scope,
/// before anything else in the command buffer.
pub fn begin(self: *GpuTimer, cmd: vk.CommandBuffer, frame_index: usize) void {
    const pool = self.pool orelse return;
    self.device.cmdResetQueryPool(cmd, pool, @intCast(frame_index * marks), marks);
    self.written[frame_index] = true;
    self.mark(cmd, frame_index, .start);
}

pub fn mark(self: *GpuTimer, cmd: vk.CommandBuffer, frame_index: usize, m: Mark) void {
    const pool = self.pool orelse return;
    self.device.cmdWriteTimestamp2(
        cmd,
        .{ .all_commands = true },
        pool,
        @intCast(frame_index * marks + @backingInt(m)),
    );
}

/// The section times of the frame last recorded in this slot; call after its fence
/// has signaled. Null before the slot's first frame, or if the results aren't there.
pub fn collect(self: *GpuTimer, frame_index: usize) ?Times {
    const pool = self.pool orelse return null;
    if (!self.written[frame_index]) return null;
    self.written[frame_index] = false;
    var ticks: [marks]u64 = undefined;
    const result = self.device.getQueryPoolResults(
        pool,
        @intCast(frame_index * marks),
        marks,
        @sizeOf(@TypeOf(ticks)),
        &ticks,
        @sizeOf(u64),
        .{ .@"64" = true },
    ) catch return null;
    if (result != .success) return null;
    var times: Times = undefined;
    for (&times, 0..) |*t, i| {
        const delta = (ticks[i + 1] -% ticks[i]) & self.valid_mask;
        t.* = @floatCast(@as(f64, @floatFromInt(delta)) * self.ms_per_tick);
    }
    return times;
}
