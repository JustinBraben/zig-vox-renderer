//! Walking to a place clicked in the third-person camera: straight at it, jumping up
//! steps of one block. It finds no way around what's in between; it gives up when it
//! gets no closer, and stops before a deep drop.
//!
//! It only makes the player's input for each physics step (App turns the direction into
//! a `Player.Input`), so replays and the network see a player walking like any other.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Player = @import("../Player.zig");
const Pos = @Vector(3, f64);

const WalkTo = @This();

/// this close (blocks, level), the player is there
const arrive_distance = 0.25;
/// getting no closer for this long, in seconds, is being stuck
const stuck_seconds = 1.0;
/// going further than this in one step is a teleport or a respawn
const teleport_distance = 3.0;
/// the deepest drop walked off, in blocks: a deeper one hurts
const max_drop = 3;
/// how far ahead of the player's box a step is jumped
const jump_ahead = 0.35;
/// how fast a walking player stops (`Player`'s acceleration on the ground), 1/s
const stopping_rate = 20.0;

/// the block the player's feet are to be in
cell: [3]i32,
/// where the player was on the last step
last: Pos,
/// the closest they have been, and how long ago
closest: f64 = std.math.inf(f64),
since_closer: f64 = 0,

pub const Step = struct {
    /// the way to go: level, 1 long
    heading: Vec3,
    jump: bool,
};

/// To the ground under the block `cell` (or `cell` itself, on the ground).
pub fn init(world: anytype, player: *const Player, cell: [3]i32) WalkTo {
    return .{ .cell = groundUnder(world, cell), .last = player.motion.position };
}

/// The lowest free block under `cell`, or `cell` itself on the ground (or with no ground
/// in reach): when the side of a wall, or a branch, was clicked.
pub fn groundUnder(world: anytype, cell: [3]i32) [3]i32 {
    var to = cell;
    for (0..64) |_| {
        if (world.isSolid(to[0], to[1] - 1, to[2])) return to;
        to[1] -= 1;
    }
    return cell;
}

/// How to move in the next physics step of `dt` seconds; null once there, stuck, before
/// a deep drop or moved elsewhere: the walk is over.
pub fn step(self: *WalkTo, world: anytype, player: *const Player, dt: f64) ?Step {
    const pos = player.motion.position;
    const jumped = pos - self.last;
    if (@sqrt(@reduce(.Add, jumped * jumped)) > teleport_distance) return null;
    self.last = pos;

    const dx = @as(f64, @floatFromInt(self.cell[0])) + 0.5 - pos[0];
    const dz = @as(f64, @floatFromInt(self.cell[2])) + 0.5 - pos[2];
    const distance = @sqrt(dx * dx + dz * dz);
    if (distance < arrive_distance) return null;
    if (distance < self.closest - 0.05) {
        self.closest = distance;
        self.since_closer = 0;
    } else {
        self.since_closer += dt;
        if (self.since_closer >= stuck_seconds) return null;
    }

    const heading: Vec3 = .{ @floatCast(dx / distance), 0, @floatCast(dz / distance) };
    if (player.flying) return .{ .heading = heading, .jump = false };
    // swimming keeps to the surface
    if (player.in_water) return .{ .heading = heading, .jump = true };
    if (!player.on_ground) return .{ .heading = heading, .jump = false };
    const v = player.motion.velocity;
    const speed = @sqrt(v[0] * v[0] + v[2] * v[2]);
    const look = @min(Player.half_width + 0.1 + speed / stopping_rate, distance);
    if (dropAhead(world, pos + along(heading, look))) return null;
    return .{ .heading = heading, .jump = stepAhead(world, pos + along(heading, jump_ahead)) };
}

fn along(heading: Vec3, distance: f64) Pos {
    return @as(Pos, @floatCast(heading)) * @as(Pos, @splat(distance));
}

/// The block a coordinate is in; just under a block's top counts as on it.
fn blockAt(v: f64) i32 {
    return @intFromFloat(@floor(v + 1e-3));
}

/// Whether the ground at `p` is more than `max_drop` below the feet, and not water.
fn dropAhead(world: anytype, p: Pos) bool {
    const x: i32 = @intFromFloat(@floor(p[0]));
    const z: i32 = @intFromFloat(@floor(p[2]));
    const feet = blockAt(p[1]);
    var down: i32 = 0;
    while (down <= max_drop + 1) : (down += 1) {
        if (world.isSolid(x, feet - down, z) or world.isWater(x, feet - down, z)) return false;
    }
    return true;
}

/// Whether the player's box at `p` runs into a block one high, with room above it.
fn stepAhead(world: anytype, p: Pos) bool {
    const feet = blockAt(p[1]);
    const x0: i32 = @intFromFloat(@floor(p[0] - Player.half_width));
    const x1: i32 = @intFromFloat(@floor(p[0] + Player.half_width));
    const z0: i32 = @intFromFloat(@floor(p[2] - Player.half_width));
    const z1: i32 = @intFromFloat(@floor(p[2] + Player.half_width));
    var x = x0;
    while (x <= x1) : (x += 1) {
        var z = z0;
        while (z <= z1) : (z += 1) {
            if (world.isSolid(x, feet, z) and
                !world.isSolid(x, feet + 1, z) and
                !world.isSolid(x, feet + 2, z)) return true;
        }
    }
    return false;
}

const testing = std.testing;
const test_dt = 1.0 / 60.0;

/// Ground whose height depends on x: `heights` from x = 0 on, 0 before it and the last
/// one after.
const TestWorld = struct {
    heights: []const i32,

    pub fn isSolid(self: TestWorld, x: i32, y: i32, _: i32) bool {
        if (x < 0) return y < 0;
        const i: usize = @intCast(x);
        return y < self.heights[@min(i, self.heights.len - 1)];
    }

    pub fn isWater(_: TestWorld, _: i32, _: i32, _: i32) bool {
        return false;
    }
};

/// Walks until it's over, at most `seconds`; returns whether it ended.
fn walk(world: anytype, player: *Player, to: *WalkTo, seconds: f64) bool {
    var t: f64 = 0;
    while (t < seconds) : (t += test_dt) {
        const next = to.step(world, player, test_dt) orelse {
            // let them come to a stop
            for (0..60) |_| player.step(world, .{}, 0, 0, test_dt);
            return true;
        };
        const yaw = std.math.radiansToDegrees(std.math.atan2(next.heading[0], -next.heading[2]));
        player.step(world, .{ .forward = 1, .jump = next.jump }, yaw, 0, test_dt);
    }
    return false;
}

fn standing() Player {
    var p: Player = .init(.{ -3.5, 0, 0.5 });
    p.on_ground = true;
    return p;
}

test "walks to the block and stops there" {
    const world: TestWorld = .{ .heights = &.{0} };
    var p = standing();
    var to: WalkTo = .init(world, &p, .{ 4, 0, 6 });
    try testing.expect(walk(world, &p, &to, 5));
    try testing.expectApproxEqAbs(4.5, p.motion.position[0], 0.5);
    try testing.expectApproxEqAbs(6.5, p.motion.position[2], 0.5);
}

test "climbs steps of one block" {
    const world: TestWorld = .{ .heights = &.{ 1, 1, 2, 2, 3 } };
    var p = standing();
    var to: WalkTo = .init(world, &p, .{ 6, 3, 0 });
    try testing.expect(walk(world, &p, &to, 10));
    try testing.expectApproxEqAbs(6.5, p.motion.position[0], 0.5);
    try testing.expectApproxEqAbs(3, p.motion.position[1], 1e-6);
}

test "gives up at a wall" {
    const world: TestWorld = .{ .heights = &.{2} };
    var p = standing();
    var to: WalkTo = .init(world, &p, .{ 5, 2, 0 });
    try testing.expect(walk(world, &p, &to, 5));
    try testing.expectApproxEqAbs(-Player.half_width, p.motion.position[0], 1e-3);
}

test "walks off a drop of 3 blocks, but stops before one of 4" {
    const low: TestWorld = .{ .heights = &.{-3} };
    var p = standing();
    var to: WalkTo = .init(low, &p, .{ 4, -3, 0 });
    try testing.expect(walk(low, &p, &to, 5));
    try testing.expectApproxEqAbs(-3, p.motion.position[1], 1e-6);
    try testing.expectApproxEqAbs(4.5, p.motion.position[0], 0.5);

    const deep: TestWorld = .{ .heights = &.{-4} };
    p = standing();
    to = .init(deep, &p, .{ 4, -4, 0 });
    try testing.expect(walk(deep, &p, &to, 5));
    try testing.expectApproxEqAbs(0, p.motion.position[1], 1e-6);
}

test "a teleport ends the walk" {
    const world: TestWorld = .{ .heights = &.{0} };
    var p = standing();
    var to: WalkTo = .init(world, &p, .{ 40, 0, 0 });
    try testing.expect(to.step(world, &p, test_dt) != null);
    p.motion.position[2] += 50;
    try testing.expectEqual(null, to.step(world, &p, test_dt));
}

test "a click up in the air means the ground under it" {
    const world: TestWorld = .{ .heights = &.{0} };
    const p = standing();
    try testing.expectEqual([3]i32{ 4, 0, 0 }, WalkTo.init(world, &p, .{ 4, 7, 0 }).cell);
}
