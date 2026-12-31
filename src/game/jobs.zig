//! What the villagers' jobs have in common (Builder.zig, Gatherer.zig): who is on what,
//! what is left alone for a while, and the settlement's chests.
//!
//! A job's `next` picks one thing at a time for a villager's `Orders`, as
//! `Blueprint.next` does for the player. What they are on, a planned block or a dropped
//! item, is `Claimed`, so that nobody else goes for it, and what they couldn't do is
//! `Skipped` for a while: the rest may get them there.

const std = @import("std");
const Game = @import("Game.zig");
const Blueprint = @import("Blueprint.zig");
const Builder = @import("Builder.zig");
const Gatherer = @import("Gatherer.zig");
const Containers = @import("Containers.zig");
const Settlements = @import("Settlements.zig");
const Orders = @import("Orders.zig");
const Order = Orders.Order;
const ItemId = @import("item.zig").ItemId;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Villager = entities.Villager;

/// What a villager does for their settlement.
pub const Job = enum(u8) {
    idle,
    /// builds what is planned on its land (Builder.zig)
    builder,
    /// digs what is marked on its land, and brings what lies there to its chests
    /// (Gatherer.zig)
    gatherer,

    /// The one after it, around to the first.
    pub fn next(self: Job) Job {
        const all = std.enums.values(Job);
        return all[(@backingInt(self) + 1) % all.len];
    }

    /// What to call someone who does it.
    pub fn title(self: Job) []const u8 {
        return switch (self) {
            .idle => "Idle",
            .builder => "Builder",
            .gatherer => "Gatherer",
        };
    }

    /// What someone with it does, after their name.
    pub fn about(self: Job) []const u8 {
        return switch (self) {
            .idle => "takes a break",
            .builder => "builds what's planned in the settlement",
            .gatherer => "digs what's marked, and gathers what lies around",
        };
    }
};

/// A villager is on their way to it.
pub const Claimed = struct { by: Entity };

/// A villager couldn't do it; it's tried again after `seconds`.
pub const Skipped = struct { seconds: f32 };

/// how long that is
const skip_seconds = 20.0;
/// The next thing for the villager whom `game` acts for to do, by their `job`, for the
/// settlement of `hearth`; null for nothing. `Villager.lacks` then says what they would
/// need for more.
pub fn next(game: *Game, world: anytype, job: Job, hearth: [3]i32) !?Order {
    const registry = &game.registry;
    release(registry, game.player);
    registry.get(Villager, game.player).lacks = null;
    const settlement = game.settlements.at(registry, hearth) orelse return null;
    return switch (job) {
        // with things from the job they had
        .idle => putAway(game, world, settlement),
        .builder => Builder.next(game, world, hearth, settlement),
        .gatherer => Gatherer.next(game, world, hearth, settlement),
    };
}

/// Notes that the villager `who` is on `e`.
pub fn claim(registry: *Registry, e: Entity, who: Entity) !void {
    if (registry.tryGet(Claimed, e)) |claimed| {
        claimed.by = who;
    } else _ = try registry.emplace(Claimed, e, .{ .by = who });
}

/// Whether anyone at home at `hearth` has `job`.
pub fn anyone(registry: *const Registry, hearth: [3]i32, job: Job) bool {
    for (registry.storageConst(Villager).values.items) |v| {
        if (v.job == job and !v.following and v.livesAt(hearth)) return true;
    }
    return false;
}

/// Whether someone other than `who` is on `e`.
pub fn claimedByOther(registry: *const Registry, e: Entity, who: Entity) bool {
    const claimed = registry.storageConst(Claimed).getConst(e) orelse return false;
    if (claimed.by.eql(who) or !registry.valid(claimed.by)) return false;
    // a villager who does something else now has let go of it
    const villager = registry.storageConst(Villager).getConst(claimed.by) orelse return false;
    return villager.job != .idle;
}

/// Lets go of what the villager `who` was on.
pub fn release(registry: *Registry, who: Entity) void {
    var it = registry.view(.{Claimed});
    while (it.next()) |e| {
        if (it.get(Claimed, e).by.eql(who)) _ = registry.remove(Claimed, e);
    }
}

/// Lets time pass for what was skipped.
pub fn tickSkipped(registry: *Registry, seconds: f32) void {
    var it = registry.view(.{Skipped});
    while (it.next()) |e| {
        const skipped = it.get(Skipped, e);
        skipped.seconds -= seconds;
        if (skipped.seconds <= 0) _ = registry.remove(Skipped, e);
    }
}

/// A planned block to go for.
pub const Best = struct {
    e: Entity,
    cell: [3]i32,
    distance: f64,

    pub fn before(a: Best, b: Best) bool {
        return Blueprint.before(a.cell, a.distance, b.cell, b.distance);
    }
};

/// Whether a player was told to do something at `cell`.
pub fn playerIsOn(registry: *const Registry, cell: [3]i32) bool {
    const all = registry.storageConst(Orders);
    for (all.entities.items, all.values.items) |e, *orders| {
        if (registry.has(Villager, e)) continue;
        if (orders.digs(cell) or orders.placedAt(cell) != null) return true;
    }
    return false;
}

/// Whether the villager whom `game` acts for carries `item`, or `stock` has it.
pub fn has(game: *const Game, stock: []const Blueprint.Need, item: ItemId) bool {
    if (game.seatConst().inventory.countOf(item) > 0) return true;
    for (stock) |kind| if (kind.item == item) return true;
    return false;
}

/// The nearest chest of `settlement` that has `item`, or has room for it.
pub fn chestFor(
    game: *const Game,
    world: anytype,
    settlement: Entity,
    item: ItemId,
    what: enum { take, store },
) ?[3]i32 {
    const registry = &game.registry;
    const pos = game.bodyConst().motion.position;
    var best: ?[3]i32 = null;
    var best_distance: f64 = 0;
    var it = game.containers.map.iterator();
    while (it.next()) |entry| {
        const cell = entry.key_ptr.*;
        const chest = registry.storageConst(Containers.Chest).getConst(entry.value_ptr.*) orelse continue;
        for (chest.slots) |slot| {
            if (slot.count > 0 and slot.item == item) {
                if (what == .take or slot.roomFor(item) > 0) break;
            } else if (what == .store and slot.count == 0) break;
        } else continue;
        if (world.getBlock(cell[0], cell[1], cell[2]) != .chest) continue;
        if (!Settlements.owns(registry, settlement, cell)) continue;
        const distance = Game.cellDistance(pos, cell);
        if (best) |b| {
            if (distance > best_distance) continue;
            // the same whatever order they are in
            if (distance == best_distance and !std.mem.lessThan(i32, &cell, &b)) continue;
        }
        best = cell;
        best_distance = distance;
    }
    return best;
}

/// What the villager carries goes back into a chest.
pub fn putAway(game: *const Game, world: anytype, settlement: Entity) ?Order {
    for (game.seatConst().inventory.slots) |slot| {
        if (slot.count == 0) continue;
        const chest = chestFor(game, world, settlement, slot.item, .store) orelse continue;
        return .{ .store = .{ .cell = chest, .item = slot.item } };
    }
    return null;
}

/// An order of the villager whom `game` acts for ended: what is done goes off the plan,
/// and what couldn't be waits.
pub fn ended(game: *Game, world: anytype, was: Orders.Step.Ended) !void {
    const registry = &game.registry;
    switch (was.order) {
        .store, .rise => return,
        .dig, .place => if (was.done) return game.blueprint.ended(world, game, was),
        .take => if (was.done) return,
        // to a dropped item, which is gone if they got it
        .walk => {},
    }
    var it = registry.view(.{Claimed});
    while (it.next()) |e| {
        if (!it.get(Claimed, e).by.eql(game.player)) continue;
        if (!registry.has(Skipped, e)) _ = try registry.emplace(Skipped, e, .{ .seconds = skip_seconds });
    }
}
