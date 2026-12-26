//! Marks for what the player was told to do. On the ground, for where to walk: a dashed
//! line whose dashes drift towards its end, and a ring at each stop. On the blocks to
//! break and place: a tint, bold edges, and a dotted line from each to the next. Flat
//! triangles in a sprite batch, relative to the camera.

const std = @import("std");
const math = @import("../math.zig");
const sprites = @import("sprites.zig");
const Batch = sprites.Batch;
const Pos = @Vector(3, f64);
const Vec3 = math.Vec3;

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

/// How strongly the break order with `place` others before it is marked: 1 for the next
/// one, each later one a bit softer, never so soft that it's hard to see.
pub fn strength(place: usize) f32 {
    const softest = 0.3;
    const share = 0.82;
    return softest + (1 - softest) * std.math.pow(f32, share, @floatFromInt(place));
}

/// `color` (sRGB, 0..1), `alpha` opaque.
pub fn colorOf(color: [3]f32, alpha: f32) u32 {
    var bytes: [4]u8 = undefined;
    for (color ++ [1]f32{alpha}, &bytes) |v, *byte| {
        byte.* = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
    }
    return sprites.rgba(bytes[0], bytes[1], bytes[2], bytes[3]);
}

/// Half the size of the marks on a block `width` wide (`BlockId.width`): a little larger, so
/// they don't z-fight with its faces.
fn markHalf(width: f32) Vec3 {
    return .{ width / 2 + 0.002, 0.502, width / 2 + 0.002 };
}
/// the marks on blocks are drawn this share of the way closer to the camera: the same
/// on screen, but in front of the block from far away too
const closer = 0.002;

/// The faces of the box around `center` (relative to the camera) that face the camera,
/// indexed by axis and then by side: 0 for the negative one, 1 for the positive one.
fn facing(center: Vec3, half: Vec3) [3][2]bool {
    var out: [3][2]bool = undefined;
    for (&out, @as([3]f32, center), @as([3]f32, half)) |*sides, at, h| sides.* = .{
        at - h > 0,
        at + h < 0,
    };
    return out;
}

fn corner(center: Vec3, half: Vec3, axis: usize, along: f32, u: f32, v: f32) Vec3 {
    var offset: [3]f32 = undefined;
    offset[axis] = along;
    offset[(axis + 1) % 3] = u;
    offset[(axis + 2) % 3] = v;
    return center + @as(Vec3, offset) * half;
}

/// Covers the faces of a block that are turned to the camera; `center` is the middle of
/// the block, relative to the camera, and `width` its `BlockId.width`.
pub fn blockTint(batch: *Batch, center: Vec3, width: f32, color: u32) void {
    const near = splat(1 - closer);
    const half = markHalf(width);
    for (facing(center, half), 0..) |sides, axis| for (sides, [_]f32{ -1, 1 }) |shown, side| {
        if (!shown) continue;
        batch.quad(.{
            corner(center, half, axis, side, -1, -1) * near,
            corner(center, half, axis, side, 1, -1) * near,
            corner(center, half, axis, side, 1, 1) * near,
            corner(center, half, axis, side, -1, 1) * near,
        }, sprites.no_texture, color);
    };
}

/// The dark rim of the edges and dots, which keeps them visible on snow and sand.
const rim_color = [3]f32{ 0.05, 0.05, 0.08 };
const rim_share = 1.8;

/// Half the width of a block's edges `distance` blocks away: from some way off they are
/// as wide on screen however far they are.
fn edgeHalfWidth(distance: f32) f32 {
    return @max(0.014, distance * 0.002);
}

/// Draws the edges of a block that are turned to the camera, as strips that face it.
/// `center` is the middle of the block, relative to the camera, and `width` its
/// `BlockId.width`.
pub fn blockEdges(
    batch: *Batch,
    center: Vec3,
    width: f32,
    color: [3]f32,
    alpha: f32,
) void {
    const half = markHalf(width);
    const faces = facing(center, half);
    // all of the rim first, so it doesn't cover the edges where they meet
    for ([_]f32{ rim_share, 1 }, [_]u32{
        colorOf(rim_color, alpha * 0.7),
        colorOf(color, alpha),
    }) |wider, c| {
        for (0..3) |axis| for ([_]f32{ -1, 1 }, 0..) |u, ui| for ([_]f32{ -1, 1 }, 0..) |v, vi| {
            if (!faces[(axis + 1) % 3][ui] and !faces[(axis + 2) % 3][vi]) continue;
            strip(
                batch,
                corner(center, half, axis, -1, u, v),
                corner(center, half, axis, 1, u, v),
                wider,
                c,
            );
        };
    }
}

fn strip(batch: *Batch, a: Vec3, b: Vec3, wider: f32, color: u32) void {
    const across = math.cross(b - a, a + b);
    // seen end on
    if (math.length(across) < 1e-5) return;
    const side = math.normalize(across);
    const wa = edgeHalfWidth(math.length(a)) * wider;
    const wb = edgeHalfWidth(math.length(b)) * wider;
    const near = splat(1 - 2 * closer);
    batch.quad(.{
        (a - side * splat(wa)) * near,
        (a + side * splat(wa)) * near,
        (b + side * splat(wb)) * near,
        (b - side * splat(wb)) * near,
    }, sprites.no_texture, color);
}

/// blocks between dots, doubled until few enough are left and they don't touch
const dot_gap = 0.35;
const max_dots = 24;

fn dotRadius(distance: f32) f32 {
    return @max(0.045, distance * 0.0045);
}

/// A straight dotted line from `from` to `to`, `time` seconds into its drift towards
/// `to`. Like the dashes, the dots are laid out from the end.
pub fn dottedLine(
    batch: *Batch,
    camera: Pos,
    from: Pos,
    to: Pos,
    color: [3]f32,
    alpha: f32,
    time: f64,
) void {
    const d = from - to;
    const length = @sqrt(@reduce(.Add, d * d));
    if (length < 0.1) return;
    const way = d / @as(Pos, @splat(length));
    const far = math.length(@as(Vec3, @floatCast(to - camera)));
    var gap: f64 = dot_gap;
    while (gap * max_dots < length or gap < 3 * dotRadius(far)) gap *= 2;
    var at = gap - @mod(time * drift, gap);
    while (at < length) : (at += gap) {
        const middle: Vec3 = @floatCast(to + way * @as(Pos, @splat(at)) - camera);
        const radius = dotRadius(math.length(middle));
        dot(batch, middle, radius * 1.5, colorOf(rim_color, alpha * 0.7));
        dot(batch, middle, radius, colorOf(color, alpha));
    }
}

/// A hexagon that faces the camera.
fn dot(batch: *Batch, middle: Vec3, radius: f32, color: u32) void {
    if (math.length(middle) < 1e-3) return;
    const ahead = math.normalize(middle);
    const level: Vec3 = if (@abs(ahead[1]) > 0.99) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const right = math.normalize(math.cross(ahead, level));
    const up = math.cross(right, ahead);
    var points: [6][3]f32 = undefined;
    for (&points, 0..) |*point, i| {
        const angle = @as(f32, @floatFromInt(i)) * std.math.tau / 6.0;
        point.* = middle + right * splat(@cos(angle) * radius) + up * splat(@sin(angle) * radius);
    }
    batch.quad(.{ points[0], points[1], points[2], points[3] }, sprites.no_texture, color);
    batch.quad(.{ points[3], points[4], points[5], points[0] }, sprites.no_texture, color);
}

fn splat(v: f32) Vec3 {
    return @splat(v);
}

/// Adds the vertices of `range` again, with `share` of their alpha; returns the copy.
pub fn dimmed(batch: *Batch, range: sprites.Range, share: f32) sprites.Range {
    const copy = faded(batch, range, 0);
    for (batch.vertices[range.first..][0..copy.count], batch.vertices[copy.first..][0..copy.count]) |from, *to| {
        const alpha: f32 = @floatFromInt(from.color >> 24);
        to.color = sprites.withAlpha(from.color, @intFromFloat(@round(alpha * share)));
    }
    return copy;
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
    return id.isSolid() and !id.isTree();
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

test "later break orders are softer, but never hard to see" {
    try testing.expectEqual(1, strength(0));
    for (0..20) |i| try testing.expect(strength(i + 1) < strength(i));
    try testing.expect(strength(255) >= 0.3);
}

test "the tint covers the faces turned to the camera" {
    var storage: [100]sprites.Vertex = undefined;
    var batch: Batch = .{ .vertices = &storage };
    // below, ahead and to the right: the top, back and left faces show
    const center: Vec3 = .{ 4, -5, -6 };
    blockTint(&batch, center, 1, sprites.white);
    try testing.expectEqual(3 * 6, batch.len);
    var low: Vec3 = @splat(100);
    var high: Vec3 = @splat(-100);
    for (storage[0..batch.len]) |v| {
        low = @min(low, @as(Vec3, v.pos));
        high = @max(high, @as(Vec3, v.pos));
    }
    inline for (0..3) |i| {
        try testing.expectApproxEqAbs(center[i] - 0.5, low[i], 0.02);
        try testing.expectApproxEqAbs(center[i] + 0.5, high[i], 0.02);
    }
    // straight ahead, only one does
    batch.len = 0;
    blockTint(&batch, .{ 0, 0, -6 }, 1, sprites.white);
    try testing.expectEqual(6, batch.len);
}

test "edges get wider further away" {
    try testing.expect(edgeHalfWidth(60) > edgeHalfWidth(20));
    try testing.expectEqual(edgeHalfWidth(1), edgeHalfWidth(2));
    var storage: [200]sprites.Vertex = undefined;
    var batch: Batch = .{ .vertices = &storage };
    // the 9 edges of three faces, each with its rim
    blockEdges(&batch, .{ 4, -5, -6 }, 1, .{ 1, 1, 1 }, 1);
    try testing.expectEqual(2 * 9 * 6, batch.len);
}

test "the dots stay between the ends and drift to the last" {
    var storage: [2][2000]sprites.Vertex = undefined;
    const camera: Pos = .{ 0, 5, 5 };
    var lens: [2]u32 = undefined;
    for (&storage, &lens, [_]f64{ 0, 0.1 }) |*vertices, *len, time| {
        var batch: Batch = .{ .vertices = vertices };
        dottedLine(&batch, camera, .{ 0, 0, 0 }, .{ 4, 0, 0 }, .{ 1, 1, 1 }, 1, time);
        len.* = batch.len;
        try testing.expect(batch.len > 0);
        for (vertices[0..batch.len]) |v| try testing.expect(v.pos[0] > -0.1 and v.pos[0] < 4.1);
    }
    try testing.expectApproxEqAbs(
        storage[0][0].pos[0] + 0.1 * drift,
        storage[1][0].pos[0],
        1e-2,
    );
    // however long, a line has only so many
    var batch: Batch = .{ .vertices = &storage[0] };
    dottedLine(&batch, camera, .{ 0, 0, 0 }, .{ 500, 0, 0 }, .{ 1, 1, 1 }, 1, 0);
    try testing.expect(batch.len <= max_dots * 24);
}

test "a dimmed copy keeps the differences in alpha" {
    var storage: [100]sprites.Vertex = undefined;
    var batch: Batch = .{ .vertices = &storage };
    blockTint(&batch, .{ 0, 0, -6 }, 1, colorOf(.{ 1, 1, 1 }, 0.8));
    blockTint(&batch, .{ 0, 0, -6 }, 1, colorOf(.{ 1, 1, 1 }, 0.4));
    const copy = dimmed(&batch, batch.since(0), 0.5);
    try testing.expectEqual(12, copy.count);
    try testing.expectEqual(102, storage[copy.first].color >> 24);
    try testing.expectEqual(51, storage[copy.first + 6].color >> 24);
}
