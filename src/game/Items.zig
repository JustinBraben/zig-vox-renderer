//! Dropped items: small spinning blocks (or flat icons, for items that aren't blocks)
//! that fall, slide to a stop and are picked up when the player walks over them.
//! Stepped at the physics rate. Each one is an entity (entities.zig) with an `Item` and
//! a `Lifetime`, whose age also turns and bobs it and starts the pickup delay.
//!
//! Saved in `entities.dat` after the chests and furnaces, little endian: "VOXI",
//! u32 version, u32 count, then per item u16 item, u8 count, u16 durability, f64 x, y, z
//! (position), f64 x, y, z (velocity), f32 age and f32 pickup delay.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Stack = @import("item.zig").Stack;
const Inventory = @import("Inventory.zig");
const sprites = @import("../gfx.zig").sprites;
const Player = @import("../Player.zig");
const Motion = @import("../Motion.zig");
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Lifetime = entities.Lifetime;

const Pos = @Vector(3, f64);

/// half the size of the cube drawn
pub const half = 0.125;
const gravity = 20.0;
const terminal_speed = 40.0;
const water_gravity = 4.0;
const water_sink_speed = 1.5;
/// how quickly horizontal sliding stops (1/s) on the ground, in water and in the air
const ground_drag = 8.0;
const water_drag = 3.0;
const air_drag = 0.5;
/// seconds until an item disappears
pub const lifetime = 300;
/// how much farther than the player's box items are picked up from, sideways and vertically
const reach_side = 1.0;
const reach_vertical = 1.0;

pub const Item = struct {
    stack: Stack,
    /// position: the bottom center
    motion: Motion,
    /// seconds after dropping before it can be picked up
    pickup_delay: f32,
};

pub fn spawn(
    registry: *Registry,
    stack: Stack,
    position: Pos,
    velocity: Pos,
    pickup_delay: f32,
) !Entity {
    const e = try registry.create();
    errdefer registry.destroy(e);
    _ = try registry.emplace(Item, e, .{
        .stack = stack,
        .motion = .init(position, velocity),
        .pickup_delay = pickup_delay,
    });
    _ = try registry.emplace(Lifetime, e, .{ .max = lifetime });
    return e;
}

/// How many dropped items there are.
pub fn count(registry: *const Registry) usize {
    return registry.len(Item);
}

/// Takes away every dropped item.
pub fn clear(registry: *Registry) void {
    var it = registry.view(.{Item});
    while (it.next()) |e| registry.destroy(e);
}

/// Moves every item one fixed step (`entities.expire` ages them). `world.isSolid(x, y, z) bool`
/// and `world.isWater(x, y, z) bool` as for the player.
pub fn step(registry: *Registry, world: anytype, dt: f64) void {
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

/// Moves the items within reach of `player` into `inventory`, as many as fit; returns
/// how many were picked up.
pub fn collect(registry: *Registry, player: *const Player, inventory: *Inventory) u32 {
    var picked: u32 = 0;
    var it = registry.view(.{ Item, Lifetime });
    while (it.next()) |e| {
        const item = it.get(Item, e);
        const age = it.get(Lifetime, e).age;
        if (age < item.pickup_delay or !inReach(player, item.motion.position)) continue;
        const left = inventory.addStack(item.stack);
        picked += item.stack.count - left;
        if (left == 0) {
            registry.destroy(e);
        } else {
            item.stack.count = left;
        }
    }
    return picked;
}

fn inReach(player: *const Player, p: Pos) bool {
    const d = p - player.motion.position;
    const side = Player.half_width + reach_side;
    return @abs(d[0]) <= side and @abs(d[2]) <= side and
        d[1] >= -reach_vertical and d[1] <= Player.height + reach_vertical;
}

/// Adds the items to `batch` as cubes (or flat icons) relative to `camera`, `alpha` (0..1) of the way
/// from their previous step. `light(item_position) f32` gives each one's brightness.
pub fn draw(
    registry: *const Registry,
    batch: *sprites.Batch,
    camera: Pos,
    alpha: f64,
    light: anytype,
) void {
    const items = registry.storageConst(Item);
    const lives = registry.storageConst(Lifetime);
    for (items.entities.items, items.values.items) |e, item| {
        const age = lives.getConst(e).?.age;
        const p = item.motion.interpolated(alpha);
        const bob = 0.05 * (1 + @sin(age * 2.5));
        const rel: @Vector(3, f32) = @floatCast(p - camera);
        const center = [3]f32{ rel[0], rel[1] + half + bob, rel[2] };
        const brightness = light.at(p);
        if (item.stack.item.block()) |id| {
            const faces = sprites.Faces.of(id).shaded(sprites.face_shade, brightness);
            if (id.isPlant()) {
                batch.flat(center, 1.6 * half, age * 1.2, faces.layers[0], faces.colors[2]);
            } else {
                batch.blockCube(id, center, half, age * 1.2, faces.layers, faces.colors);
            }
        } else if (item.stack.item.icon()) |tile| {
            batch.flat(
                center,
                1.6 * half,
                age * 1.2,
                @backingInt(tile),
                sprites.shade(sprites.white, brightness),
            );
        }
    }
}

const magic = "VOXI";
const version = 1;

pub fn encode(registry: *const Registry, allocator: Allocator, out: *std.ArrayList(u8)) !void {
    const items = registry.storageConst(Item);
    const lives = registry.storageConst(Lifetime);
    try out.appendSlice(allocator, magic);
    try appendInt(allocator, out, u32, version);
    try appendInt(allocator, out, u32, @intCast(items.len()));
    for (items.entities.items, items.values.items) |e, item| {
        try appendInt(allocator, out, u16, @backingInt(item.stack.item));
        try appendInt(allocator, out, u8, item.stack.count);
        try appendInt(allocator, out, u16, item.stack.durability);
        inline for (0..3) |i| try appendInt(allocator, out, u64, @bitCast(item.motion.position[i]));
        inline for (0..3) |i| try appendInt(allocator, out, u64, @bitCast(item.motion.velocity[i]));
        try appendInt(allocator, out, u32, @bitCast(lives.getConst(e).?.age));
        try appendInt(allocator, out, u32, @bitCast(item.pickup_delay));
    }
}

/// Replaces every item with those in `data` (from `encode`). Unknown items and ones with
/// a position that isn't a number are left out; on error, what was read so far is kept.
pub fn decode(registry: *Registry, data: []const u8) !void {
    clear(registry);
    var r: Reader = .{ .data = data };
    if (!std.mem.eql(u8, try r.bytes(magic.len), magic)) return error.BadMagic;
    if (try r.int(u32) != version) return error.UnsupportedVersion;
    const saved = try r.int(u32);
    for (0..saved) |_| {
        var stack: Stack = .{ .item = @fromBackingInt(@intCast(try r.int(u16))) };
        stack.count = try r.int(u8);
        stack.durability = try r.int(u16);
        var position: Pos = undefined;
        var velocity: Pos = undefined;
        inline for (0..3) |i| position[i] = @bitCast(try r.int(u64));
        inline for (0..3) |i| velocity[i] = @bitCast(try r.int(u64));
        const age: f32 = @bitCast(try r.int(u32));
        const delay: f32 = @bitCast(try r.int(u32));
        stack = Inventory.sanitized(stack);
        if (stack.count == 0) continue;
        var finite = std.math.isFinite(age) and std.math.isFinite(delay);
        inline for (0..3) |i| finite = finite and std.math.isFinite(position[i]) and std.math.isFinite(velocity[i]);
        if (!finite) continue;
        const e = try spawn(
            registry,
            stack,
            position,
            velocity,
            std.math.clamp(delay, 0, max_pickup_delay),
        );
        registry.get(Lifetime, e).age = std.math.clamp(age, 0, lifetime);
    }
}

/// longest pickup delay a saved item keeps
const max_pickup_delay = 5;

fn appendInt(allocator: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

const Reader = struct {
    data: []const u8,
    at: usize = 0,

    fn bytes(r: *Reader, n: usize) ![]const u8 {
        if (r.data.len - r.at < n) return error.EndOfData;
        defer r.at += n;
        return r.data[r.at..][0..n];
    }

    fn int(r: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try r.bytes(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};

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
        entities.expire(reg, dt);
        step(reg, TestWorld{}, dt);
    }
}

test "falls, lands and slides to a stop" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const e = try spawn(&reg, .of(.dirt, 1), .{ 0.5, 3, 0.5 }, .{ 0, 2, -3 }, 0);
    simulate(&reg, 3);
    const item = reg.get(Item, e);
    try testing.expectEqual(0, item.motion.position[1]);
    try testing.expectApproxEqAbs(0, item.motion.velocity[2], 1e-3);
    try testing.expect(item.motion.position[2] < 0);
}

test "a wall stops it" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const e = try spawn(&reg, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 10, 0, 0 }, 0);
    simulate(&reg, 1);
    try testing.expect(reg.get(Item, e).motion.position[0] <= 2 - half);
}

test "sinks slowly in water" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const e = try spawn(&reg, .of(.dirt, 1), .{ 0.5, 4.5, 10.5 }, .{ 0, 0, 0 }, 0);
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
    const e = try spawn(&reg, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 0, 0, 0 }, 0);
    step(&reg, Walled{}, 1.0 / 60.0);
    try testing.expectEqual(1, reg.get(Item, e).motion.position[1]);
}

test "picked up after the delay, partly when the inventory is nearly full" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var inv: Inventory = .{};
    for (0..Inventory.size - 1) |_| _ = inv.add(.stone, 64);
    _ = inv.add(.sand, 60);
    const player = Player.init(.{ 0.5, 0, 0.5 });
    const sand = try spawn(&reg, .of(.sand, 10), .{ 1.2, 0, 0.5 }, .{ 0, 0, 0 }, 0.5);
    _ = try spawn(&reg, .of(.dirt, 1), .{ 5, 0, 0.5 }, .{ 0, 0, 0 }, 0);

    try testing.expectEqual(0, collect(&reg, &player, &inv));
    simulate(&reg, 0.6);
    try testing.expectEqual(4, collect(&reg, &player, &inv));
    try testing.expectEqual(2, count(&reg));
    try testing.expectEqual(6, reg.get(Item, sand).stack.count);
}

test "disappear after their lifetime" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const e = try spawn(&reg, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 0, 0, 0 }, 0);
    reg.get(Lifetime, e).age = lifetime - 0.001;
    entities.expire(&reg, 1.0 / 60.0);
    try testing.expectEqual(0, count(&reg));
    try testing.expect(!reg.valid(e));
}

test "survive encoding, leaving out unknown items" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const coal = try spawn(&reg, .of(.coal, 7), .{ 1.5, 64, -3.25 }, .{ 0.5, 2, 0 }, 0.25);
    _ = try spawn(
        &reg,
        .{
            .item = .iron_pickaxe,
            .count = 1,
            .durability = 33,
        },
        .{ -100, 3, 8 },
        .{ 0, 0, 0 },
        1.5,
    );
    _ = try spawn(
        &reg,
        .{ .item = @fromBackingInt(@intCast(4000)), .count = 1 },
        .{ 0, 0, 0 },
        .{ 0, 0, 0 },
        0,
    );
    reg.get(Lifetime, coal).age = 12;

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try encode(&reg, testing.allocator, &data);
    var loaded: Registry = .init(testing.allocator);
    defer loaded.deinit();
    try decode(&loaded, data.items);
    try testing.expectEqual(2, count(&loaded));
    try testing.expectEqualDeep(
        reg.storage(Item).values.items[0..2],
        loaded.storage(Item).values.items,
    );
    try testing.expectEqual(12, loaded.get(Lifetime, loaded.storage(Item).entities.items[0]).age);

    try testing.expectError(error.EndOfData, decode(&loaded, data.items[0 .. data.items.len - 3]));
    try testing.expectError(error.BadMagic, decode(&loaded, "nope"));
}
