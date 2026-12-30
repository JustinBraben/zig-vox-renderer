//! Settlements: land that belongs together, around a hearth. Placing a hearth founds one,
//! and breaking it ends it. Everything within `radius` of it is the settlement's: the
//! beds, one for each villager who lives there (Villagers.zig), and the chests, which are
//! its storage.
//!
//! A settlement and a bed are entities (entities.zig), found by the block they are. A
//! hearth placed on another settlement's land founds nothing, but the land of two may
//! overlap; what's on both belongs to the nearer hearth.

const std = @import("std");
const Allocator = std.mem.Allocator;
const BlockId = @import("../world.zig").BlockId;
const Blueprint = @import("Blueprint.zig");
const Containers = @import("Containers.zig");
const ItemId = @import("item.zig").ItemId;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Villager = entities.Villager;

const Settlements = @This();

/// how far a settlement's land goes from its hearth, sideways and up or down, in blocks
pub const radius = 32;
pub const height = 24;
/// the most villagers one has, however many beds
pub const max_villagers = 8;

/// A settlement, by the block its hearth is.
pub const Settlement = struct { cell: [3]i32 };

pub const Bed = struct { cell: [3]i32 };

/// the entity of each settlement and bed, by its block
map: std.AutoHashMapUnmanaged([3]i32, Entity) = .empty,

pub fn deinit(self: *Settlements, allocator: Allocator) void {
    self.map.deinit(allocator);
}

pub fn clear(self: *Settlements, registry: *Registry) void {
    var it = self.map.valueIterator();
    while (it.next()) |e| registry.destroy(e.*);
    self.map.clearRetainingCapacity();
}

/// The block `id` was placed at `cell`: founds a settlement or adds a bed, if it's one.
pub fn placed(self: *Settlements, registry: *Registry, cell: [3]i32, id: BlockId) !void {
    self.remove(registry, cell);
    switch (id) {
        .hearth => if (around(registry, cell) == null) try self.add(registry, Settlement, cell),
        .bed => try self.add(registry, Bed, cell),
        else => {},
    }
}

fn add(self: *Settlements, registry: *Registry, comptime Kind: type, cell: [3]i32) !void {
    try self.map.ensureUnusedCapacity(registry.allocator, 1);
    const e = try registry.create();
    errdefer registry.destroy(e);
    _ = try registry.emplace(Kind, e, .{ .cell = cell });
    self.map.putAssumeCapacityNoClobber(cell, e);
}

/// The block at `cell` is gone, and the settlement or bed it was.
pub fn remove(self: *Settlements, registry: *Registry, cell: [3]i32) void {
    const kv = self.map.fetchRemove(cell) orelse return;
    registry.destroy(kv.value);
}

/// The settlement whose hearth is at `cell`.
pub fn at(self: *const Settlements, registry: *const Registry, cell: [3]i32) ?Entity {
    const e = self.map.get(cell) orelse return null;
    return if (registry.has(Settlement, e)) e else null;
}

/// Whether `cell` is on the land of the hearth at `hearth`.
pub fn covers(hearth: [3]i32, cell: [3]i32) bool {
    return @abs(@as(i64, hearth[1]) - cell[1]) <= height and
        levelSquared(hearth, cell) <= radius * radius;
}

fn levelSquared(a: [3]i32, b: [3]i32) i64 {
    const dx = @as(i64, a[0]) - b[0];
    const dz = @as(i64, a[2]) - b[2];
    return dx * dx + dz * dz;
}

/// The settlement whose land `cell` is on.
pub fn around(registry: *const Registry, cell: [3]i32) ?Entity {
    const e = nearestOf(registry, cell, true) orelse return null;
    return e;
}

/// The settlement nearest to `cell`, however far.
pub fn nearest(registry: *const Registry, cell: [3]i32) ?Entity {
    return nearestOf(registry, cell, false);
}

fn nearestOf(registry: *const Registry, cell: [3]i32, on_land: bool) ?Entity {
    const all = registry.storageConst(Settlement);
    var best: ?usize = null;
    var best_distance: i64 = 0;
    for (all.values.items, 0..) |s, i| {
        if (on_land and !covers(s.cell, cell)) continue;
        const distance = levelSquared(s.cell, cell);
        if (best) |b| {
            if (distance > best_distance) continue;
            // the same whatever order they are in
            if (distance == best_distance and
                !std.mem.lessThan(i32, &s.cell, &all.values.items[b].cell)) continue;
        }
        best = i;
        best_distance = distance;
    }
    return all.entities.items[best orelse return null];
}

/// Whether `cell` belongs to the settlement `e`.
pub fn owns(registry: *const Registry, e: Entity, cell: [3]i32) bool {
    return if (around(registry, cell)) |other| other.eql(e) else false;
}

pub const About = struct {
    villagers: usize = 0,
    beds: usize = 0,

    /// Whether there is room for one more to live there.
    pub fn hasRoom(self: About) bool {
        return self.villagers < @min(self.beds, max_villagers);
    }
};

/// Who lives in the settlement `e`, those on their way there too, and how many could.
pub fn about(registry: *const Registry, e: Entity) About {
    const hearth = registry.storageConst(Settlement).getConst(e).?.cell;
    var out: About = .{};
    for (registry.storageConst(Villager).values.items) |v| out.villagers += @intFromBool(v.livesAt(hearth));
    for (registry.storageConst(Bed).values.items) |bed| out.beds += @intFromBool(owns(registry, e, bed.cell));
    return out;
}

/// The nearest settlement to `cell` with room for one more.
pub fn withRoom(registry: *const Registry, cell: [3]i32) ?Entity {
    const all = registry.storageConst(Settlement);
    var best: ?Entity = null;
    var best_distance: i64 = 0;
    for (all.values.items, all.entities.items) |s, e| {
        const distance = levelSquared(s.cell, cell);
        if (best != null and distance >= best_distance) continue;
        if (!about(registry, e).hasRoom()) continue;
        best = e;
        best_distance = distance;
    }
    return best;
}

/// What is in the chests of the settlement `e`, the most of a kind first, in `buf`,
/// which has room for every kind of item.
pub fn stored(
    registry: *const Registry,
    containers: *const Containers,
    e: Entity,
    buf: []Blueprint.Need,
) []Blueprint.Need {
    var n: usize = 0;
    const chests = registry.storageConst(Containers.Chest);
    var it = containers.map.iterator();
    while (it.next()) |entry| {
        const chest = chests.getConst(entry.value_ptr.*) orelse continue;
        if (!owns(registry, e, entry.key_ptr.*)) continue;
        for (chest.slots) |slot| {
            if (slot.count == 0) continue;
            for (buf[0..n]) |*kind| {
                if (kind.item == slot.item) {
                    kind.count += slot.count;
                    break;
                }
            } else if (n < buf.len) {
                buf[n] = .{ .item = slot.item, .count = slot.count };
                n += 1;
            }
        }
    }
    std.mem.sort(Blueprint.Need, buf[0..n], {}, struct {
        fn more(_: void, a: Blueprint.Need, b: Blueprint.Need) bool {
            if (a.count != b.count) return a.count > b.count;
            return @backingInt(a.item) < @backingInt(b.item);
        }
    }.more);
    return buf[0..n];
}

const testing = std.testing;

test "a hearth founds a settlement, unless it's on another's land" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var s: Settlements = .{};
    defer s.deinit(testing.allocator);
    try s.placed(&reg, .{ 0, 10, 0 }, .hearth);
    try s.placed(&reg, .{ radius, 10, 0 }, .hearth);
    try testing.expectEqual(1, reg.len(Settlement));
    try s.placed(&reg, .{ radius + 8, 10, 0 }, .hearth);
    try testing.expectEqual(2, reg.len(Settlement));

    const first = s.at(&reg, .{ 0, 10, 0 }).?;
    const second = s.at(&reg, .{ radius + 8, 10, 0 }).?;
    // land of both is the nearer one's
    try testing.expect(first.eql(around(&reg, .{ 16, 10, 0 }).?));
    try testing.expect(second.eql(around(&reg, .{ 24, 10, 0 }).?));
    try testing.expectEqual(null, around(&reg, .{ -radius - 1, 10, 0 }));
    try testing.expectEqual(null, around(&reg, .{ 0, 11 + height, 0 }));
    try testing.expect(first.eql(nearest(&reg, .{ -500, 10, 0 }).?));

    s.remove(&reg, .{ 0, 10, 0 });
    try testing.expect(!reg.valid(first));
    try testing.expectEqual(null, s.at(&reg, .{ 0, 10, 0 }));
    s.clear(&reg);
    try testing.expectEqual(0, reg.alive());
}

test "a settlement counts its beds and what its chests hold" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var s: Settlements = .{};
    defer s.deinit(testing.allocator);
    var c: Containers = .{};
    defer c.deinit(testing.allocator);
    try s.placed(&reg, .{ 0, 0, 0 }, .hearth);
    const e = s.at(&reg, .{ 0, 0, 0 }).?;
    try testing.expect(!about(&reg, e).hasRoom());
    try testing.expectEqual(null, withRoom(&reg, .{ 0, 0, 0 }));
    try s.placed(&reg, .{ 3, 0, 0 }, .bed);
    try s.placed(&reg, .{ 100, 0, 0 }, .bed);
    try testing.expectEqual(About{ .villagers = 0, .beds = 1 }, about(&reg, e));
    try testing.expect(e.eql(withRoom(&reg, .{ 200, 0, 0 }).?));

    for ([_]i32{ 5, 6, 90 }) |x| {
        const chest = try c.getOrCreate(&reg, .{ x, 0, 0 }, .chest);
        reg.get(Containers.Chest, chest).slots[3] = .of(.planks, 10);
        reg.get(Containers.Chest, chest).slots[9] = .of(.dirt, 30);
    }
    var buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    try testing.expectEqualSlices(Blueprint.Need, &.{
        .{ .item = ItemId.dirt, .count = 60 },
        .{ .item = ItemId.planks, .count = 20 },
    }, stored(&reg, &c, e, &buf));
}
