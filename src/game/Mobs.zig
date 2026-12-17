//! Shades: hostile figures of soot that come out of the dark. They spawn in survival
//! wherever the light is low (caves, and everywhere at night) some way from the player,
//! wander, chase the player when near and hit in reach. Daylight burns them away; ones
//! left far behind vanish. Each one's body is a `Player` box, so they walk, jump up
//! single blocks, swim and collide just like the player. Stepped at the physics rate;
//! not saved.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("../math.zig");
const sprites = @import("../gfx.zig").sprites;
const Player = @import("../Player.zig");

const Pos = @Vector(3, f64);

const Mobs = @This();

pub const max_health = 16;
/// most shades around at once
pub const max_count = 8;
/// seconds between spawn attempts, and tries per attempt
const spawn_interval = 2.0;
const spawn_tries = 2;
/// how far from the player (horizontally) shades spawn, and vanish
const spawn_min = 20;
const spawn_max = 44;
const despawn_distance = 72;
/// they spawn where the light (sky light scaled by daylight, or block light) is at most this
pub const max_spawn_light = 5;
/// how near the player has to be to be chased, sideways and up or down
const chase_distance = 20;
const chase_height = 8;
/// fraction of walking speed when chasing and wandering
const chase_speed = 0.8;
const wander_speed = 0.4;
/// a hit lands within this distance between box edges
const attack_reach = 0.5;
pub const attack_damage = 3;
const attack_cooldown = 1.0;
/// speed a hit pushes away with, sideways and up
const knockback = 7.0;
const knockback_up = 5.0;
/// seconds of red flash and stagger after being hit
pub const hurt_seconds = 0.4;
/// seconds per health point lost in daylight under the open sky
const burn_seconds = 0.5;

pub const Mob = struct {
    body: Player,
    /// facing, in degrees like the camera's yaw
    yaw: f32,
    health: u8 = max_health,
    hurt_timer: f32 = 0,
    attack_timer: f32 = 0,
    /// seconds until the next wandering decision, and whether it walks until then
    wander_timer: f32 = 0,
    wandering: bool = false,
    /// blocked while walking on the ground: jump on the next step
    stuck: bool = false,
    burn_timer: f32 = 0,
    /// distance walked, for the walking animation
    stride: f32 = 0,
};

/// Where the light is at a block and how bright the day is, for spawning and burning.
pub const Env = struct {
    /// 0 at night, 1 by day
    daylight: f32,
};

/// What the shades did in a step.
pub const Events = struct {
    /// damage dealt to the player
    damage: u32 = 0,
    /// velocity to add to the player, from the hits
    knock: Pos = .{ 0, 0, 0 },
};

mobs: std.ArrayList(Mob) = .empty,
spawn_timer: f32 = 0,
rng: std.Random.DefaultPrng = .init(0x5ade),

pub fn deinit(self: *Mobs, allocator: Allocator) void {
    self.mobs.deinit(allocator);
}

pub fn clear(self: *Mobs) void {
    self.mobs.clearRetainingCapacity();
}

pub fn spawn(self: *Mobs, allocator: Allocator, position: Pos) !void {
    try self.mobs.append(allocator, .{ .body = .init(position), .yaw = self.rng.random().float(f32) * 360 });
}

/// Advances every shade one fixed step around `player`; with `hostile` (survival) they
/// spawn, chase and hit, otherwise they only wander. `world.isSolid`, `world.isWater`
/// as for the player, and `world.getLight(x, y, z) ?u8` (sky light in the high 4 bits,
/// block light in the low; null where nothing is loaded).
pub fn step(self: *Mobs, allocator: Allocator, world: anytype, player: *const Player, hostile: bool, env: Env, dt: f64) !Events {
    const seconds: f32 = @floatCast(dt);
    if (hostile) {
        self.spawn_timer += seconds;
        if (self.spawn_timer >= spawn_interval) {
            self.spawn_timer = 0;
            for (0..spawn_tries) |_| {
                if (self.mobs.items.len >= max_count) break;
                if (self.findSpawn(world, player.position, env)) |p| try self.spawn(allocator, p);
            }
        }
    }

    var events: Events = .{};
    var i: usize = 0;
    while (i < self.mobs.items.len) {
        const mob = &self.mobs.items[i];
        const d = player.position - mob.body.position;
        const far = @sqrt(d[0] * d[0] + d[2] * d[2]) > despawn_distance;
        if (far or mob.health == 0) {
            _ = self.mobs.swapRemove(i);
            continue;
        }
        self.think(mob, world, player, hostile, env, seconds, &events);
        i += 1;
    }
    return events;
}

fn think(self: *Mobs, mob: *Mob, world: anytype, player: *const Player, hostile: bool, env: Env, seconds: f32, events: *Events) void {
    const random = self.rng.random();
    mob.hurt_timer = @max(mob.hurt_timer - seconds, 0);
    mob.attack_timer = @max(mob.attack_timer - seconds, 0);

    const d = player.position - mob.body.position;
    const flat: f32 = @floatCast(@sqrt(d[0] * d[0] + d[2] * d[2]));
    const chasing = hostile and !player.flying and flat < chase_distance and @abs(d[1]) < chase_height;
    var input: Player.Input = .{};
    if (chasing) {
        mob.yaw = yawTowards(d);
        // stop just short instead of pushing into the player
        if (flat > 2 * Player.half_width + 0.1) input.forward = chase_speed;
    } else {
        mob.wander_timer -= seconds;
        if (mob.wander_timer <= 0) {
            mob.wandering = random.boolean();
            mob.wander_timer = 2 + random.float(f32) * 4;
            if (mob.wandering) mob.yaw = random.float(f32) * 360;
        }
        if (mob.wandering) input.forward = wander_speed;
    }
    // staggered for a moment after being hit
    if (mob.hurt_timer > 0) input.forward = 0;
    input.jump = mob.stuck or mob.body.in_water;

    const before = mob.body.position;
    mob.body.step(world, input, mob.yaw, 0, seconds);
    const moved = mob.body.position - before;
    const walked: f32 = @floatCast(@sqrt(moved[0] * moved[0] + moved[2] * moved[2]));
    mob.stride += walked;
    // walking into a wall: barely moving although it means to
    mob.stuck = input.forward > 0 and mob.body.on_ground and walked < input.forward * Player.walk_speed * seconds * 0.3;
    _ = mob.body.takeLanding();

    // burns away in daylight under the open sky
    if (env.daylight > 0.5) {
        const head = floor3(mob.body.position + Pos{ 0, Player.height - 0.1, 0 });
        const light = world.getLight(head[0], head[1], head[2]) orelse 0;
        if (light >> 4 == 15) {
            mob.burn_timer += seconds;
            if (mob.burn_timer >= burn_seconds) {
                mob.burn_timer = 0;
                mob.health -|= 1;
            }
        }
    }

    if (chasing and mob.attack_timer == 0 and inReach(mob.body.position, player.position)) {
        mob.attack_timer = attack_cooldown;
        events.damage += attack_damage;
        const away = if (flat > 0.01) d / @as(Pos, @splat(flat)) else Pos{ 0, 0, 0 };
        events.knock += Pos{ away[0] * knockback, knockback_up, away[2] * knockback };
    }
}

fn inReach(mob: Pos, target: Pos) bool {
    const d = target - mob;
    const side = 2 * Player.half_width + attack_reach;
    return @abs(d[0]) <= side and @abs(d[2]) <= side and @abs(d[1]) < Player.height;
}

/// Degrees to face along `d` (x, z), as `math.fromDirection` takes them.
fn yawTowards(d: Pos) f32 {
    return std.math.radiansToDegrees(@as(f32, @floatCast(std.math.atan2(d[0], -d[2]))));
}

/// A dark place to stand some way from `center`, or null.
fn findSpawn(self: *Mobs, world: anytype, center: Pos, env: Env) ?Pos {
    const random = self.rng.random();
    const angle = random.float(f64) * 2 * std.math.pi;
    const dist = spawn_min + random.float(f64) * (spawn_max - spawn_min);
    const x: i32 = @intFromFloat(@floor(center[0] + @cos(angle) * dist));
    const z: i32 = @intFromFloat(@floor(center[2] + @sin(angle) * dist));
    // from somewhere around the player's height, down to the first floor
    var y: i32 = @as(i32, @intFromFloat(@floor(center[1]))) + random.intRangeAtMost(i32, -24, 12);
    const lowest = y - 16;
    while (y > lowest) : (y -= 1) {
        if (!world.isSolid(x, y - 1, z) or world.isSolid(x, y, z) or world.isSolid(x, y + 1, z)) continue;
        if (world.isWater(x, y, z)) return null;
        const light = world.getLight(x, y, z) orelse return null;
        if (!dark(light, env)) return null;
        return .{ @as(f64, @floatFromInt(x)) + 0.5, @floatFromInt(y), @as(f64, @floatFromInt(z)) + 0.5 };
    }
    return null;
}

/// Whether `light` (packed as by `getLight`) is dark enough to spawn in.
pub fn dark(light: u8, env: Env) bool {
    const sky: f32 = @as(f32, @floatFromInt(light >> 4)) * env.daylight;
    const block: f32 = @floatFromInt(light & 0xf);
    return @max(sky, block) <= max_spawn_light;
}

pub const Hit = struct {
    index: usize,
    distance: f32,
};

/// The nearest shade whose box the ray from `origin` along `dir` (unit length) meets
/// within `reach`, if any.
pub fn raycast(self: *const Mobs, origin: Pos, dir: math.Vec3, reach: f32) ?Hit {
    var best: ?Hit = null;
    for (self.mobs.items, 0..) |mob, i| {
        const p = mob.body.position;
        const lo = Pos{ p[0] - Player.half_width, p[1], p[2] - Player.half_width };
        const hi = Pos{ p[0] + Player.half_width, p[1] + Player.height, p[2] + Player.half_width };
        var near: f64 = 0;
        var far: f64 = reach;
        var missed = false;
        inline for (0..3) |axis| {
            const o = origin[axis];
            const v: f64 = dir[axis];
            if (@abs(v) < 1e-9) {
                if (o < lo[axis] or o > hi[axis]) missed = true;
            } else {
                var t0 = (lo[axis] - o) / v;
                var t1 = (hi[axis] - o) / v;
                if (t0 > t1) std.mem.swap(f64, &t0, &t1);
                near = @max(near, t0);
                far = @min(far, t1);
            }
        }
        if (missed or near > far) continue;
        const distance: f32 = @floatCast(near);
        if (best == null or distance < best.?.distance) best = .{ .index = i, .distance = distance };
    }
    return best;
}

/// Hits shade `index` for `damage`, pushing it along `dir` (where the hit came from
/// towards it). Returns its position if that killed it, and takes it away.
pub fn hit(self: *Mobs, index: usize, damage: u8, dir: math.Vec3) ?Pos {
    const mob = &self.mobs.items[index];
    mob.health -|= damage;
    mob.hurt_timer = hurt_seconds;
    const flat = @sqrt(dir[0] * dir[0] + dir[2] * dir[2]);
    if (flat > 0.01) {
        mob.body.velocity[0] = dir[0] / flat * knockback;
        mob.body.velocity[2] = dir[2] / flat * knockback;
    }
    mob.body.velocity[1] = knockback_up;
    mob.body.on_ground = false;
    if (mob.health > 0) return null;
    const at = mob.body.position;
    _ = self.mobs.swapRemove(index);
    return at;
}

const body_color = sprites.rgba(58, 52, 74, 255);
const head_color = sprites.rgba(70, 64, 90, 255);
const eye_color = sprites.rgba(140, 245, 255, 255);

/// A part of the model: half size, and its center from the feet (sideways to the right,
/// up, forward).
const Part = struct { half: [3]f32, at: [3]f32 };

/// Adds the shades to `batch` relative to `camera`, `alpha` (0..1) of the way from
/// their previous step. `light.at(position) f32` gives each one's brightness.
pub fn draw(self: *const Mobs, batch: *sprites.Batch, camera: Pos, alpha: f64, light: anytype) void {
    for (self.mobs.items) |mob| {
        const p = mob.body.prev_position + (mob.body.position - mob.body.prev_position) * @as(Pos, @splat(alpha));
        const origin: math.Vec3 = @floatCast(p - camera);
        const brightness = light.at(p + Pos{ 0, 1, 0 });
        const rad = std.math.degreesToRadians(mob.yaw);
        const forward = math.Vec3{ @sin(rad), 0, -@cos(rad) };
        const right = math.Vec3{ @cos(rad), 0, @sin(rad) };
        // legs and arms swing opposite ways while walking
        const swing = @sin(mob.stride * 2.2) * 0.18;
        const red: f32 = if (mob.hurt_timer > 0) 1 else 0;
        const parts = [_]struct { Part, u32 }{
            .{ .{ .half = .{ 0.11, 0.38, 0.11 }, .at = .{ -0.14, 0.38, swing } }, body_color },
            .{ .{ .half = .{ 0.11, 0.38, 0.11 }, .at = .{ 0.14, 0.38, -swing } }, body_color },
            .{ .{ .half = .{ 0.26, 0.36, 0.14 }, .at = .{ 0, 1.12, 0 } }, body_color },
            .{ .{ .half = .{ 0.09, 0.34, 0.09 }, .at = .{ -0.36, 1.1, -swing } }, body_color },
            .{ .{ .half = .{ 0.09, 0.34, 0.09 }, .at = .{ 0.36, 1.1, swing } }, body_color },
            .{ .{ .half = .{ 0.2, 0.2, 0.2 }, .at = .{ 0, 1.68, 0 } }, head_color },
        };
        for (parts) |entry| {
            const part, const color = entry;
            const tint = if (red > 0) sprites.rgba(200, 40, 40, 255) else color;
            const center = place(origin, right, forward, part.at);
            const faces: [6]u32 = sprites.Faces.shaded(.{ .layers = @splat(sprites.no_texture), .colors = @splat(tint) }, sprites.face_shade, brightness).colors;
            batch.box(center, part.half, rad, @splat(sprites.no_texture), faces);
        }
        // glowing eyes, unlit so they show in the dark
        for ([2]f32{ -0.08, 0.08 }) |side| {
            const center = place(origin, right, forward, .{ side, 1.72, 0.205 });
            batch.box(center, .{ 0.045, 0.03, 0.01 }, rad, @splat(sprites.no_texture), @splat(eye_color));
        }
    }
}

fn place(origin: math.Vec3, right: math.Vec3, forward: math.Vec3, at: [3]f32) [3]f32 {
    const v = origin + math.scale(right, at[0]) + math.Vec3{ 0, at[1], 0 } + math.scale(forward, at[2]);
    return .{ v[0], v[1], v[2] };
}

fn floor3(p: Pos) [3]i32 {
    return .{ @intFromFloat(@floor(p[0])), @intFromFloat(@floor(p[1])), @intFromFloat(@floor(p[2])) };
}

/// A flat floor at y = 0 everywhere, lit by `light` above it.
const TestWorld = struct {
    light: u8 = 0,

    pub fn isSolid(_: TestWorld, _: i32, y: i32, _: i32) bool {
        return y < 0;
    }

    pub fn isWater(_: TestWorld, _: i32, _: i32, _: i32) bool {
        return false;
    }

    pub fn getLight(self: TestWorld, _: i32, _: i32, _: i32) ?u8 {
        return self.light;
    }
};

const testing = std.testing;
const test_dt = 1.0 / 60.0;
const night: Env = .{ .daylight = 0 };

test "they spawn in the dark, away from the player, and no more than the cap" {
    var mobs: Mobs = .{};
    defer mobs.deinit(testing.allocator);
    const player = Player.init(.{ 0.5, 0, 0.5 });

    // daylight under the open sky: none
    for (0..600) |_| _ = try mobs.step(testing.allocator, TestWorld{ .light = 0xf0 }, &player, true, .{ .daylight = 1 }, test_dt);
    try testing.expectEqual(0, mobs.mobs.items.len);
    // not in creative either
    for (0..600) |_| _ = try mobs.step(testing.allocator, TestWorld{}, &player, false, night, test_dt);
    try testing.expectEqual(0, mobs.mobs.items.len);

    for (0..60 * 120) |_| _ = try mobs.step(testing.allocator, TestWorld{}, &player, true, night, test_dt);
    try testing.expectEqual(max_count, mobs.mobs.items.len);
    try testing.expect(dark(0xf0, night));
    try testing.expect(!dark(0x0e, night));
}

test "a shade chases the player and hits it, not more than once a second" {
    var mobs: Mobs = .{};
    defer mobs.deinit(testing.allocator);
    const player = Player.init(.{ 0.5, 0, 0.5 });
    try mobs.spawn(testing.allocator, .{ 8.5, 0, 0.5 });
    var damage: u32 = 0;
    var knock: Pos = .{ 0, 0, 0 };
    // spawning is kept out of it by the light
    for (0..60 * 5) |_| {
        const ev = try mobs.step(testing.allocator, TestWorld{ .light = 0x0f }, &player, true, night, test_dt);
        damage += ev.damage;
        knock += ev.knock;
    }
    try testing.expectEqual(1, mobs.mobs.items.len);
    try testing.expect(damage >= 2 * attack_damage and damage <= 5 * attack_damage);
    // pushed away from the shade, which came from +X
    try testing.expect(knock[0] < 0 and knock[1] > 0);
}

test "a far away player isn't chased, and a very far one makes it vanish" {
    var mobs: Mobs = .{};
    defer mobs.deinit(testing.allocator);
    var player = Player.init(.{ 0.5, 0, 0.5 });
    try mobs.spawn(testing.allocator, .{ 40.5, 0, 0.5 });
    for (0..60 * 3) |_| try testing.expectEqual(0, (try mobs.step(testing.allocator, TestWorld{ .light = 0x0f }, &player, true, night, test_dt)).damage);
    try testing.expect(mobs.mobs.items[0].body.position[0] > 30);
    player.position = .{ 200, 0, 0 };
    _ = try mobs.step(testing.allocator, TestWorld{ .light = 0x0f }, &player, true, night, test_dt);
    try testing.expectEqual(0, mobs.mobs.items.len);
}

test "daylight under the open sky burns them away" {
    var mobs: Mobs = .{};
    defer mobs.deinit(testing.allocator);
    const player = Player.init(.{ 0.5, 0, 0.5 });
    try mobs.spawn(testing.allocator, .{ 30.5, 0, 0.5 });
    for (0..60 * 10) |_| _ = try mobs.step(testing.allocator, TestWorld{ .light = 0xf0 }, &player, true, .{ .daylight = 1 }, test_dt);
    try testing.expectEqual(0, mobs.mobs.items.len);
}

test "the ray finds the nearest shade; hits push it back and kill it" {
    var mobs: Mobs = .{};
    defer mobs.deinit(testing.allocator);
    try mobs.spawn(testing.allocator, .{ 0.5, 0, -4.5 });
    try mobs.spawn(testing.allocator, .{ 0.5, 0, -2.5 });
    const eye: Pos = .{ 0.5, 1.6, 0.5 };
    const h = mobs.raycast(eye, .{ 0, 0, -1 }, 5).?;
    try testing.expectEqual(1, h.index);
    try testing.expectApproxEqAbs(3 - Player.half_width, h.distance, 1e-4);
    try testing.expectEqual(null, mobs.raycast(eye, .{ 0, 0, -1 }, 2));
    try testing.expectEqual(null, mobs.raycast(eye, .{ 1, 0, 0 }, 5));

    try testing.expectEqual(null, mobs.hit(1, 10, .{ 0, 0, -1 }));
    try testing.expect(mobs.mobs.items[1].body.velocity[2] < 0);
    try testing.expect(mobs.hit(1, 10, .{ 0, 0, -1 }) != null);
    try testing.expectEqual(1, mobs.mobs.items.len);
}
