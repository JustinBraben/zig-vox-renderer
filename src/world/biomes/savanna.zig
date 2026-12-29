//! Savanna: hot, half-dry grassland. Dry yellow grass, flat-topped mesas, and acacias
//! standing alone or in loose groups.

const std = @import("std");
const Terrain = @import("../Terrain.zig");
const biome = @import("../biome.zig");
const BlockId = @import("../block.zig").BlockId;
const plains = @import("plains.zig");

/// Salts: 6000 mesas, 6001 groves, 6002 plants, 6003 border dither.
pub const def: biome.Biome = .{
    .name = "savanna",
    .salts = &.{ 6000, 6001, 6002 },
    .dither_salt = 6003,
    .climate = .{
        .temperature = .atLeast(0.56),
        .humidity = .{ .lo = 0.4, .hi = 0.5 },
    },
    .height = height,
    .top = top,
    .subsurface = subsurface,
    .tree_cover = treeCover,
    .tree_kind = treeKind,
    .tree_ground = &.{.dry_grass},
    .plant = plant,
    .plant_ground = &.{.dry_grass},
    .lod_canopy = .acacia_leaves,
};

/// Mesas rise where their noise is above this, `mesa_height` blocks over the plain.
const mesa_threshold = 0.6;
const mesa_ramp = 0.03;
const mesa_scale = 110;
const mesa_height = 9;

fn height(t: Terrain, x: f32, z: f32) f32 {
    const sea: f32 = Terrain.sea_level;
    // the lowlands, a little flatter
    const h = sea + (plains.lowland(t, x, z) - sea) * 0.7;
    if (h < sea + 3) return h;
    const n = t.fbm(x / mesa_scale, z / mesa_scale, 3, 6000);
    const rise = Terrain.smooth(std.math.clamp((n - mesa_threshold) / mesa_ramp, 0, 1));
    return h + rise * mesa_height;
}

fn top(_: Terrain, _: biome.Column) BlockId {
    return .dry_grass;
}

fn subsurface(surface_block: BlockId, depth: i32) ?BlockId {
    return if (surface_block == .dry_grass and depth < 4) .dirt else null;
}

/// Lone acacias, a few more in loose groves.
fn treeCover(t: Terrain, x: i32, z: i32, _: ?i32) f32 {
    const n = t.fbm(@as(f32, @floatFromInt(x)) / 80, @as(f32, @floatFromInt(z)) / 80, 2, 6001);
    const s = std.math.clamp((n - 0.5) / 0.2, 0, 1);
    return 0.04 + Terrain.smooth(s) * 0.2;
}

fn treeKind(_: Terrain, _: biome.Column, _: u64) Terrain.Tree.Kind {
    return .acacia;
}

const tall_grass_chance = 0.2;
const dead_bush_chance = 0.015;

fn plant(t: Terrain, x: i32, z: i32) ?BlockId {
    const h = t.hash(x, z, 6002);
    const roll = @as(f32, @floatFromInt(h >> 40)) / @as(f32, 1 << 24);
    if (roll < dead_bush_chance) return .dead_bush;
    if (roll < dead_bush_chance + tall_grass_chance) return .tall_grass;
    return null;
}
