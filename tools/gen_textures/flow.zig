//! The flowing ink pack (ukiyo_e): Japanese tattoo and woodblock-print motifs drawn
//! with curves instead of on the pixel grid, in tiles that span several blocks.
//!
//! Most block tiles (`spans`) cover `span`×`span` blocks per repeat, so waves, boulders
//! and wood grain run on across block edges (voxel.vert divides their texture
//! coordinates by the pack's span). The rest, which must line up with each block
//! (a grass side's fringe, a furnace's mouth, icons, cracks), are drawn per block in the
//! same size of layer.
//!
//! A painter (`paint`) gives every point, in floats, a `Shape`: a flat color, and how far
//! the point is from the shape's edge (`Shape.d`). Signed distances let `render` draw
//! brush lines of varying width along the edges and cel-shaded bands that follow the
//! curves. Each pixel averages `ss`×`ss` samples, so curves are smooth.
//!
//! Painters work in design pixels, `ink.tile_size` (32) to a block, on a canvas that
//! repeats every `Ctx.period` design pixels: `tile_size` for spanning tiles, one block
//! for the others, which are drawn `span` times larger.

const std = @import("std");
const block = @import("block");
const classic = @import("classic.zig");
const ink = @import("ink.zig");

const Tile = block.Tile;
const Rgba = classic.Rgba;
const Style = ink.Style;
const hash = classic.hash;
const mix = ink.mix;

/// blocks a spanning tile covers along each axis
pub const span = 4;
/// design pixels to a block, as the other ink packs
const block_px = ink.tile_size;
/// pixels across a layer
pub const tile_size = block_px * span;
/// samples per pixel along each axis
const ss = 4;
/// `Shape`s for `paintTile` to draw a tile in: one per sample
pub const scratch_len = (tile_size * ss) * (tile_size * ss);

const V = @Vector(2, f32);
const inf = std.math.inf(f32);
const pi = std.math.pi;

/// Whether `tile` spans `span` blocks in this pack.
pub fn spans(tile: Tile) bool {
    return switch (tile) {
        .grass_top,
        .dirt,
        .stone,
        .sand,
        .gravel,
        .snow,
        .log_side,
        .leaves,
        .clay,
        .cobblestone,
        .planks,
        .water,
        .deepstone,
        .bedrock,
        .coal_ore,
        .iron_ore,
        .gold_ore,
        .crystal_ore,
        .sandstone_side,
        .sandstone_top,
        .ice,
        .mud,
        .dry_grass_top,
        => true,
        else => false,
    };
}

/// texture_pack.Style.spanning: `spans` as bits by layer.
pub fn spanningMask() [8]u32 {
    var mask: [8]u32 = @splat(0);
    for (0..Tile.count) |t| {
        if (spans(@fromBackingInt(@intCast(t)))) mask[t / 32] |= @as(u32, 1) << @intCast(t % 32);
    }
    return mask;
}

/// What a point belongs to, as a painter sees it.
pub const Shape = struct {
    /// the shape; 0 is clear
    id: u32,
    color: u24 = 0,
    alpha: u8 = 0xff,
    /// distance in design pixels to the shape's edge, where its outline is drawn
    /// (inf: it has none)
    d: f32 = inf,
    /// an ink line along the edge
    ink: bool = true,
    /// light and shadow bands along the edge
    bevel: bool = true,
    /// below 0: inside an ink stroke drawn within the shape
    stroke: f32 = inf,
    /// below 0: inside a stroke of `mark_color` within the shape (no line around it)
    mark: f32 = inf,
    mark_color: u24 = 0,
};

const clear: Shape = .{ .id = 0 };

/// `top` where it is, else `under`, whose edge then also runs along `top`'s.
fn over(top: Shape, under: Shape) Shape {
    if (top.d > 0) return top;
    var u = under;
    u.d = @min(u.d, -top.d);
    return u;
}

const Ctx = struct {
    s: *const Style,
    tile: Tile,
    /// the canvas repeats every `period` design pixels, both ways
    period: f32,
};

/// Paints `tile` in `style` into `out`, using `scratch` (`scratch_len` long).
pub fn paintTile(
    scratch: []Shape,
    style: *const Style,
    tile: Tile,
    out: *[tile_size * tile_size]Rgba,
) void {
    if (spans(tile)) return render(scratch, .{ .s = style, .tile = tile, .period = tile_size }, out);
    switch (tile) {
        .grass_side, .snow_side, .dry_grass_side => return render(
            scratch,
            .{ .s = style, .tile = tile, .period = block_px },
            out,
        ),
        else => {},
    }
    // the other ink packs' tile, each pixel `span`×`span`, so it is as sharp as the rest
    var small: [block_px * block_px]Rgba = undefined;
    ink.paintTile(style, tile, &small);
    for (0..tile_size) |y| for (0..tile_size) |x| {
        out[y * tile_size + x] = small[(y / span) * block_px + x / span];
    };
}

/// Draws the shapes `paint` gives across the canvas into `out`: brush lines along their
/// edges, cel-shaded bands inside them, then paper grain.
fn render(scratch: []Shape, c: Ctx, out: *[tile_size * tile_size]Rgba) void {
    const g = tile_size * ss;
    std.debug.assert(scratch.len >= g * g);
    // design pixels per sample
    const h = c.period / @as(f32, @floatFromInt(g));
    for (0..g) |y| for (0..g) |x| {
        scratch[y * g + x] = paint(c, samplePos(x, y, h));
    };

    const s = c.s;
    const seed = classic.tileSeed(c.tile);
    const line = 0.9 + 0.7 * @as(f32, @floatFromInt(s.line));
    for (0..tile_size) |oy| for (0..tile_size) |ox| {
        var acc: [3]f32 = .{ 0, 0, 0 };
        var alpha: f32 = 0;
        for (0..ss) |sy| for (0..ss) |sx| {
            const x = ox * ss + sx;
            const y = oy * ss + sy;
            const sh = scratch[y * g + x];
            if (sh.id == 0) continue;
            const color, const a = shadeSample(s, scratch, g, x, y, h, c.period, seed, line);
            for (&acc, 0..) |*v, i| v.* += ink.channel(color, @intCast(i)) * a;
            alpha += a;
        };
        const dst = &out[oy * tile_size + ox];
        if (alpha == 0) {
            dst.* = .{ 0, 0, 0, 0 };
            continue;
        }
        var color = pack(acc[0] / alpha, acc[1] / alpha, acc[2] / alpha);
        if (s.grain > 0) {
            // grain by design pixel, as the paper of the other ink packs
            const design = c.period / @as(f32, tile_size);
            const gx: i32 = @intFromFloat(@floor((@as(f32, @floatFromInt(ox)) + 0.5) * design));
            const gy: i32 = @intFromFloat(@floor((@as(f32, @floatFromInt(oy)) + 0.5) * design));
            color = ink.scale(color, 1 + s.grain * (2 * hash(0x27d4eb2f, gx, gy) - 1));
        }
        const samples: f32 = ss * ss;
        dst.* = ink.rgba(color, @intFromFloat(@round(alpha / samples)));
    };
}

fn samplePos(x: usize, y: usize, h: f32) V {
    return .{
        (@as(f32, @floatFromInt(x)) + 0.5) * h,
        (@as(f32, @floatFromInt(y)) + 0.5) * h,
    };
}

/// The color and alpha of the sample at `x`, `y` of the `g`×`g` grid `grid`.
fn shadeSample(
    s: *const Style,
    grid: []const Shape,
    g: usize,
    x: usize,
    y: usize,
    h: f32,
    period: f32,
    seed: u32,
    line: f32,
) struct { u24, f32 } {
    const sh = grid[y * g + x];
    const at = struct {
        fn f(gr: []const Shape, n: usize, id: u32, ax: usize, ay: usize) ?f32 {
            const o = gr[ay * n + ax];
            return if (o.id == id and std.math.isFinite(o.d)) o.d else null;
        }
    }.f;
    // the edge's outward normal, from how `d` changes around the sample
    var normal: V = .{ 0, 0 };
    if (std.math.isFinite(sh.d)) {
        const gx = slope(
            at(grid, g, sh.id, (x + g - 1) % g, y),
            sh.d,
            at(grid, g, sh.id, (x + 1) % g, y),
            h,
        );
        const gy = slope(
            at(grid, g, sh.id, x, (y + g - 1) % g),
            sh.d,
            at(grid, g, sh.id, x, (y + 1) % g),
            h,
        );
        const l = @sqrt(gx * gx + gy * gy);
        if (l > 1e-4) normal = .{ -gx / l, -gy / l };
    }
    const p = samplePos(x, y, h);
    // a brush's pressure wanders along the line, and it bears down on the edges facing
    // away from the light, as tattoo outlines do
    const pressure = 0.7 + 0.8 * pnoise(seed ^ 0x2545f491, p, period, 20);
    const away = @max(0, (normal[0] + normal[1]) * std.math.sqrt1_2);
    const half = 0.5 * line * pressure * (1 + 0.6 * away);
    var a: f32 = @floatFromInt(sh.alpha);
    if ((sh.ink and sh.d < half) or sh.stroke < 0) {
        return .{ s.ink, @max(a, 0xe0) };
    }
    var color = if (sh.mark < 0) sh.mark_color else sh.color;
    if (sh.bevel and sh.d < half + 3.5) {
        const facing = -(normal[0] + normal[1]) * std.math.sqrt1_2;
        if (facing > 0.3) {
            color = mix(color, s.highlight_tint, s.highlight);
        } else if (facing < -0.3) {
            color = mix(color, s.shadow_tint, s.shadow);
        }
    }
    a = @min(a, 255);
    return .{ color, a };
}

/// d/dx of a value `here`, from its neighbors `before` and `after` a step `h` away, either
/// of which may be missing.
fn slope(before: ?f32, here: f32, after: ?f32, h: f32) f32 {
    if (before) |b| {
        if (after) |a| return (a - b) / (2 * h);
        return (here - b) / h;
    }
    if (after) |a| return (a - here) / h;
    return 0;
}

/// The shape at `p` of the tile `c.tile`.
fn paint(c: Ctx, p: V) Shape {
    const s = c.s;
    const pal = &s.palette;
    const seed = classic.tileSeed(c.tile);
    return switch (c.tile) {
        .grass_top => grass(c, p),
        .grass_side => fringe(c, p, .{ .id = 1, .color = pal.grass, .bevel = false }, dirt(c, p, 20)),
        .dirt => dirt(c, p, -inf),
        .snow => snow(c, p),
        .snow_side => fringe(c, p, .{ .id = 1, .color = pal.snow, .bevel = false }, dirt(c, p, 20)),
        .stone => stone(c, p),
        .deepstone => deepstone(c, p),
        .bedrock => rocks(c, p, seed, 18, .{ pal.bedrock[0], pal.bedrock[1], pal.bedrock[2] }, false),
        .cobblestone => pebbles(c, p, seed, 15, 1.3, .{ pal.stone, mix(pal.stone, pal.stone_dark, 0.5), pal.stone }, pal.stone_dark),
        .gravel => pebbles(c, p, seed, 8, 0.9, pal.gravel, pal.gravel[1]),
        .coal_ore => ore(c, p, stone(c, p), pal.coal, true),
        .iron_ore => ore(c, p, stone(c, p), pal.iron, false),
        .gold_ore => ore(c, p, deepstone(c, p), pal.gold, false),
        .crystal_ore => ore(c, p, deepstone(c, p), pal.crystal, false),
        .sand => sand(c, p),
        .clay => clay(c, p),
        .log_side => bark(c, p),
        .planks => planks(c, p),
        .leaves => leaves(c, p),
        .water => water(c, p),
        .sandstone_side => sandstoneLayers(c, p),
        .sandstone_top => slabs(c, p),
        .ice => ice(c, p),
        .mud => mud(c, p),
        .dry_grass_top => dryGrass(c, p),
        .dry_grass_side => fringe(c, p, .{ .id = 1, .color = pal.dry_grass, .bevel = false }, dirt(c, p, 20)),
        else => .{ .id = 1, .color = 0xff00ff },
    };
}

fn stone(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    return rocks(c, p, classic.tileSeed(.stone), 40, .{ pal.stone, pal.stone_dark, pal.stone }, true);
}

fn deepstone(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    return rocks(c, p, classic.tileSeed(.deepstone), 30, .{ pal.deep, pal.deep_dark, pal.deep }, true);
}

/// Boulders: rounded cells about `cell` across, each in one of `tones`. With `arcs`, a
/// contour or two inside each, along its shadowed side, as in irezumi rock work.
fn rocks(c: Ctx, p: V, seed: u32, cell: f32, tones: [3]u24, arcs: bool) Shape {
    const q = warp(seed ^ 0x68e31da4, p, c.period, 40, 4);
    const cl = voronoi(seed, q, c.period, cell, 2.5);
    const tone: usize = @intFromFloat(@min(2, hash(seed, @bitCast(cl.id), 7) * 3));
    var sh: Shape = .{ .id = 1000 + cl.id, .color = tones[tone], .d = cl.border };
    if (arcs and cl.r > 1e-3) {
        const side = (cl.off[0] + cl.off[1]) * std.math.sqrt1_2 / cl.r;
        // tapering to nothing at both ends
        const t = std.math.clamp((side - 0.15) / 0.55, 0, 1);
        if (t > 0) {
            sh.stroke = @abs(cl.border - 5) - 0.8 * t;
            const t2 = std.math.clamp((side - 0.45) / 0.4, 0, 1);
            if (t2 > 0 and cell > 25) sh.stroke = @min(sh.stroke, @abs(cl.border - 9.5) - 0.6 * t2);
        }
    }
    return sh;
}

/// Rounded stones `cell` across with mortar `gap` wide between them.
fn pebbles(c: Ctx, p: V, seed: u32, cell: f32, gap: f32, tones: [3]u24, mortar: u24) Shape {
    const q = warp(seed ^ 0x3c6ef372, p, c.period, 32, 2.5);
    const cl = voronoi(seed, q, c.period, cell, 2.5);
    if (cl.border < gap) return .{ .id = 1, .color = mortar, .ink = false, .bevel = false };
    const tone: usize = @intFromFloat(@min(2, hash(seed, @bitCast(cl.id), 2) * 3));
    return .{ .id = 1000 + cl.id, .color = tones[tone], .d = cl.border - gap };
}

/// Gems in the rock `host`: one cluster in every block, cut stones with facets and a
/// glint, or coal as lumps.
fn ore(c: Ctx, p: V, host: Shape, gem: u24, lumps: bool) Shape {
    const seed = classic.tileSeed(c.tile);
    const n = count(c.period, block_px);
    const bx: i32 = @intFromFloat(@floor(p[0] / block_px));
    const by: i32 = @intFromFloat(@floor(p[1] / block_px));
    const cell: i32 = @mod(by, n) * n + @mod(bx, n);
    const corner: V = .{ @floatFromInt(bx * block_px), @floatFromInt(by * block_px) };
    const center = corner + V{
        16 + 8 * (hash(seed, cell, 1) - 0.5),
        16 + 8 * (hash(seed, cell, 2) - 0.5),
    };
    const turn = hash(seed, cell, 3) * 2 * pi;
    const small = center + V{ 8.5 * @cos(turn), 8.5 * @sin(turn) };
    var result = host;
    for ([_]V{ small, center }, [_]f32{ 3.8, 6.5 }, 0..) |at, r, i| {
        const v = p - at;
        const id: u32 = @intCast(500 + cell * 2 + @as(i32, @intCast(i)));
        var sh: Shape = if (lumps) blk: {
            const wobble = 1.2 * (pnoise(seed, p, c.period, 6) - 0.5);
            break :blk .{ .id = id, .color = gem, .d = r + wobble - length(v) };
        } else blk: {
            // a rounded diamond in four facets that differ only in tone
            const facet: usize = @as(usize, @intFromBool(v[0] > 0)) + 2 * @as(usize, @intFromBool(v[1] > 0));
            const tones = [4]u24{ mix(gem, 0xffffff, 0.45), gem, gem, mix(gem, 0x000000, 0.35) };
            break :blk .{
                .id = id,
                .color = tones[facet],
                .d = (r - (@abs(v[0]) + @abs(v[1]))) * std.math.sqrt1_2 + 0.6,
                .bevel = false,
            };
        };
        sh.mark = length(v - V{ -0.3 * r, -0.3 * r }) - 0.2 * r;
        sh.mark_color = if (lumps) mix(gem, 0xffffff, 0.35) else 0xffffff;
        result = over(sh, result);
    }
    return result;
}

/// Wind-swept grass: soft patches in two greens under short curved brush strokes that
/// all lean along the wind, which turns slowly across the ground.
fn grass(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.grass_top);
    const patch = pnoise(seed ^ 0x1b873593, warp(seed, p, c.period, 40, 6), c.period, 22);
    const tone = if (patch > 0.5) pal.grass else pal.grass_dark;
    var sh: Shape = .{ .id = 1, .color = tone, .ink = false, .bevel = false };
    const n = count(c.period, 9);
    const step = c.period / @as(f32, @floatFromInt(n));
    const gx: i32 = @intFromFloat(@floor(p[0] / step));
    const gy: i32 = @intFromFloat(@floor(p[1] / step));
    var dy: i32 = -1;
    while (dy <= 1) : (dy += 1) {
        var dx: i32 = -1;
        while (dx <= 1) : (dx += 1) {
            const cx = gx + dx;
            const cy = gy + dy;
            const id: i32 = @mod(cy, n) * n + @mod(cx, n);
            const at = (V{ @floatFromInt(cx), @floatFromInt(cy) } + V{
                0.1 + 0.8 * hash(seed, id, 100),
                0.1 + 0.8 * hash(seed, id, 200),
            }) * splat(step);
            const angle = 0.6 + 1.2 * pi * pnoise(seed ^ 0x2c1b3c6d, at, c.period, 56) + 0.35 * hash(seed, id, 11);
            const dir = V{ @cos(angle), @sin(angle) };
            const v = p - at;
            const len: f32 = 4 + 2.5 * hash(seed, id, 12);
            const u = dot(v, dir);
            if (@abs(u) >= len) continue;
            // curving to one side like a blade in the wind, thickest in its middle
            const w = dot(v, V{ -dir[1], dir[0] }) - 0.22 * u * u / len;
            const half = 0.85 * (1 - (u / len) * (u / len));
            sh.mark = @min(sh.mark, @abs(w) - half);
        }
    }
    sh.mark_color = mix(pal.grass_dark, 0x000000, 0.3);
    return sh;
}

/// Earth in wavy strata, split by broken lines, with rounded pebbles.
fn dirt(c: Ctx, p: V, stones_below: f32) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.dirt);
    const q = warp(seed ^ 0x85ebca6b, p, c.period, 40, 5);
    const band_h = fit(c.period, 12);
    const v = q[1] / band_h;
    const f = v - @floor(v);
    const band = @mod(@as(i32, @intFromFloat(@floor(v))), count(c.period, 12));
    var strata: Shape = .{
        .id = 1,
        .color = if (hash(seed, band, 9) > 0.5) pal.dirt else mix(pal.dirt, pal.dirt_dark, 0.4),
        .ink = false,
        .bevel = false,
    };
    // broken: the line's width wanders, and where it falls below nothing is drawn
    const half = 1.2 * pnoise(seed ^ 0xc2b2ae35, p, c.period, 16) - 0.35;
    strata.mark = @min(f, 1 - f) * band_h - half;
    strata.mark_color = pal.dirt_dark;
    const cl = voronoi(seed, p, c.period, 13, 0);
    if (p[1] - cl.off[1] > stones_below and hash(seed, @bitCast(cl.id), 3) > 0.62) {
        const r = 2.4 + 2 * hash(seed, @bitCast(cl.id), 4);
        return over(.{ .id = 2000 + cl.id, .color = pal.dirt_dark, .d = r - cl.r }, strata);
    }
    return strata;
}

/// Bands of colored clay in gentle waves.
fn clay(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.clay);
    const q = warp(seed, p, c.period, 48, 4);
    const band_h = fit(c.period, 8);
    const v = (q[1] + 3 * @sin(q[0] * 2 * pi / c.period)) / band_h;
    const f = v - @floor(v);
    // bands repeat in fours, so their number across the canvas is a multiple of four
    const band: u32 = @intCast(@mod(@as(i32, @intFromFloat(@floor(v))), count(c.period, 8)));
    const colors = [4]u24{ pal.clay, pal.clay_dark, pal.clay_light, pal.clay_dark };
    return .{ .id = 1 + band, .color = colors[band % 4], .d = @min(f, 1 - f) * band_h, .bevel = false };
}

/// Wind ripples in tapering strokes, and a few grains.
fn sand(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.sand);
    const q = warp(seed, p, c.period, 40, 4);
    const gap = fit(c.period, 10);
    const v = (q[1] + 3 * @sin(q[0] * 4 * pi / c.period)) / gap;
    const f = v - @floor(v);
    const half = 1.5 * pnoise(seed ^ 0x9e3779b9, p, c.period, 24) - 0.45;
    var sh: Shape = .{ .id = 1, .color = pal.sand, .ink = false, .bevel = false };
    sh.mark = @min(f, 1 - f) * gap - half;
    const cl = voronoi(seed ^ 0x51ed27, p, c.period, 7, 0);
    if (hash(seed, @bitCast(cl.id), 8) > 0.8) sh.mark = @min(sh.mark, cl.r - 0.6);
    sh.mark_color = pal.sand_dark;
    return sh;
}

/// Snow with kumo: scalloped scroll clouds in blue shade, curling at one end.
fn snow(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.snow);
    const base: Shape = .{ .id = 1, .color = pal.snow, .ink = false, .bevel = false };
    const row_h = fit(c.period, 42);
    const rows: i32 = @intFromFloat(@round(c.period / row_h));
    const k: i32 = @intFromFloat(@floor(p[1] / row_h));
    const row = @mod(k, rows);
    const yc = (@as(f32, @floatFromInt(k)) + 0.55) * row_h;
    const len = c.period * (0.5 + 0.2 * hash(seed, row, 1));
    const start = c.period * hash(seed, row, 2);
    // along the cloud, from its start
    const x = @mod(p[0] - start, c.period);
    const y = p[1] - yc;
    // a flat underside, scallops along the top
    var d = @min(@min(x - 5, len - x), @min(y + 2, 9 - y));
    const lobes: i32 = @intFromFloat(@floor((len - 18) / 13));
    var i: i32 = 0;
    while (i <= lobes) : (i += 1) {
        const cx = 9 + @as(f32, @floatFromInt(i)) * 13;
        const r = 7.5 + 4 * hash(seed, row * 16 + i, 3);
        d = @max(d, r - length(V{ x - cx, y }));
    }
    const curl_at = V{ len - 5, 1 };
    d = @max(d, 9 - length(V{ x, y } - curl_at));
    // the clouds pass across the canvas's edge too
    d = @max(d, 9 - length(V{ x - c.period, y } - curl_at));
    var cloud: Shape = .{ .id = 10 + @as(u32, @intCast(row)), .color = pal.snow_shade, .d = d, .bevel = false };
    cloud.stroke = spiral(V{ x, y } - curl_at, 2.6, 2.2) - 0.6;
    return over(cloud, base);
}

/// Sandstone's side: long layers cut by the wind, each of its own height, their seams
/// drawn as ink; in some, faint slanting cross-beds, and here and there a hollow the
/// wind scooped out.
fn sandstoneLayers(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.sandstone_side);
    const q = warp(seed, p, c.period, 64, 3);
    const band_h = fit(c.period, 16);
    const v = (q[1] + 2 * @sin(q[0] * 2 * pi / c.period)) / band_h;
    const f = v - @floor(v);
    const band = @mod(@as(i32, @intFromFloat(@floor(v))), count(c.period, 16));
    const tone = hash(seed, band, 1);
    var sh: Shape = .{
        .id = 1 + @as(u32, @intCast(band)),
        .color = if (tone > 0.6) pal.sandstone else if (tone > 0.25) mix(pal.sandstone, pal.sandstone_dark, 0.45) else pal.sandstone_dark,
        .d = @min(f, 1 - f) * band_h,
        .bevel = false,
    };
    if (hash(seed, band, 2) > 0.55) {
        // cross-bedding: thin broken strokes slanting along the band
        const gap: f32 = 6;
        const u = @mod(q[0] * 0.45 + q[1], gap);
        const half = 1.1 * pnoise(seed ^ 0x2545f491, p, c.period, 20) - 0.6;
        sh.mark = @min(u, gap - u) - half;
        sh.mark_color = mix(sh.color, pal.sandstone_dark, 0.6);
    }
    // a few hollows: dark almond shapes in the middle of a band
    const cl = voronoi(seed ^ 0x68e31da4, p, c.period, 40, 0);
    if (hash(seed, @bitCast(cl.id), 3) > 0.7) {
        const e = cl.off * V{ 0.4, 1.2 };
        const r = 2.5 + 1.5 * hash(seed, @bitCast(cl.id), 4);
        if (length(e) < r) return .{ .id = 900 + cl.id, .color = pal.sandstone_dark, .d = r - length(e), .bevel = false };
    }
    return sh;
}

/// Sandstone's top: a few broad slabs with thin cracks between them, mostly empty.
fn slabs(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.sandstone_top);
    const q = warp(seed, p, c.period, 48, 5);
    const cl = voronoi(seed, q, c.period, 64, 0);
    const tone = hash(seed, @bitCast(cl.id), 1);
    var sh: Shape = .{
        .id = 1,
        .color = if (tone > 0.5) pal.sandstone else mix(pal.sandstone, pal.sandstone_dark, 0.2),
        .ink = false,
        .bevel = false,
    };
    // thin cracks between the slabs, fading in and out
    const strength = pnoise(seed ^ 0x9e3779b9, p, c.period, 24);
    if (strength > 0.3) sh.stroke = cl.border - 0.5 * (strength - 0.3) / 0.7 - 0.1;
    // grains, sparse
    const g = voronoi(seed ^ 0x51ed27, p, c.period, 9, 0);
    if (hash(seed, @bitCast(g.id), 8) > 0.85) {
        sh.mark = g.r - 0.7;
        sh.mark_color = pal.sandstone_dark;
    }
    return sh;
}

/// Ice: clear and mostly empty, crossed by a few long fracture lines with frost along them.
fn ice(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.ice);
    const alpha = 0xb8;
    const q = warp(seed, p, c.period, 64, 6);
    const cl = voronoi(seed, q, c.period, 56, 0);
    var sh: Shape = .{ .id = 1, .color = pal.ice, .alpha = alpha, .ink = false, .bevel = false };
    // the cracks fade in and out along their length, so they read as fractures, not tiles
    const strength = pnoise(seed ^ 0x9e3779b9, p, c.period, 28);
    if (strength > 0.35) sh.stroke = cl.border - 0.55 * (strength - 0.35) / 0.65 - 0.15;
    // frost along them
    const frost = 3.5 * strength;
    if (cl.border < frost) {
        sh.mark = cl.border - frost;
        sh.mark_color = pal.ice_light;
    }
    return sh;
}

/// Mud: flat and dark, with a few still puddles, each with a ripple or two.
fn mud(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.mud);
    const q = warp(seed, p, c.period, 40, 5);
    const patch = pnoise(seed ^ 0x1b873593, q, c.period, 26);
    const base: Shape = .{
        .id = 1,
        .color = if (patch > 0.55) pal.mud_dark else pal.mud,
        .ink = false,
        .bevel = false,
    };
    const cl = voronoi(seed, q, c.period, 30, 0);
    if (hash(seed, @bitCast(cl.id), 1) < 0.6) return base;
    const e = cl.off * V{ 0.7, 1.1 };
    const r = 4 + 4 * hash(seed, @bitCast(cl.id), 2);
    const dist = length(e);
    if (dist >= r) return base;
    var pool: Shape = .{
        .id = 2000 + cl.id,
        .color = mix(pal.mud_dark, pal.water, 0.3),
        .d = r - dist,
        .bevel = false,
    };
    const ring = @mod(dist, 2.6);
    if (dist < r - 1.5) {
        pool.mark = @min(ring, 2.6 - ring) - 0.35;
        pool.mark_color = mix(pal.mud, pal.ice_light, 0.35);
    }
    return pool;
}

/// Dry grass: mostly quiet straw, with a few long strokes laid down by the wind.
fn dryGrass(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.dry_grass_top);
    const patch = pnoise(seed ^ 0x1b873593, warp(seed, p, c.period, 40, 6), c.period, 26);
    var sh: Shape = .{
        .id = 1,
        .color = if (patch > 0.55) pal.dry_grass_dark else pal.dry_grass,
        .ink = false,
        .bevel = false,
    };
    const n = count(c.period, 16);
    const step = c.period / @as(f32, @floatFromInt(n));
    const gx: i32 = @intFromFloat(@floor(p[0] / step));
    const gy: i32 = @intFromFloat(@floor(p[1] / step));
    var dy: i32 = -1;
    while (dy <= 1) : (dy += 1) {
        var dx: i32 = -1;
        while (dx <= 1) : (dx += 1) {
            const cx = gx + dx;
            const cy = gy + dy;
            const id: i32 = @mod(cy, n) * n + @mod(cx, n);
            if (hash(seed, id, 10) < 0.45) continue;
            const at = (V{ @floatFromInt(cx), @floatFromInt(cy) } + V{
                0.1 + 0.8 * hash(seed, id, 100),
                0.1 + 0.8 * hash(seed, id, 200),
            }) * splat(step);
            // all lean the same way, give or take
            const angle = 0.35 + 0.3 * pnoise(seed ^ 0x2c1b3c6d, at, c.period, 64) + 0.15 * hash(seed, id, 11);
            const dir = V{ @cos(angle), @sin(angle) };
            const v = p - at;
            const len: f32 = 9 + 5 * hash(seed, id, 12);
            const u = dot(v, dir);
            if (@abs(u) >= len) continue;
            const w = dot(v, V{ -dir[1], dir[0] }) - 0.15 * u * u / len;
            const half = 0.7 * (1 - (u / len) * (u / len));
            sh.mark = @min(sh.mark, @abs(w) - half);
        }
    }
    sh.mark_color = mix(pal.dry_grass_dark, 0x000000, 0.25);
    return sh;
}

/// A grass or snow top over the dirt of a side face, hanging down in rounded drips.
fn fringe(c: Ctx, p: V, top: Shape, below: Shape) Shape {
    const seed: u32 = 0x51ed27;
    const drip_w: f32 = 8;
    var d = 7 - p[1];
    const drips: i32 = @intFromFloat(@round(c.period / drip_w));
    var i: i32 = 0;
    while (i < drips) : (i += 1) {
        // a drop on a stalk, its length its own
        const r = 2.8 + 1.0 * hash(seed, i, 1);
        const cx = drip_w * (@as(f32, @floatFromInt(i)) + 0.5) + 1.5 * (hash(seed, i, 2) - 0.5);
        const bottom = 10 + 6 * hash(seed, i, 0);
        const x = wrap1(p[0] - cx, c.period);
        // distance to the stalk from the top down to the drop's middle
        const y = std.math.clamp(p[1], 2, bottom - r);
        const drop = r - length(V{ x, p[1] - y });
        d = smoothUnion(d, drop, 2.5);
    }
    if (d > 0) {
        var t = top;
        t.id +%= 5000;
        t.d = @min(t.d, d);
        return t;
    }
    var b = below;
    b.d = @min(b.d, -d);
    return b;
}

/// The union of two shapes, by their inside distances, with a fillet `k` wide.
fn smoothUnion(a: f32, b: f32, k: f32) f32 {
    const h = @max(k - @abs(a - b), 0) / k;
    return @max(a, b) + h * h * k * 0.25;
}

/// Bark: plates along grain that flows around knots, as water around stones.
fn bark(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.log_side);
    const q = warp(seed, p, c.period, 48, 2.5);
    const W = fit(c.period, 8);
    const psi = grain(seed, q, c.period, .vertical);
    // across the grain, in pixels: the stream function's spacing changes near knots
    const e: f32 = 0.5;
    const gx = (grain(seed, q + V{ e, 0 }, c.period, .vertical) - psi) / e;
    const gy = (grain(seed, q + V{ 0, e }, c.period, .vertical) - psi) / e;
    const stretch = @max(0.3, @sqrt(gx * gx + gy * gy));
    const v = psi / W;
    const f = v - @floor(v);
    const plates: i32 = @intFromFloat(@round(c.period / W));
    const plate = @mod(@as(i32, @intFromFloat(@floor(v))), plates);
    // each plate cracks across once, at its own height
    const crack_y = @mod(q[1] + hash(seed, plate, 0) * c.period, c.period / 2);
    const dy = @min(crack_y, c.period / 2 - crack_y);
    const piece: i32 = @intFromFloat(@floor(@mod(q[1] + hash(seed, plate, 0) * c.period, c.period) / (c.period / 2)));
    const tone = hash(seed, plate, 1);
    var sh: Shape = .{
        .id = @intCast(1 + plate * 2 + piece),
        .color = if (tone > 0.6) pal.bark_light else if (tone > 0.25) pal.bark else mix(pal.bark, pal.bark_light, 0.5),
        .d = @min(@min(f, 1 - f) * W / stretch, dy),
    };
    if (knot(seed, q, c.period)) |k| {
        const r = length(k.off);
        if (r < k.radius + 1) {
            sh = over(.{
                .id = 900 + k.index,
                .color = pal.bark_light,
                .d = k.radius + 1 - r,
                .stroke = @abs(r - 0.45 * k.radius) - 0.5,
                .bevel = false,
            }, sh);
        }
    }
    return sh;
}

/// Boards 8 pixels tall in pieces two blocks long, their grain flowing around knots.
fn planks(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.planks);
    const H: f32 = 8;
    const boards: i32 = @intFromFloat(@round(c.period / H));
    const board = @mod(@as(i32, @intFromFloat(@floor(p[1] / H))), boards);
    const fy = @mod(p[1], H);
    const piece_len = c.period / 2;
    const seam = hash(seed, board, 0) * c.period;
    const along = @mod(p[0] - seam, c.period);
    const piece: i32 = @intFromFloat(@floor(along / piece_len));
    const in_piece = @mod(along, piece_len);
    const tone = if (hash(seed, board, piece + 1) > 0.5) pal.planks else pal.planks_dark;
    var sh: Shape = .{
        .id = @intCast(1 + board * 2 + piece),
        .color = tone,
        .d = @min(@min(fy, H - fy), @min(in_piece, piece_len - in_piece)),
    };
    // grain: broken lines along the board, bending around knots
    const psi = grain(seed, p, c.period, .horizontal);
    const gap: f32 = 2.7;
    const g = @mod(psi, gap);
    const half = 1.0 * pnoise(seed ^ 0x7feb352d, p + V{ 0, @floatFromInt(board * 7) }, c.period, 14) - 0.35;
    sh.mark = @min(g, gap - g) - half;
    if (knot(seed, p, c.period)) |k| sh.mark = @min(sh.mark, length(k.off * V{ 0.6, 1 }) - 1.5);
    sh.mark_color = mix(tone, 0x000000, 0.22);
    return sh;
}

const Knot = struct { index: u32, off: V, radius: f32 };
const knot_count = 3;

fn knotAt(seed: u32, i: i32, period: f32) struct { V, f32 } {
    return .{
        .{ hash(seed, i, 41) * period, hash(seed, i, 42) * period },
        3 + 2 * hash(seed, i, 43),
    };
}

/// The nearest knot to `p`, if one is close.
fn knot(seed: u32, p: V, period: f32) ?Knot {
    var best: ?Knot = null;
    var best_r: f32 = 12;
    var i: i32 = 0;
    while (i < knot_count) : (i += 1) {
        const at, const radius = knotAt(seed, i, period);
        const off = wrap(p - at, period);
        const r = length(off);
        if (r < best_r) {
            best_r = r;
            best = .{ .index = @intCast(i), .off = off, .radius = radius };
        }
    }
    return best;
}

/// A stream function whose level lines run `dir` and part around the knots: the grain.
fn grain(seed: u32, p: V, period: f32, dir: enum { vertical, horizontal }) f32 {
    var psi = if (dir == .vertical) p[0] else p[1];
    var i: i32 = 0;
    while (i < knot_count) : (i += 1) {
        const at, const radius = knotAt(seed, i, period);
        const off = wrap(p - at, period);
        const r2 = @max(dot(off, off), radius * radius);
        // falls to nothing well inside half the canvas, so the canvas still repeats
        const fall = std.math.clamp(1 - r2 / (36 * 36), 0, 1);
        const across = if (dir == .vertical) off[0] else off[1];
        psi -= 2.2 * radius * radius * across / r2 * fall * fall;
    }
    return psi;
}

/// Pointed leaves lying along a flow, overlapping, over a dark canopy with gaps.
fn leaves(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.leaves);
    const n = count(c.period, 13);
    const step = c.period / @as(f32, @floatFromInt(n));
    const gx: i32 = @intFromFloat(@floor(p[0] / step));
    const gy: i32 = @intFromFloat(@floor(p[1] / step));
    const Leaf = struct { id: u32, d: f32, priority: f32, u: f32, w: f32, len: f32 };
    var found: [9]Leaf = undefined;
    var len: usize = 0;
    var dy: i32 = -1;
    while (dy <= 1) : (dy += 1) {
        var dx: i32 = -1;
        while (dx <= 1) : (dx += 1) {
            const cx = gx + dx;
            const cy = gy + dy;
            const id: i32 = @mod(cy, n) * n + @mod(cx, n);
            const at = (V{ @floatFromInt(cx), @floatFromInt(cy) } + V{
                0.15 + 0.7 * hash(seed, id, 100),
                0.15 + 0.7 * hash(seed, id, 200),
            }) * splat(step);
            // the flow turns slowly across the canvas, so neighbors lie alike
            const angle = 3 * pi * pnoise(seed ^ 0x2c1b3c6d, at, c.period, 48) + 0.7 * hash(seed, id, 11);
            const dir = V{ @cos(angle), @sin(angle) };
            const v = p - at;
            const leaf_len: f32 = 6 + 1.5 * hash(seed, id, 12);
            const u = dot(v, dir);
            // bent like a blade
            const w = dot(v, V{ -dir[1], dir[0] }) - 0.12 * u * u / leaf_len;
            const half = 3.3 * (1 - (u / leaf_len) * (u / leaf_len));
            found[len] = .{
                .id = @intCast(id),
                .d = @min(half - @abs(w), leaf_len - @abs(u)),
                .priority = hash(seed, id, 9),
                .u = u,
                .w = w,
                .len = leaf_len,
            };
            len += 1;
        }
    }
    var top: ?Leaf = null;
    for (found[0..len]) |l| {
        if (l.d > 0 and (top == null or l.priority > top.?.priority)) top = l;
    }
    if (top) |t| {
        var d = t.d;
        for (found[0..len]) |l| {
            if (l.priority > t.priority) d = @min(d, -l.d);
        }
        const tone = if (hash(seed, @bitCast(t.id), 12) > 0.5) pal.leaves else pal.leaves_light;
        var sh: Shape = .{ .id = 1000 + t.id, .color = tone, .d = d };
        if (@abs(t.u) < t.len - 1.5) {
            sh.mark = @abs(t.w) - 0.5 * (1 - @abs(t.u) / t.len);
            sh.mark_color = mix(tone, pal.leaves_dark, 0.6);
        }
        return sh;
    }
    if (pnoise(seed ^ 0x165667b1, p, c.period, 14) < 0.36) return clear;
    return .{ .id = 1, .color = pal.leaves_dark, .ink = false, .bevel = false };
}

/// Seigaiha: rows of overlapping fans of rings, wobbling as if brushed, dark at the rim,
/// some breaking into a curl.
fn water(c: Ctx, p: V) Shape {
    const pal = &c.s.palette;
    const seed = classic.tileSeed(.water);
    const alpha = 0xb4;
    const q = warp(seed, p, c.period, 32, 2);
    const R = fit(c.period, 32);
    const row_h = R / 2;
    const rows: i32 = @intFromFloat(@round(c.period / row_h));
    const cols = count(c.period, 2 * R);
    const first: i32 = @intFromFloat(@ceil((q[1] + R) / row_h));
    var outside: f32 = inf;
    // the lowest row is drawn on top
    var k = first;
    while (@as(f32, @floatFromInt(k)) * row_h > q[1] - R) : (k -= 1) {
        const shift: f32 = if (@mod(k, 2) == 0) 0 else R;
        const dx = wrap1(q[0] - shift, 2 * R);
        const v = V{ dx, q[1] - @as(f32, @floatFromInt(k)) * row_h };
        const dist = length(v);
        if (dist >= R) {
            outside = @min(outside, dist - R);
            continue;
        }
        const col: i32 = @intFromFloat(@round((q[0] - shift - dx) / (2 * R)));
        const fan: i32 = @mod(k, rows) * cols + @mod(col, cols);
        const ring_gap = R / 6;
        const ring = @mod(dist, ring_gap);
        var sh: Shape = .{
            .id = @intCast(100 + fan),
            .color = mix(pal.water, pal.water_dark, std.math.clamp((dist / R - 0.45) * 2, 0, 1)),
            .alpha = alpha,
            .d = @min(R - dist, outside),
            .bevel = false,
        };
        sh.mark = if (dist < 2.5) -1 else @min(ring, ring_gap - ring) - 0.85;
        sh.mark_color = pal.water_light;
        // a curl breaking off the crest of some fans
        if (hash(seed, fan, 5) > 0.55) {
            const curl_at = V{ -0.45 * R, -0.78 * R };
            const off = v - curl_at;
            if (length(off) < 4.5) {
                sh.stroke = spiral(off, 1.6, 1.7) - 0.45;
                sh.mark = -1;
            }
        }
        return sh;
    }
    return .{ .id = 1, .color = pal.water, .alpha = alpha, .bevel = false, .d = outside };
}

// ---- curves and fields, repeating every `period` ----

fn splat(v: f32) V {
    return @splat(v);
}

fn dot(a: V, b: V) f32 {
    return @reduce(.Add, a * b);
}

fn length(a: V) f32 {
    return @sqrt(dot(a, a));
}

/// `v`'s nearest copy to the origin on a canvas repeating every `period`.
fn wrap(v: V, period: f32) V {
    return v - splat(period) * @round(v / splat(period));
}

fn wrap1(v: f32, period: f32) f32 {
    return v - period * @round(v / period);
}

/// How many of `size` fit across `period`, at least one.
fn count(period: f32, size: f32) i32 {
    return @max(1, @as(i32, @intFromFloat(@round(period / size))));
}

/// The size nearest `size` that divides `period`.
fn fit(period: f32, size: f32) f32 {
    return period / @as(f32, @floatFromInt(count(period, size)));
}

/// Smooth value noise 0..1 with features about `cell` across, repeating every `period`.
fn pnoise(seed: u32, p: V, period: f32, cell: f32) f32 {
    const n = count(period, cell);
    const u = p * splat(@as(f32, @floatFromInt(n)) / period);
    const g = @floor(u);
    const f = u - g;
    const s = f * f * (splat(3) - splat(2) * f);
    const x: i32 = @intFromFloat(g[0]);
    const y: i32 = @intFromFloat(g[1]);
    const lattice = struct {
        fn at(sd: u32, ax: i32, ay: i32, m: i32) f32 {
            return hash(sd, @mod(ax, m), @mod(ay, m));
        }
    }.at;
    const top = std.math.lerp(lattice(seed, x, y, n), lattice(seed, x + 1, y, n), s[0]);
    const bottom = std.math.lerp(lattice(seed, x, y + 1, n), lattice(seed, x + 1, y + 1, n), s[0]);
    return std.math.lerp(top, bottom, s[1]);
}

/// `p` pushed about by noise up to `amount` pixels, so straight lines flow.
fn warp(seed: u32, p: V, period: f32, cell: f32, amount: f32) V {
    return p + V{
        amount * (2 * pnoise(seed, p, period, cell) - 1),
        amount * (2 * pnoise(seed ^ 0x5bd1e995, p, period, cell) - 1),
    };
}

const Cell = struct {
    id: u32,
    /// from the cell's point to the pixel
    off: V,
    r: f32,
    /// distance to the cell's edge, its corners rounded
    border: f32,
};

/// Voronoi cells about `cell` across, one jittered point per square of a grid that fits
/// the period. `round` rounds the cells' corners by about that many pixels.
fn voronoi(seed: u32, p: V, period: f32, cell: f32, round: f32) Cell {
    const n = count(period, cell);
    const step = period / @as(f32, @floatFromInt(n));
    const gx: i32 = @intFromFloat(@floor(p[0] / step));
    const gy: i32 = @intFromFloat(@floor(p[1] / step));
    var pts: [25]V = undefined;
    var ids: [25]u32 = undefined;
    var best: usize = 0;
    var best_d: f32 = inf;
    var i: usize = 0;
    var dy: i32 = -2;
    while (dy <= 2) : (dy += 1) {
        var dx: i32 = -2;
        while (dx <= 2) : (dx += 1) {
            const cx = gx + dx;
            const cy = gy + dy;
            const id: i32 = @mod(cy, n) * n + @mod(cx, n);
            const pt = (V{ @floatFromInt(cx), @floatFromInt(cy) } + V{
                0.15 + 0.7 * hash(seed, id, 100),
                0.15 + 0.7 * hash(seed, id, 200),
            }) * splat(step);
            pts[i] = pt;
            ids[i] = @intCast(id);
            const d = length(p - pt);
            if (d < best_d) {
                best_d = d;
                best = i;
            }
            i += 1;
        }
    }
    const a = pts[best];
    // the distance to each bisector with a neighbor; the nearest, blended smoothly with
    // the others, rounds the corners
    var b: [25]f32 = undefined;
    var m: f32 = inf;
    for (pts, 0..) |q, j| {
        if (j == best) {
            b[j] = inf;
            continue;
        }
        const ab = a - q;
        b[j] = dot(p - (a + q) * splat(0.5), ab / splat(length(ab)));
        m = @min(m, b[j]);
    }
    var border = m;
    // small cells round less, or the rounding would eat them
    const k = @min(round, 0.1 * step);
    if (k > 0) {
        var sum: f32 = 0;
        for (b) |x| {
            if (x != inf) sum += @exp(-(x - m) / k);
        }
        border = m - k * @log(sum);
    }
    return .{ .id = ids[best], .off = p - a, .r = best_d, .border = border };
}

/// Distance to a spiral curling `turns` times out from the origin, its arms `gap` apart.
fn spiral(v: V, gap: f32, turns: f32) f32 {
    const r = length(v);
    var th = std.math.atan2(v[1], v[0]);
    if (th < 0) th += 2 * pi;
    const a = gap / (2 * pi);
    const end = turns * 2 * pi;
    var best: f32 = inf;
    var ang = th;
    while (ang <= end) : (ang += 2 * pi) best = @min(best, @abs(r - a * ang));
    const tip = V{ @cos(end), @sin(end) } * splat(a * end);
    return @min(best, length(v - tip));
}

fn pack(r: f32, g: f32, b: f32) u24 {
    const cr: u24 = @intFromFloat(std.math.clamp(@round(r), 0, 255));
    const cg: u24 = @intFromFloat(std.math.clamp(@round(g), 0, 255));
    const cb: u24 = @intFromFloat(std.math.clamp(@round(b), 0, 255));
    return cr << 16 | cg << 8 | cb;
}

fn flowStyle() *const Style {
    for (&ink.styles) |*s| if (s.flow) return s;
    unreachable;
}

const testing = std.testing;

test "spanning tiles repeat across their canvas" {
    const style = flowStyle();
    for (0..Tile.count) |t| {
        const tile: Tile = @fromBackingInt(@intCast(t));
        if (!spans(tile)) continue;
        const c: Ctx = .{ .s = style, .tile = tile, .period = tile_size };
        var same: u32 = 0;
        const points = 400;
        for (0..points) |i| {
            const fi: f32 = @floatFromInt(i);
            const p = V{ @mod(fi * 7.31 + 0.137, tile_size), @mod(fi * 13.77 + 0.411, tile_size) };
            const a = paint(c, p);
            const b = paint(c, p + V{ tile_size, 0 });
            const d = paint(c, p - V{ 0, tile_size });
            if (a.id == b.id and a.color == b.color and a.id == d.id and a.color == d.color) same += 1;
        }
        // float rounding may flip a point that sits right on an edge
        testing.expect(same >= points - 4) catch |err| {
            std.debug.print("{t}: {} of {} points repeat\n", .{ tile, same, points });
            return err;
        };
    }
}

test "every tile is drawn, opaque tiles without holes, the rest as the other ink packs" {
    const style = flowStyle();
    const scratch = try testing.allocator.alloc(Shape, scratch_len);
    defer testing.allocator.free(scratch);
    var out: [tile_size * tile_size]Rgba = undefined;
    var small: [block_px * block_px]Rgba = undefined;
    for (0..Tile.count) |t| {
        const tile: Tile = @fromBackingInt(@intCast(t));
        switch (tile) {
            .leaves, .water, .grass_side, .snow_side => {},
            else => if (!spans(tile)) {
                // the others take a while; one of them shows they're copied right
                if (tile != .furnace_front) continue;
            },
        }
        paintTile(scratch, style, tile, &out);
        if (!spans(tile) and tile != .grass_side and tile != .snow_side and tile != .dry_grass_side) {
            ink.paintTile(style, tile, &small);
            for (0..tile_size) |y| for (0..tile_size) |x| {
                try testing.expectEqual(small[(y / span) * block_px + x / span], out[y * tile_size + x]);
            };
            continue;
        }
        switch (tile) {
            .leaves, .water, .ice => continue,
            else => {},
        }
        for (out) |px| try testing.expectEqual(0xff, px[3]);
    }
}

test "spanning mask" {
    const mask = spanningMask();
    try testing.expect(mask[0] >> @backingInt(Tile.water) & 1 == 1);
    try testing.expect(mask[0] >> @backingInt(Tile.furnace_front) & 1 == 0);
}
