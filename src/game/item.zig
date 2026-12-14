//! Everything an inventory slot can hold: the blocks, plus items that are never placed
//! (sticks, coal, ingots, tools).
//!
//! An `ItemId` below `first_item` is the `BlockId` with the same value; the two enums
//! are kept in step at compile time.

const std = @import("std");
const block = @import("../world.zig").block;
const BlockId = block.BlockId;
const Tile = block.Tile;

/// Value of the first item that isn't a block.
pub const first_item = 256;

pub const ItemId = enum(u16) {
    // blocks, with their `BlockId` values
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

    // items; each has a `Tile` of the same name for its icon
    stick = first_item,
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
    _,

    comptime {
        for (@typeInfo(BlockId).@"enum".fields) |field| {
            if (!@hasField(ItemId, field.name) or @intFromEnum(@field(ItemId, field.name)) != field.value)
                @compileError("ItemId." ++ field.name ++ " must match BlockId." ++ field.name);
        }
        for (@typeInfo(ItemId).@"enum".fields) |field| {
            if (field.value < first_item and !@hasField(BlockId, field.name))
                @compileError("ItemId." ++ field.name ++ " is below first_item but isn't a block");
        }
    }

    /// Every named item except air: the blocks in declaration order, then the rest
    /// (the creative palette).
    pub const all = blk: {
        const fields = @typeInfo(ItemId).@"enum".fields;
        var list: [fields.len - 1]ItemId = undefined;
        for (fields[1..], &list) |field, *item| item.* = @enumFromInt(field.value);
        break :blk list;
    };

    pub fn fromBlock(id: BlockId) ItemId {
        return @enumFromInt(@intFromEnum(id));
    }

    /// What breaking `id` in survival gives (with a good enough tool), if anything.
    pub fn dropOf(id: BlockId) ?ItemId {
        return switch (id) {
            .air, .water, .leaves, .glass, .bedrock => null,
            .grass => .dirt,
            .stone => .cobblestone,
            .coal_ore => .coal,
            .crystal_ore => .crystal,
            else => fromBlock(id),
        };
    }

    /// The block this places, or null for items that aren't blocks.
    pub fn block(self: ItemId) ?BlockId {
        const v = @intFromEnum(self);
        if (v == 0 or v >= first_item) return null;
        const id: BlockId = @enumFromInt(v);
        return if (std.enums.tagName(BlockId, id) != null) id else null;
    }

    /// Whether it is a known item (a damaged save can hold anything).
    pub fn isNamed(self: ItemId) bool {
        return self != .air and std.enums.tagName(ItemId, self) != null;
    }

    pub fn name(self: ItemId) []const u8 {
        return std.enums.tagName(ItemId, self) orelse "unknown";
    }

    /// Most of it a slot holds.
    pub fn maxStack(self: ItemId) u8 {
        return if (self.tool() != null) 1 else Stack.max;
    }

    pub fn tool(self: ItemId) ?Tool {
        const i = itemIndex(self) orelse return null;
        return item_info[i].tool;
    }

    /// Icon of an item that isn't a block.
    pub fn icon(self: ItemId) ?Tile {
        const i = itemIndex(self) orelse return null;
        return item_info[i].icon;
    }

    fn itemIndex(self: ItemId) ?usize {
        const v = @intFromEnum(self);
        if (v < first_item or v - first_item >= item_info.len) return null;
        return v - first_item;
    }
};

pub const Tool = struct {
    kind: block.ToolKind,
    /// 1 wood, 2 stone, 3 iron (`BlockId.minTier`)
    tier: u2,

    /// How many times faster than by hand it breaks the blocks it's made for.
    pub fn speed(self: Tool) f32 {
        return switch (self.tier) {
            0 => 1,
            1 => 2,
            2 => 4,
            3 => 6,
        };
    }

    /// Blocks it breaks before wearing out.
    pub fn durability(self: Tool) u16 {
        return switch (self.tier) {
            0 => 0,
            1 => 60,
            2 => 132,
            3 => 250,
        };
    }
};

const ItemInfo = struct {
    icon: Tile,
    tool: ?Tool,
};

/// Per item from `first_item` on, in value order.
const item_info = blk: {
    @setEvalBranchQuota(20_000);
    const fields = @typeInfo(ItemId).@"enum".fields;
    var count = 0;
    for (fields) |field| {
        if (field.value >= first_item) count += 1;
    }
    var info: [count]ItemInfo = undefined;
    for (fields) |field| {
        if (field.value < first_item) continue;
        info[field.value - first_item] = .{ .icon = @field(Tile, field.name), .tool = parseTool(field.name) };
    }
    break :blk info;
};

/// "<material>_<kind>", e.g. stone_pickaxe.
fn parseTool(comptime name: []const u8) ?Tool {
    const sep = std.mem.indexOfScalar(u8, name, '_') orelse return null;
    const kind = std.meta.stringToEnum(block.ToolKind, name[sep + 1 ..]) orelse return null;
    const tier: u2 = if (std.mem.eql(u8, name[0..sep], "wooden"))
        1
    else if (std.mem.eql(u8, name[0..sep], "stone"))
        2
    else if (std.mem.eql(u8, name[0..sep], "iron"))
        3
    else
        @compileError("unknown tool material in " ++ name);
    return .{ .kind = kind, .tier = tier };
}

/// Some number of one item, as held in an inventory slot or lying on the ground; empty
/// when `count` is 0.
pub const Stack = struct {
    item: ItemId = .air,
    count: u8 = 0,
    /// uses left, for a tool; 0 otherwise
    durability: u16 = 0,

    pub const max = 64;
    pub const empty: Stack = .{};

    /// `count` of `item`, a tool at full durability.
    pub fn of(item: ItemId, count: u8) Stack {
        const durability: u16 = if (item.tool()) |t| t.durability() else 0;
        return .{ .item = item, .count = count, .durability = durability };
    }

    pub fn isEmpty(self: Stack) bool {
        return self.count == 0;
    }

    /// Whether `other` can be added onto this stack: the same item, and one that stacks.
    pub fn stacksWith(self: Stack, other: Stack) bool {
        return self.count > 0 and other.count > 0 and self.item == other.item and self.item.maxStack() > 1;
    }

    /// How many more of `item` fit in this slot.
    pub fn roomFor(self: Stack, item: ItemId) u8 {
        if (self.count == 0) return item.maxStack();
        if (self.item != item) return 0;
        return item.maxStack() -| self.count;
    }
};

const testing = std.testing;

test "blocks and items" {
    try testing.expectEqual(BlockId.dirt, ItemId.dirt.block().?);
    try testing.expectEqual(ItemId.crafting_table, ItemId.fromBlock(.crafting_table));
    try testing.expectEqual(null, ItemId.stick.block());
    try testing.expectEqual(null, ItemId.air.block());
    try testing.expectEqual(Tile.coal, ItemId.coal.icon().?);
    try testing.expectEqual(null, ItemId.dirt.icon());
    try testing.expect(!@as(ItemId, @enumFromInt(5000)).isNamed());
    try testing.expectEqual(null, @as(ItemId, @enumFromInt(5000)).tool());
}

test "tools" {
    try testing.expectEqual(Tool{ .kind = .pickaxe, .tier = 2 }, ItemId.stone_pickaxe.tool().?);
    try testing.expectEqual(Tool{ .kind = .shovel, .tier = 1 }, ItemId.wooden_shovel.tool().?);
    try testing.expectEqual(null, ItemId.iron_ingot.tool());
    try testing.expectEqual(1, ItemId.iron_axe.maxStack());
    try testing.expectEqual(64, ItemId.stick.maxStack());
    try testing.expectEqual(250, Stack.of(.iron_axe, 1).durability);
    try testing.expectEqual(0, Stack.of(.dirt, 3).durability);
    try testing.expect(!Stack.of(.iron_axe, 1).stacksWith(Stack.of(.iron_axe, 1)));
    try testing.expect(Stack.of(.coal, 1).stacksWith(Stack.of(.coal, 5)));
}
