//! Villagers: people of the game's own. Each is a player in all but who plays them: a
//! `Body`, a `Health`, a `Hunger`, a `Seat` and `Orders`, so they walk, dig, place and
//! carry by the same rules (`Game.tickVillager`), and a `Villager` with what is theirs
//! alone. The `Villager` is also what tells them from the players, who have a `Seat` too.
//!
//! Each physics step gives them orders when they have none, and turns the orders into
//! the `TickInput` a player's keys would make. With nothing to do they wander around
//! their `anchor`.
//!
//! Wanderers live alone in tiny homes that the terrain has here and there
//! (`Terrain.Home`): one comes when a player gets near, and goes when they are far. Given
//! something to eat, a wanderer follows whoever gave it to the nearest settlement with a
//! bed free (Settlements.zig), and lives there from then on. They don't get hungry, and don't pick up what lies around.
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
const Settlements = @import("Settlements.zig");
const jobs = @import("jobs.zig");
const Guard = @import("Guard.zig");
const Items = @import("Items.zig");
const ItemId = @import("item.zig").ItemId;
const Terrain = @import("../world.zig").Terrain;
const Inventory = @import("Inventory.zig");
const Containers = @import("Containers.zig");
const appendInt = Containers.appendInt;

const Pos = @Vector(3, f64);

/// how far from its anchor one wanders, sideways and up or down, in blocks
const wander_distance = 7;
const wander_height = 4;
/// the least and the most seconds one stands around between walks
const rest_min = 2.0;
const rest_max = 9.0;
/// the seconds a hungry one rests after everything they do
const hungry_rest = 5.0;
/// most blocks one search for a way looks at. At most one villager searches in a step
const search_limit = 1024;
/// how much of the world has to be there around one for it to move, in blocks
const seen_around = 2;
/// how quickly they turn to where they walk (1/s)
const turn_rate = 10.0;

/// following, they come this near, and set off again when the player is further
const follow_near = 3.0;
const follow_far = 5.0;
/// further than this (blocks) from the player they follow, they catch up at once
const catch_up_distance = 24.0;
/// seconds between looking for homes with players near, and how near and how far
const home_interval = 1.0;
const home_near = 72.0;
const home_far = 112.0;

const names = [_][]const u8{
    "Ada",  "Bram", "Cleo", "Dov",  "Edda", "Finn", "Greta", "Hugo",
    "Iris", "Jory", "Kaia", "Lars", "Mina", "Nils", "Olive", "Pike",
    "Rosa", "Sten", "Tove", "Ulla", "Vera", "Wynn", "Yara",  "Zeke",
};

pub const Job = jobs.Job;

/// What came of a player talking to a villager, to say on screen.
pub const Talk = enum(u8) {
    none,
    /// they come along
    joins,
    /// they would, for food
    hungry,
    /// they would, but no settlement has a bed free
    no_bed,
    /// they live in a settlement already, or are on their way
    settled,

    pub fn text(self: Talk) ?[]const u8 {
        return switch (self) {
            .none => null,
            .joins => "\"Lead the way! I'll follow you home.\"",
            .hungry => "\"I'm hungry... I'd come along for something to eat.\"",
            .no_bed => "\"Have you a bed for me? Your settlement needs one free.\"",
            .settled => "\"Good to see you!\"",
        };
    }
};

/// What is a villager's own, next to what they share with players.
pub const Villager = struct {
    /// picks their name and clothes
    who: u8,
    /// the block they stay around
    anchor: [3]i32,
    /// the hearth of the settlement they live in, or are on their way to
    home: ?[3]i32 = null,
    /// the home in the wild they were found in (`Terrain.Home.cell`), until they leave it
    wild: ?[2]i32 = null,
    /// on their way to `home`, after `leader`, or else the nearest player
    following: bool = false,
    leader: ?Entity = null,
    job: Job = .idle,
    /// what they can't go on without, when storage has none
    lacks: ?ItemId = null,
    /// seconds until they are hungry; they eat from storage then (jobs.zig)
    fed: f32 = jobs.meal_seconds,
    /// knocked out by shades, until their health is back (Guard.zig)
    out: bool = false,
    /// counts up to the next health point regained
    heal_timer: f32 = 0,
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

    /// Whether they went without a meal in their settlement.
    pub fn hungry(self: Villager) bool {
        return self.fed <= 0 and self.home != null and !self.following;
    }

    /// What they are doing, to show.
    pub fn doing(self: Villager) []const u8 {
        if (self.following) return "On the way";
        if (self.out) return "Knocked out";
        return self.job.title();
    }
};

/// Adds a villager with their feet at `at`, who stays around there.
pub fn spawn(game: *Game, at: Pos) !Entity {
    const random = game.rng.random();
    return create(&game.registry, at, .{
        .who = random.int(u8),
        .anchor = pathfind.cellAt(at + Pos{ 0, 1e-3, 0 }),
        .yaw = random.float(f32) * 360,
    }, .{ .mode = .survival });
}

fn create(registry: *Registry, at: Pos, own: Villager, seat: Seat) !Entity {
    const e = try registry.create();
    errdefer registry.destroy(e);
    _ = try registry.emplace(Body, e, .init(at));
    _ = try registry.emplace(Health, e, .full(Game.max_health));
    _ = try registry.emplace(Hunger, e, .{ .points = Game.max_hunger });
    _ = try registry.emplace(Seat, e, seat);
    _ = try registry.emplace(Orders, e, .{ .search_limit = search_limit });
    _ = try registry.emplace(Villager, e, own);
    return e;
}

/// The player of `game` talks to the villager `e`, with whatever they hold: food makes one
/// without a home come along, if a settlement has a bed free.
pub fn talk(game: *Game, e: Entity) !Talk {
    const registry = &game.registry;
    if (registry.get(Villager, e).home != null) return .settled;
    const feet = pathfind.cellAt(game.bodyConst().motion.position);
    const settlement = Settlements.withRoom(registry, feet) orelse return .no_bed;
    const inventory = &game.seat().inventory;
    const held = inventory.held() orelse return .hungry;
    if (held.food() == null) return .hungry;
    const own = registry.get(Villager, e);
    if (own.wild) |wild| {
        try game.settlements.left.put(game.allocator, wild, {});
        own.wild = null;
    }
    if (game.seatConst().mode == .survival) _ = inventory.takeOne();
    own.home = registry.get(Settlements.Settlement, settlement).cell;
    own.following = true;
    own.leader = game.player;
    registry.get(Orders, e).clearFor(registry, e);
    return .joins;
}

/// Gives the villager `e` another job, if they live in a settlement and are there.
pub fn setJob(game: *Game, e: Entity, job: Job) void {
    const registry = &game.registry;
    // a joined player may ask for one who is gone
    if (!registry.valid(e)) return;
    const own = registry.tryGet(Villager, e) orelse return;
    if (own.home == null or own.following or own.job == job) return;
    own.job = job;
    own.lacks = null;
    own.rest = 0;
    _ = registry.remove(entities.Climb, e);
    registry.get(Orders, e).clearFor(registry, e);
}

/// Brings wanderers to the homes of `terrain` that players are near, and takes away those
/// whom everyone is far from. `world.getBlock(x, y, z) ?BlockId`, null where not loaded.
fn stepWilds(game: *Game, world: anytype, terrain: Terrain) !void {
    const registry = &game.registry;
    var players: [Game.max_players]Pos = undefined;
    var n: usize = 0;
    var seats = registry.view(.{ Seat, Body });
    while (seats.next()) |e| {
        if (n == players.len) break;
        if (registry.has(Villager, e)) continue;
        players[n] = seats.get(Body, e).motion.position;
        n += 1;
    }
    var it = registry.view(.{ Villager, Body });
    while (it.next()) |e| {
        if (it.get(Villager, e).wild == null) continue;
        const at = it.get(Body, e).motion.position;
        for (players[0..n]) |p| {
            if (levelLength(p - at) < home_far) break;
        } else registry.destroy(e);
    }
    for (players[0..n]) |p| {
        const feet = pathfind.cellAt(p);
        const reach: i32 = home_near;
        var gz = @divFloor(feet[2] - reach, Terrain.home_cell);
        while (gz <= @divFloor(feet[2] + reach, Terrain.home_cell)) : (gz += 1) {
            var gx = @divFloor(feet[0] - reach, Terrain.home_cell);
            while (gx <= @divFloor(feet[0] + reach, Terrain.home_cell)) : (gx += 1) {
                const grid = [2]i32{ gx, gz };
                if (game.settlements.left.contains(grid) or livesWild(registry, grid)) continue;
                const home = terrain.homeIn(grid) orelse continue;
                const at = pathfind.spot(.walk, home.inside());
                if (levelLength(at - p) > home_near or !seen(world, at)) continue;
                // not in what an old world saved, and someone may have built or dug there
                if (!home.stands(world) or !pathfind.standable(world, home.inside())) continue;
                const e = try spawn(game, at);
                const own = registry.get(Villager, e);
                own.wild = grid;
                own.anchor = home.outside();
                // the same one each time
                own.who = @truncate(terrain.hash(gx, gz, name_salt));
            }
        }
    }
}

fn livesWild(registry: *const Registry, grid: [2]i32) bool {
    for (registry.storageConst(Villager).values.items) |v| {
        if (v.wild) |wild| if (std.meta.eql(wild, grid)) return true;
    }
    return false;
}

const name_salt = 90_100;

fn levelLength(d: Pos) f64 {
    return @sqrt(d[0] * d[0] + d[2] * d[2]);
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
    if (game.terrain) |terrain| {
        game.home_timer -= dt;
        if (game.home_timer <= 0) {
            game.home_timer = home_interval;
            try stepWilds(game, world, terrain);
        }
    }
    jobs.tickSkipped(&game.registry, @floatCast(dt));
    var searched = false;
    var it = game.registry.view(.{ Villager, Body });
    while (it.next()) |e| {
        checkHome(game, e);
        if (it.get(Villager, e).following) catchUp(game, world, e);
        if (!seen(world, it.get(Body, e).motion.position)) {
            // or it is drawn moving on the spot
            it.get(Body, e).motion.startStep();
            continue;
        }
        game.player = e;
        try stepOne(game, world, e, &searched, dt);
    }
}

/// Whom the villager `e` follows: their leader, or if they left, the nearest player.
fn leaderOf(game: *Game, e: Entity) ?Entity {
    const registry = &game.registry;
    const own = registry.get(Villager, e);
    if (own.leader) |leader| if (registry.valid(leader) and registry.has(Seat, leader)) return leader;
    const at = registry.get(Body, e).motion.position;
    var best: ?Entity = null;
    var best_distance: f64 = 0;
    var it = registry.view(.{ Seat, Body });
    while (it.next()) |other| {
        if (registry.has(Villager, other)) continue;
        const distance = pathfind.length(it.get(Body, other).motion.position - at);
        if (best != null and distance >= best_distance) continue;
        best = other;
        best_distance = distance;
    }
    own.leader = best;
    return best;
}

/// Without their settlement, whose hearth is gone, a villager stays where they are, on
/// their own again; on its land, one who followed is home.
fn checkHome(game: *Game, e: Entity) void {
    const registry = &game.registry;
    const own = registry.get(Villager, e);
    const home = own.home orelse return;
    const feet = pathfind.cellAt(registry.get(Body, e).motion.position + Pos{ 0, 1e-3, 0 });
    if (game.settlements.at(registry, home) == null) {
        own.home = null;
        own.job = .idle;
        own.lacks = null;
        own.anchor = feet;
        _ = registry.remove(entities.Climb, e);
    } else if (!own.following or !Settlements.covers(home, feet)) {
        return;
    } else own.anchor = home;
    own.following = false;
    own.leader = null;
    registry.get(Orders, e).clearFor(registry, e);
}

/// Puts the villager `e` next to whom they follow, if that is far and on the ground.
fn catchUp(game: *Game, world: anytype, e: Entity) void {
    const registry = &game.registry;
    const leader = registry.get(Body, leaderOf(game, e) orelse return);
    const body = registry.get(Body, e);
    if (pathfind.length(leader.motion.position - body.motion.position) < catch_up_distance) return;
    if (!leader.on_ground) return;
    const feet = pathfind.cellAt(leader.motion.position + Pos{ 0, 1e-3, 0 });
    for ([_][2]i32{ .{ 2, 0 }, .{ -2, 0 }, .{ 0, 2 }, .{ 0, -2 }, .{ 0, 0 } }) |off| {
        const cell = [3]i32{ feet[0] + off[0], feet[1], feet[2] + off[1] };
        if (!pathfind.standable(world, cell)) continue;
        body.* = .init(pathfind.spot(.walk, cell));
        registry.get(Orders, e).clearFor(registry, e);
        return;
    }
}

/// Orders for the villager `e` to come to whom they follow, or to stay once there.
fn follow(game: *Game, world: anytype, e: Entity) void {
    const registry = &game.registry;
    const leader = registry.get(Body, leaderOf(game, e) orelse return).motion.position;
    const at = registry.get(Body, e).motion.position;
    const orders = registry.get(Orders, e);
    const distance = pathfind.length(leader - at);
    if (orders.len > 0) {
        const to = pathfind.spot(.walk, orders.items()[0].target());
        if (distance > follow_near and pathfind.length(leader - to) < follow_far) return;
        orders.clearFor(registry, e);
    }
    if (distance < follow_far) return;
    _ = orders.add(.{ .walk = pathfind.groundUnder(world, pathfind.cellAt(leader + Pos{ 0, 1e-3, 0 })) });
}

/// Steps the villager `e`, whom `game` acts for.
fn stepOne(game: *Game, world: anytype, e: Entity, searched: *bool, dt: f64) !void {
    const seconds: f32 = @floatCast(dt);
    const orders = game.orders();
    const own = game.registry.get(Villager, e);
    if (own.home != null and !own.following) own.fed = @max(0, own.fed - seconds);
    Guard.heal(game, seconds);
    const guarded = if (own.job == .guard and !own.following and !own.out) own.home else null;
    const blow = if (guarded != null) Guard.strike(game, world, dt) else null;
    if (blow != null) {
        // what they were doing waits
    } else if (own.following) {
        follow(game, world, e);
    } else if (own.out) {
        Guard.recover(game, world, seconds);
    } else if (guarded != null and Guard.chase(game, world, guarded.?)) {
        // on the way to a shade
    } else if (orders.len == 0) {
        own.rest -= seconds;
        const home = if (own.rest <= 0) own.home else null;
        const work = if (home) |hearth| try jobs.next(game, world, own.job, hearth) else null;
        if (work) |order| {
            _ = orders.add(order);
        } else if (own.rest <= 0) {
            const random = game.rng.random();
            own.rest = rest_min + random.float(f32) * (rest_max - rest_min);
            if (wanderTo(game, world, own.anchor)) |cell| _ = orders.add(.{ .walk = cell });
        }
    }

    orders.may_search = !searched.*;
    orders.searched = false;
    const next = blow orelse try orders.step(world, game, dt);
    if (orders.searched) searched.* = true;
    if (next.ended) |was| {
        try jobs.ended(game, world, was);
        jobs.eat(game);
        if (guarded) |hearth| try Guard.ended(game, was, hearth);
        if (own.hungry()) own.rest = hungry_rest;
    }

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
    // let go after each hit, so as not to dig what is behind
    if (guarded != null and game.seat().break_held) _ = tick.add(.break_stop);
    if (next.command) |command| _ = tick.add(command);
    _ = try game.tickVillager(world, e, tick, dt);
    const inventory = &game.seat().inventory;
    if (own.job.gathers()) {
        _ = Items.collect(&game.registry, game.bodyConst(), inventory, null);
    } else if (own.job == .builder) {
        // the scaffolds they dug
        _ = Items.collect(&game.registry, game.bodyConst(), inventory, .scaffold);
    }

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

/// A villager in settlements.dat: f64 x, y, z, f32 yaw, u8 who, u8 job, u8 flags (1 has a
/// home, 2 following), i32 x, y, z of the home, and of the anchor, then what they carry,
/// u16 item, u8 count, u16 durability for every inventory slot; and, but in version 1, f32
/// seconds until they are hungry.
const Flags = packed struct(u8) {
    home: bool = false,
    following: bool = false,
    _: u6 = 0,
};

pub fn encode(
    registry: *const Registry,
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
) !void {
    var n: u32 = 0;
    for (registry.storageConst(Villager).values.items) |v| n += @intFromBool(v.wild == null);
    try appendInt(allocator, out, u32, n);
    var it = registry.viewConst(.{ Villager, Body, Seat });
    while (it.next()) |e| {
        const own = it.get(Villager, e);
        if (own.wild != null) continue;
        const at: [3]f64 = it.get(Body, e).motion.position;
        for (at) |v| try appendInt(allocator, out, u64, @bitCast(v));
        try appendInt(allocator, out, u32, @bitCast(own.yaw));
        try appendInt(allocator, out, u8, own.who);
        try appendInt(allocator, out, u8, @backingInt(own.job));
        const flags: Flags = .{ .home = own.home != null, .following = own.following };
        try appendInt(allocator, out, u8, @bitCast(flags));
        for (own.home orelse [3]i32{ 0, 0, 0 }) |v| try appendInt(allocator, out, i32, v);
        for (own.anchor) |v| try appendInt(allocator, out, i32, v);
        for (it.get(Seat, e).inventory.slots) |slot| {
            try appendInt(allocator, out, u16, @backingInt(slot.item));
            try appendInt(allocator, out, u8, slot.count);
            try appendInt(allocator, out, u16, slot.durability);
        }
        try appendInt(allocator, out, u32, @bitCast(own.fed));
    }
}

/// Adds the villagers that `encode` wrote, in this `version` of settlements.dat.
pub fn decode(registry: *Registry, r: *Containers.Reader, version: u32) !void {
    for (0..try r.int(u32)) |_| {
        var at: [3]f64 = undefined;
        for (&at) |*v| {
            v.* = @bitCast(try r.int(u64));
            // blocks around it are looked at, which must not overflow
            if (!std.math.isFinite(v.*) or @abs(v.*) > 1 << 30) return error.BadPosition;
        }
        const yaw: f32 = @bitCast(try r.int(u32));
        var own: Villager = .{
            .who = try r.int(u8),
            .anchor = undefined,
            .yaw = if (std.math.isFinite(yaw)) yaw else 0,
        };
        own.job = std.enums.fromInt(Job, try r.int(u8)) orelse .idle;
        const flags: Flags = @bitCast(try r.int(u8));
        const home = [3]i32{ try r.int(i32), try r.int(i32), try r.int(i32) };
        if (flags.home) own.home = home;
        own.following = flags.home and flags.following;
        for (&own.anchor) |*v| {
            v.* = try r.int(i32);
            if (@abs(v.*) > 1 << 30) return error.BadPosition;
        }
        var seat: Seat = .{ .mode = .survival };
        for (&seat.inventory.slots) |*slot| {
            slot.item = @fromBackingInt(@intCast(try r.int(u16)));
            slot.count = try r.int(u8);
            slot.durability = try r.int(u16);
            slot.* = Inventory.sanitized(slot.*);
        }
        if (version >= 2) {
            const fed: f32 = @bitCast(try r.int(u32));
            if (std.math.isFinite(fed)) own.fed = std.math.clamp(fed, 0, jobs.meal_seconds);
        }
        _ = try create(registry, at, own, seat);
    }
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

/// A settlement at (0, 0, 0) with a bed, a villager who wants to come at (40, 0, 0), and
/// the player next to them.
fn testRecruiting(game: *Game, world: *TestWorld) !Entity {
    try world.setBlock(0, 0, 0, .hearth);
    try game.settlements.placed(&game.registry, .{ 0, 0, 0 }, .hearth);
    try world.setBlock(2, 0, 0, .bed);
    try game.settlements.placed(&game.registry, .{ 2, 0, 0 }, .bed);
    const e = try spawn(game, .{ 60.5, 0, 0.5 });
    game.body().* = .init(.{ 58.5, 0, 0.5 });
    return e;
}

test "a villager comes along for food and a bed, and settles" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    const e = try testRecruiting(&game, &world);
    try testing.expectEqual(.hungry, try talk(&game, e));
    game.seat().inventory.slots[game.seat().inventory.selected] = .of(.apple, 2);
    try testing.expectEqual(.joins, try talk(&game, e));
    try testing.expectEqual(1, game.seat().inventory.countOf(.apple));
    try testing.expectEqual(.settled, try talk(&game, e));
    // the bed is taken, though they aren't there yet
    const other = try spawn(&game, .{ 60.5, 0, 4.5 });
    try testing.expectEqual(.no_bed, try talk(&game, other));

    // the player walks home, with the villager behind them
    for (0..60 * 30) |_| {
        const player = game.body();
        if (player.motion.position[0] > 6) player.step(&world, .{ .forward = 1 }, 270, 0, test_dt);
        try step(&game, &world, test_dt);
    }
    const own = game.registry.get(Villager, e);
    try testing.expect(!own.following and own.livesAt(.{ 0, 0, 0 }));
    const at = pathfind.cellAt(game.registry.get(Body, e).motion.position);
    try testing.expect(Settlements.covers(.{ 0, 0, 0 }, at));

    // without its hearth, there is no settlement to live in
    game.settlements.remove(&game.registry, .{ 0, 0, 0 });
    try step(&game, &world, test_dt);
    try testing.expectEqual(null, game.registry.get(Villager, e).home);
}

test "a villager left far behind catches up" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    const e = try testRecruiting(&game, &world);
    game.seat().inventory.slots[game.seat().inventory.selected] = .of(.apple, 1);
    try testing.expectEqual(.joins, try talk(&game, e));
    game.body().* = .init(.{ 300.5, 0, 0.5 });
    game.body().step(&world, .{}, 0, 0, test_dt);
    try step(&game, &world, test_dt);
    const at = game.registry.get(Body, e).motion.position;
    try testing.expect(@abs(at[0] - 300.5) < 4);
}

test "settlements and villagers survive saving" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame();
    defer game.deinit();
    const e = try testRecruiting(&game, &world);
    game.seat().inventory.slots[game.seat().inventory.selected] = .of(.apple, 1);
    game.registry.get(Villager, e).wild = .{ 3, -4 };
    // one still at home in the wild isn't saved
    const wild = try spawn(&game, .{ 90.5, 0, 0.5 });
    game.registry.get(Villager, wild).wild = .{ 5, 5 };
    try testing.expectEqual(.joins, try talk(&game, e));
    game.registry.get(Seat, e).inventory.slots[4] = .of(.planks, 7);
    game.registry.get(Villager, e).fed = 12;
    try game.settlements.placed(&game.registry, .{ 5, 0, 5 }, .young_wheat);
    try game.settlements.harvested(&game.registry, .{ 6, 0, 5 });

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try game.settlements.encode(&game.registry, testing.allocator, &data);
    var loaded = try testGame();
    defer loaded.deinit();
    try loaded.settlements.decode(&loaded.registry, data.items);
    try testing.expectEqual(1, count(&loaded.registry));
    try testing.expect(loaded.settlements.left.contains(.{ 3, -4 }));
    const settlement = loaded.settlements.at(&loaded.registry, .{ 0, 0, 0 }).?;
    try testing.expectEqual(
        Settlements.About{ .villagers = 1, .beds = 1 },
        Settlements.about(&loaded.registry, settlement),
    );
    const back = loaded.registry.storage(Villager).entities.items[0];
    const own = loaded.registry.get(Villager, back);
    try testing.expect(own.following);
    try testing.expectEqual(game.registry.get(Villager, e).who, own.who);
    try testing.expectEqual(7, loaded.registry.get(Seat, back).inventory.countOf(.planks));
    try testing.expectEqual(1, loaded.playerCount());
    try testing.expectEqual(12, own.fed);
    try testing.expectEqualDeep(
        game.registry.storageConst(entities.Crop).values.items,
        loaded.registry.storageConst(entities.Crop).values.items,
    );

    try testing.expectError(
        error.EndOfData,
        loaded.settlements.decode(&loaded.registry, data.items[0 .. data.items.len - 2]),
    );
    try testing.expectError(error.BadMagic, loaded.settlements.decode(&loaded.registry, "nope"));
    try testing.expectEqual(0, count(&loaded.registry));
}

test "a wanderer is at home when a player gets near, and gone once they have left it" {
    var game = try testGame();
    defer game.deinit();
    const terrain: Terrain = .{ .seed = 7 };
    game.terrain = terrain;
    const home = for (1..40) |i| {
        if (terrain.homeIn(.{ @intCast(i), 1 })) |home| break home;
    } else return error.NoHome;
    // only the ground and the posts, or not even those, as in a world saved before homes
    const Homestead = struct {
        floor: i32,
        post: ?@import("../world.zig").BlockId,
        at: [2]i32,
        pub fn getBlock(self: @This(), x: i32, y: i32, z: i32) ?@import("../world.zig").BlockId {
            const corner = @abs(x - self.at[0]) == 2 and @abs(z - self.at[1]) == 2;
            if (corner and y == self.floor + 1) return self.post orelse .air;
            return if (y <= self.floor) .stone else .air;
        }
        pub fn setBlock(_: @This(), _: i32, _: i32, _: i32, _: @import("../world.zig").BlockId) !void {}
        pub fn isSolid(self: @This(), _: i32, y: i32, _: i32) bool {
            return y <= self.floor;
        }
        pub fn solidWidth(self: @This(), x: i32, y: i32, z: i32) f32 {
            return if (self.isSolid(x, y, z)) 1 else 0;
        }
        pub fn isWater(_: @This(), _: i32, _: i32, _: i32) bool {
            return false;
        }
    };
    var world: Homestead = .{
        .floor = home.floor,
        .post = null,
        .at = .{ home.x, home.z },
    };
    const near = pathfind.spot(.walk, home.outside());
    game.body().* = .init(near);
    const count_there = struct {
        fn at(g: *Game, grid: [2]i32) usize {
            var n: usize = 0;
            for (g.registry.storage(Villager).values.items) |v| {
                if (v.wild) |wild| n += @intFromBool(std.meta.eql(wild, grid));
            }
            return n;
        }
    }.at;
    for (0..60 * 2) |_| try step(&game, world, test_dt);
    try testing.expectEqual(0, count_there(&game, home.cell));
    world.post = home.post;
    for (0..60 * 3) |_| try step(&game, world, test_dt);
    try testing.expectEqual(1, count_there(&game, home.cell));
    // gone when everyone is far, and there again after
    game.body().* = .init(near + Pos{ 0, 0, 5000 });
    for (0..60 * 2) |_| try step(&game, world, test_dt);
    try testing.expectEqual(0, count_there(&game, home.cell));
    game.body().* = .init(near);
    try game.settlements.left.put(testing.allocator, home.cell, {});
    for (0..60 * 2) |_| try step(&game, world, test_dt);
    try testing.expectEqual(0, count_there(&game, home.cell));
}
