//! The menus' geometry, built on the CPU every frame in window pixels (y down) and
//! drawn by UiPipeline.zig: rounded rectangles with an optional border and a vertical
//! gradient, their soft shadows, and text from the signed-distance font. The shapes
//! are antialiased in ui.frag from distances, so they stay smooth at any size.

const std = @import("std");
const Font = @import("../ui/Font.zig");

/// What ui.frag draws for a vertex.
pub const Mode = enum(u32) { rect = 0, glyph = 1, shadow = 2 };

/// See ui.vert.
pub const Vertex = extern struct {
    pos: [2]f32,
    /// rect and shadow: pixels from the shape's center; glyph: atlas uv
    local: [2]f32,
    /// rect: half size xy, corner radius, border width; shadow: half size, radius, blur
    shape: [4]f32,
    /// sRGB RGBA8, R in the low byte
    color: u32,
    border: u32,
    mode: Mode,
};

pub fn rgba(r: u8, g: u8, b: u8, a: u8) u32 {
    return @as(u32, r) | @as(u32, g) << 8 | @as(u32, b) << 16 | @as(u32, a) << 24;
}

/// `color` with its alpha multiplied by `f` (0..1).
pub fn fade(color: u32, f: f32) u32 {
    const a: f32 = @floatFromInt(color >> 24);
    const faded: u32 = @intFromFloat(@round(std.math.clamp(a * f, 0, 255)));
    return color & 0x00ff_ffff | faded << 24;
}

/// An axis-aligned rectangle in window pixels.
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, p: [2]f32) bool {
        return p[0] >= self.x and p[0] < self.x + self.w and
            p[1] >= self.y and p[1] < self.y + self.h;
    }

    /// Smaller by `d` on every side (larger for a negative `d`).
    pub fn inset(self: Rect, d: f32) Rect {
        return .{ .x = self.x + d, .y = self.y + d, .w = self.w - 2 * d, .h = self.h - 2 * d };
    }

    /// Moved by (dx, dy).
    pub fn offset(self: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = self.x + dx, .y = self.y + dy, .w = self.w, .h = self.h };
    }
};

pub const Style = struct {
    /// the fill at the top, and at the bottom if `bottom` is null
    top: u32,
    bottom: ?u32 = null,
    border: u32 = 0,
    border_width: f32 = 0,
    radius: f32 = 0,
};

/// Fills `vertices`; whatever doesn't fit is dropped.
pub const Batch = struct {
    vertices: []Vertex,
    len: u32 = 0,

    /// A batch that keeps nothing, for laying out without drawing.
    pub const empty: Batch = .{ .vertices = &.{} };

    /// A rounded rectangle, filled and maybe bordered.
    pub fn rect(self: *Batch, r: Rect, style: Style) void {
        const half = [2]f32{ r.w / 2, r.h / 2 };
        if (half[0] <= 0 or half[1] <= 0) return;
        const shape = [4]f32{ half[0], half[1], style.radius, style.border_width };
        // a pixel larger all round, for the antialiased edge
        self.shapeQuad(r, 1, shape, style.top, style.bottom orelse style.top, style.border, .rect);
    }

    /// A soft shadow under rectangle `r` with corners rounded by `radius`, fading out
    /// over `blur` pixels either side of its edge.
    pub fn shadow(self: *Batch, r: Rect, radius: f32, blur: f32, color: u32) void {
        const half = [2]f32{ r.w / 2, r.h / 2 };
        if (half[0] <= 0 or half[1] <= 0) return;
        const shape = [4]f32{ half[0], half[1], radius, blur };
        self.shapeQuad(r, blur + 1, shape, color, color, 0, .shadow);
    }

    /// `text` at `size` (see Font.zig) with its pen starting at `x` on the baseline at
    /// `baseline`.
    pub fn text(
        self: *Batch,
        font: *const Font,
        x: f32,
        baseline: f32,
        size: f32,
        color: u32,
        str: []const u8,
    ) void {
        const s = font.scale(size);
        const aw: f32 = @floatFromInt(font.header.atlas_width);
        const ah: f32 = @floatFromInt(font.header.atlas_height);
        // whole pixels for the baseline and start keep small text crisp
        var pen = @round(x);
        const base = @round(baseline);
        for (str, 0..) |char, i| {
            const g = font.glyph(char);
            if (g.w > 0) {
                const x0 = pen + g.xoff * s;
                const y0 = base + g.yoff * s;
                const x1 = x0 + @as(f32, @floatFromInt(g.w)) * s;
                const y1 = y0 + @as(f32, @floatFromInt(g.h)) * s;
                const tex_u0 = @as(f32, @floatFromInt(g.x)) / aw;
                const tex_v0 = @as(f32, @floatFromInt(g.y)) / ah;
                const tex_u1 = @as(f32, @floatFromInt(@as(u32, g.x) + g.w)) / aw;
                const tex_v1 = @as(f32, @floatFromInt(@as(u32, g.y) + g.h)) / ah;
                self.quad(
                    .{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } },
                    .{ .{ tex_u0, tex_v0 }, .{ tex_u1, tex_v0 }, .{ tex_u1, tex_v1 }, .{ tex_u0, tex_v1 } },
                    @splat(0),
                    .{ color, color },
                    0,
                    .glyph,
                );
            }
            pen += g.advance * s;
            if (i + 1 < str.len) pen += font.kern(char, str[i + 1]) * s;
        }
    }

    /// Rectangle `r` grown by `grow` on every side, with each corner's position
    /// relative to the center of `r`; `top` and `bottom` are the colors of its top and
    /// bottom corners.
    fn shapeQuad(
        self: *Batch,
        r: Rect,
        grow: f32,
        shape: [4]f32,
        top: u32,
        bottom: u32,
        border: u32,
        mode: Mode,
    ) void {
        const g = r.inset(-grow);
        const cx = r.x + r.w / 2;
        const cy = r.y + r.h / 2;
        const x0 = g.x;
        const y0 = g.y;
        const x1 = g.x + g.w;
        const y1 = g.y + g.h;
        self.quad(
            .{ .{ x0, y0 }, .{ x1, y0 }, .{ x1, y1 }, .{ x0, y1 } },
            .{ .{ x0 - cx, y0 - cy }, .{ x1 - cx, y0 - cy }, .{ x1 - cx, y1 - cy }, .{ x0 - cx, y1 - cy } },
            shape,
            .{ top, bottom },
            border,
            mode,
        );
    }

    /// Two triangles over corners top-left, top-right, bottom-right, bottom-left;
    /// `colors` are the top's and the bottom's.
    fn quad(
        self: *Batch,
        pos: [4][2]f32,
        local: [4][2]f32,
        shape: [4]f32,
        colors: [2]u32,
        border: u32,
        mode: Mode,
    ) void {
        if (self.len + 6 > self.vertices.len) return;
        for ([6]usize{ 0, 1, 2, 0, 2, 3 }) |i| {
            self.vertices[self.len] = .{
                .pos = pos[i],
                .local = local[i],
                .shape = shape,
                .color = colors[i / 2],
                .border = border,
                .mode = mode,
            };
            self.len += 1;
        }
    }
};

test "rect makes a quad grown for antialiasing, gradient top to bottom" {
    var vertices: [12]Vertex = undefined;
    var batch: Batch = .{ .vertices = &vertices };
    batch.rect(.{ .x = 10, .y = 20, .w = 40, .h = 10 }, .{ .top = 1, .bottom = 2, .radius = 3 });
    try std.testing.expectEqual(@as(u32, 6), batch.len);
    try std.testing.expectEqual([2]f32{ 9, 19 }, vertices[0].pos);
    try std.testing.expectEqual([2]f32{ -21, -6 }, vertices[0].local);
    try std.testing.expectEqual([4]f32{ 20, 5, 3, 0 }, vertices[0].shape);
    try std.testing.expectEqual(@as(u32, 1), vertices[0].color);
    // the bottom-right corner
    try std.testing.expectEqual([2]f32{ 51, 31 }, vertices[2].pos);
    try std.testing.expectEqual(@as(u32, 2), vertices[2].color);
    // empty rectangles draw nothing, and a full batch drops what doesn't fit
    batch.rect(.{ .x = 0, .y = 0, .w = 0, .h = 5 }, .{ .top = 1 });
    try std.testing.expectEqual(@as(u32, 6), batch.len);
    batch.rect(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ .top = 1 });
    batch.rect(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ .top = 1 });
    try std.testing.expectEqual(@as(u32, 12), batch.len);
    var none = Batch.empty;
    none.rect(.{ .x = 0, .y = 0, .w = 5, .h = 5 }, .{ .top = 1 });
    try std.testing.expectEqual(@as(u32, 0), none.len);
}

test "text skips spaces and advances the pen" {
    const format = @import("../ui/font_format.zig");
    var buf: [format.atlas_offset + 4]u8 = undefined;
    const font = try Font.parse(Font.testBytes(&buf, 5, 0));
    var vertices: [64]Vertex = undefined;
    var batch: Batch = .{ .vertices = &vertices };
    batch.text(&font, 0, 100, 20, rgba(255, 255, 255, 255), "a b");
    try std.testing.expectEqual(@as(u32, 12), batch.len);
    // 'b' starts two advances (2 × 5 baked px × 2) along, its top 8 × 2 above the baseline
    try std.testing.expectEqual([2]f32{ 20, 84 }, vertices[6].pos);
    try std.testing.expectEqual(Mode.glyph, vertices[6].mode);
}

test "fade scales alpha only" {
    try std.testing.expectEqual(rgba(1, 2, 3, 100), fade(rgba(1, 2, 3, 200), 0.5));
    try std.testing.expectEqual(rgba(1, 2, 3, 0), fade(rgba(1, 2, 3, 200), -1));
}
