//! A sparse voxel octree of one chunk's bytes (its blocks, or its light): a cube whose
//! voxels all have one value is stored as that value, however large it is; any other is
//! split into 8 half as wide.
//!
//! A `Ref` is a cube: a value with `uniform_bit` set, or the index of a node. Cubes 4 to
//! 32 voxels wide are nodes of 8 refs in `branches`; the smallest, 2 wide, are their 8
//! voxels in `cells`. Children are numbered x + 2z + 4y.
//!
//! An experiment so far (`zig build bench-storage`): the game keeps full arrays.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Chunk = @import("Chunk.zig");

const Octree = @This();

pub const Values = [Chunk.volume]u8;
const Ref = u16;
const Branch = [8]Ref;
const Cell = [8]u8;

const uniform_bit: Ref = 0x8000;
/// ends a free list; no index gets this far
const none: Ref = 0xffff;
/// the root's level; a cube at level k is 2 << k voxels wide, a cell is at level 0
const top = 4;
const max_branches = 1 + 8 + 64 + 512;
const max_cells = 4096;

root: Ref,
branches: std.ArrayList(Branch) = .empty,
cells: std.ArrayList(Cell) = .empty,
/// nodes no longer used, each naming the next: a branch in its first ref, a cell in its
/// first two bytes
free_branch: Ref = none,
free_cell: Ref = none,
free_branches: u16 = 0,
free_cells: u16 = 0,

pub fn initUniform(value: u8) Octree {
    return .{ .root = uniform(value) };
}

/// Takes exactly the memory it needs; edits may take more.
pub fn build(allocator: Allocator, values: *const Values) !Octree {
    var b: Builder = .{ .values = values };
    var self: Octree = .{ .root = b.node(top, 0, 0, 0) };
    errdefer self.deinit(allocator);
    try self.branches.ensureTotalCapacityPrecise(allocator, b.branch_count);
    self.branches.appendSliceAssumeCapacity(b.branches[0..b.branch_count]);
    try self.cells.ensureTotalCapacityPrecise(allocator, b.cell_count);
    self.cells.appendSliceAssumeCapacity(b.cells[0..b.cell_count]);
    return self;
}

pub fn deinit(self: *Octree, allocator: Allocator) void {
    self.branches.deinit(allocator);
    self.cells.deinit(allocator);
    self.* = undefined;
}

const Builder = struct {
    values: *const Values,
    branches: [max_branches]Branch = undefined,
    cells: [max_cells]Cell = undefined,
    branch_count: u16 = 0,
    cell_count: u16 = 0,

    /// The cube at `level` whose lowest corner is (x, y, z).
    fn node(b: *Builder, level: u3, x: usize, y: usize, z: usize) Ref {
        if (level == 0) {
            const i = Chunk.index(x, y, z);
            const up = Chunk.size * Chunk.size;
            const cell: Cell = b.values[i..][0..2].* ++ b.values[i + Chunk.size ..][0..2].* ++
                b.values[i + up ..][0..2].* ++ b.values[i + up + Chunk.size ..][0..2].*;
            if (cellValue(cell)) |v| return uniform(v);
            b.cells[b.cell_count] = cell;
            b.cell_count += 1;
            return b.cell_count - 1;
        }
        const half = @as(usize, 1) << level;
        var refs: Branch = undefined;
        for (&refs, 0..) |*ref, i| ref.* = b.node(
            level - 1,
            x + half * (i & 1),
            y + half * (i >> 2),
            z + half * (i >> 1 & 1),
        );
        if (branchValue(refs)) |ref| return ref;
        b.branches[b.branch_count] = refs;
        b.branch_count += 1;
        return b.branch_count - 1;
    }
};

pub fn get(self: *const Octree, x: usize, y: usize, z: usize) u8 {
    var ref = self.root;
    var level: u3 = top;
    while (true) : (level -= 1) {
        if (ref & uniform_bit != 0) return @truncate(ref);
        const i = child(level, x, y, z);
        if (level == 0) return self.cells.items[ref][i];
        ref = self.branches.items[ref][i];
    }
}

/// Splits the cubes the voxel is in as needed, and joins those that become uniform.
/// On error nothing has changed.
pub fn set(self: *Octree, allocator: Allocator, x: usize, y: usize, z: usize, value: u8) !void {
    // the nodes to add, all allocated before anything changes
    var ref = self.root;
    var level: u3 = top;
    while (true) : (level -= 1) {
        if (ref & uniform_bit != 0) {
            if (ref == uniform(value)) return;
            try self.branches.ensureUnusedCapacity(allocator, @as(u16, level) -| self.free_branches);
            try self.cells.ensureUnusedCapacity(allocator, @as(u16, 1) -| self.free_cells);
            break;
        }
        if (level == 0) break;
        ref = self.branches.items[ref][child(level, x, y, z)];
    }
    self.root = self.setIn(self.root, top, x, y, z, value);
}

/// The cube `ref` with the voxel set.
fn setIn(self: *Octree, ref: Ref, level: u3, x: usize, y: usize, z: usize, value: u8) Ref {
    if (ref == uniform(value)) return ref;
    const i = child(level, x, y, z);
    if (level == 0) {
        const at = if (ref & uniform_bit != 0) self.addCell(@splat(@truncate(ref))) else ref;
        const cell = &self.cells.items[at];
        cell[i] = value;
        const all = cellValue(cell.*) orelse return at;
        std.mem.writeInt(u16, cell[0..2], self.free_cell, .little);
        self.free_cell = at;
        self.free_cells += 1;
        return uniform(all);
    }
    const at = if (ref & uniform_bit != 0) self.addBranch(@splat(ref)) else ref;
    const new = self.setIn(self.branches.items[at][i], level - 1, x, y, z, value);
    const refs = &self.branches.items[at];
    refs[i] = new;
    const all = branchValue(refs.*) orelse return at;
    refs[0] = self.free_branch;
    self.free_branch = at;
    self.free_branches += 1;
    return all;
}

fn addBranch(self: *Octree, refs: Branch) Ref {
    if (self.free_branch == none) {
        self.branches.appendAssumeCapacity(refs);
        return @intCast(self.branches.items.len - 1);
    }
    const at = self.free_branch;
    self.free_branch = self.branches.items[at][0];
    self.free_branches -= 1;
    self.branches.items[at] = refs;
    return at;
}

fn addCell(self: *Octree, cell: Cell) Ref {
    if (self.free_cell == none) {
        self.cells.appendAssumeCapacity(cell);
        return @intCast(self.cells.items.len - 1);
    }
    const at = self.free_cell;
    self.free_cell = std.mem.readInt(u16, self.cells.items[at][0..2], .little);
    self.free_cells -= 1;
    self.cells.items[at] = cell;
    return at;
}

pub fn decode(self: *const Octree, out: *Values) void {
    self.decodeNode(out, self.root, top, 0);
}

/// Writes the cube at `level` whose lowest corner has index `at` in `out`.
fn decodeNode(self: *const Octree, out: *Values, ref: Ref, level: u3, at: usize) void {
    const up = Chunk.size * Chunk.size;
    if (ref & uniform_bit != 0) {
        const width = @as(usize, 2) << level;
        for (0..width) |y| {
            for (0..width) |z| @memset(out[at + y * up + z * Chunk.size ..][0..width], @truncate(ref));
        }
        return;
    }
    if (level == 0) {
        const cell = &self.cells.items[ref];
        out[at..][0..2].* = cell[0..2].*;
        out[at + Chunk.size ..][0..2].* = cell[2..4].*;
        out[at + up ..][0..2].* = cell[4..6].*;
        out[at + up + Chunk.size ..][0..2].* = cell[6..8].*;
        return;
    }
    const half = @as(usize, 1) << level;
    for (self.branches.items[ref], 0..) |r, i| {
        self.decodeNode(out, r, level - 1, at + Chunk.index(half * (i & 1), half * (i >> 2), half * (i >> 1 & 1)));
    }
}

/// The memory it takes, with what edits left unused.
pub fn bytes(self: *const Octree) usize {
    return @sizeOf(Octree) + self.branches.capacity * @sizeOf(Branch) + self.cells.capacity * @sizeOf(Cell);
}

fn uniform(value: u8) Ref {
    return uniform_bit | value;
}

/// Which child of a cube at `level` the voxel is in.
fn child(level: u3, x: usize, y: usize, z: usize) usize {
    return (x >> level & 1) | (z >> level & 1) << 1 | (y >> level & 1) << 2;
}

/// The value of all of its voxels, or null when they differ.
fn cellValue(cell: Cell) ?u8 {
    return if (@as(u64, @bitCast(cell)) == @as(u64, cell[0]) * 0x0101010101010101) cell[0] else null;
}

/// The one uniform ref all of them are, or null.
fn branchValue(refs: Branch) ?Ref {
    if (refs[0] & uniform_bit == 0) return null;
    return for (refs[1..]) |r| {
        if (r != refs[0]) break null;
    } else refs[0];
}

const testing = std.testing;

fn expectSame(values: *const Values, tree: *const Octree) !void {
    var decoded: Values = undefined;
    tree.decode(&decoded);
    try testing.expectEqualSlices(u8, values, &decoded);
    for (0..Chunk.size) |y| for (0..Chunk.size) |z| for (0..Chunk.size) |x| {
        try testing.expectEqual(values[Chunk.index(x, y, z)], tree.get(x, y, z));
    };
}

test "a uniform octree is one ref, until a voxel in it differs" {
    var tree: Octree = .initUniform(3);
    defer tree.deinit(testing.allocator);
    var values: Values = @splat(3);
    try expectSame(&values, &tree);
    try tree.set(testing.allocator, 31, 0, 17, 3);
    try testing.expectEqual(0, tree.branches.items.len);

    try tree.set(testing.allocator, 31, 0, 17, 9);
    values[Chunk.index(31, 0, 17)] = 9;
    try expectSame(&values, &tree);
    // one node per level
    try testing.expectEqual(4, tree.branches.items.len);
    try testing.expectEqual(1, tree.cells.items.len);

    // set back, it is one ref again, and its nodes are used again
    try tree.set(testing.allocator, 31, 0, 17, 3);
    try testing.expectEqual(uniform(3), tree.root);
    try tree.set(testing.allocator, 0, 30, 2, 7);
    try testing.expectEqual(4, tree.branches.items.len);
    try testing.expectEqual(1, tree.cells.items.len);
}

test "layers, noise and what lies between survive building" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var values: Values = undefined;
    for ([_]u8{ 0, 1, 40, 100 }) |percent| {
        for (&values, 0..) |*v, i| {
            v.* = if (i < Chunk.volume / 2) 5 else 0;
            if (random.uintLessThan(u8, 100) < percent) v.* = random.int(u8);
        }
        var tree = try build(testing.allocator, &values);
        defer tree.deinit(testing.allocator);
        try expectSame(&values, &tree);
    }
}

test "random edits match the same edits of an array" {
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    var values: Values = @splat(1);
    var tree = try build(testing.allocator, &values);
    defer tree.deinit(testing.allocator);
    // few values in a corner, so cubes join again too
    for (0..20_000) |i| {
        const span: usize = if (i % 2 == 0) 4 else Chunk.size;
        const x = random.uintLessThan(usize, span);
        const y = random.uintLessThan(usize, span);
        const z = random.uintLessThan(usize, span);
        const v = random.uintLessThan(u8, 2);
        values[Chunk.index(x, y, z)] = v;
        try tree.set(testing.allocator, x, y, z, v);
    }
    try expectSame(&values, &tree);
    for (&values, 0..) |*v, i| {
        v.* = 6;
        try tree.set(testing.allocator, i % 32, i / 1024, i / 32 % 32, 6);
    }
    try testing.expectEqual(uniform(6), tree.root);
    try testing.expectEqual(tree.branches.items.len, tree.free_branches);
    try testing.expectEqual(tree.cells.items.len, tree.free_cells);
}

test "an edit without the memory for it changes nothing" {
    var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1 });
    var tree: Octree = .initUniform(3);
    defer tree.deinit(failing.allocator());
    try testing.expectError(error.OutOfMemory, tree.set(failing.allocator(), 1, 2, 3, 4));
    const values: Values = @splat(3);
    try expectSame(&values, &tree);
}
