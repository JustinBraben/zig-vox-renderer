//! The builder's job: a villager (Villagers.zig) digs and places what is planned
//! (Blueprint.zig) on their settlement's land, with blocks from its chests.
//!
//! `next` picks one thing at a time for their `Orders`, as `Blueprint.next` does for the
//! player. What a builder is on is `Claimed`, so that nobody else goes for it, and what
//! they couldn't do is left alone for a while (`Skipped`): the rest may get them there.
//! They stay on the ground and on what is built, without scaffolds.

const std = @import("std");
const pathfind = @import("pathfind.zig");
const Game = @import("Game.zig");
const Blueprint = @import("Blueprint.zig");
const Containers = @import("Containers.zig");
const Settlements = @import("Settlements.zig");
const Orders = @import("Orders.zig");
const Order = Orders.Order;
const ItemId = @import("item.zig").ItemId;
const BlockId = @import("../world.zig").BlockId;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Villager = entities.Villager;
const Planned = Blueprint.Planned;
const Place = Blueprint.Place;
const Clear = Blueprint.Clear;

/// A builder is on their way to do it.
pub const Claimed = struct { by: Entity };

/// A builder couldn't do it; they try again after `seconds`.
pub const Skipped = struct { seconds: f32 };

/// how long that is
const skip_seconds = 20.0;
/// the most taken out of a chest at once
const max_taken = 64;

/// Whether someone other than `who` is on the planned block `e`.
pub fn claimedByOther(registry: *const Registry, e: Entity, who: Entity) bool {
    const claim = registry.storageConst(Claimed).getConst(e) orelse return false;
    if (claim.by.eql(who) or !registry.valid(claim.by)) return false;
    // a villager who does something else now has let go of it
    const villager = registry.storageConst(Villager).getConst(claim.by) orelse return false;
    return villager.job == .builder;
}

/// Lets go of what the builder `who` was on.
fn release(registry: *Registry, who: Entity) void {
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

/// The next thing for the builder whom `game` acts for to do, for the settlement of
/// `hearth`: digging first, from the top down; then what to place, from the bottom up,
/// or a chest to take it from; and with nothing left, putting away what they carry. Null
/// for nothing; `Villager.lacks` then says what storage has none of.
pub fn next(game: *Game, world: anytype, hearth: [3]i32) !?Order {
    const registry = &game.registry;
    const who = game.player;
    release(registry, who);
    registry.get(Villager, who).lacks = null;
    const settlement = game.settlements.at(registry, hearth) orelse return null;
    var stock_buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    const stock = Settlements.stored(registry, &game.containers, settlement, &stock_buf);

    const pos = game.bodyConst().motion.position;
    var dig: ?Best = null;
    var place: ?Best = null;
    var lacks: ?ItemId = null;
    var it = registry.view(.{Planned});
    while (it.next()) |e| {
        const cell = it.get(Planned, e).cell;
        if (!Settlements.covers(hearth, cell) or registry.has(Skipped, e)) continue;
        if (!Settlements.owns(registry, settlement, cell)) continue;
        if (claimedByOther(registry, e, who) or playerIsOn(registry, cell)) continue;
        const there = world.getBlock(cell[0], cell[1], cell[2]) orelse continue;
        const here: Best = .{
            .e = e,
            .cell = cell,
            .distance = Blueprint.levelDistance(pos, cell),
        };
        if (registry.has(Clear, e)) {
            if (!Blueprint.clearable(there)) continue;
            if (dig) |best| {
                if (cell[1] < best.cell[1]) continue;
                if (cell[1] == best.cell[1] and !here.before(best)) continue;
            }
            dig = here;
        } else if (registry.tryGet(Place, e)) |planned| {
            const id = planned.item.block() orelse continue;
            // done already; whoever builds takes it off the plan
            if (there != id and Game.roomFor(world, cell, id) != .ok) continue;
            if (place) |best| if (!here.before(best)) continue;
            if (there != id and !has(game, stock, planned.item)) {
                lacks = planned.item;
                continue;
            }
            place = here;
        }
    }
    const best = dig orelse place orelse {
        registry.get(Villager, who).lacks = lacks;
        return putAway(game, world, settlement);
    };
    if (registry.tryGet(Claimed, best.e)) |claim| {
        claim.by = who;
    } else _ = try registry.emplace(Claimed, best.e, .{ .by = who });
    if (dig != null) return .{ .dig = best.cell };

    const item = registry.get(Place, best.e).item;
    if (game.seatConst().inventory.countOf(item) > 0 or
        world.getBlock(best.cell[0], best.cell[1], best.cell[2]) == item.block())
    {
        return .{ .place = .{
            .cell = best.cell,
            .item = item,
            .planned = true,
        } };
    }
    const chest = chestFor(game, world, settlement, item, .take) orelse return null;
    return .{ .take = .{
        .cell = chest,
        .item = item,
        .count = needed(registry, settlement, item),
    } };
}

const Best = struct {
    e: Entity,
    cell: [3]i32,
    distance: f64,

    fn before(a: Best, b: Best) bool {
        return Blueprint.before(a.cell, a.distance, b.cell, b.distance);
    }
};

/// Whether a player was told to do something at `cell`.
fn playerIsOn(registry: *const Registry, cell: [3]i32) bool {
    const all = registry.storageConst(Orders);
    for (all.entities.items, all.values.items) |e, *orders| {
        if (registry.has(Villager, e)) continue;
        if (orders.digs(cell) or orders.placedAt(cell) != null) return true;
    }
    return false;
}

fn has(game: *const Game, stock: []const Blueprint.Need, item: ItemId) bool {
    if (game.seatConst().inventory.countOf(item) > 0) return true;
    for (stock) |kind| if (kind.item == item) return true;
    return false;
}

/// How many of `item` the plan takes on the land of `settlement`, up to `max_taken`.
fn needed(registry: *const Registry, settlement: Entity, item: ItemId) u16 {
    var n: u16 = 0;
    var it = registry.viewConst(.{ Planned, Place });
    while (it.next()) |e| {
        if (it.get(Place, e).item != item) continue;
        if (!Settlements.owns(registry, settlement, it.get(Planned, e).cell)) continue;
        n += 1;
        if (n == max_taken) break;
    }
    return n;
}

/// The nearest chest of `settlement` that has `item`, or has room for it.
fn chestFor(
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

/// What the builder still carries goes back into a chest.
fn putAway(game: *const Game, world: anytype, settlement: Entity) ?Order {
    for (game.seatConst().inventory.slots) |slot| {
        if (slot.count == 0) continue;
        const chest = chestFor(game, world, settlement, slot.item, .store) orelse continue;
        return .{ .store = .{ .cell = chest, .item = slot.item } };
    }
    return null;
}

/// An order of the builder whom `game` acts for ended: what is done goes off the plan,
/// and what couldn't be waits.
pub fn ended(game: *Game, world: anytype, was: Orders.Step.Ended) !void {
    const registry = &game.registry;
    switch (was.order) {
        .walk, .store, .rise => return,
        .dig, .place, .take => {},
    }
    if (was.done) {
        if (was.order != .take) try game.blueprint.ended(world, game, was);
        return;
    }
    var it = registry.view(.{Claimed});
    while (it.next()) |e| {
        if (!it.get(Claimed, e).by.eql(game.player)) continue;
        if (!registry.has(Skipped, e)) _ = try registry.emplace(Skipped, e, .{ .seconds = skip_seconds });
    }
}

const testing = std.testing;
const Villagers = @import("Villagers.zig");
const TestWorld = Game.TestWorld;
const test_dt = 1.0 / 60.0;

/// A settlement around (0, 0, 0) with a chest that has `stock`, and the player off to the
/// side.
fn testSettlement(world: *TestWorld, stock: []const @import("item.zig").Stack) !Game {
    var game = try Game.init(testing.allocator, .{ 20.5, 0, 20.5 });
    errdefer game.deinit();
    game.setPeaceful(true);
    try world.setBlock(0, 0, 0, .hearth);
    try game.settlements.placed(&game.registry, .{ 0, 0, 0 }, .hearth);
    try world.setBlock(3, 0, 0, .chest);
    const chest = try game.containers.getOrCreate(&game.registry, .{ 3, 0, 0 }, .chest);
    @memcpy(game.registry.get(Containers.Chest, chest).slots[0..stock.len], stock);
    return game;
}

fn testBuilder(game: *Game, at: [3]f64) !Entity {
    const e = try Villagers.spawn(game, at);
    const own = game.registry.get(Villager, e);
    own.home = .{ 0, 0, 0 };
    own.job = .builder;
    return e;
}

test "builders dig and place what's planned from a chest, and put the rest back" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{ .of(.planks, 60), .of(.glass, 3) });
    defer game.deinit();
    const a = try testBuilder(&game, .{ 1.5, 0, 3.5 });
    const b = try testBuilder(&game, .{ -2.5, 0, 3.5 });
    // a wall, with a stone in its way
    try world.setBlock(7, 0, 5, .dirt);
    for (5..10) |x| for (0..2) |y| {
        const cell = [3]i32{ @intCast(x), @intCast(y), 5 };
        try testing.expect(try game.blueprint.put(&game.registry, cell, if (y == 1 and x == 7) .glass else .planks));
    };
    try testing.expect(try game.blueprint.putClear(&game.registry, .{ 7, 0, 5 }));
    // too far for this settlement
    try testing.expect(try game.blueprint.put(&game.registry, .{ 60, 0, 0 }, .planks));

    for (0..60 * 90) |_| {
        try Villagers.step(&game, &world, test_dt);
        // never both on one block
        const claims = game.registry.storageConst(Claimed);
        for (claims.entities.items, claims.values.items) |e, claim| {
            try testing.expect(!claimedByOther(&game.registry, e, claim.by));
        }
        try testing.expect(claims.values.items.len <= 2);
    }
    for (5..10) |x| for (0..2) |y| {
        const want: BlockId = if (y == 1 and x == 7) .glass else .planks;
        try testing.expectEqual(want, world.getBlock(@intCast(x), @intCast(y), 5).?);
    };
    try testing.expectEqual(1, game.blueprint.count());
    // nothing got lost
    const settlement = game.settlements.at(&game.registry, .{ 0, 0, 0 }).?;
    var buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    try testing.expectEqualSlices(Blueprint.Need, &.{
        .{ .item = .planks, .count = 51 },
        .{ .item = .glass, .count = 2 },
    }, Settlements.stored(&game.registry, &game.containers, settlement, &buf));
    for ([_]Entity{ a, b }) |e| {
        for (game.registry.get(Game.Seat, e).inventory.slots) |slot| try testing.expectEqual(0, slot.count);
    }
}

test "a builder says what storage lacks, and goes on with the rest" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{.of(.planks, 1)});
    defer game.deinit();
    const e = try testBuilder(&game, .{ 1.5, 0, 3.5 });
    _ = try game.blueprint.put(&game.registry, .{ 5, 0, 3 }, .glass);
    _ = try game.blueprint.put(&game.registry, .{ 9, 0, 3 }, .planks);
    for (0..60 * 30) |_| try Villagers.step(&game, &world, test_dt);
    try testing.expectEqual(.planks, world.getBlock(9, 0, 3).?);
    try testing.expectEqual(.air, world.getBlock(5, 0, 3).?);
    try testing.expectEqual(ItemId.glass, game.registry.get(Villager, e).lacks.?);
}

test "a builder leaves alone what is too high, and what the player is on" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{.of(.planks, 9)});
    defer game.deinit();
    const e = try testBuilder(&game, .{ 1.5, 0, 3.5 });
    // on top of a pillar
    for (0..12) |y| try world.setBlock(8, @intCast(y), 3, .stone);
    _ = try game.blueprint.put(&game.registry, .{ 8, 12, 3 }, .planks);
    _ = try game.blueprint.put(&game.registry, .{ -5, 0, 3 }, .planks);
    try testing.expect(game.orders().add(.{ .place = .{ .cell = .{ -5, 0, 3 }, .item = .planks } }));
    var skipped = false;
    for (0..60 * 15) |_| {
        try Villagers.step(&game, &world, test_dt);
        skipped = skipped or game.registry.len(Skipped) > 0;
    }
    try testing.expect(skipped);
    try testing.expectEqual(2, game.blueprint.count());
    try testing.expectEqual(.air, world.getBlock(-5, 0, 3).?);

    // the player goes for something else than what a builder is on
    game.orders().clear(&game);
    game.registry.storage(Skipped).clear();
    const planned = game.blueprint.get(.{ -5, 0, 3 }).?;
    game.registry.storage(Claimed).clear();
    _ = try game.registry.emplace(Claimed, planned, .{ .by = e });
    game.setMode(.creative);
    game.seat().inventory.slots[0] = .of(.planks, 1);
    const order = (try game.blueprint.next(&world, &game)).?;
    try testing.expectEqual([3]i32{ 8, 12, 3 }, order.target());
    // but not once they have another job
    game.registry.get(Villager, e).job = .idle;
    try testing.expectEqual([3]i32{ -5, 0, 3 }, (try game.blueprint.next(&world, &game)).?.target());
}
