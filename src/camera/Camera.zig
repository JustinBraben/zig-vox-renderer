//! View orientation and position; the position follows the player's eye. It is
//! kept in f64 and everything is rendered relative to it, so precision holds up
//! far from the origin.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;

const Camera = @This();

pub const world_up: Vec3 = .{ 0, 1, 0 };
pub const near_plane = 0.05;

position: @Vector(3, f64) = .{ 0, 90, 0 },
/// degrees; 0 looks down -Z, increasing turns towards +X
yaw: f32 = 30,
/// degrees, clamped to +-89
pitch: f32 = -20,

pub fn forward(self: Camera) Vec3 {
    return math.fromDirection(self.yaw, self.pitch);
}

pub fn right(self: Camera) Vec3 {
    return math.normalize(math.cross(self.forward(), world_up));
}

/// The direction (1 long) seen at `x`, `y` in the picture: -1..1 from its left to its
/// right and from its top to its bottom.
pub fn ray(self: Camera, x: f32, y: f32, fov_deg: f32, aspect: f32) Vec3 {
    const ahead = self.forward();
    const side = self.right();
    const up = math.cross(side, ahead);
    const half = @tan(std.math.degreesToRadians(fov_deg) / 2);
    return math.normalize(ahead + math.scale(side, x * half * aspect) - math.scale(up, y * half));
}

/// View matrix with the camera at the origin (camera-relative rendering).
pub fn view(self: Camera) Mat4 {
    return Mat4.lookTo(.{ 0, 0, 0 }, self.forward(), world_up);
}

pub fn projection(fov_deg: f32, aspect: f32) Mat4 {
    return Mat4.perspectiveReverseZ(std.math.degreesToRadians(fov_deg), aspect, near_plane);
}

/// `p` relative to the camera, in f32.
pub fn relative(self: Camera, p: @Vector(3, f64)) Vec3 {
    return @floatCast(p - self.position);
}

test "a ray through the picture is drawn where it was cast" {
    const camera: Camera = .{ .yaw = 130, .pitch = -35 };
    const aspect = 16.0 / 9.0;
    const view_proj = projection(70, aspect).mul(camera.view());
    for ([_][2]f32{ .{ 0, 0 }, .{ 0.8, -0.5 }, .{ -1, 1 } }) |at| {
        const p = math.scale(camera.ray(at[0], at[1], 70, aspect), 20);
        const clip = view_proj.mulVec(.{ p[0], p[1], p[2], 1 });
        try std.testing.expectApproxEqAbs(at[0], clip[0] / clip[3], 1e-4);
        try std.testing.expectApproxEqAbs(at[1], clip[1] / clip[3], 1e-4);
    }
}
