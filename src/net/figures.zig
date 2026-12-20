//! Other players, drawn as box figures the way shades are (game/Mobs.zig), in clothes.

const std = @import("std");
const math = @import("../math.zig");
const sprites = @import("../gfx.zig").sprites;
const Pose = @import("protocol.zig").Pose;

const skin = sprites.rgba(222, 178, 140, 255);
const shirt = sprites.rgba(52, 110, 190, 255);
const trousers = sprites.rgba(48, 52, 82, 255);
const hair = sprites.rgba(70, 48, 30, 255);
const eyes = sprites.rgba(30, 30, 40, 255);

/// Draws a player standing at `pose` (its feet), lit by `light.at(position)`.
pub fn draw(
    batch: *sprites.Batch,
    camera: @Vector(3, f64),
    pose: Pose,
    light: anytype,
) void {
    const p: @Vector(3, f64) = pose.pos;
    const origin: math.Vec3 = @floatCast(p - camera);
    const brightness = light.at(p + @Vector(3, f64){ 0, 1, 0 });
    const rad = std.math.degreesToRadians(pose.yaw);
    const forward = math.Vec3{ @sin(rad), 0, -@cos(rad) };
    const right = math.Vec3{ @cos(rad), 0, @sin(rad) };
    const Part = struct { half: [3]f32, at: [3]f32, color: u32 };
    const parts = [_]Part{
        .{ .half = .{ 0.11, 0.38, 0.11 }, .at = .{ -0.13, 0.38, 0 }, .color = trousers },
        .{ .half = .{ 0.11, 0.38, 0.11 }, .at = .{ 0.13, 0.38, 0 }, .color = trousers },
        .{ .half = .{ 0.25, 0.36, 0.13 }, .at = .{ 0, 1.12, 0 }, .color = shirt },
        .{ .half = .{ 0.09, 0.34, 0.09 }, .at = .{ -0.34, 1.12, 0 }, .color = shirt },
        .{ .half = .{ 0.09, 0.34, 0.09 }, .at = .{ 0.34, 1.12, 0 }, .color = shirt },
        .{ .half = .{ 0.2, 0.2, 0.2 }, .at = .{ 0, 1.68, 0 }, .color = skin },
        .{ .half = .{ 0.21, 0.06, 0.21 }, .at = .{ 0, 1.86, 0 }, .color = hair },
    };
    for (parts) |part| {
        const faces: [6]u32 = sprites.Faces.shaded(
            .{ .layers = @splat(sprites.no_texture), .colors = @splat(part.color) },
            sprites.face_shade,
            brightness,
        ).colors;
        batch.box(
            place(origin, right, forward, part.at),
            part.half,
            rad,
            @splat(sprites.no_texture),
            faces,
        );
    }
    // eyes on the front of the head, a little up or down with the pitch
    const look = std.math.clamp(pose.pitch / 90, -1, 1) * 0.05;
    for ([2]f32{ -0.08, 0.08 }) |side| {
        batch.box(
            place(origin, right, forward, .{ side, 1.7 + look, 0.205 }),
            .{ 0.035, 0.03, 0.01 },
            rad,
            @splat(sprites.no_texture),
            @splat(eyes),
        );
    }
}

fn place(origin: math.Vec3, right: math.Vec3, forward: math.Vec3, at: [3]f32) [3]f32 {
    const v = origin + math.scale(right, at[0]) + math.Vec3{ 0, at[1], 0 } +
        math.scale(forward, at[2]);
    return .{ v[0], v[1], v[2] };
}
