//! Plains: rolling temperate lowlands with oak forests, spruces on higher ground, tall
//! grass and patches of flowers. The fallback base biome, wherever no other fits.

const std = @import("std");
const Terrain = @import("../Terrain.zig");
const biome = @import("../biome.zig");
const BlockId = @import("../block.zig").BlockId;

/// Salts: 0..2 lowland shape and forests, 1000..1002 plants, 1003 border dither.
pub const def: biome.Biome = .{
    .name = "plains",
    .salts = &.{ 0, 1, 2, 1000, 1001, 1002 },
    .dither_salt = 1003,
    .height = lowland,
    .top = top,
    .tree_cover = treeCover,
    .tree_kind = treeKind,
    .plant = plant,
    .lod_canopy = .leaves,
};

const continent_scale = 420;
const continent_salt = 0;

/// The lowlands' low-frequency "continent" shape, which decides where the hills are;
/// also the climate's continentalness.
pub fn continentalness(t: Terrain, x: f32, z: f32) f32 {
    return t.fbm(x / continent_scale, z / continent_scale, 3, continent_salt);
}

/// Height of the lowlands: hills where the continent noise is high, sea where it's low.
pub fn lowland(t: Terrain, x: f32, z: f32) f32 {
    const continent = continentalness(t, x, z);
    const detail = t.fbm(x / 64, z / 64, 4, 1);
    return 8 + continent * continent * 96 + detail * 24;
}

fn top(_: Terrain, _: biome.Column) BlockId {
    return .grass;
}

/// Dense forests where the low-frequency forest noise is high, a scattering of trees
/// elsewhere.
fn treeCover(t: Terrain, x: i32, z: i32, _: ?i32) f32 {
    const n = t.fbm(@as(f32, @floatFromInt(x)) / 180, @as(f32, @floatFromInt(z)) / 180, 2, 2);
    const s = std.math.clamp((n - 0.45) / 0.2, 0, 1);
    return @max(Terrain.smooth(s) * 0.8, 0.04);
}

/// Grass above this tends to grow spruces instead of oaks.
const spruce_line = 54;

fn treeKind(_: Terrain, col: biome.Column, h: u64) Terrain.Tree.Kind {
    // a ragged band where the two kinds mix
    const spruce = col.surface + @as(i32, @intCast((h >> 32) % 12)) > spruce_line;
    return if (spruce) .spruce else .oak;
}

/// Grass tufts on about one grass column in eight.
const tall_grass_chance = 0.12;
/// Flowers: a few here and there, many more in a patch.
const flower_chance = 0.01;
const patch_flower_chance = 0.09;
/// Flower patches are where the patch noise is above this.
const patch_threshold = 0.62;
const patch_scale = 28;
/// Each patch's color changes over this many blocks, so a patch is mostly one kind.
const flower_color_scale = 48;
const flowers = [_]BlockId{ .buttercup, .poppy, .bluebell };

fn plant(t: Terrain, x: i32, z: i32) ?BlockId {
    const h = t.hash(x, z, 1000);
    const roll = @as(f32, @floatFromInt(h >> 40)) / @as(f32, 1 << 24);
    const fx: f32 = @floatFromInt(x);
    const fz: f32 = @floatFromInt(z);
    const in_patch = t.fbm(fx / patch_scale, fz / patch_scale, 2, 1001) > patch_threshold;
    const flower: f32 = if (in_patch) patch_flower_chance else flower_chance;
    if (roll < flower) {
        const tint = t.valueNoise(fx / flower_color_scale, fz / flower_color_scale, 1002);
        // a few of another kind mixed in
        const shift: usize = if ((h >> 8) & 7 == 0) 1 else 0;
        const kind = @min(@as(usize, @intFromFloat(tint * flowers.len)), flowers.len - 1);
        return flowers[(kind + shift) % flowers.len];
    }
    if (roll < flower + tall_grass_chance) return .tall_grass;
    return null;
}
