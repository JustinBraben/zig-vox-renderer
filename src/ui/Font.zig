//! The menus' font: glyph metrics, kerning and the signed-distance atlas of a baked
//! font file (see font_format.zig), read in place. Sizes are a pixel height for the
//! font's em, as the font was baked; text can be drawn at any size.

const std = @import("std");
const format = @import("font_format.zig");
pub const Glyph = format.Glyph;

const Font = @This();

header: format.Header,
glyphs: [format.char_count]Glyph,
/// the file's kerning table, read as needed
kerning: []const u8,
/// `header.atlas_width * header.atlas_height` bytes
atlas: []const u8,

/// Reads a baked font from `bytes`, which must outlive it.
pub fn parse(bytes: []const u8) !Font {
    if (bytes.len < format.atlas_offset) return error.BadFont;
    var header: format.Header = undefined;
    @memcpy(std.mem.asBytes(&header), bytes[0..@sizeOf(format.Header)]);
    if (!std.mem.eql(u8, &header.magic, &format.magic)) return error.BadFont;
    const atlas_len = @as(usize, header.atlas_width) * header.atlas_height;
    if (bytes.len != format.atlas_offset + atlas_len) return error.BadFont;
    if (header.size <= 0 or header.spread <= 0) return error.BadFont;

    var font: Font = .{
        .header = header,
        .glyphs = undefined,
        .kerning = bytes[format.kerning_offset..format.atlas_offset],
        .atlas = bytes[format.atlas_offset..],
    };
    @memcpy(std.mem.sliceAsBytes(&font.glyphs), bytes[format.glyphs_offset..format.kerning_offset]);
    for (font.glyphs) |g| {
        if (@as(u32, g.x) + g.w > header.atlas_width or @as(u32, g.y) + g.h > header.atlas_height) {
            return error.BadFont;
        }
    }
    return font;
}

/// The glyph index of `char`; characters that weren't baked show as '?'.
pub fn index(char: u8) usize {
    if (char < format.first_char or char >= format.first_char + format.char_count) {
        return '?' - format.first_char;
    }
    return char - format.first_char;
}

pub fn glyph(self: *const Font, char: u8) Glyph {
    return self.glyphs[index(char)];
}

/// Extra advance between `a` and `b`, in baked pixels.
pub fn kern(self: *const Font, a: u8, b: u8) f32 {
    const offset = (index(a) * format.char_count + index(b)) * @sizeOf(f32);
    const bits = std.mem.readInt(u32, self.kerning[offset..][0..4], .little);
    return @bitCast(bits);
}

/// Baked pixels to window pixels, at `size`.
pub fn scale(self: *const Font, size: f32) f32 {
    return size / self.header.size;
}

/// Distance from the top of a line to its baseline, at `size`.
pub fn ascent(self: *const Font, size: f32) f32 {
    return self.header.ascent * self.scale(size);
}

/// How tall capital letters are at `size` (from 'H'), for centering text by eye.
pub fn capHeight(self: *const Font, size: f32) f32 {
    const h = self.glyph('H');
    return @max(0, -h.yoff - self.header.spread) * self.scale(size);
}

/// A line's height (ascent to descent), at `size`.
pub fn lineHeight(self: *const Font, size: f32) f32 {
    return (self.header.ascent - self.header.descent) * self.scale(size);
}

/// How wide `text` is at `size`: the advances and kerning of its characters.
pub fn measure(self: *const Font, text: []const u8, size: f32) f32 {
    var width: f32 = 0;
    for (text, 0..) |char, i| {
        width += self.glyph(char).advance;
        if (i + 1 < text.len) width += self.kern(char, text[i + 1]);
    }
    return width * self.scale(size);
}

/// A small in-memory font for tests: every glyph `advance` baked pixels wide on a
/// 10-pixel em, one 2×2 atlas texel block each, and `kerning` between 'A' and 'V'.
pub fn testBytes(buf: []u8, advance: f32, kerning: f32) []const u8 {
    const atlas_w = 2;
    const atlas_h = 2;
    const len = format.atlas_offset + atlas_w * atlas_h;
    std.debug.assert(buf.len >= len);
    const bytes = buf[0..len];
    @memset(bytes, 0);
    const header: format.Header = .{
        .atlas_width = atlas_w,
        .atlas_height = atlas_h,
        .size = 10,
        .ascent = 8,
        .descent = -2,
        .line_gap = 0,
        .spread = 4,
    };
    @memcpy(bytes[0..@sizeOf(format.Header)], std.mem.asBytes(&header));
    for (0..format.char_count) |i| {
        const g: Glyph = .{
            .x = 0,
            .y = 0,
            .w = if (i == 0) 0 else 2,
            .h = if (i == 0) 0 else 2,
            .xoff = 0,
            .yoff = -8,
            .advance = advance,
        };
        @memcpy(bytes[format.glyphs_offset + i * @sizeOf(Glyph) ..][0..@sizeOf(Glyph)], std.mem.asBytes(&g));
    }
    const av = (index('A') * format.char_count + index('V')) * @sizeOf(f32);
    std.mem.writeInt(u32, bytes[format.kerning_offset + av ..][0..4], @bitCast(kerning), .little);
    return bytes;
}

test "parse checks the file" {
    var buf: [format.atlas_offset + 4]u8 = undefined;
    const bytes = testBytes(&buf, 5, -1);
    const font = try parse(bytes);
    try std.testing.expectEqual(@as(u32, 2), font.header.atlas_width);
    try std.testing.expectError(error.BadFont, parse(bytes[0 .. bytes.len - 1]));
    var bad = buf;
    bad[0] = 'X';
    try std.testing.expectError(error.BadFont, parse(&bad));
}

test "measure adds advances and kerning, scaled to the size" {
    var buf: [format.atlas_offset + 4]u8 = undefined;
    const font = try parse(testBytes(&buf, 5, -1));
    try std.testing.expectEqual(@as(f32, 0), font.measure("", 10));
    try std.testing.expectEqual(@as(f32, 15), font.measure("abc", 10));
    try std.testing.expectEqual(@as(f32, 30), font.measure("abc", 20));
    // 'A' then 'V' kerns by -1 baked pixel
    try std.testing.expectEqual(@as(f32, 9), font.measure("AV", 10));
    try std.testing.expectEqual(@as(f32, 10), font.measure("VA", 10));
    // unbaked characters measure as '?'
    try std.testing.expectEqual(font.measure("?", 10), font.measure("\xff", 10));
    try std.testing.expectEqual(@as(f32, 20), font.lineHeight(20));
    try std.testing.expectEqual(@as(f32, 16), font.ascent(20));
}
