//! The "classic" texture pack's painter: the original 16×16 procedural tiles
//! (written to `assets/textures/packs/classic/blocks.png` by tools/gen_textures.zig).
//! The ink packs (ink.zig) reuse its noise, masks and PNG encoder.
//!
//! Tiles are 16×16, laid out left to right in `Tile` order (src/world/block.zig), 16 per
//! row. Every tile wraps seamlessly (noise lattices and cell points repeat at the tile
//! size). Base colors come from `BlockId.color`, so textured blocks keep the current palette.

const std = @import("std");
const block = @import("block");
const BlockId = block.BlockId;

pub const tile_size = 16;
pub const tiles_per_row = 16;

const Tile = block.Tile;

pub const Rgba = [4]u8;

pub fn tileSeed(tile: Tile) u32 {
    return @as(u32, @backingInt(tile)) *% 0x9e3779b9;
}

pub fn texel(tile: Tile, x: i32, y: i32) Rgba {
    const seed = tileSeed(tile);
    return switch (tile) {
        .grass_top => grassTop(x, y, seed),
        .grass_side => if (y < fringe(x, seed, 2, 3)) grassTop(x, y, seed) else dirt(x, y, seed),
        .dirt => dirt(x, y, seed),
        .stone => stone(x, y, seed),
        .sand => blk: {
            const grain = hash(seed, x, y);
            const f = 0.93 + 0.1 * fbm(seed, x, y, 4) + @as(f32, if (grain > 0.94) -0.18 else 0);
            break :blk shade(BlockId.sand.color(), f);
        },
        .gravel => gravel(x, y, seed),
        .snow => snow(x, y, seed),
        .snow_side => if (y < fringe(x, seed, 3, 3)) snow(x, y, seed) else dirt(x, y, seed),
        .log_side => blk: {
            // vertical bark ridges: per-column shade, broken up along y
            const ridge = valueNoise(seed, x, y, 8, 2);
            const groove = hash(seed, x, @divFloor(y, 5)) > 0.7;
            const f = 0.75 + 0.4 * ridge + @as(f32, if (groove) -0.2 else 0);
            break :blk shade(BlockId.log.color(), f);
        },
        .log_top => logTop(x, y, seed),
        .palm_log_side => blk: {
            // rings of old frond scars around a smooth trunk, each one a little uneven
            const ring_y = @mod(y + @as(i32, @intFromFloat(hash(seed, x, 0) * 2)), 4);
            const f = 0.85 + 0.15 * fbm(seed, x, y, 4) + @as(f32, if (ring_y == 0) -0.25 else 0);
            break :blk shade(BlockId.palm_log.color(), f);
        },
        .palm_log_top => blk: {
            const dx = @as(f32, @floatFromInt(x)) - 7.5;
            const dy = @as(f32, @floatFromInt(y)) - 7.5;
            const d = @sqrt(dx * dx + dy * dy) + 0.6 * (fbm(seed, x, y, 4) - 0.5);
            // fibrous bark around a pale, speckled core
            if (d > 6.2) break :blk shade(BlockId.palm_log.color(), 0.7 + 0.2 * hash(seed, x, y));
            break :blk shade(BlockId.palm_log.color(), 1.15 + 0.1 * hash(seed +% 3, x, y));
        },
        .palm_fronds => blk: {
            // leaflets slanting off the midribs, darker in the grooves between them,
            // with a few gaps for cutout rendering
            const wobble: i32 = @intFromFloat(hash(seed +% 2, @divFloor(x, 3), 0) * 2);
            const groove = @mod(x + y + wobble, 4) == 3;
            if (hash(seed, x, y) < if (groove) @as(f32, 0.45) else 0.06) break :blk .{ 0, 0, 0, 0 };
            const rib = x == 7 or x == 8;
            const f = 0.85 + 0.3 * fbm(seed, x, y, 4) +
                @as(f32, if (rib) 0.25 else if (groove) -0.25 else 0);
            break :blk shade(BlockId.palm_fronds.color(), f);
        },
        .bamboo_side => blk: {
            // one stalk, 6 texels wide, lit from the left, with a joint in each block; the
            // block shows only its middle (`stalk_width`), so beside it the edge goes on
            const across = std.math.clamp(x, 5, 10) - 5;
            const node = @mod(y + 5, tile_size);
            const f = 0.92 + 0.12 * fbm(seed, across, y, 4) +
                @as(f32, switch (across) {
                    0 => 0.06,
                    1, 2 => 0.14,
                    3 => 0,
                    4 => -0.1,
                    else => -0.22,
                }) + @as(f32, if (node == 0) -0.35 else if (node == 1) 0.22 else 0);
            break :blk shade(BlockId.bamboo.color(), f);
        },
        .bamboo_top => blk: {
            // the hollow end of the stalk
            const dx = @abs(2 * std.math.clamp(x, 5, 10) - 15);
            const dy = @abs(2 * std.math.clamp(y, 5, 10) - 15);
            const d = @max(dx, dy);
            break :blk shade(BlockId.bamboo.color(), if (d <= 1) 0.4 else if (d <= 3) 1.25 else 0.95);
        },
        .scaffold_side => blk: {
            // poles at the edges, tied to two rails, with a brace across
            const pole = x < 2 or x >= tile_size - 2;
            const rail = y < 2 or y >= tile_size - 2;
            const brace = @abs(x - (tile_size - 1 - y)) <= 1;
            if (!pole and !rail and !brace) break :blk .{ 0, 0, 0, 0 };
            const tie = pole and rail;
            const f = 0.9 + 0.15 * fbm(seed, x, y, 4) +
                @as(f32, if (tie) -0.35 else if (brace and !pole and !rail) -0.12 else 0);
            break :blk shade(BlockId.scaffold.color(), f);
        },
        .scaffold_top => blk: {
            // slats of split bamboo to stand on
            const across = @mod(y, 4);
            const edge = x < 2 or x >= tile_size - 2;
            if (across == 3 and !edge) break :blk .{ 0, 0, 0, 0 };
            const f = 0.95 + 0.12 * fbm(seed, x, y, 4) +
                @as(f32, if (edge) -0.2 else if (across == 0) 0.1 else 0);
            break :blk shade(BlockId.scaffold.color(), f);
        },
        .leaves => blk: {
            // holes for cutout rendering
            if (hash(seed, x, y) < 0.16) break :blk .{ 0, 0, 0, 0 };
            const f = 0.7 + 0.5 * fbm(
                seed,
                x,
                y,
                4,
            ) + @as(f32, if (hash(
                seed +% 1,
                x,
                y,
            ) > 0.9) 0.2 else 0);
            break :blk shade(BlockId.leaves.color(), f);
        },
        .clay => blk: {
            const band = 0.04 * @sin(@as(f32, @floatFromInt(y)) * std.math.pi / 4.0);
            break :blk shade(BlockId.clay.color(), 0.94 + band + 0.08 * fbm(seed, x, y, 2));
        },
        .cobblestone => cobblestone(x, y, seed),
        .planks => planks(x, y, seed),
        .water => blk: {
            const wave = valueNoise(seed, x, y, 2, 4);
            const f = 0.85 + 0.25 * wave;
            var c = shade(BlockId.water.color(), f);
            c[3] = 170;
            break :blk c;
        },
        .lamp => blk: {
            // a warm glowing pane in a dark frame, brightest in the middle
            const edge = x == 0 or y == 0 or x == tile_size - 1 or y == tile_size - 1;
            if (edge) break :blk shade(BlockId.log.color(), 0.7 + 0.15 * hash(seed, x, y));
            const dx = @as(f32, @floatFromInt(x)) - 7.5;
            const dy = @as(f32, @floatFromInt(y)) - 7.5;
            const glow = 1 - @max(@abs(dx), @abs(dy)) / 8;
            break :blk shade(BlockId.lamp.color(), 0.85 + 0.25 * glow + 0.08 * fbm(seed, x, y, 4));
        },
        .deepstone => deepstoneTexel(x, y, seed),
        .bedrock => blk: {
            // coarse light and dark blotches
            const n = valueNoise(seed, x, y, 4, 4) * 0.7 + 0.3 * hash(seed, x, y);
            const f: f32 = if (n > 0.62) 1.5 else if (n > 0.4) 1.0 else 0.55;
            break :blk shade(BlockId.bedrock.color(), f);
        },
        // on the same rock as the stone and deepstone tiles, so they blend in
        .coal_ore => ore(x, y, seed, stone(x, y, tileSeed(.stone)), .coal_ore, 6),
        .iron_ore => ore(x, y, seed, stone(x, y, tileSeed(.stone)), .iron_ore, 5),
        .gold_ore => ore(x, y, seed, deepstoneTexel(x, y, tileSeed(.deepstone)), .gold_ore, 4),
        .crystal_ore => ore(
            x,
            y,
            seed,
            deepstoneTexel(x, y, tileSeed(.deepstone)),
            .crystal_ore,
            4,
        ),
        .glass => blk: {
            const edge = x == 0 or y == 0 or x == tile_size - 1 or y == tile_size - 1;
            if (edge) break :blk shade(rgb(0xd8, 0xe4, 0xec), 0.9 + 0.1 * hash(seed, x, y));
            // two short diagonal glints
            const d = x - y;
            if ((d == 3 or d == 4) and x > 4 and x < 9) break :blk .{ 0xf4, 0xf8, 0xfc, 200 };
            if (d == -6 and x > 6 and x < 10) break :blk .{ 0xf4, 0xf8, 0xfc, 160 };
            break :blk .{ 0xc8, 0xe0, 0xf0, 36 };
        },
        .crafting_table_top => blk: {
            // a work surface split into a 3×3 grid
            const p = planks(x, y, tileSeed(.planks));
            const line = x == 0 or y == 0 or x == tile_size - 1 or y == tile_size - 1 or x == 5 or x == 10 or y == 5 or y == 10;
            break :blk if (line) scale(p, 0.55) else p;
        },
        .crafting_table_side => blk: {
            const p = planks(x, y, tileSeed(.planks));
            if (y < 2 or x == 0 or x == tile_size - 1) break :blk scale(p, 0.6);
            // a hammer and a saw hanging on the side
            const metal: Rgba = .{ 0x9a, 0x9a, 0xa0, 0xff };
            const handle = scale(shade(BlockId.log.color(), 1), 0.9);
            if (x == 4 and y >= 4 and y <= 11) break :blk handle;
            if (y >= 3 and y <= 4 and x >= 2 and x <= 6) break :blk metal;
            if (x >= 9 and x <= 12 and y >= 4 and y <= 10 and x - 9 <= @divFloor(y - 4, 2) + 1) break :blk scale(
                metal,
                if (@mod(y, 2) == 0) 1.0 else 0.8,
            );
            if (x >= 9 and x <= 10 and y >= 3 and y <= 4) break :blk handle;
            break :blk p;
        },
        .furnace_top => blk: {
            // smooth cut stone with a darker rim
            const s = stone(x, y, tileSeed(.stone));
            const edge = x == 0 or y == 0 or x == tile_size - 1 or y == tile_size - 1;
            break :blk if (edge) scale(s, 0.7) else s;
        },
        .furnace_front => blk: {
            const c = cobblestone(x, y, tileSeed(.cobblestone));
            // a dark opening with embers along its floor
            if (x >= 4 and x <= 11 and y >= 7 and y <= 12) {
                if (x == 4 or x == 11 or y == 7) break :blk scale(c, 0.45);
                if (y >= 11 and hash(
                    seed,
                    x,
                    y,
                ) > 0.4) break :blk shade(
                    rgb(0xe8, 0x70, 0x20),
                    0.8 + 0.4 * hash(seed +% 1, x, y),
                );
                break :blk .{ 0x1c, 0x1a, 0x1a, 0xff };
            }
            // a lintel over it
            if (y >= 3 and y <= 4 and x >= 3 and x <= 12) break :blk scale(c, 0.75);
            break :blk c;
        },
        .chest_top => blk: {
            const p = planks(x, y, tileSeed(.planks));
            const edge = x == 0 or y == 0 or x == tile_size - 1 or y == tile_size - 1;
            break :blk if (edge) scale(p, 0.6) else scale(p, 1.05);
        },
        .chest_side => blk: {
            const p = planks(x, y, tileSeed(.planks));
            const edge = x == 0 or y == 0 or x == tile_size - 1 or y == tile_size - 1;
            if (edge) break :blk scale(p, 0.6);
            // the lid's seam, and a metal latch across it
            if (y == 5) break :blk scale(p, 0.45);
            const metal: Rgba = .{ 0xb4, 0xb4, 0xba, 0xff };
            if (x >= 7 and x <= 8 and y >= 4 and y <= 7) break :blk if (y == 7) scale(
                metal,
                0.7,
            ) else metal;
            break :blk p;
        },
        .hearth_side => blk: {
            // a fire behind an arch of cobblestone
            const c = cobblestone(x, y, tileSeed(.cobblestone));
            const from_middle = @abs(2 * x - 15);
            const arch: i32 = if (from_middle > 7) 6 else 5;
            if (from_middle > 9 or y < arch or y > 13) break :blk c;
            if (from_middle == 9 or y == arch) break :blk scale(c, 0.45);
            break :blk flame(x, y, 13, seed);
        },
        .hearth_top => blk: {
            // embers in a ring of stones
            const from_edge = @min(@min(x, tile_size - 1 - x), @min(y, tile_size - 1 - y));
            const c = cobblestone(x, y, tileSeed(.cobblestone));
            if (from_edge < 3) break :blk c;
            if (from_edge == 3) break :blk scale(c, 0.45);
            if (hash(seed, x, y) > 0.55) break :blk shade(ember, 0.8 + 0.45 * hash(seed +% 1, x, y));
            break :blk .{ 0x30, 0x22, 0x1e, 0xff };
        },
        .bed_side => blk: {
            // a blanket hanging over a wooden frame
            const p = planks(x, y, tileSeed(.planks));
            if (y >= 9 + fringe(x, seed, 0, 1)) break :blk scale(p, if (y == 15) 0.6 else 0.9);
            const fold: f32 = if (@mod(x, 5) == 0) 0.82 else 1;
            break :blk shade(blanket, fold * (0.94 + 0.12 * hash(seed, x, y)));
        },
        .bed_top => blk: {
            // the blanket, turned down below the pillow
            const cloth = 0.95 + 0.1 * hash(seed, x, y);
            if (y < 5) {
                const pillow = x >= 2 and x <= 13 and y >= 1;
                break :blk shade(linen, cloth * @as(f32, if (pillow) 1 else 0.78));
            }
            if (y < 7) break :blk shade(linen, cloth * 0.9);
            const quilt: f32 = if (@mod(x, 5) == 0 or @mod(y - 7, 5) == 0) 0.84 else 1;
            break :blk shade(blanket, quilt * cloth);
        },
        .sandstone_side => blk: {
            // layers laid down by the wind, each its own shade, with a thin dark seam
            // between them that wanders a little
            const wave: i32 = @intFromFloat(valueNoise(seed +% 4, x, 0, 4, 1) * 2);
            const ly = y + wave;
            const layer = @divFloor(ly, 4);
            if (@mod(ly, 4) == 3) break :blk shade(BlockId.sandstone.color(), 0.72);
            const f = 0.88 + 0.16 * hash(seed, layer, 0) + 0.08 * fbm(seed, x, y, 4);
            break :blk shade(BlockId.sandstone.color(), f);
        },
        .sandstone_top => blk: {
            // a smooth worn face, with a few darker grains
            const grain = hash(seed, x, y);
            const f = 0.95 + 0.1 * fbm(seed, x, y, 2) + @as(f32, if (grain > 0.95) -0.14 else 0);
            break :blk shade(BlockId.sandstone.color(), f);
        },
        .cactus_side => blk: {
            // ribs down the stem with a groove between them, and pale spines along the grooves
            const groove = @mod(x, 4) == 0;
            if (@mod(x, 4) == 1 and hash(seed, x, @divFloor(y, 2)) > 0.8 and @mod(y, 2) == 0) {
                break :blk shade(rgb(0xe8, 0xe0, 0xa8), 1);
            }
            const f = 0.9 + 0.1 * fbm(seed, x, y, 4) +
                @as(f32, if (groove) -0.3 else if (@mod(x, 4) == 2) 0.12 else 0);
            break :blk shade(BlockId.cactus.color(), f);
        },
        .cactus_top => blk: {
            // the ribs meeting at the middle, darker towards the edge
            const dx = @as(f32, @floatFromInt(x)) - 7.5;
            const dy = @as(f32, @floatFromInt(y)) - 7.5;
            const d = @max(@abs(dx), @abs(dy));
            const angle = std.math.atan2(dy, dx);
            const rib = @cos(angle * 8) > 0.6 and d > 2;
            const f = 1.1 - 0.04 * d + @as(f32, if (rib) -0.18 else 0) + 0.06 * hash(seed, x, y);
            break :blk shade(BlockId.cactus.color(), f);
        },
        .ice => blk: {
            // big plates of clear ice with white cracks between them, frost at the cracks
            const cell = cells(seed, x, y, 3);
            if (cell.edge < 0.7) break :blk .{ 0xec, 0xf4, 0xfc, 230 };
            const frost = std.math.clamp(1.6 - cell.edge / 2, 0, 1);
            var c = shade(BlockId.ice.color(), 0.95 + 0.1 * hash(seed, cell.id, 0) + 0.15 * frost);
            c[3] = @intFromFloat(160 + 50 * frost);
            break :blk c;
        },
        .mud => blk: {
            // dark, wet and smeared, with a few shining wet spots and drier lumps
            const n = fbm(seed, x, y, 4);
            const wet = hash(seed +% 2, x, y) > 0.96 and n < 0.45;
            const lump = n > 0.68;
            const f = 0.85 + 0.3 * n + @as(f32, if (wet) 0.45 else if (lump) 0.1 else 0);
            break :blk shade(BlockId.mud.color(), f);
        },
        .willow_leaves => blk: {
            // long hanging strands: holes in vertical runs between them
            const strand = hash(seed, x, @divFloor(y, 8)) > 0.4;
            if (!strand and hash(seed +% 1, x, y) < 0.7) break :blk .{ 0, 0, 0, 0 };
            if (hash(seed +% 3, x, y) < 0.08) break :blk .{ 0, 0, 0, 0 };
            const f = 0.75 + 0.4 * valueNoise(seed, x, y, 8, 2) +
                @as(f32, if (!strand) -0.15 else 0);
            break :blk shade(BlockId.willow_leaves.color(), f);
        },
        .dry_grass_top => dryGrassTop(x, y, seed),
        .dry_grass_side => if (y < fringe(x, seed, 2, 3))
            dryGrassTop(x, y, tileSeed(.dry_grass_top))
        else
            dirt(x, y, seed),
        .acacia_log_side => blk: {
            // grey bark in rough plates, split by dark fissures
            const plate = cells(seed, x, y, 4);
            if (plate.edge < 0.9) break :blk shade(BlockId.acacia_log.color(), 0.6);
            const f = 0.85 + 0.25 * hash(seed, plate.id, 0) + 0.1 * valueNoise(seed, x, y, 8, 2);
            break :blk shade(BlockId.acacia_log.color(), f);
        },
        .acacia_log_top => blk: {
            // grey bark around orange wood with rings
            const dx = @as(f32, @floatFromInt(x)) - 7.5;
            const dy = @as(f32, @floatFromInt(y)) - 7.5;
            const d = @max(@abs(dx), @abs(dy)) + 0.6 * (fbm(seed, x, y, 4) - 0.5);
            if (d > 6.6) break :blk shade(BlockId.acacia_log.color(), 0.8 + 0.2 * hash(seed, x, y));
            const ring = @sin(d * 2.2) * 0.5 + 0.5;
            break :blk shade(acacia_wood, 0.82 + 0.2 * ring);
        },
        .acacia_leaves => blk: {
            // small leaflets in tufts, with more gaps than oak leaves
            const tuft = valueNoise(seed +% 5, x, y, 4, 4);
            if (hash(seed, x, y) < 0.12 + 0.35 * (1 - tuft)) break :blk .{ 0, 0, 0, 0 };
            const f = 0.75 + 0.45 * fbm(seed, x, y, 4);
            break :blk shade(BlockId.acacia_leaves.color(), f);
        },
        // the icons of items that aren't blocks, from `crystal` on
        .tall_grass, .buttercup, .poppy, .bluebell, .dead_bush, .fern, .reeds, .wheat_seeds, .young_wheat, .ripe_wheat => plantTexel(tile, x, y, seed),
        else => itemTexel(tile, x, y, seed),
        .crack_0, .crack_1, .crack_2, .crack_3, .crack_4, .crack_5, .crack_6, .crack_7, .crack_8, .crack_9 => blk: {
            const stage = @backingInt(tile) - @backingInt(Tile.crack_0);
            const appears = crackMap()[@intCast(y)][@intCast(x)];
            break :blk if (appears <= stage) .{ 0x1a, 0x18, 0x16, 0xd8 } else .{ 0, 0, 0, 0 };
        },
    };
}

const ember = rgb(0xe8, 0x70, 0x20);
const blanket = rgb(0xb0, 0x44, 0x3c);
const linen = rgb(0xe6, 0xde, 0xcc);

/// A fire that stands on row `floor`: tongues of different heights, yellow at the bottom.
fn flame(x: i32, y: i32, floor: i32, seed: u32) Rgba {
    const up = floor - y;
    const tongue: i32 = 3 + @as(i32, @intFromFloat(hash(seed, x, 7) * 5));
    if (up > tongue) return .{ 0x24, 0x18, 0x16, 0xff };
    if (up == 0) return .{ 0x4a, 0x2a, 0x1a, 0xff };
    const color = if (up <= @divFloor(tongue, 2)) rgb(0xf8, 0xc4, 0x48) else ember;
    return shade(color, 0.9 + 0.2 * hash(seed, x, y));
}

/// For each pixel, the crack stage it first shows up in (255 = never): a few wandering
/// cracks that grow out from the middle, the later ones starting later. Stages are
/// handed out by pixel count so each one adds about as much crack as the last.
pub fn crackMap() [tile_size][tile_size]u8 {
    // first pass: when (in steps) each pixel is reached
    var map: [tile_size][tile_size]u8 = @splat(@splat(255));
    const seed: u32 = 0x5bd1e995;
    const branches = 7;
    const longest = 14;
    for (0..branches) |b| {
        const bi: i32 = @intCast(b);
        var dir = (@as(f32, @floatFromInt(b)) + 0.5 * hash(
            seed,
            bi,
            0,
        )) * 2 * std.math.pi / branches;
        var px = 7.5 + 1.5 * @cos(dir);
        var py = 7.5 + 1.5 * @sin(dir);
        const len: i32 = 5 + @as(i32, @intFromFloat(hash(seed, bi, 1) * (longest - 5)));
        var step: i32 = 0;
        while (step < len) : (step += 1) {
            if (px < 0 or py < 0 or px >= tile_size or py >= tile_size) break;
            const cell = &map[@intFromFloat(py)][@intFromFloat(px)];
            cell.* = @min(cell.*, @as(u8, @intCast(step + bi)));
            dir += (hash(seed, bi, step + 2) - 0.5) * 1.1;
            px += @cos(dir);
            py += @sin(dir);
        }
    }

    // second pass: stage = share of the crack already drawn before this pixel
    var before: [longest + branches]u32 = @splat(0);
    var total: u32 = 0;
    for (map) |row| for (row) |t| {
        if (t == 255) continue;
        before[t] += 1;
        total += 1;
    };
    var sum: u32 = 0;
    for (&before) |*n| {
        const count = n.*;
        n.* = sum;
        sum += count;
    }
    for (&map) |*row| for (row) |*t| {
        if (t.* == 255) continue;
        t.* = @intCast(before[t.*] * Tile.crack_stages / total);
    };
    return map;
}

pub const Mask = [tile_size]*const [tile_size]u8;

// Item icons: 'H' is the head or body in the item's material, 'S' the wooden handle.
pub const stick_mask: Mask = .{
    "................",
    "............SS..",
    "...........SS...",
    "..........SS....",
    ".........SS.....",
    "........SS......",
    ".......SS.......",
    "......SS........",
    ".....SS.........",
    "....SS..........",
    "...SS...........",
    "..SS............",
    ".SS.............",
    "................",
    "................",
    "................",
};
pub const pickaxe_mask: Mask = .{
    "................",
    "....HHHHHH......",
    "..HHHHHHHHHH....",
    ".HHH.....HHHH...",
    ".HH.......SHHH..",
    ".H.......SS.HHH.",
    "........SS...HH.",
    ".......SS.....HH",
    "......SS.......H",
    ".....SS.........",
    "....SS..........",
    "...SS...........",
    "..SS............",
    ".SS.............",
    "................",
    "................",
};
pub const axe_mask: Mask = .{
    "................",
    ".......HHH......",
    "......HHHHH.....",
    ".....HHHHHHH....",
    "......HHHSHHH...",
    ".......HSSHHH...",
    "........SSHH....",
    ".......SS.......",
    "......SS........",
    ".....SS.........",
    "....SS..........",
    "...SS...........",
    "..SS............",
    ".SS.............",
    "................",
    "................",
};
pub const shovel_mask: Mask = .{
    "................",
    "..........HHH...",
    ".........HHHHH..",
    "........HHHHHHH.",
    "........HHHHHH..",
    ".........HHHH...",
    "........SS......",
    ".......SS.......",
    "......SS........",
    ".....SS.........",
    "....SS..........",
    "...SS...........",
    "..SS............",
    ".SS.............",
    "................",
    "................",
};
pub const sword_mask: Mask = .{
    "................",
    ".............HH.",
    "............HHH.",
    "...........HHH..",
    "..........HHH...",
    ".........HHH....",
    "........HHH.....",
    "...S...HHH......",
    "...SS.HHH.......",
    "....SHHH........",
    ".....SH.........",
    "....SSSS........",
    "...SS..SS.......",
    "..SS............",
    ".SS.............",
    "................",
};
pub const helmet_mask: Mask = .{
    "................",
    "................",
    "................",
    "....HHHHHHHH....",
    "...HHHHHHHHHH...",
    "..HHHHHHHHHHHH..",
    "..HHHHHHHHHHHH..",
    "..HHH......HHH..",
    "..HHH......HHH..",
    "..HHH......HHH..",
    "..HH........HH..",
    "................",
    "................",
    "................",
    "................",
    "................",
};
pub const chestplate_mask: Mask = .{
    "................",
    "..HHHH....HHHH..",
    ".HHHHHH..HHHHHH.",
    ".HHHHHHHHHHHHHH.",
    ".HHHHHHHHHHHHHH.",
    "..HHHHHHHHHHHH..",
    "....HHHHHHHH....",
    "....HHHHHHHH....",
    "....HHHHHHHH....",
    "....HHHHHHHH....",
    "....HHHHHHHH....",
    "....HHHHHHHH....",
    "....HHHHHHHH....",
    "................",
    "................",
    "................",
};
pub const leggings_mask: Mask = .{
    "................",
    "................",
    "....HHHHHHHH....",
    "....HHHHHHHH....",
    "....HHHHHHHH....",
    "....HHH..HHH....",
    "....HHH..HHH....",
    "....HHH..HHH....",
    "....HHH..HHH....",
    "....HHH..HHH....",
    "....HHH..HHH....",
    "....HHH..HHH....",
    "....HHH..HHH....",
    "................",
    "................",
    "................",
};
pub const boots_mask: Mask = .{
    "................",
    "................",
    "................",
    "................",
    "................",
    "...HHH....HHH...",
    "...HHH....HHH...",
    "...HHH....HHH...",
    "...HHH....HHH...",
    "..HHHH....HHHH..",
    ".HHHHH....HHHHH.",
    ".HHHHH....HHHHH.",
    "................",
    "................",
    "................",
    "................",
};
pub const ingot_mask: Mask = .{
    "................",
    "................",
    "................",
    "................",
    "................",
    "......HHHHHH....",
    ".....HHHHHHHH...",
    "....HHHHHHHHHH..",
    "...HHHHHHHHHHHH.",
    "..HHHHHHHHHHHHH.",
    "..HHHHHHHHHHHH..",
    "..HHHHHHHHHHH...",
    "................",
    "................",
    "................",
    "................",
};
pub const lump_mask: Mask = .{
    "................",
    "................",
    "................",
    "......HHHH......",
    "....HHHHHHHH....",
    "...HHHHHHHHHH...",
    "...HHHHHHHHHHH..",
    "..HHHHHHHHHHHH..",
    "..HHHHHHHHHHHH..",
    "..HHHHHHHHHHH...",
    "...HHHHHHHHHH...",
    "....HHHHHHHH....",
    "......HHHH......",
    "................",
    "................",
    "................",
};
pub const gem_mask: Mask = .{
    "................",
    "................",
    ".......HH.......",
    "......HHHH......",
    ".....HHHHHH.....",
    "....HHHHHHHH....",
    "...HHHHHHHHHH...",
    "..HHHHHHHHHHHH..",
    "...HHHHHHHHHH...",
    "....HHHHHHHH....",
    ".....HHHHHH.....",
    "......HHHH......",
    ".......HH.......",
    "................",
    "................",
    "................",
};

/// the stem in stick color, the leaf in green ('L')
pub const apple_mask: Mask = .{
    "................",
    "........S.LL....",
    "........SLLL....",
    ".......S.LL.....",
    "....HHHSHHH.....",
    "...HHHHHHHHHH...",
    "..HHHHHHHHHHHH..",
    "..HHHHHHHHHHHH..",
    "..HHHHHHHHHHHH..",
    "..HHHHHHHHHHHH..",
    "..HHHHHHHHHHHH..",
    "...HHHHHHHHHH...",
    "...HHHHHHHHHH...",
    "....HHHH.HHH....",
    "................",
    "................",
};

// Plants, standing on the bottom row: 'G' stem and leaves, 'H' the flower's petals,
// 'C' its middle.
pub const tall_grass_mask: Mask = .{
    "................",
    "................",
    "................",
    "......G.........",
    "......G....G....",
    "..G...G....G....",
    "..G...GG..G.....",
    "..GG..GG..G..G..",
    "...G...G..G..G..",
    "...G.G.G.GG.G...",
    "...GG.GG.G..G...",
    "....G.GG.GGG..G.",
    ".G..GG.GGGG..G..",
    "..G.GGGGGG..GG..",
    "..GGGGGGGGGGG...",
    "...GGGGGGGGG....",
};

pub const buttercup_mask: Mask = .{
    "................",
    "................",
    "................",
    ".......H........",
    ".....HHHHH......",
    "....HHHCHHH.....",
    ".....HHHHH......",
    ".......HG.......",
    "........G.......",
    "........G..GG...",
    "..GG....G.GG....",
    "...GG...GGG.....",
    "....GG..G.......",
    ".....GGGG.......",
    "........G.......",
    "........G.......",
};

pub const poppy_mask: Mask = .{
    "................",
    "................",
    "......HHHH......",
    ".....HHHHHH.....",
    "....HHHCCHHH....",
    "....HHHCCHHH....",
    ".....HHHHHH.....",
    "......HHGH......",
    "........G.......",
    "........G.......",
    ".......GG...GG..",
    "..GG...G...GG...",
    "...GGG.G.GGG....",
    ".....GGGGG......",
    ".......G........",
    ".......G........",
};

pub const bluebell_mask: Mask = .{
    "................",
    "................",
    "......GGGG......",
    ".....G...GG.....",
    "....HG...G.G....",
    "...HHH...G..H...",
    "...HCH...G.HHH..",
    ".........G.HCH..",
    ".........G......",
    ".........G......",
    "..GG.....G..GG..",
    "...GG....G.GG...",
    "....GG...GGG....",
    "......GGGG......",
    ".........G......",
    ".........G......",
};

/// Bare twigs, all 'H' (the bush's color), from a short stump.
pub const dead_bush_mask: Mask = .{
    "................",
    "................",
    "..H.........H...",
    "...H....H..H....",
    "...H...H...H..H.",
    "....H..H..H..H..",
    ".H...H.H..H.H...",
    "..H..H.H.H..H...",
    "...H..HH.H.H....",
    "....H..HHH.H....",
    ".....H.HH.H.....",
    "......HHHH......",
    ".......HH.......",
    ".......HH.......",
    ".......HH.......",
    "......HHHH......",
};

/// Fronds ('H') arching out from the middle, each with leaflets along it.
pub const fern_mask: Mask = .{
    "................",
    "................",
    "................",
    "...H.H......H.H.",
    "..H.H.H....H.H..",
    ".HHH.H.H..H.HHH.",
    "....HH.H..H.HH..",
    ".HH...HH.HH...H.",
    "..HHH..HGH..HH..",
    "....HH.GG.HHH...",
    "..H...HGGH....H.",
    "...HHH.GG.HHHH..",
    ".....HHGGHH.....",
    "...H..GGGG..H...",
    "....HHGGGGHH....",
    "......GGGG......",
};

/// Tall stalks ('G') with brown cattail heads ('H').
pub const reeds_mask: Mask = .{
    "....H...........",
    "...HH.......H...",
    "...HH......HH...",
    "...HH..G...HH...",
    "...HH..G...HH...",
    "...G...G...HG...",
    "...G...G....G...",
    "...G..GG....G.G.",
    "..GG..G.....G.G.",
    "..G...G....GG.G.",
    ".GG..GG...GG..G.",
    ".G...G...GG..GG.",
    ".G..GG..GG...G..",
    "..G.G..GG...GG..",
    "..GGG.GG..GGG...",
    "...GGGGGGGGG....",
};

/// Wheat just up.
pub const wheat_seeds_mask: Mask = .{
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "................",
    "..H.........H...",
    "..H..H...H..H.H.",
    "...H.H...H..HH..",
    "...HH..H.HH.H...",
    ".H..H..H..H.H..H",
    ".HH.H.HH..H.H.HH",
};

/// Wheat half grown: no ears yet.
pub const young_wheat_mask: Mask = .{
    "................",
    "................",
    "................",
    "................",
    "................",
    "..H.......H.....",
    "..H...H...H...H.",
    "..HH..H..HH...H.",
    "...H..HH.H...HH.",
    "H..H...H.H.H.H..",
    "HH.H.H.H.H.H.H..",
    ".H.HH..H.HH..HH.",
    ".H.H...HHH...H..",
    ".HHH.H.H.H.H.H..",
    "..HH.H.H.HHH.H..",
    "..HH.HHH.HH.HH..",
};

/// Ripe wheat: stalks under heavy ears ('H').
pub const ripe_wheat_mask: Mask = .{
    "..H.......H.....",
    ".HH...H...HH..H.",
    ".HHH.HH..HHH.HH.",
    "..HH.HHH..HH.HHH",
    ".HHH.HH..HHH.HH.",
    ".HH..HHH.HH..HHH",
    "..H...HH..H...H.",
    "..H...H...H...H.",
    "..G...G...G...G.",
    "..G.G.G...G.G.G.",
    "..G.G.G.G.G.G.G.",
    "..GG..G.G.GG..G.",
    "..G...GG..G...G.",
    "..G.G.G...G.G.G.",
    "..GGG.G.G.GG.GG.",
    "..GG..GGG.G..G..",
};

/// A sheaf of wheat: ears, stalks and the band around them ('S').
pub const wheat_mask: Mask = .{
    "................",
    "....H...HH......",
    "...HH.H.HH.HH...",
    "...HHHH.HHHHH...",
    "...HHHHHHHHH....",
    "....HHHHHHHH....",
    ".....HHHHHH.....",
    "......HHHH......",
    "......HHH.......",
    ".....SSSSS......",
    "......HHH.......",
    ".....HHHHH......",
    "....HH.HHHH.....",
    "....H..HH.HH....",
    "...HH..H...H....",
    "................",
};

/// A loaf with cuts across it ('S').
pub const bread_mask: Mask = .{
    "................",
    "................",
    "................",
    "................",
    ".........HHHH...",
    ".......HHSHHHH..",
    ".....HHHHSHHHH..",
    "....HHSHHHSHHH..",
    "...HHHSHHHHHH...",
    "..HHHHHSHHHH....",
    "..HSHHHHHH......",
    "..HHSHHHH.......",
    "...HHHH.........",
    "................",
    "................",
    "................",
};

/// The mask of a plant's icon and the color of its flower's center ('C' in the mask).
pub fn plantIcon(tile: Tile) struct { *const Mask, u32 } {
    return switch (tile) {
        .tall_grass => .{ &tall_grass_mask, 0 },
        .buttercup => .{ &buttercup_mask, rgb(0xc8, 0x8c, 0x14) },
        .poppy => .{ &poppy_mask, rgb(0x2c, 0x1c, 0x1c) },
        .bluebell => .{ &bluebell_mask, rgb(0xe8, 0xe8, 0xf4) },
        .dead_bush => .{ &dead_bush_mask, 0 },
        .fern => .{ &fern_mask, 0 },
        .reeds => .{ &reeds_mask, 0 },
        .wheat_seeds => .{ &wheat_seeds_mask, 0 },
        .young_wheat => .{ &young_wheat_mask, 0 },
        .ripe_wheat => .{ &ripe_wheat_mask, 0 },
        else => unreachable,
    };
}

/// The tiles drawn as plants (`plantIcon`), on a clear background.
pub fn isPlant(tile: Tile) bool {
    return switch (tile) {
        .tall_grass, .buttercup, .poppy, .bluebell, .dead_bush, .fern, .reeds, .wheat_seeds, .young_wheat, .ripe_wheat => true,
        else => false,
    };
}

/// A plant on a clear background: its mask, green stems and colored petals, with
/// light speckles. No rim, since stems are a pixel thin.
fn plantTexel(tile: Tile, x: i32, y: i32, seed: u32) Rgba {
    const mask: *const Mask, const center: u32 = plantIcon(tile);
    const c = mask[@intCast(y)][@intCast(x)];
    if (c == '.') return .{ 0, 0, 0, 0 };
    const f: f32 = 0.85 + 0.25 * hash(seed, x, y);
    return switch (c) {
        // darker near the ground
        'G' => shade(
            BlockId.tall_grass.color(),
            f * (1.1 - 0.35 * @as(f32, @floatFromInt(y)) / tile_size),
        ),
        'C' => shade(center, f),
        else => shade(tileColor(tile), f),
    };
}

pub fn tileColor(tile: Tile) u32 {
    return switch (tile) {
        .buttercup => BlockId.buttercup.color(),
        .poppy => BlockId.poppy.color(),
        .bluebell => BlockId.bluebell.color(),
        .dead_bush => BlockId.dead_bush.color(),
        .fern => BlockId.fern.color(),
        .wheat_seeds => BlockId.wheat_seeds.color(),
        .young_wheat => BlockId.young_wheat.color(),
        .ripe_wheat => BlockId.ripe_wheat.color(),
        // the cattails' heads
        .reeds => rgb(0x6e, 0x4a, 0x2c),
        else => BlockId.tall_grass.color(),
    };
}

pub const stick_color = rgb(0x8a, 0x64, 0x38);
pub const leaf_color = rgb(0x4c, 0x9a, 0x2a);

/// Mask and color of a tool's or armor's icon from its name, "<material>_<kind>"; null
/// when the name isn't one. Called at compile time.
pub fn toolIcon(name: []const u8) ?struct { *const Mask, u32 } {
    @setEvalBranchQuota(10_000);
    const sep = std.mem.indexOfScalar(u8, name, '_') orelse return null;
    const mask: *const Mask = if (std.mem.eql(u8, name[sep + 1 ..], "pickaxe"))
        &pickaxe_mask
    else if (std.mem.eql(u8, name[sep + 1 ..], "axe"))
        &axe_mask
    else if (std.mem.eql(u8, name[sep + 1 ..], "shovel"))
        &shovel_mask
    else if (std.mem.eql(u8, name[sep + 1 ..], "sword"))
        &sword_mask
    else if (std.mem.eql(u8, name[sep + 1 ..], "helmet"))
        &helmet_mask
    else if (std.mem.eql(u8, name[sep + 1 ..], "chestplate"))
        &chestplate_mask
    else if (std.mem.eql(u8, name[sep + 1 ..], "leggings"))
        &leggings_mask
    else if (std.mem.eql(u8, name[sep + 1 ..], "boots"))
        &boots_mask
    else
        return null;
    const material = name[0..sep];
    const color: u32 = if (std.mem.eql(u8, material, "wooden"))
        BlockId.planks.color()
    else if (std.mem.eql(u8, material, "stone"))
        rgb(0x8c, 0x8c, 0x90)
    else if (std.mem.eql(u8, material, "iron"))
        rgb(0xdc, 0xdc, 0xe0)
    else if (std.mem.eql(u8, material, "gold"))
        rgb(0xf4, 0xcc, 0x40)
    else if (std.mem.eql(u8, material, "crystal"))
        BlockId.crystal_ore.color()
    else
        @panic("unknown tool material");
    return .{ mask, color };
}

/// The mask of an item's icon and the color of its material ('H' in the mask).
pub fn itemIcon(tile: Tile) struct { *const Mask, u32 } {
    return switch (tile) {
        .stick => .{ &stick_mask, stick_color },
        .coal => .{ &lump_mask, rgb(0x34, 0x34, 0x3a) },
        .iron_ingot => .{ &ingot_mask, rgb(0xd8, 0xd8, 0xdc) },
        .gold_ingot => .{ &ingot_mask, rgb(0xf4, 0xcc, 0x40) },
        .crystal => .{ &gem_mask, BlockId.crystal_ore.color() },
        .apple => .{ &apple_mask, rgb(0xd0, 0x28, 0x28) },
        .golden_apple => .{ &apple_mask, rgb(0xf4, 0xcc, 0x40) },
        .wheat => .{ &wheat_mask, BlockId.ripe_wheat.color() },
        .bread => .{ &bread_mask, rgb(0xc8, 0x88, 0x40) },
        // block tiles never get here; magenta if one does
        inline else => |t| comptime toolIcon(@tagName(t)) orelse .{ &lump_mask, rgb(
            0xff,
            0x00,
            0xff,
        ) },
    };
}

/// An item icon on a clear background: its mask filled with the material color, with
/// a dark rim and light up-left edges so it reads at small sizes.
fn itemTexel(tile: Tile, x: i32, y: i32, seed: u32) Rgba {
    const mask: *const Mask, const material: u32 = itemIcon(tile);
    const at = struct {
        fn f(m: *const Mask, px: i32, py: i32) u8 {
            if (px < 0 or py < 0 or px >= tile_size or py >= tile_size) return '.';
            return m[@intCast(py)][@intCast(px)];
        }
    }.f;
    const c = at(mask, x, y);
    if (c == '.') return .{ 0, 0, 0, 0 };
    const base = switch (c) {
        'S' => stick_color,
        'L' => leaf_color,
        else => material,
    };
    var f: f32 = 0.92 + 0.12 * hash(seed, x, y);
    const rim = at(
        mask,
        x + 1,
        y,
    ) == '.' or at(
        mask,
        x,
        y + 1,
    ) == '.' or at(
        mask,
        x + 1,
        y + 1,
    ) == '.';
    const lit = at(mask, x - 1, y) == '.' or at(mask, x, y - 1) == '.';
    if (rim) f *= 0.6 else if (lit) f *= 1.25;
    return shade(base, f);
}

pub fn scale(c: Rgba, f: f32) Rgba {
    var out = c;
    for (out[0..3]) |*ch| ch.* = @intFromFloat(std.math.clamp(
        @as(f32, @floatFromInt(ch.*)) * f,
        0,
        255,
    ));
    return out;
}

fn grassTop(x: i32, y: i32, seed: u32) Rgba {
    const blade = hash(seed, x, y);
    const f = 0.8 + 0.3 * fbm(
        seed,
        x,
        y,
        4,
    ) + @as(f32, if (blade > 0.9) 0.15 else if (blade < 0.08) -0.15 else 0);
    return shade(BlockId.grass.color(), f);
}

/// The orange heartwood of acacia.
pub const acacia_wood = rgb(0xc0, 0x6c, 0x3a);

fn dryGrassTop(x: i32, y: i32, seed: u32) Rgba {
    // straw-colored, with paler and greener blades
    const blade = hash(seed, x, y);
    const f = 0.82 + 0.28 * fbm(seed, x, y, 4) +
        @as(f32, if (blade > 0.9) 0.14 else if (blade < 0.08) -0.16 else 0);
    return shade(BlockId.dry_grass.color(), f);
}

fn dirt(x: i32, y: i32, seed: u32) Rgba {
    // all dirt shares one pattern so side tiles match the dirt block
    _ = seed;
    const s: u32 = 0x2545f491;
    const speck = hash(s, x, y);
    const f = 0.82 + 0.3 * fbm(
        s,
        x,
        y,
        4,
    ) + @as(f32, if (speck > 0.93) 0.2 else if (speck < 0.06) -0.2 else 0);
    return shade(BlockId.dirt.color(), f);
}

fn deepstoneTexel(x: i32, y: i32, seed: u32) Rgba {
    // darker than stone, with faint horizontal layers
    const n = fbm(seed, x, y, 4);
    const level = @floor(n * 4) / 4;
    const layer = valueNoise(seed +% 5, x, y, 1, 4);
    const fleck = hash(seed +% 3, x, y) > 0.95;
    return shade(
        BlockId.deepstone.color(),
        0.8 + 0.25 * level + 0.15 * layer + @as(f32, if (fleck) 0.2 else 0),
    );
}

/// `host` rock with `count` small lumps of `ore`'s color, lit from the top left.
fn ore(x: i32, y: i32, seed: u32, host: Rgba, block_id: BlockId, count: i32) Rgba {
    const px = @as(f32, @floatFromInt(x)) + 0.5;
    const py = @as(f32, @floatFromInt(y)) + 0.5;
    var i: i32 = 0;
    while (i < count) : (i += 1) {
        const cx = hash(seed +% 7, i, 0) * tile_size;
        const cy = hash(seed +% 7, i, 1) * tile_size;
        const r = 1.4 + 1.1 * hash(seed +% 7, i, 2);
        // nearest wrapped copy, so lumps cross the tile edge seamlessly
        var dx = px - cx;
        var dy = py - cy;
        dx -= @round(dx / tile_size) * tile_size;
        dy -= @round(dy / tile_size) * tile_size;
        // a little noise on the outline, so lumps aren't perfect discs
        const d = @sqrt(dx * dx + dy * dy) + 0.6 * (hash(seed +% 9, x, y) - 0.5);
        if (d > r) continue;
        // brighter towards the top left, darker on the far rim
        const light = 1.0 - 0.12 * (dx + dy) / r + @as(f32, if (d > r - 0.7) -0.25 else 0.1);
        return shade(block_id.color(), light);
    }
    return host;
}

fn stone(x: i32, y: i32, seed: u32) Rgba {
    // blotches quantized for a pixel-art look, plus a few dark flecks
    const n = fbm(seed, x, y, 4);
    const level = @floor(n * 5) / 5;
    const fleck = hash(seed +% 3, x, y) > 0.93;
    return shade(BlockId.stone.color(), 0.8 + 0.35 * level + @as(f32, if (fleck) -0.15 else 0));
}

fn snow(x: i32, y: i32, seed: u32) Rgba {
    return shade(BlockId.snow.color(), 0.95 + 0.05 * fbm(seed, x, y, 4));
}

fn gravel(x: i32, y: i32, seed: u32) Rgba {
    const cell = cells(seed, x, y, 4);
    if (cell.edge < 0.9) return shade(BlockId.gravel.color(), 0.6);
    const f = 0.75 + 0.4 * hash(seed, cell.id, 0);
    return shade(BlockId.gravel.color(), f);
}

fn cobblestone(x: i32, y: i32, seed: u32) Rgba {
    const cell = cells(seed, x, y, 3);
    if (cell.edge < 1.3) return shade(BlockId.cobblestone.color(), 0.55);
    // stones are lighter towards their middle
    const bulge = @min(cell.edge / 6.0, 1.0);
    const f = 0.8 + 0.25 * hash(seed, cell.id, 0) + 0.15 * bulge;
    return shade(BlockId.cobblestone.color(), f);
}

fn planks(x: i32, y: i32, seed: u32) Rgba {
    const board = @divFloor(y, 4);
    if (@mod(y, 4) == 3) return shade(BlockId.planks.color(), 0.62);
    // one butt joint per board, staggered
    const joint: i32 = @intFromFloat(hash(seed, board, 1) * tile_size);
    if (x == joint) return shade(BlockId.planks.color(), 0.7);
    const grain = valueNoise(seed +% @as(u32, @intCast(board)), x, y, 2, 8);
    const f = 0.85 + 0.12 * (hash(seed, board, 0) - 0.5) + 0.22 * grain;
    return shade(BlockId.planks.color(), f);
}

fn logTop(x: i32, y: i32, seed: u32) Rgba {
    const dx = @as(f32, @floatFromInt(x)) - 7.5;
    const dy = @as(f32, @floatFromInt(y)) - 7.5;
    const d = @max(@abs(dx), @abs(dy)) + 0.6 * (fbm(seed, x, y, 4) - 0.5);
    if (d > 6.6) return shade(BlockId.log.color(), 0.8 + 0.2 * hash(seed, x, y));
    const ring = @sin(d * 2.2) * 0.5 + 0.5;
    return shade(BlockId.planks.color(), 0.82 + 0.2 * ring);
}

/// Rows from the top covered by a fringe (grass, snow) on a side tile.
fn fringe(x: i32, seed: u32, min: i32, extra: i32) i32 {
    return min + @as(i32, @intFromFloat(hash(seed +% 7, x, 0) * @as(f32, @floatFromInt(extra))));
}

const Cell = struct {
    id: i32,
    /// distance to the second-nearest point minus distance to the nearest
    edge: f32,
};

/// Worley cells from one jittered point per square of a `grid`×`grid` layout,
/// repeating every tile; the grid keeps points from bunching up.
fn cells(seed: u32, x: i32, y: i32, grid: i32) Cell {
    const px = @as(f32, @floatFromInt(x)) + 0.5;
    const py = @as(f32, @floatFromInt(y)) + 0.5;
    var best: [2]f32 = .{ std.math.inf(f32), std.math.inf(f32) };
    var id: i32 = 0;
    var i: i32 = 0;
    const step = @as(f32, tile_size) / @as(f32, @floatFromInt(grid));
    while (i < grid * grid) : (i += 1) {
        const cx = (@as(f32, @floatFromInt(@mod(i, grid))) + 0.2 + 0.6 * hash(seed, i, 100)) * step;
        const cy = (@as(f32, @floatFromInt(@divFloor(i, grid))) + 0.2 + 0.6 * hash(
            seed,
            i,
            200,
        )) * step;
        // nearest wrapped copy
        var ddx = @abs(px - cx);
        var ddy = @abs(py - cy);
        ddx = @min(ddx, tile_size - ddx);
        ddy = @min(ddy, tile_size - ddy);
        const d = @sqrt(ddx * ddx + ddy * ddy);
        if (d < best[0]) {
            best[1] = best[0];
            best[0] = d;
            id = i;
        } else if (d < best[1]) best[1] = d;
    }
    return .{ .id = id, .edge = best[1] - best[0] };
}

/// Two octaves of tileable value noise, in [0, 1]; `freq` lattice cells per tile.
pub fn fbm(seed: u32, x: i32, y: i32, freq: i32) f32 {
    return 0.65 * valueNoise(
        seed,
        x,
        y,
        freq,
        freq,
    ) + 0.35 * valueNoise(
        seed +% 1,
        x,
        y,
        freq * 2,
        freq * 2,
    );
}

/// Smoothed value noise with `nx`×`ny` lattice cells per tile, so it wraps at the tile edge.
pub fn valueNoise(seed: u32, x: i32, y: i32, nx: i32, ny: i32) f32 {
    const u = (@as(f32, @floatFromInt(x)) + 0.5) * @as(f32, @floatFromInt(nx)) / tile_size;
    const v = (@as(f32, @floatFromInt(y)) + 0.5) * @as(f32, @floatFromInt(ny)) / tile_size;
    const gx: i32 = @intFromFloat(@floor(u));
    const gy: i32 = @intFromFloat(@floor(v));
    const fx = u - @floor(u);
    const fy = v - @floor(v);
    const v00 = hash(seed, @mod(gx, nx), @mod(gy, ny));
    const v10 = hash(seed, @mod(gx + 1, nx), @mod(gy, ny));
    const v01 = hash(seed, @mod(gx, nx), @mod(gy + 1, ny));
    const v11 = hash(seed, @mod(gx + 1, nx), @mod(gy + 1, ny));
    const sx = fx * fx * (3 - 2 * fx);
    const sy = fy * fy * (3 - 2 * fy);
    return std.math.lerp(std.math.lerp(v00, v10, sx), std.math.lerp(v01, v11, sx), sy);
}

/// Deterministic hash of (seed, a, b) to [0, 1).
pub fn hash(seed: u32, a: i32, b: i32) f32 {
    var h = seed ^ @as(u32, @bitCast(a)) *% 0x85ebca6b ^ @as(u32, @bitCast(b)) *% 0xc2b2ae35;
    h ^= h >> 16;
    h *%= 0x7feb352d;
    h ^= h >> 15;
    h *%= 0x846ca68b;
    h ^= h >> 16;
    return @as(f32, @floatFromInt(h >> 8)) / (1 << 24);
}

pub fn rgb(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | @as(u32, g) << 8 | @as(u32, b) << 16 | 0xff << 24;
}

/// Packed RGBA8 color (R in the low byte) with RGB scaled by `f`.
pub fn shade(color: u32, f: f32) Rgba {
    var out: Rgba = undefined;
    for (0..3) |i| {
        const c: f32 = @floatFromInt((color >> @intCast(i * 8)) & 0xff);
        out[i] = @intFromFloat(std.math.clamp(c * f, 0, 255));
    }
    out[3] = @truncate(color >> 24);
    return out;
}

/// Minimal PNG: RGBA8, filter 0 on every row, zlib with stored (uncompressed) blocks.
pub fn encodePng(gpa: std.mem.Allocator, pixels: []const Rgba, w: u32, h: u32) ![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    for (0..h) |y| {
        try raw.append(gpa, 0);
        try raw.appendSlice(gpa, std.mem.sliceAsBytes(pixels[y * w ..][0..w]));
    }

    var zlib: std.ArrayList(u8) = .empty;
    try zlib.appendSlice(gpa, &.{ 0x78, 0x01 });
    var rest = raw.items;
    while (true) {
        const len: u16 = @intCast(@min(rest.len, 0xffff));
        const final = len == rest.len;
        try zlib.append(gpa, @intFromBool(final));
        try zlib.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, len)));
        try zlib.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u16, ~len)));
        try zlib.appendSlice(gpa, rest[0..len]);
        rest = rest[len..];
        if (final) break;
    }
    try zlib.appendSlice(
        gpa,
        &std.mem.toBytes(std.mem.nativeToBig(u32, std.hash.Adler32.hash(raw.items))),
    );

    var png: std.ArrayList(u8) = .empty;
    try png.appendSlice(gpa, "\x89PNG\r\n\x1a\n");
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8..].* = .{ 8, 6, 0, 0, 0 }; // 8-bit RGBA, deflate, no filter, no interlace
    try appendChunk(gpa, &png, "IHDR", &ihdr);
    try appendChunk(gpa, &png, "IDAT", zlib.items);
    try appendChunk(gpa, &png, "IEND", "");
    return png.items;
}

fn appendChunk(
    gpa: std.mem.Allocator,
    png: *std.ArrayList(u8),
    kind: *const [4]u8,
    data: []const u8,
) !void {
    try png.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(data.len))));
    try png.appendSlice(gpa, kind);
    try png.appendSlice(gpa, data);
    var crc = std.hash.Crc32.init();
    crc.update(kind);
    crc.update(data);
    try png.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToBig(u32, crc.final())));
}
