//! Shades: hostile figures of soot that come out of the dark. They spawn in survival
//! wherever the light is low (caves, and everywhere at night) some way from the player,
//! wander, chase the player when near and hit in reach. Daylight burns them away; ones
//! left far behind vanish, and all of them after a few minutes. Each one's body is a `Player` box, so they walk, jump up
//! single blocks, swim and collide just like the player. Stepped at the physics rate;
//! not saved.
//!
//! Each shade is an entity (entities.zig) with a `Body`, a `Shade`, a `Health` and a
//! `Lifetime`, so even one that stays near goes after `lifetime` seconds, and a `Route`
//! while it goes around something between it and the player. This file keeps only the
//! spawning state and steps, hits and draws them.

const std = @import("std");
const math = @import("../math.zig");
const sprites = @import("../gfx.zig").sprites;
const Player = @import("../Player.zig");
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Body = entities.Body;
const Health = entities.Health;
const Lifetime = entities.Lifetime;
const Route = entities.Route;
const pathfind = @import("pathfind.zig");
const Finder = pathfind.Finder;
const raycast_blocks = @import("../world.zig").raycast;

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
/// seconds before a shade vanishes, near or not
pub const lifetime = 180;
/// they spawn where the light (sky light scaled by daylight, or block light) is at most this
pub const max_spawn_light = 5;
/// how near the player has to be to be chased, sideways and up or down
const chase_distance = 20;
const chase_height = 8;
/// fraction of walking speed when chasing and wandering
const chase_speed = 0.8;
const wander_speed = 0.4;
/// a shade that sees the player but gets no nearer for this long, in seconds, looks for
/// a way around, and keeps to it for `detour_seconds`
const patience = 1.0;
const detour_seconds = 4.0;
/// seconds between one shade's searches for a way, and the most blocks each looks at.
/// At most one shade searches in a step.
const search_interval = 1.0;
const search_limit = 1024;
/// the player this far from where a way leads, in blocks, makes it search again
const lost_distance = 2.0;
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

/// A shade's own state, next to its `Body`.
pub const Shade = struct {
    /// facing, in degrees like the camera's yaw
    yaw: f32,
    attack_timer: f32 = 0,
    /// seconds until the next wandering decision, and whether it walks until then
    wander_timer: f32 = 0,
    wandering: bool = false,
    /// blocked while walking on the ground: jump on the next step
    stuck: bool = false,
    burn_timer: f32 = 0,
    /// how near the player it has come in this chase, and seconds since it got nearer
    nearest: f32 = std.math.inf(f32),
    since_nearer: f32 = 0,
    /// seconds left of going around though it sees the player, and until it may search
    detour_timer: f32 = 0,
    search_timer: f32 = 0,
    /// distance walked, for the walking animation
    stride: f32 = 0,
};

/// Where the light is at a block and how bright the day is, for spawning and burning.
pub const Env = struct {
    /// 0 at night, 1 by day
    daylight: f32,
};

/// What the shades did to a player in a step.
pub const Events = struct {
    /// damage dealt to them
    damage: u32 = 0,
    /// velocity to add to them, from the hits
    knock: Pos = .{ 0, 0, 0 },
};

spawn_timer: f32 = 0,
/// a shade has searched for its way in this step
searched: bool = false,
rng: std.Random.DefaultPrng = .init(0x5ade),

pub fn spawn(self: *Mobs, registry: *Registry, position: Pos) !Entity {
    const e = try registry.create();
    errdefer registry.destroy(e);
    _ = try registry.emplace(Body, e, .init(position));
    _ = try registry.emplace(Shade, e, .{ .yaw = self.rng.random().float(f32) * 360 });
    _ = try registry.emplace(Health, e, .full(max_health));
    _ = try registry.emplace(Lifetime, e, .{ .max = lifetime });
    return e;
}

/// How many shades there are.
pub fn count(registry: *const Registry) usize {
    return registry.len(Shade);
}

/// Removes every shade.
pub fn clear(registry: *Registry) void {
    var it = registry.view(.{ Body, Shade });
    while (it.next()) |e| registry.destroy(e);
}

/// A player the shades go by: they spawn and vanish around them, and, `hostile`
/// (survival, not peaceful), chase and hit them. The body is a copy, since players'
/// bodies may be in the registry and move as shades come and go.
pub const Target = struct {
    body: Player,
    hostile: bool,
};

/// Advances every shade one fixed step around `player`; with `hostile` (survival) they
/// spawn, chase and hit, otherwise they only wander. For one player: see `stepAround`.
pub fn step(
    self: *Mobs,
    registry: *Registry,
    finder: *Finder,
    world: anytype,
    player: Player,
    hostile: bool,
    env: Env,
    dt: f64,
) !Events {
    var events: [1]Events = .{.{}};
    try self.stepAround(
        registry,
        finder,
        world,
        &.{.{ .body = player, .hostile = hostile }},
        env,
        dt,
        &events,
    );
    return events[0];
}

/// Advances every shade one fixed step around the `targets`: they spawn around the
/// hostile ones, vanish far from all of them, and chase the nearest hostile one they
/// can. What they do to each target goes in its `events` (as many as `targets`).
/// `world.isSolid`, `world.isWater` as for the player, and `world.getLight(x, y, z) ?u8`
/// (sky light in the high 4 bits, block light in the low; null where nothing is
/// loaded). `finder` finds their ways around what's in between, for which `world` has a
/// `getBlock`.
pub fn stepAround(
    self: *Mobs,
    registry: *Registry,
    finder: *Finder,
    world: anytype,
    targets: []const Target,
    env: Env,
    dt: f64,
    events: []Events,
) !void {
    std.debug.assert(events.len == targets.len);
    const seconds: f32 = @floatCast(dt);
    var hostile_count: usize = 0;
    for (targets) |t| hostile_count += @intFromBool(t.hostile);
    if (hostile_count > 0) {
        self.spawn_timer += seconds;
        if (self.spawn_timer >= spawn_interval) {
            self.spawn_timer = 0;
            for (0..spawn_tries) |_| {
                if (count(registry) >= max_count) break;
                // around one of the hostile players (with one, no dice thrown)
                var pick = if (hostile_count == 1) 0 else self.rng.random().uintLessThan(usize, hostile_count);
                const center = for (targets) |t| {
                    if (!t.hostile) continue;
                    if (pick == 0) break t.body.motion.position;
                    pick -= 1;
                } else unreachable;
                if (self.findSpawn(world, center, env)) |p| _ = try self.spawn(registry, p);
            }
        }
    }

    self.searched = false;
    var it = registry.view(.{ Body, Shade, Health });
    while (it.next()) |e| {
        const body = it.get(Body, e);
        const health = it.get(Health, e);
        var far = true;
        for (targets) |t| {
            const d = t.body.motion.position - body.motion.position;
            if (@sqrt(d[0] * d[0] + d[2] * d[2]) <= despawn_distance) far = false;
        }
        if (far or health.dead()) {
            registry.destroy(e);
            continue;
        }
        try self.think(
            registry,
            finder,
            e,
            body,
            it.get(Shade, e),
            health,
            world,
            targets,
            env,
            seconds,
            events,
        );
    }
}

fn think(
    self: *Mobs,
    registry: *Registry,
    finder: *Finder,
    e: Entity,
    body: *Body,
    mob: *Shade,
    health: *Health,
    world: anytype,
    targets: []const Target,
    env: Env,
    seconds: f32,
    events: []Events,
) !void {
    const random = self.rng.random();
    health.tick(seconds);
    mob.attack_timer = @max(mob.attack_timer - seconds, 0);

    // the nearest player it may chase
    var chased: ?usize = null;
    var flat: f32 = std.math.inf(f32);
    var d: Pos = .{ 0, 0, 0 };
    for (targets, 0..) |*t, i| {
        if (!t.hostile or t.body.flying) continue;
        const to = t.body.motion.position - body.motion.position;
        const across: f32 = @floatCast(@sqrt(to[0] * to[0] + to[2] * to[2]));
        if (across >= chase_distance or @abs(to[1]) >= chase_height or across >= flat) continue;
        chased = i;
        flat = across;
        d = to;
    }
    var input: Player.Input = .{};
    var around: ?Route.Steer = null;
    if (chased) |i| {
        const player = &targets[i].body;
        mob.yaw = yawTowards(d);
        // stop just short instead of pushing into the player
        if (flat > 2 * Player.half_width + 0.1) input.forward = chase_speed;
        around = try self.goAround(registry, finder, e, body, mob, world, player, seconds);
        if (around) |steer| {
            const h = steer.heading;
            const going = h[0] != 0 or h[2] != 0;
            if (going) mob.yaw = yawTowards(@floatCast(h));
            input.forward = if (going) chase_speed else 0;
        }
    } else {
        _ = registry.remove(Route, e);
        mob.nearest = std.math.inf(f32);
        mob.since_nearer = 0;
        mob.detour_timer = 0;
        mob.wander_timer -= seconds;
        if (mob.wander_timer <= 0) {
            mob.wandering = random.boolean();
            mob.wander_timer = 2 + random.float(f32) * 4;
            if (mob.wandering) mob.yaw = random.float(f32) * 360;
        }
        if (mob.wandering) input.forward = wander_speed;
    }
    // staggered for a moment after being hit
    if (health.hurting()) input.forward = 0;
    input.jump = if (around) |steer| steer.jump else mob.stuck or body.in_water;

    const before = body.motion.position;
    body.step(world, input, mob.yaw, 0, seconds);
    const moved = body.motion.position - before;
    const walked: f32 = @floatCast(@sqrt(moved[0] * moved[0] + moved[2] * moved[2]));
    mob.stride += walked;
    // walking into a wall: barely moving although it means to
    mob.stuck = input.forward > 0 and body.on_ground and walked < input.forward * Player.walk_speed * seconds * 0.3;
    _ = body.takeLanding();

    // burns away in daylight under the open sky
    if (env.daylight > 0.5) {
        const head = floor3(body.motion.position + Pos{ 0, Player.height - 0.1, 0 });
        const light = world.getLight(head[0], head[1], head[2]) orelse 0;
        if (light >> 4 == 15) {
            mob.burn_timer += seconds;
            if (mob.burn_timer >= burn_seconds) {
                mob.burn_timer = 0;
                // burning doesn't stagger
                health.points -|= 1;
            }
        }
    }

    const i = chased orelse return;
    if (mob.attack_timer == 0 and inReach(body.motion.position, targets[i].body.motion.position)) {
        mob.attack_timer = attack_cooldown;
        events[i].damage += attack_damage;
        const away = if (flat > 0.01) d / @as(Pos, @splat(flat)) else Pos{ 0, 0, 0 };
        events[i].knock += Pos{ away[0] * knockback, knockback_up, away[2] * knockback };
    }
}

/// How to go around what is between a shade and the player, along its `Route`. Null to
/// go straight at them: with nothing in between, no way around, or no search done yet.
fn goAround(
    self: *Mobs,
    registry: *Registry,
    finder: *Finder,
    e: Entity,
    body: *const Body,
    mob: *Shade,
    world: anytype,
    player: *const Player,
    seconds: f32,
) !?Route.Steer {
    mob.search_timer = @max(mob.search_timer - seconds, 0);
    mob.detour_timer = @max(mob.detour_timer - seconds, 0);
    const from = body.motion.position;
    const to = player.motion.position;
    const distance: f32 = @floatCast(pathfind.length(to - from));
    if (distance < mob.nearest - 0.1 or inReach(from, to)) {
        mob.nearest = distance;
        mob.since_nearer = 0;
    } else {
        mob.since_nearer += seconds;
        if (mob.since_nearer >= patience) {
            mob.detour_timer = detour_seconds;
            mob.nearest = distance;
            mob.since_nearer = 0;
        }
    }
    const eye = Pos{ 0, Player.eye_height, 0 };
    const look: math.Vec3 = @floatCast(to - from);
    const seen = distance < 0.1 or raycast_blocks.cast(
        world,
        from + eye,
        math.normalize(look),
        distance,
    ) == null;
    if (seen and mob.detour_timer == 0) {
        _ = registry.remove(Route, e);
        return null;
    }

    const may_search = !self.searched and mob.search_timer == 0;
    const goal: pathfind.Goal = .{ .stand = pathfind.groundUnder(world, floor3(to + Pos{ 0, 1e-3, 0 })) };
    const route = registry.tryGet(Route, e) orelse
        try registry.emplace(Route, e, .init(body, goal));
    if (may_search and route.goal.distance(goal.stand) > lost_distance) {
        route.* = .init(body, goal);
    }
    var next = route.follow(world, body, seconds);
    if (next == .search and may_search) {
        self.searched = true;
        mob.search_timer = search_interval;
        try route.search(finder, registry.allocator, world, body, search_limit);
        next = route.follow(world, body, seconds);
    }
    switch (next) {
        .go => |steer| return steer,
        .search => return null,
        .arrived, .short => {
            _ = registry.remove(Route, e);
            return null;
        },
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
        if (!world.isSolid(
            x,
            y - 1,
            z,
        ) or world.isSolid(
            x,
            y,
            z,
        ) or world.isSolid(
            x,
            y + 1,
            z,
        )) continue;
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
    entity: Entity,
    distance: f32,
};

/// The nearest shade whose box the ray from `origin` along `dir` (unit length) meets
/// within `reach`, if any.
pub fn raycast(registry: *const Registry, origin: Pos, dir: math.Vec3, reach: f32) ?Hit {
    var best: ?Hit = null;
    var it = registry.viewConst(.{ Body, Shade });
    while (it.next()) |e| {
        const p = it.get(Body, e).motion.position;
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
        if (best == null or distance < best.?.distance) best = .{
            .entity = e,
            .distance = distance,
        };
    }
    return best;
}

/// Hits shade `e` for `damage`, pushing it along `dir` (where the hit came from
/// towards it). Returns its position if that killed it, and takes it away.
pub fn hit(registry: *Registry, e: Entity, damage: u8, dir: math.Vec3) ?Pos {
    const body = registry.get(Body, e);
    const health = registry.get(Health, e);
    health.hurt(damage, hurt_seconds);
    const flat = @sqrt(dir[0] * dir[0] + dir[2] * dir[2]);
    if (flat > 0.01) {
        body.motion.velocity[0] = dir[0] / flat * knockback;
        body.motion.velocity[2] = dir[2] / flat * knockback;
    }
    body.motion.velocity[1] = knockback_up;
    body.on_ground = false;
    if (!health.dead()) return null;
    const at = body.motion.position;
    registry.destroy(e);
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
pub fn draw(
    registry: *const Registry,
    batch: *sprites.Batch,
    camera: Pos,
    alpha: f64,
    light: anytype,
) void {
    var it = registry.viewConst(.{ Body, Shade, Health });
    while (it.next()) |e| {
        const body = it.get(Body, e);
        const mob = it.get(Shade, e);
        const health = it.get(Health, e);
        const p = body.motion.interpolated(alpha);
        const origin: math.Vec3 = @floatCast(p - camera);
        const brightness = light.at(p + Pos{ 0, 1, 0 });
        const rad = std.math.degreesToRadians(mob.yaw);
        const forward = math.Vec3{ @sin(rad), 0, -@cos(rad) };
        const right = math.Vec3{ @cos(rad), 0, @sin(rad) };
        // legs and arms swing opposite ways while walking
        const swing = @sin(mob.stride * 2.2) * 0.18;
        const red: f32 = if (health.hurting()) 1 else 0;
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
            const faces: [6]u32 = sprites.Faces.shaded(
                .{ .layers = @splat(sprites.no_texture), .colors = @splat(tint) },
                sprites.face_shade,
                brightness,
            ).colors;
            batch.box(center, part.half, rad, @splat(sprites.no_texture), faces);
        }
        // glowing eyes, unlit so they show in the dark
        for ([2]f32{ -0.08, 0.08 }) |side| {
            const center = place(origin, right, forward, .{ side, 1.72, 0.205 });
            batch.box(
                center,
                .{ 0.045, 0.03, 0.01 },
                rad,
                @splat(sprites.no_texture),
                @splat(eye_color),
            );
        }
    }
}

fn place(origin: math.Vec3, right: math.Vec3, forward: math.Vec3, at: [3]f32) [3]f32 {
    const v = origin + math.scale(
        right,
        at[0],
    ) + math.Vec3{ 0, at[1], 0 } + math.scale(
        forward,
        at[2],
    );
    return .{ v[0], v[1], v[2] };
}

fn floor3(p: Pos) [3]i32 {
    return .{ @intFromFloat(@floor(p[0])), @intFromFloat(@floor(p[1])), @intFromFloat(@floor(p[2])) };
}

/// A flat floor at y = 0 everywhere, lit by `light` above it.
const TestWorld = struct {
    light: u8 = 0,
    /// walls 3 high at x = 4 and z = -6 and 6, open only towards +x
    walls: bool = false,

    pub fn getBlock(self: TestWorld, x: i32, y: i32, z: i32) ?BlockId {
        const wall = y < 3 and x >= 4 and x <= 10 and @abs(z) <= 6 and (x == 4 or @abs(z) == 6);
        return if (y < 0 or (self.walls and wall)) .stone else .air;
    }

    pub fn isSolid(self: TestWorld, x: i32, y: i32, z: i32) bool {
        return self.getBlock(x, y, z).?.isSolid();
    }

    pub fn solidWidth(self: TestWorld, x: i32, y: i32, z: i32) f32 {
        return self.getBlock(x, y, z).?.solidWidth();
    }

    pub fn isWater(_: TestWorld, _: i32, _: i32, _: i32) bool {
        return false;
    }

    pub fn getLight(self: TestWorld, _: i32, _: i32, _: i32) ?u8 {
        return self.light;
    }
};

const testing = std.testing;
const BlockId = @import("../world.zig").BlockId;
const test_dt = 1.0 / 60.0;
const night: Env = .{ .daylight = 0 };

test "they spawn in the dark, away from the player, and no more than the cap" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    var mobs: Mobs = .{};
    const player = Player.init(.{ 0.5, 0, 0.5 });

    // daylight under the open sky: none
    for (0..600) |_| _ = try mobs.step(
        &reg,
        &finder,
        TestWorld{ .light = 0xf0 },
        player,
        true,
        .{ .daylight = 1 },
        test_dt,
    );
    try testing.expectEqual(0, count(&reg));
    // not in creative either
    for (0..600) |_| _ = try mobs.step(&reg, &finder, TestWorld{}, player, false, night, test_dt);
    try testing.expectEqual(0, count(&reg));

    for (0..60 * 120) |_| _ = try mobs.step(&reg, &finder, TestWorld{}, player, true, night, test_dt);
    try testing.expectEqual(max_count, count(&reg));
    try testing.expect(dark(0xf0, night));
    try testing.expect(!dark(0x0e, night));
}

test "a shade chases the player and hits it, not more than once a second" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    var mobs: Mobs = .{};
    const player = Player.init(.{ 0.5, 0, 0.5 });
    _ = try mobs.spawn(&reg, .{ 8.5, 0, 0.5 });
    var damage: u32 = 0;
    var knock: Pos = .{ 0, 0, 0 };
    // spawning is kept out of it by the light
    for (0..60 * 5) |_| {
        const ev = try mobs.step(&reg, &finder, TestWorld{ .light = 0x0f }, player, true, night, test_dt);
        damage += ev.damage;
        knock += ev.knock;
    }
    try testing.expectEqual(1, count(&reg));
    try testing.expect(damage >= 2 * attack_damage and damage <= 5 * attack_damage);
    // pushed away from the shade, which came from +X
    try testing.expect(knock[0] < 0 and knock[1] > 0);
}

test "a shade finds its way out of a dead end to the player" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    var mobs: Mobs = .{};
    const world: TestWorld = .{ .light = 0x0f, .walls = true };
    var player = Player.init(.{ 0.5, 0, 0.5 });
    const shade = try mobs.spawn(&reg, .{ 7.5, 0, 0.5 });
    var damage: u32 = 0;
    for (0..60 * 12) |_| {
        damage += (try mobs.step(&reg, &finder, world, player, true, night, test_dt)).damage;
    }
    try testing.expect(damage > 0);
    // nothing in the way any more, and then nobody to chase
    try testing.expect(!reg.has(Route, shade));
    player.setFlying(true);
    _ = try mobs.step(&reg, &finder, world, player, true, night, test_dt);
    try testing.expect(!reg.has(Route, shade));
}

test "a far away player isn't chased, and a very far one makes it vanish" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    var mobs: Mobs = .{};
    var player = Player.init(.{ 0.5, 0, 0.5 });
    const shade = try mobs.spawn(&reg, .{ 40.5, 0, 0.5 });
    for (0..60 * 3) |_| try testing.expectEqual(
        0,
        (try mobs.step(&reg, &finder, TestWorld{ .light = 0x0f }, player, true, night, test_dt)).damage,
    );
    try testing.expect(reg.get(Body, shade).motion.position[0] > 30);
    player.motion.position = .{ 200, 0, 0 };
    _ = try mobs.step(&reg, &finder, TestWorld{ .light = 0x0f }, player, true, night, test_dt);
    try testing.expect(!reg.valid(shade));
    try testing.expectEqual(0, count(&reg));
}

test "daylight under the open sky burns them away" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    var mobs: Mobs = .{};
    const player = Player.init(.{ 0.5, 0, 0.5 });
    _ = try mobs.spawn(&reg, .{ 30.5, 0, 0.5 });
    for (0..60 * 10) |_| _ = try mobs.step(
        &reg,
        &finder,
        TestWorld{ .light = 0xf0 },
        player,
        true,
        .{ .daylight = 1 },
        test_dt,
    );
    try testing.expectEqual(0, count(&reg));
}

test "the ray finds the nearest shade; hits push it back and kill it" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var mobs: Mobs = .{};
    const far = try mobs.spawn(&reg, .{ 0.5, 0, -4.5 });
    const near = try mobs.spawn(&reg, .{ 0.5, 0, -2.5 });
    const eye: Pos = .{ 0.5, 1.6, 0.5 };
    const h = raycast(&reg, eye, .{ 0, 0, -1 }, 5).?;
    try testing.expect(h.entity.eql(near));
    try testing.expectApproxEqAbs(3 - Player.half_width, h.distance, 1e-4);
    try testing.expectEqual(null, raycast(&reg, eye, .{ 0, 0, -1 }, 2));
    try testing.expectEqual(null, raycast(&reg, eye, .{ 1, 0, 0 }, 5));

    try testing.expectEqual(null, hit(&reg, near, 10, .{ 0, 0, -1 }));
    try testing.expect(reg.get(Body, near).motion.velocity[2] < 0);
    try testing.expect(hit(&reg, near, 10, .{ 0, 0, -1 }) != null);
    try testing.expect(!reg.valid(near) and reg.valid(far));
    try testing.expectEqual(1, count(&reg));
}
