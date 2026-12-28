//! What the third-person camera sees through: the blocks between it and what it looks at,
//! in a cone from the camera, so that no roof, tree or hill hides the player. Whole blocks
//! go, from the player's feet up, and only nearer than the player.
//!
//! The shaders do the same test for what they draw (assets/shaders/cutaway.glsl, with the
//! numbers from `uniforms`), so what the mouse points at (`View`) is what is seen there.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Pos = @Vector(3, f64);
const BlockId = @import("../world/block.zig").BlockId;

const Cutaway = @This();

/// how wide the cone opens: the tangent of the angle between its middle and its side
pub const full_slope = 0.35;
/// blocks this much nearer than what the camera looks at, or less, stay
const keep_near = 0.6;
/// how far out of the cone the middle of a block may be, so blocks close to the camera
/// don't reach into it
const block_radius = 0.87;

/// the camera
from: Pos = .{ 0, 0, 0 },
/// towards what it looks at, 1 long
axis: Vec3 = .{ 0, 0, -1 },
/// how far away that is
distance: f32 = 0,
/// of the cone, up to `full_slope`; 0 cuts nothing
slope: f32 = 0,
/// the layer of blocks at the player's feet, the lowest one cut
floor: i32 = 0,
/// the camera is inside a hill, whose inside is all it sees outside the cone
buried: bool = false,
/// no light from the sky comes to what it looks at, so nothing outside is to be seen
deep: bool = false,

/// Whether the block at `cell` isn't drawn, if it is one that is cut (`cuts`).
pub fn hides(self: *const Cutaway, cell: [3]i32) bool {
    if (self.slope <= 0 or cell[1] < self.floor) return false;
    const corner: Pos = @floatFromInt(@as(@Vector(3, i32), cell));
    const d: Vec3 = @floatCast(corner + @as(Pos, @splat(0.5)) - self.from);
    const along = math.dot(d, self.axis);
    if (along > self.distance - keep_near) return false;
    const aside = math.length(d - math.scale(self.axis, along));
    return aside < @max(along, 0) * self.slope + block_radius;
}

/// Water stays: it doesn't hide the player.
pub fn cuts(id: BlockId) bool {
    return id != .water;
}

/// `inner` without what is cut away.
pub fn View(comptime World: type) type {
    return struct {
        inner: World,
        cut: Cutaway,

        pub fn getBlock(self: @This(), x: i32, y: i32, z: i32) ?BlockId {
            const id = self.inner.getBlock(x, y, z) orelse return null;
            return if (cuts(id) and self.cut.hides(.{ x, y, z })) .air else id;
        }
    };
}

/// For the shaders; `VoxelPipeline.Scene` has the same fields.
pub const Uniforms = struct {
    /// xyz: `axis`, w: `slope`
    cut_axis: [4]f32 = .{ 0, 0, 0, 0 },
    /// xyz: where in its block the camera is, w: `distance`
    cut_from: [4]f32 = .{ 0, 0, 0, 0 },
    /// x: `floor` from the camera's block, y: 1 when `buried`, z: 1 when `deep`
    cut_floor: [4]f32 = .{ 0, 0, 0, 0 },
};

pub fn uniforms(self: *const Cutaway) Uniforms {
    const block = @floor(self.from);
    const inside: Vec3 = @floatCast(self.from - block);
    return .{
        .cut_axis = .{ self.axis[0], self.axis[1], self.axis[2], self.slope },
        .cut_from = .{ inside[0], inside[1], inside[2], self.distance },
        .cut_floor = .{
            @floatCast(@as(f64, @floatFromInt(self.floor)) - block[1]),
            if (self.buried) 1 else 0,
            if (self.deep) 1 else 0,
            0,
        },
    };
}

const testing = std.testing;

/// Looking level along +X at something 20 away, standing at the camera's height.
const level: Cutaway = .{
    .from = .{ 0.5, 1.5, 0.5 },
    .axis = .{ 1, 0, 0 },
    .distance = 20,
    .slope = full_slope,
    .floor = 0,
};

test "blocks in the cone go, but not behind the player, under them or to the side" {
    try testing.expect(level.hides(.{ 10, 1, 0 }));
    try testing.expect(level.hides(.{ 10, 0, 0 }));
    try testing.expect(!level.hides(.{ 10, -1, 0 }));
    try testing.expect(!level.hides(.{ 20, 1, 0 }));
    try testing.expect(!level.hides(.{ 25, 1, 0 }));
    // it gets wider towards the player
    try testing.expect(level.hides(.{ 18, 5, 0 }));
    try testing.expect(!level.hides(.{ 4, 5, 0 }));
    try testing.expect(!level.hides(.{ 10, 1, 8 }));
    var closed = level;
    closed.slope = 0;
    try testing.expect(!closed.hides(.{ 10, 1, 0 }));
}

test "far from the origin it is the same" {
    const off = [3]i32{ 9_000_000, 100, -9_000_000 };
    var far = level;
    far.from += @floatFromInt(@as(@Vector(3, i32), off));
    far.floor += off[1];
    for (0..22) |x| for (0..8) |y| for (0..8) |z| {
        const cell = [3]i32{ @intCast(x), @intCast(y), @intCast(z) };
        const there = [3]i32{ cell[0] + off[0], cell[1] + off[1], cell[2] + off[2] };
        try testing.expectEqual(level.hides(cell), far.hides(there));
    };
    try testing.expectEqual(level.uniforms(), far.uniforms());
}

test "the mouse passes through what is cut, but not through water" {
    const Filled = struct {
        id: BlockId,

        pub fn getBlock(self: @This(), _: i32, _: i32, _: i32) ?BlockId {
            return self.id;
        }
    };
    const stone: View(Filled) = .{ .inner = .{ .id = .stone }, .cut = level };
    try testing.expectEqual(.air, stone.getBlock(10, 1, 0).?);
    try testing.expectEqual(.stone, stone.getBlock(22, 1, 0).?);
    const water: View(Filled) = .{ .inner = .{ .id = .water }, .cut = level };
    try testing.expectEqual(.water, water.getBlock(10, 1, 0).?);
}

test "the shaders have the same numbers" {
    const shader = try @import("../gfx/shader_source.zig").read("cutaway.glsl");
    defer testing.allocator.free(shader);
    inline for (.{
        std.fmt.comptimePrint("const float cut_keep_near = {d};", .{keep_near}),
        std.fmt.comptimePrint("const float cut_block_radius = {d};", .{block_radius}),
    }) |line| try testing.expect(std.mem.indexOf(u8, shader, line) != null);
}
