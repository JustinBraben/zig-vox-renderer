//! Where something that moves at the fixed physics rate is, where it was one step
//! before, and how fast it goes. The player's (and shades') `Player` body and dropped
//! items each keep one, and are drawn `interpolated` between the two positions.

const Pos = @Vector(3, f64);

const Motion = @This();

position: Pos,
/// `position` before the last step
prev_position: Pos,
/// blocks per second
velocity: Pos = .{ 0, 0, 0 },

/// At rest, or moving off at `velocity`, at `position`.
pub fn init(position: Pos, velocity: Pos) Motion {
    return .{
        .position = position,
        .prev_position = position,
        .velocity = velocity,
    };
}

/// Starts a step: the position now is the one before it.
pub fn startStep(self: *Motion) void {
    self.prev_position = self.position;
}

/// How far the last step went.
pub fn moved(self: Motion) Pos {
    return self.position - self.prev_position;
}

/// The position `alpha` (0..1) of the way from the one before the last step to now.
pub fn interpolated(self: Motion, alpha: f64) Pos {
    return self.prev_position + self.moved() * @as(Pos, @splat(alpha));
}

const testing = @import("std").testing;

test "a step moves on from the position before it" {
    var m: Motion = .init(.{ 1, 2, 3 }, .{ 0, 0, 0 });
    try testing.expectEqual(Pos{ 1, 2, 3 }, m.interpolated(0.5));
    m.startStep();
    m.position += .{ 2, 0, -4 };
    try testing.expectEqual(Pos{ 2, 0, -4 }, m.moved());
    try testing.expectEqual(Pos{ 1, 2, 3 }, m.interpolated(0));
    try testing.expectEqual(Pos{ 2, 2, 1 }, m.interpolated(0.5));
    try testing.expectEqual(Pos{ 3, 2, -1 }, m.interpolated(1));
}
