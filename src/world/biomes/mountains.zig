//! Mountains: Rockies-style ranges rising out of the base biomes, with long parallel
//! ridges, bands of cliffs, a treeline, scree and snow.

const std = @import("std");
const Terrain = @import("../Terrain.zig");
const biome = @import("../biome.zig");
const BlockId = @import("../block.zig").BlockId;

/// Salts: 50 ranges, 52 foothills, 53 and 54 warp, 55..60 ridge octaves (60 also for
/// how tall a range stands), 70 and 71 snow and scree.
pub const def: biome.Relief = .{
    .name = "mountains",
    .salts = &.{ 50, 52, 53, 54, 55, 56, 57, 58, 59, 60, 70, 71 },
    .weight = weight,
    .height = height,
    .top = top,
    .tree_thinning = treeThinning,
};

/// Ground above this (give or take `alpine_jitter`) is under snow, except on cliffs.
pub const snow_line = 182;
/// Above this (give or take `alpine_jitter`) the ground is bare rock and scree.
pub const treeline = 150;
pub const alpine_jitter = 8;
/// Surface heights stay below this, flattening out above `peak_knee`.
pub const max_height = 245;
const peak_knee = 215;

/// Mountain ranges cover the land where the range noise is above `range_threshold`,
/// rising to full height over `range_ramp` of the noise.
const range_scale = 1500;
const range_threshold = 0.55;
const range_ramp = 0.1;
const foothill_scale = 90;
const foothill_height = 34;
/// Ridges run along this direction (radians from +x), about NW–SE like the Rockies,
/// and are `ridge_stretch` times as long as they are apart.
const ridge_angle = 0.6;
const ridge_stretch = 2.2;
const ridge_scale = 240;
/// Valley floors and the height the ridges rise above them.
const valley_floor = 46;
const ridge_height = 230;
/// Rock bands: the slopes of each `strata` blocks of height steepen into a cliff.
const strata = 14;
const strata_strength = 0.7;

/// How much of a mountain range (x, z) is in: 0 in the lowlands, 1 well inside one.
pub fn weight(t: Terrain, x: f32, z: f32) f32 {
    const n = t.fbm(x / range_scale, z / range_scale, 3, 50);
    return std.math.clamp((n - range_threshold) / range_ramp, 0, 1);
}

fn height(t: Terrain, x: f32, z: f32, below: f32, w: f32) f32 {
    // rolling foothills where the lowlands rise into the range
    const hills = t.fbm(x / foothill_scale, z / foothill_scale, 3, 52);
    const foothills = 4 * w * (1 - w) * hills * foothill_height;
    const h = std.math.lerp(below, ridges(t, x, z), Terrain.smooth(w)) + foothills;
    // the highest peaks round off below `max_height` instead of being cut flat
    const room = max_height - peak_knee;
    return if (h <= peak_knee) h else peak_knee + room * (1 - @exp((peak_knee - h) / room));
}

/// Height of the mountain ranges at (x, z): long parallel ridges with sharp crests and
/// broad valleys, from ridged gradient noise in rotated, stretched coordinates, with
/// bands of cliffs up their sides.
fn ridges(t: Terrain, x: f32, z: f32) f32 {
    // a slow warp, so the ranges bend instead of running dead straight
    const wx = x + (t.fbm(x / 300, z / 300, 2, 53) - 0.5) * 160;
    const wz = z + (t.fbm(x / 300, z / 300, 2, 54) - 0.5) * 160;
    const c = @cos(ridge_angle);
    const s = @sin(ridge_angle);
    const along = (wx * c + wz * s) / (ridge_scale * ridge_stretch);
    const across = (wz * c - wx * s) / ridge_scale;
    var sum: f32 = 0;
    var total: f32 = 0;
    var amplitude: f32 = 1;
    var frequency: f32 = 1;
    // each octave shows mostly where the ones before it are high: rough peaks, smooth valleys
    var octave_weight: f32 = 1;
    for (0..6) |octave| {
        const n = t.gradientNoise(
            along * frequency,
            0.37,
            across * frequency,
            55 + octave,
        );
        var r = 1 - @abs(n);
        r *= r;
        sum += r * octave_weight * amplitude;
        total += amplitude;
        octave_weight = std.math.clamp(r * 1.5, 0, 1);
        amplitude *= 0.55;
        frequency *= 2.1;
    }
    // sharper crests over broad valleys
    const crests = std.math.pow(f32, sum / total, 1.5);
    // some ranges stand taller than others
    const range = 0.75 + 0.35 * t.fbm(x / 900, z / 900, 2, 60);
    const h = crests * ridge_height * range;
    // steepen the middle of each band of height into a cliff, leaving ledges between
    const band = h / strata;
    const f = band - @floor(band);
    const terraced = (@floor(band) + Terrain.smooth(Terrain.smooth(f))) * strata;
    return valley_floor + std.math.lerp(h, terraced, strata_strength);
}

/// Scree (gravel) covers the bare ground above the treeline where its noise is above this.
const scree_threshold = 0.58;
const scree_scale = 20;

/// Snow up high, rock and scree above the treeline; below it, the base biome's ground.
fn top(t: Terrain, col: biome.Column) ?BlockId {
    if (col.surface < treeline - alpine_jitter) return null;
    const fx: f32 = @floatFromInt(col.x);
    const fz: f32 = @floatFromInt(col.z);
    // ragged edges: snowfields and the treeline reach up and down the slopes in tongues
    const ragged = t.fbm(fx / 24, fz / 24, 2, 70);
    const jitter: i32 = @intFromFloat((ragged - 0.5) * 2 * alpine_jitter);
    if (col.surface >= snow_line + jitter) return .snow;
    if (col.surface < treeline + jitter) return null;
    const scree = t.fbm(fx / scree_scale, fz / scree_scale, 2, 71);
    return if (scree > scree_threshold) .gravel else .stone;
}

/// Forests thin out over this many blocks below the treeline.
pub const treeline_thinning = 30;

/// Trees thin out on the way up to the treeline.
fn treeThinning(surface: i32) f32 {
    const below_treeline: f32 = @floatFromInt(treeline - surface);
    return std.math.clamp(below_treeline / treeline_thinning, 0.15, 1);
}
