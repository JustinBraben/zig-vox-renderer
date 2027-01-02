//! Finds a way from one block to another for a body the player's size, with A* over the
//! blocks its feet can be in. Walking and flying are the same search with other moves
//! (`Mode`): a walker steps up one block, drops down a few and swims; a flyer goes any
//! way there is room.
//!
//! A search looks at a set number of blocks and never at the clock, so the same world
//! always gives the same way. What isn't loaded is unknown, and no way leads through
//! it. When the goal isn't found, the result is the way to the closest place there is.
//!
//! `world` is anything with `getBlock(x, y, z) ?BlockId`, null where nothing is loaded.

const std = @import("std");
const math = @import("../math.zig");
const world_mod = @import("../world.zig");
const raycast = world_mod.raycast;
const BlockId = world_mod.BlockId;
const Player = @import("../Player.zig");
const Allocator = std.mem.Allocator;
const Pos = @Vector(3, f64);

pub const Cell = [3]i32;

pub const Mode = enum { walk, fly };

/// the deepest drop walked off, in blocks: a deeper one hurts
pub const max_drop = 3;
/// how far over the bottom of its block a flyer keeps
const hover = 0.05;
/// most blocks one search looks at (`zig build bench-cpu` times it)
pub const default_limit = 4096;

/// what the moves cost, in blocks walked on level ground
const climb_cost = 1.0;
const drop_cost = 0.5;
const swim_cost = 2.0;
/// how much a flyer's search favors getting closer over the shortest way: there are many
/// ways as good through open air, and the one found is straightened anyway
const fly_greed = 1.5;
/// the longest a straightened piece of a flyer's way gets, in blocks of the way found
const max_straight = 24;

pub const Goal = union(enum) {
    /// the feet in this block
    stand: Cell,
    /// near enough to a block to break it or place it
    reach: Reach,

    pub const Reach = struct {
        cell: Cell,
        /// from the eye to the nearest point of the block
        distance: f32,
        /// whether some of the block has to be seen from there
        sight: bool,
    };

    /// The block it is about.
    pub fn target(self: Goal) Cell {
        return switch (self) {
            .stand => |cell| cell,
            .reach => |r| r.cell,
        };
    }

    /// How far a body with its feet in `cell` is from it; 0 for `stand` is there.
    pub fn distance(self: Goal, cell: Cell) f32 {
        return switch (self) {
            .stand => |to| @floatCast(length(center(to) - center(cell))),
            .reach => |r| @floatCast(cellDistance(eyeIn(cell), r.cell)),
        };
    }

    fn met(self: Goal, world: anytype, cell: Cell) bool {
        const r = switch (self) {
            .stand => |to| return std.meta.eql(to, cell),
            .reach => |r| r,
        };
        // not in the way of the block to place
        if (std.meta.eql(r.cell, cell) or std.meta.eql(r.cell, above(cell, 1))) return false;
        if (self.distance(cell) > r.distance) return false;
        return !r.sight or visibleSpot(world, eyeIn(cell), r.cell, r.distance) != null;
    }

    /// At least how much it still costs to get there from `cell`.
    fn estimate(self: Goal, mode: Mode, cell: Cell) f32 {
        const to = self.target();
        const dx: f32 = @floatFromInt(@abs(to[0] - cell[0]));
        const dy: f32 = @floatFromInt(to[1] - cell[1]);
        const dz: f32 = @floatFromInt(@abs(to[2] - cell[2]));
        const cost = switch (mode) {
            .walk => octile(dx, dz) + if (dy > 0) dy * climb_cost else -dy * drop_cost,
            .fly => @sqrt(dx * dx + dy * dy + dz * dz),
        };
        return switch (self) {
            .stand => cost,
            // the arm and the height of the eye save this much at most
            .reach => |r| @max(cost - 1.1 * (r.distance + 2), 0),
        };
    }
};

/// The cost of going `dx` and `dz` in eight directions.
fn octile(dx: f32, dz: f32) f32 {
    return @max(dx, dz) + (std.math.sqrt2 - 1) * @min(dx, dz);
}

/// How a search ended.
pub const End = enum {
    /// the way leads to the goal
    found,
    /// there is no way: this is the closest
    none,
    /// the closest so far: it looked at as many blocks as it may, or came to where
    /// nothing is loaded
    unfinished,
};

/// Finds ways, and keeps its memory from one to the next. Nothing else is kept, so who
/// searched before changes nothing.
pub const Finder = struct {
    nodes: std.ArrayList(Node) = .empty,
    index: std.AutoHashMapUnmanaged(Cell, u32) = .empty,
    open: Queue = .empty,
    /// the way found last, the start first
    way: std.ArrayList(Cell) = .empty,
    /// how many blocks the last search looked at
    looked: usize = 0,

    const Queue = std.PriorityQueue(Open, void, Open.order);

    const Node = struct {
        cell: Cell,
        parent: u32,
        cost: f32,
        closed: bool = false,
    };

    const Open = struct {
        /// the cost so far and what is estimated to be left
        total: f32,
        cost: f32,
        node: u32,

        fn order(_: void, a: Open, b: Open) std.math.Order {
            // of the same total, the one further along; then the older one, so that the
            // order never depends on anything else
            return std.math.order(a.total, b.total)
                .differ() orelse std.math.order(b.cost, a.cost)
                .differ() orelse std.math.order(a.node, b.node);
        }
    };

    pub fn deinit(self: *Finder, allocator: Allocator) void {
        self.nodes.deinit(allocator);
        self.index.deinit(allocator);
        self.open.deinit(allocator);
        self.way.deinit(allocator);
    }

    /// Whether the last search came across a way to `cell`.
    pub fn reached(self: *const Finder, cell: Cell) bool {
        return self.index.contains(cell);
    }

    /// Looks for a way from `start` to `goal`, at most `limit` blocks. `self.way` is
    /// then the blocks to go through, from `start` on, to the goal or the closest there is.
    pub fn find(
        self: *Finder,
        allocator: Allocator,
        world: anytype,
        mode: Mode,
        start: Cell,
        goal: Goal,
        limit: usize,
    ) Allocator.Error!End {
        self.nodes.clearRetainingCapacity();
        self.index.clearRetainingCapacity();
        self.open.clearRetainingCapacity();
        self.way.clearRetainingCapacity();
        self.looked = 0;

        const greed: f32 = if (mode == .fly) fly_greed else 1;
        try self.nodes.append(allocator, .{ .cell = start, .parent = 0, .cost = 0 });
        try self.index.put(allocator, start, 0);
        try self.open.push(allocator, .{ .total = 0, .cost = 0, .node = 0 });
        var closest: u32 = 0;
        var closest_distance = goal.distance(start);
        var moves: Moves = .{};
        var end: End = .none;
        while (self.open.pop()) |next| {
            const node = &self.nodes.items[next.node];
            // a better way to it was found since
            if (node.closed) continue;
            node.closed = true;
            const cell = node.cell;
            if (goal.met(world, cell)) {
                closest = next.node;
                end = .found;
                break;
            }
            const distance = goal.distance(cell);
            if (distance < closest_distance) {
                closest = next.node;
                closest_distance = distance;
            }
            if (self.looked == limit) {
                end = .unfinished;
                break;
            }
            self.looked += 1;

            moves.len = 0;
            switch (mode) {
                .walk => moves.walk(world, cell),
                .fly => moves.fly(world, cell),
            }
            for (moves.buf[0..moves.len]) |move| {
                const cost = next.cost + move.cost;
                const entry = try self.index.getOrPut(allocator, move.to);
                if (entry.found_existing) {
                    const other = &self.nodes.items[entry.value_ptr.*];
                    if (other.closed or other.cost <= cost) continue;
                    other.cost = cost;
                    other.parent = next.node;
                } else {
                    entry.value_ptr.* = @intCast(self.nodes.items.len);
                    errdefer _ = self.index.remove(move.to);
                    try self.nodes.append(allocator, .{
                        .cell = move.to,
                        .parent = next.node,
                        .cost = cost,
                    });
                }
                try self.open.push(allocator, .{
                    .total = cost + greed * goal.estimate(mode, move.to),
                    .cost = cost,
                    .node = entry.value_ptr.*,
                });
            }
        }
        if (end == .none and moves.unknown) end = .unfinished;

        var at = closest;
        while (true) {
            try self.way.append(allocator, self.nodes.items[at].cell);
            if (at == 0) break;
            at = self.nodes.items[at].parent;
        }
        std.mem.reverse(Cell, self.way.items);
        if (mode == .fly) self.straighten(world);
        return end;
    }

    /// Leaves out the blocks of a flyer's way that it can fly straight past.
    fn straighten(self: *Finder, world: anytype) void {
        const way = self.way.items;
        if (way.len < 3) return;
        var kept: usize = 1;
        var from: usize = 0;
        for (2..way.len) |i| {
            if (i - from <= max_straight and
                clear(world, spot(.fly, way[from]), spot(.fly, way[i]))) continue;
            from = i - 1;
            way[kept] = way[from];
            kept += 1;
        }
        way[kept] = way[way.len - 1];
        self.way.shrinkRetainingCapacity(kept + 1);
    }
};

/// The blocks to go to from one, and what it costs.
const Moves = struct {
    buf: [26]Move = undefined,
    len: usize = 0,
    /// one of them, so far, wasn't loaded
    unknown: bool = false,

    const Move = struct { to: Cell, cost: f32 };

    fn add(self: *Moves, to: Cell, cost: f32) void {
        self.buf[self.len] = .{ .to = to, .cost = cost };
        self.len += 1;
    }

    /// Whether nothing solid is in `cell`.
    fn open(self: *Moves, world: anytype, cell: Cell) bool {
        const id = world.getBlock(cell[0], cell[1], cell[2]) orelse {
            self.unknown = true;
            return false;
        };
        return !id.isSolid();
    }

    fn room(self: *Moves, world: anytype, cell: Cell) bool {
        return self.open(world, cell) and self.open(world, above(cell, 1));
    }

    fn walk(self: *Moves, world: anytype, from: Cell) void {
        const swimming = isWater(world, from);
        const effort: f32 = if (swimming) swim_cost else 1;
        const sides = [4][2]i32{ .{ 1, 0 }, .{ 0, 1 }, .{ -1, 0 }, .{ 0, -1 } };
        var side_open: [4]bool = undefined;
        for (sides, &side_open) |side, *is_open| {
            const to: Cell = .{ from[0] + side[0], from[1], from[2] + side[1] };
            is_open.* = self.room(world, to);
            if (is_open.*) {
                self.level(world, to, effort);
            } else if (isSolid(world, to) and
                self.open(world, above(from, 2)) and
                self.room(world, above(to, 1)))
            {
                self.add(above(to, 1), effort + climb_cost);
            }
        }
        // not past the corner of a block
        for (0..4) |i| {
            const a = sides[i];
            const b = sides[(i + 1) % 4];
            if (!side_open[i] or !side_open[(i + 1) % 4]) continue;
            const to: Cell = .{ from[0] + a[0] + b[0], from[1], from[2] + a[1] + b[1] };
            if (self.room(world, to)) self.level(world, to, effort * std.math.sqrt2);
        }
        if (!swimming) return;
        const up = above(from, 1);
        if (isWater(world, up) and self.open(world, above(from, 2))) self.add(up, swim_cost);
        const down = above(from, -1);
        if (isWater(world, down)) self.add(down, swim_cost);
    }

    /// Goes to `to`, which has room, or down to the ground under it.
    fn level(self: *Moves, world: anytype, to: Cell, cost: f32) void {
        for (0..max_drop + 1) |drop| {
            const cell = above(to, -@as(i32, @intCast(drop)));
            if (isWater(world, cell) or !self.open(world, above(cell, -1))) {
                // what isn't loaded is no ground
                if (world.getBlock(cell[0], cell[1] - 1, cell[2]) == null) return;
                return self.add(cell, cost + drop_cost * @as(f32, @floatFromInt(drop)));
            }
        }
    }

    fn fly(self: *Moves, world: anytype, from: Cell) void {
        // whether there is room in each block around, itself in the middle
        var rooms: [27]bool = undefined;
        for (0..3) |x| for (0..3) |z| {
            const column: Cell = .{ from[0] + offset(x), from[1], from[2] + offset(z) };
            var free: [4]bool = undefined;
            for (&free, 0..) |*f, y| f.* = self.open(world, above(column, offset(y)));
            for (0..3) |y| rooms[x * 9 + y * 3 + z] = free[y] and free[y + 1];
        };
        // to leave a block that it is stuck in
        rooms[13] = true;
        for (0..3) |x| for (0..3) |y| for (0..3) |z| {
            const turns = @as(u2, @intFromBool(x != 1)) + @intFromBool(y != 1) + @intFromBool(z != 1);
            if (turns == 0) continue;
            // all the blocks that the body brushes on the way
            var fits = true;
            for ([_]usize{ 1, x }) |i| for ([_]usize{ 1, y }) |j| for ([_]usize{ 1, z }) |k| {
                fits = fits and rooms[i * 9 + j * 3 + k];
            };
            if (!fits) continue;
            self.add(
                .{ from[0] + offset(x), from[1] + offset(y), from[2] + offset(z) },
                @sqrt(@as(f32, @floatFromInt(turns))),
            );
        };
    }

    fn offset(i: usize) i32 {
        return @as(i32, @intCast(i)) - 1;
    }
};

/// The lowest free block under `cell`, or `cell` itself on the ground (or with no ground
/// in reach): when the side of a wall, or a branch, was clicked.
pub fn groundUnder(world: anytype, cell: Cell) Cell {
    for (0..64) |down| {
        const to = above(cell, -@as(i32, @intCast(down)));
        if (world.isSolid(to[0], to[1] - 1, to[2])) return to;
    }
    return cell;
}

/// `cell`, or the one under it when only that has room: a ceiling was clicked.
pub fn roomAt(world: anytype, cell: Cell) Cell {
    const under = above(cell, -1);
    return if (!hasRoom(world, cell) and hasRoom(world, under)) under else cell;
}

pub fn above(cell: Cell, up: i32) Cell {
    return .{ cell[0], cell[1] + up, cell[2] };
}

fn isWater(world: anytype, cell: Cell) bool {
    return world.getBlock(cell[0], cell[1], cell[2]) == BlockId.water;
}

/// Whether there is something solid in `cell`; not so when nothing is loaded.
pub fn isSolid(world: anytype, cell: Cell) bool {
    const id = world.getBlock(cell[0], cell[1], cell[2]) orelse return false;
    return id.isSolid();
}

/// Whether a body has room with its feet in `cell`.
pub fn hasRoom(world: anytype, cell: Cell) bool {
    var moves: Moves = .{};
    return moves.room(world, cell);
}

/// Whether a walker can be in `cell`: with room, on the ground or in water.
pub fn standable(world: anytype, cell: Cell) bool {
    return hasRoom(world, cell) and (isSolid(world, above(cell, -1)) or isWater(world, cell));
}

/// Where the feet go in `cell`.
pub fn spot(mode: Mode, cell: Cell) Pos {
    return .{
        @as(f64, @floatFromInt(cell[0])) + 0.5,
        @as(f64, @floatFromInt(cell[1])) + @as(f64, if (mode == .fly) hover else 0),
        @as(f64, @floatFromInt(cell[2])) + 0.5,
    };
}

fn eyeIn(cell: Cell) Pos {
    return spot(.walk, cell) + Pos{ 0, Player.eye_height, 0 };
}

pub fn center(cell: Cell) Pos {
    return spot(.walk, cell) + Pos{ 0, 0.5, 0 };
}

pub fn length(v: Pos) f64 {
    return @sqrt(@reduce(.Add, v * v));
}

/// From `eye` to the nearest point of the block `cell`.
pub fn cellDistance(eye: Pos, cell: Cell) f64 {
    const low: Pos = .{ @floatFromInt(cell[0]), @floatFromInt(cell[1]), @floatFromInt(cell[2]) };
    return length(eye - std.math.clamp(eye, low, low + @as(Pos, @splat(1))));
}

/// Whether the player's body gets straight from `a` to `b` (where its feet are) without
/// touching anything solid or not loaded.
pub fn clear(world: anytype, a: Pos, b: Pos) bool {
    const way = b - a;
    const steps: usize = @intFromFloat(@ceil(length(way) * 4));
    const half: Pos = .{ Player.half_width, 0, Player.half_width };
    var last: ?[2]Cell = null;
    for (0..steps + 1) |i| {
        const share = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(@max(steps, 1)));
        const at = a + way * @as(Pos, @splat(share));
        const box = [2]Cell{
            cellAt(at - half),
            cellAt(at + half + Pos{ 0, Player.height, 0 }),
        };
        if (last) |l| if (std.meta.eql(l, box)) continue;
        last = box;
        var x = box[0][0];
        while (x <= box[1][0]) : (x += 1) {
            var y = box[0][1];
            while (y <= box[1][1]) : (y += 1) {
                var z = box[0][2];
                while (z <= box[1][2]) : (z += 1) {
                    const id = world.getBlock(x, y, z) orelse return false;
                    if (id.isSolid()) return false;
                }
            }
        }
    }
    return true;
}

/// The block that `p` is in.
pub fn cellAt(p: Pos) Cell {
    const low = @floor(p);
    return .{ @intFromFloat(low[0]), @intFromFloat(low[1]), @intFromFloat(low[2]) };
}

/// A point of the block `cell` that is seen from `eye`, nothing in between.
pub fn visibleSpot(world: anytype, eye: Pos, cell: Cell, reach: f32) ?Pos {
    const middle = center(cell);
    const offsets = [_]Pos{
        .{ 0, 0, 0 },
        .{ 0, 0.45, 0 },
        .{ 0.45, 0, 0 },
        .{ -0.45, 0, 0 },
        .{ 0, 0, 0.45 },
        .{ 0, 0, -0.45 },
        .{ 0, -0.45, 0 },
    };
    for (offsets) |offset| {
        const point = middle + offset;
        const dir = math.normalize(@as(math.Vec3, @floatCast(point - eye)));
        const hit = raycast.cast(world, eye, dir, reach) orelse continue;
        if (std.meta.eql(hit.block, cell)) return point;
    }
    return null;
}

const testing = std.testing;

test "a click up in the air means the ground under it" {
    var world: TestWorld = .{};
    defer world.deinit();
    try testing.expectEqual(Cell{ 4, 0, 0 }, groundUnder(&world, .{ 4, 7, 0 }));
    try testing.expectEqual(Cell{ 4, 0, 0 }, groundUnder(&world, .{ 4, 0, 0 }));
}
const TestWorld = @import("Game.zig").TestWorld;

/// Finds a way and checks that each move of it is one that `mode` has, or for a flyer,
/// that it is clear.
fn testFind(finder: *Finder, world: anytype, mode: Mode, start: Cell, goal: Goal) !End {
    const end = try finder.find(testing.allocator, world, mode, start, goal, default_limit);
    const way = finder.way.items;
    try testing.expectEqual(start, way[0]);
    for (way[0 .. way.len - 1], way[1..]) |from, to| switch (mode) {
        .walk => {
            var moves: Moves = .{};
            moves.walk(world, from);
            for (moves.buf[0..moves.len]) |move| {
                if (std.meta.eql(move.to, to)) break;
            } else return error.NoSuchMove;
        },
        .fly => try testing.expect(clear(world, spot(.fly, from), spot(.fly, to))),
    };
    if (end == .found and goal == .stand) try testing.expectEqual(goal.stand, way[way.len - 1]);
    return end;
}

/// Stone from `lo` to `hi`, both included.
fn fill(world: *TestWorld, lo: Cell, hi: Cell, id: BlockId) !void {
    var x = lo[0];
    while (x <= hi[0]) : (x += 1) {
        var y = lo[1];
        while (y <= hi[1]) : (y += 1) {
            var z = lo[2];
            while (z <= hi[2]) : (z += 1) try world.setBlock(x, y, z, id);
        }
    }
}

test "a click on a ceiling leaves room for the head" {
    var world: TestWorld = .{};
    defer world.deinit();
    try world.setBlock(0, 5, 0, .stone);
    try testing.expectEqual(Cell{ 0, 3, 0 }, roomAt(&world, .{ 0, 4, 0 }));
    try testing.expectEqual(Cell{ 0, 0, 0 }, roomAt(&world, .{ 0, 0, 0 }));
}

test "straight over open ground, and around a wall" {
    var world: TestWorld = .{};
    defer world.deinit();
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    const goal: Goal = .{ .stand = .{ 6, 0, 0 } };
    try testing.expectEqual(.found, try testFind(&finder, &world, .walk, .{ 0, 0, 0 }, goal));
    try testing.expectEqual(7, finder.way.items.len);

    try fill(&world, .{ 3, 0, -4 }, .{ 3, 1, 4 }, .stone);
    try testing.expectEqual(.found, try testFind(&finder, &world, .walk, .{ 0, 0, 0 }, goal));
    try testing.expect(finder.way.items.len > 7);
}

test "no way cuts the corner of a block" {
    var world: TestWorld = .{};
    defer world.deinit();
    try fill(&world, .{ 1, 0, 0 }, .{ 1, 2, 0 }, .stone);
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    const goal: Goal = .{ .stand = .{ 1, 0, 1 } };
    try testing.expectEqual(.found, try testFind(&finder, &world, .walk, .{ 0, 0, 0 }, goal));
    try testing.expectEqual(3, finder.way.items.len);
}

test "out of a dead end, away from the goal first" {
    var world: TestWorld = .{};
    defer world.deinit();
    // open only towards -x
    try fill(&world, .{ 5, 0, -5 }, .{ 5, 2, 5 }, .stone);
    try fill(&world, .{ -5, 0, -5 }, .{ 5, 2, -5 }, .stone);
    try fill(&world, .{ -5, 0, 5 }, .{ 5, 2, 5 }, .stone);
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    const goal: Goal = .{ .stand = .{ 9, 0, 0 } };
    try testing.expectEqual(.found, try testFind(&finder, &world, .walk, .{ 3, 0, 0 }, goal));
    var back = false;
    for (finder.way.items) |cell| back = back or cell[0] < -5;
    try testing.expect(back);
}

test "up stairs, but not up two at once" {
    var world: TestWorld = .{};
    defer world.deinit();
    for (0..4) |i| {
        const x: i32 = @intCast(i + 1);
        try fill(&world, .{ x, 0, -20 }, .{ x, x - 1, 20 }, .stone);
    }
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    const goal: Goal = .{ .stand = .{ 4, 4, 0 } };
    try testing.expectEqual(.found, try testFind(&finder, &world, .walk, .{ 0, 0, 0 }, goal));
    try testing.expectEqual(5, finder.way.items.len);

    // one block on a step, all the way along
    try fill(&world, .{ 2, 2, -20 }, .{ 2, 2, 20 }, .stone);
    try testing.expect(.found != try testFind(&finder, &world, .walk, .{ 0, 0, 0 }, .{
        .stand = .{ 2, 3, 0 },
    }));
}

test "down a drop of 3 blocks, not one of 4" {
    for ([_]i32{ 3, 4 }) |drop| {
        var world: TestWorld = .{};
        defer world.deinit();
        try fill(&world, .{ 0, 0, 0 }, .{ 2, drop - 1, 2 }, .stone);
        var finder: Finder = .{};
        defer finder.deinit(testing.allocator);
        const goal: Goal = .{ .stand = .{ 6, 0, 1 } };
        const end = try testFind(&finder, &world, .walk, .{ 1, drop, 1 }, goal);
        try testing.expectEqual(@as(End, if (drop == 3) .found else .none), end);
        // as close as it gets: the edge
        if (drop == 4) try testing.expectEqual(2, finder.way.items[finder.way.items.len - 1][0]);
    }
}

test "through water, but around it when that's quicker" {
    var world: TestWorld = .{};
    defer world.deinit();
    try fill(&world, .{ 2, -3, -30 }, .{ 5, -1, 30 }, .water);
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    const goal: Goal = .{ .stand = .{ 8, 0, 0 } };
    try testing.expectEqual(.found, try testFind(&finder, &world, .walk, .{ 0, 0, 0 }, goal));
    var wet = false;
    for (finder.way.items) |cell| wet = wet or isWater(&world, cell);
    try testing.expect(wet);

    try fill(&world, .{ 2, -1, 2 }, .{ 5, -1, 2 }, .planks);
    try testing.expectEqual(.found, try testFind(&finder, &world, .walk, .{ 0, 0, 0 }, goal));
    for (finder.way.items) |cell| try testing.expect(!isWater(&world, cell));
}

test "no way out of a sealed room, but close to the goal" {
    var world: TestWorld = .{};
    defer world.deinit();
    try fill(&world, .{ -3, -1, -3 }, .{ 3, 4, 3 }, .stone);
    try fill(&world, .{ -2, 0, -2 }, .{ 2, 3, 2 }, .air);
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    const goal: Goal = .{ .stand = .{ 9, 0, 0 } };
    for ([_]Mode{ .walk, .fly }) |mode| {
        try testing.expectEqual(.none, try testFind(&finder, &world, mode, .{ 0, 0, 0 }, goal));
        try testing.expectEqual(Cell{ 2, 0, 0 }, finder.way.items[finder.way.items.len - 1]);
    }
}

test "flying goes over a wall and under a roof, in few straight pieces" {
    var world: TestWorld = .{};
    defer world.deinit();
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    const goal: Goal = .{ .stand = .{ 12, 1, 0 } };
    try testing.expectEqual(.found, try testFind(&finder, &world, .fly, .{ 0, 5, 0 }, goal));
    try testing.expectEqual(2, finder.way.items.len);

    try fill(&world, .{ 6, 0, -20 }, .{ 6, 6, 20 }, .stone);
    try testing.expectEqual(.found, try testFind(&finder, &world, .fly, .{ 0, 1, 0 }, goal));
    var top: i32 = 0;
    for (finder.way.items) |cell| top = @max(top, cell[1]);
    try testing.expect(top >= 7);
    try testing.expect(finder.way.items.len <= 6);

    // a gap at the bottom of a wall too high to fly over
    try fill(&world, .{ 6, 0, -20 }, .{ 6, 30, 20 }, .stone);
    try fill(&world, .{ 6, 0, 0 }, .{ 6, 1, 0 }, .air);
    try testing.expectEqual(.found, try testFind(&finder, &world, .fly, .{ 0, 8, 0 }, goal));
    for (finder.way.items) |cell| try testing.expect(cell[1] <= 8);
}

test "flying out of a block it is in" {
    var world: TestWorld = .{};
    defer world.deinit();
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    const goal: Goal = .{ .stand = .{ 0, 5, 0 } };
    const end = try finder.find(testing.allocator, &world, .fly, .{ 0, -1, 0 }, goal, default_limit);
    try testing.expectEqual(.found, end);
}

test "within reach of a block, where it can be seen" {
    var world: TestWorld = .{};
    defer world.deinit();
    try world.setBlock(10, 0, 0, .dirt);
    try fill(&world, .{ 8, 0, -6 }, .{ 8, 3, 6 }, .stone);
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    var goal: Goal = .{ .reach = .{ .cell = .{ 10, 0, 0 }, .distance = 4, .sight = false } };
    try testing.expectEqual(.found, try testFind(&finder, &world, .walk, .{ 0, 0, 0 }, goal));
    // through the wall will do
    try testing.expect(finder.way.items[finder.way.items.len - 1][0] < 8);
    goal.reach.sight = true;
    try testing.expectEqual(.found, try testFind(&finder, &world, .walk, .{ 0, 0, 0 }, goal));
    const last = finder.way.items[finder.way.items.len - 1];
    try testing.expect(visibleSpot(&world, eyeIn(last), .{ 10, 0, 0 }, 4) != null);
}

/// Loaded up to x = 5 only.
const EdgeWorld = struct {
    pub fn getBlock(_: EdgeWorld, x: i32, y: i32, _: i32) ?BlockId {
        if (x > 5) return null;
        return if (y < 0) .stone else .air;
    }
};

test "what isn't loaded, or takes too long, leaves the search unfinished" {
    var finder: Finder = .{};
    defer finder.deinit(testing.allocator);
    const goal: Goal = .{ .stand = .{ 9, 0, 0 } };
    try testing.expectEqual(
        .unfinished,
        try testFind(&finder, EdgeWorld{}, .walk, .{ 0, 0, 0 }, goal),
    );
    try testing.expectEqual(5, finder.way.items[finder.way.items.len - 1][0]);

    var world: TestWorld = .{};
    defer world.deinit();
    const end = try finder.find(testing.allocator, &world, .walk, .{ 0, 0, 0 }, goal, 3);
    try testing.expectEqual(.unfinished, end);
    try testing.expectEqual(3, finder.looked);
}
