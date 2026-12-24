//! One chunk's bytes as 8³ bricks, the alternative `zig build bench-storage` compares
//! the octree (src/world/Octree.zig) against. A brick with one value is stored as that
//! value; any other has a palette of its values and an index into it per voxel, 1, 2 or
//! 4 bits wide, or with more than 16 values its plain bytes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Chunk = @import("../world.zig").Chunk;

const Bricks = @This();

pub const Values = [Chunk.volume]u8;
const side = 8;
const per_axis = Chunk.size / side;
const brick_volume = side * side * side;
const brick_count = per_axis * per_axis * per_axis;

const Brick = struct {
    /// where its palette starts in `data`, its indices after that
    at: u16 = 0,
    /// of an index: 0 for a uniform brick, 8 for plain bytes with no palette
    bits: u8 = 0,
    /// the value of a uniform brick, else the values in the palette
    value: u8 = 0,

    fn paletteLen(b: Brick) usize {
        return if (b.bits == 0 or b.bits == 8) 0 else @as(usize, 1) << @intCast(b.bits);
    }

    fn len(b: Brick) usize {
        return b.paletteLen() + brick_volume / 8 * @as(usize, b.bits);
    }
};

bricks: [brick_count]Brick,
data: []u8,

pub fn build(allocator: Allocator, values: *const Values) !Bricks {
    var self: Bricks = .{ .bricks = undefined, .data = &.{} };
    var data: [Chunk.volume]u8 = undefined;
    var used: usize = 0;
    var voxels: [brick_volume]u8 = undefined;
    for (&self.bricks, 0..) |*b, i| {
        const from = Chunk.index(i % per_axis * side, i / (per_axis * per_axis) * side, i / per_axis % per_axis * side);
        for (0..side) |y| for (0..side) |z| {
            voxels[(y * side + z) * side ..][0..side].* = values[from + Chunk.index(0, y, z) ..][0..side].*;
        };
        b.* = pack(&voxels, data[used..]);
        b.at = @intCast(if (b.bits == 0) 0 else used);
        used += b.len();
    }
    self.data = try allocator.dupe(u8, data[0..used]);
    return self;
}

pub fn deinit(self: *Bricks, allocator: Allocator) void {
    allocator.free(self.data);
    self.* = undefined;
}

/// Writes the brick's palette and indices at the start of `out`.
fn pack(voxels: *const [brick_volume]u8, out: []u8) Brick {
    const first = voxels[0];
    if (std.mem.allEqual(u8, voxels, first)) return .{ .value = first };
    var palette: [16]u8 = undefined;
    var count: usize = 0;
    var indices: [brick_volume]u8 = undefined;
    var last: u8 = first;
    var last_index: u8 = 0;
    for (voxels, &indices) |v, *index| {
        if (v != last or count == 0) {
            last = v;
            last_index = @intCast(std.mem.findScalar(u8, palette[0..count], v) orelse blk: {
                if (count == palette.len) {
                    out[0..brick_volume].* = voxels.*;
                    return .{ .bits = 8 };
                }
                palette[count] = v;
                count += 1;
                break :blk count - 1;
            });
        }
        index.* = last_index;
    }
    const b: Brick = .{
        .bits = if (count <= 2) 1 else if (count <= 4) 2 else 4,
        .value = @intCast(count),
    };
    const palette_len = b.paletteLen();
    @memset(out[0..palette_len], 0);
    @memcpy(out[0..count], palette[0..count]);
    const per_byte = 8 / b.bits;
    for (out[palette_len..b.len()], 0..) |*byte, i| {
        byte.* = 0;
        for (indices[i * per_byte ..][0..per_byte], 0..) |index, j| {
            byte.* |= index << @intCast(j * b.bits);
        }
    }
    return b;
}

fn brickOf(x: usize, y: usize, z: usize) usize {
    return x / side + (z / side) * per_axis + (y / side) * per_axis * per_axis;
}

fn voxelOf(x: usize, y: usize, z: usize) usize {
    return x % side + (z % side) * side + (y % side) * side * side;
}

pub fn get(self: *const Bricks, x: usize, y: usize, z: usize) u8 {
    const b = self.bricks[brickOf(x, y, z)];
    if (b.bits == 0) return b.value;
    return self.voxel(b, voxelOf(x, y, z));
}

inline fn voxel(self: *const Bricks, b: Brick, i: usize) u8 {
    if (b.bits == 8) return self.data[b.at + i];
    const bit = i * b.bits;
    const byte = self.data[b.at + b.paletteLen() + bit / 8];
    const mask = (@as(u8, 1) << @intCast(b.bits)) - 1;
    return self.data[b.at + (byte >> @intCast(bit % 8) & mask)];
}

/// A value new to a full palette packs its brick again, wider; nothing gets narrower.
pub fn set(self: *Bricks, allocator: Allocator, x: usize, y: usize, z: usize, value: u8) !void {
    const which = brickOf(x, y, z);
    const b = &self.bricks[which];
    const i = voxelOf(x, y, z);
    if (b.bits == 8) {
        self.data[b.at + i] = value;
        return;
    }
    if (b.bits != 0) {
        const palette = self.data[b.at..][0..b.paletteLen()];
        const index: ?usize = std.mem.findScalar(u8, palette[0..b.value], value) orelse blk: {
            if (b.value == palette.len) break :blk null;
            palette[b.value] = value;
            b.value += 1;
            break :blk @as(usize, b.value) - 1;
        };
        if (index) |n| {
            const bit = i * b.bits;
            const byte = &self.data[b.at + palette.len + bit / 8];
            const shift: u3 = @intCast(bit % 8);
            const mask = (@as(u8, 1) << @intCast(b.bits)) - 1;
            byte.* = byte.* & ~(mask << shift) | @as(u8, @intCast(n)) << shift;
            return;
        }
    } else if (b.value == value) return;

    var voxels: [brick_volume]u8 = undefined;
    for (&voxels, 0..) |*v, j| v.* = if (b.bits == 0) b.value else self.voxel(b.*, j);
    voxels[i] = value;
    var packed_data: [brick_volume]u8 = undefined;
    var new = pack(&voxels, &packed_data);
    const old_len = b.len();
    const new_len = new.len();
    // in place of the old one, the bricks after it moved along
    const at = if (b.bits != 0) b.at else self.data.len;
    const data = try allocator.alloc(u8, self.data.len - old_len + new_len);
    @memcpy(data[0..at], self.data[0..at]);
    @memcpy(data[at..][0..new_len], packed_data[0..new_len]);
    @memcpy(data[at + new_len ..], self.data[at + old_len ..]);
    allocator.free(self.data);
    self.data = data;
    new.at = @intCast(at);
    for (&self.bricks) |*other| if (other.bits != 0 and other.at > at) {
        other.at = @intCast(other.at + new_len - old_len);
    };
    b.* = new;
}

pub fn decode(self: *const Bricks, out: *Values) void {
    for (self.bricks, 0..) |b, i| {
        const from = Chunk.index(i % per_axis * side, i / (per_axis * per_axis) * side, i / per_axis % per_axis * side);
        for (0..side * side) |row| {
            const to = out[from + Chunk.index(0, row / side, row % side) ..][0..side];
            switch (b.bits) {
                0 => @memset(to, b.value),
                8 => to.* = self.data[b.at + row * side ..][0..side].*,
                inline 1, 2, 4 => |bits| {
                    const palette = self.data[b.at..][0 .. 1 << bits];
                    const packed_row = self.data[b.at + palette.len + row * bits ..][0..bits];
                    const word = std.mem.readInt(@Int(.unsigned, 8 * bits), packed_row, .little);
                    inline for (0..side) |x| to[x] = palette[@as(@Int(.unsigned, bits), @truncate(word >> x * bits))];
                },
                else => unreachable,
            }
        }
    }
}

pub fn bytes(self: *const Bricks) usize {
    return @sizeOf(Bricks) + self.data.len;
}

const testing = std.testing;

fn expectSame(values: *const Values, bricks: *const Bricks) !void {
    var decoded: Values = undefined;
    bricks.decode(&decoded);
    try testing.expectEqualSlices(u8, values, &decoded);
    for (0..Chunk.size) |y| for (0..Chunk.size) |z| for (0..Chunk.size) |x| {
        try testing.expectEqual(values[Chunk.index(x, y, z)], bricks.get(x, y, z));
    };
}

test "bricks of any number of values survive building" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var values: Values = undefined;
    for ([_]u8{ 1, 2, 3, 4, 7, 16, 17, 255 }) |count| {
        for (&values) |*v| v.* = random.uintLessThan(u8, count);
        var bricks = try build(testing.allocator, &values);
        defer bricks.deinit(testing.allocator);
        try expectSame(&values, &bricks);
    }
}

test "random edits match the same edits of an array, as the palettes grow" {
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    var values: Values = @splat(1);
    var bricks = try build(testing.allocator, &values);
    defer bricks.deinit(testing.allocator);
    try testing.expectEqual(0, bricks.data.len);
    for (0..20_000) |i| {
        const x = random.uintLessThan(usize, Chunk.size);
        const y = random.uintLessThan(usize, Chunk.size);
        const z = random.uintLessThan(usize, Chunk.size);
        const v = random.uintLessThan(u8, @intCast(2 + i / 500));
        values[Chunk.index(x, y, z)] = v;
        try bricks.set(testing.allocator, x, y, z, v);
        if (i % 2000 == 0) try expectSame(&values, &bricks);
    }
    try expectSame(&values, &bricks);
}
