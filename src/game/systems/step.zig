//! Steps the entities (entities.zig) that are no one's, at the physics rate: running out
//! of time, dropped items falling and furnaces burning. The shades step in Mobs.zig,
//! which keeps their spawning state, and the players in Game.zig.

const std = @import("std");
const entities = @import("../entities.zig");
const Registry = entities.Registry;
const Lifetime = entities.Lifetime;
const Item = entities.Item;
const Furnace = entities.Furnace;
const Items = @import("../Items.zig");
const half = Items.half;

const Pos = @Vector(3, f64);

const gravity = 20.0;
const terminal_speed = 40.0;
const water_gravity = 4.0;
const water_sink_speed = 1.5;
/// how quickly horizontal sliding stops (1/s) on the ground, in water and in the air
const ground_drag = 8.0;
const water_drag = 3.0;
const air_drag = 0.5;

/// One fixed step of all of them. The order matters: replays and joined games count on
/// every step coming out the same. `world` as for `items`.
pub fn all(registry: *Registry, world: anytype, dt: f64) void {
    // first, since a shade going can move a player's body; nothing after adds or
    // removes a body
    expire(registry, @floatCast(dt));
    items(registry, world, dt);
    furnaces(registry, @floatCast(dt));
}

/// Ages every entity with a `Lifetime` by `seconds`, destroying the ones that outlived it.
pub fn expire(registry: *Registry, seconds: f32) void {
    var it = registry.view(.{Lifetime});
    while (it.next()) |e| {
        const life = it.get(Lifetime, e);
        life.age += seconds;
        if (life.expired()) registry.destroy(e);
    }
}

/// Moves every dropped item one fixed step (`expire` ages them). `world.isSolid(x, y, z) bool`
/// and `world.isWater(x, y, z) bool` as for the player.
pub fn items(registry: *Registry, world: anytype, dt: f64) void {
    for (registry.storage(Item).values.items) |*item| move(item, world, dt);
}

fn move(item: *Item, world: anytype, dt: f64) void {
    item.motion.startStep();
    const p = &item.motion.position;
    const v = &item.motion.velocity;
    const cell = floor3(p.* + Pos{ 0, half, 0 });
    // a block placed on top of it pushes it up out of the way
    if (world.isSolid(cell[0], cell[1], cell[2])) {
        p[1] = @as(f64, @floatFromInt(cell[1])) + 1;
        v[1] = 0;
        return;
    }

    const in_water = world.isWater(cell[0], cell[1], cell[2]);
    if (in_water) {
        v[1] = @max(v[1] - water_gravity * dt, -water_sink_speed);
    } else {
        v[1] = @max(v[1] - gravity * dt, -terminal_speed);
    }

    // vertical first, so sideways movement knows whether it is on the ground
    var on_ground = false;
    const new_y = p[1] + v[1] * dt;
    const x = cell[0];
    const z = cell[2];
    if (v[1] < 0 and world.isSolid(x, floorInt(new_y), z)) {
        p[1] = @floor(new_y) + 1;
        v[1] = 0;
        on_ground = true;
    } else if (v[1] > 0 and world.isSolid(x, floorInt(new_y + 2 * half), z)) {
        p[1] = @floor(new_y + 2 * half) - 2 * half;
        v[1] = 0;
    } else {
        p[1] = new_y;
        on_ground = v[1] == 0 and world.isSolid(x, floorInt(p[1] - 0.01), z);
    }

    const drag: f64 = if (on_ground) ground_drag else if (in_water) water_drag else air_drag;
    const keep = @exp(-drag * dt);
    const y = floorInt(p[1] + 0.01);
    inline for (.{ 0, 2 }) |axis| {
        v[axis] *= keep;
        const next = p[axis] + v[axis] * dt;
        const edge = next + std.math.sign(v[axis]) * @as(f64, half);
        var probe = cell;
        probe[axis] = floorInt(edge);
        probe[1] = y;
        if (world.isSolid(probe[0], probe[1], probe[2])) {
            v[axis] = 0;
        } else {
            p[axis] = next;
        }
    }
}

/// Furnaces burn and smelt for `dt` seconds.
pub fn furnaces(registry: *Registry, dt: f32) void {
    for (registry.storage(Furnace).values.items) |*f| f.step(dt);
}

fn floorInt(v: f64) i32 {
    return @intFromFloat(@floor(v));
}

fn floor3(p: Pos) [3]i32 {
    return .{ floorInt(p[0]), floorInt(p[1]), floorInt(p[2]) };
}

/// Solid below y = 0 and at x >= 2; water at y >= 5 for z >= 10.
const TestWorld = struct {
    pub fn isSolid(_: TestWorld, x: i32, y: i32, _: i32) bool {
        return y < 0 or x >= 2;
    }

    pub fn isWater(_: TestWorld, _: i32, y: i32, z: i32) bool {
        return z >= 10 and y >= 0 and y < 5;
    }
};

const testing = std.testing;

fn simulate(reg: *Registry, seconds: f64) void {
    const dt = 1.0 / 60.0;
    var t: f64 = 0;
    while (t < seconds) : (t += dt) {
        expire(reg, dt);
        items(reg, TestWorld{}, dt);
    }
}

test "falls, lands and slides to a stop" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const e = try Items.spawn(&reg, .of(.dirt, 1), .{ 0.5, 3, 0.5 }, .{ 0, 2, -3 }, 0);
    simulate(&reg, 3);
    const item = reg.get(Item, e);
    try testing.expectEqual(0, item.motion.position[1]);
    try testing.expectApproxEqAbs(0, item.motion.velocity[2], 1e-3);
    try testing.expect(item.motion.position[2] < 0);
}

test "a wall stops it" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const e = try Items.spawn(&reg, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 10, 0, 0 }, 0);
    simulate(&reg, 1);
    try testing.expect(reg.get(Item, e).motion.position[0] <= 2 - half);
}

test "sinks slowly in water" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const e = try Items.spawn(&reg, .of(.dirt, 1), .{ 0.5, 4.5, 10.5 }, .{ 0, 0, 0 }, 0);
    simulate(&reg, 1);
    try testing.expect(reg.get(Item, e).motion.position[1] > 4.5 - water_sink_speed - 0.01);
    try testing.expect(reg.get(Item, e).motion.velocity[1] >= -water_sink_speed);
}

test "is pushed up out of a block placed on it" {
    const Walled = struct {
        pub fn isSolid(_: @This(), _: i32, y: i32, _: i32) bool {
            return y < 1;
        }
        pub fn isWater(_: @This(), _: i32, _: i32, _: i32) bool {
            return false;
        }
    };
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const e = try Items.spawn(&reg, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 0, 0, 0 }, 0);
    items(&reg, Walled{}, 1.0 / 60.0);
    try testing.expectEqual(1, reg.get(Item, e).motion.position[1]);
}
