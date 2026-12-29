//! Taiga: the cold north. Snowy ground under dark spruce forests with clearings, ferns,
//! gravel shores and lakes frozen over.

const std = @import("std");
const Terrain = @import("../Terrain.zig");
const biome = @import("../biome.zig");
const BlockId = @import("../block.zig").BlockId;
const plains = @import("plains.zig");

/// Salts: 4000 forests, 4001 plants, 4002 border dither, 4003 rolling hills.
pub const def: biome.Biome = .{
    .name = "taiga",
    .salts = &.{ 4000, 4001, 4003 },
    .dither_salt = 4002,
    .climate = .{ .temperature = .atMost(0.35) },
    .height = height,
    .top = top,
    .subsurface = subsurface,
    .tree_cover = treeCover,
    .tree_kind = treeKind,
    .tree_ground = &.{.snowy_grass},
    .plant = plant,
    .plant_ground = &.{.snowy_grass},
    .lod_canopy = .leaves,
    .shore = .gravel,
    .water_top = .ice,
};

/// The lowlands, with low rounded hills on top, worn down by old glaciers.
fn height(t: Terrain, x: f32, z: f32) f32 {
    const hills = t.fbm(x / 120, z / 120, 2, 4003);
    return plains.lowland(t, x, z) + hills * hills * 14;
}

fn top(_: Terrain, _: biome.Column) BlockId {
    return .snowy_grass;
}

fn subsurface(surface_block: BlockId, depth: i32) ?BlockId {
    return if (surface_block == .snowy_grass and depth < 4) .dirt else null;
}

/// Dense spruce forests with open clearings between them.
fn treeCover(t: Terrain, x: i32, z: i32, _: ?i32) f32 {
    const n = t.fbm(@as(f32, @floatFromInt(x)) / 90, @as(f32, @floatFromInt(z)) / 90, 2, 4000);
    const s = std.math.clamp((n - 0.4) / 0.2, 0, 1);
    return @max(Terrain.smooth(s) * 0.85, 0.05);
}

fn treeKind(_: Terrain, _: biome.Column, _: u64) Terrain.Tree.Kind {
    return .spruce;
}

const fern_chance = 0.06;

fn plant(t: Terrain, x: i32, z: i32) ?BlockId {
    const h = t.hash(x, z, 4001);
    const roll = @as(f32, @floatFromInt(h >> 40)) / @as(f32, 1 << 24);
    return if (roll < fern_chance) .fern else null;
}
