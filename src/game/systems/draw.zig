//! Draws the entities (entities.zig) as boxes and icons in a sprite batch: the dropped
//! items (Items.zig), the shades (Mobs.zig) and the villagers (Villagers.zig). These only read the registry.

const std = @import("std");
const math = @import("../../math.zig");
const figures = @import("../../net/figures.zig");
const skin = @import("../../gfx/skin.zig");
const sprites = @import("../../gfx.zig").sprites;
const entities = @import("../entities.zig");
const Registry = entities.Registry;
const Body = entities.Body;
const Shade = entities.Shade;
const Villager = entities.Villager;
const Health = entities.Health;
const Item = entities.Item;
const Lifetime = entities.Lifetime;
const half = @import("../Items.zig").half;

const Pos = @Vector(3, f64);

/// Adds the dropped items, then the shades, to `batch`, as `items` and `shades`.
pub fn all(
    registry: *const Registry,
    batch: *sprites.Batch,
    camera: Pos,
    alpha: f64,
    light: anytype,
) void {
    items(registry, batch, camera, alpha, light);
    shades(registry, batch, camera, alpha, light);
}

/// Adds the items to `batch` as cubes (or flat icons) relative to `camera`, `alpha` (0..1) of the way
/// from their previous step. `light.at(position) f32` gives each one's brightness.
pub fn items(
    registry: *const Registry,
    batch: *sprites.Batch,
    camera: Pos,
    alpha: f64,
    light: anytype,
) void {
    const dropped = registry.storageConst(Item);
    const lives = registry.storageConst(Lifetime);
    for (dropped.entities.items, dropped.values.items) |e, item| {
        const age = lives.getConst(e).?.age;
        const p = item.motion.interpolated(alpha);
        const bob = 0.05 * (1 + @sin(age * 2.5));
        const rel: @Vector(3, f32) = @floatCast(p - camera);
        const center = [3]f32{ rel[0], rel[1] + half + bob, rel[2] };
        const brightness = light.at(p);
        if (item.stack.item.block()) |id| {
            const faces = sprites.Faces.of(id).shaded(sprites.face_shade, brightness);
            if (id.isPlant()) {
                batch.flat(center, 1.6 * half, age * 1.2, faces.layers[0], faces.colors[2]);
            } else {
                batch.blockCube(id, center, half, age * 1.2, faces.layers, faces.colors);
            }
        } else if (item.stack.item.icon()) |tile| {
            batch.flat(
                center,
                1.6 * half,
                age * 1.2,
                @backingInt(tile),
                sprites.shade(sprites.white, brightness),
            );
        }
    }
}

const body_color = sprites.rgba(58, 52, 74, 255);
const head_color = sprites.rgba(70, 64, 90, 255);
const eye_color = sprites.rgba(140, 245, 255, 255);

/// A part of the model: half size, and its center from the feet (sideways to the right,
/// up, forward).
const Part = struct { half: [3]f32, at: [3]f32 };

/// Adds the shades to `batch` relative to `camera`, `alpha` (0..1) of the way from
/// their previous step. `light.at(position) f32` gives each one's brightness.
pub fn shades(
    registry: *const Registry,
    batch: *sprites.Batch,
    camera: Pos,
    alpha: f64,
    light: anytype,
) void {
    var it = registry.viewConst(.{ Body, Shade, Health });
    while (it.next()) |e| {
        const body = it.get(Body, e);
        const mob = it.get(Shade, e);
        const health = it.get(Health, e);
        const p = body.motion.interpolated(alpha);
        const origin: math.Vec3 = @floatCast(p - camera);
        const brightness = light.at(p + Pos{ 0, 1, 0 });
        const rad = std.math.degreesToRadians(mob.yaw);
        const forward = math.Vec3{ @sin(rad), 0, -@cos(rad) };
        const right = math.Vec3{ @cos(rad), 0, @sin(rad) };
        // legs and arms swing opposite ways while walking
        const swing = @sin(mob.stride * 2.2) * 0.18;
        const red: f32 = if (health.hurting()) 1 else 0;
        const parts = [_]struct { Part, u32 }{
            .{ .{ .half = .{ 0.11, 0.38, 0.11 }, .at = .{ -0.14, 0.38, swing } }, body_color },
            .{ .{ .half = .{ 0.11, 0.38, 0.11 }, .at = .{ 0.14, 0.38, -swing } }, body_color },
            .{ .{ .half = .{ 0.26, 0.36, 0.14 }, .at = .{ 0, 1.12, 0 } }, body_color },
            .{ .{ .half = .{ 0.09, 0.34, 0.09 }, .at = .{ -0.36, 1.1, -swing } }, body_color },
            .{ .{ .half = .{ 0.09, 0.34, 0.09 }, .at = .{ 0.36, 1.1, swing } }, body_color },
            .{ .{ .half = .{ 0.2, 0.2, 0.2 }, .at = .{ 0, 1.68, 0 } }, head_color },
        };
        for (parts) |entry| {
            const part, const color = entry;
            const tint = if (red > 0) sprites.rgba(200, 40, 40, 255) else color;
            const center = place(origin, right, forward, part.at);
            const faces: [6]u32 = sprites.Faces.shaded(
                .{ .layers = @splat(sprites.no_texture), .colors = @splat(tint) },
                sprites.face_shade,
                brightness,
            ).colors;
            batch.box(center, part.half, rad, @splat(sprites.no_texture), faces);
        }
        // glowing eyes, unlit so they show in the dark
        for ([2]f32{ -0.08, 0.08 }) |side| {
            const center = place(origin, right, forward, .{ side, 1.72, 0.205 });
            batch.box(
                center,
                .{ 0.045, 0.03, 0.01 },
                rad,
                @splat(sprites.no_texture),
                @splat(eye_color),
            );
        }
    }
}

/// Adds the villagers to `batch` as `shades` does, in the clothes `library` has for them.
pub fn villagers(
    registry: *const Registry,
    batch: *sprites.Batch,
    camera: Pos,
    alpha: f64,
    light: anytype,
    library: *const skin.Library,
) void {
    var it = registry.viewConst(.{ Body, Villager });
    while (it.next()) |e| {
        const own = it.get(Villager, e);
        const p = it.get(Body, e).motion.interpolated(alpha);
        const slot = skin.villagerSlot(own.who);
        figures.draw(
            batch,
            .world(@floatCast(p - camera), own.yaw),
            .{ .pitch = own.pitch, .walk = own.walk },
            .{
                .slot = slot,
                .model = library.skins[slot].model,
                .shell = &library.shells[slot],
            },
            light.at(p + Pos{ 0, 1, 0 }),
        );
    }
}

fn place(origin: math.Vec3, right: math.Vec3, forward: math.Vec3, at: [3]f32) [3]f32 {
    const v = origin + math.scale(
        right,
        at[0],
    ) + math.Vec3{ 0, at[1], 0 } + math.scale(
        forward,
        at[2],
    );
    return .{ v[0], v[1], v[2] };
}
