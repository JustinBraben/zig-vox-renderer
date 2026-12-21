//! The texture packs tools/gen_textures.zig draws, by folder name: build.zig copies
//! each one's files back to `assets/textures/packs/<name>/`. The first is the classic
//! art, the rest are `ink.styles` in order.

pub const names = [_][]const u8{
    "classic",
    "irezumi",
    "ukiyo_e",
    "neo_trad",
    "flat_toon",
};
