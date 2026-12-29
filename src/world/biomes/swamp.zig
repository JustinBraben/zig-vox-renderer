//! Swamp: warm, wet lowland by the sea, barely above the water. Mud flats, still pools,
//! reeds and drooping willows.

const std = @import("std");
const Terrain = @import("../Terrain.zig");
const biome = @import("../biome.zig");
const BlockId = @import("../block.zig").BlockId;
const plains = @import("plains.zig");

/// Salts: 5000 pools, 5001 mud, 5002 groves, 5003 plants, 5004 border dither.
pub const def: biome.Biome = .{
    .name = "swamp",
    .salts = &.{ 5000, 5001, 5002, 5003 },
    .dither_salt = 5004,
    .climate = .{
        .temperature = .{ .lo = 0.44, .hi = 0.58 },
        .humidity = .atLeast(0.58),
        .continentalness = .atMost(0.45),
    },
    .height = height,
    .top = top,
    .subsurface = subsurface,
    .tree_cover = treeCover,
    .tree_kind = treeKind,
    .tree_ground = &.{ .grass, .mud },
    .plant = plant,
    .plant_ground = &.{ .grass, .mud },
    .lod_canopy = .willow_leaves,
    .shore = .mud,
};

const sea: f32 = Terrain.sea_level;

/// The lowlands' heights pressed flat around the sea level, as tropical.zig does it:
/// pairs of from, to.
const shelf = [_][2]f32{
    .{ sea - 20, sea - 20 },
    .{ sea - 8, sea - 2 },
    .{ sea, sea + 0.6 },
    .{ sea + 16, sea + 3.5 },
    .{ sea + 30, sea + 30 },
};

/// Pools: the ground dips under the water where their noise is above this.
const pool_threshold = 0.55;
const pool_ramp = 0.08;
const pool_scale = 24;
const pool_floor = sea - 1.5;

fn height(t: Terrain, x: f32, z: f32) f32 {
    var h = flatten(plains.lowland(t, x, z));
    const low = std.math.clamp((sea + 4 - h) / 3, 0, 1);
    if (low > 0 and h > pool_floor) {
        const pools = t.fbm(x / pool_scale, z / pool_scale, 2, 5000);
        const dip = Terrain.smooth(std.math.clamp((pools - pool_threshold) / pool_ramp, 0, 1));
        h = std.math.lerp(h, pool_floor, dip * low);
    }
    return h;
}

fn flatten(h: f32) f32 {
    if (h <= shelf[0][0] or h >= shelf[shelf.len - 1][0]) return h;
    for (shelf[0 .. shelf.len - 1], shelf[1..]) |a, b| {
        if (h <= b[0]) return std.math.lerp(a[1], b[1], (h - a[0]) / (b[0] - a[0]));
    }
    unreachable;
}

/// Mud near the water and in patches, grass on the drier ground.
fn top(t: Terrain, col: biome.Column) BlockId {
    if (col.surface <= Terrain.sea_level + 2) return .mud;
    const fx: f32 = @floatFromInt(col.x);
    const fz: f32 = @floatFromInt(col.z);
    return if (t.fbm(fx / 14, fz / 14, 2, 5001) > 0.6) .mud else .grass;
}

fn subsurface(surface_block: BlockId, depth: i32) ?BlockId {
    if (surface_block != .mud) return null;
    if (depth < 2) return .mud;
    return if (depth < 5) .dirt else null;
}

/// Willow groves, and a scattering of willows between them.
fn treeCover(t: Terrain, x: i32, z: i32, _: ?i32) f32 {
    const n = t.fbm(@as(f32, @floatFromInt(x)) / 60, @as(f32, @floatFromInt(z)) / 60, 2, 5002);
    const s = std.math.clamp((n - 0.45) / 0.2, 0, 1);
    return 0.08 + Terrain.smooth(s) * 0.4;
}

fn treeKind(_: Terrain, _: biome.Column, _: u64) Terrain.Tree.Kind {
    return .willow;
}

const reed_chance = 0.14;
const tall_grass_chance = 0.18;
const flower_chance = 0.006;

fn plant(t: Terrain, x: i32, z: i32) ?BlockId {
    const h = t.hash(x, z, 5003);
    const roll = @as(f32, @floatFromInt(h >> 40)) / @as(f32, 1 << 24);
    if (roll < flower_chance) return .bluebell;
    if (roll < flower_chance + reed_chance) return .reeds;
    if (roll < flower_chance + reed_chance + tall_grass_chance) return .tall_grass;
    return null;
}
