//! Deterministic heightmap terrain from seeded value-noise fBm, down to a bedrock
//! floor at `world_bottom`, with caves carved out of it: winding tunnels
//! (worms.zig) and caverns from 3D gradient noise.
//!
//! What the surface looks like where (heights, surface blocks, trees, plants) is up
//! to the biomes (biome.zig); caves, ores and the bedrock are the same everywhere.
//!
//! Every block is a pure function of (seed, world position), so chunks can be
//! generated in any order and their borders always line up.

const std = @import("std");
const builtin = @import("builtin");
const Chunk = @import("Chunk.zig");
const BlockId = @import("block.zig").BlockId;
const worms = @import("worms.zig");
const Sphere = worms.Sphere;
pub const biome = @import("biome.zig");
const mountains = @import("biomes/mountains.zig");

const Terrain = @This();

seed: u64,
/// shared cache of tunnel systems, or null to walk them every time
worm_cache: ?*worms.Cache = null,

pub const sea_level = 24;
pub const snow_line = mountains.snow_line;
pub const treeline = mountains.treeline;
const alpine_jitter = mountains.alpine_jitter;
/// Surface heights stay below this.
pub const max_height = mountains.max_height;
/// Ground that drops this many blocks to a neighbor or more is a bare rock face.
pub const cliff_slope = 4;
/// y of the lowest block, always bedrock; nothing is below it.
pub const world_bottom = -64;
/// Bedrock fades out over this many blocks above `world_bottom`.
const bedrock_layers = 5;
/// Stone turns into deepstone below this, mixing over the blocks just under it.
const deepstone_line = 7;

/// Surface height (y of the top solid block) of the column at (x, z). Columns below
/// `sea_level` are flooded up to it.
pub fn height(self: Terrain, x: i32, z: i32) i32 {
    const fx: f32 = @floatFromInt(x);
    const fz: f32 = @floatFromInt(z);
    return @intFromFloat(@floor(biome.height(self, fx, fz, biome.weights(self, fx, fz))));
}

/// The base biome whose surface, trees and plants the column at (x, z) has.
pub fn biomeAt(self: Terrain, x: i32, z: i32) biome.Id {
    const w = biome.weights(self, @floatFromInt(x), @floatFromInt(z));
    return biome.dominant(self, x, z, w);
}

/// Name of the biome at (x, z) for display: a relief biome where it covers at least
/// half the ground, the base biome otherwise.
pub fn biomeName(self: Terrain, x: i32, z: i32) [:0]const u8 {
    const fx: f32 = @floatFromInt(x);
    const fz: f32 = @floatFromInt(z);
    if (biome.reliefAt(self, fx, fz)) |r| return biome.relief[r].name;
    return biome.get(self.biomeAt(x, z)).name;
}

/// How much of a mountain range (x, z) is in: 0 in the lowlands, 1 well inside one.
pub fn mountainWeight(self: Terrain, x: f32, z: f32) f32 {
    return mountains.weight(self, x, z);
}

/// Surface heights of one chunk column; shared by every chunk stacked in it.
pub const Heightmap = struct {
    /// world x, z of the column's minimum corner
    x: i32,
    z: i32,
    heights: [Chunk.size][Chunk.size]i32,
    /// top block of each column (`surfaceAt`)
    surfaces: [Chunk.size][Chunk.size]BlockId,
    /// base biome of each column (`biomeAt`)
    biomes: [Chunk.size][Chunk.size]biome.Id,
    min: i32,
    max: i32,
    /// every tree with a block in the column, including ones rooted in a neighbor
    trees: [max_column_trees]Tree,
    tree_count: usize,
    /// every wanderer's home with a block in the column
    homes: [max_column_homes]Home,
    home_count: usize,
    /// y of the highest block in the column, trees included
    top: i32,
    /// highest y caves may carve in each column (`ceilingOf`)
    ceilings: [Chunk.size][Chunk.size]i32,
    ceiling_max: i32,
    /// tunnel spheres overlapping the column
    spheres: [max_spheres]Sphere,
    sphere_count: usize,

    /// The tunnel spheres collected for the column.
    pub fn tunnels(self: *const Heightmap) []const Sphere {
        return self.spheres[0..@min(self.sphere_count, max_spheres)];
    }
};

/// Tunnels are collected this far around a column, so the trees rooted near it can
/// check whether their ground is carved.
const sphere_pad = tree_reach + tree_cell;
const max_spheres = 3072;
const max_padded_spheres = 6144;

pub fn heightmap(self: Terrain, column_x: i32, column_z: i32, map: *Heightmap) void {
    map.x = column_x * Chunk.size;
    map.z = column_z * Chunk.size;
    map.min = std.math.maxInt(i32);
    map.max = std.math.minInt(i32);
    map.ceiling_max = std.math.minInt(i32);
    // with a one-block border for the neighbors of the edge columns
    var padded: [Chunk.size + 2][Chunk.size + 2]i32 = undefined;
    for (&padded, 0..) |*row, pz| {
        for (row, 0..) |*h, px| h.* = self.height(
            map.x + @as(i32, @intCast(px)) - 1,
            map.z + @as(i32, @intCast(pz)) - 1,
        );
    }
    for (0..Chunk.size) |z| {
        for (0..Chunk.size) |x| {
            const h = padded[z + 1][x + 1];
            const wx = map.x + @as(i32, @intCast(x));
            const wz = map.z + @as(i32, @intCast(z));
            const neighbors = [4]i32{
                padded[z + 1][x],
                padded[z + 1][x + 2],
                padded[z][x + 1],
                padded[z + 2][x + 1],
            };
            const b = self.biomeAt(wx, wz);
            map.heights[z][x] = h;
            map.biomes[z][x] = b;
            map.surfaces[z][x] = self.topBlock(wx, wz, h, slopeOf(h, neighbors), b);
            map.min = @min(map.min, h);
            map.max = @max(map.max, h);
            const c = ceilingOf(h, neighbors, self.entrance(wx, wz));
            map.ceilings[z][x] = c;
            map.ceiling_max = @max(map.ceiling_max, c);
        }
    }
    var padded_spheres: [max_padded_spheres]Sphere = undefined;
    const count = worms.collect(
        self,
        map.x - sphere_pad,
        map.z - sphere_pad,
        map.x + Chunk.size - 1 + sphere_pad,
        map.z + Chunk.size - 1 + sphere_pad,
        &padded_spheres,
    );
    if (builtin.is_test) std.debug.assert(count <= max_padded_spheres);
    const near = padded_spheres[0..@min(count, max_padded_spheres)];
    map.tree_count = self.treesNear(
        map.x,
        map.z,
        map.x + Chunk.size - 1,
        map.z + Chunk.size - 1,
        near,
        &map.trees,
    );
    // only the ones overlapping the column are kept
    const lo = [3]i32{ map.x, std.math.minInt(i32) / 2, map.z };
    const hi = [3]i32{ map.x + Chunk.size - 1, std.math.maxInt(i32) / 2, map.z + Chunk.size - 1 };
    map.sphere_count = 0;
    for (near) |s| {
        if (!s.overlaps(lo, hi)) continue;
        if (map.sphere_count < max_spheres) map.spheres[map.sphere_count] = s;
        map.sphere_count += 1;
    }
    if (builtin.is_test) std.debug.assert(map.sphere_count <= max_spheres);
    // plants stand one above the surface
    map.top = map.max + 1;
    for (map.trees[0..map.tree_count]) |t| map.top = @max(map.top, t.top());
    map.home_count = self.homesNear(
        map.x,
        map.z,
        map.x + Chunk.size - 1,
        map.z + Chunk.size - 1,
        &map.homes,
    );
    for (map.homes[0..map.home_count]) |h| map.top = @max(map.top, h.top());
}

pub const Content = union(enum) {
    /// every block is this one
    uniform: BlockId,
    /// needs `fill`
    mixed,
};

/// What the chunk at height `chunk_y` of `map`'s column contains, without generating
/// it. Samples the chunk's cave lattice into `caves` for `fill`.
pub fn classify(self: Terrain, chunk_y: i32, map: *const Heightmap, caves: *Caves) Content {
    const y0 = chunk_y * Chunk.size;
    const y1 = y0 + Chunk.size - 1;
    caves.any = false;
    caves.tunnels = false;
    if (y0 > @max(map.top, sea_level)) return .{ .uniform = .air };
    if (y1 < world_bottom) return .{ .uniform = .bedrock };
    if (y1 >= cave_floor and y0 <= map.ceiling_max) {
        self.sampleCaves(map, y0, caves);
        caves.tunnels = tunnelsCross(map, y0);
    }
    // blocks at least `stone_depth` below the surface are stone (deepstone further
    // down), unless a cave or an ore vein runs through
    if (y1 <= map.min - stone_depth and !caves.any and !caves.tunnels) {
        var veins_buffer: [max_veins]Vein = undefined;
        const has_ore = self.veins(
            @divExact(map.x, Chunk.size),
            chunk_y,
            @divExact(map.z, Chunk.size),
            &veins_buffer,
        ) > 0;
        if (!has_ore and y0 >= deepstone_line) return .{ .uniform = .stone };
        if (!has_ore and y1 < 0 and y0 >= world_bottom + bedrock_layers) return .{ .uniform = .deepstone };
    }
    return .mixed;
}

/// Whether a tunnel sphere of `map` may carve a block of the chunk at height `y0`.
fn tunnelsCross(map: *const Heightmap, y0: i32) bool {
    const lo = [3]i32{ map.x, @max(y0, cave_floor), map.z };
    const hi = [3]i32{ map.x + Chunk.size - 1, @min(y0 + Chunk.size - 1, map.ceiling_max), map.z + Chunk.size - 1 };
    if (lo[1] > hi[1]) return false;
    for (map.tunnels()) |s| {
        if (s.overlaps(lo, hi)) return true;
    }
    return false;
}

/// Fills `blocks` for the chunk at height `chunk_y` of `map`'s column, whose caves
/// `classify` sampled.
pub fn fill(
    self: Terrain,
    chunk_y: i32,
    map: *const Heightmap,
    caves: *const Caves,
    blocks: *Chunk.Blocks,
) void {
    const y0 = chunk_y * Chunk.size;
    for (0..Chunk.size) |y| {
        const wy = y0 + @as(i32, @intCast(y));
        for (0..Chunk.size) |z| {
            for (0..Chunk.size) |x| {
                blocks[
                    Chunk.index(
                        x,
                        y,
                        z,
                    )
                ] = self.ground(
                    map.x + @as(i32, @intCast(x)),
                    wy,
                    map.z + @as(i32, @intCast(z)),
                    map.heights[z][x],
                    map.surfaces[z][x],
                    map.biomes[z][x],
                );
            }
        }
    }
    // before the caves, so they cut through the veins and show them on their walls
    self.placeOres(chunk_y, map, blocks);
    if (caves.any) carve(y0, map, caves, blocks);
    if (caves.tunnels) carveTunnels(y0, map, blocks);

    // trees only grow into air, so a canopy never cuts into a neighboring hillside (or the sea)
    const lo: @Vector(3, i32) = .{ map.x, y0, map.z };
    const hi = lo + @as(@Vector(3, i32), @splat(Chunk.size - 1));
    for (map.trees[0..map.tree_count]) |t| {
        const t_lo = @max(lo, @Vector(3, i32){ t.x - tree_reach, t.bottom(), t.z - tree_reach });
        const t_hi = @min(hi, @Vector(3, i32){ t.x + tree_reach, t.top(), t.z + tree_reach });
        var wy = t_lo[1];
        while (wy <= t_hi[1]) : (wy += 1) {
            var wz = t_lo[2];
            while (wz <= t_hi[2]) : (wz += 1) {
                var wx = t_lo[0];
                while (wx <= t_hi[0]) : (wx += 1) {
                    const b = self.treeBlock(t, wx, wy, wz) orelse continue;
                    const i = Chunk.index(
                        @intCast(wx - lo[0]),
                        @intCast(wy - lo[1]),
                        @intCast(wz - lo[2]),
                    );
                    if (blocks[i] == .air) blocks[i] = b;
                }
            }
        }
    }

    // plants after the trees, so a trunk or a low branch wins
    for (0..Chunk.size) |z| {
        for (0..Chunk.size) |x| {
            const surface = map.heights[z][x];
            const y = surface + 1 - y0;
            if (y < 0 or y >= Chunk.size) continue;
            const ground_block = map.surfaces[z][x];
            const b = biome.get(map.biomes[z][x]);
            if (!b.growsPlantsOn(ground_block)) continue;
            const wx = map.x + @as(i32, @intCast(x));
            const wz = map.z + @as(i32, @intCast(z));
            const plant = b.plant(self, wx, wz) orelse continue;
            const i = Chunk.index(x, @intCast(y), z);
            if (blocks[i] != .air) continue;
            // the ground under it may be carved out, here or in the chunk below
            const on_ground = if (y > 0)
                blocks[Chunk.index(x, @intCast(y - 1), z)] == ground_block
            else
                !self.carved(wx, surface, wz, map.tunnels());
            if (on_ground) blocks[i] = plant;
        }
    }

    // homes last: they are cleared of whatever grew there
    for (map.homes[0..map.home_count]) |h| {
        const h_lo = @max(lo, @Vector(3, i32){ h.x - home_reach, h.bottom(), h.z - home_reach });
        const h_hi = @min(hi, @Vector(3, i32){ h.x + home_reach, h.top(), h.z + home_reach });
        var wy = h_lo[1];
        while (wy <= h_hi[1]) : (wy += 1) {
            var wz = h_lo[2];
            while (wz <= h_hi[2]) : (wz += 1) {
                var wx = h_lo[0];
                while (wx <= h_hi[0]) : (wx += 1) {
                    blocks[
                        Chunk.index(
                            @intCast(wx - lo[0]),
                            @intCast(wy - lo[1]),
                            @intCast(wz - lo[2]),
                        )
                    ] = h.block(wx, wy, wz) orelse continue;
                }
            }
        }
    }
}

/// The generated block at (x, y, z), as `fill` makes it. Slow where caves may be: for
/// physics at the edge of the loaded world, and tests.
pub fn block(self: Terrain, x: i32, y: i32, z: i32) BlockId {
    return self.blockWith(x, y, z, null);
}

/// `block`, with the tunnel spheres within `sphere_pad` of (x, z) (sideways) if the
/// caller has them, or null to collect them when needed.
fn blockWith(self: Terrain, x: i32, y: i32, z: i32, spheres: ?[]const Sphere) BlockId {
    var homes: [1]Home = undefined;
    if (self.homesNear(x, z, x, z, &homes) > 0) {
        if (homes[0].block(x, y, z)) |home_block| return home_block;
    }
    const surface = self.height(x, z);
    const b = self.biomeAt(x, z);
    const top = self.surfaceWith(x, z, surface, b);
    var ground_block = self.ground(x, y, z, surface, top, b);
    if (ground_block == .stone or ground_block == .deepstone) ground_block = self.oreAt(
        x,
        y,
        z,
    ) orelse ground_block;
    if (ground_block == .water) return ground_block;
    if (ground_block != .air and !self.carved(x, y, z, spheres)) return ground_block;
    // the first tree wins, as in `fill`
    var trees: [max_point_trees]Tree = undefined;
    const count = self.treesNear(x, z, x, z, spheres, &trees);
    for (trees[0..count]) |t| {
        if (self.treeBlock(t, x, y, z)) |tree_block| return tree_block;
    }
    // a plant, as `fill` puts them
    if (y == surface + 1 and biome.get(b).growsPlantsOn(top)) {
        if (biome.get(b).plant(self, x, z)) |plant| {
            if (!self.carved(x, surface, z, spheres)) return plant;
        }
    }
    return .air;
}

/// A biome to look for: a base one, or a relief one by its index in `biome.relief`.
pub const BiomeTarget = union(enum) {
    base: biome.Id,
    relief: usize,
};

/// Every biome's name: the base biomes, then the relief ones (`biomeTarget` gives the
/// target for an index).
pub const biome_names = blk: {
    var names: [biome.base.len + biome.relief.len][:0]const u8 = undefined;
    for (biome.base, 0..) |b, i| names[i] = b.name;
    for (biome.relief, biome.base.len..) |r, i| names[i] = r.name;
    break :blk names;
};

/// The biome `biome_names[index]` names.
pub fn biomeTarget(index: usize) BiomeTarget {
    if (index < biome.base.len) return .{ .base = @fromBackingInt(@intCast(index)) };
    return .{ .relief = index - biome.base.len };
}

/// The biome `name` names, as typed: case doesn't matter, underscores stand for spaces,
/// and any start of a name that fits only one biome will do ("tropical").
pub fn biomeByName(name: []const u8) ?BiomeTarget {
    if (name.len == 0) return null;
    var found: ?usize = null;
    for (biome_names, 0..) |full, i| {
        if (name.len > full.len) continue;
        const fits = for (name, full[0..name.len]) |a, b| {
            const typed = if (a == '_') ' ' else std.ascii.toLower(a);
            if (typed != b) break false;
        } else true;
        if (!fits) continue;
        // a whole name wins over names it starts
        if (name.len == full.len) return biomeTarget(i);
        if (found != null) return null;
        found = i;
    }
    return biomeTarget(found orelse return null);
}

/// Spacing of the points `findBiome` looks at, in blocks.
const find_step = 32;

/// A dry-land column well inside `target` (all of a base biome's weight, or 0.9 of a
/// relief one's), looking outward from (x, z) in square rings `find_step` apart up to
/// `max_radius` blocks; the nearest one of the first ring that has any.
pub fn findBiome(self: Terrain, x: i32, z: i32, target: BiomeTarget, max_radius: i32) ?[2]i32 {
    const rings = @divFloor(max_radius, find_step);
    var ring: i32 = 0;
    while (ring <= rings) : (ring += 1) {
        var best: ?[2]i32 = null;
        var best_d: i64 = std.math.maxInt(i64);
        var rz = -ring;
        while (rz <= ring) : (rz += 1) {
            // the whole row on the ring's top and bottom, just its ends in between
            const edge = @abs(rz) == ring;
            var rx = -ring;
            while (rx <= ring) : (rx += if (edge or ring == 0) 1 else 2 * ring) {
                const px = x + rx * find_step;
                const pz = z + rz * find_step;
                const d = @as(i64, rx) * rx + @as(i64, rz) * rz;
                if (d >= best_d or !self.isInside(px, pz, target)) continue;
                best = .{ px, pz };
                best_d = d;
            }
        }
        if (best) |b| return b;
    }
    return null;
}

/// Whether (x, z) is dry land well inside `target`.
fn isInside(self: Terrain, x: i32, z: i32, target: BiomeTarget) bool {
    const fx: f32 = @floatFromInt(x);
    const fz: f32 = @floatFromInt(z);
    switch (target) {
        // the climate first: it's cheaper than the height
        .base => |id| if (biome.weights(self, fx, fz)[@backingInt(id)] < 1) return false,
        .relief => |i| if (biome.relief[i].weight(self, fx, fz) < 0.9) return false,
    }
    return self.height(x, z) > sea_level;
}

/// A column near (x, z), stepping along +x, whose surface block isn't carved out by a
/// cave: its x, surface height and z.
pub fn spawnColumn(self: Terrain, x: i32, z: i32) [3]i32 {
    var sx = x;
    while (self.carved(sx, self.height(sx, z), z, null)) sx += 1;
    return .{ sx, self.height(sx, z), z };
}

/// The top block of the column at (x, z), whose surface height is `surface`.
pub fn surfaceAt(self: Terrain, x: i32, z: i32, surface: i32) BlockId {
    return self.surfaceWith(x, z, surface, self.biomeAt(x, z));
}

/// `surfaceAt`, for a column of biome `b`.
fn surfaceWith(self: Terrain, x: i32, z: i32, surface: i32, b: biome.Id) BlockId {
    const neighbors = [4]i32{
        self.height(x - 1, z),
        self.height(x + 1, z),
        self.height(x, z - 1),
        self.height(x, z + 1),
    };
    return self.topBlock(x, z, surface, slopeOf(surface, neighbors), b);
}

/// The largest drop or rise from a column with surface height `surface` to its
/// `neighbors`.
fn slopeOf(surface: i32, neighbors: [4]i32) i32 {
    var slope: i32 = 0;
    for (neighbors) |n| slope = @max(slope, @as(i32, @intCast(@abs(n - surface))));
    return slope;
}

/// The top block of the column at (x, z) of biome `b`, with surface height `surface`
/// and `slope` (`slopeOf`): sand on beaches and the sea floor, bare rock on cliffs,
/// then whatever a relief biome claims (snow, rock and scree up high), then the base
/// biome's ground.
fn topBlock(self: Terrain, x: i32, z: i32, surface: i32, slope: i32, b: biome.Id) BlockId {
    if (surface <= sea_level + 1) return biome.get(b).shore;
    if (slope >= cliff_slope) return .stone;
    const col: biome.Column = .{ .x = x, .z = z, .surface = surface, .slope = slope };
    for (biome.relief) |r| {
        if (r.top(self, col)) |top| return top;
    }
    return biome.get(b).top(self, col);
}

const stone_depth = 10;

/// The block at (x, y, z) of a column of biome `biome_id` with surface height `surface`
/// and top block `top`, before caves and trees: `blockAt`, with deepstone and bedrock
/// deep down.
fn ground(
    self: Terrain,
    x: i32,
    y: i32,
    z: i32,
    surface: i32,
    top: BlockId,
    biome_id: biome.Id,
) BlockId {
    const b = blockAt(y, surface, top, biome_id);
    if (b != .stone or y >= deepstone_line) return b;
    if (y < world_bottom + bedrock_layers) {
        // always at the bottom, thinning out above it
        const above: u64 = @intCast(@max(y - world_bottom, 0));
        if (self.hash3(x, y, z, 20) % bedrock_layers < bedrock_layers - above) return .bedrock;
    }
    if (y < 0) return .deepstone;
    // mixed in with stone, more of it lower down
    const below: u64 = @intCast(deepstone_line - y);
    return if (self.hash3(x, y, z, 21) % (deepstone_line + 1) < below) .deepstone else .stone;
}

/// The block at height `y` of a column of biome `b` with surface height `surface` and
/// top block `top`.
fn blockAt(y: i32, surface: i32, top: BlockId, b: biome.Id) BlockId {
    if (y > surface) {
        if (y > sea_level) return .air;
        return if (y == sea_level) biome.get(b).water_top else .water;
    }
    if (y == surface) return top;
    const depth = surface - y;
    if (biome.get(b).subsurface(top, depth)) |under| return under;
    return switch (top) {
        .sand => if (depth < 4) .sand else if (depth < stone_depth) .gravel else .stone,
        .grass => if (depth < 4) .dirt else .stone,
        .gravel => if (depth < 3) .gravel else .stone,
        // rock faces, high rock and snowfields sit straight on stone
        else => .stone,
    };
}

pub const Tree = struct {
    /// trunk column
    x: i32,
    z: i32,
    /// y of the lowest trunk block (one above the surface)
    base: i32,
    /// trunk length; the canopy tops out one block above it
    height: i32,
    kind: Kind,

    pub const Kind = enum { oak, spruce, palm, bamboo, cactus, willow, acacia };

    /// y of the highest block
    pub fn top(self: Tree) i32 {
        return self.base + self.height;
    }

    /// y of the lowest block, where the ground next to the trunk is lower (bamboo's
    /// trunk stands where the slope is at most 1, but a diagonal stalk may be 3 lower)
    fn bottom(self: Tree) i32 {
        return if (self.kind == .bamboo) self.base - 3 else self.base;
    }
};

/// A tiny home that a wanderer lives in (game/Villagers.zig): a room of 3×3 under a flat
/// roof, with a door, windows, a bed and a lamp.
pub const Home = struct {
    /// the cell of the home grid it is in, which tells it from the others
    cell: [2]i32,
    /// the middle of the room
    x: i32,
    z: i32,
    /// y of the floor's blocks; the ground around is as high, or one lower
    floor: i32,
    /// the side the door is on
    door: [2]i32,
    wall: BlockId,
    post: BlockId,

    /// The block the feet are in, in the middle of the room.
    pub fn inside(self: Home) [3]i32 {
        return .{ self.x, self.floor + 1, self.z };
    }

    /// The same some blocks out of the door.
    pub fn outside(self: Home) [3]i32 {
        return .{ self.x + 5 * self.door[0], self.floor + 1, self.z + 5 * self.door[1] };
    }

    /// Whether it is there in `world`: not in chunks saved before there were homes, nor
    /// once someone took it down. Its corner posts tell; null blocks aren't loaded.
    pub fn stands(self: Home, world: anytype) bool {
        for ([_]i32{ -2, 2 }) |dz| for ([_]i32{ -2, 2 }) |dx| {
            const id = world.getBlock(self.x + dx, self.floor + 1, self.z + dz) orelse continue;
            if (id == self.post) return true;
        };
        return false;
    }

    fn top(self: Home) i32 {
        return self.floor + 4;
    }

    fn bottom(self: Home) i32 {
        return self.floor - 2;
    }

    /// The block it puts at (x, y, z), which may be air, or null where it has no say.
    fn block(self: Home, x: i32, y: i32, z: i32) ?BlockId {
        const dx = x - self.x;
        const dz = z - self.z;
        const out: i32 = @intCast(@max(@abs(dx), @abs(dz)));
        if (out > home_reach or y < self.bottom() or y > self.top()) return null;
        if (y == self.top()) return if (out == 0) .lamp else self.wall;
        const up = y - self.floor;
        // under the eaves
        if (out == home_reach) return if (up > 0) .air else null;
        if (up < 0) return .cobblestone;
        if (up == 0) return self.wall;
        if (out == 2) {
            if (@abs(dx) == 2 and @abs(dz) == 2) return self.post;
            if (dx != 0 and dz != 0) return self.wall;
            const at_door = dx == 2 * self.door[0] and dz == 2 * self.door[1];
            if (at_door) return if (up <= 2) .air else self.wall;
            return if (up == 2) .glass else self.wall;
        }
        // in the corner across from the door
        const bed = dx == self.door[1] - self.door[0] and dz == self.door[0] - self.door[1];
        return if (up == 1 and bed) .bed else .air;
    }
};

/// Homes sit on a grid with at most one per `home_cell`² cell, at the first of
/// `home_tries` places in it that is flat and dry.
pub const home_cell = 128;
const home_tries = 6;
/// how far a home goes from its middle, its eaves included
const home_reach = 3;
/// how far from its middle no tree is rooted
const home_clearing = 5;
/// homes keep this far from the edge of their cell, so only that cell's matters to what
/// is around them
const home_margin = 8;
/// none this near the origin, where players start
const home_free = 48;
const home_salt = 90_001;
/// Upper bound of homes overlapping one chunk column.
const max_column_homes = 4;

/// The places the home of a cell may be at, tried in order.
fn homePlaces(self: Terrain, grid: [2]i32) [home_tries][2]i32 {
    var out: [home_tries][2]i32 = undefined;
    for (&out, 0..) |*place, i| {
        const h = self.hash(grid[0], grid[1], home_salt + 1 + i);
        const room = home_cell - 2 * home_margin;
        place.* = .{
            grid[0] * home_cell + home_margin + @as(i32, @intCast(h % room)),
            grid[1] * home_cell + home_margin + @as(i32, @intCast((h >> 16) % room)),
        };
    }
    return out;
}

/// The home of cell `grid` of the home grid, if it has one.
pub fn homeIn(self: Terrain, grid: [2]i32) ?Home {
    const h = self.hash(grid[0], grid[1], home_salt);
    // one cell in four is empty
    if (h & 3 == 0) return null;
    for (self.homePlaces(grid)) |place| {
        const x, const z = place;
        if (@abs(x) < home_free and @abs(z) < home_free) continue;
        const floor = self.flatAt(x, z) orelse continue;
        const wood: [2]BlockId = switch (self.biomeAt(x, z)) {
            .desert => .{ .sandstone, .palm_log },
            .@"tropical coast" => .{ .planks, .palm_log },
            .savanna => .{ .planks, .acacia_log },
            else => .{ .planks, .log },
        };
        return .{
            .cell = grid,
            .x = x,
            .z = z,
            .floor = floor,
            .door = lean_dirs[(h >> 8) % 4],
            .wall = wood[0],
            .post = wood[1],
        };
    }
    return null;
}

/// The home nearest to (x, z), at most about `most` blocks away.
pub fn findHome(self: Terrain, x: i32, z: i32, most: i32) ?Home {
    const cx = @divFloor(x, home_cell);
    const cz = @divFloor(z, home_cell);
    var best: ?Home = null;
    var best_distance: i64 = 0;
    var ring: i32 = 0;
    while (ring <= @divFloor(most, home_cell) + 1) : (ring += 1) {
        // the nearest there could be in this ring
        const least = @as(i64, @max(0, ring - 1)) * home_cell;
        if (best != null and best_distance < least * least) break;
        var dz = -ring;
        while (dz <= ring) : (dz += 1) {
            // only the edge of the square: the inside had its turn
            const step = if (@abs(dz) == ring or ring == 0) 1 else 2 * ring;
            var dx = -ring;
            while (dx <= ring) : (dx += step) {
                const home = self.homeIn(.{ cx + dx, cz + dz }) orelse continue;
                const off = [2]i64{ home.x - x, home.z - z };
                const distance = off[0] * off[0] + off[1] * off[1];
                if (best != null and distance >= best_distance) continue;
                best = home;
                best_distance = distance;
            }
        }
    }
    return best;
}

/// The height of the ground at (x, z) if a home fits there: dry, and at most one block
/// lower anywhere under it.
fn flatAt(self: Terrain, x: i32, z: i32) ?i32 {
    var lo: i32 = std.math.maxInt(i32);
    var hi: i32 = std.math.minInt(i32);
    // the corners first, which tell a slope soonest
    for ([_]i32{ home_reach, 0 }) |least| {
        var dz: i32 = -home_reach;
        while (dz <= home_reach) : (dz += 1) {
            var dx: i32 = -home_reach;
            while (dx <= home_reach) : (dx += 1) {
                const corner = @abs(dx) == home_reach and @abs(dz) == home_reach;
                if (corner != (least == home_reach)) continue;
                const h = self.height(x + dx, z + dz);
                lo = @min(lo, h);
                hi = @max(hi, h);
                if (lo <= sea_level or hi - lo > 1) return null;
            }
        }
    }
    return hi;
}

/// The home whose middle is within `reach` (at most `home_margin`) of (x, z), either way.
fn homeAround(self: Terrain, x: i32, z: i32, reach: i32) ?Home {
    const grid = [2]i32{ @divFloor(x, home_cell), @divFloor(z, home_cell) };
    // most places aren't near any, which takes no heights to tell
    for (self.homePlaces(grid)) |place| {
        if (@abs(place[0] - x) <= reach and @abs(place[1] - z) <= reach) break;
    } else return null;
    const home = self.homeIn(grid) orelse return null;
    return if (@abs(home.x - x) <= reach and @abs(home.z - z) <= reach) home else null;
}

fn homeWithin(self: Terrain, x: i32, z: i32, reach: i32) bool {
    return self.homeAround(x, z, reach) != null;
}

/// Collects the homes with a block in the rect [x0, x1] × [z0, z1], as many as fit
/// `out`; returns how many.
fn homesNear(self: Terrain, x0: i32, z0: i32, x1: i32, z1: i32, out: []Home) usize {
    var count: usize = 0;
    var cz = @divFloor(z0 - home_reach, home_cell);
    while (cz <= @divFloor(z1 + home_reach, home_cell)) : (cz += 1) {
        var cx = @divFloor(x0 - home_reach, home_cell);
        while (cx <= @divFloor(x1 + home_reach, home_cell)) : (cx += 1) {
            for (self.homePlaces(.{ cx, cz })) |place| {
                if (overlaps(place, x0, z0, x1, z1)) break;
            } else continue;
            const home = self.homeIn(.{ cx, cz }) orelse continue;
            if (!overlaps(.{ home.x, home.z }, x0, z0, x1, z1) or count == out.len) continue;
            out[count] = home;
            count += 1;
        }
    }
    return count;
}

fn overlaps(middle: [2]i32, x0: i32, z0: i32, x1: i32, z1: i32) bool {
    return middle[0] + home_reach >= x0 and middle[0] - home_reach <= x1 and
        middle[1] + home_reach >= z0 and middle[1] - home_reach <= z1;
}

/// Trees sit on a jittered grid with at most one per `tree_cell`² cell.
const tree_cell = 6;
/// Largest horizontal reach of a tree from its trunk column: a palm's lean plus its
/// fronds.
const tree_reach = 4;
/// Upper bound of trees with a block in one column of blocks.
const max_point_trees = blk: {
    const span = (2 * tree_reach + tree_cell - 1) / tree_cell + 1;
    break :blk span * span;
};
/// Upper bound of trees overlapping one chunk column: cells spanned by the column plus reach.
const max_column_trees = blk: {
    const span = (Chunk.size + 2 * tree_reach + tree_cell - 2) / tree_cell + 1;
    break :blk span * span;
};

/// Chance in [0, 1) that a tree cell around (x, z), with surface height `surface`,
/// holds a tree: up to the biome there, thinning out on the way up to the treeline.
pub fn forestCover(self: Terrain, x: i32, z: i32, surface: i32) f32 {
    return treeCover(self, biome.get(self.biomeAt(x, z)), x, z, surface);
}

fn treeCover(self: Terrain, b: *const biome.Biome, x: i32, z: i32, surface: i32) f32 {
    var cover = b.tree_cover(self, x, z, surface);
    for (biome.relief) |r| cover *= r.tree_thinning(surface);
    return cover;
}

/// The block distant terrain shows on a column at (x, z) with surface height `surface`
/// and top block `top`, where its trees are dense, if they are.
pub fn canopyAt(
    self: Terrain,
    x: i32,
    z: i32,
    surface: i32,
    top: BlockId,
    dense: f32,
) ?BlockId {
    const b = biome.get(self.biomeAt(x, z));
    const canopy = b.lod_canopy orelse return null;
    if (!b.growsTreesOn(top)) return null;
    return if (self.treeCover(b, x, z, surface) > dense) canopy else null;
}

/// The tree of grid cell (cx, cz), if it has one.
fn treeInCell(self: Terrain, cx: i32, cz: i32, spheres: ?[]const Sphere) ?Tree {
    const h = self.hash(cx, cz, 3);
    const x = cx * tree_cell + @as(i32, @intCast(h % tree_cell));
    const z = cz * tree_cell + @as(i32, @intCast((h >> 8) % tree_cell));
    const roll = @as(f32, @floatFromInt((h >> 16) & 0xffff)) / (1 << 16);
    const b_id = self.biomeAt(x, z);
    const b = biome.get(b_id);
    // the most a cell can have, before looking at its height
    if (roll >= b.tree_cover(self, x, z, null)) return null;
    const surface = self.height(x, z);
    // not under water (sand on the sea floor may be tree ground)
    if (surface < sea_level) return null;
    if (roll >= self.treeCover(b, x, z, surface)) return null;
    const neighbors = [4]i32{
        self.height(x - 1, z),
        self.height(x + 1, z),
        self.height(x, z - 1),
        self.height(x, z + 1),
    };
    const slope = slopeOf(surface, neighbors);
    if (!b.growsTreesOn(self.topBlock(x, z, surface, slope, b_id))) return null;
    // not over a cave entrance
    if (self.carved(x, surface, z, spheres)) return null;
    if (self.homeWithin(x, z, home_clearing)) return null;
    const kind = b.tree_kind(self, .{ .x = x, .z = z, .surface = surface, .slope = slope }, h);
    const extra: i32 = @intCast((h >> 40) % 4);
    return .{
        .x = x,
        .z = z,
        .base = surface + 1,
        .height = trunkHeight(kind, extra),
        .kind = kind,
    };
}

/// Trunk length of a tree of `kind`, for `extra` in 0..3.
fn trunkHeight(kind: Tree.Kind, extra: i32) i32 {
    return switch (kind) {
        .oak, .willow => 4 + @min(extra, 2),
        .spruce, .palm => 6 + extra,
        .bamboo => 8 + extra,
        .cactus => 2 + @min(extra, 2),
        .acacia => 5 + extra,
    };
}

/// Collects every tree that may have a block in the rect [x0, x1] × [z0, z1],
/// in a fixed order (cells by z, then x). Returns the count. `spheres`, if given, holds the
/// tunnels within `sphere_pad` of the rect.
fn treesNear(
    self: Terrain,
    x0: i32,
    z0: i32,
    x1: i32,
    z1: i32,
    spheres: ?[]const Sphere,
    out: []Tree,
) usize {
    var count: usize = 0;
    var cz = @divFloor(z0 - tree_reach, tree_cell);
    while (cz <= @divFloor(z1 + tree_reach, tree_cell)) : (cz += 1) {
        var cx = @divFloor(x0 - tree_reach, tree_cell);
        while (cx <= @divFloor(x1 + tree_reach, tree_cell)) : (cx += 1) {
            const t = self.treeInCell(cx, cz, spheres) orelse continue;
            if (t.x + tree_reach < x0 or t.x - tree_reach > x1 or t.z + tree_reach < z0 or t.z - tree_reach > z1) continue;
            out[count] = t;
            count += 1;
        }
    }
    return count;
}

/// The block tree `t` puts at (x, y, z), if any.
fn treeBlock(self: Terrain, t: Tree, x: i32, y: i32, z: i32) ?BlockId {
    const dx = x - t.x;
    const dz = z - t.z;
    if (t.kind == .palm) return self.palmBlock(t, dx, y, dz);
    if (t.kind == .bamboo) return self.bambooBlock(t, dx, y, dz);
    if (t.kind == .cactus) return self.cactusBlock(t, dx, y, dz);
    if (t.kind == .acacia) return self.acaciaBlock(t, dx, y, dz);
    if (dx == 0 and dz == 0 and y >= t.base and y < t.top()) return .log;
    // layers below the top of the canopy
    const d = t.top() - y;
    if (d < 0) return null;
    switch (t.kind) {
        .oak => {
            if (d > 3) return null;
            const r: i32 = if (d >= 2) 2 else 1;
            if (@abs(dx) > r or @abs(dz) > r) return null;
            // a plus on top, and a rounded blob below with some corners missing
            if (d == 0 and dx != 0 and dz != 0) return null;
            if (r == 2 and @abs(dx) == 2 and @abs(dz) == 2) {
                if (self.hash(x, z, 4 +% @as(u64, @bitCast(@as(i64, y)))) & 1 == 0) return null;
            }
            return .leaves;
        },
        .spruce => {
            if (y < t.base + 2) return null;
            // rings widening downward, every other one pulled in: 0, 1, 1, 2, 1, 3, 2, 3, 2, ...
            const r: i32 = @min(3, @divFloor(d + 1, 2)) - @intFromBool(d >= 4 and @mod(d, 2) == 0);
            if (dx * dx + dz * dz > @max(r * r + r - 1, 0)) return null;
            return .leaves;
        },
        .willow => {
            // a broad dome, with strands of leaves hanging from under its rim
            const r2 = dx * dx + dz * dz;
            if (r2 > 10) return null;
            if (d == 0) return if (r2 <= 5) .willow_leaves else null;
            if (d <= 2) return .willow_leaves;
            if (r2 < 4 or y <= t.base) return null;
            const strand: i32 = @intCast(self.hash(x, z, 6) % 4);
            return if (d - 2 <= strand) .willow_leaves else null;
        },
        .palm, .bamboo, .cactus, .acacia => unreachable,
    }
}

/// The block cactus `t` puts at (`dx`, y, `dz`) from its column, if any: a column, and
/// on the taller ones an arm, out one block and up one or two.
fn cactusBlock(self: Terrain, t: Tree, dx: i32, y: i32, dz: i32) ?BlockId {
    if (y < t.base or y >= t.top()) return null;
    if (dx == 0 and dz == 0) return .cactus;
    if (t.height < 3) return null;
    const h = self.hash(t.x, t.z, 5);
    if (h & 0x30 == 0) return null;
    const arm = lean_dirs[h % 4];
    if (dx != arm[0] or dz != arm[1]) return null;
    const lo = t.base + 1;
    return if (y >= lo and y <= lo + @as(i32, @intCast((h >> 8) % 2)) + 1) .cactus else null;
}

/// The block acacia `t` puts at (`dx`, y, `dz`) from its trunk column, if any: a trunk
/// that kinks one block diagonally halfway up, under a flat umbrella of leaves.
fn acaciaBlock(self: Terrain, t: Tree, dx: i32, y: i32, dz: i32) ?BlockId {
    const h = self.hash(t.x, t.z, 5);
    const kink = [2]i32{
        if (h & 1 == 0) -1 else 1,
        if (h & 2 == 0) -1 else 1,
    };
    const bend = t.base + @divFloor(t.height, 2);
    if (y >= t.base and y < t.top()) {
        const trunk = if (y >= bend) kink else [2]i32{ 0, 0 };
        if (dx == trunk[0] and dz == trunk[1]) return .acacia_log;
    }
    const ax = dx - kink[0];
    const az = dz - kink[1];
    const r2 = ax * ax + az * az;
    return switch (t.top() - y) {
        0 => if (r2 <= 8) .acacia_leaves else null,
        // a thinner layer under the rim
        1 => if (r2 <= 5 and r2 > 0) .acacia_leaves else null,
        else => null,
    };
}

const lean_dirs = [4][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } };

/// The block bamboo `t` puts at (`dx`, y, `dz`) from its middle, if any: a clump of
/// stalks, one in the middle and some around it, each up to four blocks shorter. They go
/// down to the ground, which may be lower there.
fn bambooBlock(self: Terrain, t: Tree, dx: i32, y: i32, dz: i32) ?BlockId {
    if (@abs(dx) > 1 or @abs(dz) > 1 or y < t.bottom()) return null;
    const h = self.hash(t.x + dx, t.z + dz, 6);
    if ((dx != 0 or dz != 0) and h % 5 >= 2) return null;
    return if (y <= t.top() - @as(i32, @intCast((h >> 8) % 5))) .bamboo else null;
}

/// The block palm `t` puts at (`dx`, y, `dz`) from its trunk column, if any: a trunk
/// whose upper half leans one block to a side, under a crown of fronds, four straight
/// ones three blocks long and four diagonal ones two long, drooping at their tips.
fn palmBlock(self: Terrain, t: Tree, dx: i32, y: i32, dz: i32) ?BlockId {
    const lean = lean_dirs[self.hash(t.x, t.z, 5) % 4];
    const bend = t.base + @divFloor(t.height, 2);
    if (y >= t.base and y < t.top()) {
        const trunk = if (y >= bend) lean else [2]i32{ 0, 0 };
        if (dx == trunk[0] and dz == trunk[1]) return .palm_log;
    }
    // around the top of the trunk
    const ax: i32 = @intCast(@abs(dx - lean[0]));
    const az: i32 = @intCast(@abs(dz - lean[1]));
    const straight = ax == 0 or az == 0;
    const diagonal = ax == az;
    return switch (t.top() - y) {
        // a tuft over the trunk, and the fronds reaching out
        0 => if ((straight and ax + az <= 2) or (diagonal and ax == 1)) .palm_fronds else null,
        // their tips, one lower
        1 => if ((straight and ax + az == 3) or (diagonal and ax == 2)) .palm_fronds else null,
        else => null,
    };
}

/// Ore that veins of `block` are made of, in the y range `lo`..`hi` (inclusive). Each
/// chunk-sized cell makes `tries` attempts at a vein, each kept with probability
/// `chance`/256, and veins have radii between `r_min` and `r_max` per axis.
const OreKind = struct {
    block: BlockId,
    lo: i32,
    hi: i32,
    tries: u32,
    chance: u32,
    r_min: f32,
    r_max: f32,
};

const ore_kinds = [_]OreKind{
    .{
        .block = .coal_ore,
        .lo = -10,
        .hi = 160,
        .tries = 6,
        .chance = 128,
        .r_min = 1.5,
        .r_max = 2.8,
    },
    .{
        .block = .iron_ore,
        .lo = -50,
        .hi = 40,
        .tries = 4,
        .chance = 110,
        .r_min = 1.2,
        .r_max = 2.2,
    },
    .{
        .block = .gold_ore,
        .lo = world_bottom,
        .hi = -10,
        .tries = 2,
        .chance = 100,
        .r_min = 1.0,
        .r_max = 1.8,
    },
    .{
        .block = .crystal_ore,
        .lo = world_bottom,
        .hi = -41,
        .tries = 1,
        .chance = 80,
        .r_min = 0.8,
        .r_max = 1.4,
    },
};

pub const max_veins = blk: {
    var n = 0;
    for (ore_kinds) |k| n += k.tries;
    break :blk n;
};

/// Vein centers stay this far from the edges of their cell, more than any radius, so a
/// vein never leaves the chunk it belongs to.
const vein_margin = 3;

/// An ellipsoid of ore, only in stone and deepstone; a quarter of its blocks, picked
/// by hash, are left as they were so it looks rough.
pub const Vein = struct {
    center: [3]f32,
    radius: [3]f32,
    lo: i32,
    hi: i32,
    block: BlockId,

    fn contains(self: Vein, terrain: Terrain, x: i32, y: i32, z: i32) bool {
        if (y < self.lo or y > self.hi) return false;
        var d: f32 = 0;
        for ([3]i32{ x, y, z }, self.center, self.radius) |p, c, r| {
            const t = (@as(f32, @floatFromInt(p)) - c) / r;
            d += t * t;
        }
        return d <= 1 and terrain.hash3(x, y, z, 31) & 3 != 0;
    }

    /// Block bounds (inclusive) of the ellipsoid.
    fn bounds(self: Vein) [2][3]i32 {
        var lo: [3]i32 = undefined;
        var hi: [3]i32 = undefined;
        for (self.center, self.radius, &lo, &hi) |c, r, *l, *h| {
            l.* = @intFromFloat(@ceil(c - r));
            h.* = @intFromFloat(@floor(c + r));
        }
        return .{ lo, hi };
    }
};

/// The ore veins of the chunk-sized cell (cx, cy, cz), into `out`; returns how many.
/// The first vein listed wins where veins overlap.
pub fn veins(self: Terrain, cx: i32, cy: i32, cz: i32, out: *[max_veins]Vein) usize {
    var n: usize = 0;
    var salt: u64 = 0;
    for (ore_kinds) |kind| {
        for (0..kind.tries) |_| {
            salt += 1;
            const h = self.hash3(cx, cy, cz, 40 + salt);
            if (h & 0xff >= kind.chance) continue;
            const span = Chunk.size - 1 - 2 * vein_margin;
            var center: [3]f32 = undefined;
            for (&center, [3]i32{ cx, cy, cz }, 0..) |*c, cell_pos, axis| {
                const offset: i32 = @intCast((h >> @intCast(8 + 8 * axis)) % (span + 1));
                c.* = @floatFromInt(cell_pos * Chunk.size + vein_margin + offset);
            }
            const y: i32 = @intFromFloat(center[1]);
            if (y < kind.lo or y > kind.hi) continue;
            var radius: [3]f32 = undefined;
            for (&radius, 0..) |*r, axis| {
                const t = @as(f32, @floatFromInt((h >> @intCast(32 + 8 * axis)) & 0xff)) / 255;
                r.* = std.math.lerp(kind.r_min, kind.r_max, t);
            }
            out[n] = .{
                .center = center,
                .radius = radius,
                .lo = kind.lo,
                .hi = kind.hi,
                .block = kind.block,
            };
            n += 1;
        }
    }
    return n;
}

/// The ore at (x, y, z) if that block is stone or deepstone, as `placeOres` puts it.
fn oreAt(self: Terrain, x: i32, y: i32, z: i32) ?BlockId {
    var buffer: [max_veins]Vein = undefined;
    const n = self.veins(
        @divFloor(x, Chunk.size),
        @divFloor(y, Chunk.size),
        @divFloor(z, Chunk.size),
        &buffer,
    );
    for (buffer[0..n]) |v| {
        if (v.contains(self, x, y, z)) return v.block;
    }
    return null;
}

/// Turns the stone and deepstone inside the veins of the chunk at height `chunk_y` of
/// `map`'s column into ore.
fn placeOres(self: Terrain, chunk_y: i32, map: *const Heightmap, blocks: *Chunk.Blocks) void {
    var buffer: [max_veins]Vein = undefined;
    const n = self.veins(
        @divExact(map.x, Chunk.size),
        chunk_y,
        @divExact(map.z, Chunk.size),
        &buffer,
    );
    const origin = [3]i32{ map.x, chunk_y * Chunk.size, map.z };
    for (buffer[0..n]) |v| {
        const lo, const hi = v.bounds();
        var y = lo[1];
        while (y <= hi[1]) : (y += 1) {
            var z = lo[2];
            while (z <= hi[2]) : (z += 1) {
                var x = lo[0];
                while (x <= hi[0]) : (x += 1) {
                    const i = Chunk.index(
                        @intCast(x - origin[0]),
                        @intCast(y - origin[1]),
                        @intCast(z - origin[2]),
                    );
                    if (blocks[i] != .stone and blocks[i] != .deepstone) continue;
                    if (v.contains(self, x, y, z)) blocks[i] = v.block;
                }
            }
        }
    }
}

/// Caves are carved from `cave_floor` (just above the bedrock) up to a column's ceiling.
pub const cave_floor = world_bottom + bedrock_layers;
/// Solid ground left above caves under beaches and the sea.
const cave_roof = 4;
/// Solid ground left above caves on dry land away from entrances.
const land_roof = 3;
/// Caves break through the surface where the entrance noise is above this.
const entrance_threshold = 0.62;
/// Spacing of the lattice where the cave density is sampled: `cell` across, `cell_y`
/// up. A chunk has `cells` × `cells_y` × `cells` cells.
const cell = 4;
const cell_y = 8;
const cells = Chunk.size / cell;
const cells_y = Chunk.size / cell_y;

/// The highest y caves may carve in a column with surface height `surface`, next to
/// columns with surface heights `neighbors`. On dry land caves break through the
/// surface where `open`, and keep a thin roof elsewhere; beaches and the sea floor
/// keep a thicker one, and caves next to the sea stay below the sea floor, so no cave
/// ever opens into water.
fn ceilingOf(surface: i32, neighbors: [4]i32, open: bool) i32 {
    var c = if (surface <= sea_level + 1)
        surface - cave_roof
    else if (open) surface else surface - land_roof;
    for (neighbors) |n| {
        if (n < sea_level) c = @min(c, n);
    }
    return c;
}

/// Whether caves may break through the surface at (x, z): in scattered patches.
fn entrance(self: Terrain, x: i32, z: i32) bool {
    return self.fbm(
        @as(f32, @floatFromInt(x)) / 96,
        @as(f32, @floatFromInt(z)) / 96,
        1,
        14,
    ) > entrance_threshold;
}

/// The surface height at (x, z) if a tunnel may break through the surface there.
pub fn entranceHeight(self: Terrain, x: i32, z: i32) ?i32 {
    if (!self.entrance(x, z)) return null;
    const h = self.height(x, z);
    return if (h > sea_level + 1) h else null;
}

/// The highest y caves may carve in the column at (x, z), as in `Heightmap.ceilings`.
fn ceiling(self: Terrain, x: i32, z: i32) i32 {
    return ceilingOf(
        self.height(x, z),
        .{ self.height(
            x - 1,
            z,
        ), self.height(
            x + 1,
            z,
        ), self.height(
            x,
            z - 1,
        ), self.height(
            x,
            z + 1,
        ) },
        self.entrance(x, z),
    );
}

/// Cave density at the lattice points of a chunk, [y][z][x]. Blocks are carved where
/// the density interpolated between the corners of their cell is below 0.
pub const Caves = struct {
    density: [cells_y + 1][cells + 1][cells + 1]f32,
    /// whether any lattice point that can carve is below 0; if not, nothing is carved
    any: bool,
    /// whether a tunnel of the heightmap may carve the chunk
    tunnels: bool,
};

/// Samples the cave lattice of the chunk at height `y0` in `map`'s column. Points no
/// carvable block interpolates from are left solid (1) without sampling.
fn sampleCaves(self: Terrain, map: *const Heightmap, y0: i32, caves: *Caves) void {
    caves.any = false;
    for (0..cells + 1) |lz| {
        for (0..cells + 1) |lx| {
            // the highest ceiling of the columns in the cells around this point
            var reach: i32 = std.math.minInt(i32);
            for (lz * cell -| cell..@min(lz * cell + cell, Chunk.size)) |z| {
                for (lx * cell -| cell..@min(lx * cell + cell, Chunk.size)) |x| reach = @max(reach, map.ceilings[z][x]);
            }
            const x = map.x + @as(i32, @intCast(lx * cell));
            const z = map.z + @as(i32, @intCast(lz * cell));
            for (0..cells_y + 1) |ly| {
                const y = y0 + @as(i32, @intCast(ly * cell_y));
                const d = &caves.density[ly][lz][lx];
                // only cells with blocks from the floor up to the ceiling need it
                if (y + cell_y <= cave_floor or y > reach + cell_y) {
                    d.* = 1;
                    continue;
                }
                d.* = self.caveDensity(x, y, z);
                if (d.* < 0) caves.any = true;
            }
        }
    }
}

/// Carves the caves out of the blocks of the chunk at height `y0` in `map`'s column.
fn carve(y0: i32, map: *const Heightmap, caves: *const Caves, blocks: *Chunk.Blocks) void {
    for (0..cells_y) |cy| {
        for (0..cells) |cz| {
            for (0..cells) |cx| {
                var corners: [8]f32 = undefined;
                for (&corners, 0..) |*c, k| c.* = caves.density[cy + (k >> 2)][cz + ((k >> 1) & 1)][cx + (k & 1)];
                // interpolation stays between the corners
                if (std.mem.min(f32, &corners) >= 0) continue;
                for (0..cell_y) |dy| {
                    const y = cy * cell_y + dy;
                    const wy = y0 + @as(i32, @intCast(y));
                    if (wy < cave_floor) continue;
                    for (0..cell) |dz| {
                        const z = cz * cell + dz;
                        for (0..cell) |dx| {
                            const x = cx * cell + dx;
                            // the ceiling is never above the surface, so this is solid ground
                            if (wy > map.ceilings[z][x]) continue;
                            if (interpolate(
                                corners,
                                dx,
                                dy,
                                dz,
                            ) < 0) blocks[
                                Chunk.index(
                                    x,
                                    y,
                                    z,
                                )
                            ] = .air;
                        }
                    }
                }
            }
        }
    }
}

/// Carves the tunnels of `map` out of the blocks of the chunk at height `y0` in its column.
fn carveTunnels(y0: i32, map: *const Heightmap, blocks: *Chunk.Blocks) void {
    const lo = [3]i32{ map.x, @max(y0, cave_floor), map.z };
    const hi = [3]i32{ map.x + Chunk.size - 1, @min(y0 + Chunk.size - 1, map.ceiling_max), map.z + Chunk.size - 1 };
    for (map.tunnels()) |s| {
        if (!s.overlaps(lo, hi)) continue;
        const s_lo = @max(@as(@Vector(3, i32), lo), @Vector(3, i32){ floorInt(s.x - s.r), floorInt(s.y - s.ry), floorInt(s.z - s.r) });
        const s_hi = @min(@as(@Vector(3, i32), hi), @Vector(3, i32){ floorInt(s.x + s.r), floorInt(s.y + s.ry), floorInt(s.z + s.r) });
        var wy = s_lo[1];
        while (wy <= s_hi[1]) : (wy += 1) {
            var wz = s_lo[2];
            while (wz <= s_hi[2]) : (wz += 1) {
                var wx = s_lo[0];
                while (wx <= s_hi[0]) : (wx += 1) {
                    const x: usize = @intCast(wx - map.x);
                    const z: usize = @intCast(wz - map.z);
                    if (wy > map.ceilings[z][x] or !s.contains(wx, wy, wz)) continue;
                    blocks[Chunk.index(x, @intCast(wy - y0), z)] = .air;
                }
            }
        }
    }
}

fn floorInt(v: f32) i32 {
    return @intFromFloat(@floor(v));
}

/// Whether a cave carves out the block at (x, y, z), as `carve` and `carveTunnels` do.
/// `spheres` holds the tunnels near (x, z), or null to collect them.
fn carved(self: Terrain, x: i32, y: i32, z: i32, spheres: ?[]const Sphere) bool {
    if (y < cave_floor or y > self.ceiling(x, z)) return false;
    const ox = @divFloor(x, cell) * cell;
    const oy = @divFloor(y, cell_y) * cell_y;
    const oz = @divFloor(z, cell) * cell;
    var corners: [8]f32 = undefined;
    for (&corners, 0..) |*c, k| {
        c.* = self.caveDensity(
            ox + cell * @as(i32, @intCast(k & 1)),
            oy + cell_y * @as(i32, @intCast(k >> 2)),
            oz + cell * @as(i32, @intCast((k >> 1) & 1)),
        );
    }
    if (std.mem.min(
        f32,
        &corners,
    ) < 0 and interpolate(
        corners,
        @intCast(x - ox),
        @intCast(y - oy),
        @intCast(z - oz),
    ) < 0) return true;
    var buffer: [1024]Sphere = undefined;
    const near = spheres orelse buffer[0..@min(worms.collect(
        self,
        x,
        z,
        x,
        z,
        &buffer,
    ), buffer.len)];
    for (near) |s| {
        if (s.contains(x, y, z)) return true;
    }
    return false;
}

/// Trilinear interpolation inside a cell between its `corners` (index x + 2z + 4y), at
/// block offset (dx, dy, dz).
fn interpolate(corners: [8]f32, dx: usize, dy: usize, dz: usize) f32 {
    const tx = @as(f32, @floatFromInt(dx)) / cell;
    const ty = @as(f32, @floatFromInt(dy)) / cell_y;
    const tz = @as(f32, @floatFromInt(dz)) / cell;
    const bottom = std.math.lerp(
        std.math.lerp(corners[0], corners[1], tx),
        std.math.lerp(corners[2], corners[3], tx),
        tz,
    );
    const top = std.math.lerp(
        std.math.lerp(corners[4], corners[5], tx),
        std.math.lerp(corners[6], corners[7], tx),
        tz,
    );
    return std.math.lerp(bottom, top, ty);
}

/// Cave density at a lattice point: below 0 in caverns, where a noise field is high
/// enough; deep down it needs to be less high.
fn caveDensity(self: Terrain, x: i32, y: i32, z: i32) f32 {
    const fx: f32 = @floatFromInt(x);
    const fy: f32 = @floatFromInt(y);
    const fz: f32 = @floatFromInt(z);
    // squashed vertically, so caverns are wider than they are tall
    const c = self.fbm3(fx / cavern_scale, fy / (cavern_scale * 0.5), fz / cavern_scale, 2, 12);
    const depth = std.math.clamp((cavern_top - fy) / (cavern_top - cavern_deep), 0, 1);
    return std.math.lerp(cavern_threshold_top, cavern_threshold_deep, depth) - c;
}

const cavern_scale = 96;
/// Caverns get more common from `cavern_top` down to `cavern_deep`.
const cavern_top = sea_level;
const cavern_deep = -16;
const cavern_threshold_top = 0.5;
const cavern_threshold_deep = 0.33;

/// Fractal Brownian motion over 3D gradient noise, in about [-1, 1].
fn fbm3(self: Terrain, x: f32, y: f32, z: f32, octaves: u32, salt: u64) f32 {
    var sum: f32 = 0;
    var amplitude: f32 = 1;
    var total: f32 = 0;
    var frequency: f32 = 1;
    for (0..octaves) |octave| {
        sum += amplitude * self.gradientNoise(
            x * frequency,
            y * frequency,
            z * frequency,
            salt *% 31 +% octave,
        );
        total += amplitude;
        amplitude *= 0.5;
        frequency *= 2;
    }
    return sum / total;
}

/// Perlin-style gradient noise with the 12 cube edge gradients, in about [-1, 1].
pub fn gradientNoise(self: Terrain, x: f32, y: f32, z: f32, salt: u64) f32 {
    const x0 = @floor(x);
    const y0 = @floor(y);
    const z0 = @floor(z);
    const ix: i64 = @intFromFloat(x0);
    const iy: i64 = @intFromFloat(y0);
    const iz: i64 = @intFromFloat(z0);
    const fx = x - x0;
    const fy = y - y0;
    const fz = z - z0;
    var dots: [8]f32 = undefined;
    for (&dots, 0..) |*d, k| {
        const cx: i64 = @intCast(k & 1);
        const cz: i64 = @intCast((k >> 1) & 1);
        const cy: i64 = @intCast(k >> 2);
        const h = self.hash3(ix + cx, iy + cy, iz + cz, salt);
        d.* = gradientDot(
            h,
            fx - @as(f32, @floatFromInt(cx)),
            fy - @as(f32, @floatFromInt(cy)),
            fz - @as(f32, @floatFromInt(cz)),
        );
    }
    const tx = fade(fx);
    const ty = fade(fy);
    const tz = fade(fz);
    const bottom = std.math.lerp(
        std.math.lerp(dots[0], dots[1], tx),
        std.math.lerp(dots[2], dots[3], tx),
        tz,
    );
    const top = std.math.lerp(
        std.math.lerp(dots[4], dots[5], tx),
        std.math.lerp(dots[6], dots[7], tx),
        tz,
    );
    return std.math.lerp(bottom, top, ty);
}

fn gradientDot(h: u64, x: f32, y: f32, z: f32) f32 {
    return switch (h % 12) {
        0 => x + y,
        1 => -x + y,
        2 => x - y,
        3 => -x - y,
        4 => x + z,
        5 => -x + z,
        6 => x - z,
        7 => -x - z,
        8 => y + z,
        9 => -y + z,
        10 => y - z,
        else => -y - z,
    };
}

/// Quintic fade, smooth in its first and second derivatives.
fn fade(t: f32) f32 {
    return t * t * t * (t * (t * 6 - 15) + 10);
}

/// Fractal Brownian motion over value noise, normalized to [0, 1).
pub fn fbm(self: Terrain, x: f32, z: f32, octaves: u32, salt: u64) f32 {
    var sum: f32 = 0;
    var amplitude: f32 = 1;
    var total: f32 = 0;
    var frequency: f32 = 1;
    for (0..octaves) |octave| {
        sum += amplitude * self.valueNoise(x * frequency, z * frequency, salt *% 31 +% octave);
        total += amplitude;
        amplitude *= 0.5;
        frequency *= 2;
    }
    return sum / total;
}

pub fn valueNoise(self: Terrain, x: f32, z: f32, salt: u64) f32 {
    const x0 = @floor(x);
    const z0 = @floor(z);
    const ix: i64 = @intFromFloat(x0);
    const iz: i64 = @intFromFloat(z0);
    const tx = smooth(x - x0);
    const tz = smooth(z - z0);
    const a = self.lattice(ix, iz, salt);
    const b = self.lattice(ix + 1, iz, salt);
    const c = self.lattice(ix, iz + 1, salt);
    const d = self.lattice(ix + 1, iz + 1, salt);
    return std.math.lerp(std.math.lerp(a, b, tx), std.math.lerp(c, d, tx), tz);
}

pub fn smooth(t: f32) f32 {
    return t * t * (3 - 2 * t);
}

/// Hash of a lattice point to [0, 1).
fn lattice(self: Terrain, x: i64, z: i64, salt: u64) f32 {
    return @as(f32, @floatFromInt(self.hash(x, z, salt) >> 40)) / @as(f32, 1 << 24);
}

/// A cheaper hash than `hash` for the many lattice points of 3D noise: one mixing round.
pub fn hash3(self: Terrain, x: i64, y: i64, z: i64, salt: u64) u64 {
    var h: u64 = self.seed ^ (salt *% 0x9e3779b97f4a7c15);
    h ^= @as(u64, @bitCast(x)) *% 0xbf58476d1ce4e5b9;
    h ^= @as(u64, @bitCast(y)) *% 0xd6e8feb86659fd93;
    h ^= @as(u64, @bitCast(z)) *% 0x94d049bb133111eb;
    h ^= h >> 32;
    h *%= 0xd6e8feb86659fd93;
    h ^= h >> 32;
    return h;
}

pub fn hash(self: Terrain, x: i64, z: i64, salt: u64) u64 {
    var h: u64 = self.seed ^ (salt *% 0x9e3779b97f4a7c15);
    h ^= @as(u64, @bitCast(x)) *% 0xbf58476d1ce4e5b9;
    h = std.math.rotl(u64, h, 31);
    h ^= @as(u64, @bitCast(z)) *% 0x94d049bb133111eb;
    // splitmix64 finalizer
    h ^= h >> 30;
    h *%= 0xbf58476d1ce4e5b9;
    h ^= h >> 27;
    h *%= 0x94d049bb133111eb;
    h ^= h >> 31;
    return h;
}

test "terrain is deterministic and in range" {
    const a: Terrain = .{ .seed = 1234 };
    const b: Terrain = .{ .seed = 1234 };
    const other: Terrain = .{ .seed = 99 };
    var differs = false;
    var x: i32 = -500;
    while (x < 500) : (x += 37) {
        const h = a.height(x, x * 3);
        try std.testing.expectEqual(h, b.height(x, x * 3));
        try std.testing.expect(h >= 0 and h < max_height);
        if (h != other.height(x, x * 3)) differs = true;
    }
    try std.testing.expect(differs);
}

/// Tunnel spheres around `map`'s column, collected separately from the heightmap's
/// (over a wider rect), for checking blocks against `blockWith` quickly.
const TestSpheres = struct {
    buffer: []Sphere,
    count: usize,

    fn init(terrain: Terrain, map: *const Heightmap) !TestSpheres {
        const buffer = try std.testing.allocator.alloc(Sphere, 16384);
        const pad = sphere_pad + 5;
        const count = worms.collect(
            terrain,
            map.x - pad,
            map.z - pad,
            map.x + Chunk.size - 1 + pad,
            map.z + Chunk.size - 1 + pad,
            buffer,
        );
        try std.testing.expect(count <= buffer.len);
        return .{ .buffer = buffer, .count = count };
    }

    fn deinit(self: TestSpheres) void {
        std.testing.allocator.free(self.buffer);
    }

    fn slice(self: TestSpheres) []const Sphere {
        return self.buffer[0..self.count];
    }
};

test "generated chunks match the per-block function across borders" {
    const terrain: Terrain = .{ .seed = 7 };
    const blocks = try std.testing.allocator.create(Chunk.Blocks);
    defer std.testing.allocator.destroy(blocks);

    var map: Heightmap = undefined;
    terrain.heightmap(-1, 2, &map);
    try std.testing.expect(map.sphere_count <= max_spheres);
    for ([_]i32{ -2, 0 }) |cy| {
        var caves: Caves = undefined;
        try std.testing.expectEqual(Content.mixed, terrain.classify(cy, &map, &caves));
        terrain.fill(cy, &map, &caves, blocks);
        for ([_]usize{ 0, 31 }) |x| {
            for (0..Chunk.size) |y| {
                for ([_]usize{ 0, 31 }) |z| {
                    const expected = terrain.block(
                        map.x + @as(i32, @intCast(x)),
                        cy * Chunk.size + @as(i32, @intCast(y)),
                        map.z + @as(i32, @intCast(z)),
                    );
                    try std.testing.expectEqual(expected, blocks[Chunk.index(x, y, z)]);
                }
            }
        }
    }

    // far above the terrain is empty
    var caves: Caves = undefined;
    try std.testing.expectEqual(Content{ .uniform = .air }, terrain.classify(10, &map, &caves));
}

test "uniform chunks really are uniform" {
    const terrain: Terrain = .{ .seed = 7 };
    const blocks = try std.testing.allocator.create(Chunk.Blocks);
    defer std.testing.allocator.destroy(blocks);

    var found: std.EnumSet(BlockId) = .empty;
    var cx: i32 = -6;
    while (cx <= 6) : (cx += 1) {
        var map: Heightmap = undefined;
        terrain.heightmap(cx, cx * 2, &map);
        var cy: i32 = -3;
        while (cy <= 4) : (cy += 1) {
            var caves: Caves = undefined;
            const content = terrain.classify(cy, &map, &caves);
            if (content != .uniform) continue;
            found.insert(content.uniform);
            terrain.fill(cy, &map, &caves, blocks);
            for (blocks) |b| try std.testing.expectEqual(content.uniform, b);
        }
    }
    try std.testing.expect(found.contains(.air));
    try std.testing.expect(found.contains(.bedrock));
}

test "trees grow on their biome's ground and match the per-block function" {
    const terrain: Terrain = .{ .seed = 7 };
    const blocks = try std.testing.allocator.create(Chunk.Blocks);
    defer std.testing.allocator.destroy(blocks);

    var logs: usize = 0;
    var leaves: usize = 0;
    var plants: usize = 0;
    var flower_count: usize = 0;
    // in and around a chunk of plains, so there are oaks, grass and flowers
    const start = testBiomeColumn(terrain, .plains, false) orelse return error.BiomeNotFound;
    var cx: i32 = -4;
    while (cx <= 4) : (cx += 1) {
        var map: Heightmap = undefined;
        terrain.heightmap(start[0] + cx, start[1] + 3 - cx, &map);
        const spheres = try TestSpheres.init(terrain, &map);
        defer spheres.deinit();
        for (map.trees[0..map.tree_count]) |t| {
            const ground_block = terrain.block(t.x, t.base - 1, t.z);
            try std.testing.expect(biome.get(terrain.biomeAt(t.x, t.z)).growsTreesOn(ground_block));
            try std.testing.expect(t.top() <= map.top);
        }
        var cy: i32 = 0;
        while (cy <= 4) : (cy += 1) {
            var caves: Caves = undefined;
            if (terrain.classify(cy, &map, &caves) != .mixed) continue;
            terrain.fill(cy, &map, &caves, blocks);
            // every block, so canopies crossing the chunk's borders are covered too
            for (0..Chunk.size) |y| {
                for (0..Chunk.size) |z| {
                    for (0..Chunk.size) |x| {
                        const b = blocks[Chunk.index(x, y, z)];
                        const wx = map.x + @as(i32, @intCast(x));
                        const wy = cy * Chunk.size + @as(i32, @intCast(y));
                        const wz = map.z + @as(i32, @intCast(z));
                        try std.testing.expectEqual(
                            terrain.blockWith(wx, wy, wz, spheres.slice()),
                            b,
                        );
                        if (b == .log) logs += 1;
                        if (b == .leaves) leaves += 1;
                        if (b.isPlant()) {
                            plants += 1;
                            if (b != .tall_grass) flower_count += 1;
                            const under = terrain.blockWith(wx, wy - 1, wz, spheres.slice());
                            const here = biome.get(terrain.biomeAt(wx, wz));
                            try std.testing.expect(here.growsPlantsOn(under));
                        }
                    }
                }
            }
        }
    }
    try std.testing.expect(logs > 0);
    try std.testing.expect(leaves > logs);
    try std.testing.expect(flower_count > 0);
    try std.testing.expect(plants > flower_count);
}

test "low ground is flooded up to sea level" {
    const terrain: Terrain = .{ .seed = 7 };
    // find a column under the sea
    var x: i32 = 0;
    while (terrain.height(x, 0) >= sea_level) : (x += 1) {
        if (x > 100_000) return error.SkipZigTest;
    }
    const h = terrain.height(x, 0);
    const b = biome.get(terrain.biomeAt(x, 0));
    try std.testing.expectEqual(b.shore, terrain.block(x, h, 0));
    if (h + 1 < sea_level) try std.testing.expectEqual(BlockId.water, terrain.block(x, h + 1, 0));
    try std.testing.expectEqual(b.water_top, terrain.block(x, sea_level, 0));
    try std.testing.expectEqual(BlockId.air, terrain.block(x, sea_level + 1, 0));
}

/// The blocks of a box of `columns`² chunk columns, chunk layers `cy0`..`cy1`, with the
/// surface heights; [y][z][x] from the box's minimum corner.
const TestRegion = struct {
    columns: usize,
    cy0: i32,
    layers: usize,
    blocks: []BlockId,
    surface: []i32,

    fn init(terrain: Terrain, columns: usize, cy0: i32, cy1: i32) !TestRegion {
        const layers: usize = @intCast(cy1 - cy0 + 1);
        const side = columns * Chunk.size;
        const self: TestRegion = .{
            .columns = columns,
            .cy0 = cy0,
            .layers = layers,
            .blocks = try std.testing.allocator.alloc(BlockId, side * side * layers * Chunk.size),
            .surface = try std.testing.allocator.alloc(i32, side * side),
        };
        const blocks = try std.testing.allocator.create(Chunk.Blocks);
        defer std.testing.allocator.destroy(blocks);
        const map = try std.testing.allocator.create(Heightmap);
        defer std.testing.allocator.destroy(map);
        for (0..columns) |cz| {
            for (0..columns) |cx| {
                terrain.heightmap(@intCast(cx), @intCast(cz), map);
                for (0..Chunk.size) |z| {
                    for (0..Chunk.size) |x| self.surface[(cz * Chunk.size + z) * side + cx * Chunk.size + x] = map.heights[z][x];
                }
                for (0..layers) |l| {
                    var caves: Caves = undefined;
                    const cy = cy0 + @as(i32, @intCast(l));
                    switch (terrain.classify(cy, map, &caves)) {
                        .uniform => |b| @memset(blocks, b),
                        .mixed => terrain.fill(cy, map, &caves, blocks),
                    }
                    for (0..Chunk.size) |y| {
                        for (0..Chunk.size) |z| {
                            for (0..Chunk.size) |x| self.blocks[
                                self.index(
                                    cx * Chunk.size + x,
                                    l * Chunk.size + y,
                                    cz * Chunk.size + z,
                                )
                            ] = blocks[
                                Chunk.index(
                                    x,
                                    y,
                                    z,
                                )
                            ];
                        }
                    }
                }
            }
        }
        return self;
    }

    fn deinit(self: TestRegion) void {
        std.testing.allocator.free(self.blocks);
        std.testing.allocator.free(self.surface);
    }

    fn width(self: TestRegion) usize {
        return self.columns * Chunk.size;
    }

    fn tall(self: TestRegion) usize {
        return self.layers * Chunk.size;
    }

    fn index(self: TestRegion, x: usize, y: usize, z: usize) usize {
        return (y * self.width() + z) * self.width() + x;
    }

    fn worldY(self: TestRegion, y: usize) i32 {
        return self.cy0 * Chunk.size + @as(i32, @intCast(y));
    }

    /// Whether the block is a carved out underground one.
    fn hollow(self: TestRegion, x: usize, y: usize, z: usize) bool {
        return self.blocks[
            self.index(
                x,
                y,
                z,
            )
        ] == .air and self.worldY(y) <= self.surface[z * self.width() + x];
    }
};

test "caves run deep, open to the surface in places and never into water" {
    const terrain: Terrain = .{ .seed = 1337 };
    const region = try TestRegion.init(terrain, 6, -3, 3);
    defer region.deinit();
    var underground: usize = 0;
    var hollow: usize = 0;
    var deep: usize = 0;
    var entrances: usize = 0;
    const side = region.width();
    for (0..region.tall()) |y| {
        const wy = region.worldY(y);
        for (0..side) |z| {
            for (0..side) |x| {
                const b = region.blocks[region.index(x, y, z)];
                if (wy <= world_bottom) try std.testing.expectEqual(BlockId.bedrock, b);
                if (wy < 0) try std.testing.expect(b != .stone);
                if (wy >= deepstone_line) try std.testing.expect(b != .deepstone);
                const surface = region.surface[z * side + x];
                if (wy >= world_bottom and wy <= surface) underground += 1;
                if (!region.hollow(x, y, z)) continue;
                try std.testing.expect(wy >= cave_floor);
                hollow += 1;
                if (wy < -32) deep += 1;
                if (wy == surface) entrances += 1;
                // no air next to water
                if (x > 0) try std.testing.expect(region.blocks[
                    region.index(
                        x - 1,
                        y,
                        z,
                    )
                ] != .water);
                if (x < side - 1) try std.testing.expect(region.blocks[
                    region.index(
                        x + 1,
                        y,
                        z,
                    )
                ] != .water);
                if (z > 0) try std.testing.expect(region.blocks[
                    region.index(
                        x,
                        y,
                        z - 1,
                    )
                ] != .water);
                if (z < side - 1) try std.testing.expect(region.blocks[
                    region.index(
                        x,
                        y,
                        z + 1,
                    )
                ] != .water);
                if (y + 1 < region.tall()) try std.testing.expect(region.blocks[
                    region.index(
                        x,
                        y + 1,
                        z,
                    )
                ] != .water);
            }
        }
    }
    // a few percent of the ground is hollow
    try std.testing.expect(hollow * 100 > underground * 2 and hollow * 100 < underground * 12);
    try std.testing.expect(deep * 10 > hollow);
    try std.testing.expect(entrances > 0);
}

test "caves join up into networks" {
    const terrain: Terrain = .{ .seed = 1337 };
    const region = try TestRegion.init(terrain, 6, -2, 3);
    defer region.deinit();
    const side = region.width();
    const total = side * side * region.tall();
    var seen = try std.DynamicBitSetUnmanaged.initEmpty(std.testing.allocator, total);
    defer seen.deinit(std.testing.allocator);
    var stack: std.ArrayList(u32) = .empty;
    defer stack.deinit(std.testing.allocator);

    var hollow: usize = 0;
    var largest: usize = 0;
    var largest_span: i32 = 0;
    for (0..total) |start| {
        const x0 = start % side;
        const z0 = start / side % side;
        const y0 = start / (side * side);
        if (seen.isSet(start) or !region.hollow(x0, y0, z0)) continue;
        var size: usize = 0;
        var lo: usize = y0;
        var hi: usize = y0;
        seen.set(start);
        try stack.append(std.testing.allocator, @intCast(start));
        while (stack.pop()) |i| {
            size += 1;
            const x = i % side;
            const z = i / side % side;
            const y = i / (side * side);
            lo = @min(lo, y);
            hi = @max(hi, y);
            const neighbors = [6][3]isize{ .{ -1, 0, 0 }, .{ 1, 0, 0 }, .{ 0, -1, 0 }, .{ 0, 1, 0 }, .{ 0, 0, -1 }, .{ 0, 0, 1 } };
            for (neighbors) |d| {
                const nx = @as(isize, @intCast(x)) + d[0];
                const ny = @as(isize, @intCast(y)) + d[1];
                const nz = @as(isize, @intCast(z)) + d[2];
                if (nx < 0 or nz < 0 or ny < 0 or nx >= side or nz >= side or ny >= region.tall()) continue;
                const n = region.index(@intCast(nx), @intCast(ny), @intCast(nz));
                if (seen.isSet(n) or !region.hollow(
                    @intCast(nx),
                    @intCast(ny),
                    @intCast(nz),
                )) continue;
                seen.set(n);
                try stack.append(std.testing.allocator, @intCast(n));
            }
        }
        hollow += size;
        if (size > largest) {
            largest = size;
            largest_span = @intCast(hi - lo + 1);
        }
    }
    try std.testing.expect(largest * 2 >= hollow);
    try std.testing.expect(largest_span >= 40);
}

test "carved chunks match the per-block function" {
    const terrain: Terrain = .{ .seed = 1337 };
    const blocks = try std.testing.allocator.create(Chunk.Blocks);
    defer std.testing.allocator.destroy(blocks);
    // the first deep chunk along +x that both kinds of cave run through
    var cx: i32 = 0;
    var map: Heightmap = undefined;
    var caves: Caves = undefined;
    while (true) : (cx += 1) {
        try std.testing.expect(cx < 64);
        terrain.heightmap(cx, 0, &map);
        if (terrain.classify(-1, &map, &caves) == .mixed and caves.any and caves.tunnels) break;
    }
    terrain.fill(-1, &map, &caves, blocks);
    const spheres = try TestSpheres.init(terrain, &map);
    defer spheres.deinit();
    var hollow: usize = 0;
    // every other layer and row, to keep the test quick
    var y: usize = 0;
    while (y < Chunk.size) : (y += 2) {
        var z: usize = 0;
        while (z < Chunk.size) : (z += 2) {
            for (0..Chunk.size) |x| {
                const b = blocks[Chunk.index(x, y, z)];
                const wx = map.x + @as(i32, @intCast(x));
                const wy = @as(i32, @intCast(y)) - Chunk.size;
                const wz = map.z + @as(i32, @intCast(z));
                try std.testing.expectEqual(terrain.blockWith(wx, wy, wz, spheres.slice()), b);
                // and a few with the tunnels collected for the block alone
                if (x % 8 == 0 and y % 8 == 0) try std.testing.expectEqual(
                    terrain.block(wx, wy, wz),
                    b,
                );
                if (b == .air) hollow += 1;
            }
        }
    }
    try std.testing.expect(hollow > 0);
}

test "the bottom of the world is bedrock" {
    const terrain: Terrain = .{ .seed = 1337 };
    var map: Heightmap = undefined;
    terrain.heightmap(0, 0, &map);
    var caves: Caves = undefined;
    try std.testing.expectEqual(Content{ .uniform = .bedrock }, terrain.classify(-3, &map, &caves));
    var x: i32 = -20;
    while (x < 20) : (x += 1) try std.testing.expectEqual(
        BlockId.bedrock,
        terrain.block(x, world_bottom, 3 * x),
    );
}

test "spawn is on solid ground" {
    const terrain: Terrain = .{ .seed = 1337 };
    const x, const h, const z = terrain.spawnColumn(0, 0);
    try std.testing.expect(terrain.block(x, h, z) != .air);
    try std.testing.expectEqual(BlockId.air, terrain.block(x, h + 1, z));
}

test "ore veins stay inside their cell and their depth band" {
    const terrain: Terrain = .{ .seed = 1337 };
    var found: std.EnumSet(BlockId) = .empty;
    var buffer: [max_veins]Vein = undefined;
    var cx: i32 = -4;
    while (cx <= 4) : (cx += 1) {
        var cy: i32 = -2;
        while (cy <= 3) : (cy += 1) {
            var cz: i32 = -4;
            while (cz <= 4) : (cz += 1) {
                const n = terrain.veins(cx, cy, cz, &buffer);
                for (buffer[0..n]) |v| {
                    found.insert(v.block);
                    const lo, const hi = v.bounds();
                    for (lo, hi, [3]i32{ cx, cy, cz }) |l, h, c| {
                        try std.testing.expect(l >= c * Chunk.size);
                        try std.testing.expect(h < (c + 1) * Chunk.size);
                    }
                    const y: i32 = @intFromFloat(v.center[1]);
                    try std.testing.expect(y >= v.lo and y <= v.hi);
                    if (v.block == .crystal_ore) try std.testing.expect(y <= -41);
                }
            }
        }
    }
    for ([_]BlockId{ .coal_ore, .iron_ore, .gold_ore, .crystal_ore }) |ore| try std.testing.expect(found.contains(ore));
}

test "buried chunks with ore are generated in full and match the per-block function" {
    const terrain: Terrain = .{ .seed = 1337 };
    const blocks = try std.testing.allocator.create(Chunk.Blocks);
    defer std.testing.allocator.destroy(blocks);
    var ores: usize = 0;
    var cx: i32 = 0;
    while (cx < 8) : (cx += 1) {
        var map: Heightmap = undefined;
        terrain.heightmap(cx, -cx, &map);
        var cy: i32 = -2;
        while (cy <= 1) : (cy += 1) {
            var caves: Caves = undefined;
            const content = terrain.classify(cy, &map, &caves);
            terrain.fill(cy, &map, &caves, blocks);
            if (content == .uniform) {
                for (blocks) |b| try std.testing.expectEqual(content.uniform, b);
                continue;
            }
            for (0..Chunk.size) |y| {
                const wy = cy * Chunk.size + @as(i32, @intCast(y));
                for (0..Chunk.size) |z| {
                    for (0..Chunk.size) |x| {
                        const b = blocks[Chunk.index(x, y, z)];
                        switch (b) {
                            .coal_ore => try std.testing.expect(wy >= -10),
                            .iron_ore => try std.testing.expect(wy >= -50 and wy <= 40),
                            .gold_ore => try std.testing.expect(wy <= -10),
                            .crystal_ore => try std.testing.expect(wy <= -41),
                            else => continue,
                        }
                        ores += 1;
                        // spot checks, the per-block function is slow
                        if (ores % 16 == 0) {
                            try std.testing.expectEqual(
                                b,
                                terrain.block(
                                    map.x + @as(i32, @intCast(x)),
                                    wy,
                                    map.z + @as(i32, @intCast(z)),
                                ),
                            );
                        }
                    }
                }
            }
        }
    }
    try std.testing.expect(ores > 0);
}

/// A chunk column well inside a mountain range, near (0, 0), with a peak above the treeline.
fn testMountainColumn(terrain: Terrain, map: *Heightmap) void {
    var cx: i32 = 0;
    while (cx < 4096) : (cx += 1) {
        const x: f32 = @floatFromInt(cx * Chunk.size);
        if (terrain.mountainWeight(x, 0) < 1) continue;
        terrain.heightmap(cx, 0, map);
        if (map.max > treeline + alpine_jitter) return;
    }
    unreachable;
}

test "mountain ranges rise from the lowlands, with cliffs, rock and snow" {
    const terrain: Terrain = .{ .seed = 1337 };
    var lowlands = false;
    var ranges = false;
    var tallest: i32 = 0;
    var x: i32 = -8000;
    while (x < 8000) : (x += 97) {
        var z: i32 = -8000;
        while (z < 8000) : (z += 89) {
            const w = terrain.mountainWeight(@floatFromInt(x), @floatFromInt(z));
            if (w == 0) lowlands = true;
            if (w == 1) ranges = true;
            tallest = @max(tallest, terrain.height(x, z));
        }
    }
    try std.testing.expect(lowlands and ranges);
    try std.testing.expect(tallest > snow_line + alpine_jitter and tallest < max_height);

    var map: Heightmap = undefined;
    testMountainColumn(terrain, &map);
    var found: std.EnumSet(BlockId) = .empty;
    for (0..Chunk.size) |z| {
        for (0..Chunk.size) |cx| {
            const h = map.heights[z][cx];
            const top = map.surfaces[z][cx];
            found.insert(top);
            const wx = map.x + @as(i32, @intCast(cx));
            const wz = map.z + @as(i32, @intCast(z));
            try std.testing.expectEqual(top, terrain.surfaceAt(wx, wz, h));
            const slope = slopeOf(h, .{
                terrain.height(wx - 1, wz),
                terrain.height(wx + 1, wz),
                terrain.height(wx, wz - 1),
                terrain.height(wx, wz + 1),
            });
            // rock faces are bare, and nothing grows above the treeline
            if (slope >= cliff_slope and h > sea_level + 1) {
                try std.testing.expectEqual(BlockId.stone, top);
            }
            if (h >= treeline + alpine_jitter) try std.testing.expect(top != .grass);
            if (h < treeline - alpine_jitter) try std.testing.expect(top != .snow);
        }
    }
    try std.testing.expect(found.contains(.stone));
}

test "mountain chunks match the per-block function" {
    const terrain: Terrain = .{ .seed = 1337 };
    const blocks = try std.testing.allocator.create(Chunk.Blocks);
    defer std.testing.allocator.destroy(blocks);
    const map = try std.testing.allocator.create(Heightmap);
    defer std.testing.allocator.destroy(map);
    testMountainColumn(terrain, map);
    const spheres = try TestSpheres.init(terrain, map);
    defer spheres.deinit();
    var cy = @divFloor(map.min, Chunk.size);
    while (cy <= @divFloor(map.top, Chunk.size)) : (cy += 1) {
        var caves: Caves = undefined;
        switch (terrain.classify(cy, map, &caves)) {
            .uniform => |b| @memset(blocks, b),
            .mixed => terrain.fill(cy, map, &caves, blocks),
        }
        // every other layer, to keep the test quick
        var y: usize = 0;
        while (y < Chunk.size) : (y += 2) {
            for (0..Chunk.size) |z| {
                for (0..Chunk.size) |x| {
                    try std.testing.expectEqual(
                        terrain.blockWith(
                            map.x + @as(i32, @intCast(x)),
                            cy * Chunk.size + @as(i32, @intCast(y)),
                            map.z + @as(i32, @intCast(z)),
                            spheres.slice(),
                        ),
                        blocks[Chunk.index(x, y, z)],
                    );
                }
            }
        }
    }
}

/// A chunk column well inside base biome `id` (where it has all the weight), as near
/// (0, 0) as the search finds one; with `coast`, one whose middle is within a block
/// of the sea level.
fn testBiomeColumn(terrain: Terrain, id: biome.Id, coast: bool) ?[2]i32 {
    const step = 4;
    var ring: i32 = 0;
    while (ring < 300) : (ring += 1) {
        var cz = -ring;
        while (cz <= ring) : (cz += 1) {
            var cx = -ring;
            while (cx <= ring) : (cx += if (@abs(cz) == ring) 1 else 2 * ring) {
                const x = cx * step * Chunk.size + Chunk.size / 2;
                const z = cz * step * Chunk.size + Chunk.size / 2;
                const w = biome.weights(terrain, @floatFromInt(x), @floatFromInt(z));
                const by_sea = @abs(terrain.height(x, z) - sea_level) <= 1;
                const inside = w[@backingInt(id)] == 1;
                if (inside and (!coast or by_sea)) return .{ cx * step, cz * step };
                if (ring == 0) break;
            }
        }
    }
    return null;
}

test "every base biome shows up, and its chunks match the per-block function" {
    const terrain: Terrain = .{ .seed = 7 };
    const blocks = try std.testing.allocator.create(Chunk.Blocks);
    defer std.testing.allocator.destroy(blocks);
    const map = try std.testing.allocator.create(Heightmap);
    defer std.testing.allocator.destroy(map);
    for (std.enums.values(biome.Id)) |id| {
        const column = testBiomeColumn(terrain, id, false) orelse return error.BiomeNotFound;
        terrain.heightmap(column[0], column[1], map);
        for (map.biomes) |row| {
            for (row) |b| try std.testing.expectEqual(id, b);
        }
        const spheres = try TestSpheres.init(terrain, map);
        defer spheres.deinit();
        // trees grow on their biome's ground, above the sea
        for (map.trees[0..map.tree_count]) |t| {
            const ground_block = terrain.blockWith(t.x, t.base - 1, t.z, spheres.slice());
            try std.testing.expect(biome.get(terrain.biomeAt(t.x, t.z)).growsTreesOn(ground_block));
            try std.testing.expect(t.base > sea_level);
        }
        var cy = @divFloor(@min(map.min, sea_level), Chunk.size);
        while (cy <= @divFloor(map.top, Chunk.size)) : (cy += 1) {
            var caves: Caves = undefined;
            switch (terrain.classify(cy, map, &caves)) {
                .uniform => |b| @memset(blocks, b),
                .mixed => terrain.fill(cy, map, &caves, blocks),
            }
            // every other layer, to keep the test quick
            var y: usize = 0;
            while (y < Chunk.size) : (y += 2) {
                for (0..Chunk.size) |z| {
                    for (0..Chunk.size) |x| {
                        try std.testing.expectEqual(
                            terrain.blockWith(
                                map.x + @as(i32, @intCast(x)),
                                cy * Chunk.size + @as(i32, @intCast(y)),
                                map.z + @as(i32, @intCast(z)),
                                spheres.slice(),
                            ),
                            blocks[Chunk.index(x, y, z)],
                        );
                    }
                }
            }
        }
    }
}

test "tropical coasts have broad beaches, shallow lagoons and leaning palms" {
    const terrain: Terrain = .{ .seed = 7 };
    const blocks = try std.testing.allocator.create(Chunk.Blocks);
    defer std.testing.allocator.destroy(blocks);
    const map = try std.testing.allocator.create(Heightmap);
    defer std.testing.allocator.destroy(map);
    const start = testBiomeColumn(
        terrain,
        .@"tropical coast",
        true,
    ) orelse return error.BiomeNotFound;

    var beach: usize = 0;
    var lagoon: usize = 0;
    var deep: usize = 0;
    var palms: usize = 0;
    var logs: usize = 0;
    var fronds: usize = 0;
    var dz: i32 = -2;
    while (dz <= 2) : (dz += 1) {
        var dx: i32 = -2;
        while (dx <= 2) : (dx += 1) {
            terrain.heightmap(start[0] + dx, start[1] + dz, map);
            for (map.heights, map.surfaces, map.biomes) |hs, ss, bs| {
                for (hs, ss, bs) |h, s, b| {
                    if (b != .@"tropical coast") continue;
                    if (s == .sand and h > sea_level + 1) beach += 1;
                    if (h < sea_level and h >= sea_level - 4) lagoon += 1;
                    if (h < sea_level - 4) deep += 1;
                }
            }
            // the area may reach past the coast, where other trees grow
            for (map.trees[0..map.tree_count]) |t| {
                const tropical = terrain.biomeAt(t.x, t.z) == .@"tropical coast";
                try std.testing.expectEqual(tropical, t.kind == .palm or t.kind == .bamboo);
                if (tropical) palms += 1;
            }
            var cy: i32 = @divFloor(sea_level, Chunk.size);
            while (cy <= @divFloor(map.top, Chunk.size)) : (cy += 1) {
                var caves: Caves = undefined;
                if (terrain.classify(cy, map, &caves) != .mixed) continue;
                terrain.fill(cy, map, &caves, blocks);
                for (blocks) |b| {
                    if (b == .palm_log) logs += 1;
                    if (b == .palm_fronds) fronds += 1;
                }
            }
        }
    }
    try std.testing.expect(beach > 0);
    // the shelf keeps most of the sea shallow
    try std.testing.expect(lagoon > deep);
    try std.testing.expect(palms > 0);
    try std.testing.expect(fronds > logs and logs > 0);
}

test "bamboo grows in clumps inland on tropical coasts, down to the ground" {
    const terrain: Terrain = .{ .seed = 7 };
    const map = try std.testing.allocator.create(Heightmap);
    defer std.testing.allocator.destroy(map);
    const start = testBiomeColumn(terrain, .@"tropical coast", false) orelse
        return error.BiomeNotFound;
    var clumps: usize = 0;
    var stalks: usize = 0;
    var dz: i32 = -8;
    while (dz <= 8) : (dz += 1) {
        var dx: i32 = -8;
        while (dx <= 8) : (dx += 1) {
            terrain.heightmap(start[0] + dx, start[1] + dz, map);
            for (map.trees[0..map.tree_count]) |t| {
                if (t.kind != .bamboo) continue;
                clumps += 1;
                for ([_]i32{ -1, 0, 1 }) |x| for ([_]i32{ -1, 0, 1 }) |z| {
                    const stalk = terrain.treeBlock(t, t.x + x, t.base, t.z + z) orelse continue;
                    try std.testing.expectEqual(.bamboo, stalk);
                    stalks += 1;
                    // it stands on the ground, or in it
                    const ground_y = terrain.height(t.x + x, t.z + z);
                    try std.testing.expect(ground_y + 1 >= t.bottom());
                };
                try std.testing.expectEqual(.bamboo, terrain.treeBlock(t, t.x, t.base, t.z).?);
                try std.testing.expectEqual(null, terrain.treeBlock(t, t.x, t.top() + 1, t.z));
            }
        }
    }
    try std.testing.expect(clumps > 0);
    try std.testing.expect(stalks > 2 * clumps);
}

test "palms lean one block, and every block stays within reach of the trunk" {
    const terrain: Terrain = .{ .seed = 3 };
    for (0..16) |i| {
        const t: Tree = .{
            .x = @intCast(i * 37),
            .z = 5,
            .base = 30,
            .height = 6 + @as(i32, @intCast(i % 4)),
            .kind = .palm,
        };
        var trunk_top: ?[2]i32 = null;
        var count: usize = 0;
        var y = t.base - 1;
        while (y <= t.top() + 1) : (y += 1) {
            var dz: i32 = -tree_reach - 1;
            while (dz <= tree_reach + 1) : (dz += 1) {
                var dx: i32 = -tree_reach - 1;
                while (dx <= tree_reach + 1) : (dx += 1) {
                    const b = terrain.treeBlock(t, t.x + dx, y, t.z + dz) orelse continue;
                    count += 1;
                    try std.testing.expect(@abs(dx) <= tree_reach and @abs(dz) <= tree_reach);
                    try std.testing.expect(y >= t.base and y <= t.top());
                    if (b == .palm_log and y == t.top() - 1) trunk_top = .{ dx, dz };
                    if (b == .palm_log and y == t.base) try std.testing.expect(dx == 0 and dz == 0);
                }
            }
        }
        const lean = trunk_top orelse return error.NoTrunk;
        try std.testing.expectEqual(@as(u32, 1), @abs(lean[0]) + @abs(lean[1]));
        // trunk, tuft, 4 × 3 straight and 4 × 2 diagonal fronds
        try std.testing.expectEqual(@as(usize, @intCast(t.height)) + 1 + 12 + 8, count);
    }
}

test "every kind of tree stays within reach of its trunk and between its bottom and top" {
    const terrain: Terrain = .{ .seed = 3 };
    for (std.enums.values(Tree.Kind)) |kind| {
        for (0..16) |i| {
            const t: Tree = .{
                .x = @intCast(i * 37),
                .z = 5,
                .base = 30,
                .height = trunkHeight(kind, @intCast(i % 4)),
                .kind = kind,
            };
            var count: usize = 0;
            var y = t.bottom() - 2;
            while (y <= t.top() + 2) : (y += 1) {
                var dz: i32 = -tree_reach - 2;
                while (dz <= tree_reach + 2) : (dz += 1) {
                    var dx: i32 = -tree_reach - 2;
                    while (dx <= tree_reach + 2) : (dx += 1) {
                        if (terrain.treeBlock(t, t.x + dx, y, t.z + dz) == null) continue;
                        count += 1;
                        try std.testing.expect(@abs(dx) <= tree_reach and @abs(dz) <= tree_reach);
                        try std.testing.expect(y >= t.bottom() and y <= t.top());
                    }
                }
            }
            try std.testing.expect(count >= 2);
        }
    }
}

test "deserts, taiga, swamps and savannas have their own ground, trees and water" {
    const terrain: Terrain = .{ .seed = 7 };
    const map = try std.testing.allocator.create(Heightmap);
    defer std.testing.allocator.destroy(map);
    const Case = struct { id: biome.Id, top: BlockId, tree: Tree.Kind };
    const cases = [_]Case{
        .{ .id = .desert, .top = .sand, .tree = .cactus },
        .{ .id = .taiga, .top = .snowy_grass, .tree = .spruce },
        .{ .id = .swamp, .top = .mud, .tree = .willow },
        .{ .id = .savanna, .top = .dry_grass, .tree = .acacia },
    };
    for (cases) |case| {
        const start = testBiomeColumn(terrain, case.id, false) orelse return error.BiomeNotFound;
        var tops: usize = 0;
        var trees: usize = 0;
        var dz: i32 = -3;
        while (dz <= 3) : (dz += 1) {
            var dx: i32 = -3;
            while (dx <= 3) : (dx += 1) {
                terrain.heightmap(start[0] + dx, start[1] + dz, map);
                for (map.surfaces, map.biomes) |row, biome_row| {
                    for (row, biome_row) |s, b| {
                        if (b == case.id and s == case.top) tops += 1;
                    }
                }
                for (map.trees[0..map.tree_count]) |t| {
                    if (terrain.biomeAt(t.x, t.z) == case.id) {
                        try std.testing.expectEqual(case.tree, t.kind);
                        trees += 1;
                    }
                }
            }
        }
        try std.testing.expect(tops > 0);
        try std.testing.expect(trees > 0);
    }
    // sandstone under the desert's sand, and taiga water frozen at the top
    const desert = testBiomeColumn(terrain, .desert, false).?;
    const dx = desert[0] * Chunk.size + 8;
    const dz = desert[1] * Chunk.size + 8;
    try std.testing.expectEqual(BlockId.sandstone, terrain.block(dx, terrain.height(dx, dz) - 5, dz));
    const lake = testBiomeColumn(terrain, .taiga, true) orelse return error.BiomeNotFound;
    var found_ice = false;
    for (0..Chunk.size) |z| for (0..Chunk.size) |x| {
        const wx = lake[0] * Chunk.size + @as(i32, @intCast(x));
        const wz = lake[1] * Chunk.size + @as(i32, @intCast(z));
        if (terrain.height(wx, wz) < sea_level) {
            try std.testing.expectEqual(BlockId.ice, terrain.block(wx, sea_level, wz));
            found_ice = true;
        }
    };
    try std.testing.expect(found_ice);
}

test "biomes are found by name" {
    try std.testing.expectEqual(BiomeTarget{ .base = .plains }, biomeByName("plains").?);
    const tropical: BiomeTarget = .{ .base = .@"tropical coast" };
    try std.testing.expectEqual(tropical, biomeByName("Tropical_Coast").?);
    try std.testing.expectEqual(tropical, biomeByName("trop").?);
    try std.testing.expectEqual(BiomeTarget{ .relief = 0 }, biomeByName("mountains").?);
    try std.testing.expectEqual(@as(?BiomeTarget, null), biomeByName("volcano"));
    try std.testing.expectEqual(@as(?BiomeTarget, null), biomeByName(""));
    for (biome_names, 0..) |name, i| {
        try std.testing.expectEqual(biomeTarget(i), biomeByName(name).?);
    }
}

test "every biome is found on dry land inside it" {
    const terrain: Terrain = .{ .seed = 7 };
    for (0..biome_names.len) |i| {
        const target = biomeTarget(i);
        const at = terrain.findBiome(100, -50, target, 10_000) orelse return error.BiomeNotFound;
        try std.testing.expect(terrain.height(at[0], at[1]) > sea_level);
        const fx: f32 = @floatFromInt(at[0]);
        const fz: f32 = @floatFromInt(at[1]);
        switch (target) {
            .base => |id| try std.testing.expectEqual(id, terrain.biomeAt(at[0], at[1])),
            .relief => |r| try std.testing.expect(biome.relief[r].weight(terrain, fx, fz) >= 0.9),
        }
    }
    // where you stand counts
    const here = terrain.findBiome(100, -50, .{ .base = .plains }, 10_000).?;
    if (terrain.biomeAt(100, -50) == .plains and terrain.height(100, -50) > sea_level) {
        try std.testing.expectEqual([2]i32{ 100, -50 }, here);
    }
}

test "homes stand on flat dry ground in most biomes, and chunks have them whole" {
    const terrain: Terrain = .{ .seed = 7 };
    var found: usize = 0;
    var seen: std.EnumSet(biome.Id) = .empty;
    var first: ?Home = null;
    var doors: [3][3]bool = @splat(@splat(false));
    var cz: i32 = -12;
    while (cz < 12) : (cz += 1) {
        var cx: i32 = -12;
        while (cx < 12) : (cx += 1) {
            const home = terrain.homeIn(.{ cx, cz }) orelse continue;
            found += 1;
            seen.insert(terrain.biomeAt(home.x, home.z));
            doors[@intCast(home.door[0] + 1)][@intCast(home.door[1] + 1)] = true;
            if (first == null) first = home;
            try std.testing.expectEqual(cx, @divFloor(home.x, home_cell));
            const out = home.outside();
            // the way out of the door is at most a step down
            const ground_there = terrain.height(home.x + 3 * home.door[0], home.z + 3 * home.door[1]);
            try std.testing.expect(home.floor - ground_there <= 1 and ground_there <= home.floor);
            try std.testing.expect(@abs(out[0]) >= home_free - 5 or @abs(out[2]) >= home_free - 5);
        }
    }
    try std.testing.expect(found > 100);
    try std.testing.expect(seen.count() >= 4);
    // doors on every side
    try std.testing.expect(doors[0][1] and doors[2][1] and doors[1][0] and doors[1][2]);

    // the chunks around it have the same blocks as `block`, which has the home's
    const home = first.?;
    var column_z = @divFloor(home.z - home_clearing, Chunk.size);
    while (column_z <= @divFloor(home.z + home_clearing, Chunk.size)) : (column_z += 1) {
        var column_x = @divFloor(home.x - home_clearing, Chunk.size);
        while (column_x <= @divFloor(home.x + home_clearing, Chunk.size)) : (column_x += 1) {
            const map = try std.testing.allocator.create(Heightmap);
            defer std.testing.allocator.destroy(map);
            terrain.heightmap(column_x, column_z, map);
            const caves = try std.testing.allocator.create(Caves);
            defer std.testing.allocator.destroy(caves);
            const blocks = try std.testing.allocator.create(Chunk.Blocks);
            defer std.testing.allocator.destroy(blocks);
            var y = home.bottom() - 1;
            while (y <= home.top() + 1) : (y += 1) {
                const chunk_y = @divFloor(y, Chunk.size);
                const content = terrain.classify(chunk_y, map, caves);
                if (content == .mixed) terrain.fill(chunk_y, map, caves, blocks);
                var dz: i32 = -home_clearing;
                while (dz <= home_clearing) : (dz += 1) {
                    var dx: i32 = -home_clearing;
                    while (dx <= home_clearing) : (dx += 1) {
                        const x = home.x + dx - map.x;
                        const z = home.z + dz - map.z;
                        if (x < 0 or z < 0 or x >= Chunk.size or z >= Chunk.size) continue;
                        const here = switch (content) {
                            .uniform => |id| id,
                            .mixed => blocks[Chunk.index(@intCast(x), @intCast(y - chunk_y * Chunk.size), @intCast(z))],
                        };
                        try std.testing.expectEqual(terrain.block(home.x + dx, y, home.z + dz), here);
                        if (home.block(home.x + dx, y, home.z + dz)) |own| {
                            try std.testing.expectEqual(own, here);
                        }
                    }
                }
            }
        }
    }
    const feet = home.inside();
    try std.testing.expectEqual(.air, terrain.block(feet[0], feet[1], feet[2]));
    try std.testing.expectEqual(.air, terrain.block(feet[0], feet[1] + 1, feet[2]));
}
