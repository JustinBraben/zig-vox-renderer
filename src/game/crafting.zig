//! Crafting recipes and matching them against a square grid of slots: 2×2 in the
//! inventory screen, 3×3 at a crafting table.
//!
//! A shaped recipe matches anywhere in the grid and mirrored left to right; nothing else
//! may be in the grid. A shapeless one takes its inputs in any slots.

const std = @import("std");
const item = @import("item.zig");
const ItemId = item.ItemId;
const Stack = item.Stack;

const Key = struct { u8, ItemId };

const Shaped = struct {
    /// rows top to bottom, all the same width; ' ' is an empty slot, other characters
    /// are looked up in `key`
    rows: []const []const u8,
    key: []const Key,
    result: ItemId,
    count: u8 = 1,
};

const Shapeless = struct {
    inputs: []const ItemId,
    result: ItemId,
    count: u8 = 1,
};

const shaped = [_]Shaped{
    .{
        .rows = &.{ "P", "P" },
        .key = &.{.{ 'P', .planks }},
        .result = .stick,
        .count = 4,
    },
    .{
        .rows = &.{ "PP", "PP" },
        .key = &.{.{ 'P', .planks }},
        .result = .crafting_table,
    },
    // a torch-like lamp, to light up caves
    .{
        .rows = &.{ "C", "S" },
        .key = &.{ .{ 'C', .coal }, .{ 'S', .stick } },
        .result = .lamp,
        .count = 4,
    },
    // for building higher than the player reaches (Blueprint.zig)
    .{
        .rows = &.{ "BB", "SS" },
        .key = &.{ .{ 'B', .bamboo }, .{ 'S', .stick } },
        .result = .scaffold,
        .count = 4,
    },
    .{
        .rows = &.{ "SS", "SS" },
        .key = &.{.{ 'S', .sand }},
        .result = .sandstone,
    },
    ring(.cobblestone, .furnace),
    ring(.planks, .chest),
    // the middle of a settlement (Settlements.zig), and room in it for one villager
    .{
        .rows = &.{ "CCC", "CKC", "CCC" },
        .key = &.{ .{ 'C', .cobblestone }, .{ 'K', .coal } },
        .result = .hearth,
    },
    .{
        .rows = &.{ "PPP", "S S" },
        .key = &.{ .{ 'P', .planks }, .{ 'S', .stick } },
        .result = .bed,
    },
    .{
        .rows = &.{ "GGG", "GAG", "GGG" },
        .key = &.{ .{ 'G', .gold_ingot }, .{ 'A', .apple } },
        .result = .golden_apple,
    },
    // farmers make it the same way (Farmer.zig)
    .{
        .rows = &.{"WWW"},
        .key = &.{.{ 'W', .wheat }},
        .result = .bread,
    },
} ++ armor(.iron_ingot, .iron_helmet, .iron_chestplate, .iron_leggings, .iron_boots) ++
    armor(
        .gold_ingot,
        .gold_helmet,
        .gold_chestplate,
        .gold_leggings,
        .gold_boots,
    ) ++ tools(
    .planks,
    .wooden_pickaxe,
    .wooden_axe,
    .wooden_shovel,
    .wooden_sword,
) ++
    tools(.cobblestone, .stone_pickaxe, .stone_axe, .stone_shovel, .stone_sword) ++
    tools(.iron_ingot, .iron_pickaxe, .iron_axe, .iron_shovel, .iron_sword) ++
    tools(.gold_ingot, .gold_pickaxe, .gold_axe, .gold_shovel, .gold_sword) ++
    tools(.crystal, .crystal_pickaxe, .crystal_axe, .crystal_shovel, .crystal_sword);

const shapeless = [_]Shapeless{
    .{
        .inputs = &.{.log},
        .result = .planks,
        .count = 4,
    },
    .{
        .inputs = &.{.palm_log},
        .result = .planks,
        .count = 4,
    },
    .{
        .inputs = &.{.acacia_log},
        .result = .planks,
        .count = 4,
    },
};

/// Eight of `material` around an empty middle.
fn ring(material: ItemId, result: ItemId) Shaped {
    return .{
        .rows = &.{ "MMM", "M M", "MMM" },
        .key = &.{.{ 'M', material }},
        .result = result,
    };
}

fn armor(
    material: ItemId,
    helmet: ItemId,
    chestplate: ItemId,
    leggings: ItemId,
    boots: ItemId,
) [4]Shaped {
    const key: []const Key = &.{.{ 'M', material }};
    return .{
        .{
            .rows = &.{ "MMM", "M M" },
            .key = key,
            .result = helmet,
        },
        .{
            .rows = &.{ "M M", "MMM", "MMM" },
            .key = key,
            .result = chestplate,
        },
        .{
            .rows = &.{ "MMM", "M M", "M M" },
            .key = key,
            .result = leggings,
        },
        .{
            .rows = &.{ "M M", "M M" },
            .key = key,
            .result = boots,
        },
    };
}

fn tools(material: ItemId, pickaxe: ItemId, axe: ItemId, shovel: ItemId, sword: ItemId) [4]Shaped {
    const key: []const Key = &.{ .{ 'M', material }, .{ 'S', .stick } };
    return .{
        .{
            .rows = &.{ "MMM", " S ", " S " },
            .key = key,
            .result = pickaxe,
        },
        .{
            .rows = &.{ "MM", "MS", " S" },
            .key = key,
            .result = axe,
        },
        .{
            .rows = &.{ "M", "S", "S" },
            .key = key,
            .result = shovel,
        },
        .{
            .rows = &.{ "M", "M", "S" },
            .key = key,
            .result = sword,
        },
    };
}

/// What `grid` (`width`² slots, row by row) crafts, if anything.
pub fn match(grid: []const Stack, width: usize) ?Stack {
    std.debug.assert(grid.len == width * width);
    const box = bounds(grid, width) orelse return null;
    for (shaped) |recipe| {
        if (matchesShaped(
            recipe,
            grid,
            width,
            box,
            false,
        ) or matchesShaped(
            recipe,
            grid,
            width,
            box,
            true,
        ))
            return .of(recipe.result, recipe.count);
    }
    for (shapeless) |recipe| {
        if (matchesShapeless(recipe, grid)) return .of(recipe.result, recipe.count);
    }
    return null;
}

/// Uses up one of every input in `grid`, after taking what it crafts.
pub fn consume(grid: []Stack) void {
    for (grid) |*slot| {
        if (slot.count == 0) continue;
        slot.count -= 1;
        if (slot.count == 0) slot.* = .{};
    }
}

/// The smallest rectangle around the filled slots: x, y, width, height.
const Box = struct { x: usize, y: usize, w: usize, h: usize };

fn bounds(grid: []const Stack, width: usize) ?Box {
    var min_x: usize = width;
    var min_y: usize = width;
    var max_x: usize = 0;
    var max_y: usize = 0;
    for (grid, 0..) |slot, i| {
        if (slot.count == 0) continue;
        const x = i % width;
        const y = i / width;
        min_x = @min(min_x, x);
        min_y = @min(min_y, y);
        max_x = @max(max_x, x);
        max_y = @max(max_y, y);
    }
    if (min_x == width) return null;
    return .{
        .x = min_x,
        .y = min_y,
        .w = max_x - min_x + 1,
        .h = max_y - min_y + 1,
    };
}

fn matchesShaped(recipe: Shaped, grid: []const Stack, width: usize, box: Box, mirrored: bool) bool {
    const pw = recipe.rows[0].len;
    if (box.w != pw or box.h != recipe.rows.len) return false;
    for (recipe.rows, 0..) |row, y| {
        for (0..pw) |x| {
            const ch = row[if (mirrored) pw - 1 - x else x];
            const slot = grid[(box.y + y) * width + box.x + x];
            const have: ItemId = if (slot.count == 0) .air else slot.item;
            if (have != lookup(recipe.key, ch)) return false;
        }
    }
    return true;
}

fn lookup(key: []const Key, ch: u8) ItemId {
    if (ch == ' ') return .air;
    for (key) |k| {
        if (k[0] == ch) return k[1];
    }
    unreachable;
}

fn matchesShapeless(recipe: Shapeless, grid: []const Stack) bool {
    var filled: usize = 0;
    for (grid) |slot| filled += @intFromBool(slot.count > 0);
    if (filled != recipe.inputs.len) return false;
    var used: [9]bool = @splat(false);
    next: for (recipe.inputs) |input| {
        for (grid, 0..) |slot, i| {
            if (used[i] or slot.count == 0 or slot.item != input) continue;
            used[i] = true;
            continue :next;
        }
        return false;
    }
    return true;
}

comptime {
    for (shaped) |recipe| {
        for (recipe.rows) |row| {
            if (row.len != recipe.rows[0].len) @compileError("recipe rows differ in width");
            for (row) |ch| _ = lookup(recipe.key, ch);
        }
        if (recipe.rows.len > 3 or recipe.rows[0].len > 3) @compileError("recipe bigger than 3×3");
    }
}

const testing = std.testing;

/// A grid from rows of single-letter item codes.
fn testGrid(comptime width: usize, rows: []const []const u8) [width * width]Stack {
    var out: [width * width]Stack = @splat(.{});
    for (rows, 0..) |row, y| {
        for (row, 0..) |ch, x| {
            const id: ItemId = switch (ch) {
                ' ' => continue,
                'P' => .planks,
                'S' => .stick,
                'C' => .cobblestone,
                'I' => .iron_ingot,
                'L' => .log,
                'K' => .coal,
                'O' => .iron_ore,
                'D' => .dirt,
                'G' => .gold_ingot,
                'X' => .crystal,
                'A' => .apple,
                else => unreachable,
            };
            out[y * width + x] = .of(id, 3);
        }
    }
    return out;
}

test "shaped recipes match anywhere in the grid" {
    const a = testGrid(3, &.{ "P  ", "P  ", "   " });
    try testing.expectEqual(Stack.of(.stick, 4), match(&a, 3).?);
    const b = testGrid(3, &.{ "   ", "  P", "  P" });
    try testing.expectEqual(Stack.of(.stick, 4), match(&b, 3).?);
    const c = testGrid(2, &.{ " P", " P" });
    try testing.expectEqual(Stack.of(.stick, 4), match(&c, 2).?);
}

test "tools need the right shape, and mirrored works" {
    const pick = testGrid(3, &.{ "CCC", " S ", " S " });
    try testing.expectEqual(ItemId.stone_pickaxe, match(&pick, 3).?.item);
    try testing.expectEqual(132, match(&pick, 3).?.durability);
    const axe = testGrid(3, &.{ "II ", "IS ", " S " });
    try testing.expectEqual(ItemId.iron_axe, match(&axe, 3).?.item);
    const mirrored = testGrid(3, &.{ " II", " SI", " S " });
    try testing.expectEqual(ItemId.iron_axe, match(&mirrored, 3).?.item);
    const wrong = testGrid(3, &.{ "CCC", " S ", " SD" });
    try testing.expectEqual(null, match(&wrong, 3));
    const mixed = testGrid(3, &.{ "CPC", " S ", " S " });
    try testing.expectEqual(null, match(&mixed, 3));
}

test "gold and crystal make tools" {
    const gold = testGrid(3, &.{ "GGG", " S ", " S " });
    try testing.expectEqual(ItemId.gold_pickaxe, match(&gold, 3).?.item);
    const shovel = testGrid(3, &.{ " X ", " S ", " S " });
    try testing.expectEqual(ItemId.crystal_shovel, match(&shovel, 3).?.item);
    const sword = testGrid(3, &.{ "  I", "  I", "  S" });
    try testing.expectEqual(ItemId.iron_sword, match(&sword, 3).?.item);
}

test "eight gold ingots around an apple make a golden apple" {
    const g = testGrid(3, &.{ "GGG", "GAG", "GGG" });
    try testing.expectEqual(Stack.of(.golden_apple, 1), match(&g, 3).?);
}

test "ingots make armor" {
    const helmet = testGrid(3, &.{ "   ", "III", "I I" });
    try testing.expectEqual(ItemId.iron_helmet, match(&helmet, 3).?.item);
    const chest = testGrid(3, &.{ "G G", "GGG", "GGG" });
    try testing.expectEqual(ItemId.gold_chestplate, match(&chest, 3).?.item);
    const legs = testGrid(3, &.{ "III", "I I", "I I" });
    try testing.expectEqual(ItemId.iron_leggings, match(&legs, 3).?.item);
    const boots3 = testGrid(3, &.{ "G G", "G G", "   " });
    try testing.expectEqual(ItemId.gold_boots, match(&boots3, 3).?.item);
}

test "a 2×2 grid can't hold a 3-wide recipe" {
    const g = testGrid(2, &.{ "PP", "PP" });
    try testing.expectEqual(ItemId.crafting_table, match(&g, 2).?.item);
    const sticks = testGrid(2, &.{ "PS", " S" });
    try testing.expectEqual(null, match(&sticks, 2));
}

test "shapeless recipes take their inputs in any slots" {
    const a = testGrid(3, &.{ "   ", "   ", "  L" });
    try testing.expectEqual(Stack.of(.planks, 4), match(&a, 3).?);
    const b = testGrid(2, &.{ " L", "  " });
    try testing.expectEqual(Stack.of(.planks, 4), match(&b, 2).?);
    const extra = testGrid(2, &.{ "LL", "  " });
    try testing.expectEqual(null, match(&extra, 2));
    // smelting takes a furnace now
    const ore = testGrid(3, &.{ "   ", " K ", "O  " });
    try testing.expectEqual(null, match(&ore, 3));
    const empty = testGrid(3, &.{});
    try testing.expectEqual(null, match(&empty, 3));
}

test "rings make a furnace and a chest, and need the middle empty" {
    const furnace = testGrid(3, &.{ "CCC", "C C", "CCC" });
    try testing.expectEqual(Stack.of(.furnace, 1), match(&furnace, 3).?);
    const chest = testGrid(3, &.{ "PPP", "P P", "PPP" });
    try testing.expectEqual(Stack.of(.chest, 1), match(&chest, 3).?);
    const full = testGrid(3, &.{ "CCC", "CCC", "CCC" });
    try testing.expectEqual(null, match(&full, 3));
}

test "consume takes one of each input" {
    var g = testGrid(2, &.{ "OK", "  " });
    g[1].count = 1;
    consume(&g);
    try testing.expectEqual(Stack.of(.iron_ore, 2), g[0]);
    try testing.expectEqual(Stack{}, g[1]);
}
