//! Texture packs: each is a folder `assets/textures/packs/<name>/` holding `blocks.png`,
//! the block atlas (tiles in `Tile` order, 16 per row, any power-of-two tile size), and
//! optionally `pack.zon`, how the world is shaded with it (`Style`). The packs in git
//! are drawn by tools/gen_textures.zig; the menus pick one, `default_name` if none.

const std = @import("std");

/// Where the packs are, under `assets/`.
pub const dir = "textures/packs";
/// The pack worn when none was picked or the picked one doesn't load.
pub const default_name = "classic";
pub const atlas_file = "blocks.png";
pub const style_file = "pack.zon";
/// Tiles across the atlas; the tile size is the atlas width divided by this.
pub const tiles_per_row = 16;

/// How the world is shaded with a pack, from its `pack.zon`. Missing fields keep these
/// defaults, which draw it like the classic pack: smooth light, no ink.
pub const Style = struct {
    /// steps the sun and lamp light are drawn in, for cel shading; 0 is smooth light
    light_bands: u32 = 0,
    /// lines drawn over the world where the depth jumps or two faces meet at an angle
    ink_edges: bool = false,
    /// sRGB
    ink_color: [3]f32 = .{ 0, 0, 0 },
    /// line width in pixels at full resolution
    ink_width: f32 = 1.5,
    /// how far, as a share of the nearer distance, the depth must jump to ink an edge
    ink_depth: f32 = 0.06,
    /// how strong the lines are where two faces meet, 0 (none) to 1; silhouettes are 1
    ink_crease: f32 = 0.85,
    /// distance in blocks by which the lines have faded out; 0 is as far as the world is drawn
    ink_fade: f32 = 0,
    /// blocks one repeat of a spanning tile covers, along each axis: 1, 2, 4 or 8, so it
    /// divides a chunk and the pattern runs on across chunk meshes
    span: u32 = 1,
    /// which tiles span (`span` blocks per repeat) instead of repeating every block, as
    /// bits by layer: bit `t % 32` of word `t / 32` for tile `t`
    spanning: [8]u32 = @splat(0),

    /// pack.zon's text; unknown fields are skipped, so packs from other versions load.
    pub fn parse(
        gpa: std.mem.Allocator,
        text: [:0]const u8,
    ) error{ OutOfMemory, ParseZon }!Style {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        var style: Style = .{};
        try std.zon.parse.updateFromSlice(Style, &style, .{
            .gpa = gpa,
            .arena = arena.allocator(),
            .source = text,
            .diagnostics = &diagnostics,
            .ignore_unknown_fields = true,
        });
        style.light_bands = @min(style.light_bands, 16);
        style.ink_width = std.math.clamp(style.ink_width, 0.5, 6);
        style.ink_depth = std.math.clamp(style.ink_depth, 0.001, 1);
        style.ink_crease = std.math.clamp(style.ink_crease, 0, 1);
        style.ink_fade = @max(style.ink_fade, 0);
        style.span = if (style.span <= 1) 1 else std.math.floorPowerOfTwo(u32, @min(style.span, 8));
        return style;
    }

    /// The distance by which the ink lines have faded out, in a world drawn as far as
    /// `view_distance`.
    pub fn inkFade(self: Style, view_distance: f32) f32 {
        return if (self.ink_fade > 0) @min(self.ink_fade, view_distance) else view_distance;
    }

    /// Whether the tile in `layer` spans `span` blocks.
    pub fn spans(self: Style, layer: u32) bool {
        if (self.span <= 1 or layer >= 256) return false;
        return self.spanning[layer / 32] >> @intCast(layer % 32) & 1 != 0;
    }

    pub fn write(self: Style, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.zon.stringify.serialize(self, .{}, out);
        try out.writeByte('\n');
    }
};

/// `<dir>/<name>/<file>`, in `buf`.
pub fn path(buf: []u8, name: []const u8, file: []const u8) error{NoSpaceLeft}![]const u8 {
    return std.fmt.bufPrint(buf, dir ++ "/{s}/{s}", .{ name, file });
}

/// The tile size of an atlas from its PNG's width: a power of two, 16 tiles across.
pub fn tileSize(png: []const u8) error{ NotAPng, BadAtlasWidth }!u32 {
    if (png.len < 24 or !std.mem.eql(u8, png[0..8], "\x89PNG\r\n\x1a\n") or
        !std.mem.eql(u8, png[12..16], "IHDR")) return error.NotAPng;
    const width = std.mem.readInt(u32, png[16..20], .big);
    const tile = width / tiles_per_row;
    if (tile == 0 or tile * tiles_per_row != width or !std.math.isPowerOfTwo(tile)) {
        return error.BadAtlasWidth;
    }
    return tile;
}

const testing = std.testing;

test "pack.zon: defaults, partial files, unknown fields and out-of-range values" {
    try testing.expectEqual(Style{}, try Style.parse(testing.allocator, ".{}"));
    const style = try Style.parse(
        testing.allocator,
        ".{ .light_bands = 3, .ink_edges = true, .something_new = 1, .ink_width = 100 }",
    );
    try testing.expectEqual(3, style.light_bands);
    try testing.expect(style.ink_edges);
    try testing.expectEqual(6, style.ink_width);
    try testing.expectEqual((Style{}).ink_depth, style.ink_depth);
    try testing.expectError(error.ParseZon, Style.parse(testing.allocator, "not zon"));
    try testing.expectEqual(1, style.span);
    try testing.expect(!style.spans(0));

    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try style.write(&out);
    buf[out.end] = 0;
    try testing.expectEqual(style, try Style.parse(testing.allocator, buf[0..out.end :0]));
}

test "pack.zon: ink fade and creases" {
    const default: Style = .{};
    try testing.expectEqual(512, default.inkFade(512));
    const style = try Style.parse(testing.allocator, ".{ .ink_fade = 200, .ink_crease = 3 }");
    try testing.expectEqual(1, style.ink_crease);
    try testing.expectEqual(200, style.inkFade(512));
    try testing.expectEqual(128, style.inkFade(128));
    const negative = try Style.parse(testing.allocator, ".{ .ink_fade = -5, .ink_crease = -1 }");
    try testing.expectEqual(0, negative.ink_crease);
    try testing.expectEqual(512, negative.inkFade(512));
}

test "pack.zon: spanning tiles" {
    const style = try Style.parse(
        testing.allocator,
        ".{ .span = 5, .spanning = .{ 0b101, 0, 0, 0, 0, 0, 0, 0x80000000 } }",
    );
    try testing.expectEqual(4, style.span);
    try testing.expect(style.spans(0));
    try testing.expect(!style.spans(1));
    try testing.expect(style.spans(2));
    try testing.expect(style.spans(255));
    try testing.expectEqual(8, (try Style.parse(testing.allocator, ".{ .span = 100 }")).span);
    try testing.expectEqual(1, (try Style.parse(testing.allocator, ".{ .span = 0 }")).span);

    var buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try style.write(&out);
    buf[out.end] = 0;
    try testing.expectEqual(style, try Style.parse(testing.allocator, buf[0..out.end :0]));
}

test "tile size from the atlas width" {
    var png: [24]u8 = @splat(0);
    png[0..8].* = "\x89PNG\r\n\x1a\n".*;
    png[12..16].* = "IHDR".*;
    std.mem.writeInt(u32, png[16..20], 512, .big);
    try testing.expectEqual(32, try tileSize(&png));
    std.mem.writeInt(u32, png[16..20], 256, .big);
    try testing.expectEqual(16, try tileSize(&png));
    std.mem.writeInt(u32, png[16..20], 384, .big);
    try testing.expectError(error.BadAtlasWidth, tileSize(&png));
    std.mem.writeInt(u32, png[16..20], 250, .big);
    try testing.expectError(error.BadAtlasWidth, tileSize(&png));
    try testing.expectError(error.NotAPng, tileSize("GIF89a"));
}
