//! The guard's job: a villager (Villagers.zig) fights the shades (Mobs.zig) that come onto
//! their settlement's land, with the best sword from its chests or else their fists. With
//! none around they patrol.
//!
//! Shades go for guards too, but for no other villager (`Game.stepMobs`). A guard without
//! health left is knocked out (`Villager.out`): they go and rest at the hearth, left alone,
//! until they are well again.

const std = @import("std");
const Player = @import("../Player.zig");
const Orbit = @import("../camera/Orbit.zig");
const math = @import("../math.zig");
const raycast = @import("../world.zig").raycast;
const Game = @import("Game.zig");
const Blueprint = @import("Blueprint.zig");
const Gatherer = @import("Gatherer.zig");
const Settlements = @import("Settlements.zig");
const Orders = @import("Orders.zig");
const Order = Orders.Order;
const jobs = @import("jobs.zig");
const pathfind = @import("pathfind.zig");
const ItemId = @import("item.zig").ItemId;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Body = entities.Body;
const Health = entities.Health;
const Shade = entities.Shade;
const Villager = entities.Villager;

const Pos = @Vector(3, f64);

/// how far from the hearth they patrol, sideways and up or down, in blocks
const patrol_distance = 16;
const patrol_height = 4;
/// seconds they stand around between walks
const rest_seconds = 2.0;
/// a shade this far from where they are going makes them go another way, in blocks
const lost_distance = 2.0;
/// seconds a shade there is no way to is left alone
const give_up_seconds = 3.0;
/// where on a shade they aim, above its feet: over the grass and the crops around it
const aim_height = 1.4;
/// seconds for each health point to come back
const heal_seconds = 1.5;
/// knocked out, they rest this near the hearth, in blocks
const hearth_distance = 3.0;

/// The next thing for the guard whom `game` acts for to do while there is nothing to fight:
/// fetch a better sword, put away what else they carry, or patrol. As `jobs.next`.
pub fn next(game: *Game, world: anytype, hearth: [3]i32, settlement: Entity) !?Order {
    const registry = &game.registry;
    const own = registry.get(Villager, game.player);
    const inventory = &game.seat().inventory;
    var stock_buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    const stock = Settlements.stored(registry, &game.containers, settlement, &stock_buf);
    const carried = carriedSword(game);
    var best = carried;
    for (stock) |kind| {
        if (damage(kind.item) > damage(best)) best = kind.item;
    }
    if (best) |sword| {
        if (inventory.countOf(sword) == 0) {
            if (jobs.chestFor(game, world, settlement, sword, .take)) |chest| return .{ .take = .{
                .cell = chest,
                .item = sword,
                .count = 1,
            } };
        }
    } else own.lacks = .wooden_sword;
    if (carried) |sword| Gatherer.hold(inventory, sword);

    for (inventory.slots) |slot| {
        if (slot.count == 0 or slot.item == carried) continue;
        const chest = jobs.chestFor(game, world, settlement, slot.item, .store) orelse continue;
        return .{ .store = .{ .cell = chest, .item = slot.item } };
    }

    const random = game.rng.random();
    const cell = pathfind.groundUnder(world, .{
        hearth[0] + random.intRangeAtMost(i32, -patrol_distance, patrol_distance),
        hearth[1] + patrol_height,
        hearth[2] + random.intRangeAtMost(i32, -patrol_distance, patrol_distance),
    });
    if (cell[1] < hearth[1] - patrol_height or !pathfind.standable(world, cell)) return null;
    if (world.isWater(cell[0], cell[1], cell[2])) return null;
    if (!Settlements.owns(registry, settlement, cell)) return null;
    return .{ .walk = cell };
}

/// The damage of a hit with `item`, if it's a sword.
fn damage(item: ?ItemId) u8 {
    const tool = (item orelse return 0).tool() orelse return 0;
    return if (tool.kind == .sword) tool.attack() else 0;
}

/// The best sword that the guard whom `game` acts for has on them.
fn carriedSword(game: *const Game) ?ItemId {
    var best: ?ItemId = null;
    for (game.seatConst().inventory.slots) |slot| {
        if (slot.count > 0 and damage(slot.item) > damage(best)) best = slot.item;
    }
    return best;
}

/// What the guard whom `game` acts for does in a step with a shade in reach: looks at it,
/// and hits it whenever they can. Null with none.
pub fn strike(game: *Game, world: anytype, dt: f64) ?Orders.Step {
    const eye = Orders.eyeAfter(game.bodyConst(), dt);
    var best: ?Pos = null;
    var best_distance: f32 = 0;
    var it = game.registry.view(.{ Body, Shade });
    while (it.next()) |e| {
        const point = it.get(Body, e).motion.position + Pos{ 0, aim_height, 0 };
        if (pathfind.length(point - eye) > Game.attack_reach + 1) continue;
        // just as the hit will go (`Game.act`)
        const look = Orbit.angles(eye, point);
        const forward = math.fromDirection(look.yaw, look.pitch);
        const mob = game.mobAt(eye, forward, Game.attack_reach) orelse continue;
        if (raycast.cast(world, eye, forward, mob.distance) != null) continue;
        if (best != null and mob.distance >= best_distance) continue;
        best = point;
        best_distance = mob.distance;
    }
    return .{
        .look = best orelse return null,
        .command = if (game.seat().attack_timer == 0) .break_start else null,
    };
}

/// The nearest shade on the land of the hearth at `hearth` that the guard whom `game` acts
/// for can go for.
fn nearestShade(game: *Game, hearth: [3]i32) ?Entity {
    const registry = &game.registry;
    const settlement = game.settlements.at(registry, hearth) orelse return null;
    const pos = game.bodyConst().motion.position;
    var best: ?Entity = null;
    var best_distance: f64 = 0;
    var it = registry.view(.{ Body, Shade });
    while (it.next()) |e| {
        if (registry.has(jobs.Skipped, e)) continue;
        const at = it.get(Body, e).motion.position;
        const distance = pathfind.length(at - pos);
        if (best != null and distance >= best_distance) continue;
        if (!Settlements.owns(registry, settlement, pathfind.cellAt(at))) continue;
        best = e;
        best_distance = distance;
    }
    return best;
}

/// Sends the guard whom `game` acts for after the nearest shade on the land of `hearth`;
/// false with none, or with something to do first.
pub fn chase(game: *Game, world: anytype, hearth: [3]i32) bool {
    const registry = &game.registry;
    const orders = game.orders();
    const shade = nearestShade(game, hearth) orelse return false;
    if (orders.len > 0) {
        // on the way to a sword or a meal
        if (orders.items()[0] != .walk) return false;
    } else if (registry.get(Villager, game.player).rest <= 0 and carriedSword(game) == null) {
        // `next` looks for a sword first
        return false;
    }
    const at = registry.get(Body, shade).motion.position;
    const cell = pathfind.groundUnder(world, pathfind.cellAt(at + Pos{ 0, 1e-3, 0 }));
    const goal = pathfind.spot(.walk, cell);
    if (orders.len > 0) {
        const to = pathfind.spot(.walk, orders.items()[0].target());
        if (pathfind.length(goal - to) < lost_distance) return true;
        orders.clearFor(registry, game.player);
    }
    _ = orders.add(.{ .walk = cell });
    return true;
}

/// An order of the guard whom `game` acts for ended: a shade they found no way to is left
/// for a moment, and they stand still before they patrol on.
pub fn ended(game: *Game, was: Orders.Step.Ended, hearth: [3]i32) !void {
    const registry = &game.registry;
    if (was.order == .walk or !was.done) registry.get(Villager, game.player).rest = rest_seconds;
    if (was.order != .walk or was.done) return;
    const shade = nearestShade(game, hearth) orelse return;
    _ = try registry.emplace(jobs.Skipped, shade, .{ .seconds = give_up_seconds });
}

/// The villager `e` was hit by a shade. Without health left, they are knocked out.
pub fn wounded(game: *Game, e: Entity) void {
    const registry = &game.registry;
    if (!registry.get(Health, e).dead()) return;
    const own = registry.get(Villager, e);
    own.out = true;
    own.rest = 0;
    registry.get(Orders, e).clearFor(registry, e);
}

/// Lets `seconds` heal the villager whom `game` acts for. Well again, they get up.
pub fn heal(game: *Game, seconds: f32) void {
    const own = game.registry.get(Villager, game.player);
    const health = game.health();
    if (health.isFull()) {
        own.heal_timer = 0;
        own.out = false;
        return;
    }
    own.heal_timer += seconds;
    if (own.heal_timer < heal_seconds) return;
    own.heal_timer = 0;
    health.heal(1);
}

/// Sends the villager whom `game` acts for, who is knocked out, to their hearth to rest.
pub fn recover(game: *Game, world: anytype, seconds: f32) void {
    const own = game.registry.get(Villager, game.player);
    const orders = game.orders();
    const hearth = own.home orelse return;
    if (orders.len > 0) return;
    own.rest -= seconds;
    if (own.rest > 0) return;
    own.rest = rest_seconds;
    const pos = game.bodyConst().motion.position;
    if (pathfind.length(pathfind.center(hearth) - pos) < hearth_distance) return;
    for ([_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |off| {
        const cell = [3]i32{ hearth[0] + off[0], hearth[1], hearth[2] + off[1] };
        if (!pathfind.standable(world, cell)) continue;
        _ = orders.add(.{ .walk = cell });
        return;
    }
}

const testing = std.testing;
const Villagers = @import("Villagers.zig");
const Mobs = @import("Mobs.zig");
const Builder = @import("Builder.zig");
const TestWorld = Game.TestWorld;
const test_dt = 1.0 / 60.0;

/// The shades, then the villagers.
fn stepBoth(game: *Game, world: *TestWorld) !void {
    try game.stepMobs(world, 0, test_dt);
    try Villagers.step(game, world, test_dt);
}

/// As `Builder.testSettlement`, with a player in creative, around whom no shade comes.
fn testSettlement(world: *TestWorld, stock: []const @import("item.zig").Stack) !Game {
    var game = try Builder.testSettlement(world, stock);
    game.setPeaceful(false);
    game.setMode(.creative);
    return game;
}

test "a guard fetches the best sword, and kills the shade on the land but not the one off it" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{ .of(.wooden_sword, 1), .of(.iron_sword, 1) });
    defer game.deinit();
    const e = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .guard);
    for (0..60 * 15) |_| try stepBoth(&game, &world);
    const inventory = &game.registry.get(Game.Seat, e).inventory;
    try testing.expectEqual(ItemId.iron_sword, inventory.held().?);
    try testing.expectEqual(0, Builder.stockOf(&game, .iron_sword));
    try testing.expectEqual(1, Builder.stockOf(&game, .wooden_sword));
    try testing.expectEqual(null, game.registry.get(Villager, e).lacks);

    // a wall behind it, and grass all around, which stay
    for (0..4) |y| for (0..9) |z| try world.setBlock(-14, @intCast(y), @intCast(z), .dirt);
    for (0..5) |x| for (0..9) |z| {
        try world.setBlock(-13 + @as(i32, @intCast(x)), 0, @intCast(z), .tall_grass);
    };
    const before = world.blocks.count();
    const on = try game.mobs.spawn(&game.registry, .{ -11.5, 0, 4.5 });
    const off = try game.mobs.spawn(&game.registry, .{ 60.5, 0, 0.5 });
    for (0..60 * 40) |_| {
        // it stays off the land
        game.registry.get(Body, off).* = .init(.{ 60.5, 0, 0.5 });
        try stepBoth(&game, &world);
    }
    try testing.expect(!game.registry.valid(on));
    try testing.expect(game.registry.valid(off));
    try testing.expectEqual(1, Mobs.count(&game.registry));
    try testing.expectEqual(before, world.blocks.count());
    var it = world.blocks.valueIterator();
    while (it.next()) |id| try testing.expect(id.* != .air);
}

test "a guard without a sword says so, and fights all the same" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{});
    defer game.deinit();
    const e = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .guard);
    for (0..60) |_| try stepBoth(&game, &world);
    try testing.expectEqual(ItemId.wooden_sword, game.registry.get(Villager, e).lacks.?);
    const shade = try game.mobs.spawn(&game.registry, .{ 8.5, 0, 3.5 });
    for (0..60 * 60) |_| {
        try stepBoth(&game, &world);
        if (!game.registry.valid(shade)) break;
    } else return error.TestUnexpectedResult;
}

test "shades knock a guard out, leave them alone then, and never mind the others" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{});
    defer game.deinit();
    const guard = try Builder.testVillager(&game, .{ 12.5, 0, 3.5 }, .guard);
    const idle = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .idle);
    game.registry.get(Health, guard).points = Mobs.attack_damage;
    const shade = try game.mobs.spawn(&game.registry, .{ 13.5, 0, 3.5 });
    for (0..60 * 10) |_| {
        try stepBoth(&game, &world);
        if (game.registry.get(Villager, guard).out) break;
    } else return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Knocked out", game.registry.get(Villager, guard).doing());
    for (0..60 * 20) |_| {
        const points = game.registry.get(Health, guard).points;
        try stepBoth(&game, &world);
        try testing.expect(game.registry.get(Health, guard).points >= points);
    }
    try testing.expect(game.registry.get(Villager, guard).out);
    try testing.expect(game.registry.get(Health, idle).isFull());
    const at = game.registry.get(Body, guard).motion.position;
    try testing.expect(pathfind.length(at - pathfind.center(.{ 0, 0, 0 })) < hearth_distance);
    if (game.registry.valid(shade)) game.registry.destroy(shade);
    for (0..60 * 20) |_| try stepBoth(&game, &world);
    try testing.expect(!game.registry.get(Villager, guard).out);
    try testing.expect(game.registry.get(Health, guard).isFull());
}

test "shades don't come for guards, nor stay for them" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testSettlement(&world, &.{});
    defer game.deinit();
    _ = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .guard);
    for (0..60 * 30) |_| try stepBoth(&game, &world);
    try testing.expectEqual(0, Mobs.count(&game.registry));
    // the player goes far away
    game.body().* = .init(.{ 200.5, 0, 0.5 });
    _ = try game.mobs.spawn(&game.registry, .{ 9.5, 0, 3.5 });
    try game.stepMobs(&world, 0, test_dt);
    try testing.expectEqual(0, Mobs.count(&game.registry));
}
