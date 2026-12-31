//! Settlements: land that belongs together, around a hearth. Placing a hearth founds one,
//! and breaking it ends it. Everything within `radius` of it is the settlement's: the
//! beds, one for each villager who lives there (Villagers.zig), and the chests, which are
//! its storage.
//!
//! A settlement, a bed and a crop (Crops.zig) are entities (entities.zig), found by the
//! block they are. A
//! hearth placed on another settlement's land founds nothing, but the land of two may
//! overlap; what's on both belongs to the nearer hearth.
//!
//! Kept with the world in settlements.dat, little endian: "VOXT", u32 version, u32 count
//! of hearths, then i32 x, y, z of each; the beds the same; u32 count of homes left empty,
//! then i32 x, z of each in the home grid; and u32 count of villagers, each as
//! Villagers.zig encodes them. Wanderers still in their homes aren't saved. Version 2
//! ends with u32 count of crops (Crops.zig), and i32 x, y, z, f32 age and u8 bare of each;
//! version 1 had none, and no word of when the villagers last ate.

const std = @import("std");
const Allocator = std.mem.Allocator;
const BlockId = @import("../world.zig").BlockId;
const Blueprint = @import("Blueprint.zig");
const Crops = @import("Crops.zig");
const Crop = Crops.Crop;
const Containers = @import("Containers.zig");
const ItemId = @import("item.zig").ItemId;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Villager = entities.Villager;
const Villagers = @import("Villagers.zig");
const appendInt = Containers.appendInt;
const Reader = Containers.Reader;

const Settlements = @This();

/// how far a settlement's land goes from its hearth, sideways and up or down, in blocks
pub const radius = 32;
pub const height = 24;
/// the most villagers one has, however many beds
pub const max_villagers = 8;

/// A settlement, by the block its hearth is.
pub const Settlement = struct { cell: [3]i32 };

pub const Bed = struct { cell: [3]i32 };

/// In a joined game, what the host says of a settlement, whose beds, chests and faraway
/// villagers only it has.
pub const Told = struct {
    villagers: u16,
    beds: u16,
    kinds: [max_kinds]Blueprint.Need = undefined,
    kind_count: usize = 0,

    /// the kinds of item it says are stored, those there are the most of
    pub const max_kinds = 24;
};

/// the entity of each settlement, bed and crop, by its block
map: std.AutoHashMapUnmanaged([3]i32, Entity) = .empty,
/// the homes whose wanderer lives in a settlement now, or did (`Terrain.Home.cell`)
left: std.AutoHashMapUnmanaged([2]i32, void) = .empty,
/// seconds since the crops last grew (`Crops.step`)
grow_timer: f64 = 0,

pub fn deinit(self: *Settlements, allocator: Allocator) void {
    self.map.deinit(allocator);
    self.left.deinit(allocator);
}

pub fn clear(self: *Settlements, registry: *Registry) void {
    var it = self.map.valueIterator();
    while (it.next()) |e| registry.destroy(e.*);
    self.map.clearRetainingCapacity();
    self.left.clearRetainingCapacity();
}

/// The block `id` was placed at `cell`: founds a settlement or adds a bed or a crop, if it's one.
pub fn placed(self: *Settlements, registry: *Registry, cell: [3]i32, id: BlockId) !void {
    self.remove(registry, cell);
    switch (id) {
        .hearth => if (around(registry, cell) == null) try self.add(registry, Settlement{ .cell = cell }),
        .bed => try self.add(registry, Bed{ .cell = cell }),
        else => if (Crops.planted(cell, id)) |crop| try self.add(registry, crop),
    }
}

fn add(self: *Settlements, registry: *Registry, one: anytype) !void {
    try self.map.ensureUnusedCapacity(registry.allocator, 1);
    const e = try registry.create();
    errdefer registry.destroy(e);
    _ = try registry.emplace(@TypeOf(one), e, one);
    self.map.putAssumeCapacityNoClobber(one.cell, e);
}

/// Ripe wheat at `cell` was harvested, and is gone: on a settlement's land the patch is
/// left for farmers to plant again.
pub fn harvested(self: *Settlements, registry: *Registry, cell: [3]i32) !void {
    self.remove(registry, cell);
    if (around(registry, cell) == null) return;
    try self.add(registry, Crop{ .cell = cell, .bare = true });
}

/// The host says there is a settlement at `cell`, in a joined game.
pub fn hear(self: *Settlements, registry: *Registry, cell: [3]i32, told: Told) !void {
    if (self.map.contains(cell)) return;
    try self.add(registry, Settlement{ .cell = cell });
    _ = try registry.emplace(Told, self.map.get(cell).?, told);
}

/// The block at `cell` is gone, and the settlement, bed or crop it was.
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
    if (registry.storageConst(Told).getConst(e)) |told| return .{
        .villagers = told.villagers,
        .beds = told.beds,
    };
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
    if (registry.storageConst(Told).getConst(e)) |told| {
        const n = @min(told.kind_count, buf.len);
        @memcpy(buf[0..n], told.kinds[0..n]);
        return buf[0..n];
    }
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

const magic = "VOXT";
const version = 2;

pub fn encode(
    self: *const Settlements,
    registry: *const Registry,
    allocator: Allocator,
    out: *std.ArrayList(u8),
) !void {
    try out.appendSlice(allocator, magic);
    try appendInt(allocator, out, u32, version);
    inline for (.{ Settlement, Bed }) |Kind| {
        const all = registry.storageConst(Kind).values.items;
        try appendInt(allocator, out, u32, @intCast(all.len));
        for (all) |one| for (one.cell) |v| try appendInt(allocator, out, i32, v);
    }
    try appendInt(allocator, out, u32, self.left.count());
    var it = self.left.keyIterator();
    while (it.next()) |home| for (home) |v| try appendInt(allocator, out, i32, v);
    try Villagers.encode(registry, allocator, out);
    const crops = registry.storageConst(Crop).values.items;
    try appendInt(allocator, out, u32, @intCast(crops.len));
    for (crops) |crop| {
        for (crop.cell) |v| try appendInt(allocator, out, i32, v);
        try appendInt(allocator, out, u32, @bitCast(crop.age));
        try appendInt(allocator, out, u8, @intFromBool(crop.bare));
    }
}

/// Replaces the settlements and the villagers with those in `data` (from `encode`). On
/// error, what was read so far is kept.
pub fn decode(self: *Settlements, registry: *Registry, data: []const u8) !void {
    self.clear(registry);
    Villagers.clear(registry);
    var r: Reader = .{ .data = data };
    if (!std.mem.eql(u8, try r.bytes(magic.len), magic)) return error.BadMagic;
    const saved = try r.int(u32);
    if (saved < 1 or saved > version) return error.UnsupportedVersion;
    inline for (.{ Settlement, Bed }) |Kind| {
        for (0..try r.int(u32)) |_| {
            const cell = [3]i32{ try r.int(i32), try r.int(i32), try r.int(i32) };
            if (!self.map.contains(cell)) try self.add(registry, Kind{ .cell = cell });
        }
    }
    for (0..try r.int(u32)) |_| {
        try self.left.put(registry.allocator, .{ try r.int(i32), try r.int(i32) }, {});
    }
    try Villagers.decode(registry, &r, saved);
    if (saved < 2) return;
    for (0..try r.int(u32)) |_| {
        const crop: Crop = .{
            .cell = .{ try r.int(i32), try r.int(i32), try r.int(i32) },
            .age = @bitCast(try r.int(u32)),
            .bare = try r.int(u8) != 0,
        };
        for (crop.cell) |v| if (@abs(@as(i64, v)) > 1 << 30) return error.BadPosition;
        if (!std.math.isFinite(crop.age)) return error.BadAge;
        if (!self.map.contains(crop.cell)) try self.add(registry, crop);
    }
}

const testing = std.testing;

test "settlements saved before there were crops still load" {
    const gpa = testing.allocator;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(gpa);
    try data.appendSlice(gpa, magic);
    // version 1, a hearth at (1, 2, 3), no beds and no homes left
    for ([_]u32{ 1, 1, 1, 2, 3, 0, 0 }) |v| try appendInt(gpa, &data, u32, v);
    // one villager, a builder who lives there, with a plank in the first slot
    try appendInt(gpa, &data, u32, 1);
    for ([_]f64{ 1.5, 2, 5.5 }) |v| try appendInt(gpa, &data, u64, @bitCast(v));
    try appendInt(gpa, &data, u32, 0);
    try data.appendSlice(gpa, &.{ 7, 1, 1 });
    for ([_]i32{ 1, 2, 3, 1, 2, 3 }) |v| try appendInt(gpa, &data, i32, v);
    for (0..@import("Inventory.zig").size) |i| {
        try appendInt(gpa, &data, u16, @backingInt(if (i == 0) ItemId.planks else .air));
        try appendInt(gpa, &data, u8, @intFromBool(i == 0));
        try appendInt(gpa, &data, u16, 0);
    }

    var registry: Registry = .init(gpa);
    defer registry.deinit();
    var settlements: Settlements = .{};
    defer settlements.deinit(gpa);
    try settlements.decode(&registry, data.items);
    try testing.expect(settlements.at(&registry, .{ 1, 2, 3 }) != null);
    const own = registry.storageConst(Villager).values.items[0];
    try testing.expectEqual(.builder, own.job);
    try testing.expect(!own.hungry());
}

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
