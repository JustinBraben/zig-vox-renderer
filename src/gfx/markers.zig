//! Marks on the ground for where the player was told to walk: a dashed line whose
//! dashes drift towards its end, and a ring at each stop. Flat triangles in a sprite
//! batch, relative to the camera.

const std = @import("std");
const sprites = @import("sprites.zig");
const Batch = sprites.Batch;
const Pos = @Vector(3, f64);

/// blocks, along the line
const dash = 0.5;
const period = 1.0;
/// how fast the dashes move, blocks per second
const drift = 0.7;
/// how far over the ground the marks are, so they don't z-fight with it
const lift = 0.06;
/// the longest line drawn, from its end
const max_dashes = 400;

pub const Style = struct {
    /// half the line's width, in blocks
    half_width: f32,
    color: u32,
};

/// A dashed line along the ground from `from` to `to` (points on the ground), `time`
/// seconds into the drift. The dashes are laid out from the end, so the start moving
/// along, with the player, doesn't move them.
pub fn line(
    batch: *Batch,
    world: anytype,
    camera: Pos,
    from: Pos,
    to: Pos,
    style: Style,
    time: f64,
) void {
    const dx = from[0] - to[0];
    const dz = from[2] - to[2];
    const length = @sqrt(dx * dx + dz * dz);
    if (length < 0.1) return;
    // away from the end
    const way: Pos = .{ dx / length, 0, dz / length };
    const half: f64 = style.half_width;
    const side: Pos = .{ -way[2] * half, 0, way[0] * half };
    var y = to[1];
    // smaller as time goes on: towards the end
    var at = -@mod(time * drift, period);
    for (0..max_dashes) |_| {
        if (at >= length) break;
        const near = @max(at, 0);
        const far = @min(at + dash, length);
        at += period;
        if (far <= near) continue;
        const a = to + way * @as(Pos, @splat(near));
        const b = to + way * @as(Pos, @splat(far));
        const ya = groundAt(world, a[0], y, a[2]);
        const yb = groundAt(world, b[0], ya, b[2]);
        y = yb;
        const top = @max(ya, yb) + lift;
        const p: Pos = .{ a[0], top, a[2] };
        const q: Pos = .{ b[0], top, b[2] };
        batch.quad(.{
            @as(@Vector(3, f32), @floatCast(p - side - camera)),
            @as(@Vector(3, f32), @floatCast(p + side - camera)),
            @as(@Vector(3, f32), @floatCast(q + side - camera)),
            @as(@Vector(3, f32), @floatCast(q - side - camera)),
        }, sprites.no_texture, style.color);
    }
}

/// A flat ring of `radius` blocks on the ground around `center`.
pub fn ring(batch: *Batch, camera: Pos, center: Pos, radius: f32, style: Style) void {
    const segments = 24;
    const middle: @Vector(3, f32) = @floatCast(center + Pos{ 0, lift, 0 } - camera);
    const inner = radius - style.half_width;
    const outer = radius + style.half_width;
    for (0..segments) |i| {
        const a = @as(f32, @floatFromInt(i)) * std.math.tau / segments;
        const b = @as(f32, @floatFromInt(i + 1)) * std.math.tau / segments;
        const from: @Vector(3, f32) = .{ @cos(a), 0, @sin(a) };
        const to: @Vector(3, f32) = .{ @cos(b), 0, @sin(b) };
        batch.quad(.{
            middle + from * @as(@Vector(3, f32), @splat(inner)),
            middle + from * @as(@Vector(3, f32), @splat(outer)),
            middle + to * @as(@Vector(3, f32), @splat(outer)),
            middle + to * @as(@Vector(3, f32), @splat(inner)),
        }, sprites.no_texture, style.color);
    }
}

/// Adds the vertices of `range` again, `alpha` opaque; returns the copy.
pub fn faded(batch: *Batch, range: sprites.Range, alpha: u8) sprites.Range {
    const first = batch.len;
    const n = @min(range.count, batch.vertices.len - first);
    for (batch.vertices[range.first..][0..n], batch.vertices[first..][0..n]) |from, *to| {
        to.* = from;
        to.color = sprites.withAlpha(from.color, alpha);
    }
    batch.len += @intCast(n);
    return batch.since(first);
}

/// The height of the ground at (x, z), looked for up and down from `y`: trees don't
/// count, so a line goes on under them. `y` when there is none, or it isn't loaded.
fn groundAt(world: anytype, x: f64, y: f64, z: f64) f64 {
    const bx: i32 = @intFromFloat(@floor(x));
    const bz: i32 = @intFromFloat(@floor(z));
    const start: i32 = @intFromFloat(@floor(y + 1e-3));
    var by = start;
    const search = 64;
    if (isGround(world, bx, by, bz)) {
        for (0..search) |_| {
            by += 1;
            if (!isGround(world, bx, by, bz)) return @floatFromInt(by);
        }
    } else for (0..search) |_| {
        if (isGround(world, bx, by - 1, bz)) return @floatFromInt(by);
        by -= 1;
    }
    return y;
}

fn isGround(world: anytype, x: i32, y: i32, z: i32) bool {
    const id = world.getBlock(x, y, z) orelse return false;
    return switch (id) {
        .log, .leaves, .palm_log, .palm_fronds => false,
        else => id.isSolid(),
    };
}

const testing = std.testing;
const BlockId = @import("../world/block.zig").BlockId;

/// Ground below y = 0, a block higher from x = 5 on, and a tree at x = 2.
const TestWorld = struct {
    pub fn getBlock(_: TestWorld, x: i32, y: i32, _: i32) ?BlockId {
        if (y < 0 or (x >= 5 and y < 1)) return .stone;
        return if (x == 2 and y < 6) .log else .air;
    }
};

fn testLine(storage: []sprites.Vertex, time: f64) Batch {
    var batch: Batch = .{ .vertices = storage };
    line(
        &batch,
        TestWorld{},
        .{ 0, 0, 0 },
        .{ 0.5, 0, 0.5 },
        .{ 9.5, 1, 0.5 },
        .{ .half_width = 0.1, .color = sprites.white },
        time,
    );
    return batch;
}

test "the line follows the ground, under trees, between its ends" {
    var storage: [600]sprites.Vertex = undefined;
    const batch = testLine(&storage, 0);
    // 9 blocks of a dash each
    try testing.expectEqual(9 * 6, batch.len);
    for (batch.vertices[0..batch.len]) |v| {
        try testing.expect(v.pos[0] >= 0.49 and v.pos[0] <= 9.51);
        const ground: f32 = if (v.pos[0] > 5.01) 1 else 0;
        if (v.pos[0] < 4.9 or v.pos[0] > 5.1) {
            try testing.expectApproxEqAbs(ground + lift, v.pos[1], 1e-4);
        }
    }
}

test "the dashes drift towards the end" {
    var storage: [2][600]sprites.Vertex = undefined;
    const before = testLine(&storage[0], 0);
    const after = testLine(&storage[1], 0.2);
    // the second dash from the end, at x = 9.5 - 1 and closer
    try testing.expectApproxEqAbs(8.5, before.vertices[6].pos[0], 1e-4);
    try testing.expectApproxEqAbs(8.5 + 0.2 * drift, after.vertices[6].pos[0], 1e-4);
}

test "a faded copy keeps the shape" {
    var storage: [600]sprites.Vertex = undefined;
    var batch: Batch = .{ .vertices = &storage };
    ring(&batch, .{ 0, 0, 0 }, .{ 0, 0, 0 }, 0.4, .{ .half_width = 0.05, .color = sprites.white });
    const range = batch.since(0);
    const copy = faded(&batch, range, 60);
    try testing.expectEqual(range.count, copy.count);
    try testing.expectEqual(storage[7].pos, storage[copy.first + 7].pos);
    try testing.expectEqual(sprites.withAlpha(sprites.white, 60), storage[copy.first].color);
}
