//! Desert: hot, dry inland sand seas, with long dunes lined up across the wind, sandstone
//! under the sand, a few cacti and dead bushes.

const std = @import("std");
const Terrain = @import("../Terrain.zig");
const biome = @import("../biome.zig");
const BlockId = @import("../block.zig").BlockId;
const plains = @import("plains.zig");

/// Salts: 3000..3002 dunes, 3003 and 3004 plants, 3005 border dither, 3006 cacti.
pub const def: biome.Biome = .{
    .name = "desert",
    .salts = &.{ 3000, 3001, 3002, 3003, 3004, 3006 },
    .dither_salt = 3005,
    .climate = .{
        .temperature = .atLeast(0.6),
        .humidity = .atMost(0.42),
        .continentalness = .atLeast(0.4),
    },
    .height = height,
    .top = top,
    .subsurface = subsurface,
    .tree_cover = treeCover,
    .tree_kind = treeKind,
    .tree_ground = &.{.sand},
    .plant = plant,
    .plant_ground = &.{.sand},
};

/// Dunes run across this direction (radians from +x), the way the wind blows.
const wind_angle = 0.3;
/// Dune crests are about this far apart, and this many times as long.
const dune_scale = 34;
const dune_stretch = 3;
const dune_height = 9;

fn height(t: Terrain, x: f32, z: f32) f32 {
    // the lowlands pressed flatter, into a broad basin
    const sea: f32 = Terrain.sea_level;
    const base = sea + 6 + (plains.lowland(t, x, z) - sea) * 0.45;
    // a slow warp so the crests wander
    const wx = x + (t.fbm(x / 200, z / 200, 2, 3000) - 0.5) * 60;
    const c = @cos(wind_angle);
    const s = @sin(wind_angle);
    const across = (wx * c + z * s) / dune_scale;
    const along = (z * c - wx * s) / (dune_scale * dune_stretch);
    const n = t.gradientNoise(across, 0.53, along, 3001);
    // sharp crests, broad troughs
    var r = 1 - @abs(n);
    r *= r;
    // some fields of dunes stand taller than others
    const field = t.fbm(x / 400, z / 400, 2, 3002);
    return base + r * dune_height * (0.4 + field);
}

fn top(_: Terrain, _: biome.Column) BlockId {
    return .sand;
}

/// A few blocks of sand on sandstone.
fn subsurface(surface_block: BlockId, depth: i32) ?BlockId {
    if (surface_block != .sand) return null;
    if (depth < 3) return .sand;
    return if (depth < 12) .sandstone else null;
}

/// Cacti, few and far between.
fn treeCover(t: Terrain, x: i32, z: i32, _: ?i32) f32 {
    const n = t.valueNoise(@as(f32, @floatFromInt(x)) / 60, @as(f32, @floatFromInt(z)) / 60, 3006);
    return 0.03 + 0.07 * n;
}

fn treeKind(_: Terrain, _: biome.Column, _: u64) Terrain.Tree.Kind {
    return .cactus;
}

const dead_bush_chance = 0.012;

fn plant(t: Terrain, x: i32, z: i32) ?BlockId {
    const h = t.hash(x, z, 3003);
    const roll = @as(f32, @floatFromInt(h >> 40)) / @as(f32, 1 << 24);
    // more of them in the troughs between fields of dunes
    const fx: f32 = @floatFromInt(x);
    const fz: f32 = @floatFromInt(z);
    const scrub = t.valueNoise(fx / 40, fz / 40, 3004);
    return if (roll < dead_bush_chance * (0.5 + scrub * 1.5)) .dead_bush else null;
}
