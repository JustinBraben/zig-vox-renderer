//! The builder's job: a villager (Villagers.zig) digs and places what is planned
//! (Blueprint.zig) on their settlement's land, with blocks from its chests.
//!
//! What is only to be dug is a gatherer's (Gatherer.zig), if there is one. To what they
//! can't reach builders climb on scaffolds from the chests, as the player does
//! (`Blueprint.nextOnScaffolds`), and they take them away again.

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
    if (try game.blueprint.nextOnScaffolds(world, game)) |order| {
        if (game.blueprint.get(order.target())) |e| {
            if (order == .dig or order == .place) try jobs.claim(registry, e, who);
        }
        return order;
    }
    var stock_buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    const stock = Settlements.stored(registry, &game.containers, settlement, &stock_buf);

    const pos = game.bodyConst().motion.position;
    var dig: ?Best = null;
    var place: ?Best = null;
    var lacks: ?ItemId = null;
    var it = registry.view(.{Planned});
    while (it.next()) |e| {
        const cell = it.get(Planned, e).cell;
        if (registry.tryGet(Skipped, e)) |skipped| if (skipped.lacks) |item| {
            if (Settlements.covers(hearth, cell)) lacks = item;
        };
        if (jobs.claimedByOther(registry, e, who) or leaves(game, e)) continue;
        const there = world.getBlock(cell[0], cell[1], cell[2]) orelse continue;
        const here: Best = .{
            .e = e,
            .cell = cell,
            .distance = Blueprint.levelDistance(pos, cell),
        };
        if (registry.has(Clear, e)) {
            // someone dug it who wasn't told to; what goes there is for the next look
            if (!there.isTargetable()) {
                game.blueprint.dug(registry, e);
                continue;
            }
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
            if (there != id and !jobs.has(game, stock, planned.item)) {
                lacks = planned.item;
                continue;
            }
            place = here;
        }
    }
    const best = dig orelse place orelse {
        registry.get(Villager, who).lacks = lacks;
        if (game.blueprint.nextScaffold(world, game)) |cell| {
            try jobs.claim(registry, game.blueprint.get(cell).?, who);
            return .{ .dig = cell };
        }
        // those they dug
        if (jobs.nearestItem(game, settlement, &.{.scaffold})) |item| return jobs.fetch(game, item);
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

/// Whether the builder whom `game` acts for leaves the planned block `e` alone: it's off
/// their settlement's land, waits after it couldn't be done, goes on a block that is
/// still to be dug and couldn't be got at under it, or is for a player or a gatherer to
/// do.
pub fn leaves(game: *const Game, e: Entity) bool {
    const registry = &game.registry;
    const hearth = registry.storageConst(Villager).getConst(game.player).?.home orelse return true;
    const cell = registry.storageConst(Planned).getConst(e).?.cell;
    if (!Settlements.covers(hearth, cell) or registry.has(Skipped, e)) return true;
    const settlement = game.settlements.at(registry, hearth) orelse return true;
    if (!Settlements.owns(registry, settlement, cell)) return true;
    if (jobs.playerIsOn(registry, cell)) return true;
    if (registry.has(Place, e)) {
        if (game.blueprint.get(.{ cell[0], cell[1] - 1, cell[2] })) |under| {
            if (registry.has(Clear, under)) return true;
        }
    }
    return registry.has(Clear, e) and !registry.has(Place, e) and
        jobs.anyone(registry, hearth, .gatherer);
}

/// The nearest chest to take scaffolds from, if storage has `count` of them.
pub fn chestWithScaffolds(game: *const Game, world: anytype, count: u32) ?[3]i32 {
    const registry = &game.registry;
    const hearth = registry.storageConst(Villager).getConst(game.player).?.home orelse return null;
    const settlement = game.settlements.at(registry, hearth) orelse return null;
    var buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    for (Settlements.stored(registry, &game.containers, settlement, &buf)) |kind| {
        if (kind.item == .scaffold and kind.count < count) return null;
    }
    return jobs.chestFor(game, world, settlement, .scaffold, .take);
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

test "builders build on no block that is still to be dug, and see when someone dug it" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{.of(.planks, 2)});
    defer game.deinit();
    _ = try testVillager(&game, .{ 1.5, 0, 3.5 }, .builder);
    const reg = &game.registry;
    _ = try game.blueprint.putClear(reg, .{ 6, -1, 5 });
    _ = try game.blueprint.put(reg, .{ 6, -1, 5 }, .planks);
    _ = try game.blueprint.put(reg, .{ 6, 0, 5 }, .planks);
    // it couldn't be dug just now
    try jobs.skip(reg, game.blueprint.get(.{ 6, -1, 5 }).?, null);
    for (0..60 * 10) |_| try Villagers.step(&game, &world, test_dt);
    try testing.expectEqual(.air, world.getBlock(6, 0, 5).?);
    // someone else does
    try world.setBlock(6, -1, 5, .air);
    for (0..60 * 30) |_| try Villagers.step(&game, &world, test_dt);
    for ([_]i32{ -1, 0 }) |y| try testing.expectEqual(.planks, world.getBlock(6, y, 5).?);
    try testing.expectEqual(0, game.blueprint.count());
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

test "a builder without scaffolds leaves alone what is too high, and what the player is on" {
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
    try testing.expectEqual(ItemId.scaffold, game.registry.get(Villager, e).lacks.?);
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

/// How many scaffolds stand around the test settlement.
fn scaffoldsIn(world: *const TestWorld) usize {
    var n: usize = 0;
    var it = world.blocks.valueIterator();
    while (it.next()) |id| n += @intFromBool(id.* == .scaffold);
    return n;
}

fn stepAll(game: *Game, world: *TestWorld) !void {
    try Villagers.step(game, world, test_dt);
    game.stepEntities(world, test_dt);
}

test "builders climb on scaffolds to build towers, and bring every scaffold back" {
    for ([_]usize{ 1, 2 }) |builders| {
        var world: TestWorld = .{};
        defer world.deinit();
        var game = try testSettlement(&world, &.{ .of(.planks, 64), .of(.scaffold, 40) });
        defer game.deinit();
        for (0..builders) |i| {
            _ = try testVillager(&game, .{ 1.5, 0, 3.5 + 2 * @as(f64, @floatFromInt(i)) }, .builder);
        }
        const towers = [_]i32{ 8, 11 };
        for (towers) |x| for (0..12) |y| {
            _ = try game.blueprint.put(&game.registry, .{ x, @intCast(y), 6 }, .planks);
        };
        var seconds: usize = 0;
        var climbed = false;
        while (seconds < 600) : (seconds += 1) {
            for (0..60) |_| try stepAll(&game, &world);
            climbed = climbed or scaffoldsIn(&world) > 0;
            if (game.blueprint.count() == 0 and stockOf(&game, .scaffold) == 40) break;
        }
        try testing.expect(climbed);
        for (towers) |x| for (0..12) |y| {
            try testing.expectEqual(.planks, world.getBlock(x, @intCast(y), 6).?);
        };
        try testing.expectEqual(0, game.blueprint.count());
        try testing.expectEqual(0, scaffoldsIn(&world));
        try testing.expectEqual(40, stockOf(&game, .scaffold));
        try testing.expectEqual(40, stockOf(&game, .planks));
    }
}

test "a builder given another job comes down, and leftover scaffolds go" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{ .of(.planks, 20), .of(.scaffold, 20) });
    defer game.deinit();
    const e = try testVillager(&game, .{ 1.5, 0, 3.5 }, .builder);
    for (0..12) |y| try world.setBlock(8, @intCast(y), 3, .stone);
    _ = try game.blueprint.put(&game.registry, .{ 8, 12, 3 }, .planks);
    for (0..60 * 60) |_| {
        try stepAll(&game, &world);
        if (game.registry.get(entities.Body, e).motion.position[1] > 5) break;
    } else return error.TestUnexpectedResult;
    // a player's building ends meanwhile, which leaves the builder's scaffolds be
    game.blueprint.toggleBuilding(&game.registry);
    while (try game.blueprint.next(&world, &game)) |order| {
        try testing.expect(world.getBlock(order.target()[0], order.target()[1], order.target()[2]) != .scaffold);
        try game.blueprint.ended(&world, &game, .{ .order = order, .done = false });
    }
    Villagers.setJob(&game, e, .idle);
    for (0..60 * 40) |_| try stepAll(&game, &world);
    try testing.expect(game.registry.get(entities.Body, e).motion.position[1] < 1);
    try testing.expectEqual(0, scaffoldsIn(&world));

    // those left from before the world was loaded
    for (0..8) |y| try world.setBlock(-6, @intCast(y), 3, .scaffold);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    for (0..8) |y| {
        try testing.expect(try game.blueprint.putScaffold(&game.registry, .{ -6, @intCast(y), 3 }, null));
    }
    try game.blueprint.encode(&game.registry, &data);
    try game.blueprint.decode(&game.registry, data.items);
    Villagers.setJob(&game, e, .builder);
    for (0..60 * 120) |_| try stepAll(&game, &world);
    try testing.expectEqual(0, scaffoldsIn(&world));
    try testing.expectEqual(0, game.blueprint.count());
}
