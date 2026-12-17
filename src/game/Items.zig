//! Dropped items: small spinning blocks (or flat icons, for items that aren't blocks)
//! that fall, slide to a stop and are picked up when the player walks over them.
//! Stepped at the physics rate.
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

const Pos = @Vector(3, f64);

const Items = @This();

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
    /// bottom center
    position: Pos,
    prev_position: Pos,
    velocity: Pos,
    /// seconds since it was dropped
    age: f32 = 0,
    /// seconds after dropping before it can be picked up
    pickup_delay: f32,
};

items: std.ArrayList(Item) = .empty,

pub fn deinit(self: *Items, allocator: Allocator) void {
    self.items.deinit(allocator);
}

pub fn spawn(self: *Items, allocator: Allocator, stack: Stack, position: Pos, velocity: Pos, pickup_delay: f32) !void {
    try self.items.append(allocator, .{
        .stack = stack,
        .position = position,
        .prev_position = position,
        .velocity = velocity,
        .pickup_delay = pickup_delay,
    });
}

/// Advances every item one fixed step. `world.isSolid(x, y, z) bool` and
/// `world.isWater(x, y, z) bool` as for the player.
pub fn step(self: *Items, world: anytype, dt: f64) void {
    var i: usize = 0;
    while (i < self.items.items.len) {
        const item = &self.items.items[i];
        item.age += @floatCast(dt);
        if (item.age > lifetime) {
            _ = self.items.swapRemove(i);
            continue;
        }
        move(item, world, dt);
        i += 1;
    }
}

fn move(item: *Item, world: anytype, dt: f64) void {
    item.prev_position = item.position;
    const p = &item.position;
    const v = &item.velocity;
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
pub fn collect(self: *Items, player: *const Player, inventory: *Inventory) u32 {
    var picked: u32 = 0;
    var i: usize = 0;
    while (i < self.items.items.len) {
        const item = &self.items.items[i];
        if (item.age < item.pickup_delay or !inReach(player, item.position)) {
            i += 1;
            continue;
        }
        const left = inventory.addStack(item.stack);
        picked += item.stack.count - left;
        if (left == 0) {
            _ = self.items.swapRemove(i);
            continue;
        }
        item.stack.count = left;
        i += 1;
    }
    return picked;
}

fn inReach(player: *const Player, p: Pos) bool {
    const d = p - player.position;
    const side = Player.half_width + reach_side;
    return @abs(d[0]) <= side and @abs(d[2]) <= side and
        d[1] >= -reach_vertical and d[1] <= Player.height + reach_vertical;
}

/// Adds the items to `batch` as cubes (or flat icons) relative to `camera`, `alpha` (0..1) of the way
/// from their previous step. `light(item_position) f32` gives each one's brightness.
pub fn draw(self: *const Items, batch: *sprites.Batch, camera: Pos, alpha: f64, light: anytype) void {
    for (self.items.items) |item| {
        const p = item.prev_position + (item.position - item.prev_position) * @as(Pos, @splat(alpha));
        const bob = 0.05 * (1 + @sin(item.age * 2.5));
        const rel: @Vector(3, f32) = @floatCast(p - camera);
        const center = [3]f32{ rel[0], rel[1] + half + bob, rel[2] };
        const brightness = light.at(p);
        if (item.stack.item.block()) |id| {
            const faces = sprites.Faces.of(id).shaded(sprites.face_shade, brightness);
            batch.cube(center, half, item.age * 1.2, faces.layers, faces.colors);
        } else if (item.stack.item.icon()) |tile| {
            batch.flat(center, 1.6 * half, item.age * 1.2, @intFromEnum(tile), sprites.shade(sprites.white, brightness));
        }
    }
}

const magic = "VOXI";
const version = 1;

pub fn encode(self: *const Items, allocator: Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(allocator, magic);
    try appendInt(allocator, out, u32, version);
    try appendInt(allocator, out, u32, @intCast(self.items.items.len));
    for (self.items.items) |item| {
        try appendInt(allocator, out, u16, @intFromEnum(item.stack.item));
        try appendInt(allocator, out, u8, item.stack.count);
        try appendInt(allocator, out, u16, item.stack.durability);
        inline for (0..3) |i| try appendInt(allocator, out, u64, @bitCast(item.position[i]));
        inline for (0..3) |i| try appendInt(allocator, out, u64, @bitCast(item.velocity[i]));
        try appendInt(allocator, out, u32, @bitCast(item.age));
        try appendInt(allocator, out, u32, @bitCast(item.pickup_delay));
    }
}

/// Replaces every item with those in `data` (from `encode`). Unknown items and ones with
/// a position that isn't a number are left out; on error, what was read so far is kept.
pub fn decode(self: *Items, allocator: Allocator, data: []const u8) !void {
    self.items.clearRetainingCapacity();
    var r: Reader = .{ .data = data };
    if (!std.mem.eql(u8, try r.bytes(magic.len), magic)) return error.BadMagic;
    if (try r.int(u32) != version) return error.UnsupportedVersion;
    const count = try r.int(u32);
    for (0..count) |_| {
        var stack: Stack = .{ .item = @enumFromInt(try r.int(u16)) };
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
        try self.items.append(allocator, .{
            .stack = stack,
            .position = position,
            .prev_position = position,
            .velocity = velocity,
            .age = std.math.clamp(age, 0, lifetime),
            .pickup_delay = std.math.clamp(delay, 0, max_pickup_delay),
        });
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

fn simulate(items: *Items, seconds: f64) void {
    const dt = 1.0 / 60.0;
    var t: f64 = 0;
    while (t < seconds) : (t += dt) items.step(TestWorld{}, dt);
}

test "falls, lands and slides to a stop" {
    var items: Items = .{};
    defer items.deinit(testing.allocator);
    try items.spawn(testing.allocator, .of(.dirt, 1), .{ 0.5, 3, 0.5 }, .{ 0, 2, -3 }, 0);
    simulate(&items, 3);
    const item = items.items.items[0];
    try testing.expectEqual(0, item.position[1]);
    try testing.expectApproxEqAbs(0, item.velocity[2], 1e-3);
    try testing.expect(item.position[2] < 0);
}

test "a wall stops it" {
    var items: Items = .{};
    defer items.deinit(testing.allocator);
    try items.spawn(testing.allocator, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 10, 0, 0 }, 0);
    simulate(&items, 1);
    try testing.expect(items.items.items[0].position[0] <= 2 - half);
}

test "sinks slowly in water" {
    var items: Items = .{};
    defer items.deinit(testing.allocator);
    try items.spawn(testing.allocator, .of(.dirt, 1), .{ 0.5, 4.5, 10.5 }, .{ 0, 0, 0 }, 0);
    simulate(&items, 1);
    try testing.expect(items.items.items[0].position[1] > 4.5 - water_sink_speed - 0.01);
    try testing.expect(items.items.items[0].velocity[1] >= -water_sink_speed);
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
    var items: Items = .{};
    defer items.deinit(testing.allocator);
    try items.spawn(testing.allocator, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 0, 0, 0 }, 0);
    items.step(Walled{}, 1.0 / 60.0);
    try testing.expectEqual(1, items.items.items[0].position[1]);
}

test "picked up after the delay, partly when the inventory is nearly full" {
    var items: Items = .{};
    defer items.deinit(testing.allocator);
    var inv: Inventory = .{};
    for (0..Inventory.size - 1) |_| _ = inv.add(.stone, 64);
    _ = inv.add(.sand, 60);
    const player = Player.init(.{ 0.5, 0, 0.5 });
    try items.spawn(testing.allocator, .of(.sand, 10), .{ 1.2, 0, 0.5 }, .{ 0, 0, 0 }, 0.5);
    try items.spawn(testing.allocator, .of(.dirt, 1), .{ 5, 0, 0.5 }, .{ 0, 0, 0 }, 0);

    try testing.expectEqual(0, items.collect(&player, &inv));
    simulate(&items, 0.6);
    try testing.expectEqual(4, items.collect(&player, &inv));
    try testing.expectEqual(2, items.items.items.len);
    try testing.expectEqual(6, items.items.items[0].stack.count);
}

test "disappear after their lifetime" {
    var items: Items = .{};
    defer items.deinit(testing.allocator);
    try items.spawn(testing.allocator, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 0, 0, 0 }, 0);
    items.items.items[0].age = lifetime - 0.001;
    items.step(TestWorld{}, 1.0 / 60.0);
    try testing.expectEqual(0, items.items.items.len);
}

test "survive encoding, leaving out unknown items" {
    var items: Items = .{};
    defer items.deinit(testing.allocator);
    try items.spawn(testing.allocator, .of(.coal, 7), .{ 1.5, 64, -3.25 }, .{ 0.5, 2, 0 }, 0.25);
    try items.spawn(testing.allocator, .{ .item = .iron_pickaxe, .count = 1, .durability = 33 }, .{ -100, 3, 8 }, .{ 0, 0, 0 }, 1.5);
    try items.spawn(testing.allocator, .{ .item = @enumFromInt(4000), .count = 1 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, 0);
    items.items.items[0].age = 12;

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try items.encode(testing.allocator, &data);
    var loaded: Items = .{};
    defer loaded.deinit(testing.allocator);
    try loaded.decode(testing.allocator, data.items);
    try testing.expectEqual(2, loaded.items.items.len);
    try testing.expectEqualDeep(items.items.items[0..2], loaded.items.items);

    try testing.expectError(error.EndOfData, loaded.decode(testing.allocator, data.items[0 .. data.items.len - 3]));
    try testing.expectError(error.BadMagic, loaded.decode(testing.allocator, "nope"));
}
