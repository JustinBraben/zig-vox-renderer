//! What the villagers' jobs have in common (Builder.zig, Gatherer.zig, Farmer.zig,
//! Guard.zig): who is on what, what is left alone for a while, and the settlement's chests.
//!
//! A job's `next` picks one thing at a time for a villager's `Orders`, as
//! `Blueprint.next` does for the player. What they are on, a planned block, a crop or a
//! dropped item, is `Claimed`, so that nobody else goes for it, and what they couldn't do is
//! `Skipped` for a while: the rest may get them there.

const std = @import("std");
const Game = @import("Game.zig");
const Blueprint = @import("Blueprint.zig");
const Builder = @import("Builder.zig");
const Gatherer = @import("Gatherer.zig");
const Farmer = @import("Farmer.zig");
const Guard = @import("Guard.zig");
const Inventory = @import("Inventory.zig");
const pathfind = @import("pathfind.zig");
const Containers = @import("Containers.zig");
const Settlements = @import("Settlements.zig");
const Orders = @import("Orders.zig");
const Order = Orders.Order;
const ItemId = @import("item.zig").ItemId;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Villager = entities.Villager;
const Item = entities.Item;

/// What a villager does for their settlement.
pub const Job = enum(u8) {
    idle,
    /// builds what is planned on its land (Builder.zig)
    builder,
    /// digs what is marked on its land, and brings what lies there to its chests
    /// (Gatherer.zig)
    gatherer,
    /// harvests and plants on its land, and makes bread (Farmer.zig)
    farmer,
    /// fights the shades on its land (Guard.zig)
    guard,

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
            .farmer => "Farmer",
            .guard => "Guard",
        };
    }

    /// What someone with it does, after their name.
    pub fn about(self: Job) []const u8 {
        return switch (self) {
            .idle => "takes a break",
            .builder => "builds what's planned in the settlement",
            .gatherer => "digs what's marked, and gathers what lies around",
            .farmer => "plants, harvests and bakes bread",
            .guard => "fights the shades that come near",
        };
    }

    /// Whether they pick up what they walk over.
    pub fn gathers(self: Job) bool {
        return self == .gatherer or self == .farmer;
    }
};

/// A villager is on their way to it.
pub const Claimed = struct { by: Entity };

/// A villager couldn't do it; it's tried again after `seconds`.
pub const Skipped = struct {
    seconds: f32,
    /// what was missing for it, if that is why
    lacks: ?ItemId = null,
};

/// how long that is
const skip_seconds = 20.0;
/// what lies this near (blocks, level) is picked up before they go on
pub const near = 6.0;

/// a villager eats this often, in seconds: once a day, as long as a day is by default
pub const meal_seconds = 600.0;

/// The next thing for the villager whom `game` acts for to do, by their `job`, for the
/// settlement of `hearth`; null for nothing. `Villager.lacks` then says what they would
/// need for more.
pub fn next(game: *Game, world: anytype, job: Job, hearth: [3]i32) !?Order {
    const registry = &game.registry;
    release(registry, game.player);
    registry.get(Villager, game.player).lacks = null;
    const settlement = game.settlements.at(registry, hearth) orelse return null;
    if (game.blueprint.scaffoldUnder(world, game)) |under| {
        // down first, for anything else
        if (job != .builder) return .{ .dig = under };
    } else if (mealFor(game, world, settlement)) |order| return order;
    return switch (job) {
        // with things from the job they had
        .idle => putAway(game, world, settlement),
        .builder => Builder.next(game, world, hearth, settlement),
        .gatherer => Gatherer.next(game, world, hearth, settlement),
        .farmer => Farmer.next(game, world, hearth, settlement),
        .guard => Guard.next(game, world, hearth, settlement),
    };
}

/// For the villager whom `game` acts for, once hungry: the way to something to eat in
/// storage, if there is any and they have none on them.
fn mealFor(game: *Game, world: anytype, settlement: Entity) ?Order {
    eat(game);
    if (!game.registry.get(Villager, game.player).hungry()) return null;
    var buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    const stock = Settlements.stored(&game.registry, &game.containers, settlement, &buf);
    var best: ?ItemId = null;
    for (stock) |kind| {
        if (isMeal(kind.item) and (best == null or simpler(kind.item, best.?))) best = kind.item;
    }
    const item = best orelse return null;
    return .{ .take = .{
        .cell = chestFor(game, world, settlement, item, .take) orelse return null,
        .item = item,
        .count = 1,
    } };
}

/// The villager whom `game` acts for eats what they have on them, if they are hungry.
pub fn eat(game: *Game) void {
    const own = game.registry.get(Villager, game.player);
    if (!own.hungry()) return;
    for (&game.seat().inventory.slots) |*slot| {
        if (slot.count == 0 or !isMeal(slot.item)) continue;
        slot.count -= 1;
        if (slot.count == 0) slot.* = .{};
        own.fed = meal_seconds;
        return;
    }
}

/// What heals is too good for everyday.
fn isMeal(item: ItemId) bool {
    return if (item.food()) |food| food.health == 0 else false;
}

fn simpler(a: ItemId, b: ItemId) bool {
    return a.food().?.hunger < b.food().?.hunger;
}

/// Leaves `e` alone for a while, for want of `lacks` if that is why.
pub fn skip(registry: *Registry, e: Entity, lacks: ?ItemId) !void {
    // they may climb for it again then
    _ = registry.remove(Blueprint.Climbed, e);
    if (registry.has(Skipped, e)) return;
    _ = try registry.emplace(Skipped, e, .{ .seconds = skip_seconds, .lacks = lacks });
}

/// Notes that the villager `who` is on `e`.
pub fn claim(registry: *Registry, e: Entity, who: Entity) !void {
    if (registry.tryGet(Claimed, e)) |claimed| {
        claimed.by = who;
    } else _ = try registry.emplace(Claimed, e, .{ .by = who });
}

/// A dropped item to go for.
pub const Lying = struct { e: Entity, distance: f64 };

/// The way to `item`, which is theirs now to get.
pub fn fetch(game: *Game, item: Lying) !?Order {
    try claim(&game.registry, item.e, game.player);
    const at = game.registry.get(Item, item.e).motion.position;
    return .{ .walk = pathfind.cellAt(at + @Vector(3, f64){ 0, 0.1, 0 }) };
}

/// The nearest item lying on the land of `settlement` that nobody is on and that the
/// villager has room for; of `only` those kinds, if given.
pub fn nearestItem(game: *Game, settlement: Entity, only: ?[]const ItemId) ?Lying {
    const registry = &game.registry;
    const pos = game.bodyConst().motion.position;
    var best: ?Lying = null;
    var it = registry.view(.{Item});
    while (it.next()) |e| {
        const item = it.get(Item, e);
        if (only) |kinds| if (std.mem.findScalar(ItemId, kinds, item.stack.item) == null) continue;
        const cell = pathfind.cellAt(item.motion.position);
        const distance = Blueprint.levelDistance(pos, cell);
        if (best) |b| if (distance >= b.distance) continue;
        if (registry.has(Skipped, e) or claimedByOther(registry, e, game.player)) continue;
        if (!Settlements.owns(registry, settlement, cell)) continue;
        for (game.seatConst().inventory.slots) |slot| {
            if (slot.count == 0 or (slot.item == item.stack.item and slot.roomFor(slot.item) > 0)) break;
        } else continue;
        best = .{ .e = e, .distance = distance };
    }
    return best;
}

/// How many things are carried, tools aside.
pub fn load(inventory: *const Inventory) u32 {
    var n: u32 = 0;
    for (inventory.slots) |slot| {
        if (slot.count > 0 and slot.item.tool() == null) n += slot.count;
    }
    return n;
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
        .store => return,
        // tries elsewhere, or gives up
        .rise => return game.blueprint.ended(world, game, was),
        .dig, .place => {
            if (was.done) return game.blueprint.ended(world, game, was);
            if (was.short and registry.get(Villager, game.player).job == .builder) {
                if (game.blueprint.get(was.order.target())) |e| {
                    if (try game.blueprint.startClimb(world, game, e)) return;
                }
            }
        },
        .take => {
            if (was.done) return;
            try game.blueprint.giveUpClimb(game, null);
        },
        // to a dropped item, which is gone if they got it
        .walk => {},
    }
    var it = registry.view(.{Claimed});
    while (it.next()) |e| {
        if (!it.get(Claimed, e).by.eql(game.player)) continue;
        try skip(registry, e, null);
    }
}
