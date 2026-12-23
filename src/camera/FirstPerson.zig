//! The first-person camera: the mouse turns the player's eye, and the world is drawn
//! from it, or from a few blocks behind or in front of the player.

const std = @import("std");
const math = @import("../math.zig");
const raycast = @import("../world/raycast.zig");
const Camera = @import("Camera.zig");

/// how far the camera is from the eye when behind or in front of the player
const distance = 4.0;

/// Turns the player's `eye` by a mouse delta (in pixels).
pub fn look(eye: *Camera, dx: f32, dy: f32, sensitivity: f32) void {
    eye.yaw = @mod(eye.yaw + dx * sensitivity, 360);
    eye.pitch = std.math.clamp(eye.pitch - dy * sensitivity, -89, 89);
}

pub const Side = enum { behind, front };

/// The camera `distance` behind the player's `eye` (or in front, looking back at them),
/// closer where a block is in the way.
pub fn outside(world: anytype, eye: Camera, side: Side) Camera {
    var view = eye;
    if (side == .front) {
        view.yaw = @mod(eye.yaw + 180, 360);
        view.pitch = -eye.pitch;
    }
    const back = -view.forward();
    var away: f32 = distance;
    if (raycast.cast(world, eye.position, back, distance)) |hit| {
        away = @max(hit.distance - 0.25, 0);
    }
    view.position = eye.position + @as(@Vector(3, f64), @floatCast(math.scale(back, away)));
    return view;
}

const testing = std.testing;
const BlockId = @import("../world/block.zig").BlockId;

/// Stone from z = 3 on, air before it.
const WallWorld = struct {
    pub fn getBlock(_: WallWorld, _: i32, _: i32, z: i32) ?BlockId {
        return if (z >= 3) .stone else .air;
    }
};

test "looking up and down stops short of straight" {
    var eye: Camera = .{ .yaw = 350, .pitch = 0 };
    look(&eye, 200, -10_000, 0.1);
    try testing.expectApproxEqAbs(10, eye.yaw, 1e-3);
    try testing.expectEqual(89, eye.pitch);
}

test "a wall behind the player brings the camera closer" {
    // looking down -Z, so behind is +Z
    const eye: Camera = .{ .position = .{ 0.5, 0.5, 0.5 }, .yaw = 0, .pitch = 0 };
    const behind = outside(WallWorld{}, eye, .behind);
    try testing.expectApproxEqAbs(3 - 0.25, behind.position[2], 1e-4);
    const front = outside(WallWorld{}, eye, .front);
    try testing.expectApproxEqAbs(0.5 - distance, front.position[2], 1e-4);
    try testing.expectApproxEqAbs(180, front.yaw, 1e-4);
}
