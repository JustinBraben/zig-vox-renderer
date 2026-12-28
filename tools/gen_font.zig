//! Bakes a TrueType font into the UI's signed-distance font file (see
//! src/ui/font_format.zig): printable ASCII rendered by stb_truetype as distance
//! fields, packed in rows into one single-channel atlas, with metrics and kerning.
//! Run by `zig build` as `gen_font <font.ttf> <output.font>`.

const std = @import("std");
const file_system = @import("file_system");
const stb = @import("stb_truetype");
const format = @import("font_format");

/// the pixel height glyphs are baked at; the UI scales them up and down from this
const bake_size = 48;
/// texels of distance field around each glyph's outline (ui.frag has it too)
const padding = 8;
/// stb_truetype's value on the outline, and how much it changes per texel
const on_edge = 128;
const dist_scale: f32 = @as(f32, on_edge) / padding;
const atlas_width = 512;
/// empty texels between glyphs in the atlas, so linear filtering doesn't bleed
const gap = 1;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 3) {
        std.log.err("usage: gen_font <font.ttf> <output.font>", .{});
        return error.InvalidArgs;
    }
    const ttf = try file_system.readFile(
        init.io,
        arena,
        file_system.cwd(),
        args[1],
        64 * 1024 * 1024,
    );

    var info: stb.stbtt_fontinfo = undefined;
    if (stb.stbtt_InitFont(&info, ttf.ptr, stb.stbtt_GetFontOffsetForIndex(ttf.ptr, 0)) == 0) {
        std.log.err("{s} is not a font stb_truetype can read", .{args[1]});
        return error.BadFont;
    }
    const scale = stb.stbtt_ScaleForPixelHeight(&info, bake_size);

    var ascent: c_int = 0;
    var descent: c_int = 0;
    var line_gap: c_int = 0;
    stb.stbtt_GetFontVMetrics(&info, &ascent, &descent, &line_gap);

    // render every glyph's field, then pack them in rows
    const Bitmap = struct { pixels: ?[*]u8, w: u32, h: u32 };
    var bitmaps: [format.char_count]Bitmap = undefined;
    var glyphs: [format.char_count]format.Glyph = undefined;
    defer for (bitmaps) |bitmap| if (bitmap.pixels) |p| stb.stbtt_FreeSDF(p, null);
    for (&bitmaps, &glyphs, 0..) |*bitmap, *glyph, i| {
        const codepoint: c_int = @intCast(format.first_char + i);
        var advance: c_int = 0;
        var lsb: c_int = 0;
        stb.stbtt_GetCodepointHMetrics(&info, codepoint, &advance, &lsb);
        var w: c_int = 0;
        var h: c_int = 0;
        var xoff: c_int = 0;
        var yoff: c_int = 0;
        const pixels = stb.stbtt_GetCodepointSDF(
            &info,
            scale,
            codepoint,
            padding,
            on_edge,
            dist_scale,
            &w,
            &h,
            &xoff,
            &yoff,
        );
        bitmap.* = .{
            .pixels = pixels,
            .w = if (pixels != null) @intCast(w) else 0,
            .h = if (pixels != null) @intCast(h) else 0,
        };
        glyph.* = .{
            .x = 0,
            .y = 0,
            .w = @intCast(bitmap.w),
            .h = @intCast(bitmap.h),
            .xoff = @floatFromInt(xoff),
            .yoff = @floatFromInt(yoff),
            .advance = @as(f32, @floatFromInt(advance)) * scale,
        };
    }

    var x: u32 = gap;
    var y: u32 = gap;
    var row_h: u32 = 0;
    for (&glyphs, bitmaps) |*glyph, bitmap| {
        if (bitmap.w == 0) continue;
        if (x + bitmap.w + gap > atlas_width) {
            x = gap;
            y += row_h + gap;
            row_h = 0;
        }
        glyph.x = @intCast(x);
        glyph.y = @intCast(y);
        x += bitmap.w + gap;
        row_h = @max(row_h, bitmap.h);
    }
    // a multiple of 4 rows, so the upload's rows stay aligned however it's copied
    const atlas_height = std.mem.alignForward(u32, y + row_h + gap, 4);

    const atlas = try arena.alloc(u8, atlas_width * atlas_height);
    @memset(atlas, 0);
    for (glyphs, bitmaps) |glyph, bitmap| {
        const pixels = bitmap.pixels orelse continue;
        for (0..bitmap.h) |row| {
            const dst = atlas[(glyph.y + row) * atlas_width + glyph.x ..][0..bitmap.w];
            @memcpy(dst, pixels[row * bitmap.w ..][0..bitmap.w]);
        }
    }

    var kerning: [format.char_count * format.char_count]f32 = undefined;
    for (0..format.char_count) |a| {
        for (0..format.char_count) |b| {
            const k = stb.stbtt_GetCodepointKernAdvance(
                &info,
                @intCast(format.first_char + a),
                @intCast(format.first_char + b),
            );
            kerning[a * format.char_count + b] = @as(f32, @floatFromInt(k)) * scale;
        }
    }

    const header: format.Header = .{
        .atlas_width = atlas_width,
        .atlas_height = atlas_height,
        .size = bake_size,
        .ascent = @as(f32, @floatFromInt(ascent)) * scale,
        .descent = @as(f32, @floatFromInt(descent)) * scale,
        .line_gap = @as(f32, @floatFromInt(line_gap)) * scale,
        .spread = padding,
    };

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, std.mem.asBytes(&header));
    try out.appendSlice(arena, std.mem.sliceAsBytes(&glyphs));
    try out.appendSlice(arena, std.mem.sliceAsBytes(&kerning));
    std.debug.assert(out.items.len == format.atlas_offset);
    try out.appendSlice(arena, atlas);
    try file_system.writeFile(init.io, file_system.cwd(), args[2], out.items);
}

comptime {
    // the file is written in the host's byte order and read as little-endian
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}
