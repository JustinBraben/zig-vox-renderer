//! The frame history behind the "Performance" window (ui/perf.zig): per-frame CPU
//! phase and GPU section times in a ring buffer. Free of dvui and Vulkan, so tested.

const std = @import("std");

/// GPU sections timed by gfx/GpuTimer.zig: uploads, cull, world, scene, ui, pyramid.
pub const gpu_sections = 6;

/// Where the main thread's time goes in a frame; together they add up to the frame time.
pub const Phase = enum {
    /// events, waiting for the frame's fence, acquiring the swapchain image: high when
    /// GPU bound or waiting for vsync
    wait,
    /// physics, game, world and distant terrain updates, overlays
    update,
    /// recording the scene's draw commands
    record,
    /// building and recording the dvui UI
    ui,
    /// submit, present, saving
    present,

    pub const count = @typeInfo(Phase).@"enum".field_names.len;
};

pub const Sample = struct {
    /// time since the previous frame
    frame_ms: f32,
    cpu: [Phase.count]f32,
    /// GPU section times, `frames_in_flight` frames old; null when there are none
    gpu: ?[gpu_sections]f32,

    pub fn gpuTotal(self: Sample) ?f32 {
        const gpu = self.gpu orelse return null;
        var total: f32 = 0;
        for (gpu) |t| total += t;
        return total;
    }
};

/// Measures the main thread's phases: `lap` ends the phase that ran since the last lap.
pub const PhaseTimer = struct {
    last_ns: i128,
    cpu: [Phase.count]f32 = @splat(0),

    pub fn init(now_ns: i128) PhaseTimer {
        return .{ .last_ns = now_ns };
    }

    pub fn lap(self: *PhaseTimer, phase: Phase, now_ns: i128) void {
        self.cpu[@backingInt(phase)] += @floatCast(@as(f64, @floatFromInt(now_ns - self.last_ns)) / std.time.ns_per_ms);
        self.last_ns = now_ns;
    }

    /// The phases of the frame that just ended; starts the next one.
    pub fn take(self: *PhaseTimer) [Phase.count]f32 {
        defer self.cpu = @splat(0);
        return self.cpu;
    }
};

pub const History = struct {
    pub const capacity = 240;

    samples: [capacity]Sample = undefined,
    /// index of the oldest sample
    head: usize = 0,
    len: usize = 0,
    paused: bool = false,

    pub fn push(self: *History, sample: Sample) void {
        if (self.paused) return;
        if (self.len < capacity) {
            self.samples[(self.head + self.len) % capacity] = sample;
            self.len += 1;
        } else {
            self.samples[self.head] = sample;
            self.head = (self.head + 1) % capacity;
        }
    }

    pub fn clear(self: *History) void {
        self.head = 0;
        self.len = 0;
    }

    /// The i-th sample, oldest first.
    pub fn get(self: *const History, i: usize) Sample {
        return self.samples[(self.head + i) % capacity];
    }

    pub const Stats = struct {
        last_ms: f32,
        avg_ms: f32,
        min_ms: f32,
        max_ms: f32,
        /// average fps of the slowest 1% of frames
        low_1_fps: f32,
        /// index of the slowest frame, oldest first
        worst: usize,
    };

    pub fn stats(self: *const History) ?Stats {
        if (self.len == 0) return null;
        var sorted: [capacity]f32 = undefined;
        var sum: f32 = 0;
        var worst: usize = 0;
        var min: f32 = std.math.floatMax(f32);
        for (0..self.len) |i| {
            const ms = self.get(i).frame_ms;
            sorted[i] = ms;
            sum += ms;
            min = @min(min, ms);
            if (ms >= self.get(worst).frame_ms) worst = i;
        }
        const slice = sorted[0..self.len];
        std.mem.sort(f32, slice, {}, std.sort.desc(f32));
        const slowest = @max(1, self.len / 100);
        var slow_sum: f32 = 0;
        for (slice[0..slowest]) |ms| slow_sum += ms;
        const slow_avg = slow_sum / @as(f32, @floatFromInt(slowest));
        return .{
            .last_ms = self.get(self.len - 1).frame_ms,
            .avg_ms = sum / @as(f32, @floatFromInt(self.len)),
            .min_ms = min,
            .max_ms = slice[0],
            .low_1_fps = if (slow_avg > 0) 1000 / slow_avg else 0,
            .worst = worst,
        };
    }
};

test "History wraps and keeps the newest samples" {
    var h: History = .{};
    for (0..History.capacity + 10) |i| h.push(.{
        .frame_ms = @floatFromInt(i),
        .cpu = @splat(0),
        .gpu = null,
    });
    try std.testing.expectEqual(History.capacity, h.len);
    try std.testing.expectEqual(@as(f32, 10), h.get(0).frame_ms);
    try std.testing.expectEqual(
        @as(f32, History.capacity + 9),
        h.get(History.capacity - 1).frame_ms,
    );
    h.paused = true;
    h.push(.{
        .frame_ms = 999,
        .cpu = @splat(0),
        .gpu = null,
    });
    try std.testing.expectEqual(
        @as(f32, History.capacity + 9),
        h.get(History.capacity - 1).frame_ms,
    );
}

test "History stats find the worst frame and the 1% low" {
    var h: History = .{};
    for (0..200) |i| h.push(.{
        .frame_ms = if (i == 50) 40 else if (i == 120) 20 else 10,
        .cpu = @splat(0),
        .gpu = null,
    });
    const s = h.stats().?;
    try std.testing.expectEqual(@as(usize, 50), s.worst);
    try std.testing.expectEqual(@as(f32, 40), s.max_ms);
    try std.testing.expectEqual(@as(f32, 10), s.min_ms);
    // the slowest 2 frames average 30 ms
    try std.testing.expectApproxEqAbs(@as(f32, 1000.0 / 30.0), s.low_1_fps, 0.01);
}

test "PhaseTimer laps add up" {
    var t: PhaseTimer = .init(0);
    t.lap(.wait, 1 * std.time.ns_per_ms);
    t.lap(.update, 4 * std.time.ns_per_ms);
    t.lap(.wait, 5 * std.time.ns_per_ms);
    const cpu = t.take();
    try std.testing.expectEqual(@as(f32, 2), cpu[@backingInt(Phase.wait)]);
    try std.testing.expectEqual(@as(f32, 3), cpu[@backingInt(Phase.update)]);
    try std.testing.expectEqual(@as(f32, 0), t.take()[0]);
}
