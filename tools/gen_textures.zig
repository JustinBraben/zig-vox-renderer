//! Generates the texture packs (`assets/textures/packs/<name>/`) procedurally, so the
//! repository only contains original art. Run with `zig build textures`.
//!
//! Tiles are laid out left to right in `Tile` order (src/world/block.zig), 16 per row.
//! Every block tile wraps seamlessly. The "classic" pack is the original 16×16 art
//! (gen_textures/classic.zig); the ink packs are 32×32 cel-shaded styles
//! (gen_textures/ink.zig), but for the flowing one, whose 128×128 tiles mostly span
//! 4×4 blocks (gen_textures/flow.zig). Each pack gets a `pack.zon` (src/gfx/texture_pack.zig).

const std = @import("std");
const file_system = @import("file_system");
const block = @import("block");
const texture_pack = @import("texture_pack");
const classic = @import("gen_textures/classic.zig");
const ink = @import("gen_textures/ink.zig");
const flow = @import("gen_textures/flow.zig");
const pack_names = @import("gen_textures/packs.zig").names;

const Tile = block.Tile;
const Rgba = classic.Rgba;
const tiles_per_row = texture_pack.tiles_per_row;
const rows = (Tile.count + tiles_per_row - 1) / tiles_per_row;

comptime {
    // build.zig copies the packs back to the source tree by these names
    std.debug.assert(pack_names.len == ink.styles.len + 1);
    std.debug.assert(std.mem.eql(u8, pack_names[0], "classic"));
    for (ink.styles, pack_names[1..]) |style, name| std.debug.assert(std.mem.eql(u8, style.name, name));
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(gpa);
    if (args.len != 2) {
        std.log.err("usage: gen_textures <output dir>", .{});
        return error.InvalidArgs;
    }
    const out = try file_system.openOrCreateDir(init.io, file_system.cwd(), args[1]);
    defer out.close(init.io);

    try writePack(init.io, gpa, out, "classic", classic.tile_size, .{}, struct {
        fn draw(_: void, tile: Tile, pixels: []Rgba) void {
            for (0..classic.tile_size) |y| for (0..classic.tile_size) |x| {
                pixels[y * classic.tile_size + x] = classic.texel(tile, @intCast(x), @intCast(y));
            };
        }
    }.draw, {});
    for (&ink.styles) |*style| {
        if (style.flow) {
            var pack = style.pack;
            pack.span = flow.span;
            pack.spanning = flow.spanningMask();
            const Context = struct { style: *const ink.Style, scratch: []flow.Shape };
            try writePack(init.io, gpa, out, style.name, flow.tile_size, pack, struct {
                fn draw(ctx: Context, tile: Tile, pixels: []Rgba) void {
                    flow.paintTile(ctx.scratch, ctx.style, tile, pixels[0 .. flow.tile_size * flow.tile_size]);
                }
            }.draw, Context{ .style = style, .scratch = try gpa.alloc(flow.Shape, flow.scratch_len) });
            continue;
        }
        try writePack(init.io, gpa, out, style.name, ink.tile_size, style.pack, struct {
            fn draw(s: *const ink.Style, tile: Tile, pixels: []Rgba) void {
                ink.paintTile(s, tile, pixels[0 .. ink.tile_size * ink.tile_size]);
            }
        }.draw, style);
    }
}

/// Writes `<out>/<name>/blocks.png`, every tile drawn by `draw`, and its pack.zon.
fn writePack(
    io: std.Io,
    gpa: std.mem.Allocator,
    out: std.Io.Dir,
    name: []const u8,
    comptime tile_size: usize,
    style: texture_pack.Style,
    comptime draw: anytype,
    context: anytype,
) !void {
    const width = tile_size * tiles_per_row;
    const height = tile_size * rows;
    const pixels = try gpa.alloc(Rgba, width * height);
    @memset(pixels, .{ 0, 0, 0, 0 });
    var tile_pixels: [tile_size * tile_size]Rgba = undefined;
    for (0..Tile.count) |t| {
        const tile: Tile = @fromBackingInt(@intCast(t));
        draw(context, tile, &tile_pixels);
        const ox = (t % tiles_per_row) * tile_size;
        const oy = (t / tiles_per_row) * tile_size;
        for (0..tile_size) |y| @memcpy(
            pixels[(oy + y) * width + ox ..][0..tile_size],
            tile_pixels[y * tile_size ..][0..tile_size],
        );
    }

    const dir = try file_system.openOrCreateDir(io, out, name);
    defer dir.close(io);
    const png = try classic.encodePng(gpa, pixels, width, height);
    try file_system.writeFile(io, dir, texture_pack.atlas_file, png);
    var zon: std.Io.Writer.Allocating = .init(gpa);
    try style.write(&zon.writer);
    try file_system.writeFile(io, dir, texture_pack.style_file, zon.written());
}

test {
    _ = ink;
    _ = flow;
}
