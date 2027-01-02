//! What the player was told to do in the third-person camera: places to walk to, blocks
//! to break, blocks to place and, for the blueprint, things to take out of chests and
//! scaffolds to climb, done one at a time, in order.
//!
//! The player finds their way with a `Route`, a component of theirs while they go
//! somewhere.
//!
//! This only makes input: each physics step it says which way to go, where
//! to look and which `Command` to give, and App puts that in the step's `TickInput`. The
//! game checks everything again, so an order can fail, and the next one goes on.

const std = @import("std");
const math = @import("../math.zig");
const Player = @import("../Player.zig");
const BlockId = @import("../world.zig").BlockId;
const Game = @import("Game.zig");
const Route = @import("Route.zig");
const entities = @import("entities.zig");
const pathfind = @import("pathfind.zig");
const ItemId = @import("item.zig").ItemId;
const Command = @import("input.zig").Command;
const Pos = @Vector(3, f64);

const Orders = @This();

pub const groundUnder = pathfind.groundUnder;

pub const capacity = 256;

/// the player gets this much closer than their reach before they stop walking
const reach_slack = 0.5;
/// how near a block is sure to be in sight for good
const near_reach = 2.5;
/// moving further than this in one step is a teleport or a respawn
const teleport_distance = 3.0;
/// getting nowhere with a block for this long, in seconds, gives up on it
const patience = 3.0;
/// between the presses for one block, and after a block is done
const press_seconds = 0.2;
const pause_seconds = 0.18;
/// how long the player tries to get out of the way of a block
const step_out_seconds = 1.5;
/// how long the host of a joined game has to answer that something was taken
const answer_seconds = 1.0;
/// how often breaking one block may be interrupted before giving up on it
const max_interruptions = 5;
/// this close to the middle of a block is in the middle of it, on a scaffold
const middle_distance = 0.1;
/// slower than this (blocks per second, level) is standing still
const still_speed = 0.3;
/// sinking faster than this in water, the player swims up a little to keep their depth
const sinking_speed = 0.15;

pub const Order = union(enum) {
    /// the block the feet go in
    walk: [3]i32,
    dig: [3]i32,
    place: Place,
    /// for the blueprint
    take: Command.Take,
    /// for a builder (Builder.zig): puts back what they didn't use
    store: Command.Store,
    /// for the blueprint: puts a scaffold in this block and gets on top of it, by jumping
    /// up from it
    rise: [3]i32,

    pub const Place = struct {
        cell: [3]i32,
        item: ItemId,
        /// from the blueprint, not clicked
        planned: bool = false,
    };

    /// The block it is about.
    pub fn target(self: Order) [3]i32 {
        return switch (self) {
            .walk, .dig, .rise => |cell| cell,
            .place => |p| p.cell,
            .take => |t| t.cell,
            .store => |s| s.cell,
        };
    }
};

/// What to do in one physics step.
pub const Step = struct {
    /// the way to go, 1 long, or zero to stay; level unless flying
    heading: math.Vec3 = .{ 0, 0, 0 },
    jump: bool = false,
    /// the fastest to fly, so as not to fly past where the player is going
    max_speed: f32 = Route.max_speed,
    /// a point to look at
    look: ?Pos = null,
    command: ?Command = null,
    /// an order that ended with this step, and whether it was done
    ended: ?Ended = null,

    pub const Ended = struct {
        order: Order,
        done: bool,
        /// it wasn't, for there being no way to get within reach
        short: bool = false,
    };
};

buf: [capacity]Order = undefined,
len: usize = 0,
/// where the player was on the last step
last: ?Pos = null,
/// seconds before the next order starts
pause: f64 = 0,
/// how the first order is going
current: Current = .{},
/// most blocks one search for a way looks at
search_limit: usize = pathfind.default_limit,
/// whether `step` may search for a way; if not, whoever needs one waits. And whether the
/// last one did
may_search: bool = true,
searched: bool = false,

const Current = struct {
    /// once the player is as close as they get, whether that is where they were going
    went: ?bool = null,
    /// they are going nearer to a block to break, which was out of sight where they stopped
    nearer: bool = false,
    /// seconds since the last press, and without getting anywhere
    since_press: f64 = press_seconds,
    idle: f64 = 0,
    stepping_out: f64 = 0,
    /// how often the player lost the block they were breaking
    interruptions: u8 = 0,
    /// how many the player carried before taking more
    carried: ?u32 = null,
};

pub fn items(self: *const Orders) []const Order {
    return self.buf[0..self.len];
}

/// Adds `order` at the end; false (and left out) when full or there already.
pub fn add(self: *Orders, order: Order) bool {
    if (self.len == capacity) return false;
    if (order != .walk) for (self.items()) |other| {
        if (std.meta.activeTag(other) == order and
            std.meta.eql(other.target(), order.target())) return false;
    };
    self.buf[self.len] = order;
    self.len += 1;
    return true;
}

/// Forgets the orders, and the way the player of `game` was going.
pub fn clear(self: *Orders, game: *Game) void {
    _ = game.registry.remove(Route, game.player);
    self.len = 0;
    self.last = null;
    self.pause = 0;
    self.current = .{};
}

/// `clear`, for the orders of `e`, who isn't the player acted for: they let go of the
/// break button at once.
pub fn clearFor(self: *Orders, registry: *entities.Registry, e: entities.Entity) void {
    _ = registry.remove(Route, e);
    self.len = 0;
    self.last = null;
    self.pause = 0;
    self.current = .{};
    const seat = registry.get(Game.Seat, e);
    seat.break_held = false;
    seat.mining = null;
}

/// Whether the break button is held for these orders now.
pub fn digging(self: *const Orders) bool {
    return self.len > 0 and self.buf[0] == .dig;
}

/// Whether the block `cell` is to be broken.
pub fn digs(self: *const Orders, cell: [3]i32) bool {
    for (self.items()) |order| {
        if (order == .dig and std.meta.eql(order.dig, cell)) return true;
    }
    return false;
}

/// How many blocks are to be broken before the order at `index`.
pub fn digsBefore(self: *const Orders, index: usize) usize {
    var n: usize = 0;
    for (self.buf[0..index]) |order| {
        if (order == .dig) n += 1;
    }
    return n;
}

/// The block an order is to place at `cell`, if one is.
pub fn placedAt(self: *const Orders, cell: [3]i32) ?ItemId {
    for (self.items()) |order| switch (order) {
        .place => |p| if (std.meta.eql(p.cell, cell)) return p.item,
        else => {},
    };
    return null;
}

/// The world with the blocks still to place in it, for pointing at them.
pub fn Overlay(comptime World: type) type {
    return struct {
        world: World,
        orders: *const Orders,

        pub fn getBlock(self: @This(), x: i32, y: i32, z: i32) ?BlockId {
            if (self.orders.placedAt(.{ x, y, z })) |item| return item.block();
            return self.world.getBlock(x, y, z);
        }
    };
}

const Outcome = enum { going, done, failed };

/// What the player does in the next physics step of `dt` seconds.
pub fn step(self: *Orders, world: anytype, game: *Game, dt: f64) !Step {
    var out: Step = .{};
    const pos = game.bodyConst().motion.position;
    if (self.last) |last| {
        const d = pos - last;
        if (@sqrt(@reduce(.Add, d * d)) > teleport_distance) {
            if (self.digging() and game.seat().break_held) out.command = .break_stop;
            self.clear(game);
            return out;
        }
    }
    self.last = if (self.len > 0) pos else null;
    if (self.len == 0) return out;
    if (self.pause > 0) {
        self.pause -= dt;
        return out;
    }

    const order = self.buf[0];
    self.current.since_press += dt;
    const outcome = switch (order) {
        .walk => |cell| if (try self.approach(
            world,
            game,
            walkGoal(world, game, cell),
            dt,
            &out,
        )) Outcome.going else if (self.current.went.?) Outcome.done else Outcome.failed,
        .dig => |cell| try self.dig(world, game, cell, dt, &out),
        .place => |p| try self.place(world, game, p, dt, &out),
        .take => |t| try self.take(world, game, t, dt, &out),
        .store => |s| try self.store(world, game, s, dt, &out),
        .rise => |cell| try self.rise(world, game, cell, dt, &out),
    };
    if (outcome == .going) return out;

    out.ended = .{
        .order = order,
        .done = outcome == .done,
        .short = outcome == .failed and self.current.went == false,
    };
    if (order == .dig and game.seat().break_held) out.command = .break_stop;
    std.mem.copyForwards(Order, self.buf[0 .. self.len - 1], self.buf[1..self.len]);
    self.len -= 1;
    self.current = .{};
    _ = game.registry.remove(Route, game.player);
    self.pause = if (order == .walk) 0 else pause_seconds;
    return out;
}

/// Goes on towards `goal`; false once there, or as close as it gets.
fn approach(
    self: *Orders,
    world: anytype,
    game: *Game,
    goal: pathfind.Goal,
    dt: f64,
    out: *Step,
) !bool {
    if (self.current.went != null) return false;
    const player = game.bodyConst();
    const registry = &game.registry;
    var route = registry.tryGet(Route, game.player) orelse
        try registry.emplace(Route, game.player, .init(player, goal));
    // the player started or stopped flying on the way
    if ((route.mode == .fly) != player.flying) route.* = .init(player, goal);
    var next = route.follow(world, player, dt);
    if (next == .search) {
        if (!self.may_search) return true;
        self.searched = true;
        try route.search(&game.finder, game.allocator, world, player, self.search_limit);
        next = route.follow(world, player, dt);
    }
    switch (next) {
        .go => |steer| {
            out.heading = steer.heading;
            out.jump = steer.jump;
            out.max_speed = steer.speed;
            return true;
        },
        // only the start of a way was found; on with it in the next step
        .search => return true,
        .arrived, .short => {
            self.current.went = next == .arrived;
            _ = registry.remove(Route, game.player);
            return false;
        },
    }
}

/// Where to go to walk to `cell`: on foot, the ground under it.
fn walkGoal(world: anytype, game: *const Game, cell: [3]i32) pathfind.Goal {
    const flying = game.bodyConst().flying;
    return .{ .stand = if (flying) cell else groundUnder(world, cell) };
}

/// Where to go to break or place the block `cell`.
fn reachGoal(cell: [3]i32, sight: bool) pathfind.Goal {
    return .{
        .reach = .{
            .cell = cell,
            // the player stops a little off the middle of a block
            .distance = Game.block_reach - reach_slack - 0.3,
            .sight = sight,
        },
    };
}

fn dig(
    self: *Orders,
    world: anytype,
    game: *Game,
    cell: [3]i32,
    dt: f64,
    out: *Step,
) !Outcome {
    if (world.getBlock(cell[0], cell[1], cell[2])) |id| if (!id.isTargetable()) return .done;
    const player = game.bodyConst();
    const held = game.seat().break_held;
    const survival = game.seat().mode == .survival;
    // once it's being dug, all of the reach will do
    const reach: f32 = Game.block_reach - @as(f32, if (held) 0 else reach_slack);
    // breaking takes time in survival, so what is only seen from a jump won't do
    const stays = !survival or player.on_ground or player.in_water or player.flying;
    const seen = if (stays) pathfind.visibleSpot(world, eyeAfter(player, dt), cell, reach) else null;
    const spot = seen orelse {
        if (held) {
            self.current.interruptions += 1;
            if (self.current.interruptions == max_interruptions) return .failed;
            // not to break what is on the way
            out.command = .break_stop;
        }
        var goal = reachGoal(cell, true);
        if (self.current.nearer) goal.reach.distance = near_reach;
        if (try self.approach(world, game, goal, dt, out)) return .going;
        // seen from the middle of the block they stopped in, but not from where in it they
        // are, past a door post say
        if (self.current.went != true or self.current.nearer or !player.on_ground) return .failed;
        self.current.nearer = true;
        self.current.went = null;
        return .going;
    };
    out.look = spot;
    if (survival) out.jump = player.in_water and player.motion.velocity[1] < -sinking_speed;

    // creative breaks on a press, survival while the button is held, standing still
    const press = if (survival)
        !held and isStill(player)
    else
        !held or self.current.since_press >= press_seconds;
    if (press) {
        out.command = .break_start;
        self.current.since_press = 0;
        // pushed away from here, the player needs another way
        _ = game.registry.remove(Route, game.player);
    }
    const progress = if (game.seat().mining) |m| std.meta.eql(m.block, cell) else false;
    self.current.idle = if (progress) 0 else self.current.idle + dt;
    return if (self.current.idle > patience) .failed else .going;
}

fn place(
    self: *Orders,
    world: anytype,
    game: *Game,
    p: Order.Place,
    dt: f64,
    out: *Step,
) !Outcome {
    const player = game.bodyConst();
    const block = p.item.block() orelse return .failed;
    if (world.getBlock(p.cell[0], p.cell[1], p.cell[2])) |id| if (id == block) return .done;
    const check = game.checkBuild(world, p.cell, p.item);
    switch (check) {
        .ok, .too_far, .in_player => {},
        .occupied, .no_item, .no_support => return .failed,
    }
    if (Game.cellDistance(player.eye(1), p.cell) > Game.block_reach - reach_slack and
        try self.approach(world, game, reachGoal(p.cell, false), dt, out)) return .going;
    if (check == .too_far) return .failed;
    out.look = pathfind.center(p.cell);
    if (check == .in_player) {
        self.current.stepping_out += dt;
        out.heading = wayOut(world, player, p.cell) orelse return .failed;
        return if (self.current.stepping_out > step_out_seconds) .failed else .going;
    }
    self.current.idle += dt;
    if (self.current.idle > patience) return .failed;
    if (self.current.since_press >= press_seconds) {
        out.command = .{ .build = .{ .cell = p.cell, .item = p.item } };
        self.current.since_press = 0;
    }
    return .going;
}

/// Goes to a chest and takes something out, done once there is more of it carried.
fn take(
    self: *Orders,
    world: anytype,
    game: *Game,
    t: Command.Take,
    dt: f64,
    out: *Step,
) !Outcome {
    const carried = game.seat().inventory.countOf(t.item);
    if (self.current.carried) |before| {
        if (carried > before) return .done;
        self.current.idle += dt;
        return if (self.current.idle > answer_seconds) .failed else .going;
    }
    if (!try self.reachChest(world, game, t.cell, dt, out)) {
        return if (self.current.went == null) .going else .failed;
    }
    out.command = .{ .take = t };
    self.current.carried = carried;
    return .going;
}

/// Goes to a chest and puts something in, done once there is less of it carried.
fn store(
    self: *Orders,
    world: anytype,
    game: *Game,
    s: Command.Store,
    dt: f64,
    out: *Step,
) !Outcome {
    const carried = game.seat().inventory.countOf(s.item);
    if (self.current.carried) |before| {
        if (carried < before) return .done;
        self.current.idle += dt;
        return if (self.current.idle > answer_seconds) .failed else .going;
    }
    if (carried == 0) return .done;
    if (!try self.reachChest(world, game, s.cell, dt, out)) {
        return if (self.current.went == null) .going else .failed;
    }
    out.command = .{ .store = s };
    self.current.carried = carried;
    return .going;
}

/// Goes to the chest at `cell`; true once it can be reached, and is looked at. False with
/// `current.went` set when there is no chest or no way.
fn reachChest(
    self: *Orders,
    world: anytype,
    game: *Game,
    cell: [3]i32,
    dt: f64,
    out: *Step,
) !bool {
    if (world.getBlock(cell[0], cell[1], cell[2])) |id| if (id != .chest) {
        self.current.went = false;
        return false;
    };
    const eye = game.bodyConst().eye(1);
    if (pathfind.visibleSpot(world, eye, cell, Game.block_reach - reach_slack) == null) {
        _ = try self.approach(world, game, reachGoal(cell, true), dt, out);
        return false;
    }
    out.look = pathfind.center(cell);
    return true;
}

/// Stands in the middle of `cell`, jumps, and puts a scaffold under the feet.
fn rise(
    self: *Orders,
    world: anytype,
    game: *Game,
    cell: [3]i32,
    dt: f64,
    out: *Step,
) !Outcome {
    const player = game.bodyConst();
    const pos = player.motion.position;
    const feet = pathfind.cellAt(pos + Pos{ 0, 1e-3, 0 });
    const over = feet[0] == cell[0] and feet[2] == cell[2] and
        (feet[1] == cell[1] or feet[1] == cell[1] + 1);
    if (world.getBlock(cell[0], cell[1], cell[2]) == .scaffold) {
        if (over and player.on_ground) return .done;
        self.current.idle += dt;
        return if (self.current.idle > patience) .failed else .going;
    }
    if (!over) {
        if (try self.approach(world, game, .{ .stand = cell }, dt, out)) return .going;
        return .failed;
    }
    self.current.idle += dt;
    if (self.current.idle > patience) return .failed;
    out.look = pathfind.center(cell);
    if (player.on_ground) {
        // clear of the blocks around it, so that those can be placed from up there
        const way = pathfind.center(cell) - (pos + player.motion.velocity * @as(Pos, @splat(0.05)));
        const level: math.Vec3 = .{ @floatCast(way[0]), 0, @floatCast(way[2]) };
        if (math.length(level) > middle_distance) {
            out.heading = math.normalize(level);
        } else out.jump = isStill(player);
        return .going;
    }
    const high = pos[1] >= @as(f64, @floatFromInt(cell[1])) + 1;
    if (high and self.current.since_press >= press_seconds) {
        out.command = .{ .build = .{ .cell = cell, .item = .scaffold } };
        self.current.since_press = 0;
    }
    return .going;
}

fn isStill(player: *const Player) bool {
    const v = player.motion.velocity;
    return v[0] * v[0] + v[2] * v[2] < still_speed * still_speed;
}

/// Where the eye will be once a step of `dt` has moved it, for looking from there.
pub fn eyeAfter(player: *const Player, dt: f64) Pos {
    return player.eye(1) + player.motion.velocity * @as(Pos, @splat(dt));
}

/// The way that gets the player out of `cell` soonest, with room to stand there.
fn wayOut(world: anytype, player: *const Player, cell: [3]i32) ?math.Vec3 {
    const pos = player.motion.position;
    const from = pos - pathfind.center(cell);
    const feet: i32 = @intFromFloat(@floor(pos[1] + 1e-3));
    var best: ?math.Vec3 = null;
    var best_score: f64 = -std.math.inf(f64);
    for ([_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |way| {
        const x = cell[0] + way[0];
        const z = cell[2] + way[1];
        if (world.isSolid(x, feet, z) or world.isSolid(x, feet + 1, z)) continue;
        const dx: f64 = @floatFromInt(way[0]);
        const dz: f64 = @floatFromInt(way[1]);
        const score = from[0] * dx + from[2] * dz;
        if (score > best_score) {
            best_score = score;
            best = .{ @floatCast(dx), 0, @floatCast(dz) };
        }
    }
    return best;
}

const testing = std.testing;
const TestWorld = Game.TestWorld;
const Orbit = @import("../camera/Orbit.zig");
const TickInput = @import("input.zig").TickInput;
const test_dt = 1.0 / 60.0;

/// Plays the orders the way App does, until they are over or `seconds` pass; returns how
/// many were done.
pub fn playOrders(orders: *Orders, world: *TestWorld, game: *Game, seconds: f64) !usize {
    var done: usize = 0;
    var look: Orbit.Angles = .{ .yaw = 0, .pitch = 0 };
    var t: f64 = 0;
    while (t < seconds and orders.len > 0) : (t += test_dt) {
        if (try playStep(orders, world, game, &look)) |ended| done += @intFromBool(ended.done);
    }
    return done;
}

/// `playOrders` until one ends; null when none did.
pub fn playOne(orders: *Orders, world: *TestWorld, game: *Game, seconds: f64) !?Step.Ended {
    var look: Orbit.Angles = .{ .yaw = 0, .pitch = 0 };
    var t: f64 = 0;
    while (t < seconds and orders.len > 0) : (t += test_dt) {
        if (try playStep(orders, world, game, &look)) |ended| return ended;
    }
    return null;
}

/// Tests that play the steps again have `playStep` put them here.
pub var recorded: ?*std.ArrayList(TickInput) = null;

/// One step of `playOrders`, with the player's `look` kept from one to the next; returns
/// the order that ended.
fn playStep(orders: *Orders, world: *TestWorld, game: *Game, look: *Orbit.Angles) !?Step.Ended {
    const next = try orders.step(world, game, test_dt);
    if (next.look) |point| look.* = Orbit.angles(eyeAfter(game.bodyConst(), test_dt), point);
    var tick: TickInput = .{ .yaw = look.yaw, .pitch = look.pitch };
    tick.move.jump = next.jump;
    tick.move.fly_speed = @min(tick.move.fly_speed, next.max_speed);
    Orbit.apply(&tick.move, next.heading, look.*, game.bodyConst().flying);
    if (next.command) |command| _ = tick.add(command);
    if (recorded) |steps| try steps.append(testing.allocator, tick);
    _ = try game.tick(world, tick, 1, test_dt);
    return next.ended;
}

fn testGame(world: *TestWorld, mode: Game.Mode) !Game {
    _ = world;
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    game.setPeaceful(true);
    game.setMode(mode);
    game.seat().inventory = .{};
    return game;
}

test "orders are done in turn" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .survival);
    defer game.deinit();
    game.seat().inventory.slots[20] = .of(.planks, 2);
    try world.setBlock(8, 0, 0, .dirt);

    var orders: Orders = .{};
    try testing.expect(orders.add(.{ .dig = .{ 8, 0, 0 } }));
    // the same block again is left out
    try testing.expect(!orders.add(.{ .dig = .{ 8, 0, 0 } }));
    try testing.expect(orders.add(.{ .place = .{ .cell = .{ 8, 0, 8 }, .item = .planks } }));
    try testing.expect(orders.add(.{ .walk = .{ -4, 0, 0 } }));
    try testing.expectEqual(ItemId.planks, orders.placedAt(.{ 8, 0, 8 }).?);

    try testing.expectEqual(3, try playOrders(&orders, &world, &game, 30));
    try testing.expectEqual(.air, world.getBlock(8, 0, 0).?);
    try testing.expectEqual(.planks, world.getBlock(8, 0, 8).?);
    // out of the backpack
    try testing.expectEqual(1, game.seat().inventory.slots[20].count);
    try testing.expectApproxEqAbs(-3.5, game.body().motion.position[0], 0.5);
    try testing.expect(!game.seat().break_held);
}

test "the blocks to break move up as the ones before them are done" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .creative);
    defer game.deinit();
    for ([_]i32{ 2, 3, 4 }) |x| try world.setBlock(x, 0, 0, .dirt);

    var orders: Orders = .{};
    try testing.expect(orders.add(.{ .dig = .{ 2, 0, 0 } }));
    try testing.expect(orders.add(.{ .walk = .{ 0, 0, 0 } }));
    try testing.expect(orders.add(.{ .dig = .{ 3, 0, 0 } }));
    try testing.expect(orders.add(.{ .dig = .{ 4, 0, 0 } }));
    // walks don't count
    try testing.expectEqual(1, orders.digsBefore(2));
    try testing.expectEqual(2, orders.digsBefore(3));
    try testing.expect(orders.digs(.{ 2, 0, 0 }));

    _ = try playOrders(&orders, &world, &game, 0.1);
    try testing.expect(!orders.digs(.{ 2, 0, 0 }));
    const last = orders.items().len - 1;
    try testing.expectEqual([3]i32{ 4, 0, 0 }, orders.items()[last].dig);
    try testing.expectEqual(1, orders.digsBefore(last));
}

test "creative breaks what it's told to" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .creative);
    defer game.deinit();
    var orders: Orders = .{};
    for (0..3) |i| {
        const cell = [3]i32{ @intCast(i + 3), 0, 0 };
        try world.setBlock(cell[0], cell[1], cell[2], .stone);
        try testing.expect(orders.add(.{ .dig = cell }));
    }
    try testing.expectEqual(3, try playOrders(&orders, &world, &game, 10));
    for (3..6) |x| try testing.expectEqual(.air, world.getBlock(@intCast(x), 0, 0).?);
}

test "what can't be done is skipped" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .survival);
    defer game.deinit();
    game.seat().inventory.slots[0] = .of(.planks, 1);
    var orders: Orders = .{};
    // in the air, not carried, too high, and then one that works
    _ = orders.add(.{ .place = .{ .cell = .{ 3, 2, 0 }, .item = .planks } });
    _ = orders.add(.{ .place = .{ .cell = .{ 4, 0, 0 }, .item = .glass } });
    try world.setBlock(3, 20, 3, .dirt);
    _ = orders.add(.{ .dig = .{ 3, 20, 3 } });
    _ = orders.add(.{ .place = .{ .cell = .{ 3, 0, 0 }, .item = .planks } });
    try testing.expectEqual(1, try playOrders(&orders, &world, &game, 30));
    try testing.expectEqual(0, orders.len);
    try testing.expectEqual(.planks, world.getBlock(3, 0, 0).?);
    try testing.expectEqual(.dirt, world.getBlock(3, 20, 3).?);
}

test "a walk to where there is no way ends as close as it gets" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .survival);
    defer game.deinit();
    for (0..3) |y| for (0..3) |x| for (0..3) |z| {
        try world.setBlock(@intCast(x + 5), @intCast(y), @intCast(z), .stone);
    };
    var orders: Orders = .{};
    _ = orders.add(.{ .walk = .{ 6, 3, 1 } });
    try testing.expectEqual(0, try playOrders(&orders, &world, &game, 30));
    try testing.expectEqual(0, orders.len);
    try testing.expect(!game.registry.has(Route, game.player));
    try testing.expect(game.bodyConst().motion.position[0] > 3);
}

test "the player goes around a wall to break a block behind it" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .survival);
    defer game.deinit();
    for (0..3) |y| for (0..13) |z| {
        try world.setBlock(3, @intCast(y), @as(i32, @intCast(z)) - 6, .stone);
    };
    try world.setBlock(5, 0, 0, .dirt);
    var orders: Orders = .{};
    _ = orders.add(.{ .dig = .{ 5, 0, 0 } });
    try testing.expectEqual(1, try playOrders(&orders, &world, &game, 20));
    try testing.expectEqual(.air, world.getBlock(5, 0, 0).?);
    try testing.expectEqual(.stone, world.getBlock(3, 1, 0).?);
}

test "flying, the player hovers where they are told to, and reaches blocks up high" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .creative);
    defer game.deinit();
    game.body().setFlying(true);
    try world.setBlock(12, 20, 3, .dirt);
    var orders: Orders = .{};
    _ = orders.add(.{ .walk = .{ -6, 9, 4 } });
    try testing.expectEqual(1, try playOrders(&orders, &world, &game, 10));
    const pos = game.bodyConst().motion.position;
    try testing.expectApproxEqAbs(-5.5, pos[0], 0.2);
    try testing.expectApproxEqAbs(9, pos[1], 0.2);
    try testing.expectApproxEqAbs(4.5, pos[2], 0.2);

    _ = orders.add(.{ .dig = .{ 12, 20, 3 } });
    try testing.expectEqual(1, try playOrders(&orders, &world, &game, 10));
    try testing.expectEqual(.air, world.getBlock(12, 20, 3).?);
    try testing.expect(game.bodyConst().flying);
}

test "the player steps out of the way of a block" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .survival);
    defer game.deinit();
    game.seat().inventory.slots[0] = .of(.planks, 1);
    var orders: Orders = .{};
    _ = orders.add(.{ .place = .{ .cell = .{ 0, 0, 0 }, .item = .planks } });
    try testing.expectEqual(1, try playOrders(&orders, &world, &game, 5));
    try testing.expectEqual(.planks, world.getBlock(0, 0, 0).?);
}

test "a teleport forgets the orders" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .survival);
    defer game.deinit();
    var orders: Orders = .{};
    _ = orders.add(.{ .walk = .{ 9, 0, 0 } });
    _ = try orders.step(&world, &game, test_dt);
    game.body().motion.position[0] += 20;
    _ = try orders.step(&world, &game, test_dt);
    try testing.expectEqual(0, orders.len);
}

test "a block first seen from a jump is broken from where the player lands" {
    // from different places, so that the jump up the step goes differently
    for (0..8) |i| {
        var world: TestWorld = .{};
        defer world.deinit();
        var game = try testGame(&world, .survival);
        defer game.deinit();
        game.body().motion = .init(.{ -1.5 + 0.35 * @as(f64, @floatFromInt(i)), 0, 0.5 }, .{ 0, 0, 0 });
        // a step, then a floor two blocks up with the block sunk into it
        for (0..17) |side| {
            const z = @as(i32, @intCast(side)) - 8;
            for (2..9) |x| try world.setBlock(@intCast(x), 0, z, .stone);
            for (3..9) |x| try world.setBlock(@intCast(x), 1, z, .stone);
        }
        const cell = [3]i32{ 5, 1, 0 };
        try world.setBlock(cell[0], cell[1], cell[2], .log);

        var orders: Orders = .{};
        _ = orders.add(.{ .dig = cell });
        var look: Orbit.Angles = .{ .yaw = 0, .pitch = 0 };
        var done = false;
        var steps: usize = 0;
        while (orders.len > 0 and steps < 60 * 15) : (steps += 1) {
            if (try playStep(&orders, &world, &game, &look)) |ended| done = ended.done;
            if (game.seat().mining) |m| {
                try testing.expectEqual(cell, m.block);
                try testing.expect(game.bodyConst().on_ground);
            }
        }
        try testing.expect(done);
        try testing.expectEqual(.air, world.getBlock(cell[0], cell[1], cell[2]).?);
    }
}

/// Plays the orders, and throws the player away from the block each time they are a bit
/// into breaking it, `times` at most; returns how often.
fn playKnocked(orders: *Orders, world: *TestWorld, game: *Game, times: usize, done: *bool) !usize {
    var look: Orbit.Angles = .{ .yaw = 0, .pitch = 0 };
    var knocks: usize = 0;
    var steps: usize = 0;
    while (orders.len > 0 and steps < 60 * 40) : (steps += 1) {
        if (try playStep(orders, world, game, &look)) |ended| done.* = ended.done;
        const m = game.seat().mining orelse continue;
        if (m.progress < 0.3 or knocks == times or !game.bodyConst().on_ground) continue;
        game.body().motion.velocity = .{ -8, 6, 0 };
        knocks += 1;
    }
    return knocks;
}

test "knocked away from a block, the player comes back to it, but not forever" {
    for ([_]usize{ 1, 100 }) |times| {
        var world: TestWorld = .{};
        defer world.deinit();
        var game = try testGame(&world, .survival);
        defer game.deinit();
        try world.setBlock(6, 0, 0, .log);
        var orders: Orders = .{};
        _ = orders.add(.{ .dig = .{ 6, 0, 0 } });
        var done = false;
        const knocks = try playKnocked(&orders, &world, &game, times, &done);
        try testing.expectEqual(0, orders.len);
        try testing.expect(!game.seat().break_held);
        try testing.expectEqual(times == 1, done);
        try testing.expectEqual(@min(times, max_interruptions), knocks);
    }
}

test "the player keeps their depth in water while breaking a block" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .survival);
    defer game.deinit();
    for (0..10) |x| for (0..9) |z| for (1..13) |down| {
        const at_z = @as(i32, @intCast(z)) - 4;
        try world.setBlock(@as(i32, @intCast(x)) + 1, -@as(i32, @intCast(down)), at_z, .water);
    };
    // in the far wall, too deep to reach from the surface
    try world.setBlock(11, -7, 0, .log);
    var orders: Orders = .{};
    _ = orders.add(.{ .dig = .{ 11, -7, 0 } });
    try testing.expectEqual(1, try playOrders(&orders, &world, &game, 20));
    try testing.expectEqual(.air, world.getBlock(11, -7, 0).?);
    try testing.expect(game.bodyConst().motion.position[1] > -10);
}

test "a block seen only from a jump is skipped" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try testGame(&world, .survival);
    defer game.deinit();
    // too high for the player on the ground, which is all there is to stand on
    try world.setBlock(4, 7, 0, .log);
    try world.setBlock(3, 0, 3, .dirt);
    var orders: Orders = .{};
    _ = orders.add(.{ .dig = .{ 4, 7, 0 } });
    _ = orders.add(.{ .dig = .{ 3, 0, 3 } });
    try testing.expectEqual(1, try playOrders(&orders, &world, &game, 20));
    try testing.expectEqual(0, orders.len);
    try testing.expectEqual(.log, world.getBlock(4, 7, 0).?);
    try testing.expectEqual(.air, world.getBlock(3, 0, 3).?);
}
