//! A structure planned in the third-person camera's blueprint mode: which block goes
//! where, and which to dig out of the way. Planning costs nothing; the player builds it
//! from what they carry (`next` picks the block to dig or place, one at a time, for
//! `Orders`).
//!
//! Each block of the plan is an entity (entities.zig) with a `Planned`, and a `Clear`, a
//! `Place` or both, for a block to dig and then another to put there; and a `Blocked`
//! when that couldn't be done. This keeps the entity of each by its position.
//!
//! When the player runs out of a block, they take more from the chests nearby.
//!
//! A part of the plan or of the world can be copied (`copyFrom`), turned and planned
//! again elsewhere (`stamp`).
//!
//! Kept with the world in blueprint.dat, little endian: "VOXB", u32 version, u32 count,
//! then per block i32 x, y, z, u8 what is there (bit 0 a block to place, bit 1 one
//! to dig) and with bit 0 its u16 item; then the copy: u8 size x, y, z, u32 count, per block u8 x, y, z and u16 item.
//! Version 1 had only the blocks to place, without the u8.

const std = @import("std");
const raycast = @import("../world.zig").raycast;
const BlockId = @import("../world.zig").BlockId;
const Game = @import("Game.zig");
const Orders = @import("Orders.zig");
const Containers = @import("Containers.zig");
const pathfind = @import("pathfind.zig");
const ItemId = @import("item.zig").ItemId;
const math = @import("../math.zig");
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Pos = @Vector(3, f64);

const Blueprint = @This();

/// blocks to place or dig
pub const capacity = 4096;
/// more kinds of block than there are, for `needs`
pub const max_kinds = @typeInfo(ItemId).@"enum".field_names.len;
/// the longest side of what is dragged
pub const max_side = 32;

const magic = "VOXB";
const version = 2;

/// What a planned block's u8 in blueprint.dat says.
const Flags = packed struct(u8) {
    place: bool = false,
    clear: bool = false,
    _: u6 = 0,
};

/// Something to do at a block, as a component.
pub const Planned = struct { cell: [3]i32 };

/// A block of `item` is to go there.
pub const Place = struct { item: ItemId };

/// The block there is to be dug.
pub const Clear = struct {};

/// It couldn't be done the last time it was tried.
pub const Blocked = struct {};

/// the entity of each planned block, by its position
map: std.AutoHashMapUnmanaged([3]i32, Entity) = .empty,
/// whether the player is building it
building: bool = false,
/// what was last copied, kept until something else is
copy: Copy = .{},
/// chests found not to have something, since the building began
empty: std.ArrayList(Empty) = .empty,
/// whether the game knows what is in the chests. In a joined game only the host does, so
/// the player goes and looks
knows_chests: bool = true,

/// how far from the player chests are looked for (blocks, any way)
const chest_distance = 16;
/// the most taken out of a chest at once: two stacks, so other things fit too
const max_taken = 128;

const Empty = struct { cell: [3]i32, item: ItemId };

pub fn deinit(self: *Blueprint, allocator: std.mem.Allocator) void {
    self.map.deinit(allocator);
    self.copy.parts.deinit(allocator);
    self.empty.deinit(allocator);
}

pub fn clear(self: *Blueprint, registry: *Registry) void {
    var it = self.map.valueIterator();
    while (it.next()) |e| registry.destroy(e.*);
    self.map.clearRetainingCapacity();
    self.building = false;
    self.copy.parts.clearRetainingCapacity();
}

pub fn count(self: *const Blueprint) usize {
    return self.map.count();
}

/// What is planned at `cell`.
pub fn get(self: *const Blueprint, cell: [3]i32) ?Entity {
    return self.map.get(cell);
}

/// The block planned at `cell`.
pub fn itemAt(self: *const Blueprint, registry: *const Registry, cell: [3]i32) ?ItemId {
    const e = self.get(cell) orelse return null;
    const place = registry.storageConst(Place).getConst(e) orelse return null;
    return place.item;
}

/// Plans `item`, a block, at `cell`, in place of the one that was planned there. False
/// when full.
pub fn put(self: *Blueprint, registry: *Registry, cell: [3]i32, item: ItemId) !bool {
    std.debug.assert(item.block() != null);
    const e = try self.entityAt(registry, cell) orelse return false;
    errdefer self.drop(registry, e);
    if (registry.tryGet(Place, e)) |place| {
        place.item = item;
    } else _ = try registry.emplace(Place, e, .{ .item = item });
    return true;
}

/// Plans to dig the block at `cell`; what is to be placed there goes after. False when
/// full.
pub fn putClear(self: *Blueprint, registry: *Registry, cell: [3]i32) !bool {
    const e = try self.entityAt(registry, cell) orelse return false;
    errdefer self.drop(registry, e);
    if (!registry.has(Clear, e)) _ = try registry.emplace(Clear, e, .{});
    return true;
}

/// The entity for `cell`, to plan something new there: a new one if need be, or null when
/// the plan is full.
fn entityAt(self: *Blueprint, registry: *Registry, cell: [3]i32) !?Entity {
    if (self.get(cell)) |e| {
        _ = registry.remove(Blocked, e);
        return e;
    }
    if (self.count() >= capacity) return null;
    try self.map.ensureUnusedCapacity(registry.allocator, 1);
    const e = try registry.create();
    errdefer registry.destroy(e);
    _ = try registry.emplace(Planned, e, .{ .cell = cell });
    self.map.putAssumeCapacityNoClobber(cell, e);
    return e;
}

/// Takes `e` off the plan if there is nothing left to do there.
fn drop(self: *Blueprint, registry: *Registry, e: Entity) void {
    if (registry.has(Place, e) or registry.has(Clear, e)) return;
    _ = self.remove(registry, registry.get(Planned, e).cell);
}

/// Whether the block at `cell` is to be dug.
pub fn clears(self: *const Blueprint, registry: *const Registry, cell: [3]i32) bool {
    return registry.has(Clear, self.get(cell) orelse return false);
}

pub fn remove(self: *Blueprint, registry: *Registry, cell: [3]i32) bool {
    const kv = self.map.fetchRemove(cell) orelse return false;
    registry.destroy(kv.value);
    return true;
}

fn block(registry: *Registry, e: Entity) !void {
    if (!registry.has(Blocked, e)) _ = try registry.emplace(Blocked, e, .{});
}

/// Starts building, trying again what couldn't be placed; or pauses it.
pub fn toggleBuilding(self: *Blueprint, registry: *Registry) void {
    self.building = !self.building and self.count() > 0;
    if (!self.building) return;
    registry.storage(Blocked).clear();
    self.empty.clearRetainingCapacity();
}

/// The next block for the player to dig or place. All the digging comes first, from the
/// top down; then the lowest, then the nearest, of the blocks to place with something to
/// attach to, or a chest to take it from when it isn't carried. Null when there is none,
/// which ends the building; what's left is `Blocked`. What is done already is taken off
/// the plan. The plan is that of `game`.
pub fn next(self: *Blueprint, world: anytype, game: *Game) !?Orders.Order {
    const registry = &game.registry;
    if (try self.nextClear(world, game)) |cell| return .{ .dig = cell };
    while (try self.nextPlace(world, game)) |place| {
        const inventory = &game.seatConst().inventory;
        if (inventory.countOf(place.item) > 0) return .{ .place = place };
        if (self.chestWith(world, game, place.item)) |cell| return .{ .take = .{
            .cell = cell,
            .item = place.item,
            .count = if (game.seatConst().mode == .creative)
                1
            else
                @min(needed(registry, place.item), max_taken),
        } };
        var it = registry.view(.{Place});
        while (it.next()) |e| if (it.get(Place, e).item == place.item) try block(registry, e);
    }
    self.building = false;
    var left = registry.view(.{Planned});
    while (left.next()) |e| try block(registry, e);
    return null;
}

/// The next block to place, whether or not it's carried.
fn nextPlace(self: *Blueprint, world: anytype, game: *Game) !?Orders.Order.Place {
    const registry = &game.registry;
    const pos = game.bodyConst().motion.position;
    var best: ?Orders.Order.Place = null;
    var best_distance: f64 = 0;
    var it = registry.view(.{ Planned, Place });
    while (it.next()) |e| {
        const cell = it.get(Planned, e).cell;
        const item = it.get(Place, e).item;
        const there = world.getBlock(cell[0], cell[1], cell[2]);
        if (there != null and there.? == item.block().?) {
            _ = self.remove(registry, cell);
            continue;
        }
        if (registry.has(Blocked, e)) continue;
        switch (game.checkBuild(world, cell, item)) {
            .ok, .too_far, .in_player, .no_item => {},
            .occupied => {
                try block(registry, e);
                continue;
            },
            // perhaps once its neighbors are built
            .no_support => continue,
        }
        const distance = levelDistance(pos, cell);
        if (best) |b| if (!before(cell, distance, b.cell, best_distance)) continue;
        best = .{ .cell = cell, .item = item, .planned = true };
        best_distance = distance;
    }
    return best;
}

/// How many of `item` the plan still takes.
fn needed(registry: *const Registry, item: ItemId) u16 {
    var n: u16 = 0;
    for (registry.storageConst(Place).values.items) |place| {
        if (place.item == item) n += 1;
    }
    return n;
}

/// The nearest chest near the player that has `item`, or, in a joined game, may.
fn chestWith(self: *const Blueprint, world: anytype, game: *const Game, item: ItemId) ?[3]i32 {
    const feet = pathfind.cellAt(game.bodyConst().motion.position);
    var best: ?[3]i32 = null;
    var best_distance: f64 = std.math.inf(f64);
    if (self.knows_chests) {
        var it = game.containers.map.iterator();
        while (it.next()) |entry| {
            const cell = entry.key_ptr.*;
            for (cell, feet) |a, b| {
                if (@abs(@as(i64, a) - b) > chest_distance) break;
            } else self.nearerChest(world, game, item, cell, &best, &best_distance);
        }
        return best;
    }
    const side = 2 * chest_distance + 1;
    for (0..side) |x| for (0..side) |y| for (0..side) |z| {
        const from: @Vector(3, i32) = @intCast(@Vector(3, usize){ x, y, z });
        const cell = from + @as(@Vector(3, i32), feet) - @as(@Vector(3, i32), @splat(chest_distance));
        self.nearerChest(world, game, item, cell, &best, &best_distance);
    };
    return best;
}

/// Makes the chest at `cell` the `best` one for `item`, if it's one, nearer, and not
/// known to have none.
fn nearerChest(
    self: *const Blueprint,
    world: anytype,
    game: *const Game,
    item: ItemId,
    cell: [3]i32,
    best: *?[3]i32,
    best_distance: *f64,
) void {
    if (world.getBlock(cell[0], cell[1], cell[2]) != .chest) return;
    const distance = Game.cellDistance(game.bodyConst().motion.position, cell);
    if (distance > best_distance.*) return;
    if (distance == best_distance.*) {
        if (best.*) |b| if (!std.mem.lessThan(i32, &cell, &b)) return;
    }
    for (self.empty.items) |e| {
        if (e.item == item and std.meta.eql(e.cell, cell)) return;
    }
    if (self.knows_chests) {
        const e = game.containers.get(cell) orelse return;
        const chest = game.registry.storageConst(Containers.Chest).getConst(e) orelse return;
        for (chest.slots) |slot| {
            if (slot.count > 0 and slot.item == item) break;
        } else return;
    }
    best.* = cell;
    best_distance.* = distance;
}

/// The next block to dig: the highest, then the nearest.
fn nextClear(self: *Blueprint, world: anytype, game: *Game) !?[3]i32 {
    const registry = &game.registry;
    const pos = game.bodyConst().motion.position;
    var best: ?[3]i32 = null;
    var best_distance: f64 = 0;
    var it = registry.view(.{ Planned, Clear });
    while (it.next()) |e| {
        const cell = it.get(Planned, e).cell;
        if (world.getBlock(cell[0], cell[1], cell[2])) |id| if (!id.isTargetable()) {
            _ = registry.remove(Clear, e);
            self.drop(registry, e);
            continue;
        } else if (!clearable(id)) try block(registry, e);
        if (registry.has(Blocked, e)) continue;
        const distance = levelDistance(pos, cell);
        if (best) |b| {
            if (cell[1] < b[1]) continue;
            if (cell[1] == b[1] and !before(cell, distance, b, best_distance)) continue;
        }
        best = cell;
        best_distance = distance;
    }
    return best;
}

/// Whether a block may be marked to be dug: not what never breaks, nor what holds things.
fn clearable(id: BlockId) bool {
    return id.isTargetable() and id != .bedrock and Containers.Kind.of(id) == null;
}

/// How far `cell` is from `pos` on the level, squared.
fn levelDistance(pos: Pos, cell: [3]i32) f64 {
    const dx = @as(f64, @floatFromInt(cell[0])) + 0.5 - pos[0];
    const dz = @as(f64, @floatFromInt(cell[2])) + 0.5 - pos[2];
    return dx * dx + dz * dz;
}

/// Whether the block `a` is placed before `b`: the lower one, then the nearer.
fn before(a: [3]i32, a_distance: f64, b: [3]i32, b_distance: f64) bool {
    if (a[1] != b[1]) return a[1] < b[1];
    if (a_distance != b_distance) return a_distance < b_distance;
    return std.mem.lessThan(i32, &a, &b);
}

/// The order `was` ended, done or not: takes what's done off the plan, and marks what
/// couldn't be. It may not be from `next`; then this changes nothing, unless the plan was
/// to dig there too.
pub fn ended(self: *Blueprint, registry: *Registry, was: Orders.Order, done: bool) !void {
    const e = self.get(was.target());
    switch (was) {
        .walk => {},
        .dig => {
            const marked = e orelse return;
            if (!registry.has(Clear, marked)) return;
            if (!done) return block(registry, marked);
            _ = registry.remove(Clear, marked);
            self.drop(registry, marked);
        },
        .place => |p| {
            if (!p.planned) return;
            if (!done) return block(registry, e orelse return);
            _ = self.remove(registry, p.cell);
        },
        .take => |t| if (!done) {
            try self.empty.append(registry.allocator, .{ .cell = t.cell, .item = t.item });
        },
    }
}

/// How many of one block the plan takes.
pub const Need = struct { item: ItemId, count: u32 };

/// What the plan takes, in the order of the item ids, as many kinds as `buf` holds.
pub fn needs(registry: *const Registry, buf: []Need) []Need {
    var len: usize = 0;
    outer: for (registry.storageConst(Place).values.items) |entry| {
        for (buf[0..len]) |*need| if (need.item == entry.item) {
            need.count += 1;
            continue :outer;
        };
        if (len == buf.len) continue;
        buf[len] = .{ .item = entry.item, .count = 1 };
        len += 1;
    }
    std.mem.sort(Need, buf[0..len], {}, struct {
        fn less(_: void, a: Need, b: Need) bool {
            return @backingInt(a.item) < @backingInt(b.item);
        }
    }.less);
    return buf[0..len];
}

/// What a drag fills.
pub const Shape = enum {
    rectangle,
    /// as round as the sides of the drag let it be
    ellipse,
    /// from a side at the drag's start to a point at its end: up a wall, a gable
    triangle,

    pub fn next(self: Shape) Shape {
        return switch (self) {
            .rectangle => .ellipse,
            .ellipse => .triangle,
            .triangle => .rectangle,
        };
    }

    /// What it's called, with sides of the same length or not.
    pub fn name(self: Shape, equal: bool) []const u8 {
        return switch (self) {
            .rectangle => if (equal) "Square" else "Rectangle",
            .ellipse => if (equal) "Circle" else "Ellipse",
            .triangle => "Triangle",
        };
    }

    /// Whether the block `along` a side `width` blocks long and `up` from the start of
    /// one `height` long is in it.
    fn covers(self: Shape, along: i64, width: i64, up: i64, height: i64) bool {
        // from the middle, in half blocks
        const x = 2 * along + 1 - width;
        const y = 2 * up + 1 - height;
        return switch (self) {
            .rectangle => true,
            // its middle goes all the way, however thin it is
            .ellipse => @abs(x) <= 1 or @abs(y) <= 1 or
                x * x * height * height + y * y * width * width <= width * width * height * height,
            // never less than the middle, so that it does come to a point
            .triangle => @as(i64, @intCast(@abs(x))) * height <= @max(width * (height - up), height),
        };
    }
};

/// The mouse dragged over a plane of blocks: a line or a `Shape` to plan, or to take off
/// the plan.
pub const Drag = struct {
    does: Does,
    start: [3]i32,
    end: [3]i32,
    /// the axis across the plane: that of the face first clicked
    axis: usize,
    /// where the face is on it, so the mouse staying still stays on the same block
    plane: f64,
    shape: Shape = .rectangle,
    /// both sides as long as the longer one
    equal: bool = false,
    /// which way along `axis` is out of the face
    out: i32 = 1,
    /// how many more layers there are, out of the face, or into it (negative)
    depth: i32 = 0,

    pub const Does = union(enum) {
        place: ItemId,
        /// marks blocks to dig
        clear,
        /// takes blocks off the plan
        erase,
        copy,

        /// Whether the mouse wheel gives the drag a height.
        pub fn deep(self: Does) bool {
            return self == .copy or self == .clear;
        }
    };

    /// From the block `start`, clicked on the face with `normal`: its own face, or
    /// (`against`) that of the block next to it.
    pub fn init(does: Does, start: [3]i32, normal: [3]i32, against: bool) Drag {
        var axis: usize = 1;
        for (normal, 0..) |n, i| if (n != 0) {
            axis = i;
        };
        const far_side = (normal[axis] > 0) != against;
        return .{
            .does = does,
            .start = start,
            .end = start,
            .axis = axis,
            .plane = @floatFromInt(start[axis] + @intFromBool(far_side)),
            .out = if (normal[axis] < 0) -1 else 1,
        };
    }

    /// Adds layers by `notches` of the mouse wheel, up being out of the face.
    pub fn deepen(self: *Drag, notches: i32) void {
        const most = max_side - 1;
        self.depth = std.math.clamp(self.depth + std.math.clamp(notches, -most, most), -most, most);
        self.end[self.axis] = self.start[self.axis] + self.out * self.depth;
    }

    /// The lowest and the highest corner of the box around it.
    pub fn box(self: Drag) [2][3]i32 {
        const a: @Vector(3, i32) = self.start;
        const b: @Vector(3, i32) = self.end;
        return .{ @min(a, b), @max(a, b) };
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
        if (!self.equal) return;
        const u, const v = self.sides();
        const longest = @max(@abs(self.end[u] - self.start[u]), @abs(self.end[v] - self.start[v]));
        for ([_]usize{ u, v }) |i| {
            const side: i32 = @intCast(longest);
            self.end[i] = self.start[i] + if (self.end[i] < self.start[i]) -side else side;
        }
    }

    /// The axes of its two sides. The second is up, but on the ground, where it's z.
    fn sides(self: Drag) [2]usize {
        return switch (self.axis) {
            0 => .{ 2, 1 },
            1 => .{ 0, 2 },
            else => .{ 0, 1 },
        };
    }

    /// Whether `cell` is in the shape.
    pub fn covers(self: Drag, cell: [3]i32) bool {
        for (cell, self.start, self.end) |v, a, b| {
            if (v < @min(a, b) or v > @max(a, b)) return false;
        }
        const u, const v = self.sides();
        return self.shape.covers(
            @abs(cell[u] - self.start[u]),
            @abs(self.end[u] - self.start[u]) + 1,
            @abs(cell[v] - self.start[v]),
            @abs(self.end[v] - self.start[v]) + 1,
        );
    }

    pub fn cells(self: Drag) Cells {
        var it: Cells = undefined;
        it.min, it.max = self.box();
        it.at = it.min;
        it.over = false;
        it.drag = self;
        return it;
    }

    pub const Cells = struct {
        min: [3]i32,
        max: [3]i32,
        at: [3]i32,
        over: bool,
        drag: Drag,

        pub fn next(self: *Cells) ?[3]i32 {
            while (self.nextInBox()) |cell| if (self.drag.covers(cell)) return cell;
            return null;
        }

        fn nextInBox(self: *Cells) ?[3]i32 {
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

/// Whether a block can be planned at `cell`: only where nothing solid is, or what is
/// there is to be dug.
pub fn free(self: *const Blueprint, registry: *const Registry, world: anytype, cell: [3]i32) bool {
    return !world.isSolid(cell[0], cell[1], cell[2]) or self.clears(registry, cell);
}

/// Does what was dragged, but for a copy (`copyFrom`); false when some of it didn't fit.
pub fn apply(self: *Blueprint, registry: *Registry, world: anytype, drag: Drag) !bool {
    var fits = true;
    var it = drag.cells();
    while (it.next()) |cell| switch (drag.does) {
        .place => |item| if (self.free(registry, world, cell)) {
            if (!try self.put(registry, cell, item)) fits = false;
        },
        .clear => if (world.getBlock(cell[0], cell[1], cell[2])) |id| if (clearable(id)) {
            if (!try self.putClear(registry, cell)) fits = false;
        },
        .erase => _ = self.remove(registry, cell),
        .copy => unreachable,
    };
    return fits;
}

/// Blocks to plan again elsewhere.
pub const Copy = struct {
    /// how many blocks it is long, high and wide
    size: [3]u8 = @splat(0),
    parts: std.ArrayList(Part) = .empty,

    pub const Part = struct {
        /// from the lowest corner
        at: [3]u8,
        item: ItemId,
    };

    /// Turns it a quarter around, seen from above.
    pub fn turn(self: *Copy) void {
        for (self.parts.items) |*part| {
            const x, const y, const z = part.at;
            part.at = .{ self.size[2] - 1 - z, y, x };
        }
        std.mem.swap(u8, &self.size[0], &self.size[2]);
    }

    /// Where its lowest corner goes with the middle of its floor at `cell`.
    pub fn cornerAt(self: *const Copy, cell: [3]i32) [3]i32 {
        return .{ cell[0] - self.size[0] / 2, cell[1], cell[2] - self.size[2] / 2 };
    }
};

/// Where `part` of a copy goes with its lowest corner at `corner`.
pub fn partCell(corner: [3]i32, part: Copy.Part) [3]i32 {
    return @as(@Vector(3, i32), corner) + @as(@Vector(3, i32), part.at);
}

/// Copies what is planned or built in `drag`'s box, in place of the last copy: all but
/// air, water, bedrock and what grows wild. The copy is only as big as what is in it.
/// False, with the last copy kept, when there is nothing or too much.
pub fn copyFrom(self: *Blueprint, registry: *const Registry, world: anytype, drag: Drag) !bool {
    const gpa = registry.allocator;
    const Cell = @Vector(3, i32);
    var low: Cell = @splat(std.math.maxInt(i32));
    var high: Cell = @splat(std.math.minInt(i32));
    var parts: std.ArrayList(Copy.Part) = .empty;
    defer parts.deinit(gpa);
    var box = drag;
    box.shape = .rectangle;
    const corner: Cell = box.box()[0];
    var it = box.cells();
    while (it.next()) |cell| {
        const item = self.itemAt(registry, cell) orelse builtItem(world, cell) orelse continue;
        if (parts.items.len == capacity) return false;
        const at: Cell = @as(Cell, cell) - corner;
        try parts.append(gpa, .{ .at = toBytes(at), .item = item });
        low = @min(low, at);
        high = @max(high, at);
    }
    if (parts.items.len == 0) return false;
    for (parts.items) |*part| part.at = toBytes(@as(Cell, part.at) - low);
    self.copy.size = toBytes(high - low + @as(Cell, @splat(1)));
    std.mem.swap(std.ArrayList(Copy.Part), &self.copy.parts, &parts);
    return true;
}

fn toBytes(v: @Vector(3, i32)) [3]u8 {
    return @as(@Vector(3, u8), @intCast(v));
}

/// The item for the block of the world at `cell`, if it's one to copy.
fn builtItem(world: anytype, cell: [3]i32) ?ItemId {
    const id = world.getBlock(cell[0], cell[1], cell[2]) orelse return null;
    if (id == .air or id == .water or id == .bedrock or id.isPlant()) return null;
    const item: ItemId = .fromBlock(id);
    return if (item.block() != null) item else null;
}

/// Plans the copy with its lowest corner at `corner`, where nothing is in the way; false
/// when some of it didn't fit in the plan.
pub fn stamp(self: *Blueprint, registry: *Registry, world: anytype, corner: [3]i32) !bool {
    var fits = true;
    for (self.copy.parts.items) |part| {
        const cell = partCell(corner, part);
        if (!self.free(registry, world, cell)) continue;
        if (!try self.put(registry, cell, part.item)) fits = false;
    }
    return fits;
}

/// The world with the plan's blocks in it, for pointing at them. With `cleared`, those to
/// dig are gone already.
pub fn Overlay(comptime World: type) type {
    return struct {
        world: World,
        game: *const Game,
        cleared: bool,

        pub fn getBlock(self: @This(), x: i32, y: i32, z: i32) ?BlockId {
            const game = self.game;
            if (game.blueprint.itemAt(&game.registry, .{ x, y, z })) |item| return item.block();
            if (self.cleared and game.blueprint.clears(&game.registry, .{ x, y, z })) return .air;
            return self.world.getBlock(x, y, z);
        }
    };
}

pub fn encode(self: *const Blueprint, registry: *const Registry, out: *std.ArrayList(u8)) !void {
    const gpa = registry.allocator;
    try out.appendSlice(gpa, magic);
    try appendInt(gpa, out, u32, version);
    try appendInt(gpa, out, u32, @intCast(self.count()));
    var it = registry.viewConst(.{Planned});
    while (it.next()) |e| {
        for (it.get(Planned, e).cell) |v| try appendInt(gpa, out, i32, v);
        const place = registry.storageConst(Place).getConst(e);
        try out.append(gpa, @bitCast(Flags{
            .place = place != null,
            .clear = registry.has(Clear, e),
        }));
        if (place) |p| try appendInt(gpa, out, u16, @backingInt(p.item));
    }
    try out.appendSlice(gpa, &self.copy.size);
    try appendInt(gpa, out, u32, @intCast(self.copy.parts.items.len));
    for (self.copy.parts.items) |part| {
        try out.appendSlice(gpa, &part.at);
        try appendInt(gpa, out, u16, @backingInt(part.item));
    }
}

fn appendInt(gpa: std.mem.Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    try out.appendSlice(gpa, &bytes);
}

/// Replaces the plan with one `encode`d; empty when that fails.
pub fn decode(self: *Blueprint, registry: *Registry, data: []const u8) !void {
    self.clear(registry);
    errdefer self.clear(registry);
    var in: std.Io.Reader = .fixed(data);
    if (!std.mem.eql(u8, try in.takeArray(magic.len), magic)) return error.BadMagic;
    const from = try in.takeInt(u32, .little);
    if (from != 1 and from != version) return error.UnsupportedVersion;
    const total = try in.takeInt(u32, .little);
    if (total > capacity) return error.TooLarge;
    for (0..total) |_| {
        var cell: [3]i32 = undefined;
        for (&cell) |*v| v.* = try in.takeInt(i32, .little);
        // far outside any world; coordinates next to it must not overflow
        for (cell) |v| if (@abs(v) > 1 << 30) return error.BadCell;
        const flags: Flags = if (from == 1) .{ .place = true } else @bitCast(try in.takeByte());
        if (flags._ != 0 or !(flags.place or flags.clear)) return error.BadFlags;
        if (flags.place) _ = try self.put(registry, cell, try takeItem(&in));
        if (flags.clear) _ = try self.putClear(registry, cell);
    }
    if (from == 1) return;
    const copy = &self.copy;
    copy.size = (try in.takeArray(3)).*;
    for (copy.size) |side| if (side > max_side) return error.TooLarge;
    const parts = try in.takeInt(u32, .little);
    if (parts > capacity) return error.TooLarge;
    try copy.parts.ensureTotalCapacity(registry.allocator, parts);
    for (0..parts) |_| {
        const at = (try in.takeArray(3)).*;
        for (at, copy.size) |v, side| if (v >= side) return error.BadCell;
        copy.parts.appendAssumeCapacity(.{ .at = at, .item = try takeItem(&in) });
    }
}

fn takeItem(in: *std.Io.Reader) !ItemId {
    const item = std.enums.fromInt(ItemId, try in.takeInt(u16, .little)) orelse
        return error.BadItem;
    return if (item.block() != null) item else error.BadItem;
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
    var game = try testGame();
    defer game.deinit();
    const reg = &game.registry;
    const plan = &game.blueprint;

    var drag: Drag = .init(.{ .place = .planks }, .{ 2, 0, 0 }, .{ 0, 1, 0 }, true);
    try testing.expectEqual(0, drag.plane);
    // straight down onto (5, 0, 2)
    drag.moveTo(.{ 5.5, 20, 2.5 }, .{ 0, -1, 0 });
    try testing.expect(try plan.apply(reg, &world, drag));
    // but for the stone in the way
    try testing.expectEqual(4 * 3 - 1, plan.count());
    try testing.expect(plan.get(.{ 3, 0, 1 }) == null);
    try testing.expect(plan.get(.{ 5, 0, 2 }) != null);

    drag = .init(.erase, .{ 2, 0, 0 }, .{ 0, 1, 0 }, false);
    try testing.expectEqual(1, drag.plane);
    drag.moveTo(.{ 5.5, 20, 0.5 }, .{ 0, -1, 0 });
    _ = try plan.apply(reg, &world, drag);
    try testing.expectEqual(4 * 2 - 1, plan.count());

    // no further than the longest side
    drag.moveTo(.{ 500.5, 20, 0.5 }, .{ 0, -1, 0 });
    try testing.expectEqual(2 + max_side - 1, drag.end[0]);
    // up a wall, x stays
    drag = .init(.{ .place = .planks }, .{ 7, 0, 0 }, .{ -1, 0, 0 }, true);
    try testing.expectEqual(8, drag.plane);
    drag.moveTo(.{ 0, 3.5, 2.5 }, .{ 1, 0, 0 });
    try testing.expectEqual([3]i32{ 7, 3, 2 }, drag.end);
}

/// The rows of a drag of `shape` over `width` by `height` blocks of ground, '#' where it
/// is, the start's first.
fn drawn(buf: []u8, shape: Shape, width: i32, height: i32) []const u8 {
    var drag: Drag = .init(.{ .place = .planks }, .{ 0, 0, 0 }, .{ 0, 1, 0 }, true);
    drag.shape = shape;
    drag.end = .{ width - 1, 0, height - 1 };
    var len: usize = 0;
    for (0..@intCast(height)) |z| {
        for (0..@intCast(width)) |x| {
            buf[len] = if (drag.covers(.{ @intCast(x), 0, @intCast(z) })) '#' else '.';
            len += 1;
        }
        buf[len] = '\n';
        len += 1;
    }
    return buf[0 .. len - 1];
}

test "the shapes of a drag" {
    var buf: [256]u8 = undefined;
    try testing.expectEqualStrings(
        \\.###.
        \\#####
        \\#####
        \\#####
        \\.###.
    , drawn(&buf, .ellipse, 5, 5));
    try testing.expectEqualStrings(
        \\.######.
        \\########
        \\########
        \\.######.
    , drawn(&buf, .ellipse, 8, 4));
    try testing.expectEqualStrings(
        \\#####
        \\.###.
        \\..#..
    , drawn(&buf, .triangle, 5, 3));
    // no row is empty, however steep
    for ([_]Shape{ .rectangle, .ellipse, .triangle }) |shape| {
        for (1..9) |width| for (1..13) |height| {
            var rows = std.mem.splitScalar(
                u8,
                drawn(&buf, shape, @intCast(width), @intCast(height)),
                '\n',
            );
            while (rows.next()) |row| try testing.expect(std.mem.indexOfScalar(u8, row, '#') != null);
        };
    }
}

test "a gable goes up a wall, whichever way it's dragged, and equal sides are" {
    var drag: Drag = .init(.{ .place = .planks }, .{ 7, 0, 4 }, .{ -1, 0, 0 }, true);
    drag.shape = .triangle;
    drag.moveTo(.{ 0, 2.5, 0.5 }, .{ 1, 0, 0 });
    try testing.expectEqual([3]i32{ 7, 2, 0 }, drag.end);
    try testing.expect(drag.covers(.{ 7, 0, 0 }) and drag.covers(.{ 7, 0, 4 }));
    try testing.expect(drag.covers(.{ 7, 2, 2 }));
    try testing.expect(!drag.covers(.{ 7, 2, 0 }) and !drag.covers(.{ 7, 2, 4 }));
    // the longer side counts, each the way it was dragged
    drag.equal = true;
    drag.moveTo(.{ 0, 2.5, 0.5 }, .{ 1, 0, 0 });
    try testing.expectEqual([3]i32{ 7, 4, 0 }, drag.end);
}

test "the plan holds only so many blocks" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    const reg = &game.registry;
    const plan = &game.blueprint;
    const layers = @divExact(capacity, max_side * max_side);
    for (0..layers + 1) |y| {
        var drag: Drag = .init(.{ .place = .dirt }, .{ 0, @intCast(y), 0 }, .{ 0, 1, 0 }, true);
        drag.end = .{ max_side - 1, @intCast(y), max_side - 1 };
        try testing.expectEqual(y < layers, try plan.apply(reg, &world, drag));
    }
    try testing.expectEqual(capacity, plan.count());
}

test "planned blocks can be pointed at" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    const reg = &game.registry;
    const plan = &game.blueprint;
    _ = try plan.put(reg, .{ 0, 5, 0 }, .glass);
    const overlay: Overlay(*const TestWorld) = .{ .world = &world, .game = &game, .cleared = true };
    const hit = raycast.cast(overlay, .{ 0.5, 9.5, 0.5 }, .{ 0, -1, 0 }, 20).?;
    try testing.expectEqual([3]i32{ 0, 6, 0 }, hit.adjacent());
}

test "the lowest and nearest block with support comes first" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    game.seat().inventory.slots[0] = .of(.planks, 9);
    const reg = &game.registry;
    const plan = &game.blueprint;
    _ = try plan.put(reg, .{ 3, 1, 0 }, .planks);
    _ = try plan.put(reg, .{ 6, 0, 0 }, .planks);
    _ = try plan.put(reg, .{ 3, 0, 0 }, .planks);
    // nothing to attach to, and not carried
    _ = try plan.put(reg, .{ 3, 9, 0 }, .planks);
    _ = try plan.put(reg, .{ 2, 0, 0 }, .glass);
    plan.toggleBuilding(reg);
    for ([_][3]i32{ .{ 3, 0, 0 }, .{ 6, 0, 0 }, .{ 3, 1, 0 } }) |want| {
        const order = (try plan.next(&world, &game)).?;
        try testing.expectEqual(want, order.place.cell);
        try world.setBlock(want[0], want[1], want[2], .planks);
        try plan.ended(reg, order, true);
    }
    try testing.expectEqual(null, try plan.next(&world, &game));
    try testing.expect(!plan.building);
    try testing.expectEqual(2, plan.count());
    try testing.expect(reg.has(Blocked, plan.get(.{ 3, 9, 0 }).?));
    try testing.expect(reg.has(Blocked, plan.get(.{ 2, 0, 0 }).?));
    // starting over tries them again
    plan.toggleBuilding(reg);
    try testing.expect(!reg.has(Blocked, plan.get(.{ 2, 0, 0 }).?));
}

test "the player builds a small hut from their inventory" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    game.seat().inventory.slots[3] = .of(.planks, 40);
    game.seat().inventory.slots[30] = .of(.glass, 1);
    const reg = &game.registry;
    const plan = &game.blueprint;
    // walls 5 by 4 and 2 high, with a door and a window
    for (0..2) |y| for (0..5) |x| for (0..4) |z| {
        if (x != 0 and x != 4 and z != 0 and z != 3) continue;
        if (x == 2 and z == 0) continue;
        const window = x == 4 and z == 1 and y == 1;
        const cell = [3]i32{ @intCast(x + 4), @intCast(y), @intCast(z) };
        _ = try plan.put(reg, cell, if (window) .glass else .planks);
    };
    const total = plan.count();
    var buf: [4]Need = undefined;
    const need = needs(reg, &buf);
    try testing.expectEqual(2, need.len);
    try testing.expectEqual(total, need[0].count + need[1].count);

    plan.toggleBuilding(reg);
    var orders: Orders = .{};
    var built: usize = 0;
    while (try plan.next(&world, &game)) |order| {
        try testing.expect(orders.add(order));
        const done = try Orders.playOrders(&orders, &world, &game, 30);
        built += done;
        try plan.ended(reg, order, done == 1);
    }
    try testing.expectEqual(total, built);
    try testing.expectEqual(0, plan.count());
    try testing.expectEqual(.glass, world.getBlock(8, 1, 1).?);
    try testing.expectEqual(0, game.seat().inventory.slots[30].count);
    try testing.expectEqual(40 - (total - 1), game.seat().inventory.slots[3].count);
}

test "a plan reads back the same, and a damaged one is an error" {
    var game = try testGame();
    defer game.deinit();
    const reg = &game.registry;
    const plan = &game.blueprint;
    _ = try plan.put(reg, .{ -5, 70, 1 << 20 }, .planks);
    _ = try plan.put(reg, .{ 2, -3, 4 }, .chest);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try plan.encode(reg, &data);

    var other = try testGame();
    defer other.deinit();
    const back = &other.blueprint;
    try back.decode(&other.registry, data.items);
    try testing.expectEqual(2, back.count());
    try testing.expectEqual(ItemId.planks, back.itemAt(&other.registry, .{ -5, 70, 1 << 20 }).?);
    try testing.expectEqual(ItemId.chest, back.itemAt(&other.registry, .{ 2, -3, 4 }).?);

    try testing.expectError(error.EndOfStream, back.decode(&other.registry, data.items[0 .. data.items.len - 1]));
    try testing.expectEqual(0, back.count());
    try testing.expectError(error.BadMagic, back.decode(&other.registry, "nonsense"));
}

test "a copy of what is planned and built is planned again elsewhere, turned" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    const reg = &game.registry;
    const plan = &game.blueprint;
    // an L of planks, built, with a lamp planned on top of its end
    for ([_][3]i32{ .{ 4, 0, 4 }, .{ 5, 0, 4 }, .{ 6, 0, 4 }, .{ 6, 0, 5 } }) |cell| {
        try world.setBlock(cell[0], cell[1], cell[2], .planks);
    }
    try world.setBlock(4, 0, 5, .poppy);
    _ = try plan.put(reg, .{ 6, 1, 5 }, .lamp);

    var drag: Drag = .init(.copy, .{ 2, 0, 2 }, .{ 0, 1, 0 }, true);
    drag.moveTo(.{ 8.5, 20, 8.5 }, .{ 0, -1, 0 });
    // only the layer on the ground, and more by the wheel
    try testing.expect(try plan.copyFrom(reg, &world, drag));
    try testing.expectEqual(4, plan.copy.parts.items.len);
    drag.deepen(3);
    try testing.expectEqual(3, drag.end[1]);
    try testing.expect(try plan.copyFrom(reg, &world, drag));
    // without the flower
    try testing.expectEqual(5, plan.copy.parts.items.len);
    try testing.expectEqual([3]u8{ 3, 2, 2 }, plan.copy.size);

    plan.copy.turn();
    try testing.expectEqual([3]u8{ 2, 2, 3 }, plan.copy.size);
    const corner = plan.copy.cornerAt(.{ 21, 0, 21 });
    try testing.expectEqual([3]i32{ 20, 0, 20 }, corner);
    try testing.expect(try plan.stamp(reg, &world, corner));
    try testing.expectEqual(1 + 5, plan.count());
    for ([_][3]i32{ .{ 21, 0, 20 }, .{ 21, 0, 21 }, .{ 21, 0, 22 }, .{ 20, 0, 22 } }) |cell| {
        try testing.expectEqual(ItemId.planks, plan.itemAt(reg, cell).?);
    }
    try testing.expectEqual(ItemId.lamp, plan.itemAt(reg, .{ 20, 1, 22 }).?);
    // four turns are none
    const before_turns = try testing.allocator.dupe(Copy.Part, plan.copy.parts.items);
    defer testing.allocator.free(before_turns);
    for (0..4) |_| plan.copy.turn();
    try testing.expectEqualSlices(Copy.Part, before_turns, plan.copy.parts.items);

    // nothing there: the last copy stays
    drag = .init(.copy, .{ 50, 5, 50 }, .{ 0, 1, 0 }, true);
    try testing.expect(!try plan.copyFrom(reg, &world, drag));
    try testing.expectEqual(5, plan.copy.parts.items.len);

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try plan.encode(reg, &data);
    var other = try testGame();
    defer other.deinit();
    try other.blueprint.decode(&other.registry, data.items);
    try testing.expectEqual(6, other.blueprint.count());
    try testing.expectEqualSlices(Copy.Part, plan.copy.parts.items, other.blueprint.copy.parts.items);
}

test "a plan saved before there were copies still loads" {
    var game = try testGame();
    defer game.deinit();
    try game.blueprint.decode(
        &game.registry,
        "VOXB" ++ "\x01\x00\x00\x00" ++ "\x01\x00\x00\x00" ++
            "\x02\x00\x00\x00" ++ "\xff\xff\xff\xff" ++ "\x03\x00\x00\x00" ++ "\x0b\x00",
    );
    try testing.expectEqual(1, game.blueprint.count());
    try testing.expectEqual(
        ItemId.planks,
        game.blueprint.itemAt(&game.registry, .{ 2, -1, 3 }).?,
    );
}

test "the ground is cleared from the top down before anything is placed" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    game.seat().inventory.slots[3] = .of(.planks, 4);
    const reg = &game.registry;
    const plan = &game.blueprint;
    // a mound 3 by 3 and 2 high, with a chest in it
    for (0..2) |y| for (0..3) |x| for (0..3) |z| {
        try world.setBlock(@intCast(x + 4), @intCast(y), @intCast(z), .dirt);
    };
    try world.setBlock(4, 0, 0, .chest);
    var drag: Drag = .init(.clear, .{ 4, 1, 0 }, .{ 0, 1, 0 }, false);
    drag.moveTo(.{ 6.5, 20, 2.5 }, .{ 0, -1, 0 });
    // into the mound
    drag.deepen(-1);
    try testing.expect(try plan.apply(reg, &world, drag));
    try testing.expectEqual(17, plan.count());
    try testing.expect(!plan.clears(reg, .{ 4, 0, 0 }));

    // through what is to go, the ground under it is pointed at
    const cleared: Overlay(*const TestWorld) = .{ .world = &world, .game = &game, .cleared = true };
    const down = math.Vec3{ 0, -1, 0 };
    const hit = raycast.cast(cleared, .{ 5.5, 9.5, 1.5 }, down, 20).?;
    try testing.expectEqual([3]i32{ 5, 0, 1 }, hit.adjacent());
    const marked: Overlay(*const TestWorld) = .{ .world = &world, .game = &game, .cleared = false };
    try testing.expectEqual([3]i32{ 5, 1, 1 }, raycast.cast(marked, .{ 5.5, 9.5, 1.5 }, down, 20).?.block);

    // a floor in its place is planned as well, but for the chest
    drag = .init(.{ .place = .planks }, .{ 4, 0, 0 }, .{ 0, 1, 0 }, true);
    drag.moveTo(.{ 5.5, 20, 1.5 }, .{ 0, -1, 0 });
    try testing.expect(try plan.apply(reg, &world, drag));
    try testing.expectEqual(17, plan.count());
    try testing.expect(plan.clears(reg, .{ 5, 0, 1 }));
    try testing.expectEqual(ItemId.planks, plan.itemAt(reg, .{ 5, 0, 1 }).?);

    // it reads back the same
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try plan.encode(reg, &data);
    try plan.decode(reg, data.items);
    try testing.expectEqual(17, plan.count());
    try testing.expect(plan.clears(reg, .{ 5, 0, 1 }));
    try testing.expectEqual(ItemId.planks, plan.itemAt(reg, .{ 5, 0, 1 }).?);

    plan.toggleBuilding(reg);
    var orders: Orders = .{};
    var last_y: i32 = 9;
    var digs: usize = 0;
    var places: usize = 0;
    while (try plan.next(&world, &game)) |order| {
        try testing.expect(orders.add(order));
        const done = try Orders.playOrders(&orders, &world, &game, 30) == 1;
        switch (order) {
            .dig => |cell| {
                try testing.expect(places == 0 and cell[1] <= last_y);
                last_y = cell[1];
                digs += 1;
            },
            .place => places += 1,
            .walk, .take => unreachable,
        }
        try plan.ended(reg, order, done);
    }
    try testing.expectEqual(17, digs);
    try testing.expectEqual(3, places);
    try testing.expectEqual(0, plan.count());
    try testing.expectEqual(.chest, world.getBlock(4, 0, 0).?);
    try testing.expectEqual(.planks, world.getBlock(5, 0, 1).?);
    try testing.expectEqual(.air, world.getBlock(6, 0, 2).?);
}

/// Builds the plan the way App does, for `seconds` at most.
fn buildAll(world: *TestWorld, game: *Game, seconds: f64) !void {
    const plan = &game.blueprint;
    if (!plan.building) plan.toggleBuilding(&game.registry);
    var orders: Orders = .{};
    var left = seconds;
    while (left > 0) : (left -= 1) {
        const order = try plan.next(world, game) orelse return;
        try testing.expect(orders.add(order));
        const done = try Orders.playOrders(&orders, world, game, 30);
        try testing.expectEqual(0, orders.len);
        try plan.ended(&game.registry, order, done == 1);
    }
    return error.TookTooLong;
}

test "what the player runs out of comes from the chests nearby" {
    for ([_]bool{ true, false }) |knows_chests| {
        var world: TestWorld = .{};
        defer world.deinit();
        var game = try testGame();
        defer game.deinit();
        const reg = &game.registry;
        const plan = &game.blueprint;
        plan.knows_chests = knows_chests;
        game.seat().inventory.slots[0] = .of(.planks, 2);
        // the nearest is empty, the next has some, and the last is too far away
        const chests = [_][3]i32{ .{ -3, 0, 0 }, .{ -7, 0, 2 }, .{ -30, 0, 0 } };
        for (chests, [_]u8{ 0, 2, 60 }) |cell, n| {
            try world.setBlock(cell[0], cell[1], cell[2], .chest);
            try game.containers.create(reg, cell, .chest);
            const slots = Containers.slots(reg, game.containers.get(cell).?);
            if (n > 0) slots[5] = .of(.planks, n);
        }
        for (0..6) |z| _ = try plan.put(reg, .{ 3, 0, @intCast(z) }, .planks);
        _ = try plan.put(reg, .{ 4, 0, 0 }, .glass);
        try buildAll(&world, &game, 60);
        // two carried and two from the chest; the rest and the glass are left
        try testing.expectEqual(3, plan.count());
        try testing.expectEqual(3, reg.len(Blocked));
        try testing.expectEqual(0, game.seat().inventory.countOf(.planks));
    }
}
