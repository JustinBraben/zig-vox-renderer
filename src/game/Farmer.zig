//! The farmer's job: a villager (Villagers.zig) harvests what is ripe (Crops.zig) on their
//! settlement's land and plants it again, and plants the seeds that are planned there
//! (Blueprint.zig). The wheat becomes bread, which goes into the chests with the seeds
//! left over.

const std = @import("std");
const Game = @import("Game.zig");
const Blueprint = @import("Blueprint.zig");
const Crop = @import("Crops.zig").Crop;
const Settlements = @import("Settlements.zig");
const Order = @import("Orders.zig").Order;
const jobs = @import("jobs.zig");
const Stack = @import("item.zig").Stack;
const ItemId = @import("item.zig").ItemId;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Villager = entities.Villager;

const seeds: ItemId = .wheat_seeds;
/// as many as are taken out of a chest at once
const max_seeds = 16;
/// wheat in one bread, as crafted
const wheat_per_bread = 3;
/// with this much on them, they go and put it away
const full_load = 48;

/// The next thing for the farmer whom `game` acts for to do. As `jobs.next`.
pub fn next(game: *Game, world: anytype, hearth: [3]i32, settlement: Entity) !?Order {
    const registry = &game.registry;
    const who = game.player;
    const own = registry.get(Villager, who);
    const carried = jobs.load(&game.seatConst().inventory);
    if (carried >= full_load) {
        bake(game);
        if (jobs.putAway(game, world, settlement)) |order| return order;
        own.lacks = .chest;
        return null;
    }
    const lying = jobs.nearestItem(game, settlement, &.{ seeds, .wheat });
    if (lying) |item| if (item.distance <= jobs.near * jobs.near) return jobs.fetch(game, item);

    var stock_buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    const stock = Settlements.stored(registry, &game.containers, settlement, &stock_buf);
    const can_plant = jobs.has(game, stock, seeds);
    const pos = game.bodyConst().motion.position;
    var best: ?jobs.Best = null;
    var best_is: enum { ripe, bare, planned } = .ripe;

    var crops = registry.view(.{Crop});
    while (crops.next()) |e| {
        const crop = crops.get(Crop, e);
        const cell = crop.cell;
        if (!crop.bare and !crop.ripe()) continue;
        if (!free(game, hearth, settlement, e, cell)) continue;
        const there = world.getBlock(cell[0], cell[1], cell[2]) orelse continue;
        if (crop.bare) {
            if (Game.roomFor(world, cell, .wheat_seeds) != .ok) continue;
            if (!can_plant) {
                own.lacks = seeds;
                continue;
            }
        } else if (there != .ripe_wheat) continue;
        const here: jobs.Best = .{
            .e = e,
            .cell = cell,
            .distance = Blueprint.levelDistance(pos, cell),
        };
        if (best) |b| if (!here.before(b)) continue;
        best = here;
        best_is = if (crop.bare) .bare else .ripe;
    }
    var planned = registry.view(.{ Blueprint.Planned, Blueprint.Place });
    while (planned.next()) |e| {
        if (planned.get(Blueprint.Place, e).item != seeds) continue;
        const cell = planned.get(Blueprint.Planned, e).cell;
        if (!free(game, hearth, settlement, e, cell)) continue;
        if (Game.roomFor(world, cell, .wheat_seeds) != .ok) continue;
        if (!can_plant) {
            own.lacks = seeds;
            continue;
        }
        const here: jobs.Best = .{
            .e = e,
            .cell = cell,
            .distance = Blueprint.levelDistance(pos, cell),
        };
        if (best) |b| if (!here.before(b)) continue;
        best = here;
        best_is = .planned;
    }

    if (best) |b| {
        try jobs.claim(registry, b.e, who);
        if (best_is == .ripe) return .{ .dig = b.cell };
        if (game.seatConst().inventory.countOf(seeds) > 0) return .{ .place = .{
            .cell = b.cell,
            .item = seeds,
            .planned = best_is == .planned,
        } };
        const chest = jobs.chestFor(game, world, settlement, seeds, .take) orelse return null;
        return .{ .take = .{
            .cell = chest,
            .item = seeds,
            .count = max_seeds,
        } };
    }
    if (lying) |item| return jobs.fetch(game, item);
    bake(game);
    if (jobs.putAway(game, world, settlement)) |order| return order;
    if (carried > 0) own.lacks = .chest;
    return null;
}

/// Whether the farmer whom `game` acts for may go for `e`, at `cell`.
fn free(game: *const Game, hearth: [3]i32, settlement: Entity, e: Entity, cell: [3]i32) bool {
    const registry = &game.registry;
    return Settlements.covers(hearth, cell) and
        registry.storageConst(jobs.Skipped).getConst(e) == null and
        Settlements.owns(registry, settlement, cell) and
        !jobs.claimedByOther(registry, e, game.player) and
        !jobs.playerIsOn(registry, cell);
}

/// Makes bread of the wheat they carry.
fn bake(game: *Game) void {
    const inventory = &game.seat().inventory;
    while (inventory.countOf(.wheat) >= wheat_per_bread) {
        var left: u8 = wheat_per_bread;
        for (&inventory.slots) |*slot| {
            if (slot.count == 0 or slot.item != .wheat) continue;
            const n = @min(left, slot.count);
            slot.count -= n;
            left -= n;
            if (slot.count == 0) slot.* = .{};
            if (left == 0) break;
        }
        // the wheat it's made of is what it takes the place of, or nearly
        if (inventory.addStack(.of(.bread, 1)) > 0) {
            _ = inventory.addStack(.of(.wheat, wheat_per_bread));
            return;
        }
    }
}

const testing = std.testing;
const Villagers = @import("Villagers.zig");
const Builder = @import("Builder.zig");
const stockOf = Builder.stockOf;
const Crops = @import("Crops.zig");
const TestWorld = Game.TestWorld;
const test_dt = 1.0 / 60.0;

test "a farmer plants what's planned, harvests, plants again and stores bread" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Builder.testSettlement(&world, &.{.of(.wheat_seeds, 6)});
    defer game.deinit();
    const e = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .farmer);
    for (5..8) |x| for (5..7) |z| {
        const cell = [3]i32{ @intCast(x), 0, @intCast(z) };
        try world.setBlock(cell[0], -1, cell[2], .dirt);
        try testing.expect(try game.blueprint.put(&game.registry, cell, .wheat_seeds));
    };
    for (0..60 * 60) |_| {
        try Villagers.step(&game, &world, test_dt);
        _ = game.step(&world, test_dt);
    }
    try testing.expectEqual(0, game.blueprint.count());
    try testing.expectEqual(6, game.registry.len(Crop));
    try testing.expectEqual(0, stockOf(&game, .wheat_seeds));

    // months go by at once
    for (game.registry.storage(Crop).values.items) |*crop| crop.age = 10_000;
    try Crops.step(&game.settlements, &game.registry, &world, 1);
    try testing.expectEqual(.ripe_wheat, world.getBlock(6, 0, 5).?);
    for (0..60 * 90) |_| {
        try Villagers.step(&game, &world, test_dt);
        _ = game.step(&world, test_dt);
    }
    try testing.expectEqual(2, stockOf(&game, .bread));
    for (5..8) |x| for (5..7) |z| {
        try testing.expectEqual(.wheat_seeds, world.getBlock(@intCast(x), 0, @intCast(z)).?);
    };
    try testing.expectEqual(null, game.registry.get(Villager, e).lacks);
}

test "a farmer without seeds says so, and a patch dug up is gone" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Builder.testSettlement(&world, &.{});
    defer game.deinit();
    const e = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .farmer);
    const cell = [3]i32{ 6, 0, 5 };
    try world.setBlock(6, -1, 5, .dirt);
    try game.settlements.placed(&game.registry, cell, .ripe_wheat);
    try game.settlements.harvested(&game.registry, cell);
    try testing.expectEqual(1, game.registry.len(Crop));
    for (0..60 * 10) |_| try Villagers.step(&game, &world, test_dt);
    try testing.expectEqual(ItemId.wheat_seeds, game.registry.get(Villager, e).lacks.?);
    // the ground under it goes
    try world.setBlock(6, -1, 5, .air);
    try Crops.step(&game.settlements, &game.registry, &world, 1);
    try testing.expectEqual(0, game.registry.len(Crop));
}

test "villagers eat from storage once a day, and get slow without" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Builder.testSettlement(&world, &.{ .of(.golden_apple, 1), .of(.bread, 2) });
    defer game.deinit();
    const e = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .idle);
    const own = game.registry.get(Villager, e);
    own.fed = 1;
    for (0..60 * 30) |_| try Villagers.step(&game, &world, test_dt);
    try testing.expectEqual(1, stockOf(&game, .bread));
    try testing.expectEqual(1, stockOf(&game, .golden_apple));
    try testing.expect(!game.registry.get(Villager, e).hungry());

    game.registry.storage(entities.Chest).values.items[0].slots = @splat(@as(Stack, .{}));
    game.registry.get(Villager, e).fed = 0;
    game.registry.get(Villager, e).job = .gatherer;
    for ([_]i32{ 6, 8 }) |x| {
        try world.setBlock(x, 0, 5, .dirt);
        _ = try game.blueprint.putClear(&game.registry, .{ x, 0, 5 });
    }
    for (0..60 * 60) |_| {
        try Villagers.step(&game, &world, test_dt);
        _ = game.step(&world, test_dt);
    }
    try testing.expect(game.registry.get(Villager, e).hungry());
    // but the work gets done
    try testing.expectEqual(0, game.blueprint.count());
}
