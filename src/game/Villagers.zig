//! Villagers: people of the game's own. Each is a player in all but who plays them: a
//! `Body`, a `Health`, a `Hunger`, a `Seat` and `Orders`, so they walk, dig, place and
//! carry by the same rules (`Game.tickVillager`), and a `Villager` with what is theirs
//! alone. The `Villager` is also what tells them from the players, who have a `Seat` too.
//!
//! Each physics step gives them orders when they have none, and turns the orders into
//! the `TickInput` a player's keys would make. With nothing to do they wander around
//! their `anchor`. They don't get hungry, and don't pick up what lies around.
//!
//! One whose surroundings a step doesn't see (`Area.View`) stands still until it does.

const std = @import("std");
const math = @import("../math.zig");
const Player = @import("../Player.zig");
const Orbit = @import("../camera/Orbit.zig");
const figures = @import("../net/figures.zig");
const pathfind = @import("pathfind.zig");
const Game = @import("Game.zig");
const TickInput = @import("input.zig").TickInput;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Body = entities.Body;
const Health = entities.Health;
const Hunger = entities.Hunger;
const Seat = entities.Seat;
const Orders = entities.Orders;

const Pos = @Vector(3, f64);

/// how far from its anchor one wanders, sideways and up or down, in blocks
const wander_distance = 7;
const wander_height = 4;
/// the least and the most seconds one stands around between walks
const rest_min = 2.0;
const rest_max = 9.0;
/// most blocks one search for a way looks at. At most one villager searches in a step
const search_limit = 1024;
/// how much of the world has to be there around one for it to move, in blocks
const seen_around = 2;
/// how quickly they turn to where they walk (1/s)
const turn_rate = 10.0;

const names = [_][]const u8{
    "Ada",  "Bram", "Cleo", "Dov",  "Edda", "Finn", "Greta", "Hugo",
    "Iris", "Jory", "Kaia", "Lars", "Mina", "Nils", "Olive", "Pike",
    "Rosa", "Sten", "Tove", "Ulla", "Vera", "Wynn", "Yara",  "Zeke",
};

/// What is a villager's own, next to what they share with players.
pub const Villager = struct {
    /// picks their name and clothes
    who: u8,
    /// the block they stay around
    anchor: [3]i32,
    /// the hearth of the settlement they live in, or are on their way to
    home: ?[3]i32 = null,
    /// degrees, as the camera's
    yaw: f32 = 0,
    pitch: f32 = 0,
    /// seconds before they wander on
    rest: f32 = 0,
    walk: figures.Walk = .{},

    pub fn name(self: Villager) []const u8 {
        return names[self.who % names.len];
    }

    /// Whether they live at the hearth at `cell`.
    pub fn livesAt(self: Villager, cell: [3]i32) bool {
        return if (self.home) |home| std.meta.eql(home, cell) else false;
    }

    /// What they are doing, to show.
    pub fn doing(_: Villager) []const u8 {
        return "Idle";
    }
};

/// Adds a villager with their feet at `at`, who stays around there.
pub fn spawn(game: *Game, at: Pos) !Entity {
    const registry = &game.registry;
    const random = game.rng.random();
    const e = try registry.create();
    errdefer registry.destroy(e);
    _ = try registry.emplace(Body, e, .init(at));
    _ = try registry.emplace(Health, e, .full(Game.max_health));
    _ = try registry.emplace(Hunger, e, .{ .points = Game.max_hunger });
    _ = try registry.emplace(Seat, e, .{ .mode = .survival });
    _ = try registry.emplace(Orders, e, .{ .search_limit = search_limit });
    _ = try registry.emplace(Villager, e, .{
        .who = random.int(u8),
        .anchor = pathfind.cellAt(at + Pos{ 0, 1e-3, 0 }),
        .yaw = random.float(f32) * 360,
    });
    return e;
}

/// How many villagers there are.
pub fn count(registry: *const Registry) usize {
    return registry.len(Villager);
}

/// Removes every villager.
pub fn clear(registry: *Registry) void {
    var it = registry.view(.{Villager});
    while (it.next()) |e| registry.destroy(e);
}

/// One fixed step of every villager. `world` as for `Game.tick`.
pub fn step(game: *Game, world: anytype, dt: f64) !void {
    const acting = game.player;
    defer game.player = acting;
    var searched = false;
    var it = game.registry.view(.{ Villager, Body });
    while (it.next()) |e| {
        if (!seen(world, it.get(Body, e).motion.position)) {
            // or it is drawn moving on the spot
            it.get(Body, e).motion.startStep();
            continue;
        }
        game.player = e;
        try stepOne(game, world, e, &searched, dt);
    }
}

/// Steps the villager `e`, whom `game` acts for.
fn stepOne(game: *Game, world: anytype, e: Entity, searched: *bool, dt: f64) !void {
    const seconds: f32 = @floatCast(dt);
    const orders = game.orders();
    const own = game.registry.get(Villager, e);
    if (orders.len == 0) {
        own.rest -= seconds;
        if (own.rest <= 0) {
            const random = game.rng.random();
            own.rest = rest_min + random.float(f32) * (rest_max - rest_min);
            if (wanderTo(game, world, own.anchor)) |cell| _ = orders.add(.{ .walk = cell });
        }
    }

    orders.may_search = !searched.*;
    orders.searched = false;
    const next = try orders.step(world, game, dt);
    if (orders.searched) searched.* = true;

    const body = game.bodyConst();
    const level: math.Vec3 = .{ next.heading[0], 0, next.heading[2] };
    if (next.look) |point| {
        const look = Orbit.angles(Orders.eyeAfter(body, dt), point);
        own.yaw = look.yaw;
        own.pitch = look.pitch;
    } else if (math.length(level) > 0.01) {
        const share: f32 = 1 - @exp(-turn_rate * seconds);
        const ahead = std.math.radiansToDegrees(std.math.atan2(level[0], -level[2]));
        own.yaw = Orbit.turn(own.yaw, ahead, share);
        own.pitch -= own.pitch * share;
    }
    var tick: TickInput = .{ .yaw = own.yaw, .pitch = own.pitch };
    tick.move.jump = next.jump or body.in_water;
    Orbit.apply(&tick.move, next.heading, .{ .yaw = own.yaw, .pitch = own.pitch }, false);
    if (next.command) |command| _ = tick.add(command);
    _ = try game.tickVillager(world, e, tick, dt);

    const moved = game.bodyConst().motion.moved();
    own.walk.update(@floatCast(@sqrt(moved[0] * moved[0] + moved[2] * moved[2])), seconds);
}

/// Whether the world is there around `pos`, so that a body there doesn't fall through
/// what isn't loaded.
fn seen(world: anytype, pos: Pos) bool {
    const feet = pathfind.cellAt(pos);
    for ([_]i32{ -seen_around, seen_around }) |x| {
        for ([_]i32{ -seen_around, seen_around }) |y| {
            for ([_]i32{ -seen_around, seen_around }) |z| {
                if (world.getBlock(feet[0] + x, feet[1] + y, feet[2] + z) == null) return false;
            }
        }
    }
    return true;
}

/// Somewhere to stand near `anchor`, or null when the first place tried isn't.
fn wanderTo(game: *Game, world: anytype, anchor: [3]i32) ?[3]i32 {
    const random = game.rng.random();
    const cell = pathfind.groundUnder(world, .{
        anchor[0] + random.intRangeAtMost(i32, -wander_distance, wander_distance),
        anchor[1] + wander_height,
        anchor[2] + random.intRangeAtMost(i32, -wander_distance, wander_distance),
    });
    if (cell[1] < anchor[1] - wander_height or !pathfind.standable(world, cell)) return null;
    if (world.isWater(cell[0], cell[1], cell[2])) return null;
    return cell;
}

const testing = std.testing;
const TestWorld = Game.TestWorld;
const test_dt = 1.0 / 60.0;

fn testGame() !Game {
    var game = try Game.init(testing.allocator, .{ 40.5, 0, 40.5 });
    game.setPeaceful(true);
    return game;
}

test "a villager wanders, but stays around" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    const e = try spawn(&game, .{ 0.5, 0, 0.5 });
    var walked: f64 = 0;
    for (0..60 * 40) |_| {
        try step(&game, &world, test_dt);
        const body = game.registry.get(Body, e);
        const moved = body.motion.moved();
        walked += @sqrt(moved[0] * moved[0] + moved[2] * moved[2]);
        try testing.expect(@abs(body.motion.position[0]) < wander_distance + 2);
        try testing.expect(@abs(body.motion.position[2]) < wander_distance + 2);
    }
    try testing.expect(walked > 5);
    // whoever the game acted for is so again
    try testing.expect(game.player.eql(game.local.?));
}

test "a villager is no player" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    const e = try spawn(&game, .{ 0.5, 0, 0.5 });
    try testing.expectEqual(1, game.playerCount());
    try testing.expectEqual(1, count(&game.registry));

    // shades don't come for them, nor after them
    game.setPeaceful(false);
    game.setMode(.creative);
    _ = try game.mobs.spawn(&game.registry, .{ 2.5, 0, 0.5 });
    for (0..60 * 5) |_| try game.stepMobs(&world, 0, test_dt);
    try testing.expect(game.registry.get(Health, e).isFull());

    // and they leave what lies around
    _ = try @import("Items.zig").spawn(&game.registry, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 0, 0, 0 }, 0);
    for (0..60) |_| try step(&game, &world, test_dt);
    try testing.expectEqual(0, game.registry.get(Seat, e).inventory.countOf(.dirt));

    game.clearEntities();
    try testing.expectEqual(0, count(&game.registry));
    try testing.expectEqual(1, game.playerCount());
}

test "a villager waits where the world isn't seen" {
    const Edge = struct {
        inner: *TestWorld,
        pub fn getBlock(self: @This(), x: i32, y: i32, z: i32) ?@import("../world.zig").BlockId {
            return if (x > 100) null else self.inner.getBlock(x, y, z);
        }
        pub fn setBlock(self: @This(), x: i32, y: i32, z: i32, id: @import("../world.zig").BlockId) !void {
            try self.inner.setBlock(x, y, z, id);
        }
        pub fn isSolid(self: @This(), x: i32, y: i32, z: i32) bool {
            return x <= 100 and self.inner.isSolid(x, y, z);
        }
        pub fn solidWidth(self: @This(), x: i32, y: i32, z: i32) f32 {
            return if (self.isSolid(x, y, z)) 1 else 0;
        }
        pub fn isWater(_: @This(), _: i32, _: i32, _: i32) bool {
            return false;
        }
    };
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    const e = try spawn(&game, .{ 120.5, 0, 0.5 });
    for (0..120) |_| try step(&game, Edge{ .inner = &world }, test_dt);
    try testing.expectEqual(Pos{ 120.5, 0, 0.5 }, game.registry.get(Body, e).motion.position);
}
