//! The baked UI font file (`assets/fonts/ui.font`), written by tools/gen_font.zig and
//! read by ui/Font.zig. All little-endian, in this order:
//! `Header`, `[char_count]Glyph`, `[char_count * char_count]f32` kerning (row: the
//! left character, column: the right one), then the atlas, `atlas_width * atlas_height`
//! bytes of signed distance (0.5 on the outline, larger inside).

pub const magic = "VXF1".*;

/// the characters baked: printable ASCII
pub const first_char = 32;
pub const char_count = 95;

pub const Header = extern struct {
    magic: [4]u8 = magic,
    atlas_width: u32,
    atlas_height: u32,
    /// the pixel height the glyphs were baked at; every metric is in those pixels
    size: f32,
    /// above the baseline (positive)
    ascent: f32,
    /// below the baseline (negative)
    descent: f32,
    line_gap: f32,
    /// how far from the outline, in baked pixels, the distance reaches 0 (outside) or 1
    spread: f32,
};

pub const Glyph = extern struct {
    /// the glyph's rectangle in the atlas, in texels (0 wide for a space)
    x: u16,
    y: u16,
    w: u16,
    h: u16,
    /// the rectangle's top-left relative to the pen on the baseline (y down)
    xoff: f32,
    yoff: f32,
    /// how far the pen moves after it
    advance: f32,
};

pub const glyphs_offset = @sizeOf(Header);
pub const kerning_offset = glyphs_offset + char_count * @sizeOf(Glyph);
pub const atlas_offset = kerning_offset + char_count * char_count * @sizeOf(f32);
