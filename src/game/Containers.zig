//! Blocks that hold items: chests and furnaces, keyed by their world position.
//!
//! There are few of them, so all of a world's are kept (and furnaces keep smelting)
//! whether or not their chunk is loaded. They are saved apart from the chunks, in
//! `entities.dat` next to `player.dat`:
//!
//! little endian: "VOXE", u32 version, u32 count, then per container i32 x, y, z, u8 kind
//! (0 chest, 1 furnace), its slots as u16 item, u8 count, u16 durability, and for a
//! furnace f32 burn left, burn total and progress.

const std = @import("std");
const Allocator = std.mem.Allocator;
const BlockId = @import("../world.zig").BlockId;
const item = @import("item.zig");
const ItemId = item.ItemId;
const Stack = item.Stack;
const Inventory = @import("Inventory.zig");
const smelting = @import("smelting.zig");

const Containers = @This();

pub const chest_size = 27;

pub const Kind = enum(u8) {
    chest,
    furnace,

    pub fn of(id: BlockId) ?Kind {
        return switch (id) {
            .chest => .chest,
            .furnace => .furnace,
            else => null,
        };
    }
};

pub const Furnace = struct {
    slots: [3]Stack = @splat(.{}),
    /// seconds the fuel in use keeps burning, out of `burn_total`
    burn_left: f32 = 0,
    burn_total: f32 = 0,
    /// 0..1 of the item being smelted
    progress: f32 = 0,

    pub const input = 0;
    pub const fuel = 1;
    pub const output = 2;

    pub fn burning(self: Furnace) bool {
        return self.burn_left > 0;
    }

    /// What the input smelts into, when there's room for it in the output.
    fn smeltable(self: Furnace) ?ItemId {
        const in = self.slots[input];
        if (in.count == 0) return null;
        const out = smelting.result(in.item) orelse return null;
        return if (self.slots[output].roomFor(out) > 0) out else null;
    }

    /// Lights fuel whenever there's something to smelt and nothing burning, then burns
    /// for `dt` seconds, smelting one input every `smelting.smelt_seconds`. Fuel burns
    /// out even with nothing to smelt; the progress on an item is lost when it can't go on.
    pub fn step(self: *Furnace, dt: f32) void {
        var left = dt;
        while (left > 0) {
            const out = self.smeltable();
            if (self.burn_left <= 0) {
                self.burn_left = 0;
                const f = &self.slots[fuel];
                if (out == null or f.count == 0 or !smelting.isFuel(f.item)) {
                    self.progress = 0;
                    return;
                }
                self.burn_total = smelting.fuelSeconds(f.item);
                self.burn_left = self.burn_total;
                f.count -= 1;
                if (f.count == 0) f.* = .{};
            }
            const id = out orelse {
                self.progress = 0;
                const t = @min(left, self.burn_left);
                self.burn_left -= t;
                left -= t;
                continue;
            };
            const need = (1 - self.progress) * smelting.smelt_seconds;
            const t = @min(left, self.burn_left, need);
            self.burn_left -= t;
            left -= t;
            if (t >= need) {
                self.progress = 0;
                const in = &self.slots[input];
                in.count -= 1;
                if (in.count == 0) in.* = .{};
                const o = &self.slots[output];
                o.* = .{ .item = id, .count = o.count + 1 };
            } else {
                self.progress += t / smelting.smelt_seconds;
            }
        }
    }
};

pub const Entity = union(Kind) {
    chest: [chest_size]Stack,
    furnace: Furnace,

    pub fn init(kind: Kind) Entity {
        return switch (kind) {
            .chest => .{ .chest = @splat(.{}) },
            .furnace => .{ .furnace = .{} },
        };
    }

    pub fn slots(self: *Entity) []Stack {
        return switch (self.*) {
            .chest => |*s| s,
            .furnace => |*f| &f.slots,
        };
    }
};

map: std.AutoHashMapUnmanaged([3]i32, Entity) = .empty,

pub fn deinit(self: *Containers, allocator: Allocator) void {
    self.map.deinit(allocator);
}

pub fn clear(self: *Containers) void {
    self.map.clearRetainingCapacity();
}

pub fn get(self: *Containers, pos: [3]i32) ?*Entity {
    return self.map.getPtr(pos);
}

/// The container of block `id` at `pos`, made empty when there's none of its kind
/// there yet. `id` must be a container block.
pub fn getOrCreate(self: *Containers, allocator: Allocator, pos: [3]i32, id: BlockId) !*Entity {
    const kind = Kind.of(id).?;
    const entry = try self.map.getOrPut(allocator, pos);
    if (!entry.found_existing or entry.value_ptr.* != kind) entry.value_ptr.* = .init(kind);
    return entry.value_ptr;
}

/// An empty container of block `id` at `pos`, replacing whatever was there.
pub fn create(self: *Containers, allocator: Allocator, pos: [3]i32, id: BlockId) !void {
    try self.map.put(allocator, pos, .init(Kind.of(id).?));
}

/// Takes the container at `pos` away, returning it (for its contents).
pub fn remove(self: *Containers, pos: [3]i32) ?Entity {
    const kv = self.map.fetchRemove(pos) orelse return null;
    return kv.value;
}

/// Furnaces burn and smelt for `dt` seconds.
pub fn step(self: *Containers, dt: f32) void {
    var it = self.map.valueIterator();
    while (it.next()) |e| switch (e.*) {
        .furnace => |*f| f.step(dt),
        .chest => {},
    };
}

const magic = "VOXE";
const version = 1;

pub fn encode(self: *const Containers, allocator: Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(allocator, magic);
    try appendInt(allocator, out, u32, version);
    try appendInt(allocator, out, u32, self.map.count());
    var it = self.map.iterator();
    while (it.next()) |entry| {
        for (entry.key_ptr.*) |v| try appendInt(allocator, out, i32, v);
        try appendInt(allocator, out, u8, @backingInt(entry.value_ptr.*));
        for (entry.value_ptr.slots()) |slot| {
            try appendInt(allocator, out, u16, @backingInt(slot.item));
            try appendInt(allocator, out, u8, slot.count);
            try appendInt(allocator, out, u16, slot.durability);
        }
        switch (entry.value_ptr.*) {
            .furnace => |f| for ([_]f32{ f.burn_left, f.burn_total, f.progress }) |v| try appendInt(
                allocator,
                out,
                u32,
                @bitCast(v),
            ),
            .chest => {},
        }
    }
}

/// Replaces every container with those in `data` (from `encode`), returning how many
/// bytes of `data` they took. On error, what was read so far is kept.
pub fn decode(self: *Containers, allocator: Allocator, data: []const u8) !usize {
    self.clear();
    var r: Reader = .{ .data = data };
    if (!std.mem.eql(u8, try r.bytes(magic.len), magic)) return error.BadMagic;
    if (try r.int(u32) != version) return error.UnsupportedVersion;
    const count = try r.int(u32);
    for (0..count) |_| {
        const pos: [3]i32 = .{ try r.int(i32), try r.int(i32), try r.int(i32) };
        const kind = std.enums.fromInt(Kind, try r.int(u8)) orelse return error.UnknownKind;
        var e: Entity = .init(kind);
        for (e.slots()) |*slot| {
            slot.item = @fromBackingInt(@intCast(try r.int(u16)));
            slot.count = try r.int(u8);
            slot.durability = try r.int(u16);
            slot.* = Inventory.sanitized(slot.*);
        }
        switch (e) {
            .furnace => |*f| {
                for ([_]*f32{ &f.burn_left, &f.burn_total, &f.progress }) |v| {
                    const x: f32 = @bitCast(try r.int(u32));
                    v.* = if (std.math.isFinite(x)) @max(x, 0) else 0;
                }
                f.progress = @min(f.progress, 1);
            },
            .chest => {},
        }
        try self.map.put(allocator, pos, e);
    }
    return r.at;
}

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

fn testFurnace(input: Stack, fuel: Stack) Furnace {
    var f: Furnace = .{};
    f.slots[Furnace.input] = input;
    f.slots[Furnace.fuel] = fuel;
    return f;
}

test "a furnace smelts one item per smelt time while its fuel burns" {
    var f = testFurnace(.of(.iron_ore, 3), .of(.coal, 1));
    f.step(smelting.smelt_seconds - 0.5);
    try testing.expectEqual(0, f.slots[Furnace.output].count);
    try testing.expect(f.burning());
    try testing.expectEqual(0, f.slots[Furnace.fuel].count);
    f.step(1);
    try testing.expectEqual(Stack.of(.iron_ingot, 1), f.slots[Furnace.output]);
    try testing.expectEqual(2, f.slots[Furnace.input].count);
    // the rest in one long step; the coal outlasts the ore
    f.step(100);
    try testing.expectEqual(Stack.of(.iron_ingot, 3), f.slots[Furnace.output]);
    try testing.expectEqual(Stack{}, f.slots[Furnace.input]);
    try testing.expectEqual(0, f.progress);
    try testing.expect(!f.burning());
}

test "a furnace needs fuel and something to smelt, and stops when the output is full" {
    var no_fuel = testFurnace(.of(.sand, 3), .{});
    no_fuel.step(30);
    try testing.expectEqual(0, no_fuel.slots[Furnace.output].count);

    var not_fuel = testFurnace(.of(.sand, 3), .of(.dirt, 5));
    not_fuel.step(30);
    try testing.expectEqual(0, not_fuel.slots[Furnace.output].count);
    try testing.expectEqual(5, not_fuel.slots[Furnace.fuel].count);

    // nothing to smelt doesn't light the fuel
    var no_input = testFurnace(.of(.dirt, 3), .of(.coal, 2));
    no_input.step(30);
    try testing.expectEqual(2, no_input.slots[Furnace.fuel].count);

    // sticks burn out after one item, then the next stick is lit
    var sticks = testFurnace(.of(.sand, 5), .of(.stick, 2));
    sticks.step(2 * smelting.fuelSeconds(.stick) + 0.1);
    try testing.expectEqual(Stack.of(.glass, 1), sticks.slots[Furnace.output]);
    try testing.expectEqual(0, sticks.slots[Furnace.fuel].count);

    var full = testFurnace(.of(.sand, 5), .of(.coal, 2));
    full.slots[Furnace.output] = .of(.glass, 63);
    full.step(100);
    try testing.expectEqual(Stack.of(.glass, 64), full.slots[Furnace.output]);
    try testing.expectEqual(4, full.slots[Furnace.input].count);

    var other = testFurnace(.of(.sand, 5), .of(.coal, 2));
    other.slots[Furnace.output] = .of(.stone, 1);
    other.step(100);
    try testing.expectEqual(Stack.of(.stone, 1), other.slots[Furnace.output]);
    try testing.expectEqual(2, other.slots[Furnace.fuel].count);
}

test "containers are created, replaced, removed, and survive encoding" {
    var c: Containers = .{};
    defer c.deinit(testing.allocator);
    const chest = try c.getOrCreate(testing.allocator, .{ 1, -2, 3 }, .chest);
    chest.chest[4] = .of(.coal, 12);
    chest.chest[26] = .{
        .item = .iron_pickaxe,
        .count = 1,
        .durability = 40,
    };
    // the same kind keeps its contents
    try testing.expectEqual(
        Stack.of(.coal, 12),
        (try c.getOrCreate(testing.allocator, .{ 1, -2, 3 }, .chest)).chest[4],
    );
    const furnace = try c.getOrCreate(testing.allocator, .{ -100, 64, 7 }, .furnace);
    furnace.furnace = testFurnace(.of(.iron_ore, 4), .of(.coal, 2));
    c.step(1);

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try c.encode(testing.allocator, &data);

    var loaded: Containers = .{};
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(data.items.len, try loaded.decode(testing.allocator, data.items));
    try testing.expectEqual(2, loaded.map.count());
    try testing.expectEqualDeep(c.get(.{ 1, -2, 3 }).?.*, loaded.get(.{ 1, -2, 3 }).?.*);
    const f = loaded.get(.{ -100, 64, 7 }).?.furnace;
    try testing.expectEqualDeep(furnace.furnace, f);
    try testing.expect(f.burning() and f.progress > 0);

    // a damaged file keeps what was read before the damage
    try testing.expectError(
        error.EndOfData,
        loaded.decode(testing.allocator, data.items[0 .. data.items.len - 3]),
    );
    try testing.expectError(error.BadMagic, loaded.decode(testing.allocator, "nope"));

    // another kind of container replaces it; removing gives the contents back
    _ = try c.getOrCreate(testing.allocator, .{ 1, -2, 3 }, .furnace);
    try testing.expectEqual(Stack{}, c.get(.{ 1, -2, 3 }).?.furnace.slots[0]);
    try testing.expect(c.remove(.{ -100, 64, 7 }) != null);
    try testing.expectEqual(null, c.remove(.{ -100, 64, 7 }));
}

test "unknown items in a saved container are dropped" {
    var c: Containers = .{};
    defer c.deinit(testing.allocator);
    const chest = try c.getOrCreate(testing.allocator, .{ 0, 0, 0 }, .chest);
    chest.chest[0] = .{ .item = @fromBackingInt(@intCast(4000)), .count = 3 };
    chest.chest[1] = .{ .item = .dirt, .count = 200 };
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try c.encode(testing.allocator, &data);
    _ = try c.decode(testing.allocator, data.items);
    try testing.expectEqual(Stack{}, c.get(.{ 0, 0, 0 }).?.chest[0]);
    try testing.expectEqual(Stack.of(.dirt, 64), c.get(.{ 0, 0, 0 }).?.chest[1]);
}
