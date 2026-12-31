//! The ink texture packs: 32×32 cel-shaded tiles in the manner of a Japanese tattoo.
//! Flat fills, bold black lines and colors that pop.
//!
//! Each tile is painted in two passes. A painter (`paint`) gives every pixel a region
//! (`Px.id`) and a flat color: a boulder, a wave's ring, a leaf, a plank. Then `inkTile`
//! draws the lines where regions meet, a light band along each region's upper-left
//! edge and a shadow band along its lower-right one, so every shape reads as cel shaded.
//! The styles (`styles`) differ in palette, line weight and how much detail they draw.
//! Block tiles repeat seamlessly; item and plant icons get an outline around them.

const std = @import("std");
const block = @import("block");
const texture_pack = @import("texture_pack");
const classic = @import("classic.zig");

const Tile = block.Tile;
const Rgba = classic.Rgba;
const hash = classic.hash;
const valueNoise = classic.valueNoise;

pub const tile_size = 32;
const T: i32 = tile_size;
const Tf: f32 = tile_size;

pub const Palette = struct {
    grass: u24,
    grass_dark: u24,
    dirt: u24,
    dirt_dark: u24,
    stone: u24,
    stone_dark: u24,
    deep: u24,
    deep_dark: u24,
    bedrock: [3]u24,
    sand: u24,
    sand_dark: u24,
    gravel: [3]u24,
    snow: u24,
    snow_shade: u24,
    water: u24,
    water_light: u24,
    water_dark: u24,
    bark: u24,
    bark_light: u24,
    wood: u24,
    wood_dark: u24,
    palm: u24,
    palm_dark: u24,
    leaves: u24,
    leaves_light: u24,
    leaves_dark: u24,
    clay: u24,
    clay_dark: u24,
    clay_light: u24,
    planks: u24,
    planks_dark: u24,
    lamp: u24,
    lamp_glow: u24,
    glass: u24,
    frame: u24,
    metal: u24,
    ember: u24,
    furnace_mouth: u24,
    coal: u24,
    iron: u24,
    gold: u24,
    crystal: u24,
    sandstone: u24,
    sandstone_dark: u24,
    cactus: u24,
    cactus_dark: u24,
    ice: u24,
    ice_light: u24,
    mud: u24,
    mud_dark: u24,
    dry_grass: u24,
    dry_grass_dark: u24,
    acacia_bark: u24,
    acacia_wood: u24,
    willow: u24,
    willow_dark: u24,
};

pub const Style = struct {
    /// the pack's folder name
    name: []const u8,
    /// width of the lines between shapes in pixels: 1, 2 or 3
    line: u8,
    /// a line around every block face, so blocks read one by one
    border: bool,
    /// 0: big flat shapes only; 1: the motifs (waves, boulders, bark plates, ...)
    detail: u1,
    ink: u24,
    /// what shadow and light bands are mixed towards, and how far
    shadow_tint: u24,
    shadow: f32,
    highlight_tint: u24,
    highlight: f32,
    /// paper grain: how far each pixel's brightness wanders, as woodblock prints do
    grain: f32,
    /// saturation boost for the item and plant icons' colors (1 = as they are)
    pop: f32,
    palette: Palette,
    /// written to the pack's pack.zon
    pack: texture_pack.Style,
    /// drawn by flow.zig instead: curves and brush lines, tiles spanning several blocks
    flow: bool = false,
};

/// The example styles, written to `assets/textures/packs/<name>/`.
pub const styles = [_]Style{
    .{
        // traditional irezumi: deep reds, teal water, gold and heavy black
        .name = "irezumi",
        .line = 2,
        .border = true,
        .detail = 1,
        .ink = 0x141010,
        .shadow_tint = 0x3a0f1e,
        .shadow = 0.38,
        .highlight_tint = 0xfff1d0,
        .highlight = 0.32,
        .grain = 0.0,
        .pop = 1.35,
        .palette = .{
            .grass = 0x3e9e3c,
            .grass_dark = 0x2c7a33,
            .dirt = 0x9a5530,
            .dirt_dark = 0x6e3520,
            .stone = 0x7f8c9e,
            .stone_dark = 0x5d687c,
            .deep = 0x535872,
            .deep_dark = 0x3c3f56,
            .bedrock = .{ 0x2a2a30, 0x4a4a52, 0x6c6c76 },
            .sand = 0xf2c660,
            .sand_dark = 0xd9a441,
            .gravel = .{ 0x8a7f78, 0x6e6560, 0xa59a8e },
            .snow = 0xf6f2ea,
            .snow_shade = 0xc9d6ec,
            .water = 0x16879c,
            .water_light = 0x86dcd8,
            .water_dark = 0x0e5a78,
            .bark = 0x6e2f18,
            .bark_light = 0x9c4a24,
            .wood = 0xe2a85c,
            .wood_dark = 0xbd7c3c,
            .palm = 0xb08250,
            .palm_dark = 0x86603a,
            .leaves = 0x2f8c3a,
            .leaves_light = 0x63c04a,
            .leaves_dark = 0x1c5a2a,
            .clay = 0xc8553a,
            .clay_dark = 0x9a3a28,
            .clay_light = 0xe27e56,
            .planks = 0xce8a40,
            .planks_dark = 0xa3652c,
            .lamp = 0xe8382c,
            .lamp_glow = 0xffd04a,
            .glass = 0xbfe8f0,
            .frame = 0x3a2418,
            .metal = 0xc0c4cc,
            .ember = 0xff7a1a,
            .furnace_mouth = 0x1c1414,
            .coal = 0x24222a,
            .iron = 0xe8a070,
            .gold = 0xffd23a,
            .crystal = 0x38f0dc,
            .sandstone = 0xe6a85a,
            .sandstone_dark = 0xc07f3e,
            .cactus = 0x2f8a4a,
            .cactus_dark = 0x1e5e34,
            .ice = 0x9ce0ec,
            .ice_light = 0xe6fbff,
            .mud = 0x5a3424,
            .mud_dark = 0x3c2218,
            .dry_grass = 0xd8b040,
            .dry_grass_dark = 0xb08a2c,
            .acacia_bark = 0x6a5a52,
            .acacia_wood = 0xe0783c,
            .willow = 0x4a9a40,
            .willow_dark = 0x2e6a2e,
        },
        .pack = .{
            .light_bands = 3,
            .ink_edges = true,
            .ink_color = .{ 0.08, 0.06, 0.06 },
            .ink_width = 2,
            .ink_depth = 0.05,
        },
    },
    .{
        // ukiyo-e woodblock print: Prussian blue, vermilion, ochre, on grainy paper
        .name = "ukiyo_e",
        .flow = true,
        .line = 1,
        .border = false,
        .detail = 1,
        .ink = 0x2b2430,
        .shadow_tint = 0x2c3550,
        .shadow = 0.25,
        .highlight_tint = 0xf6ecd6,
        .highlight = 0.22,
        .grain = 0.06,
        .pop = 0.9,
        .palette = .{
            .grass = 0x7d9a50,
            .grass_dark = 0x637f42,
            .dirt = 0x9c7a54,
            .dirt_dark = 0x7a5c40,
            .stone = 0x8d9196,
            .stone_dark = 0x6f747c,
            .deep = 0x666a74,
            .deep_dark = 0x50545e,
            .bedrock = .{ 0x3a3a3e, 0x55555a, 0x75757a },
            .sand = 0xe4d0a2,
            .sand_dark = 0xcdb684,
            .gravel = .{ 0x928a80, 0x7a7268, 0xaaa096 },
            .snow = 0xf0eadc,
            .snow_shade = 0xccd2dc,
            .water = 0x2f5a8c,
            .water_light = 0xe2e8ea,
            .water_dark = 0x1d3c66,
            .bark = 0x5e4430,
            .bark_light = 0x7c5c42,
            .wood = 0xd8b884,
            .wood_dark = 0xb8945e,
            .palm = 0xa48a64,
            .palm_dark = 0x86704e,
            .leaves = 0x5a7a42,
            .leaves_light = 0x86a45a,
            .leaves_dark = 0x3e5a30,
            .clay = 0xcc6a48,
            .clay_dark = 0xa45038,
            .clay_light = 0xe0906a,
            .planks = 0xbc915c,
            .planks_dark = 0x9a7446,
            .lamp = 0xd8503a,
            .lamp_glow = 0xf2d28a,
            .glass = 0xd8e6ea,
            .frame = 0x3c3028,
            .metal = 0xb4b6ba,
            .ember = 0xe8743a,
            .furnace_mouth = 0x2a2226,
            .coal = 0x2e2c32,
            .iron = 0xd49c78,
            .gold = 0xe8c050,
            .crystal = 0x6ad6d4,
            .sandstone = 0xd6bc8c,
            .sandstone_dark = 0xb89c6c,
            .cactus = 0x6a8a56,
            .cactus_dark = 0x4e6a42,
            .ice = 0xc4d6e0,
            .ice_light = 0xeef2f2,
            .mud = 0x6a5848,
            .mud_dark = 0x4e4034,
            .dry_grass = 0xbcaa6a,
            .dry_grass_dark = 0x9c8a52,
            .acacia_bark = 0x6e645a,
            .acacia_wood = 0xc08a5c,
            .willow = 0x6e8a4e,
            .willow_dark = 0x50683a,
        },
        .pack = .{
            .light_bands = 4,
            // bold silhouettes, faint lines where faces meet (or every block gets a grid),
            // and none far away, where they would crowd to black
            .ink_edges = true,
            .ink_color = .{ 0.17, 0.14, 0.19 },
            .ink_width = 1.25,
            .ink_depth = 0.07,
            .ink_crease = 0.3,
            .ink_fade = 240,
        },
    },
    .{
        // neo-traditional: candy-bright colors, white highlights, purple shadows, and the
        // heaviest lines around the world's shapes
        .name = "neo_trad",
        .line = 2,
        .border = true,
        .detail = 1,
        .ink = 0x0c0a14,
        .shadow_tint = 0x7a3ac0,
        .shadow = 0.3,
        .highlight_tint = 0xffffff,
        .highlight = 0.45,
        .grain = 0.0,
        .pop = 1.6,
        .palette = .{
            .grass = 0x2ad14e,
            .grass_dark = 0x12a443,
            .dirt = 0xb85a2a,
            .dirt_dark = 0x8a3a1e,
            .stone = 0x8ea0c0,
            .stone_dark = 0x6a7aa0,
            .deep = 0x6a6a9a,
            .deep_dark = 0x4c4c7c,
            .bedrock = .{ 0x2a2440, 0x4a4466, 0x6e6a90 },
            .sand = 0xffd84a,
            .sand_dark = 0xffb43a,
            .gravel = .{ 0x9a8aa0, 0x7a6c84, 0xbaaabe },
            .snow = 0xffffff,
            .snow_shade = 0x9ad2ff,
            .water = 0x00a6ff,
            .water_light = 0x8af6ff,
            .water_dark = 0x0068d0,
            .bark = 0x9a4214,
            .bark_light = 0xc8642a,
            .wood = 0xffc070,
            .wood_dark = 0xf08c3c,
            .palm = 0xd49a5a,
            .palm_dark = 0xa66e36,
            .leaves = 0x18c23a,
            .leaves_light = 0xa6ff4a,
            .leaves_dark = 0x0a7a3a,
            .clay = 0xff6a4a,
            .clay_dark = 0xd8402e,
            .clay_light = 0xff9a7a,
            .planks = 0xff9e3c,
            .planks_dark = 0xd8702a,
            .lamp = 0xff3a6a,
            .lamp_glow = 0xfff04a,
            .glass = 0xc0f4ff,
            .frame = 0x4a1a5a,
            .metal = 0xd0dcff,
            .ember = 0xff8a00,
            .furnace_mouth = 0x1a0a2a,
            .coal = 0x2a2438,
            .iron = 0xff9a6a,
            .gold = 0xffcc00,
            .crystal = 0x00ffd2,
            .sandstone = 0xffbe5a,
            .sandstone_dark = 0xf08c3a,
            .cactus = 0x1ad06a,
            .cactus_dark = 0x0a8a4a,
            .ice = 0xa0f0ff,
            .ice_light = 0xffffff,
            .mud = 0x8a3a3a,
            .mud_dark = 0x5a1e3a,
            .dry_grass = 0xffd040,
            .dry_grass_dark = 0xe0a020,
            .acacia_bark = 0x8a6a8a,
            .acacia_wood = 0xff7a2a,
            .willow = 0x40d860,
            .willow_dark = 0x1a9a50,
        },
        .pack = .{
            .light_bands = 2,
            .ink_edges = true,
            .ink_color = .{ 0.05, 0.04, 0.08 },
            .ink_width = 3,
            .ink_depth = 0.04,
        },
    },
    .{
        // flat toon: an anime cel look, clean bright fills, ink around each block only
        .name = "flat_toon",
        .line = 2,
        .border = true,
        .detail = 0,
        .ink = 0x1e1a24,
        .shadow_tint = 0x283c6a,
        .shadow = 0.22,
        .highlight_tint = 0xffffff,
        .highlight = 0.3,
        .grain = 0.0,
        .pop = 1.2,
        .palette = .{
            .grass = 0x5cc450,
            .grass_dark = 0x44a642,
            .dirt = 0xa8704a,
            .dirt_dark = 0x86543a,
            .stone = 0x9aa2b0,
            .stone_dark = 0x7c8494,
            .deep = 0x6e7282,
            .deep_dark = 0x585c6c,
            .bedrock = .{ 0x3a3a44, 0x54545e, 0x72727c },
            .sand = 0xf4dc94,
            .sand_dark = 0xe2c47a,
            .gravel = .{ 0x9a908a, 0x82786e, 0xb4aaa0 },
            .snow = 0xfafcff,
            .snow_shade = 0xd4e2f4,
            .water = 0x3e8ae6,
            .water_light = 0xb4e2ff,
            .water_dark = 0x2a64c0,
            .bark = 0x7a5232,
            .bark_light = 0x956842,
            .wood = 0xe6c28a,
            .wood_dark = 0xc8a06a,
            .palm = 0xb49470,
            .palm_dark = 0x947654,
            .leaves = 0x46aa3e,
            .leaves_light = 0x7cd45a,
            .leaves_dark = 0x2e7a32,
            .clay = 0xb4bccc,
            .clay_dark = 0x9aa2b4,
            .clay_light = 0xccd4e2,
            .planks = 0xd6a462,
            .planks_dark = 0xb4844a,
            .lamp = 0xffc85a,
            .lamp_glow = 0xfff2b0,
            .glass = 0xd4f0ff,
            .frame = 0x5a4232,
            .metal = 0xc8ccd4,
            .ember = 0xff8a3a,
            .furnace_mouth = 0x26222a,
            .coal = 0x2e2e36,
            .iron = 0xdca07e,
            .gold = 0xffd24a,
            .crystal = 0x6ef0f0,
            .sandstone = 0xe8c88a,
            .sandstone_dark = 0xcca86a,
            .cactus = 0x4aa85a,
            .cactus_dark = 0x34864a,
            .ice = 0xbce6fa,
            .ice_light = 0xeef8ff,
            .mud = 0x6e5040,
            .mud_dark = 0x54392e,
            .dry_grass = 0xd4c060,
            .dry_grass_dark = 0xb4a04a,
            .acacia_bark = 0x80746a,
            .acacia_wood = 0xe08c50,
            .willow = 0x5ab04a,
            .willow_dark = 0x3e8a3a,
        },
        .pack = .{
            .light_bands = 3,
            .ink_edges = true,
            .ink_color = .{ 0.12, 0.1, 0.14 },
            .ink_width = 1.75,
            .ink_depth = 0.06,
        },
    },
};

/// One pixel as a painter sees it: which shape it belongs to and that shape's flat color.
const Px = struct {
    /// the shape; 0 is clear
    id: u32,
    color: u24 = 0,
    alpha: u8 = 0xff,
    /// light and shadow bands along the shape's edges
    bevel: bool = true,
    /// a line where this shape meets another (on this shape's side)
    ink: bool = true,
};

const clear: Px = .{ .id = 0 };

/// Paints `tile` in `style` into `out`, row by row.
pub fn paintTile(style: *const Style, tile: Tile, out: *[tile_size * tile_size]Rgba) void {
    if (isCrack(tile)) return crackTile(style, tile, out);
    const icon = isIcon(tile);
    var px: [tile_size][tile_size]Px = undefined;
    for (0..tile_size) |y| for (0..tile_size) |x| {
        px[y][x] = if (icon)
            iconPx(style, tile, @intCast(x), @intCast(y))
        else
            paint(style, tile, @intCast(x), @intCast(y));
    };
    inkTile(style, &px, !icon, out);
    if (tile == .bamboo_side or tile == .bamboo_top) extendStalk(out, tile == .bamboo_top);
}

fn isCrack(tile: Tile) bool {
    const t = @backingInt(tile);
    return t >= @backingInt(Tile.crack_0) and t <= @backingInt(Tile.crack_9);
}

/// Items and plants: drawn on a clear background, outlined instead of repeating.
fn isIcon(tile: Tile) bool {
    const t = @backingInt(tile);
    return classic.isPlant(tile) or tile == .wheat or tile == .bread or
        (t >= @backingInt(Tile.stick) and t <= @backingInt(Tile.gold_boots));
}

/// Lines, light and shadow bands and grain over the painted shapes `px`. `wraps`: the
/// tile repeats, so its edges see the other side; otherwise outside is clear.
fn inkTile(
    style: *const Style,
    px: *const [tile_size][tile_size]Px,
    wraps: bool,
    out: *[tile_size * tile_size]Rgba,
) void {
    const at = struct {
        fn f(p: *const [tile_size][tile_size]Px, w: bool, x: i32, y: i32) Px {
            if (w) return p[@intCast(@mod(y, T))][@intCast(@mod(x, T))];
            if (x < 0 or y < 0 or x >= T or y >= T) return clear;
            return p[@intCast(y)][@intCast(x)];
        }
    }.f;
    // the pixels around one that, if another shape, put it on a line
    const kernel: []const [2]i32 = switch (style.line) {
        0, 1 => &.{ .{ 1, 0 }, .{ 0, 1 } },
        2 => &.{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } },
        // 2 pixels on one side, 1 on the other
        else => &.{ .{ 1, 0 }, .{ 2, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, 2 }, .{ 0, -1 } },
    };
    const border: i32 = @max(1, style.line / 2);
    const seed: u32 = 0x27d4eb2f;
    for (0..tile_size) |uy| for (0..tile_size) |ux| {
        const x: i32 = @intCast(ux);
        const y: i32 = @intCast(uy);
        const p = px[uy][ux];
        const dst = &out[uy * tile_size + ux];
        if (p.id == 0) {
            // an icon's outline, outside its shape so thin parts keep their color
            dst.* = .{ 0, 0, 0, 0 };
            if (wraps) continue;
            for ([_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 } }) |o| {
                if (at(px, wraps, x + o[0], y + o[1]).id != 0) {
                    dst.* = rgba(style.ink, 0xff);
                    break;
                }
            }
            continue;
        }
        var inked = wraps and style.border and
            (x < border or y < border or x >= T - border or y >= T - border);
        if (p.ink and !inked) {
            // inside an icon a thin line, since its parts are thin
            const k = if (wraps) kernel else kernel[0..2];
            for (k) |o| {
                const q = at(px, wraps, x + o[0], y + o[1]);
                if (q.id != p.id and (wraps or q.id != 0)) {
                    inked = true;
                    break;
                }
            }
        }
        if (inked) {
            dst.* = rgba(style.ink, @max(p.alpha, 0xe0));
            continue;
        }
        var c = p.color;
        if (p.bevel) {
            const lit = at(px, wraps, x - 2, y).id != p.id or at(px, wraps, x, y - 2).id != p.id;
            const dark = at(px, wraps, x + 3, y).id != p.id or at(px, wraps, x, y + 3).id != p.id;
            if (dark) {
                c = mix(c, style.shadow_tint, style.shadow);
            } else if (lit) {
                c = mix(c, style.highlight_tint, style.highlight);
            }
        }
        if (style.grain > 0) c = scale(c, 1 + style.grain * (2 * hash(seed, x, y) - 1));
        dst.* = rgba(c, p.alpha);
    };
}

/// Crack overlays: the classic cracks at twice the size, in the style's ink.
fn crackTile(style: *const Style, tile: Tile, out: *[tile_size * tile_size]Rgba) void {
    const stage = @backingInt(tile) - @backingInt(Tile.crack_0);
    const map = comptime classic.crackMap();
    for (0..tile_size) |y| for (0..tile_size) |x| {
        const appears = map[y / 2][x / 2];
        out[y * tile_size + x] = if (appears <= stage) rgba(style.ink, 0xe8) else .{ 0, 0, 0, 0 };
    };
}

/// An item or plant icon: the classic mask at twice the size, each part ('H' head,
/// 'S' handle, petals, stems) its own shape in brighter colors.
fn iconPx(style: *const Style, tile: Tile, x: i32, y: i32) Px {
    const plant = classic.isPlant(tile);
    const mask: *const classic.Mask, const color: u32 = if (plant)
        classic.plantIcon(tile)
    else
        classic.itemIcon(tile);
    const c = mask[@intCast(@divFloor(y, 2))][@intCast(@divFloor(x, 2))];
    if (c == '.') return clear;
    const base: u32 = switch (c) {
        'S' => classic.stick_color,
        'L' => classic.leaf_color,
        'G' => block.BlockId.tall_grass.color(),
        'C' => color,
        else => if (plant) classic.tileColor(tile) else color,
    };
    return .{ .id = c, .color = vivid(@truncate(base), style.pop) };
}

/// The shapes of one pixel of a block tile.
fn paint(s: *const Style, tile: Tile, x: i32, y: i32) Px {
    const p = &s.palette;
    const seed = classic.tileSeed(tile);
    const d = s.detail;
    return switch (tile) {
        .grass_top => grassTop(s, x, y),
        .grass_side => fringe(s, x, y, grassTop(s, x, y), dirt(s, x, y)),
        .dirt => dirt(s, x, y),
        .stone => rocks(x, y, seed, if (d == 1) 3 else 2, p.stone, p.stone_dark),
        .deepstone => rocks(x, y, seed, if (d == 1) 4 else 2, p.deep, p.deep_dark),
        .cobblestone => cobble(s, x, y, seed),
        .sand => sand(s, x, y, seed),
        .gravel => gravel(s, x, y, seed),
        .snow => snow(s, x, y, seed),
        .snow_side => fringe(s, x, y, snow(s, x, y, seed), dirt(s, x, y)),
        .log_side => bark(s, x, y, seed),
        .log_top => rings(s, x, y, p.bark, p.wood, p.wood_dark),
        .palm_log_side => palmBark(s, x, y),
        .palm_log_top => rings(s, x, y, p.palm_dark, p.wood, p.palm),
        .leaves => leaves(s, x, y, seed),
        .palm_fronds => fronds(s, x, y, seed),
        .bamboo_side => bambooStalk(s, x, y),
        .bamboo_top => bambooEnd(s, x, y),
        .scaffold_side => scaffoldFrame(s, x, y),
        .scaffold_top => scaffoldSlats(s, x, y),
        .clay => clay(s, x, y),
        .planks => planks(s, x, y),
        .water => water(s, x, y),
        .glass => glass(s, x, y),
        .lamp => lamp(s, x, y),
        .bedrock => blk: {
            const c = worley(seed, x, y, 4);
            const tone: usize = @intFromFloat(hash(seed, c.id, 9) * 3);
            break :blk .{ .id = cellId(c), .color = p.bedrock[tone] };
        },
        .coal_ore => ore(s, x, y, seed, rocks(x, y, classic.tileSeed(.stone), if (d == 1) 3 else 2, p.stone, p.stone_dark), p.coal, true),
        .iron_ore => ore(s, x, y, seed, rocks(x, y, classic.tileSeed(.stone), if (d == 1) 3 else 2, p.stone, p.stone_dark), p.iron, false),
        .gold_ore => ore(s, x, y, seed, rocks(x, y, classic.tileSeed(.deepstone), if (d == 1) 4 else 2, p.deep, p.deep_dark), p.gold, false),
        .crystal_ore => ore(s, x, y, seed, rocks(x, y, classic.tileSeed(.deepstone), if (d == 1) 4 else 2, p.deep, p.deep_dark), p.crystal, false),
        .crafting_table_top => blk: {
            // a work surface split into a 3×3 grid by a wooden frame
            const grid = x < 3 or y < 3 or x >= T - 3 or y >= T - 3 or
                (x >= 10 and x <= 11) or (x >= 20 and x <= 21) or
                (y >= 10 and y <= 11) or (y >= 20 and y <= 21);
            if (grid) break :blk .{ .id = 900, .color = p.bark_light };
            const cell: u32 = @intCast(@divFloor(x, 10) + 3 * @divFloor(y, 10));
            break :blk .{ .id = 910 + cell, .color = p.planks };
        },
        .crafting_table_side => blk: {
            if (y < 6) break :blk .{ .id = 900, .color = p.bark_light };
            if (x < 3 or x >= T - 3) break :blk .{ .id = 901, .color = p.bark };
            // a hammer and a saw hanging on the side
            if (y >= 9 and y <= 12 and x >= 6 and x <= 14) break :blk .{ .id = 902, .color = p.metal };
            if (x >= 9 and x <= 11 and y > 12 and y <= 25) break :blk .{ .id = 903, .color = p.bark };
            if (x >= 18 and x <= 26 and y >= 12 and y <= 26 and x - 18 <= @divFloor(y - 12, 2) + 2) {
                break :blk .{ .id = 904, .color = p.metal };
            }
            if (x >= 18 and x <= 21 and y >= 8 and y < 12) break :blk .{ .id = 905, .color = p.bark };
            break :blk planks(s, x, y);
        },
        .furnace_top => blk: {
            if (x < 4 or y < 4 or x >= T - 4 or y >= T - 4) {
                break :blk .{ .id = 960, .color = p.stone_dark };
            }
            break :blk rocks(x, y, classic.tileSeed(.stone), 2, p.stone, p.stone_dark);
        },
        .furnace_front => blk: {
            // a dark mouth with embers on its floor, under a stone lintel
            if (x >= 8 and x <= 23 and y >= 14 and y <= 25) {
                if (y >= 21 and hash(seed, @divFloor(x, 3), 0) > 0.3) {
                    break :blk .{ .id = 951, .color = p.ember, .bevel = false };
                }
                break :blk .{ .id = 950, .color = p.furnace_mouth, .bevel = false };
            }
            if (y >= 8 and y <= 11 and x >= 5 and x <= 26) break :blk .{ .id = 952, .color = p.stone_dark };
            break :blk cobble(s, x, y, classic.tileSeed(.cobblestone));
        },
        .hearth_side => blk: {
            // a fire behind an arch of cobblestone
            const from_middle: i32 = @intCast(@abs(2 * x - (T - 1)));
            const arch = 9 + @divFloor(from_middle * from_middle, 90);
            if (from_middle > 19 or y < arch or y > 27) {
                break :blk cobble(s, x, y, classic.tileSeed(.cobblestone));
            }
            break :blk fire(s, x, y);
        },
        .hearth_top => blk: {
            // embers in a ring of stones
            if (@min(@min(x, T - 1 - x), @min(y, T - 1 - y)) < 7) {
                break :blk cobble(s, x, y, classic.tileSeed(.cobblestone));
            }
            const c = worley(seed, x, y, 4);
            const lit = hash(seed, c.id, 3) > 0.45;
            break :blk .{ .id = 990 + cellId(c), .color = if (lit) p.ember else p.furnace_mouth, .bevel = false };
        },
        .bed_side => blk: {
            // a blanket hanging over a wooden frame
            if (y >= 19) {
                if (x < 5 or x >= T - 5 or y < 23) break :blk .{ .id = 980, .color = p.bark };
                break :blk planks(s, x, y);
            }
            const hem = y >= 15;
            break :blk .{ .id = if (hem) 982 else 981, .color = if (hem) p.lamp_glow else blanket(p) };
        },
        .bed_top => blk: {
            // the blanket, turned down below the pillow
            if (x >= 4 and x < T - 4 and y >= 2 and y < 10) break :blk .{ .id = 984, .color = p.snow };
            if (y < 12) break :blk .{ .id = 983, .color = p.snow_shade };
            if (y < 15) break :blk .{ .id = 985, .color = p.lamp_glow };
            break :blk .{ .id = 981, .color = blanket(p) };
        },
        .sandstone_side => strata(s, x, y, seed),
        .sandstone_top => slabs(s, x, y, seed),
        .cactus_side => cactusRibs(s, x, y, seed),
        .cactus_top => cactusEnd(s, x, y),
        .ice => ice(s, x, y, seed),
        .mud => mud(s, x, y, seed),
        .willow_leaves => willowLeaves(s, x, y, seed),
        .dry_grass_top => dryGrass(s, x, y),
        .dry_grass_side => fringe(s, x, y, dryGrass(s, x, y), dirt(s, x, y)),
        .acacia_log_side => acaciaBark(s, x, y, seed),
        .acacia_log_top => rings(s, x, y, p.acacia_bark, p.acacia_wood, mix(p.acacia_wood, p.acacia_bark, 0.35)),
        .acacia_leaves => acaciaLeaves(s, x, y, seed),
        .chest_top => blk: {
            if (x < 3 or y < 3 or x >= T - 3 or y >= T - 3) break :blk .{ .id = 970, .color = p.bark };
            break :blk planks(s, x, y);
        },
        .chest_side => blk: {
            if (x < 3 or y < 3 or x >= T - 3 or y >= T - 3) break :blk .{ .id = 970, .color = p.bark };
            // the lid's seam, and a gold latch across it
            if (x >= 13 and x <= 18 and y >= 7 and y <= 15) break :blk .{ .id = 972, .color = p.gold };
            if (y >= 10 and y <= 11) break :blk .{ .id = 971, .color = p.bark };
            break :blk planks(s, x, y);
        },
        else => .{ .id = 1, .color = 0xff00ff },
    };
}

fn grassTop(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    if (s.detail == 0) return .{ .id = 1, .color = p.grass };
    // bushy clumps, each lit on its upper-left
    const seed = classic.tileSeed(.grass_top);
    const c = worley(seed, x, y, 3);
    return .{ .id = cellId(c), .color = if (hash(seed, c.id, 5) > 0.5) p.grass else p.grass_dark };
}

fn dirt(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    const seed = classic.tileSeed(.dirt);
    const grid: i32 = if (s.detail == 1) 4 else 3;
    const c = worley(seed, x, y, grid);
    const pebble = hash(seed, c.id, 3) > @as(f32, if (s.detail == 1) 0.35 else 0.6) and
        c.d1 < 2.2 + 1.8 * hash(seed, c.id, 4);
    if (pebble) return .{ .id = 2 + cellId(c), .color = p.dirt_dark };
    return .{ .id = 1, .color = p.dirt };
}

/// A grass or snow top hanging over the dirt of a side face, in rounded drips.
fn fringe(s: *const Style, x: i32, y: i32, top: Px, below: Px) Px {
    const fx = @as(f32, @floatFromInt(@mod(x, 8))) - 3.5;
    const drip = if (s.detail == 1) 4 * (1 - fx * fx / 16) else 2 * (1 - fx * fx / 16);
    const depth = 7 + drip + 2 * hash(0x51ed27, @divFloor(x, 8), 0);
    if (@as(f32, @floatFromInt(y)) < depth) {
        var t = top;
        t.id +%= 5000;
        return t;
    }
    return below;
}

/// Boulders: one rounded shape per cell, lit on the upper-left.
fn rocks(x: i32, y: i32, seed: u32, grid: i32, light: u24, dark: u24) Px {
    const c = worley(seed, x, y, grid);
    return .{ .id = cellId(c), .color = if (hash(seed, c.id, 7) > 0.4) light else dark };
}

fn cobble(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const c = worley(seed, x, y, if (s.detail == 1) 4 else 3);
    if (c.d2 - c.d1 < 2.5) return .{ .id = 1, .color = p.stone_dark, .bevel = false, .ink = false };
    const tone = hash(seed, c.id, 1);
    return .{ .id = cellId(c), .color = if (tone > 0.5) p.stone else mix(p.stone, p.stone_dark, 0.5) };
}

fn sand(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    if (s.detail == 0) return .{ .id = 1, .color = p.sand };
    // wind ripples, as soft darker bands without lines
    const v = @as(f32, @floatFromInt(y)) + 2.5 * @sin(@as(f32, @floatFromInt(x)) * 2 * std.math.pi / Tf + 1.3);
    const band = @mod(v, 8);
    if (band < 1.6) return .{ .id = 2, .color = p.sand_dark, .bevel = false, .ink = false };
    if (hash(seed, x, y) > 0.97) return .{ .id = 3, .color = p.sand_dark, .bevel = false, .ink = false };
    return .{ .id = 1, .color = p.sand, .bevel = false };
}

fn gravel(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const c = worley(seed, x, y, if (s.detail == 1) 5 else 4);
    if (c.d1 > 3.4) return .{ .id = 1, .color = p.gravel[1], .bevel = false, .ink = false };
    const tone: usize = @intFromFloat(hash(seed, c.id, 2) * 3);
    return .{ .id = cellId(c), .color = p.gravel[tone] };
}

fn snow(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    if (s.detail == 0) return .{ .id = 1, .color = p.snow, .bevel = false };
    // drifts in soft blue shade, and a few sparkles
    if (valueNoise(seed, @divFloor(x, 2), @divFloor(y, 2), 2, 2) > 0.55) return .{ .id = 2, .color = p.snow_shade, .ink = false, .bevel = false };
    const cx = @mod(x, 11);
    const cy = @mod(y + @divFloor(x, 11) * 5, 11);
    if ((cx == 5 and cy >= 4 and cy <= 6) or (cy == 5 and cx >= 4 and cx <= 6)) {
        return .{ .id = 3, .color = 0xffffff, .ink = false, .bevel = false };
    }
    return .{ .id = 1, .color = p.snow, .bevel = false };
}

/// Bark plates: wavy columns split at staggered heights.
fn bark(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const fy: f32 = @floatFromInt(y);
    const wave: i32 = @intFromFloat(@round(1.5 * @sin(fy * 2 * std.math.pi / Tf)));
    const width: i32 = if (s.detail == 1) 8 else 16;
    const col = @divFloor(@mod(x + wave, T), width);
    const offset: i32 = @intFromFloat(hash(seed, col, 0) * Tf);
    const row = @divFloor(@mod(y + offset, T), @as(i32, if (s.detail == 1) 16 else 32));
    const id: u32 = @intCast(col * 4 + row + 1);
    return .{ .id = id, .color = if (@mod(col + row, 2) == 0) p.bark else p.bark_light };
}

/// The end of a log: rings around a core, inside a ring of bark.
fn rings(s: *const Style, x: i32, y: i32, outer: u24, wood: u24, wood_dark: u24) Px {
    const dx = @as(f32, @floatFromInt(x)) - 15.5;
    const dy = @as(f32, @floatFromInt(y)) - 15.5;
    const a = std.math.atan2(dy, dx);
    const d = @sqrt(dx * dx + dy * dy) + 0.7 * @sin(a * 3);
    if (d > 12.5) return .{ .id = 1, .color = outer };
    if (s.detail == 0) return .{ .id = 2, .color = wood, .bevel = false };
    const ring: u32 = @intFromFloat(d / 3);
    return .{
        .id = 10 + ring,
        .color = if (ring % 2 == 0) wood else wood_dark,
        .bevel = false,
        .ink = false,
    };
}

/// Palm trunk: chevron rings of old frond scars.
fn palmBark(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    const v = @as(f32, @floatFromInt(y)) + @abs(@as(f32, @floatFromInt(x)) - 15.5) * 0.35;
    const height: f32 = if (s.detail == 1) 8 else 16;
    const band: u32 = @intFromFloat(@mod(v, Tf) / height);
    return .{ .id = band + 1, .color = if (band % 2 == 0) p.palm else p.palm_dark };
}

/// Bamboo's muted green, between the leaves and the wood: it's terrain, not a thing to
/// stand out.
fn bambooColor(p: *const Palette) u24 {
    return mix(p.leaves_light, p.planks, 0.45);
}

/// The stalk's part of its tiles: the middle, as wide as the block is.
const stalk_lo: i32 = (T - stalk_px) / 2;
const stalk_px: i32 = @intFromFloat(block.stalk_width * Tf);

/// One stalk with a joint in each block.
fn bambooStalk(s: *const Style, x: i32, y: i32) Px {
    if (x < stalk_lo or x >= stalk_lo + stalk_px) return clear;
    const v = @mod(y + 10, T);
    const color = bambooColor(&s.palette);
    // a pale ring just over the joint
    if (v >= T - 4) return .{ .id = 2, .color = mix(color, s.palette.wood, 0.6) };
    return .{ .id = 1, .color = color };
}

/// The hollow end of the stalk.
fn bambooEnd(s: *const Style, x: i32, y: i32) Px {
    const inside = x >= stalk_lo and x < stalk_lo + stalk_px and
        y >= stalk_lo and y < stalk_lo + stalk_px;
    if (!inside) return clear;
    const color = bambooColor(&s.palette);
    const dx = @as(f32, @floatFromInt(x)) - 15.5;
    const dy = @as(f32, @floatFromInt(y)) - 15.5;
    if (dx * dx + dy * dy < 9) {
        return .{ .id = 2, .color = mix(color, s.palette.bark, 0.7), .bevel = false };
    }
    return .{ .id = 1, .color = mix(color, s.palette.wood, 0.4) };
}

/// Goes on with the edge of the stalk beside it (and past its end, with `ends`): nothing
/// shows it, but then smaller mip levels don't mix gaps into the stalk.
fn extendStalk(out: *[tile_size * tile_size]Rgba, ends: bool) void {
    const from = out.*;
    for (0..tile_size) |y| for (0..tile_size) |x| {
        const lo: usize = @intCast(stalk_lo);
        const hi: usize = @intCast(stalk_lo + stalk_px - 1);
        const at_y = if (ends) std.math.clamp(y, lo, hi) else y;
        out[y * tile_size + x] = from[at_y * tile_size + std.math.clamp(x, lo, hi)];
    };
}

/// Muted, as other things players make: embers in cloth.
fn blanket(p: *const Palette) u24 {
    return mix(p.ember, p.bark, 0.45);
}

/// Three tongues of flame with a bright heart, over a dark hearth.
fn fire(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    for ([_][3]i32{ .{ 15, 11, 5 }, .{ 9, 18, 2 }, .{ 22, 16, 2 } }, 0..) |tongue, i| {
        const cx, const top, const half = tongue;
        if (y < top) continue;
        const down = @as(f32, @floatFromInt(y - top)) / @as(f32, @floatFromInt(27 - top));
        // narrow at the top, widest two thirds down
        const wide = @as(f32, @floatFromInt(half)) * @sin(@min(down * down * 0.8 + 0.05, 1) * std.math.pi);
        const off = @abs(@as(f32, @floatFromInt(x - cx)));
        if (off > @max(wide, 0.6)) continue;
        const heart = i == 0 and down > 0.5 and off < wide * 0.55;
        return .{
            .id = if (heart) 995 else 994,
            .color = if (heart) p.lamp_glow else p.ember,
            .bevel = false,
        };
    }
    return .{ .id = 993, .color = p.furnace_mouth, .bevel = false };
}

/// Poles at the edges, tied to two rails, and a brace across.
fn scaffoldFrame(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    const pole = x < 5 or x >= T - 5;
    const rail = y < 5 or y >= T - 5;
    if (pole and rail) return .{ .id = 1, .color = p.bark };
    if (pole) return .{ .id = if (x < 5) 2 else 3, .color = p.planks };
    if (rail) return .{ .id = if (y < 5) 4 else 5, .color = p.planks };
    if (@abs(x + y - (T - 1)) <= 3) return .{ .id = 6, .color = p.planks_dark };
    return clear;
}

/// Slats to stand on, between two poles.
fn scaffoldSlats(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    if (x < 4 or x >= T - 4) return .{ .id = if (x < 4) 1 else 2, .color = p.bark_light };
    const slat = @divFloor(y, 8);
    if (@mod(y, 8) == 7) return clear;
    return .{
        .id = @intCast(3 + slat),
        .color = if (@mod(slat, 2) == 0) p.planks else p.planks_dark,
    };
}

/// Leaves: pointed leaves over a dark canopy, with gaps for cutout rendering.
fn leaves(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const c = worley(seed, x, y, if (s.detail == 1) 4 else 3);
    const angle = hash(seed, c.id, 11) * std.math.pi;
    const u = c.dx * @cos(angle) + c.dy * @sin(angle);
    const v = -c.dx * @sin(angle) + c.dy * @cos(angle);
    const len: f32 = if (s.detail == 1) 5.5 else 7;
    const wide: f32 = if (s.detail == 1) 3.2 else 4.2;
    // a leaf: pointed at both ends
    const half = wide * (1 - (u / len) * (u / len));
    if (@abs(u) < len and @abs(v) < half) {
        // its midrib, a darker line inside the leaf
        const rib = @abs(v) < 0.5 and @abs(u) < len - 1.5 and s.detail == 1;
        const tone = if (hash(seed, c.id, 12) > 0.5) p.leaves else p.leaves_light;
        return .{ .id = cellId(c), .color = if (rib) mix(tone, p.leaves_dark, 0.6) else tone };
    }
    if (c.d1 > 6 and hash(seed, c.id, 13) < 0.55) return clear;
    return .{ .id = 1, .color = p.leaves_dark, .bevel = false };
}

/// Palm fronds: leaflets slanting off a midrib, with gaps between them.
fn fronds(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    if (x >= 15 and x <= 16) return .{ .id = 1, .color = p.palm };
    const side: i32 = if (x < 15) -1 else 1;
    const u = y + side * x;
    const leaflet = @divFloor(@mod(u, T), 8);
    if (@mod(u, 8) == 7 or hash(seed, leaflet * side, x) < 0.04) return clear;
    const id: u32 = @intCast(10 + leaflet * 2 + @intFromBool(side > 0));
    return .{ .id = id, .color = if (@mod(leaflet, 2) == 0) p.leaves else p.leaves_light };
}

/// Sandstone's side: layers of wind-laid sand, each its own tone, with gently waving
/// seams between them.
fn strata(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const fx: f32 = @floatFromInt(x);
    const v = @as(f32, @floatFromInt(y)) + 1.5 * @sin(fx * 2 * std.math.pi / Tf + 0.7);
    const height: f32 = if (s.detail == 1) 8 else 16;
    const layer: u32 = @intFromFloat(@mod(v, Tf) / height);
    // in the thicker layers, a few soft darker streaks of cross-bedding, without lines
    if (s.detail == 1 and layer % 2 == 0) {
        const streak = @mod(v + fx * 0.25, height);
        if (streak > 4 and streak < 5.2 and hash(seed, @divFloor(x, 8), @intCast(layer)) > 0.4) {
            return .{ .id = 10 + layer, .color = mix(p.sandstone, p.sandstone_dark, 0.5), .ink = false, .bevel = false };
        }
    }
    return .{ .id = 10 + layer, .color = if (layer % 2 == 0) p.sandstone else p.sandstone_dark };
}

/// Sandstone's top: a few large worn slabs.
fn slabs(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const c = worley(seed, x, y, if (s.detail == 1) 2 else 1);
    const tone = if (hash(seed, c.id, 3) > 0.5) p.sandstone else mix(p.sandstone, p.sandstone_dark, 0.4);
    if (s.detail == 1 and hash(seed, x, y) > 0.97) {
        return .{ .id = cellId(c), .color = p.sandstone_dark, .bevel = false };
    }
    return .{ .id = cellId(c), .color = tone };
}

/// Cactus: ribs down the stem, with tufts of spines along them.
fn cactusRibs(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const width: i32 = if (s.detail == 1) 8 else 16;
    const rib = @divFloor(x, width);
    const across = @mod(x, width);
    // spines: little pale crosses down the middle of each rib
    if (s.detail == 1 and across == @divFloor(width, 2)) {
        const at = @mod(y + rib * 5, 8);
        if (at == 3) return .{ .id = 900, .color = mix(p.sandstone, 0xffffff, 0.5), .bevel = false };
    }
    _ = seed;
    return .{ .id = @intCast(10 + rib), .color = if (@mod(rib, 2) == 0) p.cactus else mix(p.cactus, p.cactus_dark, 0.4) };
}

/// The cactus's end: the ribs meeting in a pale middle.
fn cactusEnd(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    const dx = @as(f32, @floatFromInt(x)) - 15.5;
    const dy = @as(f32, @floatFromInt(y)) - 15.5;
    if (dx * dx + dy * dy < 16) return .{ .id = 2, .color = mix(p.cactus, p.sandstone, 0.5) };
    const a = std.math.atan2(dy, dx);
    const ribs: f32 = if (s.detail == 1) 8 else 4;
    const sector: u32 = @intFromFloat(@mod(a / (2 * std.math.pi) * ribs + ribs, ribs));
    return .{ .id = 10 + sector, .color = if (sector % 2 == 0) p.cactus else p.cactus_dark };
}

/// Ice: big clear plates with pale cracks and frost along them.
fn ice(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const c = worley(seed, x, y, if (s.detail == 1) 3 else 2);
    const edge = c.d2 - c.d1;
    if (edge < 1.2) return .{ .id = 1, .color = p.ice_light, .alpha = 0xe0, .ink = false, .bevel = false };
    const frost = edge < 3.5 and s.detail == 1;
    return .{
        .id = cellId(c),
        .color = if (frost) mix(p.ice, p.ice_light, 0.5) else p.ice,
        .alpha = if (frost) 0xd0 else 0xb0,
        .ink = false,
    };
}

/// Mud: dark, flat and smeared, with a few still puddles that catch the light.
fn mud(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    if (s.detail == 0) return .{ .id = 1, .color = p.mud, .bevel = false };
    const c = worley(seed, x, y, 3);
    // a flat puddle, with a level streak of light across it
    const ex = c.dx * 0.5;
    const ey = c.dy * 1.1;
    if (hash(seed, c.id, 4) > 0.65 and ex * ex + ey * ey < 25) {
        const streak = @abs(ey + 1.8) < 0.6 and ex > -2.5 and ex < 0.5;
        return .{ .id = cellId(c), .color = if (streak) mix(p.water, p.ice_light, 0.6) else mix(p.mud_dark, p.water, 0.3), .bevel = false };
    }
    if (valueNoise(seed, x, y, 4, 4) > 0.6) return .{ .id = 2, .color = p.mud_dark, .ink = false, .bevel = false };
    return .{ .id = 1, .color = p.mud, .bevel = false };
}

/// Willow: long thin leaves hanging in strands, with gaps between the strands.
fn willowLeaves(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const width: i32 = if (s.detail == 1) 4 else 8;
    const strand = @divFloor(x, width);
    const offset: i32 = @intFromFloat(hash(seed, strand, 0) * Tf);
    const v = @mod(y + offset, T);
    const leaf = @divFloor(v, 8);
    if (@mod(x, width) == width - 1 or (@mod(v, 8) == 7 and hash(seed, strand, leaf + 1) > 0.5)) return clear;
    const id: u32 = @intCast(10 + strand * 4 + leaf);
    return .{ .id = id, .color = if (@mod(strand + leaf, 2) == 0) p.willow else p.willow_dark };
}

/// Dry grass: straw-colored tufts.
fn dryGrass(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    if (s.detail == 0) return .{ .id = 1, .color = p.dry_grass };
    const seed = classic.tileSeed(.dry_grass_top);
    const c = worley(seed, x, y, 3);
    return .{ .id = cellId(c), .color = if (hash(seed, c.id, 5) > 0.5) p.dry_grass else p.dry_grass_dark };
}

/// Acacia bark: rough grey plates in a net of fissures.
fn acaciaBark(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const c = worley(seed, x, y, if (s.detail == 1) 4 else 2);
    const tone = if (hash(seed, c.id, 6) > 0.5) p.acacia_bark else mix(p.acacia_bark, p.bark, 0.4);
    return .{ .id = cellId(c), .color = tone };
}

/// Acacia leaves: small round tufts of leaflets with wide gaps.
fn acaciaLeaves(s: *const Style, x: i32, y: i32, seed: u32) Px {
    const p = &s.palette;
    const c = worley(seed, x, y, if (s.detail == 1) 5 else 3);
    const r: f32 = if (s.detail == 1) 3.6 else 5;
    if (c.d1 < r) {
        const light = mix(p.leaves_light, p.dry_grass, 0.3);
        const tone = if (hash(seed, c.id, 14) > 0.5) mix(p.leaves, p.dry_grass, 0.25) else light;
        return .{ .id = cellId(c), .color = tone };
    }
    if (hash(seed, c.id, 15) < 0.6) return clear;
    return .{ .id = 1, .color = mix(p.leaves_dark, p.dry_grass_dark, 0.3), .bevel = false };
}

fn clay(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    const v = @as(f32, @floatFromInt(y)) + 1.5 * @sin(@as(f32, @floatFromInt(x)) * 2 * std.math.pi / Tf);
    const band: u32 = @intFromFloat(@mod(v, Tf) / 8);
    if (s.detail == 0) return .{ .id = 1, .color = p.clay, .bevel = false };
    const colors = [4]u24{ p.clay, p.clay_dark, p.clay_light, p.clay_dark };
    return .{ .id = band + 1, .color = colors[band], .bevel = false };
}

/// Boards 8 pixels tall, each cut once along its length, with a little grain.
fn planks(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    const seed = classic.tileSeed(.planks);
    const board = @divFloor(y, 8);
    const seam: i32 = @intFromFloat(hash(seed, board, 0) * Tf);
    const piece = @divFloor(@mod(x - seam, T), 16);
    const id: u32 = @intCast(board * 2 + piece + 1);
    const tone = if (hash(seed, board, piece + 1) > 0.5) p.planks else p.planks_dark;
    // grain: a darker streak along the board, not a line of its own
    const grain = s.detail == 1 and @mod(y, 8) == 4 and @mod(x - seam + board * 5, 16) > 9;
    return .{ .id = id, .color = if (grain) mix(tone, p.planks_dark, 0.7) else tone };
}

/// Seigaiha: rows of overlapping fans of concentric rings, the classic wave pattern.
fn water(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    const alpha = 0xb4;
    if (s.detail == 0) {
        // a plain surface with a few bright wave crests
        const v = @as(f32, @floatFromInt(y)) + 2 * @sin(@as(f32, @floatFromInt(x)) * 2 * std.math.pi / 16);
        if (@mod(v, 16) < 2.5) return .{ .id = 2, .color = p.water_light, .alpha = alpha, .bevel = false, .ink = false };
        return .{ .id = 1, .color = p.water, .alpha = alpha, .bevel = false };
    }
    // fans 32 wide in rows 8 apart, every other row shifted half a fan: light rings
    // drawn in the water's color, the fan's rim in ink
    const radius: f32 = 16;
    const fx = @as(f32, @floatFromInt(x)) + 0.5;
    const fy = @as(f32, @floatFromInt(y)) + 0.5;
    // the lowest row's fan that covers the pixel is drawn on top
    var row: i32 = 5;
    while (row >= -1) : (row -= 1) {
        const cy = @as(f32, @floatFromInt(row)) * 8;
        const shift: f32 = if (@mod(row, 2) == 0) 0 else 16;
        var col: i32 = -1;
        while (col <= 1) : (col += 1) {
            const cx = @as(f32, @floatFromInt(col)) * 32 + shift;
            const dx = fx - cx;
            const dy = fy - cy;
            if (dy > 0) continue;
            const d = @sqrt(dx * dx + dy * dy);
            if (d >= radius) continue;
            const fan: u32 = @intCast(@mod(row, 4) * 2 + @as(i32, @intFromBool(shift > 0)));
            const ring = @mod(d, 4);
            const color = if (d < 3) p.water_light else if (ring < 1.4) p.water_light else if (d > 12) p.water_dark else p.water;
            return .{ .id = 100 + fan, .color = color, .alpha = alpha, .bevel = false };
        }
    }
    return .{ .id = 1, .color = p.water, .alpha = alpha, .bevel = false };
}

fn glass(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    if (x < 2 or y < 2 or x >= T - 2 or y >= T - 2) return .{ .id = 1, .color = p.metal };
    const d = x - y;
    if ((d >= 5 and d <= 7 and x > 8 and x < 18) or (d >= -12 and d <= -11 and x > 12 and x < 19)) {
        return .{ .id = 2, .color = 0xffffff, .alpha = 0xb0, .ink = false, .bevel = false };
    }
    return .{ .id = 3, .color = p.glass, .alpha = 0x30, .ink = false, .bevel = false };
}

/// A paper lantern: glowing panes in a wooden lattice, brightest in the middle.
fn lamp(s: *const Style, x: i32, y: i32) Px {
    const p = &s.palette;
    if (x < 3 or y < 3 or x >= T - 3 or y >= T - 3) return .{ .id = 1, .color = p.frame };
    const bar = (x >= 15 and x <= 16) or (s.detail == 1 and ((y >= 11 and y <= 12) or (y >= 19 and y <= 20)));
    if (bar) return .{ .id = 2, .color = p.frame };
    const dx = @as(f32, @floatFromInt(x)) - 15.5;
    const dy = @as(f32, @floatFromInt(y)) - 15.5;
    const glow = dx * dx + dy * dy < 7.5 * 7.5;
    const pane: u32 = @intCast(@intFromBool(x > 16) + 2 * @divFloor(y, 11));
    return .{
        .id = 10 + pane,
        .color = if (glow) p.lamp_glow else p.lamp,
        .bevel = false,
        .ink = true,
    };
}

/// Gems in the rock: cut stones with four facets and a white glint; coal as lumps.
fn ore(s: *const Style, x: i32, y: i32, seed: u32, host: Px, gem: u24, lumps: bool) Px {
    const c = worley(seed, x, y, if (s.detail == 1) 3 else 2);
    if (hash(seed, c.id, 21) < 0.35) return host;
    const r: f32 = if (s.detail == 1) 6.5 else 8;
    const id = 500 + cellId(c) * 4;
    if (lumps) {
        if (c.d1 > r - 2) return host;
        return .{ .id = id, .color = gem };
    }
    if (@abs(c.dx) + @abs(c.dy) > r) return host;
    // one shape, so no lines between its facets: they differ only in tone
    if (@abs(c.dx + 2) < 0.8 and @abs(c.dy + 2) < 0.8) return .{ .id = id, .color = 0xffffff, .bevel = false };
    const facet: u32 = @as(u32, @intFromBool(c.dx > 0)) + 2 * @as(u32, @intFromBool(c.dy > 0));
    const tones = [4]u24{
        mix(gem, 0xffffff, 0.45),
        gem,
        gem,
        mix(gem, 0x000000, 0.35),
    };
    return .{ .id = id, .color = tones[facet], .bevel = false };
}

const Cell = struct {
    id: i32,
    /// distance to the nearest point and to the second-nearest
    d1: f32,
    d2: f32,
    /// from the nearest point to the pixel
    dx: f32,
    dy: f32,
};

fn cellId(c: Cell) u32 {
    return @intCast(1000 + c.id);
}

/// Worley cells from one jittered point per square of a `grid`×`grid` layout,
/// repeating every tile.
fn worley(seed: u32, x: i32, y: i32, grid: i32) Cell {
    const px = @as(f32, @floatFromInt(x)) + 0.5;
    const py = @as(f32, @floatFromInt(y)) + 0.5;
    const step = Tf / @as(f32, @floatFromInt(grid));
    var best: Cell = .{
        .id = 0,
        .d1 = std.math.inf(f32),
        .d2 = std.math.inf(f32),
        .dx = 0,
        .dy = 0,
    };
    var i: i32 = 0;
    while (i < grid * grid) : (i += 1) {
        const cx = (@as(f32, @floatFromInt(@mod(i, grid))) + 0.2 + 0.6 * hash(seed, i, 100)) * step;
        const cy = (@as(f32, @floatFromInt(@divFloor(i, grid))) + 0.2 + 0.6 * hash(seed, i, 200)) * step;
        var dx = px - cx;
        var dy = py - cy;
        // nearest wrapped copy
        if (dx > Tf / 2) dx -= Tf else if (dx < -Tf / 2) dx += Tf;
        if (dy > Tf / 2) dy -= Tf else if (dy < -Tf / 2) dy += Tf;
        const d = @sqrt(dx * dx + dy * dy);
        if (d < best.d1) {
            best.d2 = best.d1;
            best.d1 = d;
            best.id = i;
            best.dx = dx;
            best.dy = dy;
        } else if (d < best.d2) best.d2 = d;
    }
    return best;
}

pub fn channel(c: u24, i: u5) f32 {
    return @floatFromInt((c >> (16 - i * 8)) & 0xff);
}

fn pack(r: f32, g: f32, b: f32) u24 {
    const cr: u24 = @intFromFloat(std.math.clamp(@round(r), 0, 255));
    const cg: u24 = @intFromFloat(std.math.clamp(@round(g), 0, 255));
    const cb: u24 = @intFromFloat(std.math.clamp(@round(b), 0, 255));
    return cr << 16 | cg << 8 | cb;
}

pub fn mix(a: u24, b: u24, t: f32) u24 {
    return pack(
        std.math.lerp(channel(a, 0), channel(b, 0), t),
        std.math.lerp(channel(a, 1), channel(b, 1), t),
        std.math.lerp(channel(a, 2), channel(b, 2), t),
    );
}

pub fn scale(c: u24, f: f32) u24 {
    return pack(channel(c, 0) * f, channel(c, 1) * f, channel(c, 2) * f);
}

/// `c`, a classic color packed R in the low byte, as 0xRRGGBB with its saturation
/// scaled by `amount`.
fn vivid(c: u24, amount: f32) u24 {
    const r: f32 = @floatFromInt(c & 0xff);
    const g: f32 = @floatFromInt((c >> 8) & 0xff);
    const b: f32 = @floatFromInt(c >> 16);
    const grey = 0.3 * r + 0.59 * g + 0.11 * b;
    return pack(
        grey + (r - grey) * amount,
        grey + (g - grey) * amount,
        grey + (b - grey) * amount,
    );
}

pub fn rgba(c: u24, a: u8) Rgba {
    return .{ @truncate(c >> 16), @truncate(c >> 8), @truncate(c), a };
}

test "every style paints every tile, and block tiles have no holes but the cutout blocks'" {
    var out: [tile_size * tile_size]Rgba = undefined;
    for (&styles) |*style| {
        for (0..Tile.count) |t| {
            const tile: Tile = @fromBackingInt(@intCast(t));
            paintTile(style, tile, &out);
            if (isIcon(tile) or isCrack(tile)) continue;
            switch (tile) {
                .leaves, .palm_fronds, .willow_leaves, .acacia_leaves, .water, .glass, .ice => continue,
                .scaffold_side, .scaffold_top => continue,
                else => {},
            }
            for (out) |px| try std.testing.expectEqual(0xff, px[3]);
        }
    }
}
