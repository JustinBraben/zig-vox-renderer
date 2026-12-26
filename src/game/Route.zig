//! The way an entity is going: a component next to its `Body` (entities.zig), for the
//! player doing what they were told (Orders.zig) and for shades (Mobs.zig). It holds
//! the blocks to go through, as `pathfind` found them, and `follow` turns them into a
//! direction for each physics step. It moves nothing itself: that's up to the body's
//! own input, so replays and the network see it move like any other.
//!
//! `follow` says when it's time to `search`, so that whoever steps it can decide when
//! that happens. It searches again at the end of a way that was cut short, when the way
//! gets blocked and when the body is stuck.

const std = @import("std");
const math = @import("../math.zig");
const pathfind = @import("pathfind.zig");
const Player = @import("../Player.zig");
const Cell = pathfind.Cell;
const Pos = @Vector(3, f64);

const Route = @This();

/// the longest piece of a way kept, in blocks; it searches again at the end of it
pub const capacity = 128;

/// this close (blocks, level) a walker is at a block: at one passed through, and at one
/// where it stops, falls or jumps
const pass_distance = 0.35;
const stop_distance = 0.2;
/// the same for a flyer
const fly_distance = 0.1;
/// getting no closer for this long, in seconds, is being stuck
const stuck_seconds = 1.0;
/// how often it searches again for being stuck or blocked before giving up
const max_retries = 8;
/// a search cut short has to bring it this much closer (blocks) to be worth another
const worthwhile = 1.0;
/// how far ahead of a walker, in seconds, it is taken to be when steering, by how fast
/// it can stop (`Player`'s accelerations)
const ground_lead = 0.05;
const water_lead = 0.1;
const air_lead = 0.2;
/// a flyer slows down by its distance (1/s), from `max_speed` down to `min_speed`
const slowing = 6.0;
const min_speed = 2.0;
pub const max_speed = 60.0;

mode: pathfind.Mode,
goal: pathfind.Goal,
/// the way, from where it was found on
cells: [capacity]Cell = undefined,
len: u16 = 0,
/// the one it's going to
next: u16 = 0,
/// how the way ends
end: enum {
    /// it has to be found first
    unknown,
    /// at the goal
    goal,
    /// as close as it gets
    short,
    /// with another search
    search,
} = .unknown,
/// a flyer going straight through whatever is there, since there is no way around
straight: bool = false,
retries: u8 = 0,
/// how close to the goal the last search that was cut short came
came: f32 = std.math.inf(f32),
/// how close to the next block it has been, and how long ago
closest: f64 = std.math.inf(f64),
since_closer: f64 = 0,

pub const Steer = struct {
    /// the way to go, 1 long, or zero to stay; level for a walker
    heading: math.Vec3 = .{ 0, 0, 0 },
    jump: bool = false,
    /// the fastest a flyer may go without passing where it's going
    speed: f32 = max_speed,
};

pub const Step = union(enum) {
    go: Steer,
    /// call `search`, now or later
    search,
    arrived,
    /// as close as it gets, or gave up
    short,
};

/// A way for `body` to `goal`, not searched for yet.
pub fn init(body: *const Player, goal: pathfind.Goal) Route {
    return .{ .mode = if (body.flying) .fly else .walk, .goal = goal };
}

/// The blocks still to go to.
pub fn ahead(self: *const Route) []const Cell {
    return self.cells[self.next..self.len];
}

/// Finds the way from where `body` is, looking at no more than `limit` blocks.
pub fn search(
    self: *Route,
    finder: *pathfind.Finder,
    allocator: std.mem.Allocator,
    world: anytype,
    body: *const Player,
    limit: usize,
) !void {
    const start = switch (self.mode) {
        .walk => standingIn(world, body),
        .fly => pathfind.cellAt(body.motion.position + Pos{ 0, 1e-3, 0 }),
    };
    const end = try finder.find(allocator, world, self.mode, start, self.goal, limit);
    const way = finder.way.items;
    self.len = @intCast(@min(way.len, capacity));
    @memcpy(self.cells[0..self.len], way[0..self.len]);
    self.end = switch (end) {
        .found => .goal,
        .none => .short,
        .unfinished => blk: {
            const came = self.goal.distance(way[way.len - 1]);
            if (came > self.came - worthwhile) break :blk .short;
            self.came = came;
            break :blk .search;
        },
    };
    // a flyer isn't stopped by blocks
    self.straight = self.end == .short and self.mode == .fly;
    if (self.straight) {
        self.cells[0..2].* = .{ start, self.goal.target() };
        self.len = 2;
        self.end = .goal;
    }
    if (way.len > self.len and !self.straight) self.end = .search;
    // from inside the block it starts in, except to its middle when it is the goal
    self.next = if (self.len == 1 and self.end == .goal and self.goal == .stand) 0 else 1;
    self.startLeg();
}

fn startLeg(self: *Route) void {
    self.closest = std.math.inf(f64);
    self.since_closer = 0;
}

/// Searches again, or gives up after too many times.
fn retry(self: *Route) Step {
    self.end = .unknown;
    if (self.retries == max_retries) {
        self.end = .short;
        self.next = self.len;
        return .short;
    }
    self.retries += 1;
    self.came = std.math.inf(f32);
    return .search;
}

/// How `body` is to move in the next physics step of `dt` seconds.
pub fn follow(self: *Route, world: anytype, body: *const Player, dt: f64) Step {
    if (self.end == .unknown) {
        // a way on foot starts on the ground
        const falling = self.mode == .walk and !body.on_ground and !body.in_water;
        return if (falling) .{ .go = .{} } else .search;
    }
    const pos = body.motion.position;
    while (self.next < self.len and self.at(body, self.next)) {
        self.next += 1;
        self.startLeg();
    }
    if (self.next >= self.len) switch (self.end) {
        .unknown => unreachable,
        .goal => return .arrived,
        .short => return .short,
        .search => {
            self.end = .unknown;
            return .search;
        },
    };
    if (self.blocked(world)) return self.retry();

    const to = pathfind.spot(self.mode, self.cells[self.next]);
    const distance = pathfind.length(to - pos);
    if (distance < self.closest - 0.05) {
        self.closest = distance;
        self.since_closer = 0;
    } else {
        self.since_closer += dt;
        if (self.since_closer >= stuck_seconds) return self.retry();
    }
    return .{ .go = switch (self.mode) {
        .walk => walkTo(body, to),
        .fly => self.flyTo(to - pos, dt),
    } };
}

/// Whether `body` is at the block at `i` of the way.
fn at(self: *const Route, body: *const Player, i: usize) bool {
    const pos = body.motion.position;
    const cell = self.cells[i];
    const off = pathfind.spot(self.mode, cell) - pos;
    if (self.mode == .fly) return pathfind.length(off) < fly_distance;
    if (body.in_water) {
        if (off[1] > 0.2 or off[1] <= -1) return false;
    } else if (!body.on_ground or feetIn(pos[1]) != cell[1]) return false;
    const passing = i + 1 < self.len and self.cells[i + 1][1] == cell[1];
    const near: f64 = if (passing) pass_distance else stop_distance;
    return off[0] * off[0] + off[2] * off[2] < near * near;
}

/// Whether the next piece of the way has been built over or dug away.
fn blocked(self: *const Route, world: anytype) bool {
    if (self.straight) return false;
    const to = self.cells[self.next];
    if (self.mode == .walk) return !pathfind.standable(world, to);
    if (self.next == 0 or !pathfind.hasRoom(world, self.cells[self.next - 1])) {
        return !pathfind.hasRoom(world, to);
    }
    const from = pathfind.spot(.fly, self.cells[self.next - 1]);
    return !pathfind.clear(world, from, pathfind.spot(.fly, to));
}

fn walkTo(body: *const Player, to: Pos) Steer {
    const pos = body.motion.position;
    const lead: f64 = if (body.in_water)
        water_lead
    else if (body.on_ground)
        ground_lead
    else
        air_lead;
    const off = to - pos;
    const soon = off - body.motion.velocity * @as(Pos, @splat(lead));
    var steer: Steer = .{};
    // about to be there: let go, though in the air only pushing back stops it
    const passing = soon[0] * off[0] + soon[2] * off[2] < 0;
    const left = @sqrt(soon[0] * soon[0] + soon[2] * soon[2]);
    if (left > 0.02 and !(passing and body.on_ground)) {
        steer.heading = .{ @floatCast(soon[0] / left), 0, @floatCast(soon[2] / left) };
    }
    steer.jump = if (body.in_water)
        // keeps to the surface, unless the way leads down
        off[1] > 0.01 or (!body.on_ground and off[1] > -0.3)
    else
        body.on_ground and off[1] > 0.5;
    return steer;
}

fn flyTo(self: *const Route, off: Pos, dt: f64) Steer {
    const distance = pathfind.length(off);
    var speed = distance / dt;
    if (self.next + 1 == self.len) speed = @min(speed, @max(distance * slowing, min_speed));
    return .{
        .heading = @floatCast(off / @as(Pos, @splat(distance))),
        .speed = @floatCast(@min(speed, max_speed)),
    };
}

/// The layer that feet at `y` are in; just under a block's top counts as on it.
fn feetIn(y: f64) i32 {
    return @intFromFloat(@floor(y + 1e-3));
}

/// The block that a walker stands in. Its middle may be over an edge, with only a side
/// of it on the ground, or it may bob a little out of the water.
fn standingIn(world: anytype, body: *const Player) Cell {
    const pos = body.motion.position + Pos{ 0, 1e-3, 0 };
    const middle = pathfind.cellAt(pos);
    if (pathfind.standable(world, middle)) return middle;
    const under = pathfind.above(middle, -1);
    if (body.in_water and pathfind.standable(world, under)) return under;
    var best = middle;
    var best_distance = std.math.inf(f64);
    for ([_]f64{ -1, 0, 1 }) |x| for ([_]f64{ -1, 0, 1 }) |z| {
        const side: Pos = .{ x * Player.half_width, 0, z * Player.half_width };
        const cell = pathfind.cellAt(pos + side);
        const off = pathfind.spot(.walk, cell) - pos;
        const distance = pathfind.length(off);
        if (distance >= best_distance or !pathfind.standable(world, cell)) continue;
        best = cell;
        best_distance = distance;
    };
    return best;
}

const testing = std.testing;
const TestWorld = @import("Game.zig").TestWorld;
const BlockId = @import("../world.zig").BlockId;
const test_dt = 1.0 / 60.0;

/// Ground whose height depends on x: `heights` from x = 0 on, 0 before it and the last
/// one after.
const Steps = struct {
    heights: []const i32,

    pub fn getBlock(self: Steps, x: i32, y: i32, _: i32) ?BlockId {
        const height = if (x < 0) 0 else blk: {
            const i: usize = @intCast(x);
            break :blk self.heights[@min(i, self.heights.len - 1)];
        };
        return if (y < height) .stone else .air;
    }

    pub fn isSolid(self: Steps, x: i32, y: i32, z: i32) bool {
        return self.getBlock(x, y, z).?.isSolid();
    }

    pub fn solidWidth(self: Steps, x: i32, y: i32, z: i32) f32 {
        return self.getBlock(x, y, z).?.solidWidth();
    }

    pub fn isWater(_: Steps, _: i32, _: i32, _: i32) bool {
        return false;
    }
};

/// Walks or flies until it's over, at most `seconds`, then comes to a stop; returns
/// whether it arrived.
fn travel(world: anytype, body: *Player, goal: Cell, seconds: f64) !bool {
    var finder: pathfind.Finder = .{};
    defer finder.deinit(testing.allocator);
    var route: Route = .init(body, .{ .stand = goal });
    var t: f64 = 0;
    while (t < seconds) : (t += test_dt) {
        const steer = switch (route.follow(world, body, test_dt)) {
            .go => |steer| steer,
            .search => {
                try route.search(&finder, testing.allocator, world, body, 1024);
                continue;
            },
            .arrived, .short => |_, how| {
                for (0..60) |_| body.step(world, .{}, 0, 0, test_dt);
                return how == .arrived;
            },
        };
        push(world, body, steer);
    }
    return error.TookTooLong;
}

/// One step of `body` as `steer` says.
fn push(world: anytype, body: *Player, steer: Steer) void {
    // looking north: forward is -z, right is +x
    body.step(world, .{
        .forward = -steer.heading[2],
        .right = steer.heading[0],
        .up = steer.heading[1],
        .jump = steer.jump,
        .fly_speed = @min(24, steer.speed),
    }, 0, 0, test_dt);
}

fn standing() Player {
    var body: Player = .init(.{ -3.5, 0, 0.5 });
    body.on_ground = true;
    return body;
}

fn expectIn(cell: Cell, body: *const Player) !void {
    const pos = body.motion.position;
    try testing.expectApproxEqAbs(@as(f64, @floatFromInt(cell[0])) + 0.5, pos[0], 0.5);
    try testing.expectApproxEqAbs(@as(f64, @floatFromInt(cell[1])), pos[1], 0.2);
    try testing.expectApproxEqAbs(@as(f64, @floatFromInt(cell[2])) + 0.5, pos[2], 0.5);
}

test "walks to the block and stops there" {
    var body = standing();
    try testing.expect(try travel(Steps{ .heights = &.{0} }, &body, .{ 4, 0, 6 }, 5));
    try expectIn(.{ 4, 0, 6 }, &body);
}

test "climbs steps of one block, and comes down again" {
    const world: Steps = .{ .heights = &.{ 1, 1, 2, 3, 4 } };
    var body = standing();
    try testing.expect(try travel(world, &body, .{ 6, 4, 0 }, 10));
    try expectIn(.{ 6, 4, 0 }, &body);
    try testing.expect(try travel(world, &body, .{ -3, 0, 2 }, 10));
    try expectIn(.{ -3, 0, 2 }, &body);
}

test "goes as far as a wall" {
    var body = standing();
    try testing.expect(!try travel(Steps{ .heights = &.{2} }, &body, .{ 5, 2, 0 }, 20));
    try testing.expect(body.motion.position[0] > -1);
}

test "walks off a drop of 3 blocks, but stops before one of 4" {
    var body = standing();
    try testing.expect(try travel(Steps{ .heights = &.{-3} }, &body, .{ 4, -3, 0 }, 5));
    try expectIn(.{ 4, -3, 0 }, &body);

    body = standing();
    try testing.expect(!try travel(Steps{ .heights = &.{-4} }, &body, .{ 4, -4, 0 }, 20));
    try testing.expectApproxEqAbs(0, body.motion.position[1], 1e-6);
}

test "drops onto narrow ledges without going over their edge" {
    const world: Steps = .{ .heights = &.{ -3, -6, -9, -20 } };
    var body = standing();
    try testing.expect(try travel(world, &body, .{ 2, -9, 0 }, 10));
    try expectIn(.{ 2, -9, 0 }, &body);
}

fn wall(world: *TestWorld, x: i32, half: i32, height: i32) !void {
    var z = -half;
    while (z <= half) : (z += 1) {
        var y: i32 = 0;
        while (y < height) : (y += 1) try world.setBlock(x, y, z, .stone);
    }
}

test "walks around a wall" {
    var world: TestWorld = .{};
    defer world.deinit();
    try wall(&world, 0, 6, 3);
    var body = standing();
    try testing.expect(try travel(&world, &body, .{ 4, 0, 0 }, 10));
    try expectIn(.{ 4, 0, 0 }, &body);
}

test "goes to a far place in more than one search" {
    var body = standing();
    try testing.expect(try travel(Steps{ .heights = &.{0} }, &body, .{ 200, 0, 40 }, 60));
    try expectIn(.{ 200, 0, 40 }, &body);
}

test "swims across water and climbs out" {
    var world: TestWorld = .{};
    defer world.deinit();
    for (0..6) |x| for (0..41) |z| for (1..4) |down| {
        const at_z = @as(i32, @intCast(z)) - 20;
        try world.setBlock(@intCast(x), -@as(i32, @intCast(down)), at_z, .water);
    };
    var body = standing();
    try testing.expect(try travel(&world, &body, .{ 8, 0, 0 }, 20));
    try expectIn(.{ 8, 0, 0 }, &body);
}

test "finds another way when the one it's going gets blocked" {
    var world: TestWorld = .{};
    defer world.deinit();
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    var body = standing();
    var route: Route = .init(&body, .{ .stand = .{ 6, 0, 0 } });
    for (0..60 * 10) |i| {
        if (i == 30) try wall(&world, 3, 4, 2);
        switch (route.follow(&world, &body, test_dt)) {
            .go => |steer| push(&world, &body, steer),
            .search => try route.search(&finder, testing.allocator, &world, &body, 1024),
            .arrived => break,
            .short => return error.GaveUp,
        }
    } else return error.TookTooLong;
    try testing.expect(route.retries > 0);
    try expectIn(.{ 6, 0, 0 }, &body);
}

const Finder = pathfind.Finder;

test "flies over a wall and hovers at the block" {
    var world: TestWorld = .{};
    defer world.deinit();
    try wall(&world, 0, 12, 6);
    var body = standing();
    body.setFlying(true);
    try testing.expect(try travel(&world, &body, .{ 5, 2, 0 }, 10));
    try expectIn(.{ 5, 2, 0 }, &body);
    try testing.expect(body.flying);
}

test "flies straight out of a sealed room" {
    var world: TestWorld = .{};
    defer world.deinit();
    for (0..5) |x| for (0..5) |y| for (0..5) |z| {
        const inside = x > 0 and x < 4 and y > 0 and y < 4 and z > 0 and z < 4;
        if (!inside) try world.setBlock(@intCast(x), @intCast(y), @intCast(z), .stone);
    };
    var body: Player = .init(.{ 2.5, 1, 2.5 });
    body.setFlying(true);
    try testing.expect(try travel(&world, &body, .{ 12, 2, 2 }, 10));
    try expectIn(.{ 12, 2, 2 }, &body);
}

test "a walker finds the way out from between two stalks" {
    var world: TestWorld = .{};
    defer world.deinit();
    // a row of them along x, and one more behind the player
    for (0..6) |i| for (0..4) |y| {
        try world.setBlock(@intCast(i), @intCast(y), 0, .bamboo);
    };
    for ([_]Pos{ .{ 3, 0, 0.5 }, .{ 3, 0, 0.9 }, .{ 3.2, 0, 1.05 } }) |from| {
        for ([_]Cell{ .{ 3, 0, 5 }, .{ 3, 0, -5 } }) |goal| {
            var body: Player = .init(from);
            try testing.expect(try travel(&world, &body, goal, 20));
        }
    }
}
