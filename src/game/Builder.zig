//! The builder's job: a villager (Villagers.zig) digs and places what is planned
//! (Blueprint.zig) on their settlement's land, with blocks from its chests.
//!
//! What is only to be dug is a gatherer's (Gatherer.zig), if there is one. Builders stay on the ground and on what is built, without scaffolds.

const std = @import("std");
const Game = @import("Game.zig");
const Blueprint = @import("Blueprint.zig");
const Containers = @import("Containers.zig");
const Settlements = @import("Settlements.zig");
const Order = @import("Orders.zig").Order;
const jobs = @import("jobs.zig");
const Best = jobs.Best;
const Claimed = jobs.Claimed;
const Skipped = jobs.Skipped;
const ItemId = @import("item.zig").ItemId;
const BlockId = @import("../world.zig").BlockId;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Villager = entities.Villager;
const Planned = Blueprint.Planned;
const Place = Blueprint.Place;
const Clear = Blueprint.Clear;

/// the most taken out of a chest at once
const max_taken = 64;

/// The next thing for the builder whom `game` acts for to do, for the settlement of
/// `hearth`: digging first, from the top down; then what to place, from the bottom up,
/// or a chest to take it from; and with nothing left, putting away what they carry. Null
/// for nothing; `Villager.lacks` then says what storage has none of.
pub fn next(game: *Game, world: anytype, hearth: [3]i32, settlement: Entity) !?Order {
    const registry = &game.registry;
    const who = game.player;
    const gathered = jobs.anyone(registry, hearth, .gatherer);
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
        if (jobs.claimedByOther(registry, e, who) or jobs.playerIsOn(registry, cell)) continue;
        const there = world.getBlock(cell[0], cell[1], cell[2]) orelse continue;
        const here: Best = .{
            .e = e,
            .cell = cell,
            .distance = Blueprint.levelDistance(pos, cell),
        };
        if (registry.has(Clear, e)) {
            if (!Blueprint.clearable(there)) continue;
            if (gathered and !registry.has(Place, e)) continue;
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
            if (there != id and !jobs.has(game, stock, planned.item)) {
                lacks = planned.item;
                continue;
            }
            place = here;
        }
    }
    const best = dig orelse place orelse {
        registry.get(Villager, who).lacks = lacks;
        return jobs.putAway(game, world, settlement);
    };
    try jobs.claim(registry, best.e, who);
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
    const chest = jobs.chestFor(game, world, settlement, item, .take) orelse return null;
    return .{ .take = .{
        .cell = chest,
        .item = item,
        .count = needed(registry, settlement, item),
    } };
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

const testing = std.testing;
const Villagers = @import("Villagers.zig");
const TestWorld = Game.TestWorld;
const test_dt = 1.0 / 60.0;

/// A settlement around (0, 0, 0) with a chest that has `stock`, and the player off to the
/// side.
pub fn testSettlement(world: *TestWorld, stock: []const @import("item.zig").Stack) !Game {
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

/// How much of `item` the test settlement stores.
pub fn stockOf(game: *const Game, item: ItemId) u32 {
    const settlement = game.settlements.at(&game.registry, .{ 0, 0, 0 }).?;
    var buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    for (Settlements.stored(&game.registry, &game.containers, settlement, &buf)) |kind| {
        if (kind.item == item) return kind.count;
    }
    return 0;
}

pub fn testVillager(game: *Game, at: [3]f64, job: jobs.Job) !Entity {
    const e = try Villagers.spawn(game, at);
    const own = game.registry.get(Villager, e);
    own.home = .{ 0, 0, 0 };
    own.job = job;
    return e;
}

test "builders dig and place what's planned from a chest, and put the rest back" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{ .of(.planks, 60), .of(.glass, 3) });
    defer game.deinit();
    const a = try testVillager(&game, .{ 1.5, 0, 3.5 }, .builder);
    const b = try testVillager(&game, .{ -2.5, 0, 3.5 }, .builder);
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
            try testing.expect(!jobs.claimedByOther(&game.registry, e, claim.by));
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
    const e = try testVillager(&game, .{ 1.5, 0, 3.5 }, .builder);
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
    const e = try testVillager(&game, .{ 1.5, 0, 3.5 }, .builder);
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
