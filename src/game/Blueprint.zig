//! A structure planned in the third-person camera's blueprint mode: which block goes
//! where, and which to dig out of the way. Planning costs nothing; the player builds it
//! from what they carry (`next` picks the block to dig or place, one at a time, for
//! `Orders`).
//!
//! Each block of the plan is an entity (entities.zig) with a `Planned`, and a `Clear`, a
//! `Place` or both, for a block to dig and then another to put there; and a `Blocked`
//! when that couldn't be done. This keeps the entity of each by its position.
//!
//! When the player runs out of a block, they take more from the chests nearby. To a block
//! they can't get near enough to, they climb: they jump and put scaffolds under
//! themselves, build what they reach from up there, and dig them away again on the way
//! down. Each is an entity with a `Planned` and a `Scaffold`, saved too, so those left
//! standing when the building stops halfway go when it goes on. Builders (Builder.zig)
//! climb the same way: a `Climb` is a component of whoever does, and a `Scaffold` says
//! whose it is.
//!
//! A part of the plan or of the world can be copied (`copyFrom`), turned and planned
//! again elsewhere (`stamp`). Ready-made buildings (structures.zig) are planned with the
//! work their site needs (`planBuilding`).
//!
//! Kept with the world in blueprint.dat, little endian: "VOXB", u32 version, u32 count,
//! then per block i32 x, y, z, u8 what is there (bit 0 a block to place, bit 1 one
//! to dig, bit 2 a scaffold) and with bit 0 its u16 item; then the copy: u8 size x, y, z, u32 count, per block u8 x, y, z and u16 item.
//! Version 1 had only the blocks to place, without the u8.

const std = @import("std");
const raycast = @import("../world.zig").raycast;
const BlockId = @import("../world.zig").BlockId;
const Game = @import("Game.zig");
const Orders = @import("Orders.zig");
const Containers = @import("Containers.zig");
const jobs = @import("jobs.zig");
const Builder = @import("Builder.zig");
const Settlements = @import("Settlements.zig");
const structures = @import("structures.zig");
const pathfind = @import("pathfind.zig");
const Player = @import("../Player.zig");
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
    scaffold: bool = false,
    _: u5 = 0,
};

/// Something to do at a block, as a component.
pub const Planned = struct { cell: [3]i32 };

/// A block of `item` is to go there.
pub const Place = struct { item: ItemId };

/// The block there is to be dug.
pub const Clear = struct {};

/// It couldn't be done the last time it was tried.
pub const Blocked = struct {};

/// A scaffold that a player or a builder put there, to be dug once it isn't needed.
pub const Scaffold = struct {
    /// who did; null when that was before the world was loaded
    by: ?Entity = null,
};

/// `by` climbed for it already, a player since the building began and a builder since they
/// last left it, so if it's still out of reach, that doesn't help.
pub const Climbed = struct { by: Entity };

/// Where someone is climbing, a component of theirs.
pub const Climb = struct {
    /// the block they climb for
    target: [3]i32,
    /// where the feet are on the ground
    base: [3]i32,
    /// how high the feet have to get
    top: i32,
    /// how many better places turned out not to work
    skipped: u8 = 0,
};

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
/// the blocks whose plan changed since a session took them (net/Session.zig), which shares
/// what's planned to place and dig with everyone who plays. `Blocked` and `Scaffold` are
/// each player's own
changed: std.AutoArrayHashMapUnmanaged([3]i32, void) = .empty,
/// a block was out of reach, with too few scaffolds to climb
needs_scaffolds: bool = false,

/// how far from the player chests are looked for (blocks, any way)
const chest_distance = 16;
/// the most taken out of a chest at once: two stacks, so other things fit too
const max_taken = 128;

/// blocks further out than this are outside any world
const max_coordinate = 1 << 30;
/// how far to the side of a block the player climbs for it
const climb_distance = 4;
/// how many places are tried to climb for one block
const max_climbs = 4;
/// how much closer than their reach the player gets to a block, as `Orders` has it
const reach = Game.block_reach - 0.5;

const Empty = struct { cell: [3]i32, item: ItemId };

pub fn deinit(self: *Blueprint, allocator: std.mem.Allocator) void {
    self.map.deinit(allocator);
    self.copy.parts.deinit(allocator);
    self.empty.deinit(allocator);
    self.changed.deinit(allocator);
}

pub fn clear(self: *Blueprint, registry: *Registry) void {
    var it = self.map.valueIterator();
    while (it.next()) |e| registry.destroy(e.*);
    self.map.clearRetainingCapacity();
    self.changed.clearRetainingCapacity();
    self.building = false;
    registry.storage(Climb).clear();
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
    const e = try self.entityAt(registry, cell, capacity) orelse return false;
    errdefer self.drop(registry, e);
    if (registry.tryGet(Place, e)) |place| {
        place.item = item;
    } else _ = try registry.emplace(Place, e, .{ .item = item });
    return true;
}

/// Plans to dig the block at `cell`; what is to be placed there goes after. False when
/// full.
pub fn putClear(self: *Blueprint, registry: *Registry, cell: [3]i32) !bool {
    const e = try self.entityAt(registry, cell, capacity) orelse return false;
    errdefer self.drop(registry, e);
    if (!registry.has(Clear, e)) _ = try registry.emplace(Clear, e, .{});
    return true;
}

/// Notes a scaffold of `by` at `cell`, to dig later. The plan being full is no hindrance: false
/// only with as many scaffolds again.
pub fn putScaffold(self: *Blueprint, registry: *Registry, cell: [3]i32, by: ?Entity) !bool {
    const e = try self.entityAt(registry, cell, 2 * capacity) orelse return false;
    errdefer self.drop(registry, e);
    if (registry.tryGet(Scaffold, e)) |scaffold| {
        scaffold.by = by;
    } else _ = try registry.emplace(Scaffold, e, .{ .by = by });
    return true;
}

/// What everyone who plays shares about one block: what to do there now.
pub const Shared = struct {
    at: [3]i32,
    place: ?ItemId = null,
    clear: bool = false,

    /// Whether what's to go there may come from another player.
    fn valid(self: Shared) bool {
        const item = self.place orelse return true;
        // a number that isn't an item has no name
        return std.enums.tagName(ItemId, item) != null and item.block() != null;
    }
};

pub fn sharedAt(self: *const Blueprint, registry: *const Registry, cell: [3]i32) Shared {
    const e = self.get(cell) orelse return .{ .at = cell };
    return .{
        .at = cell,
        .place = self.itemAt(registry, cell),
        .clear = registry.has(Clear, e),
    };
}

/// Plans what another player says, unless it's no block or the plan is full. A host then
/// passes `changed` on, what it refused too, so that everyone ends up with its plan.
pub fn setShared(self: *Blueprint, registry: *Registry, to: Shared, by_host: bool) !void {
    // coordinates next to it must not overflow
    for (to.at) |v| if (@abs(v) > max_coordinate) return;
    if (!by_host) self.touch(registry, to.at);
    if (!to.valid() or std.meta.eql(to, self.sharedAt(registry, to.at))) return;
    const known = self.changed.contains(to.at);
    self.unplan(registry, to.at);
    // the host's plan always fits; a player's own scaffolds come on top of it
    const most: usize = if (by_host) 2 * capacity else capacity;
    if (to.place != null or to.clear) {
        if (try self.entityAt(registry, to.at, most)) |e| {
            errdefer self.drop(registry, e);
            if (to.place) |item| _ = try registry.emplace(Place, e, .{ .item = item });
            if (to.clear) _ = try registry.emplace(Clear, e, .{});
        }
    }
    if (by_host and !known) _ = self.changed.swapRemove(to.at);
}

/// Every block with something to share, for a player who joins.
pub fn sharedAll(
    self: *const Blueprint,
    registry: *const Registry,
    gpa: std.mem.Allocator,
) ![]Shared {
    var all: std.ArrayList(Shared) = .empty;
    errdefer all.deinit(gpa);
    var it = self.map.keyIterator();
    while (it.next()) |cell| {
        const shared = self.sharedAt(registry, cell.*);
        if (shared.place != null or shared.clear) try all.append(gpa, shared);
    }
    return all.toOwnedSlice(gpa);
}

/// What the blocks in `changed` are like now; it's empty after.
pub fn takeChanged(
    self: *Blueprint,
    registry: *const Registry,
    gpa: std.mem.Allocator,
) ![]Shared {
    const all = try gpa.alloc(Shared, self.changed.count());
    for (all, self.changed.keys()) |*to, cell| to.* = self.sharedAt(registry, cell);
    self.changed.clearRetainingCapacity();
    return all;
}

fn touch(self: *Blueprint, registry: *const Registry, cell: [3]i32) void {
    self.changed.put(registry.allocator, cell, {}) catch
        std.log.err("out of memory: a change to the blueprint isn't shared", .{});
}

/// The entity for `cell`, to plan something new there: a new one if need be, or null when
/// the plan has `most`.
fn entityAt(self: *Blueprint, registry: *Registry, cell: [3]i32, most: usize) !?Entity {
    if (self.get(cell)) |e| {
        self.touch(registry, cell);
        _ = registry.remove(Blocked, e);
        return e;
    }
    if (self.count() >= most) return null;
    try self.map.ensureUnusedCapacity(registry.allocator, 1);
    const e = try registry.create();
    errdefer registry.destroy(e);
    _ = try registry.emplace(Planned, e, .{ .cell = cell });
    self.map.putAssumeCapacityNoClobber(cell, e);
    self.touch(registry, cell);
    return e;
}

/// Takes `e` off the plan if there is nothing left to do there.
fn drop(self: *Blueprint, registry: *Registry, e: Entity) void {
    if (registry.has(Place, e) or registry.has(Clear, e) or registry.has(Scaffold, e)) return;
    _ = self.remove(registry, registry.get(Planned, e).cell);
}

/// Whether the block at `cell` is to be dug, scaffolds too.
pub fn clears(self: *const Blueprint, registry: *const Registry, cell: [3]i32) bool {
    const e = self.get(cell) orelse return false;
    return registry.has(Clear, e) or registry.has(Scaffold, e);
}

/// Takes what is planned at `cell` off the plan. A scaffold there still goes in the end.
pub fn unplan(self: *Blueprint, registry: *Registry, cell: [3]i32) void {
    const e = self.get(cell) orelse return;
    self.touch(registry, cell);
    _ = registry.remove(Place, e);
    _ = registry.remove(Clear, e);
    self.drop(registry, e);
}

pub fn remove(self: *Blueprint, registry: *Registry, cell: [3]i32) bool {
    const kv = self.map.fetchRemove(cell) orelse return false;
    registry.destroy(kv.value);
    self.touch(registry, cell);
    return true;
}

/// Whether whoever `game` acts for leaves `e` alone: others are on it, or it couldn't be
/// done; and for a builder, it's no work of theirs.
fn leaves(game: *const Game, e: Entity) bool {
    const registry = &game.registry;
    if (jobs.claimedByOther(registry, e, game.player)) return true;
    if (registry.storageConst(Scaffold).getConst(e)) |scaffold| {
        if (isOthers(registry, scaffold.*, game.player)) return true;
    }
    if (registry.has(entities.Villager, game.player)) return Builder.leaves(game, e);
    return registry.has(Blocked, e);
}

/// Whether `scaffold` is that of someone other than `who`, who may still be up there. A
/// builder with another job now only keeps it until they are down (`jobs.next`).
fn isOthers(registry: *const Registry, scaffold: Scaffold, who: Entity) bool {
    const by = scaffold.by orelse return false;
    if (by.eql(who) or !registry.valid(by)) return false;
    const villager = registry.storageConst(entities.Villager).getConst(by) orelse return true;
    return villager.job == .builder and villager.home != null and !villager.following;
}

fn block(registry: *Registry, e: Entity) !void {
    if (!registry.has(Blocked, e)) _ = try registry.emplace(Blocked, e, .{});
}

/// Starts building, trying again what couldn't be placed; or pauses it.
pub fn toggleBuilding(self: *Blueprint, registry: *Registry) void {
    self.building = !self.building and self.count() > 0;
    // the player's; builders go on
    var climbs = registry.view(.{Climb});
    while (climbs.next()) |who| {
        if (!registry.has(entities.Villager, who)) _ = registry.remove(Climb, who);
    }
    if (!self.building) return;
    registry.storage(Blocked).clear();
    var climbed = registry.view(.{Climbed});
    while (climbed.next()) |e| {
        const by = climbed.get(Climbed, e).by;
        if (!registry.valid(by) or !registry.has(entities.Villager, by)) _ = registry.remove(Climbed, e);
    }
    self.needs_scaffolds = false;
    self.empty.clearRetainingCapacity();
}

/// The next block for the player to dig or place. All the digging comes first, from the
/// top down; then the lowest, then the nearest, of the blocks to place with something to
/// attach to, or a chest to take it from when it isn't carried. Null when there is none,
/// which ends the building; what's left is `Blocked`, but for what villagers are on
/// (jobs.zig). What is done already is taken off
/// the plan. On the way up or down on scaffolds, it's what can be done from there, and
/// what scaffolds are left go last. The plan is that of `game`.
pub fn next(self: *Blueprint, world: anytype, game: *Game) !?Orders.Order {
    const registry = &game.registry;
    if (try self.nextOnScaffolds(world, game)) |order| return order;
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
    if (self.nextScaffold(world, game)) |cell| return .{ .dig = cell };
    self.building = false;
    var left = registry.view(.{Planned});
    while (left.next()) |e| {
        if (!jobs.claimedByOther(registry, e, game.player)) try block(registry, e);
    }
    return null;
}

/// What whoever `game` acts for does next on the way up or down on scaffolds; null when
/// they are on none and need none.
pub fn nextOnScaffolds(self: *Blueprint, world: anytype, game: *Game) !?Orders.Order {
    const under = self.scaffoldUnder(world, game);
    // down from one place before climbing at another
    const elsewhere = if (under) |u| if (game.registry.tryGet(Climb, game.player)) |climb|
        u[0] != climb.base[0] or u[2] != climb.base[2]
    else
        true else false;
    if (!elsewhere) if (try self.nextRise(world, game)) |order| return order;
    const u = under orelse return null;
    return self.nextUpHere(world, game, u) orelse .{ .dig = u };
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
        if (registry.has(Blocked, e) or jobs.claimedByOther(registry, e, game.player)) continue;
        // once that is gone
        if (there == .scaffold and registry.has(Scaffold, e)) continue;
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
        if (registry.has(Blocked, e) or jobs.claimedByOther(registry, e, game.player)) continue;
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

/// The next scaffold to dig: the highest, then the nearest. Those that are gone are
/// forgotten.
pub fn nextScaffold(self: *Blueprint, world: anytype, game: *Game) ?[3]i32 {
    const registry = &game.registry;
    const pos = game.bodyConst().motion.position;
    var best: ?[3]i32 = null;
    var best_distance: f64 = 0;
    var it = registry.view(.{ Planned, Scaffold });
    while (it.next()) |e| {
        // one that isn't up yet may be another's
        if (leaves(game, e)) continue;
        const cell = it.get(Planned, e).cell;
        if (world.getBlock(cell[0], cell[1], cell[2])) |id| if (id != .scaffold) {
            _ = registry.remove(Scaffold, e);
            self.drop(registry, e);
            continue;
        };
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

/// The block the player's feet are in.
fn feetCell(game: *const Game) [3]i32 {
    return pathfind.cellAt(game.bodyConst().motion.position + Pos{ 0, 1e-3, 0 });
}

/// The scaffold of their own, or no one's, that they are standing on, if they are on one, or falling to
/// after digging the one above it.
pub fn scaffoldUnder(self: *const Blueprint, world: anytype, game: *const Game) ?[3]i32 {
    if (game.bodyConst().flying) return null;
    var under = pathfind.above(feetCell(game), -1);
    if (!pathfind.isSolid(world, under)) under[1] -= 1;
    const e = self.get(under) orelse return null;
    const scaffold = game.registry.storageConst(Scaffold).getConst(e) orelse return null;
    if (isOthers(&game.registry, scaffold.*, game.player)) return null;
    // what a player couldn't do is no matter to a builder
    if (game.registry.has(Blocked, e) and !game.registry.has(entities.Villager, game.player)) return null;
    return if (world.getBlock(under[0], under[1], under[2]) == .scaffold) under else null;
}

/// What can be done from up on the scaffold `under` without leaving it: digging from the top down,
/// placing from the bottom up, then other scaffolds.
fn nextUpHere(
    _: *Blueprint,
    world: anytype,
    game: *Game,
    under: [3]i32,
) ?Orders.Order {
    const registry = &game.registry;
    const feet = pathfind.above(under, 1);
    // on top of it, if they are still falling there
    var pos = game.bodyConst().motion.position;
    pos[1] = @floatFromInt(feet[1]);
    const eye = pos + Pos{ 0, Player.eye_height, 0 };
    var dig: ?[3]i32 = null;
    var place: ?Orders.Order.Place = null;
    var scaffold: ?[3]i32 = null;
    var it = registry.view(.{Planned});
    while (it.next()) |e| {
        if (leaves(game, e)) continue;
        const cell = it.get(Planned, e).cell;
        if (pathfind.cellDistance(eye, cell) > reach) continue;
        const id = world.getBlock(cell[0], cell[1], cell[2]) orelse continue;
        const own = cell[0] == feet[0] and cell[2] == feet[2];
        if (registry.has(Clear, e) and clearable(id)) {
            if (own and cell[1] < feet[1]) continue;
            if (dig) |b| if (cell[1] <= b[1]) continue;
            if (pathfind.visibleSpot(world, eye, cell, reach) != null) dig = cell;
        } else if (registry.has(Scaffold, e) and id == .scaffold) {
            if (own) continue;
            if (scaffold) |b| if (cell[1] <= b[1]) continue;
            if (pathfind.visibleSpot(world, eye, cell, reach) != null) scaffold = cell;
        } else if (registry.tryGet(Place, e)) |planned| {
            switch (game.checkBuild(world, cell, planned.item)) {
                // it is near enough from where they land
                .ok, .too_far => {},
                else => continue,
            }
            if (place) |b| {
                if (!before(cell, levelDistance(pos, cell), b.cell, levelDistance(pos, b.cell))) continue;
            }
            place = .{ .cell = cell, .item = planned.item, .planned = true };
        }
    }
    if (dig) |cell| return .{ .dig = cell };
    if (place) |p| return .{ .place = p };
    return if (scaffold) |cell| .{ .dig = cell } else null;
}

/// The next scaffold to get on top of for `climb`, or a chest to take them from; null
/// when the player is up, or can't get there, which leaves its target `Blocked`.
fn nextRise(self: *Blueprint, world: anytype, game: *Game) !?Orders.Order {
    const registry = &game.registry;
    const climb = (registry.tryGet(Climb, game.player) orelse return null).*;
    const target = self.get(climb.target) orelse {
        // someone else did it, or it's off the plan
        _ = registry.remove(Climb, game.player);
        return null;
    };
    const villager = registry.tryGet(entities.Villager, game.player);
    const feet = feetCell(game);
    const up = feet[0] == climb.base[0] and feet[2] == climb.base[2] and feet[1] >= climb.base[1];
    if (up and feet[1] >= climb.top) {
        _ = registry.remove(Climb, game.player);
        return null;
    }
    const cell = if (up) feet else climb.base;
    const missing: u16 = @intCast(climb.top - cell[1]);
    const creative = game.seatConst().mode == .creative;
    const carried = game.seatConst().inventory.countOf(.scaffold);
    if (carried < if (creative) 1 else missing) {
        const chest = if (villager != null)
            Builder.chestWithScaffolds(game, world, missing - carried)
        else
            self.chestWith(world, game, .scaffold);
        if (chest) |at| {
            if (villager != null) try jobs.claim(registry, target, game.player);
            return .{ .take = .{
                .cell = at,
                .item = .scaffold,
                .count = if (creative) 1 else @intCast(missing - carried),
            } };
        }
        if (villager == null) self.needs_scaffolds = true;
        try self.giveUpClimb(game, .scaffold);
        return null;
    }
    if (pathfind.isSolid(world, cell) or !try self.putScaffold(registry, cell, game.player)) {
        try self.giveUpClimb(game, null);
        return null;
    }
    if (villager != null) try jobs.claim(registry, target, game.player);
    return .{ .rise = cell };
}

/// Whoever `game` acts for doesn't climb on, for want of `lacks` if that is why. Their
/// target waits: for a player until they build again, for a builder a while.
pub fn giveUpClimb(self: *Blueprint, game: *Game, lacks: ?ItemId) !void {
    const registry = &game.registry;
    const climb = (registry.tryGet(Climb, game.player) orelse return).*;
    _ = registry.remove(Climb, game.player);
    const e = self.get(climb.target) orelse return;
    if (registry.has(entities.Villager, game.player)) {
        try jobs.skip(registry, e, lacks);
    } else try block(registry, e);
}

/// Starts climbing for the block of `e`, which is out of reach; false when that won't do.
pub fn startClimb(self: *Blueprint, world: anytype, game: *Game, e: Entity) !bool {
    const registry = &game.registry;
    if (game.bodyConst().flying or registry.has(Scaffold, e) and
        isOthers(registry, registry.get(Scaffold, e).*, game.player)) return false;
    if (registry.tryGet(Climbed, e)) |climbed| {
        if (climbed.by.eql(game.player)) return false;
    }
    const target = registry.get(Planned, e).cell;
    const climb = try self.climbFor(world, game, target, 0) orelse return false;
    try setClimb(registry, game.player, climb);
    if (registry.tryGet(Climbed, e)) |climbed| {
        climbed.by = game.player;
    } else _ = try registry.emplace(Climbed, e, .{ .by = game.player });
    return true;
}

fn setClimb(registry: *Registry, who: Entity, climb: Climb) !void {
    if (registry.tryGet(Climb, who)) |old| {
        old.* = climb;
    } else _ = try registry.emplace(Climb, who, climb);
}

/// Whether someone else climbs where the feet are at `base` on the ground, or has their
/// scaffolds there.
fn climbedByOther(self: *const Blueprint, game: *const Game, base: [3]i32) bool {
    const registry = &game.registry;
    const climbs = registry.storageConst(Climb);
    for (climbs.entities.items, climbs.values.items) |who, climb| {
        if (who.eql(game.player)) continue;
        if (climb.base[0] == base[0] and climb.base[2] == base[2]) return true;
    }
    const e = self.get(pathfind.above(base, -1)) orelse return false;
    const scaffold = registry.storageConst(Scaffold).getConst(e) orelse return false;
    return isOthers(registry, scaffold.*, game.player);
}

/// Where to climb for the block at `target`: next to it, or under it, where the fewest
/// scaffolds do, then the nearest to the player; or with `skipped`, the next best after
/// that many. Where there is a way to goes before all the rest, such as a roof.
fn climbFor(
    self: *const Blueprint,
    world: anytype,
    game: *Game,
    target: [3]i32,
    skipped: u8,
) !?Climb {
    const side = 2 * climb_distance + 1;
    const Spot = struct {
        climb: Climb,
        distance: f64,
        reached: bool = false,

        fn better(_: void, a: @This(), b: @This()) bool {
            if (a.reached != b.reached) return a.reached;
            const a_height = a.climb.top - a.climb.base[1];
            const b_height = b.climb.top - b.climb.base[1];
            if (a_height != b_height) return a_height < b_height;
            return a.distance < b.distance;
        }
    };
    var spots: [side * side]Spot = undefined;
    var len: usize = 0;
    const sight = if (self.get(target)) |e| !game.registry.has(Place, e) or
        game.registry.has(Clear, e) else true;
    for (0..side) |i| for (0..side) |j| {
        const x = target[0] + @as(i32, @intCast(i)) - climb_distance;
        const z = target[2] + @as(i32, @intCast(j)) - climb_distance;
        // from below the block itself, so not through it
        const under = x == target[0] and z == target[2];
        const from: [3]i32 = .{ x, if (under) target[1] - 1 else target[1], z };
        if (pathfind.isSolid(world, from)) continue;
        const base = pathfind.groundUnder(world, from);
        if (!pathfind.isSolid(world, pathfind.above(base, -1))) continue;
        if (self.climbedByOther(game, base)) continue;
        const top = self.climbTop(world, game, target, base, sight) orelse continue;
        spots[len] = .{
            .climb = .{
                .target = target,
                .base = base,
                .top = top,
                .skipped = skipped,
            },
            .distance = levelDistance(game.bodyConst().motion.position, base),
        };
        len += 1;
    };
    if (len == 0) return null;
    std.mem.sort(Spot, spots[0..len], {}, Spot.better);
    // looking for a way to the best one tells of the others too
    _ = try game.finder.find(
        game.allocator,
        world,
        .walk,
        feetCell(game),
        .{ .stand = spots[0].climb.base },
        pathfind.default_limit,
    );
    for (spots[0..len]) |*spot| spot.reached = game.finder.reached(spot.climb.base);
    std.mem.sort(Spot, spots[0..len], {}, Spot.better);
    return if (skipped < len) spots[skipped].climb else null;
}

/// How high to climb from `base` to get at `target`, with room all the way up, past
/// nothing that is planned.
fn climbTop(
    self: *const Blueprint,
    world: anytype,
    game: *const Game,
    target: [3]i32,
    base: [3]i32,
    sight: bool,
) ?i32 {
    var feet = base;
    while (feet[1] <= target[1] + 1) : (feet[1] += 1) {
        // the feet and the head; the ones below were looked at before
        for ([_]i32{ 0, 1 }) |up| {
            const cell = pathfind.above(feet, up);
            if (std.meta.eql(cell, target) or !pathfind.hasRoom(world, feet)) return null;
            if (self.itemAt(&game.registry, cell) != null) return null;
        }
        // standing there already would do, but there is no way to it
        const eye = pathfind.spot(.walk, feet) + Pos{ 0, Player.eye_height, 0 };
        if (pathfind.cellDistance(eye, target) > reach) continue;
        if (sight and pathfind.visibleSpot(world, eye, target, reach) == null) continue;
        return if (feet[1] > base[1]) feet[1] else null;
    }
    return null;
}

/// Whether a block may be marked to be dug: not what never breaks, nor what holds things.
pub fn clearable(id: BlockId) bool {
    return id.isTargetable() and id != .bedrock and Containers.Kind.of(id) == null;
}

/// How far `cell` is from `pos` on the level, squared.
pub fn levelDistance(pos: Pos, cell: [3]i32) f64 {
    const dx = @as(f64, @floatFromInt(cell[0])) + 0.5 - pos[0];
    const dz = @as(f64, @floatFromInt(cell[2])) + 0.5 - pos[2];
    return dx * dx + dz * dz;
}

/// Whether the block `a` is placed before `b`: the lower one, then the nearer.
pub fn before(a: [3]i32, a_distance: f64, b: [3]i32, b_distance: f64) bool {
    if (a[1] != b[1]) return a[1] < b[1];
    if (a_distance != b_distance) return a_distance < b_distance;
    return std.mem.lessThan(i32, &a, &b);
}

/// An order ended, done or not: takes what's done off the plan of `game`, and marks what
/// couldn't be, unless the player can climb for it. The order may not be from `next`;
/// then this changes nothing, unless the plan was to dig there too.
pub fn ended(self: *Blueprint, world: anytype, game: *Game, was: Orders.Step.Ended) !void {
    const registry = &game.registry;
    const planned = self.get(was.order.target());
    switch (was.order) {
        .walk => {},
        .dig => |cell| {
            const e = planned orelse return;
            if (!self.clears(registry, cell)) return;
            if (!was.done) return self.failed(world, game, e, was.short);
            self.dug(registry, e);
        },
        .place => |p| {
            if (!p.planned) return;
            const e = planned orelse return;
            if (!was.done) return self.failed(world, game, e, was.short);
            self.unplan(registry, p.cell);
        },
        .store => {},
        .take => |t| if (!was.done) {
            try self.empty.append(registry.allocator, .{ .cell = t.cell, .item = t.item });
        },
        .rise => |cell| if (!was.done) {
            const climb = (registry.tryGet(Climb, game.player) orelse return).*;
            // from another place, unless it's halfway up
            const again = if (std.meta.eql(cell, climb.base) and climb.skipped + 1 < max_climbs)
                try self.climbFor(world, game, climb.target, climb.skipped + 1)
            else
                null;
            if (again) |other| try setClimb(registry, game.player, other) else try self.giveUpClimb(game, null);
        },
    }
}

/// The block of `e` is gone, whoever dug it: what is to be placed there is left.
pub fn dug(self: *Blueprint, registry: *Registry, e: Entity) void {
    self.touch(registry, registry.get(Planned, e).cell);
    _ = registry.remove(Clear, e);
    _ = registry.remove(Scaffold, e);
    self.drop(registry, e);
}

fn failed(self: *Blueprint, world: anytype, game: *Game, e: Entity, short: bool) !void {
    if (short and self.building and try self.startClimb(world, game, e)) return;
    try block(&game.registry, e);
}

/// How many of one block the plan takes.
pub const Need = struct { item: ItemId, count: u32 };

/// What the plan takes, in the order of the item ids, as many kinds as `buf` holds.
pub fn needs(registry: *const Registry, buf: []Need) []Need {
    var len: usize = 0;
    for (registry.storageConst(Place).values.items) |entry| addNeed(buf, &len, entry.item);
    return sortedNeeds(buf[0..len]);
}

/// What `building` takes on level ground, as `needs` gives it.
pub fn buildingNeeds(building: structures.Building, buf: []Need) []Need {
    var len: usize = 0;
    var it = building.cells(.{ 0, 0, 0 });
    while (it.next()) |cell| if (cell.item) |item| addNeed(buf, &len, item);
    return sortedNeeds(buf[0..len]);
}

fn addNeed(buf: []Need, len: *usize, item: ItemId) void {
    for (buf[0..len.*]) |*need| if (need.item == item) {
        need.count += 1;
        return;
    };
    if (len.* == buf.len) return;
    buf[len.*] = .{ .item = item, .count = 1 };
    len.* += 1;
}

fn sortedNeeds(all: []Need) []Need {
    std.mem.sort(Need, all, {}, struct {
        fn less(_: void, a: Need, b: Need) bool {
            return @backingInt(a.item) < @backingInt(b.item);
        }
    }.less);
    return all;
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
        .erase => self.unplan(registry, cell),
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

/// How planning a building went.
pub const Planning = enum {
    planned,
    /// planned, but builders leave some of it, which is on no settlement's land
    partly_off_land,
    /// not planned: the plan has no room for all of it
    full,
    /// not planned: some of its site isn't loaded
    not_loaded,
};

/// how deep the dips under a building's floor are filled
const foundation = 2;

/// Plans `building` with its lowest corner at `corner`, all of it or nothing: what is in
/// its way is to be dug, and dips under its floor are filled with cobblestone. It takes
/// the place of what was planned there. Hearths, beds, chests, furnaces and bedrock stay,
/// and the building goes around them.
pub fn planBuilding(
    self: *Blueprint,
    registry: *Registry,
    world: anytype,
    building: structures.Building,
    corner: [3]i32,
) !Planning {
    // first only looks at what it takes
    var after = self.count();
    var on_land = true;
    var it = building.cells(corner);
    while (it.next()) |cell| {
        const there = world.getBlock(cell.at[0], cell.at[1], cell.at[2]) orelse return .not_loaded;
        const work = self.workAt(registry, there, cell);
        if (!std.meta.eql(work, .{}) and Settlements.around(registry, cell.at) == null) on_land = false;
        if (self.get(cell.at)) |e| {
            // a scaffold there is still to go
            if (std.meta.eql(work, .{}) and !registry.has(Scaffold, e)) after -= 1;
        } else if (!std.meta.eql(work, .{})) after += 1;
        if (!cell.floor) continue;
        for (1..foundation + 1) |down| {
            const under = below(cell.at, down);
            if (world.getBlock(under[0], under[1], under[2]) == null) return .not_loaded;
            if (!self.free(registry, world, under)) break;
            if (self.get(under) == null) after += 1;
        }
    }
    if (after > capacity) return .full;

    // what was planned goes first, to make room for the rest
    it = building.cells(corner);
    while (it.next()) |cell| self.unplan(registry, cell.at);
    it = building.cells(corner);
    while (it.next()) |cell| {
        const there = world.getBlock(cell.at[0], cell.at[1], cell.at[2]).?;
        const work = self.workAt(registry, there, cell);
        if (work.clear) std.debug.assert(try self.putClear(registry, cell.at));
        if (work.place) |item| std.debug.assert(try self.put(registry, cell.at, item));
        if (!cell.floor) continue;
        for (1..foundation + 1) |down| {
            const under = below(cell.at, down);
            if (!self.free(registry, world, under)) break;
            std.debug.assert(try self.put(registry, under, .cobblestone));
        }
    }
    return if (on_land) .planned else .partly_off_land;
}

const Work = struct { clear: bool = false, place: ?ItemId = null };

/// What is to be done for `cell` of a building, with the block `there` now.
pub fn workAt(
    self: *const Blueprint,
    registry: *const Registry,
    there: BlockId,
    cell: structures.Building.Cell,
) Work {
    if (!there.isSolid()) return .{ .place = cell.item };
    if (cell.item) |item| if (item.block() == there) return .{};
    if (!clearable(there) or there == .hearth or there == .bed) return .{};
    // a scaffold that is to go anyway needs no other mark
    const goes = if (self.get(cell.at)) |e| registry.has(Scaffold, e) else false;
    return .{ .clear = !goes, .place = cell.item };
}

fn below(cell: [3]i32, down: usize) [3]i32 {
    return .{ cell[0], cell[1] - @as(i32, @intCast(down)), cell[2] };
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
            .scaffold = registry.has(Scaffold, e),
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
    // with as many scaffolds again
    if (total > 2 * capacity) return error.TooLarge;
    for (0..total) |_| {
        var cell: [3]i32 = undefined;
        for (&cell) |*v| v.* = try in.takeInt(i32, .little);
        // far outside any world; coordinates next to it must not overflow
        for (cell) |v| if (@abs(v) > max_coordinate) return error.BadCell;
        const flags: Flags = if (from == 1) .{ .place = true } else @bitCast(try in.takeByte());
        if (flags._ != 0 or flags == Flags{}) return error.BadFlags;
        if (flags.place) _ = try self.put(registry, cell, try takeItem(&in));
        if (flags.clear) _ = try self.putClear(registry, cell);
        if (flags.scaffold) _ = try self.putScaffold(registry, cell, null);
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
        try plan.ended(&world, &game, .{ .order = order, .done = true });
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
        const done = (try Orders.playOne(&orders, &world, &game, 30)).?;
        built += @intFromBool(done.done);
        try plan.ended(&world, &game, done);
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

test "a building's site is dug and filled, and what people need there stays" {
    var world: Game.TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 40.5, 0, 40.5 });
    defer game.deinit();
    const reg = &game.registry;
    const plan = &game.blueprint;
    const building: structures.Building = .{ .structure = &structures.catalog[0] };
    const corner = building.cornerAt(.{ 3, 0, 3 });
    try testing.expectEqual([3]i32{ 0, -1, 0 }, corner);
    try world.setBlock(3, 0, 3, .hearth);
    try game.settlements.placed(reg, .{ 3, 0, 3 }, .hearth);
    try world.setBlock(2, 0, 3, .chest);
    try world.setBlock(4, 0, 3, .bed);
    // a hill in the room, a wall that is there already, and flowers, which go by themselves
    try world.setBlock(3, 1, 4, .dirt);
    try world.setBlock(1, 0, 1, .planks);
    try world.setBlock(5, 0, 4, .poppy);
    // dips under the floor, one, two and three deep
    for ([_]i32{ 1, 2, 3 }) |deep| for (1..@intCast(deep + 2)) |down| {
        try world.setBlock(deep, -@as(i32, @intCast(down)), 3, .air);
    };
    // what was planned there makes way
    _ = try plan.put(reg, .{ 3, 1, 3 }, .glass);

    try testing.expectEqual(.planned, try plan.planBuilding(reg, &world, building, corner));
    for ([_][3]i32{ .{ 3, 0, 3 }, .{ 2, 0, 3 }, .{ 4, 0, 3 }, .{ 1, 0, 1 }, .{ 5, 0, 4 }, .{ 3, 1, 3 } }) |cell| {
        try testing.expectEqual(null, plan.get(cell));
    }
    try testing.expect(plan.clears(reg, .{ 3, 1, 4 }));
    try testing.expectEqual(null, plan.itemAt(reg, .{ 3, 1, 4 }));
    // the floor takes the place of the ground
    try testing.expect(plan.clears(reg, .{ 5, -1, 3 }));
    try testing.expectEqual(.planks, plan.itemAt(reg, .{ 5, -1, 3 }).?);
    try testing.expectEqual(null, plan.get(.{ 5, -2, 3 }));
    for ([_]i32{ 1, 2, 3 }) |deep| for (1..5) |down| {
        const want: ?ItemId = if (down == 1)
            .planks
        else if (down <= @min(deep, foundation) + 1)
            .cobblestone
        else
            null;
        try testing.expectEqual(want, plan.itemAt(reg, .{ deep, -@as(i32, @intCast(down)), 3 }));
    };

    // the same again changes nothing
    const count_before = plan.count();
    try testing.expectEqual(.planned, try plan.planBuilding(reg, &world, building, corner));
    try testing.expectEqual(count_before, plan.count());
    // off the settlement's land
    try testing.expectEqual(.partly_off_land, try plan.planBuilding(reg, &world, building, .{ 32, -1, 0 }));
}

test "a building that doesn't fit in the plan isn't planned at all" {
    var world: Game.TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const reg = &game.registry;
    const plan = &game.blueprint;
    const building: structures.Building = .{ .structure = &structures.catalog[0] };
    _ = try plan.planBuilding(reg, &world, building, .{ 0, -1, 0 });
    const takes = plan.count();
    plan.clear(reg);
    for (0..capacity - takes + 1) |i| {
        try testing.expect(try plan.put(reg, .{ @intCast(i), 100, 0 }, .planks));
    }
    try testing.expectEqual(.full, try plan.planBuilding(reg, &world, building, .{ 0, -1, 0 }));
    try testing.expectEqual(capacity - takes + 1, plan.count());
    plan.unplan(reg, .{ 0, 100, 0 });
    try testing.expectEqual(.partly_off_land, try plan.planBuilding(reg, &world, building, .{ 0, -1, 0 }));
    try testing.expectEqual(capacity, plan.count());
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
        const done = (try Orders.playOne(&orders, &world, &game, 30)).?;
        switch (order) {
            .dig => |cell| {
                try testing.expect(places == 0 and cell[1] <= last_y);
                last_y = cell[1];
                digs += 1;
            },
            .place => places += 1,
            .walk, .take, .store, .rise => unreachable,
        }
        try plan.ended(&world, &game, done);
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
        const done = try Orders.playOne(&orders, world, game, 30) orelse return error.TookTooLong;
        try plan.ended(world, game, done);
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

/// How many scaffolds are left standing around the origin.
fn scaffoldsIn(world: *TestWorld) usize {
    var n: usize = 0;
    for (0..40) |x| for (0..30) |y| for (0..40) |z| {
        const at_x = @as(i32, @intCast(x)) - 20;
        const at_z = @as(i32, @intCast(z)) - 20;
        if (world.getBlock(at_x, @intCast(y), at_z) == .scaffold) n += 1;
    };
    return n;
}

test "the player climbs on scaffolds to build a tower, and takes them away again" {
    for ([_]Game.Mode{ .survival, .creative }) |mode| {
        var world: TestWorld = .{};
        defer world.deinit();
        var game = try testGame();
        defer game.deinit();
        game.setMode(mode);
        game.seat().inventory = .{};
        game.seat().inventory.slots[0] = .of(.planks, 64);
        game.seat().inventory.slots[1] = .of(.scaffold, 30);
        const reg = &game.registry;
        const plan = &game.blueprint;
        // a pillar 14 high with a roof
        for (0..14) |y| _ = try plan.put(reg, .{ 6, @intCast(y), 3 }, .planks);
        for (0..3) |x| for (0..3) |z| {
            _ = try plan.put(reg, .{ @intCast(x + 5), 14, @intCast(z + 2) }, .planks);
        };
        try buildAll(&world, &game, 400);
        try testing.expectEqual(0, plan.count());
        for (0..15) |y| try testing.expectEqual(.planks, world.getBlock(6, @intCast(y), 3).?);
        try testing.expectEqual(.planks, world.getBlock(7, 14, 4).?);
        try testing.expectEqual(0, scaffoldsIn(&world));
        try testing.expect(!plan.needs_scaffolds);
        // back on the ground, unhurt
        // off the last scaffold, picking it up
        for (0..60) |_| _ = try game.tick(&world, .{}, 1, 1.0 / 60.0);
        try testing.expectEqual(30, game.seat().inventory.countOf(.scaffold));
        try testing.expect(game.bodyConst().motion.position[1] < 0.1);
        try testing.expectEqual(Game.max_health, game.healthConst().points);
    }
}

test "the player climbs from the ground, not from a roof there is no way to" {
    var world: Game.TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.setPeaceful(true);
    game.seat().inventory.slots[0] = .of(.planks, 1);
    game.seat().inventory.slots[1] = .of(.scaffold, 20);
    // a tower on a roof, which would take fewer scaffolds
    for (4..11) |x| for (4..11) |z| try world.setBlock(@intCast(x), 5, @intCast(z), .stone);
    for (6..12) |y| try world.setBlock(7, @intCast(y), 7, .stone);
    _ = try game.blueprint.put(&game.registry, .{ 7, 12, 7 }, .planks);
    const climb = (try game.blueprint.climbFor(&world, &game, .{ 7, 12, 7 }, 0)).?;
    try testing.expectEqual(0, climb.base[1]);
}

test "without enough scaffolds the high blocks are left, and a chest helps" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    game.seat().inventory.slots[0] = .of(.planks, 20);
    const reg = &game.registry;
    const plan = &game.blueprint;
    for (0..10) |y| _ = try plan.put(reg, .{ 6, @intCast(y), 3 }, .planks);
    try buildAll(&world, &game, 100);
    try testing.expect(plan.needs_scaffolds);
    const left = plan.count();
    try testing.expect(left > 0 and left < 10);
    try testing.expectEqual(0, scaffoldsIn(&world));

    const chest = [3]i32{ -4, 0, 0 };
    try world.setBlock(chest[0], chest[1], chest[2], .chest);
    try game.containers.create(reg, chest, .chest);
    Containers.slots(reg, game.containers.get(chest).?)[0] = .of(.scaffold, 20);
    try buildAll(&world, &game, 100);
    try testing.expectEqual(0, plan.count());
    try testing.expect(!plan.needs_scaffolds);
    try testing.expectEqual(0, scaffoldsIn(&world));
}

test "scaffolds left standing are remembered in the save, and dug when building goes on" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    game.seat().inventory.slots[1] = .of(.scaffold, 20);
    const reg = &game.registry;
    const plan = &game.blueprint;
    // two of them high up, as after falling off
    for (0..8) |y| {
        const cell = [3]i32{ 5, @intCast(y), 0 };
        try world.setBlock(cell[0], cell[1], cell[2], .scaffold);
        try testing.expect(try plan.putScaffold(reg, cell, null));
    }
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try plan.encode(reg, &data);
    try plan.decode(reg, data.items);
    try testing.expectEqual(8, plan.count());
    // taking the plan off there leaves them known
    plan.unplan(reg, .{ 5, 0, 0 });
    try testing.expectEqual(8, plan.count());
    try buildAll(&world, &game, 100);
    try testing.expectEqual(0, plan.count());
    try testing.expectEqual(0, scaffoldsIn(&world));
}

test "high ground is cleared from scaffolds too" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    game.seat().inventory.slots[1] = .of(.scaffold, 20);
    // a thin spire, dug from its top
    for (0..11) |y| try world.setBlock(6, @intCast(y), 0, .dirt);
    var drag: Drag = .init(.clear, .{ 6, 0, 0 }, .{ 0, 1, 0 }, false);
    drag.deepen(10);
    try testing.expect(try game.blueprint.apply(&game.registry, &world, drag));
    try buildAll(&world, &game, 100);
    try testing.expectEqual(0, game.blueprint.count());
    for (0..11) |y| try testing.expectEqual(.air, world.getBlock(6, @intCast(y), 0).?);
    try testing.expectEqual(0, scaffoldsIn(&world));
}

test "what is planned doesn't change the game's digest" {
    var game = try testGame();
    defer game.deinit();
    const before_plan = game.digest();
    _ = try game.blueprint.put(&game.registry, .{ 3, 0, 0 }, .planks);
    _ = try game.blueprint.putClear(&game.registry, .{ 4, 0, 0 });
    _ = try game.blueprint.putScaffold(&game.registry, .{ 5, 0, 0 }, null);
    try testing.expectEqual(before_plan, game.digest());
}

test "a shared change is taken as it is, and one that is no good isn't" {
    var game = try testGame();
    defer game.deinit();
    const reg = &game.registry;
    const plan = &game.blueprint;
    const far = std.math.minInt(i32);
    const bad = [_]Shared{
        .{ .at = .{ far, 0, 0 }, .clear = true },
        .{ .at = .{ 1, 0, 0 }, .place = .stick },
        .{ .at = .{ 1, 0, 0 }, .place = @fromBackingInt(9999) },
    };
    for (bad) |one| try plan.setShared(reg, one, false);
    try testing.expectEqual(0, plan.count());
    // the sender hears that it isn't planned
    const refused = try plan.takeChanged(reg, testing.allocator);
    defer testing.allocator.free(refused);
    try testing.expectEqualSlices(Shared, &.{.{ .at = .{ 1, 0, 0 } }}, refused);

    const one: Shared = .{
        .at = .{ 1, 0, 0 },
        .place = .planks,
        .clear = true,
    };
    // from the host it isn't sent back; from anyone else it's passed on
    try plan.setShared(reg, one, true);
    try testing.expectEqual(0, plan.changed.count());
    try testing.expectEqual(one, plan.sharedAt(reg, one.at));
    try plan.setShared(reg, .{ .at = one.at }, false);
    try testing.expectEqual(0, plan.count());
    const passed = try plan.takeChanged(reg, testing.allocator);
    defer testing.allocator.free(passed);
    try testing.expectEqualSlices(Shared, &.{.{ .at = one.at }}, passed);

    // scaffolds are each player's own, and stay when the plan there goes
    try testing.expect(try plan.putScaffold(reg, one.at, null));
    try plan.setShared(reg, one, true);
    try plan.setShared(reg, .{ .at = one.at }, true);
    try testing.expect(reg.has(Scaffold, plan.get(one.at).?));
    const all = try plan.sharedAll(reg, testing.allocator);
    defer testing.allocator.free(all);
    try testing.expectEqual(0, all.len);
}

test "building comes out the same when its input is replayed" {
    var steps: std.ArrayList(@import("input.zig").TickInput) = .empty;
    defer steps.deinit(testing.allocator);
    var digests: [2]u64 = undefined;
    for (&digests, 0..) |*digest, round| {
        var world: TestWorld = .{};
        defer world.deinit();
        var game = try testGame();
        defer game.deinit();
        const reg = &game.registry;
        // something to dig, scaffolds in a chest, and a pillar to climb for
        try world.setBlock(6, 0, 3, .dirt);
        const chest = [3]i32{ -4, 0, 0 };
        try world.setBlock(chest[0], chest[1], chest[2], .chest);
        try game.containers.create(reg, chest, .chest);
        const slots = Containers.slots(reg, game.containers.get(chest).?);
        slots[0] = .of(.scaffold, 20);
        slots[1] = .of(.planks, 20);
        if (round == 0) {
            const plan = &game.blueprint;
            _ = try plan.putClear(reg, .{ 6, 0, 3 });
            for (0..9) |y| _ = try plan.put(reg, .{ 6, @intCast(y), 3 }, .planks);
            Orders.recorded = &steps;
            defer Orders.recorded = null;
            try buildAll(&world, &game, 200);
            try testing.expectEqual(0, plan.count());
        } else for (steps.items) |tick| {
            _ = try game.tick(&world, tick, 1, 1.0 / 60.0);
        }
        for (0..9) |y| try testing.expectEqual(.planks, world.getBlock(6, @intCast(y), 3).?);
        try testing.expectEqual(0, scaffoldsIn(&world));
        digest.* = game.digest();
    }
    try testing.expectEqual(digests[0], digests[1]);
}
