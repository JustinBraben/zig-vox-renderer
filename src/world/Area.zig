//! The part of the world a game step sees: the chunk columns within `radius` of the
//! player's, from chunk `min_y` to `max_y`. The game only steps once all of it is
//! loaded, and sees the world through a `View` of it: outside, no blocks are loaded
//! (the generated terrain stands in for movement, as at the edge of the loaded world)
//! and there is no light. So what a step sees doesn't depend on how far the worker
//! threads have got, and a replay that loads the same area plays the same.

const std = @import("std");
const World = @import("World.zig");
const Chunk = @import("Chunk.zig");
const BlockId = @import("block.zig").BlockId;

const Area = @This();

/// the player's chunk column
column: [2]i32,
/// in chunk columns, around `column` (a square)
radius: u8,
/// the chunk layers, inclusive
min_y: i8,
max_y: i8,

/// The area around the player's `feet`.
pub fn around(feet: @Vector(3, f64), radius: u8, min_y: i8, max_y: i8) Area {
    const pos = Chunk.Pos.fromWorld(feet);
    return .{
        .column = .{ pos.x, pos.z },
        .radius = radius,
        .min_y = min_y,
        .max_y = max_y,
    };
}

pub fn containsChunk(self: Area, pos: Chunk.Pos) bool {
    const r: i32 = self.radius;
    return @abs(pos.x - self.column[0]) <= r and
        @abs(pos.z - self.column[1]) <= r and
        pos.y >= self.min_y and pos.y <= self.max_y;
}

pub fn containsBlock(self: Area, x: i32, y: i32, z: i32) bool {
    return self.containsChunk(Chunk.Pos.fromBlock(x, y, z));
}

/// Calls `f(ctx, pos)` for every chunk of the area, always in the same order.
fn forEach(self: Area, ctx: anytype, comptime f: anytype) !void {
    const r: i32 = self.radius;
    var y: i32 = self.min_y;
    while (y <= self.max_y) : (y += 1) {
        var z = self.column[1] - r;
        while (z <= self.column[1] + r) : (z += 1) {
            var x = self.column[0] - r;
            while (x <= self.column[0] + r) : (x += 1) try f(ctx, Chunk.Pos{ .x = x, .y = y, .z = z });
        }
    }
}

/// Whether every chunk of the area is in `world`.
pub fn loaded(self: Area, world: *const World) bool {
    const Check = struct {
        fn present(w: *const World, pos: Chunk.Pos) error{Missing}!void {
            if (!w.chunks.contains(pos)) return error.Missing;
        }
    };
    self.forEach(world, Check.present) catch return false;
    return true;
}

/// Generates the chunks of the area that `world` doesn't have yet, on this thread, in
/// a fixed order (for a replay; the game itself loads on its workers).
pub fn load(self: Area, world: *World) !void {
    const Gen = struct {
        fn gen(w: *World, pos: Chunk.Pos) !void {
            if (!w.chunks.contains(pos)) try w.generateChunk(pos);
        }
    };
    try self.forEach(world, Gen.gen);
}

/// `inner` (a `World`, or something that wraps one) as a step in `area` sees it. It
/// needs `getBlock`, `getLight`, `setBlock` and `generatedBlock(x, y, z) BlockId`.
pub fn View(comptime Inner: type) type {
    return struct {
        inner: Inner,
        area: Area,

        const Self = @This();

        pub fn getBlock(self: Self, x: i32, y: i32, z: i32) ?BlockId {
            if (!self.area.containsBlock(x, y, z)) return null;
            return self.inner.getBlock(x, y, z);
        }

        pub fn getLight(self: Self, x: i32, y: i32, z: i32) ?u8 {
            if (!self.area.containsBlock(x, y, z)) return null;
            return self.inner.getLight(x, y, z);
        }

        pub fn isSolid(self: Self, x: i32, y: i32, z: i32) bool {
            return self.blockOrTerrain(x, y, z).isSolid();
        }

        pub fn solidWidth(self: Self, x: i32, y: i32, z: i32) f32 {
            return self.blockOrTerrain(x, y, z).solidWidth();
        }

        pub fn isWater(self: Self, x: i32, y: i32, z: i32) bool {
            return self.blockOrTerrain(x, y, z) == .water;
        }

        /// Outside the area, nothing changes.
        pub fn setBlock(self: Self, x: i32, y: i32, z: i32, id: BlockId) !void {
            if (!self.area.containsBlock(x, y, z)) return;
            try self.inner.setBlock(x, y, z, id);
        }

        fn blockOrTerrain(self: Self, x: i32, y: i32, z: i32) BlockId {
            return self.getBlock(x, y, z) orelse self.inner.generatedBlock(x, y, z);
        }
    };
}

const testing = std.testing;

test "an area holds the columns around the player's, in its layers" {
    const area = around(.{ 40, 70, -1 }, 1, 0, 2);
    try testing.expectEqual([2]i32{ 1, -1 }, area.column);
    try testing.expect(area.containsBlock(0, 0, -32));
    try testing.expect(area.containsBlock(95, 95, 31));
    try testing.expect(!area.containsBlock(96, 0, 0));
    try testing.expect(!area.containsBlock(0, -1, 0));
    try testing.expect(!area.containsBlock(0, 96, 0));
    try testing.expect(!area.containsBlock(-1, 0, 0));
}

test "a view sees only its area: terrain for movement outside, no blocks or light" {
    var world = try World.init(testing.allocator, testing.io, 7);
    defer world.deinit();
    const area: Area = .{ .column = .{ 0, 0 }, .radius = 0, .min_y = 0, .max_y = 1 };
    try testing.expect(!area.loaded(&world));
    try area.load(&world);
    try testing.expect(area.loaded(&world));
    // one more chunk, outside the area, that the view doesn't see
    try world.generateChunk(.{ .x = 1, .y = 0, .z = 0 });
    try world.setBlock(40, 10, 5, .glass);

    const view: View(*World) = .{ .inner = &world, .area = area };
    try testing.expect(view.getBlock(5, 10, 5) != null);
    try testing.expect(view.getLight(5, 10, 5) != null);
    try testing.expectEqual(null, view.getBlock(40, 10, 5));
    try testing.expectEqual(null, view.getLight(40, 10, 5));
    try testing.expectEqual(world.generatedBlock(40, 10, 5).isSolid(), view.isSolid(40, 10, 5));
    // edits outside are dropped, inside they happen
    try view.setBlock(41, 10, 5, .glass);
    try testing.expect(world.getBlock(41, 10, 5).? != .glass);
    try view.setBlock(5, 60, 5, .glass);
    try testing.expectEqual(BlockId.glass, world.getBlock(5, 60, 5).?);
}
