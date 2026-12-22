//! Measuring how long things take: a stopwatch, and conversions from nanoseconds.
//!
//! The frame's own time (`now_ns` in App.zig) isn't measured with this: it is read once
//! and passed along, so a whole frame agrees on it and tests can make it up.

const std = @import("std");

/// Time since `start`, on a clock that never goes back.
pub const Stopwatch = struct {
    io: std.Io,
    started: std.Io.Timestamp,

    pub fn start(io: std.Io) Stopwatch {
        return .{ .io = io, .started = .now(io, .awake) };
    }

    pub fn ns(self: Stopwatch) u64 {
        return @intCast(@max(self.started.untilNow(self.io, .awake).nanoseconds, 0));
    }

    pub fn ms(self: Stopwatch) f64 {
        return toMs(f64, self.ns());
    }
};

/// Nanoseconds (any integer) as milliseconds, in the float type `T`.
pub fn toMs(comptime T: type, ns: anytype) T {
    return @floatCast(@as(f64, @floatFromInt(ns)) / std.time.ns_per_ms);
}

/// The average time of each of `count` items, in microseconds; 0 without any.
pub fn perItemUs(total_ns: u64, count: u64) f64 {
    if (count == 0) return 0;
    return @as(f64, @floatFromInt(total_ns)) / @as(f64, @floatFromInt(count)) / std.time.ns_per_us;
}

test "toMs converts any integer to either float" {
    try std.testing.expectEqual(@as(f32, 1.5), toMs(f32, @as(u64, 1_500_000)));
    try std.testing.expectEqual(@as(f64, -2), toMs(f64, @as(i128, -2_000_000)));
}

test "perItemUs averages, and is 0 without items" {
    try std.testing.expectEqual(@as(f64, 2.5), perItemUs(10_000, 4));
    try std.testing.expectEqual(@as(f64, 0), perItemUs(10_000, 0));
}

test "a stopwatch never runs backwards" {
    const watch: Stopwatch = .start(std.testing.io);
    const first = watch.ns();
    try std.testing.expect(watch.ns() >= first);
    // started in the future, as if the clock had gone back
    var ahead = watch;
    ahead.started.nanoseconds += std.time.ns_per_hour;
    try std.testing.expectEqual(@as(u64, 0), ahead.ns());
}
