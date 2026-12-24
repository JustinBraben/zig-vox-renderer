//! What was heard of something over the network, at the host's times: the last few
//! values, for drawing it smoothly between them a moment in the past.

const std = @import("std");

/// The last `len` values of a `T`, oldest first, each at the host's time it was heard.
/// `lerp(a, b, t) T` blends two of them, `t` 0..1.
pub fn History(comptime T: type, comptime len: usize, comptime lerp: fn (T, T, f32) T) type {
    return struct {
        items: [len]Stamped = undefined,
        count: usize = 0,

        const Self = @This();
        pub const capacity = len;

        pub const Stamped = struct {
            time: i64,
            value: T,
        };

        /// Adds a value heard at `time`; one older than the newest is dropped.
        pub fn push(self: *Self, time: i64, value: T) void {
            if (self.count > 0 and time <= self.items[self.count - 1].time) return;
            if (self.count == len) {
                std.mem.copyForwards(Stamped, self.items[0 .. len - 1], self.items[1..]);
                self.count -= 1;
            }
            self.items[self.count] = .{ .time = time, .value = value };
            self.count += 1;
        }

        pub fn newest(self: *const Self) ?T {
            if (self.count == 0) return null;
            return self.items[self.count - 1].value;
        }

        /// The value at `time`, between the two heard around it; the oldest or newest
        /// one outside them.
        pub fn at(self: *const Self, time: i64) ?T {
            if (self.count == 0) return null;
            const items = self.items[0..self.count];
            if (time <= items[0].time) return items[0].value;
            for (items[0 .. items.len - 1], items[1..]) |a, b| {
                if (time > b.time) continue;
                const t: f32 = @floatCast(@as(f64, @floatFromInt(time - a.time)) /
                    @as(f64, @floatFromInt(b.time - a.time)));
                return lerp(a.value, b.value, t);
            }
            return items[items.len - 1].value;
        }
    };
}

/// Blends positions, for `History`.
pub fn lerpPos(a: [3]f64, b: [3]f64, t: f32) [3]f64 {
    var pos: [3]f64 = undefined;
    for (&pos, a, b) |*p, from, to| p.* = std.math.lerp(from, to, @as(f64, t));
    return pos;
}

/// Blends angles in degrees the short way round, for `History`.
pub fn lerpYaw(a: f32, b: f32, t: f32) f32 {
    const turn = @mod(b - a + 540, 360) - 180;
    return @mod(a + turn * t, 360);
}

const testing = std.testing;

fn lerpF(a: f32, b: f32, t: f32) f32 {
    return std.math.lerp(a, b, t);
}

test "values in between are blended, late ones dropped, the newest kept" {
    var h: History(f32, 4, lerpF) = .{};
    try testing.expectEqual(null, h.at(0));
    h.push(100, 0);
    h.push(200, 10);
    h.push(150, 99);
    try testing.expectEqual(0, h.at(50).?);
    try testing.expectApproxEqAbs(5, h.at(150).?, 1e-6);
    try testing.expectEqual(10, h.at(500).?);
    for (0..10) |i| h.push(300 + @as(i64, @intCast(i)), @floatFromInt(i));
    try testing.expectEqual(4, h.count);
    try testing.expectEqual(9, h.newest().?);
}

test "yaws turn the short way" {
    try testing.expectApproxEqAbs(0, lerpYaw(350, 10, 0.5), 1e-3);
    try testing.expectApproxEqAbs(180, lerpYaw(170, 190, 0.5), 1e-3);
}
