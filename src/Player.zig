//! The player: an axis-aligned box with gravity, jumping, swimming and block collision,
//! or a collision-free flying camera. Stepped at a fixed rate; `eye` interpolates
//! between the last two steps for rendering.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Motion = @import("Motion.zig");
const Pos = @Vector(3, f64);

const Player = @This();

pub const half_width = 0.3;
pub const height = 1.8;
pub const eye_height = 1.62;

/// blocks per second (squared)
pub const walk_speed = 6.0;
pub const sprint_speed = 20.0;
const gravity = 28.0;
const jump_speed = 8.5;
const terminal_speed = 60.0;
/// how quickly horizontal velocity reaches the target (1/s)
const ground_accel = 20.0;
const air_accel = 4.0;
const water_accel = 8.0;
/// in water: horizontal speed factor, gravity, and sinking / swimming up speeds
const swim_factor = 0.55;
const water_gravity = 6.0;
const sink_speed = 3.0;
const swim_up_speed = 4.0;
const swim_up_accel = 30.0;

/// Movement intent for one step; axes are -1..1.
pub const Input = struct {
    forward: f32 = 0,
    right: f32 = 0,
    /// fly up / down
    up: f32 = 0,
    /// jump, or swim up in water
    jump: bool = false,
    sprint: bool = false,
    /// flying speed in blocks per second
    fly_speed: f32 = 24,
};

/// position: the feet, at the center of the bottom of the box
motion: Motion,
on_ground: bool = false,
/// some of the body is in water (as of the last step)
in_water: bool = false,
flying: bool = false,
/// highest feet height since leaving the ground; null on the ground, in water and flying
fall_peak: ?f64 = null,
/// how far the player fell before last landing, until `takeLanding`
landing: ?f64 = null,

pub fn init(position: Pos) Player {
    return .{ .motion = .init(position, .{ 0, 0, 0 }) };
}

/// Advances one fixed step. `world.solidWidth(x, y, z) f32` says what blocks movement (as
/// `BlockId.solidWidth`: 0 for nothing, 1 for a whole block, a stalk's width),
/// `world.isWater(x, y, z) bool` where the player swims.
pub fn step(self: *Player, world: anytype, input: Input, yaw: f32, pitch: f32, dt: f64) void {
    self.motion.startStep();
    if (self.flying) return self.fly(input, yaw, pitch, dt);
    self.in_water = touchesWater(world, self.motion.position);

    // horizontal movement only follows the yaw, so looking down doesn't slow you down
    const forward = math.fromDirection(yaw, 0);
    const right = math.normalize(math.cross(forward, .{ 0, 1, 0 }));
    var wish = math.scale(forward, input.forward) + math.scale(right, input.right);
    if (math.length(wish) > 0) wish = math.normalize(wish);
    var speed: f64 = if (input.sprint) sprint_speed else walk_speed;
    if (self.in_water) speed *= swim_factor;
    const accel: f64 = if (self.in_water) water_accel else if (self.on_ground) ground_accel else air_accel;
    const blend = 1 - @exp(-accel * dt);
    inline for (.{ 0, 2 }) |axis| {
        const target = @as(f64, wish[axis]) * speed;
        self.motion.velocity[axis] += (target - self.motion.velocity[axis]) * blend;
    }

    if (self.in_water) {
        // sink slowly; holding jump swims up
        self.motion.velocity[1] = @max(self.motion.velocity[1] - water_gravity * dt, -sink_speed);
        if (input.jump) self.motion.velocity[1] = @min(self.motion.velocity[1] + swim_up_accel * dt, swim_up_speed);
    } else {
        if (input.jump and self.on_ground) self.motion.velocity[1] = jump_speed;
        self.motion.velocity[1] = @max(self.motion.velocity[1] - gravity * dt, -terminal_speed);
    }

    // one axis at a time, so blocked movement slides along walls
    self.on_ground = false;
    inline for (.{ 1, 0, 2 }) |axis| self.moveAxis(world, axis, self.motion.velocity[axis] * dt);

    if (self.in_water) {
        self.fall_peak = null;
    } else if (self.on_ground) {
        if (self.fall_peak) |peak| self.landing = peak - self.motion.position[1];
        self.fall_peak = null;
    } else {
        self.fall_peak = @max(self.fall_peak orelse self.motion.prev_position[1], self.motion.position[1]);
    }
}

/// How many blocks the player fell before landing since the last call, if it landed.
pub fn takeLanding(self: *Player) ?f64 {
    defer self.landing = null;
    return self.landing;
}

/// Camera position, interpolated `alpha` (0..1) of the way from the previous step.
pub fn eye(self: *const Player, alpha: f64) Pos {
    const p = self.motion.interpolated(alpha);
    return p + Pos{ 0, eye_height, 0 };
}

/// Whether the block at (x, y, z) overlaps the player's box.
pub fn intersectsBlock(self: *const Player, x: i32, y: i32, z: i32) bool {
    const b = bounds(self.motion.position);
    const cell = [3]f64{ @floatFromInt(x), @floatFromInt(y), @floatFromInt(z) };
    inline for (0..3) |i| {
        if (b.max[i] <= cell[i] or b.min[i] >= cell[i] + 1) return false;
    }
    return true;
}

pub fn setFlying(self: *Player, flying: bool) void {
    self.flying = flying;
    self.on_ground = false;
    self.fall_peak = null;
}

fn fly(self: *Player, input: Input, yaw: f32, pitch: f32, dt: f64) void {
    const forward = math.fromDirection(yaw, pitch);
    const right = math.normalize(math.cross(forward, .{ 0, 1, 0 }));
    const dir = math.scale(
        forward,
        input.forward,
    ) + math.scale(
        right,
        input.right,
    ) + Vec3{ 0, input.up, 0 };
    if (math.length(dir) == 0) {
        self.motion.velocity = .{ 0, 0, 0 };
        return;
    }
    const speed = input.fly_speed * @as(f32, if (input.sprint) 4 else 1);
    self.motion.velocity = @floatCast(math.scale(math.normalize(dir), speed));
    self.motion.position += self.motion.velocity * @as(Pos, @splat(dt));
}

/// Whether the water reaches the feet or the middle of the body at `p`.
fn touchesWater(world: anytype, p: Pos) bool {
    const x: i32 = @intFromFloat(@floor(p[0]));
    const z: i32 = @intFromFloat(@floor(p[2]));
    inline for (.{ 0.1, height / 2.0 }) |dy| {
        if (world.isWater(x, @intFromFloat(@floor(p[1] + dy)), z)) return true;
    }
    return false;
}

const Box = struct { min: Pos, max: Pos };

fn bounds(p: Pos) Box {
    return .{
        .min = .{ p[0] - half_width, p[1], p[2] - half_width },
        .max = .{ p[0] + half_width, p[1] + height, p[2] + half_width },
    };
}

/// The box of a block `width` wide in `cell`.
fn blockBox(cell: [3]i32, width: f64) Box {
    const low: Pos = .{ @floatFromInt(cell[0]), @floatFromInt(cell[1]), @floatFromInt(cell[2]) };
    const inset: Pos = .{ (1 - width) / 2, 0, (1 - width) / 2 };
    return .{ .min = low + inset, .max = low + @as(Pos, @splat(1)) - inset };
}

fn overlap(a: Box, b: Box, eps: f64) bool {
    const by: Pos = @splat(eps);
    return @reduce(.And, a.max - by > b.min) and @reduce(.And, a.min + by < b.max);
}

/// Moves along one axis and pushes back out of any solid block. Steps are short
/// (at most 1 block at terminal speed and 60 Hz), so nothing is skipped over.
fn moveAxis(self: *Player, world: anytype, comptime axis: usize, delta: f64) void {
    if (delta == 0) return;
    self.motion.position[axis] += delta;
    const b = bounds(self.motion.position);

    // blocks overlapping the box; the epsilon keeps flush contact from counting as overlap
    const eps = 1e-6;
    var lo: [3]i32 = undefined;
    var hi: [3]i32 = undefined;
    inline for (0..3) |i| {
        lo[i] = @intFromFloat(@floor(b.min[i] + eps));
        hi[i] = @intFromFloat(@floor(b.max[i] - eps));
    }

    // the side of a block nearest to where the box came from
    var blocked: ?f64 = null;
    var y = lo[1];
    while (y <= hi[1]) : (y += 1) {
        var z = lo[2];
        while (z <= hi[2]) : (z += 1) {
            var x = lo[0];
            while (x <= hi[0]) : (x += 1) {
                const width: f64 = world.solidWidth(x, y, z);
                if (width == 0) continue;
                const solid = blockBox(.{ x, y, z }, width);
                // in the cell of a stalk, but beside it
                if (width < 1 and !overlap(b, solid, eps)) continue;
                const side = if (delta > 0) solid.min[axis] else solid.max[axis];
                const prev = blocked orelse side;
                blocked = if (delta > 0) @min(prev, side) else @max(prev, side);
            }
        }
    }

    const side = blocked orelse return;
    const extent: [2]f64 = if (axis == 1) .{ 0, height } else .{ half_width, half_width };
    if (delta > 0) {
        self.motion.position[axis] = side - extent[1];
    } else {
        self.motion.position[axis] = side + extent[0];
        if (axis == 1) self.on_ground = true;
    }
    self.motion.velocity[axis] = 0;
}

/// Solid below y = 0, a wall at x >= 3 and a ceiling at y >= 4 for z >= 5.
const TestWorld = struct {
    pub fn solidWidth(_: TestWorld, x: i32, y: i32, z: i32) f32 {
        return if (y < 0 or x >= 3 or (z >= 5 and y >= 4)) 1 else 0;
    }

    pub fn isWater(_: TestWorld, _: i32, _: i32, _: i32) bool {
        return false;
    }
};

/// Solid below y = 0, water from y = 0 up to y = 9.
const PoolWorld = struct {
    pub fn solidWidth(_: PoolWorld, _: i32, y: i32, _: i32) f32 {
        return if (y < 0) 1 else 0;
    }

    pub fn isWater(_: PoolWorld, _: i32, y: i32, _: i32) bool {
        return y >= 0 and y < 10;
    }
};

fn simulate(p: *Player, input: Input, seconds: f64) void {
    const dt = 1.0 / 60.0;
    var t: f64 = 0;
    while (t < seconds) : (t += dt) p.step(TestWorld{}, input, 0, 0, dt);
}

test "falls and lands on the floor" {
    var p = Player.init(.{ 0.5, 10, 0.5 });
    simulate(&p, .{}, 2);
    try std.testing.expectEqual(@as(f64, 0), p.motion.position[1]);
    try std.testing.expect(p.on_ground);
    try std.testing.expectEqual(@as(f64, 0), p.motion.velocity[1]);
}

test "a wall stops walking" {
    var p = Player.init(.{ 0.5, 0, 0.5 });
    // yaw 90 faces +X
    const dt = 1.0 / 60.0;
    for (0..180) |_| p.step(TestWorld{}, .{ .forward = 1 }, 90, 0, dt);
    try std.testing.expectApproxEqAbs(@as(f64, 3 - half_width), p.motion.position[0], 1e-9);
    try std.testing.expect(p.on_ground);
}

test "jumps only from the ground, about 1.25 blocks high" {
    var p = Player.init(.{ 0.5, 0, 0.5 });
    simulate(&p, .{}, 0.1);
    try std.testing.expect(p.on_ground);

    const dt = 1.0 / 60.0;
    var peak: f64 = 0;
    p.step(TestWorld{}, .{ .jump = true }, 0, 0, dt);
    for (0..60) |_| {
        // holding jump in the air does nothing
        p.step(TestWorld{}, .{ .jump = true }, 0, 0, dt);
        peak = @max(peak, p.motion.position[1]);
        if (p.on_ground) break;
    }
    try std.testing.expect(peak > 1.1 and peak < 1.4);
}

test "bumps its head on a ceiling" {
    // ceiling bottom at y = 4; standing on a pillar top at y = 1.5 leaves 0.7 blocks of headroom
    var p = Player.init(.{ 0.5, 2, 5.5 });
    p.on_ground = true;
    p.step(TestWorld{}, .{ .jump = true }, 0, 0, 1.0 / 60.0);
    simulate(&p, .{}, 0.3);
    try std.testing.expect(p.motion.position[1] + height <= 4);
}

test "block intersection" {
    const p = Player.init(.{ 0.5, 0, 0.5 });
    try std.testing.expect(p.intersectsBlock(0, 0, 0));
    try std.testing.expect(p.intersectsBlock(0, 1, 0));
    try std.testing.expect(!p.intersectsBlock(0, 2, 0));
    try std.testing.expect(!p.intersectsBlock(1, 0, 0));
    try std.testing.expect(!p.intersectsBlock(0, -1, 0));
}

test "reports how far it fell when it lands, from the top of a jump" {
    var p = Player.init(.{ 0.5, 10, 0.5 });
    simulate(&p, .{}, 2);
    try std.testing.expectApproxEqAbs(@as(f64, 10), p.takeLanding().?, 1e-9);
    try std.testing.expectEqual(null, p.takeLanding());

    const dt = 1.0 / 60.0;
    p.step(TestWorld{}, .{ .jump = true }, 0, 0, dt);
    simulate(&p, .{}, 1);
    const fall = p.takeLanding().?;
    try std.testing.expect(fall > 1.1 and fall < 1.4);
}

test "falling into water breaks the fall" {
    var p = Player.init(.{ 0.5, 30, 0.5 });
    const dt = 1.0 / 60.0;
    for (0..600) |_| p.step(PoolWorld{}, .{}, 0, 0, dt);
    try std.testing.expect(p.on_ground);
    try std.testing.expectEqual(null, p.takeLanding());
}

test "sinks slowly in water and swims up while jump is held" {
    const dt = 1.0 / 60.0;
    var p = Player.init(.{ 0.5, 6, 0.5 });
    for (0..30) |_| {
        p.step(PoolWorld{}, .{}, 0, 0, dt);
        try std.testing.expect(p.motion.velocity[1] >= -sink_speed);
    }
    try std.testing.expect(p.in_water);
    const sunk = p.motion.position[1];
    try std.testing.expect(sunk < 6 and sunk > 6 - sink_speed * 0.5);

    for (0..60) |_| p.step(PoolWorld{}, .{ .jump = true }, 0, 0, dt);
    try std.testing.expect(p.motion.position[1] > sunk + 1);
}

/// Solid below y = 0, with stalks three blocks high in the cells at x = 3, on the even z.
const StalkWorld = struct {
    pub fn solidWidth(_: StalkWorld, x: i32, y: i32, z: i32) f32 {
        if (y < 0) return 1;
        return if (x == 3 and y < 3 and @mod(z, 2) == 0) 6.0 / 16.0 else 0;
    }

    pub fn isWater(_: StalkWorld, _: i32, _: i32, _: i32) bool {
        return false;
    }
};

test "a stalk stops the player at its own side, and there is room beside it" {
    const dt = 1.0 / 60.0;
    var ahead = Player.init(.{ 0.5, 0, 0.5 });
    for (0..60) |_| ahead.step(StalkWorld{}, .{ .right = 1 }, 0, 0, dt);
    try std.testing.expectApproxEqAbs(3.5 - 3.0 / 16.0 - half_width, ahead.motion.position[0], 1e-6);
    // half in the stalk's cell, but past it
    var beside = Player.init(.{ 0.5, 0, 1.05 });
    for (0..90) |_| beside.step(StalkWorld{}, .{ .right = 1 }, 0, 0, dt);
    try std.testing.expect(beside.motion.position[0] > 5);
    // it can be stood on
    var over = Player.init(.{ 3.5, 5, 0.5 });
    for (0..90) |_| over.step(StalkWorld{}, .{}, 0, 0, dt);
    try std.testing.expectEqual(3, over.motion.position[1]);
    try std.testing.expect(over.on_ground);
}
