//! Tropical coast, after Maragogi in Brazil: broad white beaches backed by coconut
//! palm groves, shallow lagoons over sand ("piscinas naturais") with sandbars and
//! islets, and lush grass with stands of bamboo inland. Hot, humid and by the sea.

const std = @import("std");
const Terrain = @import("../Terrain.zig");
const biome = @import("../biome.zig");
const BlockId = @import("../block.zig").BlockId;
const plains = @import("plains.zig");

/// Salts: 2000..2007.
pub const def: biome.Biome = .{
    .name = "tropical coast",
    .salts = &.{ 2000, 2001, 2002, 2003, 2004, 2006, 2007 },
    .dither_salt = 2005,
    .climate = .{
        .temperature = .atLeast(0.56),
        .humidity = .atLeast(0.5),
        .continentalness = .atMost(0.4),
    },
    .height = height,
    .top = top,
    .subsurface = subsurface,
    .tree_cover = treeCover,
    .tree_kind = treeKind,
    .tree_ground = &.{ .grass, .sand },
    .plant = plant,
    .lod_canopy = .palm_fronds,
};

const sea: f32 = Terrain.sea_level;

/// The lowlands' heights pressed flat around the sea level (pairs of from, to; between
/// them it's linear, outside them unchanged): the ground a little above the sea becomes
/// a broad beach and the sea floor a little below it a shallow lagoon.
const shelf = [_][2]f32{
    .{ sea - 24, sea - 24 },
    .{ sea - 12, sea - 3.5 },
    .{ sea, sea + 0.3 },
    .{ sea + 10, sea + 3.6 },
    .{ sea + 22, sea + 22 },
};

/// Sandbars and islets rise out of the lagoons where their noise is above this.
const bar_threshold = 0.6;
const bar_ramp = 0.1;
const bar_scale = 36;
/// Pools: the low beach dips under the sea where their noise is above this.
const pool_threshold = 0.58;
const pool_ramp = 0.08;
const pool_scale = 70;
const pool_floor = sea - 2.5;

fn height(t: Terrain, x: f32, z: f32) f32 {
    var h = flatten(plains.lowland(t, x, z));
    // pools in the low beach, fading out up its slope
    const low_beach = std.math.clamp((sea + 4 - h) / 3, 0, 1);
    if (low_beach > 0 and h > pool_floor) {
        const pools = t.fbm(x / pool_scale, z / pool_scale, 2, 2006);
        const dip = Terrain.smooth(std.math.clamp((pools - pool_threshold) / pool_ramp, 0, 1));
        h = std.math.lerp(h, pool_floor, dip * low_beach);
    }
    // sandbars and islets, only on the shallow shelf
    const on_shelf = std.math.clamp((h - (sea - 6)) / 2, 0, 1);
    if (on_shelf > 0 and h < sea + 1) {
        const bars = t.fbm(x / bar_scale, z / bar_scale, 2, 2000);
        const rise = Terrain.smooth(std.math.clamp((bars - bar_threshold) / bar_ramp, 0, 1));
        h = std.math.lerp(h, sea + 0.6, rise * on_shelf);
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

/// Beaches run up to this many blocks above the sea, plus up to `beach_jitter` more.
const beach_height = 3;
const beach_jitter = 3;

/// Sand on the broad beach, lush grass behind it.
fn top(t: Terrain, col: biome.Column) BlockId {
    const fx: f32 = @floatFromInt(col.x);
    const fz: f32 = @floatFromInt(col.z);
    const n = t.fbm(fx / 16, fz / 16, 2, 2001);
    const beach_top = Terrain.sea_level + beach_height + @as(i32, @intFromFloat(n * beach_jitter));
    return if (col.surface <= beach_top) .sand else .grass;
}

/// Beaches are deep sand.
fn subsurface(surface_block: BlockId, depth: i32) ?BlockId {
    return if (surface_block == .sand and depth < 6) .sand else null;
}

/// Palm groves along the beach and just behind it, a few palms further inland.
fn treeCover(t: Terrain, x: i32, z: i32, surface: ?i32) f32 {
    const fx: f32 = @floatFromInt(x);
    const fz: f32 = @floatFromInt(z);
    const grove_noise = t.fbm(fx / 50, fz / 50, 2, 2002);
    const grove = Terrain.smooth(std.math.clamp((grove_noise - 0.4) / 0.2, 0, 1));
    const s = surface orelse return 0.75;
    if (s <= palm_top) return 0.1 + 0.65 * grove;
    return if (inStand(t, x, z)) 0.7 else 0.03 + 0.15 * grove;
}

/// The palm groves end this high; above it bamboo grows too.
const palm_top = Terrain.sea_level + beach_height + beach_jitter + 3;

/// Bamboo grows in stands, where their noise is above this.
const stand_threshold = 0.56;
const stand_scale = 45;

fn inStand(t: Terrain, x: i32, z: i32) bool {
    const fx: f32 = @floatFromInt(x);
    const fz: f32 = @floatFromInt(z);
    return t.fbm(fx / stand_scale, fz / stand_scale, 2, 2007) > stand_threshold;
}

/// Bamboo in its stands, where the ground is even enough for a clump of it.
fn treeKind(t: Terrain, col: biome.Column, _: u64) Terrain.Tree.Kind {
    const stand = col.surface > palm_top and col.slope <= 1 and inStand(t, col.x, col.z);
    return if (stand) .bamboo else .palm;
}

/// Tall grass on about one grass column in four, and a few flowers.
const tall_grass_chance = 0.25;
const flower_chance = 0.008;
const flowers = [_]BlockId{ .poppy, .buttercup };

fn plant(t: Terrain, x: i32, z: i32) ?BlockId {
    const h = t.hash(x, z, 2003);
    const roll = @as(f32, @floatFromInt(h >> 40)) / @as(f32, 1 << 24);
    if (roll < flower_chance) return flowers[t.hash(x, z, 2004) % flowers.len];
    if (roll < flower_chance + tall_grass_chance) return .tall_grass;
    return null;
}
