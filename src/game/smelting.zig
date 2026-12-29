//! What a furnace smelts and what it burns.

const std = @import("std");
const ItemId = @import("item.zig").ItemId;

/// Seconds to smelt one item.
pub const smelt_seconds = 5;

/// What smelting one `input` gives, if it smelts.
pub fn result(input: ItemId) ?ItemId {
    return switch (input) {
        .iron_ore => .iron_ingot,
        .gold_ore => .gold_ingot,
        .sand => .glass,
        .cobblestone => .stone,
        .log, .palm_log, .acacia_log => .coal,
        else => null,
    };
}

/// Seconds one `id` burns for as fuel; 0 when it doesn't burn.
pub fn fuelSeconds(id: ItemId) f32 {
    return switch (id) {
        .coal => 40,
        .log, .palm_log, .acacia_log, .planks, .crafting_table, .chest => 7.5,
        .stick => 2.5,
        .wooden_pickaxe, .wooden_axe, .wooden_shovel, .wooden_sword => 5,
        else => 0,
    };
}

pub fn isFuel(id: ItemId) bool {
    return fuelSeconds(id) > 0;
}

const testing = std.testing;

test "smelting and fuel" {
    try testing.expectEqual(ItemId.iron_ingot, result(.iron_ore).?);
    try testing.expectEqual(ItemId.glass, result(.sand).?);
    try testing.expectEqual(null, result(.dirt));
    try testing.expect(isFuel(.coal) and isFuel(.planks));
    try testing.expect(!isFuel(.iron_ore));
    // a lump of coal smelts eight items
    try testing.expectEqual(8, fuelSeconds(.coal) / smelt_seconds);
}
