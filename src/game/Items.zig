//! Dropped items: small spinning blocks (or flat icons, for items that aren't blocks)
//! that fall, slide to a stop and are picked up when the player walks over them.
//! Stepped at the physics rate (systems/step.zig) and drawn by systems/draw.zig.
//! Each one is an entity (entities.zig) with an `Item` and a `Lifetime`, whose age also
//! turns and bobs it and starts the pickup delay.
//!
//! Saved in `entities.dat` after the chests and furnaces, little endian: "VOXI",
//! u32 version, u32 count, then per item u16 item, u8 count, u16 durability, f64 x, y, z
//! (position), f64 x, y, z (velocity), f32 age and f32 pickup delay.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Stack = @import("item.zig").Stack;
const ItemId = @import("item.zig").ItemId;
const Inventory = @import("Inventory.zig");
const Player = @import("../Player.zig");
const Motion = @import("../Motion.zig");
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Lifetime = entities.Lifetime;

const Pos = @Vector(3, f64);

/// half the size of the cube drawn
pub const half = 0.125;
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

/// Moves the items within reach of `player` into `inventory`, as many as fit; returns
/// how many were picked up.
pub fn collect(
    registry: *Registry,
    player: *const Player,
    inventory: *Inventory,
    only: ?ItemId,
) u32 {
    var picked: u32 = 0;
    var it = registry.view(.{ Item, Lifetime });
    while (it.next()) |e| {
        const item = it.get(Item, e);
        if (only) |kind| if (item.stack.item != kind) continue;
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

const testing = std.testing;
const step = @import("systems/step.zig");

test "picked up after the delay, partly when the inventory is nearly full" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var inv: Inventory = .{};
    for (0..Inventory.size - 1) |_| _ = inv.add(.stone, 64);
    _ = inv.add(.sand, 60);
    const player = Player.init(.{ 0.5, 0, 0.5 });
    const sand = try spawn(&reg, .of(.sand, 10), .{ 1.2, 0, 0.5 }, .{ 0, 0, 0 }, 0.5);
    _ = try spawn(&reg, .of(.dirt, 1), .{ 5, 0, 0.5 }, .{ 0, 0, 0 }, 0);

    try testing.expectEqual(0, collect(&reg, &player, &inv, null));
    step.expire(&reg, 0.6);
    try testing.expectEqual(4, collect(&reg, &player, &inv, null));
    try testing.expectEqual(2, count(&reg));
    try testing.expectEqual(6, reg.get(Item, sand).stack.count);
}

test "disappear after their lifetime" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    const e = try spawn(&reg, .of(.dirt, 1), .{ 0.5, 0, 0.5 }, .{ 0, 0, 0 }, 0);
    reg.get(Lifetime, e).age = lifetime - 0.001;
    step.expire(&reg, 1.0 / 60.0);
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
