//! Blocks that hold items: chests and furnaces. Each is an entity (entities.zig) with
//! a `Chest` or a `Furnace`; this keeps the entity of each by its block position.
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

const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;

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

/// A chest's contents, as a component (entities.zig).
pub const Chest = struct {
    slots: [chest_size]Stack = @splat(.{}),
};

/// the entity of each container, by block position
map: std.AutoHashMapUnmanaged([3]i32, Entity) = .empty,

pub fn deinit(self: *Containers, allocator: Allocator) void {
    self.map.deinit(allocator);
}

/// Destroys every container.
pub fn clear(self: *Containers, registry: *Registry) void {
    var it = self.map.valueIterator();
    while (it.next()) |e| registry.destroy(e.*);
    self.map.clearRetainingCapacity();
}

/// Forgets every container without destroying them, for when the whole registry was
/// cleared.
pub fn forget(self: *Containers) void {
    self.map.clearRetainingCapacity();
}

/// The container at `pos`, if there is one.
pub fn get(self: *const Containers, pos: [3]i32) ?Entity {
    return self.map.get(pos);
}

/// Whether container `e` is a chest or a furnace.
pub fn kindOf(registry: *const Registry, e: Entity) Kind {
    return if (registry.has(Furnace, e)) .furnace else .chest;
}

/// The slots of container `e`.
pub fn slots(registry: *Registry, e: Entity) []Stack {
    if (registry.tryGet(Furnace, e)) |f| return &f.slots;
    return &registry.get(Chest, e).slots;
}

fn slotsConst(registry: *const Registry, e: Entity) []const Stack {
    if (registry.storageConst(Furnace).getConst(e)) |f| return &f.slots;
    return &registry.storageConst(Chest).getConst(e).?.slots;
}

/// The container of block `id` at `pos`, made empty when there's none of its kind
/// there yet. `id` must be a container block.
pub fn getOrCreate(self: *Containers, registry: *Registry, pos: [3]i32, id: BlockId) !Entity {
    const kind = Kind.of(id).?;
    if (self.map.get(pos)) |e| {
        if (kindOf(registry, e) == kind) return e;
    }
    return self.put(registry, pos, kind);
}

/// An empty container of block `id` at `pos`, replacing whatever was there.
pub fn create(self: *Containers, registry: *Registry, pos: [3]i32, id: BlockId) !void {
    _ = try self.put(registry, pos, Kind.of(id).?);
}

/// A new empty container of `kind` at `pos`, destroying the one that was there.
fn put(self: *Containers, registry: *Registry, pos: [3]i32, kind: Kind) !Entity {
    try self.map.ensureUnusedCapacity(registry.allocator, 1);
    const e = try registry.create();
    errdefer registry.destroy(e);
    switch (kind) {
        .chest => _ = try registry.emplace(Chest, e, .{}),
        .furnace => _ = try registry.emplace(Furnace, e, .{}),
    }
    const entry = self.map.getOrPutAssumeCapacity(pos);
    if (entry.found_existing) registry.destroy(entry.value_ptr.*);
    entry.value_ptr.* = e;
    return e;
}

/// Takes the container at `pos` out of the map and returns it, for its contents; the
/// caller destroys it.
pub fn take(self: *Containers, pos: [3]i32) ?Entity {
    const kv = self.map.fetchRemove(pos) orelse return null;
    return kv.value;
}

/// Furnaces burn and smelt for `dt` seconds.
pub fn step(registry: *Registry, dt: f32) void {
    for (registry.storage(Furnace).values.items) |*f| f.step(dt);
}

const magic = "VOXE";
const version = 1;

pub fn encode(
    self: *const Containers,
    registry: *const Registry,
    allocator: Allocator,
    out: *std.ArrayList(u8),
) !void {
    try out.appendSlice(allocator, magic);
    try appendInt(allocator, out, u32, version);
    try appendInt(allocator, out, u32, self.map.count());
    var it = self.map.iterator();
    while (it.next()) |entry| {
        const e = entry.value_ptr.*;
        for (entry.key_ptr.*) |v| try appendInt(allocator, out, i32, v);
        try appendInt(allocator, out, u8, @backingInt(kindOf(registry, e)));
        for (slotsConst(registry, e)) |slot| {
            try appendInt(allocator, out, u16, @backingInt(slot.item));
            try appendInt(allocator, out, u8, slot.count);
            try appendInt(allocator, out, u16, slot.durability);
        }
        if (registry.storageConst(Furnace).getConst(e)) |f| {
            for ([_]f32{ f.burn_left, f.burn_total, f.progress }) |v| try appendInt(
                allocator,
                out,
                u32,
                @bitCast(v),
            );
        }
    }
}

/// Replaces every container with those in `data` (from `encode`), returning how many
/// bytes of `data` they took. On error, what was read so far is kept.
pub fn decode(self: *Containers, registry: *Registry, data: []const u8) !usize {
    self.clear(registry);
    var r: Reader = .{ .data = data };
    if (!std.mem.eql(u8, try r.bytes(magic.len), magic)) return error.BadMagic;
    if (try r.int(u32) != version) return error.UnsupportedVersion;
    const count = try r.int(u32);
    for (0..count) |_| {
        const pos: [3]i32 = .{ try r.int(i32), try r.int(i32), try r.int(i32) };
        const kind = std.enums.fromInt(Kind, try r.int(u8)) orelse return error.UnknownKind;
        // read it whole before making it, so a damaged one isn't kept
        var chest: Chest = .{};
        var furnace: Furnace = .{};
        const read = switch (kind) {
            .chest => &chest.slots,
            .furnace => &furnace.slots,
        };
        for (read) |*slot| {
            slot.item = @fromBackingInt(@intCast(try r.int(u16)));
            slot.count = try r.int(u8);
            slot.durability = try r.int(u16);
            slot.* = Inventory.sanitized(slot.*);
        }
        if (kind == .furnace) {
            for ([_]*f32{ &furnace.burn_left, &furnace.burn_total, &furnace.progress }) |v| {
                const x: f32 = @bitCast(try r.int(u32));
                v.* = if (std.math.isFinite(x)) @max(x, 0) else 0;
            }
            furnace.progress = @min(furnace.progress, 1);
        }
        const e = try self.put(registry, pos, kind);
        switch (kind) {
            .chest => registry.get(Chest, e).* = chest,
            .furnace => registry.get(Furnace, e).* = furnace,
        }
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
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var c: Containers = .{};
    defer c.deinit(testing.allocator);
    const chest = try c.getOrCreate(&reg, .{ 1, -2, 3 }, .chest);
    reg.get(Chest, chest).slots[4] = .of(.coal, 12);
    reg.get(Chest, chest).slots[26] = .{
        .item = .iron_pickaxe,
        .count = 1,
        .durability = 40,
    };
    // the same kind keeps its contents
    try testing.expect(chest.eql(try c.getOrCreate(&reg, .{ 1, -2, 3 }, .chest)));
    try testing.expectEqual(Stack.of(.coal, 12), slots(&reg, chest)[4]);
    const furnace = try c.getOrCreate(&reg, .{ -100, 64, 7 }, .furnace);
    reg.get(Furnace, furnace).* = testFurnace(.of(.iron_ore, 4), .of(.coal, 2));
    step(&reg, 1);

    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try c.encode(&reg, testing.allocator, &data);

    var loaded_reg: Registry = .init(testing.allocator);
    defer loaded_reg.deinit();
    var loaded: Containers = .{};
    defer loaded.deinit(testing.allocator);
    try testing.expectEqual(data.items.len, try loaded.decode(&loaded_reg, data.items));
    try testing.expectEqual(2, loaded.map.count());
    try testing.expectEqual(2, loaded_reg.alive());
    try testing.expectEqualDeep(
        reg.get(Chest, chest).*,
        loaded_reg.get(Chest, loaded.get(.{ 1, -2, 3 }).?).*,
    );
    const f = loaded_reg.get(Furnace, loaded.get(.{ -100, 64, 7 }).?).*;
    try testing.expectEqualDeep(reg.get(Furnace, furnace).*, f);
    try testing.expect(f.burning() and f.progress > 0);

    // a damaged file keeps what was read before the damage
    try testing.expectError(
        error.EndOfData,
        loaded.decode(&loaded_reg, data.items[0 .. data.items.len - 3]),
    );
    try testing.expectEqual(1, loaded.map.count());
    try testing.expectEqual(1, loaded_reg.alive());
    try testing.expectError(error.BadMagic, loaded.decode(&loaded_reg, "nope"));
    try testing.expectEqual(0, loaded_reg.alive());

    // another kind of container replaces it, and the old one is gone
    const replaced = try c.getOrCreate(&reg, .{ 1, -2, 3 }, .furnace);
    try testing.expect(!reg.valid(chest));
    try testing.expectEqual(Stack{}, reg.get(Furnace, replaced).slots[0]);
    try testing.expectEqual(2, reg.alive());
    // taking one out gives it back for its contents
    try testing.expect(furnace.eql(c.take(.{ -100, 64, 7 }).?));
    try testing.expectEqual(null, c.take(.{ -100, 64, 7 }));
    reg.destroy(furnace);
    c.clear(&reg);
    try testing.expectEqual(0, reg.alive());
}

test "unknown items in a saved container are dropped" {
    var reg: Registry = .init(testing.allocator);
    defer reg.deinit();
    var c: Containers = .{};
    defer c.deinit(testing.allocator);
    const chest = try c.getOrCreate(&reg, .{ 0, 0, 0 }, .chest);
    slots(&reg, chest)[0] = .{ .item = @fromBackingInt(@intCast(4000)), .count = 3 };
    slots(&reg, chest)[1] = .{ .item = .dirt, .count = 200 };
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try c.encode(&reg, testing.allocator, &data);
    _ = try c.decode(&reg, data.items);
    const loaded = slots(&reg, c.get(.{ 0, 0, 0 }).?);
    try testing.expectEqual(Stack{}, loaded[0]);
    try testing.expectEqual(Stack.of(.dirt, 64), loaded[1]);
}
