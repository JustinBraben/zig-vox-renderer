//! Distant terrain: a quadtree of coarse heightmap tiles around the camera.
//!
//! A level-k tile covers 2^k × 2^k chunk columns as a 32×32 grid of cells, each
//! cell 2^k blocks wide, meshed straight from `Terrain.height` (no block data).
//! Level 0 is the voxel chunks of `World`. A tile splits into its four children
//! when it is close enough and every child can be drawn, so leaves never overlap
//! and coarse terrain shows until the detail is ready.
//!
//! Tiles are sampled and meshed on worker threads of their own (`LodJob`); the main
//! thread only selects them and uploads the finished meshes.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Chunk = @import("Chunk.zig");
const BlockId = @import("block.zig").BlockId;
const mesher = @import("mesher.zig");
const Terrain = @import("Terrain.zig");
const World = @import("World.zig");
const Pool = @import("Pool.zig");
const math = @import("../math.zig");
const MeshArena = @import("../gfx.zig").MeshArena;
const VoxelPipeline = @import("../gfx.zig").VoxelPipeline;
const vk = @import("../gfx.zig").vk;

const Lod = @This();

pub const Config = struct {
    /// level of the root tiles, the coarsest one
    max_level: u5,
    /// root tiles in each direction around the camera's
    root_radius: i32,
    /// a tile above level 1 splits when it is closer than this many of its own widths
    split_dist: i32,
    /// most tiles being built at once
    build_budget: u32,
};

/// Workers building tiles: few, since the world's own workers matter more and a tile
/// takes a fraction of a millisecond. `LoadSpeed.lodWorkers` gives more to a fast
/// machine.
pub const default_workers = 2;

pub const Stats = struct {
    tiles: u32 = 0,
    leaves: u32 = 0,
    drawn: u32 = 0,
    drawn_vertices: u64 = 0,
    /// tiles the selection wants that aren't built yet
    pending: u32 = 0,
    /// tiles being built, at most `Config.build_budget`
    in_flight: u32 = 0,
    built_this_frame: u32 = 0,
    /// tiles are waiting for room in the arena
    arena_full: bool = false,
    update_ms: f32 = 0,
    draw_ms: f32 = 0,
};

/// Tile `(x, z)` of `level` covers chunk columns [x * 2^level, (x + 1) * 2^level).
pub const Key = struct {
    level: u5,
    x: i32,
    z: i32,
};

const Tile = struct {
    /// null when there is nothing to draw
    mesh: ?MeshArena.Range,
    extent: Extent,
    /// selection pass that last reached the tile; unreached tiles are freed
    used: u64,
};

/// Samples and meshes one tile on a worker.
const LodJob = struct {
    job: Pool.Job = .{ .run = run },
    terrain: Terrain = undefined,
    key: Key = undefined,
    /// `Lod.epoch` when submitted; tiles of an older one are dropped
    epoch: u32 = 0,
    vertices: std.ArrayList(mesher.Vertex) = .empty,
    extent: Extent = undefined,
    err: ?anyerror = null,

    fn run(job: *Pool.Job, ctx: *Pool.Context) void {
        const self: *LodJob = @fieldParentPtr("job", job);
        self.vertices.clearRetainingCapacity();
        self.err = null;
        var cells: Grid = undefined;
        var blocks: Surface = undefined;
        sample(&self.terrain, self.key, &cells, &blocks);
        self.extent = meshTile(
            ctx.allocator,
            &cells,
            &blocks,
            width(self.key),
            &self.vertices,
        ) catch |err| blk: {
            self.err = err;
            break :blk undefined;
        };
    }
};

allocator: Allocator,
io: std.Io,
tiles: std.AutoHashMapUnmanaged(Key, Tile) = .empty,
leaves: std.ArrayList(Key) = .empty,
/// chunk columns drawn as voxels; everything else is covered by a leaf
columns: World.ColumnSet = .empty,
/// tiles to build, filled by the selection
queue: std.ArrayList(Key) = .empty,
scratch_keys: std.ArrayList(Key) = .empty,
pass: u64 = 0,
stats: Stats = .{},
/// the workers building tiles; heap-allocated, since it must not move
pool: *Pool,
/// for running jobs on the main thread, without workers
main_context: Pool.Context,
/// every job ever allocated, and the ones not in use
jobs: std.ArrayList(*LodJob) = .empty,
free_jobs: std.ArrayList(*LodJob) = .empty,
/// built tiles not taken in yet: polled, or left over when the upload had no room
finished: std.ArrayList(*Pool.Job) = .empty,
/// tiles being built
in_flight: std.AutoHashMapUnmanaged(Key, void) = .empty,
/// bumped by `clear`, so tiles of the terrain before it are dropped
epoch: u32 = 0,

/// No workers until `startWorkers`: tiles are built on the main thread meanwhile.
pub fn init(allocator: Allocator, io: std.Io) !Lod {
    const pool = try allocator.create(Pool);
    errdefer allocator.destroy(pool);
    pool.* = .{ .io = io, .allocator = allocator };
    return .{
        .allocator = allocator,
        .io = io,
        .pool = pool,
        .main_context = try .create(allocator, io),
    };
}

pub fn deinit(self: *Lod) void {
    // the workers stop before their jobs go
    self.pool.deinit();
    self.allocator.destroy(self.pool);
    self.main_context.destroy();
    for (self.jobs.items) |job| {
        job.vertices.deinit(self.allocator);
        self.allocator.destroy(job);
    }
    self.jobs.deinit(self.allocator);
    self.free_jobs.deinit(self.allocator);
    self.finished.deinit(self.allocator);
    self.in_flight.deinit(self.allocator);
    self.tiles.deinit(self.allocator);
    self.leaves.deinit(self.allocator);
    self.columns.deinit(self.allocator);
    self.queue.deinit(self.allocator);
    self.scratch_keys.deinit(self.allocator);
}

pub fn startWorkers(self: *Lod, count: usize) void {
    self.pool.start(count);
}

/// Stops the workers after their current jobs; the queued ones wait for `startWorkers`.
pub fn stopWorkers(self: *Lod) void {
    self.pool.stop();
}

/// Hot reload: points every job at this build's `run`, with the workers stopped.
pub fn reloaded(self: *Lod) void {
    for (self.jobs.items) |job| job.job.run = &LodJob.run;
}

/// Drops every tile; their mesh ranges are freed as of `frame`. Tiles still being
/// built are dropped when they finish.
pub fn clear(self: *Lod, arena: *MeshArena, frame: u64) !void {
    var it = self.tiles.valueIterator();
    while (it.next()) |tile| if (tile.mesh) |range| try arena.free(range, frame);
    self.tiles.clearRetainingCapacity();
    self.leaves.clearRetainingCapacity();
    self.columns.clearRetainingCapacity();
    self.in_flight.clearRetainingCapacity();
    self.epoch +%= 1;
    self.stats = .{};
}

const Selection = struct {
    world: *const World,
    world_config: World.Config,
    config: Config,
    /// camera chunk column
    cx: i32,
    cz: i32,

    /// Chebyshev distance in chunk columns from the camera's column to the tile (0 inside it).
    fn distance(s: *const Selection, key: Key) i32 {
        const n = width(key);
        const dx = @max(key.x * n - s.cx, s.cx - (key.x * n + n - 1), 0);
        const dz = @max(key.z * n - s.cz, s.cz - (key.z * n + n - 1), 0);
        return @max(dx, dz);
    }

    fn wantsSplit(s: *const Selection, key: Key) bool {
        const n = width(key);
        const r = @max(s.world_config.render_distance, 0);
        // only into chunks that `World` meshes
        if (key.level == 1) {
            const x0 = key.x * n;
            const z0 = key.z * n;
            return x0 >= s.cx - r and x0 + n - 1 <= s.cx + r and z0 >= s.cz - r and z0 + n - 1 <= s.cz + r;
        }
        const d = s.distance(key);
        return d < s.config.split_dist * n or d <= r;
    }

    /// Roots first, since nothing is drawn where one is missing; then nearest first, so
    /// detail sharpens around the camera before far away. A tile below the roots is
    /// only queued once its parent is drawn, so the order leaves no holes. Of two at the
    /// same distance, the coarser goes first: its children wait for it.
    fn buildsBefore(s: *const Selection, a: Key, b: Key) bool {
        const a_root = a.level == s.config.max_level;
        const b_root = b.level == s.config.max_level;
        if (a_root != b_root) return a_root;
        const da = s.distance(a);
        const db = s.distance(b);
        if (da != db) return da < db;
        return a.level > b.level;
    }
};

fn width(key: Key) i32 {
    return @as(i32, 1) << key.level;
}

fn children(key: Key) [4]Key {
    const level = key.level - 1;
    const x = key.x * 2;
    const z = key.z * 2;
    return .{
        .{ .level = level, .x = x, .z = z },
        .{ .level = level, .x = x + 1, .z = z },
        .{ .level = level, .x = x, .z = z + 1 },
        .{ .level = level, .x = x + 1, .z = z + 1 },
    };
}

pub fn update(
    self: *Lod,
    arena: *MeshArena,
    world: *const World,
    camera_pos: @Vector(3, f64),
    world_config: World.Config,
    config: Config,
    frame: u64,
) !void {
    const start = self.now();
    defer self.stats.update_ms = toMs(self.since(start));
    std.debug.assert(config.max_level >= 1);

    const center = Chunk.Pos.fromWorld(camera_pos);
    const s: Selection = .{
        .world = world,
        .world_config = world_config,
        .config = config,
        .cx = center.x,
        .cz = center.z,
    };
    self.pass += 1;
    self.stats.arena_full = false;
    // tiles built since the last frame, before the selection so it can use them
    var built = try self.collect(arena, frame);
    self.leaves.clearRetainingCapacity();
    self.columns.clearRetainingCapacity();
    self.queue.clearRetainingCapacity();

    const root_x = center.x >> config.max_level;
    const root_z = center.z >> config.max_level;
    var z = root_z - config.root_radius;
    while (z <= root_z + config.root_radius) : (z += 1) {
        var x = root_x - config.root_radius;
        while (x <= root_x + config.root_radius) : (x += 1) {
            try self.visit(&s, .{
                .level = config.max_level,
                .x = x,
                .z = z,
            });
        }
    }

    std.mem.sort(Key, self.queue.items, &s, Selection.buildsBefore);
    for (self.queue.items) |key| {
        if (self.in_flight.count() >= config.build_budget) break;
        if (self.in_flight.contains(key)) continue;
        try self.submit(world.terrain, key);
    }
    // without workers, the jobs run here and their tiles show next frame
    if (self.pool.workers == 0) {
        self.pool.runQueued(&self.main_context, std.math.maxInt(usize));
        built += try self.collect(arena, frame);
    }

    // free tiles the selection no longer reaches
    self.scratch_keys.clearRetainingCapacity();
    var it = self.tiles.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.used != self.pass) try self.scratch_keys.append(
            self.allocator,
            entry.key_ptr.*,
        );
    }
    for (self.scratch_keys.items) |key| {
        const tile = self.tiles.fetchRemove(key).?.value;
        if (tile.mesh) |range| try arena.free(range, frame);
    }

    self.stats.tiles = self.tiles.count();
    self.stats.leaves = @intCast(self.leaves.items.len);
    self.stats.pending = @intCast(self.queue.items.len);
    self.stats.in_flight = self.in_flight.count();
    self.stats.built_this_frame = @intCast(built);
}

/// Marks the tile as used and either splits it or records it as a leaf.
/// Tiles are only visited once built, except roots.
fn visit(self: *Lod, s: *const Selection, key: Key) !void {
    const tile = self.tiles.getPtr(key);
    if (tile) |t| t.used = self.pass;
    if (s.wantsSplit(key) and try self.childrenReady(s, key)) {
        for (children(key)) |child| {
            if (key.level == 1) {
                try self.columns.put(self.allocator, .{ child.x, child.z }, {});
            } else {
                try self.visit(s, child);
            }
        }
        return;
    }
    if (tile != null) {
        try self.leaves.append(self.allocator, key);
    } else {
        try self.queue.append(self.allocator, key);
    }
}

/// Whether every child can be drawn; queues the children that aren't built.
fn childrenReady(self: *Lod, s: *const Selection, key: Key) !bool {
    var ready = true;
    for (children(key)) |child| {
        if (key.level == 1) {
            if (!s.world.columnReady(child.x, child.z, s.world_config)) ready = false;
        } else if (self.tiles.getPtr(child)) |t| {
            t.used = self.pass;
        } else {
            ready = false;
            try self.queue.append(self.allocator, child);
        }
    }
    return ready;
}

/// Starts building the tile `key` of `terrain` on the workers.
fn submit(self: *Lod, terrain: Terrain, key: Key) !void {
    try self.in_flight.ensureUnusedCapacity(self.allocator, 1);
    const job = self.free_jobs.pop() orelse blk: {
        try self.jobs.ensureUnusedCapacity(self.allocator, 1);
        try self.free_jobs.ensureTotalCapacity(self.allocator, self.jobs.items.len + 1);
        try self.finished.ensureTotalCapacity(self.allocator, self.jobs.items.len + 1);
        const job = try self.allocator.create(LodJob);
        job.* = .{};
        self.jobs.appendAssumeCapacity(job);
        break :blk job;
    };
    job.terrain = terrain;
    job.key = key;
    job.epoch = self.epoch;
    self.pool.submit(&job.job) catch |err| {
        self.free_jobs.appendAssumeCapacity(job);
        return err;
    };
    self.in_flight.putAssumeCapacity(key, {});
}

/// Uploads the tiles the workers finished, as far as the arena and this frame's staging
/// have room, and returns how many; the rest wait (their parents are drawn meanwhile).
/// They count as used this pass, and go with the next one unless the selection reaches
/// them.
fn collect(self: *Lod, arena: *MeshArena, frame: u64) !u32 {
    // appended to the tiles the last frame had no room to upload
    try self.pool.poll(&self.finished);
    const finished = self.finished.items;
    var waiting: usize = 0;
    var built: u32 = 0;
    defer self.finished.shrinkRetainingCapacity(waiting);
    for (finished) |pool_job| {
        const job: *LodJob = @fieldParentPtr("job", pool_job);
        const vertices = job.vertices.items.len;
        if (job.epoch == self.epoch and job.err == null) {
            const room = arena.fits(vertices, 0, 0);
            if (!room) self.stats.arena_full = true;
            if (!room or !arena.canStage(vertices)) {
                finished[waiting] = pool_job;
                waiting += 1;
                continue;
            }
        }
        // the list has room for every job
        defer self.free_jobs.appendAssumeCapacity(job);
        // from before a `clear`
        if (job.epoch != self.epoch) continue;
        _ = self.in_flight.remove(job.key);
        if (job.err) |err| return err;
        var tile: Tile = .{
            .mesh = null,
            .extent = job.extent,
            .used = self.pass,
        };
        // `fits` made sure of the room
        if (vertices > 0) tile.mesh = (try arena.upload(job.vertices.items)).?;
        const entry = try self.tiles.getOrPut(self.allocator, job.key);
        // built twice: keep the first
        if (entry.found_existing) {
            if (tile.mesh) |range| try arena.free(range, frame);
            continue;
        }
        entry.value_ptr.* = tile;
        built += 1;
    }
    return built;
}

/// Queues draws for every leaf in view (in `frustum`, when given) into the pipeline's
/// current batch.
pub fn draw(
    self: *Lod,
    pipeline: *VoxelPipeline,
    camera_pos: @Vector(3, f64),
    frustum: ?math.Frustum,
) void {
    const start = self.now();
    var drawn: u32 = 0;
    var vertices: u64 = 0;
    for (self.leaves.items) |key| {
        const tile = self.tiles.get(key).?;
        const range = tile.mesh orelse continue;
        const scale = width(key);
        const blocks = Chunk.size * scale;
        const corner: @Vector(3, f64) = .{
            @floatFromInt(@as(i64, key.x) * blocks),
            @floatFromInt(@as(i64, tile.extent.base) * scale),
            @floatFromInt(@as(i64, key.z) * blocks),
        };
        const origin: math.Vec3 = @floatCast(corner - camera_pos);
        const size: math.Vec3 = .{
            @floatFromInt(blocks),
            @floatFromInt(tile.extent.height * scale),
            @floatFromInt(blocks),
        };
        if (frustum) |f| if (!f.intersectsAabb(origin, origin + size)) continue;
        _ = pipeline.queue(origin, size, range, @floatFromInt(scale));
        drawn += 1;
        vertices += range.count;
    }
    self.stats.drawn = drawn;
    self.stats.drawn_vertices = vertices;
    self.stats.draw_ms = toMs(self.since(start));
}

fn now(self: *const Lod) std.Io.Timestamp {
    return .now(self.io, .awake);
}

fn since(self: *const Lod, start: std.Io.Timestamp) u64 {
    return @intCast(@max(start.untilNow(self.io, .awake).nanoseconds, 0));
}

fn toMs(ns: u64) f32 {
    return @floatCast(@as(f64, @floatFromInt(ns)) / std.time.ns_per_ms);
}

// Tile meshing

pub const grid_size = Chunk.size + 2;
/// Top of each cell of a tile plus a one-cell border, in cells, as [z][x].
pub const Grid = [grid_size][grid_size]i32;
/// Surface block of each cell of a tile, as [z][x].
pub const Surface = [Chunk.size][Chunk.size]BlockId;

/// How far border faces reach below the lower side, in cells, to hide cracks
/// against neighbors of another level.
const skirt = 2;
/// Steeper drops than this (in blocks) show stone instead of the surface block.
const cliff_blocks = 4;
/// Forest cover (see `Terrain.forestCover`) above which a cell shows tree canopy.
const forest_cover = 0.5;
/// How far the canopy sits above the ground, in blocks; within `cliff_blocks`
/// so forest edges show leaves rather than stone.
const canopy_blocks = 4;

/// Vertical span of a tile mesh, in cells: vertex y is relative to `base`.
pub const Extent = struct {
    base: i32,
    height: i32,
};

/// Samples the terrain at the center of each cell of the tile and its border.
pub fn sample(terrain: *const Terrain, key: Key, cells: *Grid, blocks: *Surface) void {
    const scale = width(key);
    const x0 = key.x * Chunk.size * scale;
    const z0 = key.z * Chunk.size * scale;
    for (cells, 0..) |*row, gz| {
        for (row, 0..) |*cell, gx| {
            const bx = x0 + (@as(i32, @intCast(gx)) - 1) * scale + @divFloor(scale, 2);
            const bz = z0 + (@as(i32, @intCast(gz)) - 1) * scale + @divFloor(scale, 2);
            var h = terrain.height(bx, bz);
            var surface = terrain.surfaceAt(bx, bz, h);
            if (h < Terrain.sea_level) {
                // the sea surface, drawn opaque at this distance
                h = Terrain.sea_level;
                surface = .water;
            } else if (terrain.canopyAt(bx, bz, h, surface, forest_cover)) |canopy| {
                // dense forest reads as a raised canopy instead of the ground under it
                h += canopy_blocks;
                surface = canopy;
            }
            // top of the surface block, rounded to whole cells
            cell.* = @divFloor(h + 1 + @divFloor(scale, 2), scale);
            const interior = gx >= 1 and gx <= Chunk.size and gz >= 1 and gz <= Chunk.size;
            if (interior) blocks[gz - 1][gx - 1] = surface;
        }
    }
}

/// Appends the mesh of one tile to `out`: cell tops (merged into runs along x),
/// cliff sides between cells, and skirts around the tile edge. Positions are in
/// cells; the shader scales them by `scale`.
pub fn meshTile(
    allocator: Allocator,
    cells: *const Grid,
    blocks: *const Surface,
    scale: i32,
    out: *std.ArrayList(mesher.Vertex),
) !Extent {
    var lowest: i32 = std.math.maxInt(i32);
    var highest: i32 = std.math.minInt(i32);
    for (cells, 0..) |row, gz| {
        for (row, 0..) |t, gx| {
            lowest = @min(lowest, t);
            const interior = gx >= 1 and gx <= Chunk.size and gz >= 1 and gz <= Chunk.size;
            if (interior) highest = @max(highest, t);
        }
    }
    const base = lowest - skirt;

    for (0..Chunk.size) |z| {
        var x: usize = 0;
        while (x < Chunk.size) {
            const t = cells[z + 1][x + 1];
            const block = blocks[z][x];
            var end = x + 1;
            while (end < Chunk.size and cells[z + 1][end + 1] == t and blocks[z][end] == block) end += 1;
            const y = t - base;
            try emitFace(
                allocator,
                out,
                2,
                .{ @intCast(x), y, @intCast(z) },
                .{ @intCast(end), y, @intCast(z + 1) },
                block.color(),
            );
            x = end;
        }
    }

    // face index (as in the mesher) and neighbor direction
    const sides = [4]struct { face: u32, dx: i32, dz: i32 }{
        .{ .face = 0, .dx = 1, .dz = 0 },
        .{ .face = 1, .dx = -1, .dz = 0 },
        .{ .face = 4, .dx = 0, .dz = 1 },
        .{ .face = 5, .dx = 0, .dz = -1 },
    };
    for (0..Chunk.size) |z| {
        for (0..Chunk.size) |x| {
            const t = cells[z + 1][x + 1];
            const xi: i32 = @intCast(x);
            const zi: i32 = @intCast(z);
            for (sides) |side| {
                const nx = xi + side.dx;
                const nz = zi + side.dz;
                const nt = cells[@intCast(nz + 1)][@intCast(nx + 1)];
                const border = nx < 0 or nx >= Chunk.size or nz < 0 or nz >= Chunk.size;
                const bottom = if (border) @min(nt, t) - skirt else nt;
                if (bottom >= t) continue;
                const cliff = (t - nt) * scale > cliff_blocks;
                const color = if (cliff) BlockId.stone.color() else blocks[z][x].color();
                try emitFace(
                    allocator,
                    out,
                    side.face,
                    .{ xi, bottom - base, zi },
                    .{ xi + 1, t - base, zi + 1 },
                    color,
                );
            }
        }
    }

    return .{ .base = base, .height = highest - base };
}

/// One face of the box [lo, hi] (in tile-local cells), as a quad in the mesher's corner order.
fn emitFace(
    allocator: Allocator,
    out: *std.ArrayList(mesher.Vertex),
    face_index: u32,
    lo: [3]i32,
    hi: [3]i32,
    color: u32,
) !void {
    const face = mesher.faces[face_index];
    const quad = try out.addManyAsArray(allocator, 4);
    for (quad, mesher.corner_uv) |*vertex, uv| {
        var p: [3]u32 = undefined;
        for (&p, 0..) |*c, a| {
            const high = if (face.normal[a] != 0) face.normal[a] > 0 else if (face.u[a] != 0) uv[0] == 1 else uv[1] == 1;
            // y can exceed the 6-bit vertex range on extreme tiles; flatten those
            c.* = @intCast(std.math.clamp(if (high) hi[a] else lo[a], 0, 63));
        }
        vertex.* = .init(p[0], p[1], p[2], face_index, 3, color);
        // no light data this far out: lit as open ground
        vertex.data |= mesher.full_sky;
    }
}

const testing = std.testing;

fn flatTile(cells: *Grid, blocks: *Surface, height: i32) void {
    for (cells) |*row| @memset(row, height);
    for (blocks) |*row| @memset(row, .grass);
}

test "flat tile is one top run per row plus skirts" {
    var cells: Grid = undefined;
    var blocks: Surface = undefined;
    flatTile(&cells, &blocks, 5);
    var out: std.ArrayList(mesher.Vertex) = .empty;
    defer out.deinit(testing.allocator);
    const extent = try meshTile(testing.allocator, &cells, &blocks, 2, &out);
    try testing.expectEqual(@as(usize, (32 + 32 * 4) * 4), out.items.len);
    try testing.expectEqual(Extent{ .base = 3, .height = 2 }, extent);
}

test "a raised cell splits its row and gets four sides" {
    var cells: Grid = undefined;
    var blocks: Surface = undefined;
    flatTile(&cells, &blocks, 5);
    cells[10][10] = 6;
    var out: std.ArrayList(mesher.Vertex) = .empty;
    defer out.deinit(testing.allocator);
    _ = try meshTile(testing.allocator, &cells, &blocks, 2, &out);
    try testing.expectEqual(@as(usize, (34 + 4 + 32 * 4) * 4), out.items.len);
}

test "tiles of real terrain fit the vertex format at every level" {
    const terrain: Terrain = .{ .seed = 1337 };
    var cells: Grid = undefined;
    var blocks: Surface = undefined;
    var out: std.ArrayList(mesher.Vertex) = .empty;
    defer out.deinit(testing.allocator);
    for (1..7) |level| {
        var i: i32 = -3;
        while (i <= 3) : (i += 1) {
            const key: Key = .{
                .level = @intCast(level),
                .x = i * 5,
                .z = -i * 3,
            };
            sample(&terrain, key, &cells, &blocks);
            out.clearRetainingCapacity();
            const extent = try meshTile(testing.allocator, &cells, &blocks, width(key), &out);
            try testing.expect(extent.height <= 63);
            try testing.expect(out.items.len <= Chunk.volume / 2 * 6 * 4);
        }
    }
}

test "tiles built on the workers match tiles built directly" {
    var lod = try Lod.init(testing.allocator, testing.io);
    defer lod.deinit();
    lod.startWorkers(default_workers);
    const terrain: Terrain = .{ .seed = 1337 };
    var keys: [12]Key = undefined;
    for (&keys, 0..) |*key, i| {
        const n: i32 = @intCast(i);
        key.* = .{
            .level = @intCast(1 + i % 6),
            .x = n * 3 - 17,
            .z = 11 - n * 2,
        };
        try lod.submit(terrain, key.*);
    }
    lod.pool.help(&lod.main_context, true);
    try lod.pool.poll(&lod.finished);
    try testing.expectEqual(keys.len, lod.finished.items.len);

    var cells: Grid = undefined;
    var blocks: Surface = undefined;
    var direct: std.ArrayList(mesher.Vertex) = .empty;
    defer direct.deinit(testing.allocator);
    for (lod.finished.items) |pool_job| {
        const job: *LodJob = @fieldParentPtr("job", pool_job);
        try testing.expectEqual(null, job.err);
        sample(&terrain, job.key, &cells, &blocks);
        direct.clearRetainingCapacity();
        const extent = try meshTile(testing.allocator, &cells, &blocks, width(job.key), &direct);
        try testing.expectEqual(extent, job.extent);
        try testing.expectEqualSlices(mesher.Vertex, direct.items, job.vertices.items);
        try testing.expect(lod.in_flight.contains(job.key));
    }
}

test "roots build first, then the tiles nearest the camera, whatever their level" {
    const s: Selection = .{
        .world = undefined,
        .world_config = undefined,
        .config = .{
            .max_level = 6,
            .root_radius = 3,
            .split_dist = 3,
            .build_budget = 8,
        },
        .cx = 0,
        .cz = 0,
    };
    var keys = [_]Key{
        // far and coarse
        .{ .level = 5, .x = 3, .z = 0 },
        // around the camera, fine
        .{ .level = 2, .x = 0, .z = 0 },
        // a root, far away
        .{ .level = 6, .x = -3, .z = 2 },
        // around the camera too, coarser than the level-2 one
        .{ .level = 3, .x = 0, .z = 0 },
        // a little out
        .{ .level = 2, .x = 2, .z = 0 },
    };
    std.mem.sort(Key, &keys, &s, Selection.buildsBefore);
    try testing.expectEqualSlices(Key, &.{
        .{ .level = 6, .x = -3, .z = 2 },
        .{ .level = 3, .x = 0, .z = 0 },
        .{ .level = 2, .x = 0, .z = 0 },
        .{ .level = 2, .x = 2, .z = 0 },
        .{ .level = 5, .x = 3, .z = 0 },
    }, &keys);
}
