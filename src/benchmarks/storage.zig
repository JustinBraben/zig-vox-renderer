//! `zig build bench-storage`: what a chunk's blocks and light would take in memory, and
//! what they would cost to use, stored as an octree or as bricks with palettes instead of
//! the full arrays the game keeps. Every chunk of a settled world (`bench-cpu`'s, at
//! render distance 8) is stored each way and checked to come back the same.
//!
//! Also counts the faces its meshes would have if neighbors that look the same were
//! merged into larger ones, and how far each saving would let machines draw.

const std = @import("std");
const Allocator = std.mem.Allocator;
const World = @import("../world.zig").World;
const Chunk = @import("../world.zig").Chunk;
const Octree = @import("../world.zig").Octree;
const ViewLimit = @import("../world.zig").ViewLimit;
const mesher = @import("../world.zig").mesher;
const MeshArena = @import("../gfx.zig").MeshArena;
const Bricks = @import("Bricks.zig");
const time = @import("../time.zig");

const print = std.debug.print;

const seed = 1337;
const render_distance = 32;
const workers = 2;
const Values = [Chunk.volume]u8;
/// each timing is the fastest of this many
const passes = 3;
const reads_per_array = 4096;
const edits_per_array = 256;

/// The full array, as the game has it.
const Full = struct {
    values: *Values,

    fn build(allocator: Allocator, values: *const Values) !Full {
        const own = try allocator.create(Values);
        own.* = values.*;
        return .{ .values = own };
    }

    fn deinit(self: *Full, allocator: Allocator) void {
        allocator.destroy(self.values);
    }

    fn get(self: *const Full, x: usize, y: usize, z: usize) u8 {
        return self.values[Chunk.index(x, y, z)];
    }

    fn set(self: *Full, _: Allocator, x: usize, y: usize, z: usize, value: u8) !void {
        self.values[Chunk.index(x, y, z)] = value;
    }

    fn decode(self: *const Full, out: *Values) void {
        out.* = self.values.*;
    }

    fn bytes(_: *const Full) usize {
        return @sizeOf(Values);
    }
};

const Result = struct {
    bytes: usize = 0,
    encode_us: f64 = 0,
    decode_us: f64 = 0,
    read_ns: f64 = 0,
    edit_ns: f64 = 0,
};

const Voxel = struct { x: u8, y: u8, z: u8 };

fn anyVoxel(random: std.Random) Voxel {
    return .{
        .x = random.uintLessThan(u8, Chunk.size),
        .y = random.uintLessThan(u8, Chunk.size),
        .z = random.uintLessThan(u8, Chunk.size),
    };
}

fn measure(comptime Store: type, gpa: Allocator, io: std.Io, arrays: []const *const Values) !Result {
    var result: Result = .{
        .encode_us = std.math.inf(f64),
        .decode_us = std.math.inf(f64),
        .read_ns = std.math.inf(f64),
        .edit_ns = std.math.inf(f64),
    };
    const n = arrays.len;
    const stores = try gpa.alloc(Store, n);
    defer gpa.free(stores);
    var prng: std.Random.DefaultPrng = .init(1);
    var voxels: [reads_per_array]Voxel = undefined;
    for (&voxels) |*v| v.* = anyVoxel(prng.random());

    for (0..passes) |pass| {
        var built: usize = 0;
        defer for (stores[0..built]) |*s| s.deinit(gpa);
        {
            const watch: time.Stopwatch = .start(io);
            for (arrays, stores) |values, *s| {
                s.* = try Store.build(gpa, values);
                built += 1;
            }
            result.encode_us = @min(result.encode_us, time.perItemUs(watch.ns(), n));
        }
        var out: Values = undefined;
        {
            const watch: time.Stopwatch = .start(io);
            for (stores) |*s| {
                s.decode(&out);
                std.mem.doNotOptimizeAway(&out);
            }
            result.decode_us = @min(result.decode_us, time.perItemUs(watch.ns(), n));
        }
        {
            var sum: u64 = 0;
            const watch: time.Stopwatch = .start(io);
            for (stores) |*s| {
                for (voxels) |v| sum +%= s.get(v.x, v.y, v.z);
            }
            std.mem.doNotOptimizeAway(sum);
            result.read_ns = @min(result.read_ns, 1000 * time.perItemUs(watch.ns(), n * voxels.len));
        }
        if (pass == 0) for (arrays, stores) |values, *s| {
            result.bytes += s.bytes();
            s.decode(&out);
            if (!std.mem.eql(u8, values, &out)) return error.DecodedDifferently;
        };
        // each edit copies another voxel's value, as placing and digging mostly do
        {
            const watch: time.Stopwatch = .start(io);
            for (arrays, stores) |values, *s| for (0..edits_per_array) |i| {
                const v = voxels[i];
                const from = voxels[i + edits_per_array];
                try s.set(gpa, v.x, v.y, v.z, values[Chunk.index(from.x, from.y, from.z)]);
            };
            result.edit_ns = @min(result.edit_ns, 1000 * time.perItemUs(watch.ns(), n * edits_per_array));
        }
        if (pass == 0) for (arrays, stores) |values, *s| {
            var expected = values.*;
            for (0..edits_per_array) |i| {
                const v = voxels[i];
                const from = voxels[i + edits_per_array];
                expected[Chunk.index(v.x, v.y, v.z)] = values[Chunk.index(from.x, from.y, from.z)];
            }
            s.decode(&out);
            if (!std.mem.eql(u8, &expected, &out)) return error.EditedDifferently;
        };
    }
    return result;
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    // twice what the meshes should need (nothing is allocated for them)
    const mesh_bytes = 2 * ViewLimit.meshNeed(render_distance, ViewLimit.typical_column_bytes);
    var arena = try MeshArena.initHeadless(gpa, @intCast(mesh_bytes / @sizeOf(MeshArena.Quad)), 2);
    defer arena.deinit();
    var world = try World.init(gpa, io, seed);
    defer world.deinit();
    world.startWorkers(workers);
    // as bench-cpu loads it
    const config: World.Config = .{
        .render_distance = render_distance,
        .min_y = -2,
        .max_y = 7,
        .gen_budget = 64,
        .mesh_budget = 32,
    };
    var frame: u64 = 0;
    const loading: time.Stopwatch = .start(io);
    while (!world.settled) : (frame += 1) {
        try arena.retire(frame);
        try world.update(&arena, .{ 0.5, 120, 0.5 }, config, frame);
        // it would wait for room that never comes
        if (world.stats.arena_full) return error.MeshArenaFull;
        if (loading.ms() > 120 * std.time.ms_per_s) return error.Timeout;
    }

    var blocks: std.ArrayList(*const Values) = .empty;
    defer blocks.deinit(gpa);
    var light: std.ArrayList(*const Values) = .empty;
    defer light.deinit(gpa);
    // full arrays that hold one value after all
    var wasted: [2]usize = .{ 0, 0 };
    var it = world.chunks.valueIterator();
    while (it.next()) |c| {
        if (c.*.blocks) |b| try blocks.append(gpa, @ptrCast(b));
        if (c.*.light) |l| try light.append(gpa, l);
    }
    for (&wasted, [_][]const *const Values{ blocks.items, light.items }) |*count, arrays| {
        for (arrays) |a| count.* += @intFromBool(std.mem.allEqual(u8, a, a[0]));
    }
    const columns: f64 = @floatFromInt(world.heightmaps.count());
    print("bench-storage: seed {d}, render distance {d}: {d} columns, {d} chunks; {d} have full blocks ({d} of one value), {d} full light ({d} of one value)\n", .{
        seed,
        render_distance,
        world.heightmaps.count(),
        world.chunks.count(),
        blocks.items.len,
        wasted[0],
        light.items.len,
        wasted[1],
    });
    print("{s:<8}{s:<8}{s:>14}{s:>12}{s:>12}{s:>10}{s:>10}\n", .{
        "",
        "",
        "KiB/column",
        "encode us",
        "decode us",
        "read ns",
        "edit ns",
    });
    const headers: f64 = @floatFromInt(world.chunks.count() * @sizeOf(Chunk));
    var ram: [3]f64 = undefined;
    inline for (.{ Full, Octree, Bricks }, .{ "full", "octree", "bricks" }, &ram) |Store, name, *total| {
        total.* = headers / columns;
        inline for (.{ &blocks, &light }, .{ "blocks", "light" }) |arrays, what| {
            const r = try measure(Store, gpa, io, arrays.items);
            const kib = @as(f64, @floatFromInt(r.bytes)) / columns;
            total.* += kib;
            print("{s:<8}{s:<8}{d:>14.1}{d:>12.1}{d:>12.1}{d:>10.2}{d:>10.1}\n", .{
                name,
                what,
                kib / 1024,
                r.encode_us,
                r.decode_us,
                r.read_ns,
                r.edit_ns,
            });
        }
        print("{s:<8}{s:<8}{d:>14.1}\n", .{ name, "both", total.* / 1024 });
    }

    const counts = try countFaces(gpa, &world);
    const drawn: f64 = (2 * render_distance + 1) * (2 * render_distance + 1);
    const face_bytes = @sizeOf(mesher.Quad);
    const mesh = [2]f64{
        @as(f64, @floatFromInt(counts.faces)) * face_bytes / drawn,
        @as(f64, @floatFromInt(counts.merged)) * face_bytes / drawn,
    };
    if (counts.faces != arena.used) return error.OtherFacesThanTheGame;
    print("faces: {d}, merged {d}; {d:.1} KiB/column, merged {d:.1}\n", .{
        counts.faces,
        counts.merged,
        mesh[0] / 1024,
        mesh[1] / 1024,
    });
    printDistances(ram, mesh);
}

const Faces = struct { faces: usize = 0, merged: usize = 0 };

/// Meshes every meshed chunk of `world` again, and counts its faces as they are and
/// merged.
fn countFaces(gpa: Allocator, world: *const World) !Faces {
    const padded = try gpa.create(mesher.Padded);
    defer gpa.destroy(padded);
    const padded_light = try gpa.create(mesher.PaddedLight);
    defer gpa.destroy(padded_light);
    var out: mesher.Output = .{};
    defer out.deinit(gpa);
    var total: Faces = .{};
    var it = world.chunks.valueIterator();
    while (it.next()) |c| {
        if (c.*.mesh == null and c.*.translucent_mesh == null) continue;
        world.fillPadded(c.*.pos, padded, padded_light);
        out.clear();
        try mesher.meshChunk(gpa, padded, padded_light, .{}, &out);
        for ([_][]const mesher.Quad{ out.solid.items, out.translucent.items }) |quads| {
            total.faces += quads.len;
            total.merged += mergedCount(quads);
        }
    }
    return total;
}

/// How many faces `quads` (of one mesh) would be with equal neighbors merged, first along
/// `u`, then whole runs along `v`. Only where the picture stays the same: with the same
/// block, light and occlusion, and those not changing along the way.
fn mergedCount(quads: []const mesher.Quad) usize {
    const size = Chunk.size;
    const Grid = [size][size]?mesher.Quad;
    var count: usize = 0;
    for (0..6) |face| {
        const axes = mesher.quad_axes[face];
        var layers: [size]Grid = @splat(@splat(@splat(null)));
        for (quads) |q| if (q.face() == face) {
            const p = q.pos();
            const u = p[0] * axes[0][0] + p[1] * axes[0][1] + p[2] * axes[0][2];
            const v = p[0] * axes[1][0] + p[1] * axes[1][1] + p[2] * axes[1][2];
            layers[p[0] + p[1] + p[2] - u - v][v][u] = q;
        };
        for (&layers) |*grid| for (0..size) |v| for (0..size) |u| {
            const q = grid[v][u] orelse continue;
            count += 1;
            var width: usize = 1;
            if (constant(q, .{ 0, 3 }, .{ 1, 2 })) {
                while (u + width < size and same(q, grid[v][u + width])) width += 1;
            }
            var height: usize = 1;
            if (constant(q, .{ 0, 1 }, .{ 3, 2 })) {
                grow: while (v + height < size) : (height += 1) {
                    for (grid[v + height][u..][0..width]) |other| if (!same(q, other)) break :grow;
                }
            }
            for (grid[v..][0..height]) |*row| @memset(row[u..][0..width], null);
        };
    }
    // plants' crossed quads stay
    for (quads) |q| count += @intFromBool(q.face() >= 6);
    return count;
}

/// Light and occlusion are the same at each corner of `a` as at the one of `b`.
fn constant(q: mesher.Quad, a: [2]u2, b: [2]u2) bool {
    for (a, b) |i, j| {
        if (q.ao(i) != q.ao(j) or q.skyLight(i) != q.skyLight(j) or q.blockLight(i) != q.blockLight(j)) return false;
    }
    return true;
}

fn same(q: mesher.Quad, other: ?mesher.Quad) bool {
    const o = other orelse return false;
    const position = (1 << 18) - 1;
    return q.words[0] & ~@as(u32, position) == o.words[0] & ~@as(u32, position) and
        q.words[1] == o.words[1] and q.words[2] == o.words[2];
}

/// How far some machines would draw with each way to store blocks and light, and with
/// faces merged: `ViewLimit.estimate`'s sums, without its largest distance. What is
/// measured here gets the room to spare that `ViewLimit`'s own figures have.
fn printDistances(ram: [3]f64, mesh: [2]f64) void {
    const gib = 1 << 30;
    const Machine = struct { name: []const u8, gpu: u64, ram: u64, shared: bool };
    const machines = [_]Machine{
        .{ .name = "4 GiB GPU, 16 GiB RAM", .gpu = 4 * gib, .ram = 16 * gib, .shared = false },
        .{ .name = "8 GiB GPU, 16 GiB RAM", .gpu = 8 * gib, .ram = 16 * gib, .shared = false },
        .{ .name = "8 GiB shared", .gpu = 8 * gib * 2 / 3, .ram = 8 * gib, .shared = true },
        .{ .name = "16 GiB shared", .gpu = 16 * gib * 2 / 3, .ram = 16 * gib, .shared = true },
    };
    const ram_room = @as(f64, ViewLimit.column_ram_bytes) / ram[0];
    const mesh_room = @as(f64, ViewLimit.typical_column_bytes) / mesh[0];
    print("render distance that fits (the game stops at {d}):\n", .{ViewLimit.max_distance});
    print("{s:<24}{s:>8}{s:>8}{s:>8}{s:>8}{s:>16}{s:>16}\n", .{
        "",
        "now",
        "octree",
        "bricks",
        "merged",
        "octree+merged",
        "bricks+merged",
    });
    for (machines) |m| {
        const machine: ViewLimit.Machine = .{
            .mesh_bytes = ViewLimit.meshBytes(.{
                .budget = m.gpu,
                .usage = 0,
                .max_buffer = 4 * gib,
                .arena = 0,
            }),
            // half for the system and other programs, as App has it
            .ram_bytes = m.ram / 2,
            .shared = m.shared,
        };
        var fits: [6]u32 = undefined;
        for (&fits, [6][2]usize{
            .{ 0, 0 },
            .{ 1, 0 },
            .{ 2, 0 },
            .{ 0, 1 },
            .{ 1, 1 },
            .{ 2, 1 },
        }) |*r, pick| r.* = distance(
            machine,
            @intFromFloat(mesh[pick[1]] * mesh_room),
            @intFromFloat(ram[pick[0]] * ram_room),
        );
        print("{s:<24}{d:>8}{d:>8}{d:>8}{d:>8}{d:>16}{d:>16}\n", .{
            m.name,
            fits[0],
            fits[1],
            fits[2],
            fits[3],
            fits[4],
            fits[5],
        });
    }
}

/// `ViewLimit.estimate` for a column taking `column_ram` bytes of system memory.
fn distance(machine: ViewLimit.Machine, column_mesh: u64, column_ram: u64) u32 {
    var r: i32 = ViewLimit.min_distance;
    while (true) : (r += 1) {
        const mesh = ViewLimit.meshNeed(r + 1, column_mesh);
        const ram = ViewLimit.ramNeed(r + 1) / ViewLimit.column_ram_bytes * column_ram +
            if (machine.shared) mesh else 0;
        if (mesh > machine.mesh_bytes or ram > machine.ram_bytes) return @intCast(r);
    }
}

test {
    _ = Bricks;
}

test "an unchanged column size gives ViewLimit's own estimate" {
    const machine: ViewLimit.Machine = .{ .mesh_bytes = 1 << 30, .ram_bytes = 4 << 30, .shared = true };
    try std.testing.expectEqual(
        @as(u32, @intCast(ViewLimit.estimate(machine, ViewLimit.typical_column_bytes))),
        distance(machine, ViewLimit.typical_column_bytes, ViewLimit.column_ram_bytes),
    );
}

test "equal faces merge, but not across a change of block, light or a gap" {
    const Quad = mesher.Quad;
    var quads: [16]Quad = undefined;
    // a 4 by 4 square on top of the ground
    for (&quads, 0..) |*q, i| q.* = .init(.{
        .pos = .{ @intCast(i % 4), 5, @intCast(i / 4) },
        .face = 2,
        .block = .grass,
    });
    try std.testing.expectEqual(1, mergedCount(&quads));
    // without a corner it takes two
    try std.testing.expectEqual(2, mergedCount(quads[0..15]));
    // another block in the corner: one more
    quads[15] = .init(.{ .pos = .{ 3, 5, 3 }, .face = 2, .block = .stone });
    try std.testing.expectEqual(3, mergedCount(&quads));
    // light that changes along both ways merges neither
    for (&quads) |*q| q.* = .init(.{
        .pos = q.pos(),
        .face = 2,
        .block = .grass,
        .light = .{ 0x10, 0x20, 0x30, 0x40 },
    });
    try std.testing.expectEqual(16, mergedCount(&quads));
    // along one way only: a strip for each of the 4
    for (&quads) |*q| q.* = .init(.{
        .pos = q.pos(),
        .face = 2,
        .block = .grass,
        .light = .{ 0x10, 0x20, 0x20, 0x10 },
    });
    try std.testing.expectEqual(4, mergedCount(&quads));
}
