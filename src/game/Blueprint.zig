//! A structure planned in the third-person camera's blueprint mode: which block goes
//! where. Planning costs nothing; the player builds it from what they carry (`next`
//! picks the block to place, one at a time, for `Orders`).
//!
//! Kept with the world in blueprint.dat, little endian: "VOXB", u32 version, u32 count,
//! then per block i32 x, y, z and u16 item.

const std = @import("std");
const raycast = @import("../world.zig").raycast;
const BlockId = @import("../world.zig").BlockId;
const Game = @import("Game.zig");
const Orders = @import("Orders.zig");
const ItemId = @import("item.zig").ItemId;
const math = @import("../math.zig");
const Pos = @Vector(3, f64);

const Blueprint = @This();

pub const capacity = 1024;
/// more kinds of block than there are, for `needs`
pub const max_kinds = @typeInfo(ItemId).@"enum".field_names.len;
/// the longest side of a dragged rectangle
pub const max_side = 32;

const magic = "VOXB";
const version = 1;

pub const Entry = struct {
    item: ItemId,
    /// it couldn't be placed the last time it was tried
    blocked: bool = false,
};

const Map = std.AutoHashMapUnmanaged([3]i32, Entry);

allocator: std.mem.Allocator,
blocks: Map = .empty,
/// whether the player is building it
building: bool = false,

pub fn init(allocator: std.mem.Allocator) Blueprint {
    return .{ .allocator = allocator };
}

pub fn deinit(self: *Blueprint) void {
    self.blocks.deinit(self.allocator);
}

pub fn clear(self: *Blueprint) void {
    self.blocks.clearRetainingCapacity();
    self.building = false;
}

pub fn count(self: *const Blueprint) usize {
    return self.blocks.count();
}

pub fn get(self: *const Blueprint, cell: [3]i32) ?Entry {
    return self.blocks.get(cell);
}

/// Plans `item`, a block, at `cell`, in place of what was planned there. False when full.
pub fn put(self: *Blueprint, cell: [3]i32, item: ItemId) !bool {
    std.debug.assert(item.block() != null);
    if (self.count() >= capacity and !self.blocks.contains(cell)) return false;
    try self.blocks.put(self.allocator, cell, .{ .item = item });
    return true;
}

pub fn remove(self: *Blueprint, cell: [3]i32) bool {
    return self.blocks.remove(cell);
}

/// Starts building, trying again what couldn't be placed; or pauses it.
pub fn toggleBuilding(self: *Blueprint) void {
    self.building = !self.building and self.count() > 0;
    if (!self.building) return;
    var it = self.blocks.valueIterator();
    while (it.next()) |entry| entry.blocked = false;
}

/// The next block for the player to place: the lowest, then the nearest, of those with
/// something to attach to. Null when there is none, which ends the building; what's left
/// is `blocked`. Blocks that are there already are taken off the plan.
pub fn next(self: *Blueprint, world: anytype, game: *const Game) ?Orders.Order {
    const pos = game.bodyConst().motion.position;
    var best: ?[3]i32 = null;
    var best_distance: f64 = 0;
    // removing while walking a hash map isn't allowed
    var built: [64][3]i32 = undefined;
    var built_count: usize = 0;
    var it = self.blocks.iterator();
    while (it.next()) |planned| {
        const cell = planned.key_ptr.*;
        const entry = planned.value_ptr;
        const there = world.getBlock(cell[0], cell[1], cell[2]);
        if (there != null and there.? == entry.item.block().?) {
            if (built_count < built.len) {
                built[built_count] = cell;
                built_count += 1;
            }
            continue;
        }
        if (entry.blocked) continue;
        switch (game.checkBuild(world, cell, entry.item)) {
            .ok, .too_far, .in_player => {},
            .occupied, .no_item => {
                entry.blocked = true;
                continue;
            },
            // perhaps once its neighbors are built
            .no_support => continue,
        }
        const dx = @as(f64, @floatFromInt(cell[0])) + 0.5 - pos[0];
        const dz = @as(f64, @floatFromInt(cell[2])) + 0.5 - pos[2];
        const distance = dx * dx + dz * dz;
        if (best) |b| {
            if (cell[1] > b[1]) continue;
            if (cell[1] == b[1]) {
                if (distance > best_distance) continue;
                if (distance == best_distance and !std.mem.lessThan(i32, &cell, &b)) continue;
            }
        }
        best = cell;
        best_distance = distance;
    }
    for (built[0..built_count]) |cell| _ = self.remove(cell);

    const cell = best orelse {
        self.building = false;
        var left = self.blocks.valueIterator();
        while (left.next()) |entry| entry.blocked = true;
        return null;
    };
    return .{ .place = .{
        .cell = cell,
        .item = self.blocks.get(cell).?.item,
        .planned = true,
    } };
}

/// An order from `next` ended: the block is built, or couldn't be.
pub fn ended(self: *Blueprint, cell: [3]i32, done: bool) void {
    if (done) {
        _ = self.remove(cell);
    } else if (self.blocks.getPtr(cell)) |entry| entry.blocked = true;
}

/// How many of one block the plan takes.
pub const Need = struct { item: ItemId, count: u32 };

/// What the plan takes, in the order of the item ids, as many kinds as `buf` holds.
pub fn needs(self: *const Blueprint, buf: []Need) []Need {
    var len: usize = 0;
    var it = self.blocks.valueIterator();
    outer: while (it.next()) |entry| {
        for (buf[0..len]) |*need| if (need.item == entry.item) {
            need.count += 1;
            continue :outer;
        };
        if (len == buf.len) continue;
        buf[len] = .{ .item = entry.item, .count = 1 };
        len += 1;
    }
    std.mem.sort(Need, buf[0..len], {}, struct {
        fn before(_: void, a: Need, b: Need) bool {
            return @backingInt(a.item) < @backingInt(b.item);
        }
    }.before);
    return buf[0..len];
}

/// The mouse dragged over a plane of blocks: a line or a rectangle to plan, or to take
/// off the plan.
pub const Drag = struct {
    /// what to plan; null takes blocks off
    item: ?ItemId,
    start: [3]i32,
    end: [3]i32,
    /// the axis across the plane: that of the face first clicked
    axis: usize,
    /// where the face is on it, so the mouse staying still stays on the same block
    plane: f64,

    /// From the block `start`, clicked on the face with `normal`: its own face, or
    /// (`against`) that of the block next to it.
    pub fn init(item: ?ItemId, start: [3]i32, normal: [3]i32, against: bool) Drag {
        var axis: usize = 1;
        for (normal, 0..) |n, i| if (n != 0) {
            axis = i;
        };
        const far_side = (normal[axis] > 0) != against;
        return .{
            .item = item,
            .start = start,
            .end = start,
            .axis = axis,
            .plane = @floatFromInt(start[axis] + @intFromBool(far_side)),
        };
    }

    /// Moves the end to where the mouse's ray meets the plane, if it does.
    pub fn moveTo(self: *Drag, origin: Pos, dir: math.Vec3) void {
        const from: [3]f64 = origin;
        const way: [3]f32 = dir;
        if (@abs(way[self.axis]) < 1e-4) return;
        const t = (self.plane - from[self.axis]) / way[self.axis];
        if (t <= 0 or t > 1000) return;
        for (0..3) |i| {
            if (i == self.axis) continue;
            const v: i32 = @intFromFloat(@floor(from[i] + t * way[i]));
            self.end[i] = std.math.clamp(
                v,
                self.start[i] - (max_side - 1),
                self.start[i] + (max_side - 1),
            );
        }
    }

    /// Whether `cell` is in the rectangle.
    pub fn covers(self: Drag, cell: [3]i32) bool {
        for (cell, self.start, self.end) |v, a, b| {
            if (v < @min(a, b) or v > @max(a, b)) return false;
        }
        return true;
    }

    pub fn cells(self: Drag) Cells {
        var it: Cells = undefined;
        for (0..3) |i| {
            it.min[i] = @min(self.start[i], self.end[i]);
            it.max[i] = @max(self.start[i], self.end[i]);
        }
        it.at = it.min;
        it.over = false;
        return it;
    }

    pub const Cells = struct {
        min: [3]i32,
        max: [3]i32,
        at: [3]i32,
        over: bool,

        pub fn next(self: *Cells) ?[3]i32 {
            if (self.over) return null;
            const cell = self.at;
            for (0..3) |i| {
                self.at[i] += 1;
                if (self.at[i] <= self.max[i]) break;
                self.at[i] = self.min[i];
            } else self.over = true;
            return cell;
        }
    };
};

/// Whether a block can be planned at `cell`: only where nothing solid is.
pub fn free(world: anytype, cell: [3]i32) bool {
    return !world.isSolid(cell[0], cell[1], cell[2]);
}

/// Does what was dragged; false when some of it didn't fit.
pub fn apply(self: *Blueprint, world: anytype, drag: Drag) !bool {
    var fits = true;
    var it = drag.cells();
    while (it.next()) |cell| {
        if (drag.item) |item| {
            if (free(world, cell) and !try self.put(cell, item)) fits = false;
        } else _ = self.remove(cell);
    }
    return fits;
}

/// The world with the plan's blocks in it, for pointing at them.
pub fn Overlay(comptime World: type) type {
    return struct {
        world: World,
        blueprint: *const Blueprint,

        pub fn getBlock(self: @This(), x: i32, y: i32, z: i32) ?BlockId {
            if (self.blueprint.get(.{ x, y, z })) |entry| return entry.item.block();
            return self.world.getBlock(x, y, z);
        }
    };
}

pub fn encode(self: *const Blueprint, out: *std.ArrayList(u8)) !void {
    const gpa = self.allocator;
    try out.appendSlice(gpa, magic);
    try appendInt(gpa, out, u32, version);
    try appendInt(gpa, out, u32, @intCast(self.count()));
    var it = self.blocks.iterator();
    while (it.next()) |planned| {
        for (planned.key_ptr.*) |v| try appendInt(gpa, out, i32, v);
        try appendInt(gpa, out, u16, @backingInt(planned.value_ptr.item));
    }
}

fn appendInt(gpa: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(gpa, &bytes);
}

/// Replaces the plan with one `encode`d; empty when that fails.
pub fn decode(self: *Blueprint, data: []const u8) !void {
    self.clear();
    errdefer self.clear();
    var in: std.Io.Reader = .fixed(data);
    if (!std.mem.eql(u8, try in.takeArray(magic.len), magic)) return error.BadMagic;
    if (try in.takeInt(u32, .little) != version) return error.UnsupportedVersion;
    const total = try in.takeInt(u32, .little);
    if (total > capacity) return error.TooLarge;
    for (0..total) |_| {
        var cell: [3]i32 = undefined;
        for (&cell) |*v| v.* = try in.takeInt(i32, .little);
        const item = std.enums.fromInt(ItemId, try in.takeInt(u16, .little)) orelse
            return error.BadItem;
        if (item.block() == null) return error.BadItem;
        // far outside any world; coordinates next to it must not overflow
        for (cell) |v| if (@abs(v) > 1 << 30) return error.BadCell;
        _ = try self.put(cell, item);
    }
}

const testing = std.testing;
const TestWorld = Game.TestWorld;

fn testGame() !Game {
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    game.setPeaceful(true);
    game.setMode(.survival);
    game.seat().inventory = .{};
    return game;
}

test "dragging over the ground plans a rectangle, and taking it off again" {
    var world: TestWorld = .{};
    defer world.deinit();
    try world.setBlock(3, 0, 1, .stone);
    var plan: Blueprint = .init(testing.allocator);
    defer plan.deinit();

    var drag: Drag = .init(.planks, .{ 2, 0, 0 }, .{ 0, 1, 0 }, true);
    try testing.expectEqual(0, drag.plane);
    // straight down onto (5, 0, 2)
    drag.moveTo(.{ 5.5, 20, 2.5 }, .{ 0, -1, 0 });
    try testing.expect(try plan.apply(&world, drag));
    // but for the stone in the way
    try testing.expectEqual(4 * 3 - 1, plan.count());
    try testing.expect(plan.get(.{ 3, 0, 1 }) == null);
    try testing.expect(plan.get(.{ 5, 0, 2 }) != null);

    drag = .init(null, .{ 2, 0, 0 }, .{ 0, 1, 0 }, false);
    try testing.expectEqual(1, drag.plane);
    drag.moveTo(.{ 5.5, 20, 0.5 }, .{ 0, -1, 0 });
    _ = try plan.apply(&world, drag);
    try testing.expectEqual(4 * 2 - 1, plan.count());

    // no further than the longest side
    drag.moveTo(.{ 500.5, 20, 0.5 }, .{ 0, -1, 0 });
    try testing.expectEqual(2 + max_side - 1, drag.end[0]);
    // up a wall, x stays
    drag = .init(.planks, .{ 7, 0, 0 }, .{ -1, 0, 0 }, true);
    try testing.expectEqual(8, drag.plane);
    drag.moveTo(.{ 0, 3.5, 2.5 }, .{ 1, 0, 0 });
    try testing.expectEqual([3]i32{ 7, 3, 2 }, drag.end);
}

test "the plan holds only so many blocks" {
    var world: TestWorld = .{};
    defer world.deinit();
    var plan: Blueprint = .init(testing.allocator);
    defer plan.deinit();
    for (0..2) |y| {
        var drag: Drag = .init(.dirt, .{ 0, @intCast(y), 0 }, .{ 0, 1, 0 }, true);
        drag.end = .{ max_side - 1, @intCast(y), max_side - 1 };
        try testing.expectEqual(y == 0, try plan.apply(&world, drag));
    }
    try testing.expectEqual(capacity, plan.count());
}

test "planned blocks can be pointed at" {
    var world: TestWorld = .{};
    defer world.deinit();
    var plan: Blueprint = .init(testing.allocator);
    defer plan.deinit();
    _ = try plan.put(.{ 0, 5, 0 }, .glass);
    const overlay: Overlay(*const TestWorld) = .{ .world = &world, .blueprint = &plan };
    const hit = raycast.cast(overlay, .{ 0.5, 9.5, 0.5 }, .{ 0, -1, 0 }, 20).?;
    try testing.expectEqual([3]i32{ 0, 6, 0 }, hit.adjacent());
}

test "the lowest and nearest block with support comes first" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    game.seat().inventory.slots[0] = .of(.planks, 9);
    var plan: Blueprint = .init(testing.allocator);
    defer plan.deinit();
    _ = try plan.put(.{ 3, 1, 0 }, .planks);
    _ = try plan.put(.{ 6, 0, 0 }, .planks);
    _ = try plan.put(.{ 3, 0, 0 }, .planks);
    // nothing to attach to, and not carried
    _ = try plan.put(.{ 3, 9, 0 }, .planks);
    _ = try plan.put(.{ 2, 0, 0 }, .glass);
    plan.toggleBuilding();
    for ([_][3]i32{ .{ 3, 0, 0 }, .{ 6, 0, 0 }, .{ 3, 1, 0 } }) |want| {
        const order = plan.next(&world, &game).?;
        try testing.expectEqual(want, order.place.cell);
        try world.setBlock(want[0], want[1], want[2], .planks);
        plan.ended(want, true);
    }
    try testing.expectEqual(null, plan.next(&world, &game));
    try testing.expect(!plan.building);
    try testing.expectEqual(2, plan.count());
    try testing.expect(plan.get(.{ 3, 9, 0 }).?.blocked);
    try testing.expect(plan.get(.{ 2, 0, 0 }).?.blocked);
    // starting over tries them again
    plan.toggleBuilding();
    try testing.expect(!plan.get(.{ 2, 0, 0 }).?.blocked);
}

test "the player builds a small hut from their inventory" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    game.seat().inventory.slots[3] = .of(.planks, 40);
    game.seat().inventory.slots[30] = .of(.glass, 1);
    var plan: Blueprint = .init(testing.allocator);
    defer plan.deinit();
    // walls 5 by 4 and 2 high, with a door and a window
    for (0..2) |y| for (0..5) |x| for (0..4) |z| {
        if (x != 0 and x != 4 and z != 0 and z != 3) continue;
        if (x == 2 and z == 0) continue;
        const window = x == 4 and z == 1 and y == 1;
        const cell = [3]i32{ @intCast(x + 4), @intCast(y), @intCast(z) };
        _ = try plan.put(cell, if (window) .glass else .planks);
    };
    const total = plan.count();
    var buf: [4]Need = undefined;
    const need = plan.needs(&buf);
    try testing.expectEqual(2, need.len);
    try testing.expectEqual(total, need[0].count + need[1].count);

    plan.toggleBuilding();
    var orders: Orders = .{};
    var built: usize = 0;
    while (plan.next(&world, &game)) |order| {
        try testing.expect(orders.add(order));
        const done = try Orders.playOrders(&orders, &world, &game, 30);
        built += done;
        plan.ended(order.place.cell, done == 1);
    }
    try testing.expectEqual(total, built);
    try testing.expectEqual(0, plan.count());
    try testing.expectEqual(.glass, world.getBlock(8, 1, 1).?);
    try testing.expectEqual(0, game.seat().inventory.slots[30].count);
    try testing.expectEqual(40 - (total - 1), game.seat().inventory.slots[3].count);
}

test "a plan reads back the same, and a damaged one is an error" {
    var plan: Blueprint = .init(testing.allocator);
    defer plan.deinit();
    _ = try plan.put(.{ -5, 70, 1 << 20 }, .planks);
    _ = try plan.put(.{ 2, -3, 4 }, .chest);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try plan.encode(&data);

    var back: Blueprint = .init(testing.allocator);
    defer back.deinit();
    try back.decode(data.items);
    try testing.expectEqual(2, back.count());
    try testing.expectEqual(ItemId.planks, back.get(.{ -5, 70, 1 << 20 }).?.item);
    try testing.expectEqual(ItemId.chest, back.get(.{ 2, -3, 4 }).?.item);

    try testing.expectError(error.EndOfStream, back.decode(data.items[0 .. data.items.len - 1]));
    try testing.expectEqual(0, back.count());
    try testing.expectError(error.BadMagic, back.decode("nonsense"));
}
