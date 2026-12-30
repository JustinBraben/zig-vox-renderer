//! `zig build bench-cpu`: the world's loading work without a window or a GPU, for CI.
//! The real `World` and `Lod` load fixed scenarios into a headless `MeshArena`, a few
//! times each, and the median and spread of each measurement are printed.
//!
//! Only CPU work is measured (generating, lighting, meshing, building distant terrain
//! tiles), so the numbers are comparable between machines only loosely: compare a
//! change against its base on the same machine (`tools/bench_compare.py`).
//!
//! Arguments: `--runs=N` (default 5), `--json=path` to also write the results as JSON.

const std = @import("std");
const World = @import("../world.zig").World;
const Lod = @import("../world.zig").Lod;
const Chunk = @import("../world.zig").Chunk;
const MeshArena = @import("../gfx.zig").MeshArena;
const pathfind = @import("../game.zig").pathfind;
const Game = @import("../game.zig").Game;
const Villager = @import("../game.zig").entities.Villager;
const Villagers = @import("../game.zig").Villagers;
const Settlements = @import("../game.zig").Settlements;
const time = @import("../time.zig");
const file_system = @import("../file_system.zig");

const seed = 1337;
/// enough for every scenario's meshes
const arena_quads = 16 * 1024 * 1024;
const frames_in_flight = 2;
/// fixed, so the numbers don't follow the machine's `LoadSpeed` tier
const gen_budget = 64;
const mesh_budget = 32;
const lod_budget = 32;
/// workers in the scenarios that use them: few, as a CI runner has few cores
const workers = 2;
/// the columns around the camera that the loading screen waits for (`App.loading_radius`)
const near_radius = 4;
/// the fly scenario: blocks moved per frame, and frames
const fly_step = 2;
const fly_frames = 300;
/// a scenario that hasn't settled after this long is stuck
const timeout_s = 120;

/// One measurement, lower is better; a value per run.
const Metric = struct {
    name: []const u8,
    unit: []const u8,
    values: std.ArrayList(f64) = .empty,

    fn median(self: *const Metric, scratch: []f64) f64 {
        const sorted = scratch[0..self.values.items.len];
        @memcpy(sorted, self.values.items);
        std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
        const n = sorted.len;
        if (n == 0) return 0;
        return if (n % 2 == 1) sorted[n / 2] else (sorted[n / 2 - 1] + sorted[n / 2]) / 2;
    }

    fn min(self: *const Metric) f64 {
        return std.mem.min(f64, self.values.items);
    }

    fn max(self: *const Metric) f64 {
        return std.mem.max(f64, self.values.items);
    }
};

const Metrics = struct {
    gpa: std.mem.Allocator,
    list: std.ArrayList(Metric) = .empty,

    fn deinit(self: *Metrics) void {
        for (self.list.items) |*m| m.values.deinit(self.gpa);
        self.list.deinit(self.gpa);
    }

    fn add(self: *Metrics, name: []const u8, unit: []const u8, value: f64) !void {
        for (self.list.items) |*m| if (std.mem.eql(u8, m.name, name)) {
            return m.values.append(self.gpa, value);
        };
        try self.list.append(self.gpa, .{ .name = name, .unit = unit });
        try self.list.items[self.list.items.len - 1].values.append(self.gpa, value);
    }
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var runs: usize = 5;
    var json_path: ?[]const u8 = null;
    for (args[1..]) |arg| {
        if (std.mem.startsWith(u8, arg, "--runs=")) {
            runs = try std.fmt.parseInt(usize, arg["--runs=".len..], 10);
        } else if (std.mem.startsWith(u8, arg, "--json=")) {
            json_path = arg["--json=".len..];
        } else {
            std.debug.print("bench-cpu: unknown argument {s}\n", .{arg});
            return error.BadArgument;
        }
    }
    runs = @max(runs, 1);

    var metrics: Metrics = .{ .gpa = gpa };
    defer metrics.deinit();
    for (0..runs) |run| {
        std.debug.print("bench-cpu: run {d} of {d}\n", .{ run + 1, runs });
        try loadSingleThread(gpa, io, &metrics);
        try loadOnWorkers(gpa, io, &metrics);
        try flyOnWorkers(gpa, io, &metrics);
        try distantTerrain(gpa, io, &metrics);
        // the same every run, and slow to load
        if (run == 0) try memoryFarther(gpa, io, &metrics);
    }

    const scratch = try gpa.alloc(f64, runs);
    defer gpa.free(scratch);
    std.debug.print("bench-cpu: {d} runs, seed {d}\n", .{ runs, seed });
    for (metrics.list.items) |*m| std.debug.print(
        "bench-cpu: {s:<36} median {d:>9.2} {s:<2} (min {d:.2}, max {d:.2})\n",
        .{
            m.name,
            m.median(scratch),
            m.unit,
            m.min(),
            m.max(),
        },
    );
    if (json_path) |path| try writeJson(gpa, io, path, metrics.list.items);
}

fn writeJson(gpa: std.mem.Allocator, io: std.Io, path: []const u8, list: []const Metric) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"seed\":");
    try w.print("{d}", .{seed});
    try w.writeAll(",\"metrics\":[");
    for (list, 0..) |m, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"name\":\"{s}\",\"unit\":\"{s}\",\"values\":[", .{ m.name, m.unit });
        for (m.values.items, 0..) |v, j| {
            if (j > 0) try w.writeByte(',');
            try w.print("{d:.4}", .{v});
        }
        try w.writeAll("]}");
    }
    try w.writeAll("]}\n");
    try file_system.writeFile(io, file_system.cwd(), path, out.written());
}

fn worldConfig(render_distance: i32) World.Config {
    return .{
        .render_distance = render_distance,
        .min_y = -2,
        .max_y = 7,
        .gen_budget = gen_budget,
        .mesh_budget = mesh_budget,
    };
}

/// A camera high above the origin, as `--bench` has.
const start_pos: @Vector(3, f64) = .{ 0.5, 120, 0.5 };

/// Updates `world` until it settles; returns when the columns near `pos` were ready
/// (ms), or null if they never were.
fn settle(
    world: *World,
    arena: *MeshArena,
    pos: @Vector(3, f64),
    config: World.Config,
    frame: *u64,
    watch: time.Stopwatch,
) !?f64 {
    var near_ms: ?f64 = null;
    while (true) {
        try arena.retire(frame.*);
        try world.update(arena, pos, config, frame.*);
        frame.* += 1;
        if (near_ms == null and world.nearProgress(pos, near_radius, config).done()) {
            near_ms = watch.ms();
        }
        if (world.settled) return near_ms;
        if (watch.ms() > timeout_s * std.time.ms_per_s) return error.Timeout;
    }
}

/// Render distance 4 with no workers: every chunk generated and meshed on this thread,
/// the steadiest numbers there are.
fn loadSingleThread(gpa: std.mem.Allocator, io: std.Io, metrics: *Metrics) !void {
    var arena = try MeshArena.initHeadless(gpa, arena_quads, frames_in_flight);
    defer arena.deinit();
    var world = try World.init(gpa, io, seed);
    defer world.deinit();
    var frame: u64 = 0;
    const watch: time.Stopwatch = .start(io);
    _ = try settle(&world, &arena, start_pos, worldConfig(4), &frame, watch);
    try metrics.add("load rd4, no workers", "ms", watch.ms());
    try metrics.add(
        "gen per chunk, no workers",
        "us",
        time.perItemUs(world.stats.gen_total_ns, world.stats.gen_total),
    );
    try metrics.add(
        "mesh per chunk, no workers",
        "us",
        time.perItemUs(world.stats.mesh_total_ns, world.stats.mesh_total),
    );
    try addMemory(metrics, &world, &arena, 4);
    try findWays(gpa, io, &world, metrics);
    try stepVillagers(gpa, io, &world, metrics);
}

/// The villagers of a full settlement wandering about in the middle of the settled
/// `world`, for a minute of the game: what they add to each physics step.
fn stepVillagers(gpa: std.mem.Allocator, io: std.Io, world: *World, metrics: *Metrics) !void {
    const count = 60 * 60;
    var start: pathfind.Cell = .{ 0, 200, 0 };
    while (start[1] > 0 and !pathfind.standable(world, start)) start[1] -= 1;
    var game: Game = .initAlone(gpa, pathfind.spot(.walk, start));
    defer game.deinit();
    game.seedRandom(seed);
    for (0..Settlements.max_villagers) |_| {
        _ = try Villagers.spawn(&game, pathfind.spot(.walk, start));
    }
    const watch: time.Stopwatch = .start(io);
    for (0..count) |_| try Villagers.step(&game, world, 1.0 / 60.0);
    const ms = watch.ms();
    var walked: f64 = 0;
    for (game.registry.storage(Villager).values.items) |own| walked += own.walk.stride;
    if (walked == 0) return error.NobodyWalked;
    try metrics.add("step 8 villagers", "us", ms * 1000 / count);
}

/// The longest searches there are: for a way to a place that can't be reached, from the
/// ground in the middle of the settled `world`. The game does one in a physics step.
fn findWays(gpa: std.mem.Allocator, io: std.Io, world: *const World, metrics: *Metrics) !void {
    const searches = 20;
    var start: pathfind.Cell = .{ 0, 200, 0 };
    while (start[1] > 0 and !pathfind.standable(world, start)) start[1] -= 1;
    var finder: pathfind.Finder = .{};
    defer finder.deinit(gpa);
    // inside the ground, some way off
    const goal: pathfind.Goal = .{ .stand = .{ 40, start[1] - 20, 40 } };
    inline for (.{ pathfind.Mode.walk, pathfind.Mode.fly }) |mode| {
        var looked: usize = 0;
        const watch: time.Stopwatch = .start(io);
        for (0..searches) |_| {
            _ = try finder.find(gpa, world, mode, start, goal, pathfind.default_limit);
            looked += finder.looked;
        }
        const ms = watch.ms();
        if (looked == 0) return error.NothingSearched;
        const name = "longest search, " ++ @tagName(mode);
        try metrics.add(name, "ms", ms / searches);
        std.debug.print("bench-cpu: {s}: {d} blocks\n", .{ name, looked / searches });
    }
}

/// The memory a settled world takes at render distance `r`: meshes on the GPU, and
/// blocks and light in system memory, in all and per chunk column (`ViewLimit`'s
/// figures come from these).
fn addMemory(metrics: *Metrics, world: *World, arena: *const MeshArena, comptime r: i32) !void {
    const mib = 1 << 20;
    const mesh_bytes = @as(f64, @floatFromInt(arena.used)) * @sizeOf(MeshArena.Quad);
    var ram_bytes: f64 = 0;
    var it = world.chunks.valueIterator();
    while (it.next()) |c| {
        ram_bytes += @sizeOf(Chunk);
        if (c.*.blocks != null) ram_bytes += @sizeOf(Chunk.Blocks);
        if (c.*.light != null) ram_bytes += @sizeOf(Chunk.Light);
    }
    const columns: f64 = (2 * r + 1) * (2 * r + 1);
    const loaded: f64 = @floatFromInt(world.heightmaps.count());
    const name = std.fmt.comptimePrint("rd{d}", .{r});
    try metrics.add("mesh memory " ++ name, "MiB", mesh_bytes / mib);
    try metrics.add("mesh memory per column " ++ name, "KiB", mesh_bytes / columns / 1024);
    try metrics.add("chunk memory " ++ name, "MiB", ram_bytes / mib);
    try metrics.add("chunk memory per column " ++ name, "KiB", ram_bytes / loaded / 1024);
}

/// Render distance 12, only for its memory.
fn memoryFarther(gpa: std.mem.Allocator, io: std.Io, metrics: *Metrics) !void {
    var arena = try MeshArena.initHeadless(gpa, arena_quads, frames_in_flight);
    defer arena.deinit();
    var world = try World.init(gpa, io, seed);
    defer world.deinit();
    world.startWorkers(workers);
    var frame: u64 = 0;
    _ = try settle(&world, &arena, start_pos, worldConfig(12), &frame, .start(io));
    try addMemory(metrics, &world, &arena, 12);
}

/// Render distance 8 on `workers` workers, as the game loads it.
fn loadOnWorkers(gpa: std.mem.Allocator, io: std.Io, metrics: *Metrics) !void {
    var arena = try MeshArena.initHeadless(gpa, arena_quads, frames_in_flight);
    defer arena.deinit();
    var world = try World.init(gpa, io, seed);
    defer world.deinit();
    world.startWorkers(workers);
    var frame: u64 = 0;
    const watch: time.Stopwatch = .start(io);
    const near_ms = try settle(&world, &arena, start_pos, worldConfig(8), &frame, watch);
    try metrics.add("load rd8, 2 workers", "ms", watch.ms());
    try metrics.add("near columns ready rd8, 2 workers", "ms", near_ms orelse watch.ms());
    try addMemory(metrics, &world, &arena, 8);
}

/// Loads render distance 6, then moves `fly_step` blocks a frame for `fly_frames`
/// frames and waits for the new terrain: the time that takes, and the slowest
/// main-thread update on the way (a stutter in the game).
fn flyOnWorkers(gpa: std.mem.Allocator, io: std.Io, metrics: *Metrics) !void {
    var arena = try MeshArena.initHeadless(gpa, arena_quads, frames_in_flight);
    defer arena.deinit();
    var world = try World.init(gpa, io, seed);
    defer world.deinit();
    world.startWorkers(workers);
    const config = worldConfig(6);
    var frame: u64 = 0;
    _ = try settle(&world, &arena, start_pos, config, &frame, .start(io));

    var pos = start_pos;
    var worst_ms: f64 = 0;
    const watch: time.Stopwatch = .start(io);
    for (0..fly_frames) |_| {
        pos[0] += fly_step;
        try arena.retire(frame);
        try world.update(&arena, pos, config, frame);
        frame += 1;
        worst_ms = @max(worst_ms, world.stats.update_ms);
    }
    _ = try settle(&world, &arena, pos, config, &frame, watch);
    try metrics.add("fly 600 blocks rd6, 2 workers", "ms", watch.ms());
    try metrics.add("fly worst update, 2 workers", "ms", worst_ms);
}

/// Every distant terrain tile around the origin (the game's defaults), on `workers`
/// workers, with no voxel chunks to hand over to.
fn distantTerrain(gpa: std.mem.Allocator, io: std.Io, metrics: *Metrics) !void {
    var arena = try MeshArena.initHeadless(gpa, arena_quads, frames_in_flight);
    defer arena.deinit();
    var world = try World.init(gpa, io, seed);
    defer world.deinit();
    var lod = try Lod.init(gpa, io);
    defer lod.deinit();
    lod.startWorkers(workers);
    const config: Lod.Config = .{
        .max_level = 6,
        .root_radius = 3,
        .split_dist = 3,
        .build_budget = lod_budget,
    };
    var frame: u64 = 0;
    const watch: time.Stopwatch = .start(io);
    while (true) {
        try arena.retire(frame);
        try lod.update(&arena, &world, start_pos, worldConfig(0), config, frame);
        frame += 1;
        if (lod.stats.pending == 0 and lod.stats.in_flight == 0 and lod.stats.tiles > 0) break;
        if (watch.ms() > timeout_s * std.time.ms_per_s) return error.Timeout;
    }
    try metrics.add("distant terrain built, 2 workers", "ms", watch.ms());
}

test "median of an odd and an even number of runs" {
    var m: Metric = .{ .name = "x", .unit = "ms" };
    defer m.values.deinit(std.testing.allocator);
    var scratch: [4]f64 = undefined;
    try m.values.appendSlice(std.testing.allocator, &.{ 5, 1, 3 });
    try std.testing.expectEqual(@as(f64, 3), m.median(&scratch));
    try m.values.append(std.testing.allocator, 4);
    try std.testing.expectEqual(@as(f64, 3.5), m.median(&scratch));
}

// here rather than in MeshArena.zig: `zig build test` has no Vulkan modules
test "a headless arena hands out and takes back ranges like the real one" {
    const testing = std.testing;
    const Quad = MeshArena.Quad;
    const Range = MeshArena.Range;
    const staging_quads = MeshArena.staging_quads;
    var arena = try MeshArena.initHeadless(testing.allocator, 1000, 2);
    defer arena.deinit();
    var data: [400]Quad = undefined;
    @memset(&data, std.mem.zeroes(Quad));
    try arena.retire(0);
    const a = (try arena.upload(&data)).?;
    const b = (try arena.upload(&data)).?;
    try testing.expectEqual(Range{ .first = 0, .count = 400 }, a);
    try testing.expectEqual(Range{ .first = 400, .count = 400 }, b);
    try testing.expectEqual(@as(u32, 800), arena.used);
    // full
    try testing.expectEqual(null, try arena.upload(&data));

    // freed as of frame 0, so reused from frame 2
    try arena.free(a, 0);
    try arena.retire(1);
    try testing.expectEqual(@as(u32, 800), arena.used);
    try arena.retire(2);
    try testing.expectEqual(@as(u32, 400), arena.used);
    try testing.expect(arena.canStage(staging_quads));
    try testing.expectEqual(Range{ .first = 0, .count = 400 }, (try arena.upload(&data)).?);
    try testing.expect(!arena.canStage(staging_quads));
}

test "growing a headless arena keeps its ranges and adds room at the end" {
    const testing = std.testing;
    const Range = MeshArena.Range;
    var arena = try MeshArena.initHeadless(testing.allocator, 1000, 2);
    defer arena.deinit();
    var data: [400]MeshArena.Quad = undefined;
    @memset(&data, std.mem.zeroes(MeshArena.Quad));
    try arena.retire(0);
    const a = (try arena.upload(&data)).?;
    const b = (try arena.upload(&data)).?;
    try testing.expect(!arena.fits(400, 0, 0));
    // the 200 left over at the end join the new room
    try testing.expect(try arena.grow(1600, 0));
    try testing.expectEqual(@as(u32, 800), arena.used);
    try testing.expect(arena.fits(800, 0, 0));
    try testing.expect(!arena.fits(800, 0, 1));
    const c = (try arena.upload(&data)).?;
    try testing.expectEqual(Range{ .first = 800, .count = 400 }, c);
    // everything given back is one hole again
    for ([_]Range{ b, a, c }) |range| try arena.free(range, 0);
    try arena.retire(2);
    try testing.expectEqual(@as(u32, 0), arena.used);
    try testing.expectEqualSlices(Range, &.{.{ .first = 0, .count = 1600 }}, arena.free_list.items);
}

test "two meshes fit only when both find a hole" {
    const testing = std.testing;
    var arena = try MeshArena.initHeadless(testing.allocator, 1000, 2);
    defer arena.deinit();
    var data: [300]MeshArena.Quad = undefined;
    @memset(&data, std.mem.zeroes(MeshArena.Quad));
    try arena.retire(0);
    const a = (try arena.upload(&data)).?;
    _ = (try arena.upload(&data)).?;
    try arena.free(a, 0);
    try arena.retire(2);
    // holes of 300 and 400
    try testing.expect(arena.fits(400, 300, 0));
    try testing.expect(arena.fits(300, 400, 0));
    try testing.expect(arena.fits(0, 400, 0));
    try testing.expect(!arena.fits(401, 0, 0));
    try testing.expect(!arena.fits(350, 301, 0));
    try testing.expect(!arena.fits(300, 300, 101));
}

test "a full arena holds meshes back instead of losing them" {
    const testing = std.testing;
    var world = try World.init(testing.allocator, testing.io, seed);
    defer world.deinit();
    var arena = try MeshArena.initHeadless(testing.allocator, 100_000, frames_in_flight);
    defer arena.deinit();
    var lossless = try World.init(testing.allocator, testing.io, seed);
    defer lossless.deinit();
    var big = try MeshArena.initHeadless(testing.allocator, 8 << 20, frames_in_flight);
    defer big.deinit();
    const config = worldConfig(2);
    var frame: u64 = 0;
    while (!lossless.settled) : (frame += 1) {
        try big.retire(frame);
        try lossless.update(&big, start_pos, config, frame);
    }
    try testing.expect(big.used > 100_000);

    // stuck on the full arena, and it says so
    frame = 0;
    while (frame < 200) : (frame += 1) {
        try arena.retire(frame);
        try world.update(&arena, start_pos, config, frame);
    }
    try testing.expect(world.stats.arena_full and !world.settled);
    // no chunk passes for meshed without its mesh
    var it = world.chunks.iterator();
    while (it.next()) |entry| {
        const c = entry.value_ptr.*;
        if (c.state != .meshed) continue;
        const same = lossless.chunks.get(entry.key_ptr.*).?;
        try testing.expectEqual(same.mesh == null, c.mesh == null);
        try testing.expectEqual(same.translucent_mesh == null, c.translucent_mesh == null);
    }

    // drawing less far frees the outer meshes, and what's left fits
    var tight = config;
    tight.render_distance = 0;
    tight.tight = true;
    while (!world.settled and frame < 1000) : (frame += 1) {
        try arena.retire(frame);
        try world.update(&arena, start_pos, tight, frame);
    }
    try testing.expect(world.settled and !world.stats.arena_full);
    try testing.expect(arena.used < 100_000);

    // with a larger arena, the full distance loads after all, and exactly the same
    _ = try arena.grow(8 << 20, frame);
    world.settled = false;
    while (frame < 2000) : (frame += 1) {
        try arena.retire(frame);
        try world.update(&arena, start_pos, config, frame);
        if (world.settled) break;
    }
    try testing.expect(world.settled);
    try arena.retire(frame + frames_in_flight);
    try testing.expectEqual(big.used, arena.used);
}
