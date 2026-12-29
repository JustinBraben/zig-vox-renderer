//! Biomes: what the land looks like where. Each biome lives in its own file under
//! `biomes/` and is listed once in `base` or `relief` below.
//!
//! - **Base** biomes cover the world between them. Three slow noise fields, the
//!   climate (temperature, humidity and continentalness, which is low by the sea),
//!   decide which: each base biome names the climate it grows in, and biomes fade
//!   into each other over `climate_blend`. The first one, plains, takes whatever no
//!   other biome claims.
//! - **Relief** biomes (mountains) rise out of whatever base biome is under them,
//!   where their own weight noise says, and reshape its height.
//!
//! Heights blend by weight, so borders never make cliffs. Surface blocks, trees and
//! plants come from the dominant base biome, picked with a little noise so borders
//! are ragged.
//!
//! See "Adding a biome" in README.md.

const std = @import("std");
const Terrain = @import("Terrain.zig");
const BlockId = @import("block.zig").BlockId;

const plains = @import("biomes/plains.zig");
const tropical = @import("biomes/tropical.zig");
const desert = @import("biomes/desert.zig");
const taiga = @import("biomes/taiga.zig");
const swamp = @import("biomes/swamp.zig");
const savanna = @import("biomes/savanna.zig");
const mountains = @import("biomes/mountains.zig");

/// Base biomes; the first is the fallback where no other one's climate fits.
pub const base = [_]Biome{
    plains.def,
    tropical.def,
    desert.def,
    taiga.def,
    swamp.def,
    savanna.def,
};

/// Relief biomes, applied in order on top of the base height.
pub const relief = [_]Relief{
    mountains.def,
};

/// One per base biome, in `base` order.
pub const Id = blk: {
    var names: [base.len][]const u8 = undefined;
    var values: [base.len]u8 = undefined;
    for (base, 0..) |b, i| {
        names[i] = b.name;
        values[i] = i;
    }
    break :blk @Enum(u8, .exhaustive, &names, &values);
};

pub fn get(id: Id) *const Biome {
    return &base[@backingInt(id)];
}

/// A range of one climate field, which is in [0, 1). Biomes fade out over
/// `climate_blend` outside it.
pub const Range = struct {
    lo: f32 = -1,
    hi: f32 = 2,

    pub const any: Range = .{};

    pub fn atLeast(lo: f32) Range {
        return .{ .lo = lo };
    }

    pub fn atMost(hi: f32) Range {
        return .{ .hi = hi };
    }

    /// 1 inside the range, fading to 0 over `climate_blend` outside it.
    fn fit(self: Range, v: f32) f32 {
        const below = (v - (self.lo - climate_blend)) / climate_blend;
        const above = ((self.hi + climate_blend) - v) / climate_blend;
        return Terrain.smooth(std.math.clamp(@min(below, above), 0, 1));
    }
};

/// Where a base biome grows. Each field of the climate is fbm noise in [0, 1),
/// mostly within 0.25..0.75.
pub const Climate = struct {
    temperature: Range = .any,
    humidity: Range = .any,
    /// low near and under the sea, high inland (the lowlands' "continent" noise)
    continentalness: Range = .any,
};

/// How far outside its climate a biome fades out, in climate units.
pub const climate_blend = 0.05;
/// Temperature and humidity change over about this many blocks.
const climate_scale = 2000;

/// The column a surface, tree or plant hook is asked about.
pub const Column = struct {
    x: i32,
    z: i32,
    /// y of the top solid block
    surface: i32,
    /// largest drop or rise to a neighboring column
    slope: i32,
};

/// A base biome. Every hook is called with the terrain so it can sample noise.
pub const Biome = struct {
    name: [:0]const u8,
    /// Every noise salt the biome's hooks use, plus `dither_salt`; checked at compile
    /// time not to clash with another biome's or the terrain's own (`global_salts`).
    /// New biomes take a fresh block of numbers (see README.md).
    salts: []const u64,
    /// salt of the noise that makes this biome's borders ragged
    dither_salt: u64,
    /// Where it grows. Ignored for the fallback biome (the first in `base`).
    climate: Climate = .{},

    /// Surface height at (x, z), before relief biomes.
    height: *const fn (t: Terrain, x: f32, z: f32) f32,
    /// Top block of a dry-land column that isn't a beach, cliff or relief rock
    /// (those come first, in `Terrain.topBlock`).
    top: *const fn (t: Terrain, col: Column) BlockId,
    /// The block `depth` below a surface of `top`, or null for the usual layers
    /// (dirt under grass, sand then gravel under sand, stone under the rest).
    subsurface: *const fn (top: BlockId, depth: i32) ?BlockId = noSubsurface,
    /// Chance in [0, 1) that a tree cell around (x, z) holds a tree, for a column with
    /// surface height `surface`. With null it must return an upper bound for any
    /// height, which is checked first so most empty cells skip the height lookup.
    tree_cover: *const fn (t: Terrain, x: i32, z: i32, surface: ?i32) f32,
    /// The kind of tree in a cell that holds one; `hash` is the cell's.
    tree_kind: *const fn (t: Terrain, col: Column, hash: u64) Terrain.Tree.Kind,
    /// Surface blocks trees grow on.
    tree_ground: []const BlockId = &.{.grass},
    /// The plant on top of a `plant_ground` column at (x, z), if any.
    plant: *const fn (t: Terrain, x: i32, z: i32) ?BlockId,
    /// Surface blocks plants grow on.
    plant_ground: []const BlockId = &.{.grass},
    /// What distant terrain shows where the trees are dense (`tree_cover` over
    /// `Lod.forest_cover`); null for none.
    lod_canopy: ?BlockId = null,
    /// Top block of beaches and the sea floor, up to one block above the sea.
    shore: BlockId = .sand,
    /// The block at the sea level where there is water, such as ice where it freezes.
    water_top: BlockId = .water,

    pub fn growsTreesOn(self: *const Biome, top: BlockId) bool {
        return std.mem.indexOfScalar(BlockId, self.tree_ground, top) != null;
    }

    pub fn growsPlantsOn(self: *const Biome, top: BlockId) bool {
        return std.mem.indexOfScalar(BlockId, self.plant_ground, top) != null;
    }
};

fn noSubsurface(_: BlockId, _: i32) ?BlockId {
    return null;
}

/// A relief biome, rising out of the base biomes.
pub const Relief = struct {
    name: [:0]const u8,
    /// as `Biome.salts`
    salts: []const u64,
    /// How much of (x, z) the relief covers, 0..1.
    weight: *const fn (t: Terrain, x: f32, z: f32) f32,
    /// Surface height where `weight` is `w` > 0, from the height `below` it.
    height: *const fn (t: Terrain, x: f32, z: f32, below: f32, w: f32) f32,
    /// Top block of a dry-land column that isn't a beach or a cliff, or null to leave
    /// it to the base biome. Asked everywhere, so it should only claim heights the
    /// base biomes don't reach (or check its weight itself).
    top: *const fn (t: Terrain, col: Column) ?BlockId,
    /// Factor on every biome's tree cover at surface height `surface`, everywhere.
    tree_thinning: *const fn (surface: i32) f32,
};

/// 2D noise and hash salts (`fbm`, `valueNoise`, `hash`) the terrain uses outside the
/// biomes: tree cells and canopies (3, 4, 5, 6), cave entrances (14), the climate (80,
/// 81). 3D noise (`hash3`, `gradientNoise`: bedrock, ores, caves) is a different
/// function, so its salts don't clash with these.
pub const global_salts = [_]u64{ 3, 4, 5, 6, 14, temperature_salt, humidity_salt };
const temperature_salt = 80;
const humidity_salt = 81;

comptime {
    @setEvalBranchQuota(100_000);
    var used: []const u64 = &global_salts;
    for (base) |b| used = checkSalts(used, b.name, b.salts ++ .{b.dither_salt});
    for (relief) |r| used = checkSalts(used, r.name, r.salts);
}

fn checkSalts(
    comptime used: []const u64,
    comptime name: []const u8,
    comptime salts: []const u64,
) []const u64 {
    for (salts, 0..) |s, i| {
        const taken = std.mem.indexOfScalar(u64, used, s) != null;
        const repeated = std.mem.indexOfScalar(u64, salts[0..i], s) != null;
        if (taken or repeated) {
            @compileError(std.fmt.comptimePrint("biome {s} reuses noise salt {d}", .{ name, s }));
        }
    }
    return used ++ salts;
}

/// Weight of each base biome at (x, z), summing to 1.
pub const Weights = [base.len]f32;

/// The base biome weights at (x, z).
pub fn weights(t: Terrain, x: f32, z: f32) Weights {
    var w: Weights = @splat(0);
    var others: f32 = 0;
    if (base.len > 1) {
        const temperature = t.fbm(x / climate_scale, z / climate_scale, 3, temperature_salt);
        const humidity = t.fbm(x / climate_scale, z / climate_scale, 3, humidity_salt);
        const continentalness = plains.continentalness(t, x, z);
        for (base[1..], w[1..]) |b, *wi| {
            const c = b.climate;
            wi.* = c.temperature.fit(temperature) * c.humidity.fit(humidity) *
                c.continentalness.fit(continentalness);
            others += wi.*;
        }
    }
    // the fallback fills in what the others leave; where they overlap, they share
    w[0] = @max(1 - others, 0);
    const total = w[0] + others;
    if (total != 1) {
        for (&w) |*wi| wi.* /= total;
    }
    return w;
}

/// Surface height at (x, z) for base weights `w`, with the relief biomes, before
/// rounding down to a block.
pub fn height(t: Terrain, x: f32, z: f32, w: Weights) f32 {
    var h: f32 = 0;
    for (base, w) |b, wi| {
        if (wi == 0) continue;
        // a lone biome's height is used as is, not scaled by a weight of 1
        h = if (wi == 1) b.height(t, x, z) else h + wi * b.height(t, x, z);
    }
    for (relief) |r| {
        const rw = r.weight(t, x, z);
        if (rw > 0) h = r.height(t, x, z, h, rw);
    }
    return h;
}

/// Base biomes within this much weight of the heaviest may win a column, depending on
/// the dither noise; so borders are ragged over the middle of the blend.
const dither = 0.3;
const dither_scale = 6;

/// The base biome whose surface, trees and plants the column at (x, z) has, given
/// the weights there.
pub fn dominant(t: Terrain, x: i32, z: i32, w: Weights) Id {
    var best: usize = 0;
    var best_score: f32 = -1;
    for (base, w, 0..) |b, wi, i| {
        if (wi == 0) continue;
        if (wi == 1) return @fromBackingInt(@intCast(i));
        const n = t.valueNoise(
            @as(f32, @floatFromInt(x)) / dither_scale,
            @as(f32, @floatFromInt(z)) / dither_scale,
            b.dither_salt,
        );
        const score = wi + (n - 0.5) * dither;
        if (score > best_score) {
            best = i;
            best_score = score;
        }
    }
    return @fromBackingInt(@intCast(best));
}

/// Index of the first relief biome covering at least half of (x, z), for display.
pub fn reliefAt(t: Terrain, x: f32, z: f32) ?usize {
    for (relief, 0..) |r, i| {
        if (r.weight(t, x, z) >= 0.5) return i;
    }
    return null;
}
