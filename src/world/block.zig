//! Block ids and their per-block properties.

const std = @import("std");

pub const BlockId = enum(u8) {
    air = 0,
    grass,
    dirt,
    stone,
    sand,
    gravel,
    snow,
    log,
    leaves,
    clay,
    cobblestone,
    planks,
    water,
    glass,
    lamp,
    deepstone,
    bedrock,
    coal_ore,
    iron_ore,
    gold_ore,
    crystal_ore,
    crafting_table,
    furnace,
    chest,
    tall_grass,
    buttercup,
    poppy,
    bluebell,
    palm_log,
    palm_fronds,
    bamboo,
    scaffold,
    sandstone,
    cactus,
    dead_bush,
    snowy_grass,
    ice,
    fern,
    mud,
    reeds,
    willow_leaves,
    dry_grass,
    acacia_log,
    acacia_leaves,
    /// founds a settlement where it's placed (game/Settlements.zig)
    hearth,
    /// a villager's place in a settlement
    bed,
    // wheat, from planted to ripe (game/Crops.zig)
    wheat_seeds,
    young_wheat,
    ripe_wheat,
    _,

    /// Every named block except air, in declaration order (the player's block palette).
    pub const placeable = blk: {
        const values = @typeInfo(BlockId).@"enum".field_values;
        var list: [values.len - 1]BlockId = undefined;
        for (values[1..], &list) |value, *block| block.* = @fromBackingInt(@intCast(value));
        break :blk list;
    };

    pub const Layer = enum {
        /// not drawn
        none,
        /// a full cube that hides whatever is behind it
        opaque_cube,
        /// fully opaque or fully clear texels (leaves), drawn with the opaque blocks
        cutout,
        /// blended, drawn after everything opaque
        translucent,
        /// a thin upright pole in the middle of the block (`width`), drawn with the opaque
        /// blocks
        stalk,
        /// two crossed upright quads (grass, flowers), drawn with the opaque blocks
        plant,
    };

    pub fn layer(self: BlockId) Layer {
        return switch (self) {
            .air => .none,
            .leaves, .palm_fronds, .scaffold, .willow_leaves, .acacia_leaves => .cutout,
            .bamboo => .stalk,
            .water, .glass, .ice => .translucent,
            .tall_grass, .buttercup, .poppy, .bluebell, .dead_bush, .fern, .reeds, .wheat_seeds, .young_wheat, .ripe_wheat => .plant,
            else => .opaque_cube,
        };
    }

    /// Hides the faces of blocks next to it, and darkens their corners (ambient occlusion).
    pub fn isOpaque(self: BlockId) bool {
        return self.layer() == .opaque_cube;
    }

    /// Whether trees are made of it.
    pub fn isTree(self: BlockId) bool {
        return switch (self) {
            .log,
            .leaves,
            .palm_log,
            .palm_fronds,
            .bamboo,
            .cactus,
            .willow_leaves,
            .acacia_log,
            .acacia_leaves,
            => true,
            else => false,
        };
    }

    /// Grass and flowers: drawn as a cross, walked through, and they need ground under them.
    pub fn isPlant(self: BlockId) bool {
        return self.layer() == .plant;
    }

    /// Blocks movement.
    pub fn isSolid(self: BlockId) bool {
        return self != .air and self != .water and !self.isPlant();
    }

    /// How wide it is, in blocks, around the middle of its cell; as tall as the cell. For
    /// what is drawn as a block or a stalk, and for what bumps into it.
    pub fn width(self: BlockId) f32 {
        return if (self.layer() == .stalk) stalk_width else 1;
    }

    /// `width` of what blocks movement, 0 for the rest.
    pub fn solidWidth(self: BlockId) f32 {
        return if (self.isSolid()) self.width() else 0;
    }

    /// Can be targeted (broken, built against); rays pass through the rest.
    pub fn isTargetable(self: BlockId) bool {
        return self != .air and self != .water;
    }

    /// How much light loses passing into this block, beyond the usual 1 per block;
    /// 15 stops it.
    pub fn lightOpacity(self: BlockId) u4 {
        return switch (self.layer()) {
            .none, .plant, .stalk => 0,
            .opaque_cube => 15,
            .cutout => 1,
            .translucent => if (self == .water) 1 else 0,
        };
    }

    /// Seconds to break by hand in survival, when a tool isn't needed (`minTier` 0).
    /// The right tool divides it by its speed; without a good enough tool, blocks that
    /// need one take three times as long and drop nothing (game/Game.zig).
    pub fn breakSeconds(self: BlockId) f32 {
        return switch (self) {
            .tall_grass, .buttercup, .poppy, .bluebell, .dead_bush, .fern, .reeds, .wheat_seeds, .young_wheat, .ripe_wheat => 0.05,
            .scaffold => 0.2,
            .leaves, .palm_fronds, .willow_leaves, .acacia_leaves, .snow, .bamboo => 0.3,
            .glass, .lamp, .ice, .cactus => 0.45,
            .dirt, .sand, .mud => 0.75,
            .grass, .snowy_grass, .dry_grass, .gravel, .clay => 0.9,
            .sandstone => 1.5,
            .log, .palm_log, .acacia_log, .planks, .crafting_table, .bed => 2.0,
            .chest => 2.5,
            .stone => 2.25,
            .cobblestone, .furnace, .hearth => 2.5,
            .deepstone => 3.25,
            .coal_ore => 3.0,
            .iron_ore => 3.5,
            .gold_ore, .crystal_ore => 4.0,
            // never breaks in survival
            .bedrock => std.math.inf(f32),
            else => 1,
        };
    }

    /// The tool that breaks it faster, if any.
    pub fn toolKind(self: BlockId) ?ToolKind {
        return switch (self) {
            .stone,
            .cobblestone,
            .deepstone,
            .coal_ore,
            .iron_ore,
            .gold_ore,
            .crystal_ore,
            .lamp,
            .glass,
            .furnace,
            .sandstone,
            .ice,
            .hearth,
            => .pickaxe,
            .log,
            .palm_log,
            .acacia_log,
            .planks,
            .crafting_table,
            .chest,
            .bamboo,
            .scaffold,
            .cactus,
            .bed,
            => .axe,
            .grass,
            .snowy_grass,
            .dry_grass,
            .dirt,
            .sand,
            .gravel,
            .clay,
            .snow,
            .mud,
            => .shovel,
            else => null,
        };
    }

    /// Tool tier (1 wood, 2 stone, 3 iron) of the `toolKind` it takes to get anything
    /// out of the block; 0 when hands will do.
    pub fn minTier(self: BlockId) u2 {
        return switch (self) {
            .stone, .cobblestone, .deepstone, .coal_ore, .furnace, .sandstone => 1,
            .iron_ore => 2,
            .gold_ore, .crystal_ore => 3,
            else => 0,
        };
    }

    /// Block light given off, 0..15.
    pub fn lightEmission(self: BlockId) u4 {
        return switch (self) {
            .lamp => 15,
            .hearth => 13,
            // a faint glow, so crystal shows up in a dark cave
            .crystal_ore => 4,
            else => 0,
        };
    }

    /// Whether the face of `self` towards `neighbor` is drawn.
    pub fn faceVisible(self: BlockId, neighbor: BlockId) bool {
        if (neighbor.isOpaque()) return false;
        // no inner surfaces in a body of water or a glass wall; leaves keep theirs so
        // a canopy doesn't look hollow through its gaps
        return neighbor != self or self.layer() != .translucent;
    }

    /// Texture tile per face in mesher order (+X, -X, +Y, -Y, +Z, -Z), or null to draw
    /// the block with its flat `color`.
    pub fn faceTiles(self: BlockId) ?[6]Tile {
        return switch (self) {
            .air => null,
            .grass => sided(.grass_side, .grass_top, .dirt),
            .dirt => all(.dirt),
            .stone => all(.stone),
            .sand => all(.sand),
            .gravel => all(.gravel),
            .snow => all(.snow),
            .log => sided(.log_side, .log_top, .log_top),
            .leaves => all(.leaves),
            .clay => all(.clay),
            .cobblestone => all(.cobblestone),
            .planks => all(.planks),
            .water => all(.water),
            .glass => all(.glass),
            .lamp => all(.lamp),
            .deepstone => all(.deepstone),
            .bedrock => all(.bedrock),
            .coal_ore => all(.coal_ore),
            .iron_ore => all(.iron_ore),
            .gold_ore => all(.gold_ore),
            .crystal_ore => all(.crystal_ore),
            .crafting_table => sided(.crafting_table_side, .crafting_table_top, .planks),
            .furnace => sided(.furnace_front, .furnace_top, .furnace_top),
            .chest => sided(.chest_side, .chest_top, .chest_top),
            .tall_grass => all(.tall_grass),
            .buttercup => all(.buttercup),
            .poppy => all(.poppy),
            .bluebell => all(.bluebell),
            .palm_log => sided(.palm_log_side, .palm_log_top, .palm_log_top),
            .palm_fronds => all(.palm_fronds),
            .bamboo => sided(.bamboo_side, .bamboo_top, .bamboo_top),
            .scaffold => sided(.scaffold_side, .scaffold_top, .scaffold_top),
            .sandstone => sided(.sandstone_side, .sandstone_top, .sandstone_top),
            .cactus => sided(.cactus_side, .cactus_top, .cactus_top),
            .dead_bush => all(.dead_bush),
            .snowy_grass => sided(.snow_side, .snow, .dirt),
            .ice => all(.ice),
            .fern => all(.fern),
            .mud => all(.mud),
            .reeds => all(.reeds),
            .wheat_seeds => all(.wheat_seeds),
            .young_wheat => all(.young_wheat),
            .ripe_wheat => all(.ripe_wheat),
            .willow_leaves => all(.willow_leaves),
            .dry_grass => sided(.dry_grass_side, .dry_grass_top, .dirt),
            .acacia_log => sided(.acacia_log_side, .acacia_log_top, .acacia_log_top),
            .acacia_leaves => all(.acacia_leaves),
            .hearth => sided(.hearth_side, .hearth_top, .cobblestone),
            .bed => sided(.bed_side, .bed_top, .planks),
            _ => null,
        };
    }

    /// sRGB albedo, packed as RGBA8 (R in the low byte). Textured blocks use it where
    /// textures aren't drawn (distant terrain).
    pub fn color(self: BlockId) u32 {
        return switch (self) {
            .air => 0,
            .grass => rgb(0x5d, 0x9e, 0x3a),
            .dirt => rgb(0x86, 0x60, 0x43),
            .stone => rgb(0x80, 0x80, 0x84),
            .sand => rgb(0xdb, 0xcf, 0x8e),
            .gravel => rgb(0x8a, 0x80, 0x7a),
            .snow => rgb(0xf0, 0xf4, 0xf8),
            .log => rgb(0x6b, 0x4f, 0x2c),
            .leaves => rgb(0x3b, 0x7a, 0x2a),
            .clay => rgb(0x9f, 0xa4, 0xb0),
            .cobblestone => rgb(0x6c, 0x6c, 0x6c),
            .planks => rgb(0xb0, 0x8c, 0x56),
            .water => rgb(0x3a, 0x6e, 0xc8),
            .glass => rgb(0xc8, 0xe0, 0xf0),
            .lamp => rgb(0xf4, 0xc8, 0x6a),
            .deepstone => rgb(0x56, 0x57, 0x60),
            .bedrock => rgb(0x50, 0x50, 0x50),
            .coal_ore => rgb(0x2a, 0x2a, 0x2e),
            .iron_ore => rgb(0xc8, 0x94, 0x6e),
            .gold_ore => rgb(0xf0, 0xc8, 0x3c),
            .crystal_ore => rgb(0x6a, 0xe0, 0xe8),
            .crafting_table => rgb(0x9a, 0x6e, 0x40),
            .furnace => rgb(0x70, 0x70, 0x72),
            .chest => rgb(0xa8, 0x7a, 0x44),
            .tall_grass => rgb(0x5a, 0xa0, 0x38),
            .buttercup => rgb(0xf4, 0xd0, 0x2c),
            .poppy => rgb(0xd8, 0x2c, 0x24),
            .bluebell => rgb(0x4c, 0x6c, 0xe0),
            .palm_log => rgb(0x9c, 0x84, 0x62),
            .palm_fronds => rgb(0x4e, 0x9a, 0x2e),
            .bamboo => rgb(0x8c, 0xa8, 0x4a),
            .scaffold => rgb(0xcc, 0xae, 0x68),
            .sandstone => rgb(0xd2, 0xb4, 0x7c),
            .cactus => rgb(0x4e, 0x7a, 0x3a),
            .dead_bush => rgb(0x8a, 0x6a, 0x40),
            .snowy_grass => rgb(0xe8, 0xee, 0xf2),
            .ice => rgb(0xa8, 0xcc, 0xe8),
            .fern => rgb(0x46, 0x80, 0x3a),
            .mud => rgb(0x4e, 0x42, 0x36),
            .reeds => rgb(0x8a, 0x94, 0x50),
            .willow_leaves => rgb(0x5c, 0x80, 0x3e),
            .dry_grass => rgb(0xb0, 0xa0, 0x52),
            .acacia_log => rgb(0x70, 0x60, 0x50),
            .acacia_leaves => rgb(0x6a, 0x88, 0x36),
            .hearth => rgb(0xb0, 0x62, 0x3c),
            .bed => rgb(0xb4, 0x4a, 0x40),
            .wheat_seeds => rgb(0x7c, 0xb0, 0x42),
            .young_wheat => rgb(0x9a, 0xb0, 0x48),
            .ripe_wheat => rgb(0xe0, 0xb4, 0x4a),
            _ => rgb(0xff, 0x00, 0xff),
        };
    }
};

/// Of `BlockId.Layer.stalk`, in blocks: whole texels of 16 and of 32, and narrow enough
/// for the player to get between two of them side by side. voxel.vert has it too.
pub const stalk_width = 6.0 / 16.0;

/// Tiles of `assets/textures/blocks.png` in atlas order (left to right, 16 per row);
/// the atlas is generated from this list by tools/gen_textures.zig.
pub const Tile = enum(u8) {
    grass_top,
    grass_side,
    dirt,
    stone,
    sand,
    gravel,
    snow,
    snow_side,
    log_side,
    log_top,
    leaves,
    clay,
    cobblestone,
    planks,
    water,
    glass,
    lamp,
    deepstone,
    bedrock,
    coal_ore,
    iron_ore,
    gold_ore,
    crystal_ore,
    crafting_table_top,
    crafting_table_side,
    furnace_front,
    furnace_top,
    chest_side,
    chest_top,
    /// overlay on a block being broken, from just started to almost done
    crack_0,
    crack_1,
    crack_2,
    crack_3,
    crack_4,
    crack_5,
    crack_6,
    crack_7,
    crack_8,
    crack_9,
    // icons of the items that aren't blocks (game/item.zig), on a clear background
    stick,
    coal,
    iron_ingot,
    gold_ingot,
    crystal,
    wooden_pickaxe,
    stone_pickaxe,
    iron_pickaxe,
    wooden_axe,
    stone_axe,
    iron_axe,
    wooden_shovel,
    stone_shovel,
    iron_shovel,
    gold_pickaxe,
    gold_axe,
    gold_shovel,
    crystal_pickaxe,
    crystal_axe,
    crystal_shovel,
    apple,
    golden_apple,
    wooden_sword,
    stone_sword,
    iron_sword,
    gold_sword,
    crystal_sword,
    iron_helmet,
    iron_chestplate,
    iron_leggings,
    iron_boots,
    gold_helmet,
    gold_chestplate,
    gold_leggings,
    gold_boots,
    // plants (`BlockId.Layer.plant`), on a clear background
    tall_grass,
    buttercup,
    poppy,
    bluebell,
    palm_log_side,
    palm_log_top,
    palm_fronds,
    bamboo_side,
    bamboo_top,
    scaffold_side,
    scaffold_top,
    sandstone_side,
    sandstone_top,
    cactus_side,
    cactus_top,
    dead_bush,
    ice,
    fern,
    mud,
    reeds,
    willow_leaves,
    dry_grass_top,
    dry_grass_side,
    acacia_log_side,
    acacia_log_top,
    acacia_leaves,
    hearth_side,
    hearth_top,
    bed_side,
    bed_top,
    wheat_seeds,
    young_wheat,
    ripe_wheat,
    // items again
    wheat,
    bread,

    pub const count = @typeInfo(Tile).@"enum".field_names.len;
    pub const crack_stages = 10;

    /// Crack overlay for `stage` in 0..crack_stages.
    pub fn crack(stage: usize) Tile {
        return @fromBackingInt(@intCast(@backingInt(Tile.crack_0) + @min(stage, crack_stages - 1)));
    }
};

/// What a tool is for (game/item.zig has the tools themselves).
/// Swords break nothing faster; they are for fighting.
pub const ToolKind = enum { pickaxe, axe, shovel, sword };

fn all(tile: Tile) [6]Tile {
    return @splat(tile);
}

fn sided(side: Tile, top: Tile, bottom: Tile) [6]Tile {
    return .{ side, side, top, bottom, side, side };
}

fn rgb(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | @as(u32, g) << 8 | @as(u32, b) << 16 | 0xff << 24;
}
