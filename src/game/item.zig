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
    hearth,
    bed,
    wheat_seeds,
    young_wheat,
    ripe_wheat,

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
    wheat,
    bread,
    _,

    comptime {
        const block_info = @typeInfo(BlockId).@"enum";
        for (block_info.field_names, block_info.field_values) |field, value| {
            if (!@hasField(ItemId, field) or @backingInt(@field(ItemId, field)) != value)
                @compileError("ItemId." ++ field ++ " must match BlockId." ++ field);
        }
        const item_enum = @typeInfo(ItemId).@"enum";
        for (item_enum.field_names, item_enum.field_values) |field, value| {
            if (value < first_item and !@hasField(BlockId, field))
                @compileError("ItemId." ++ field ++ " is below first_item but isn't a block");
        }
    }

    /// Every named item except air: the blocks in declaration order, then the rest
    /// (the creative palette).
    pub const all = blk: {
        const values = @typeInfo(ItemId).@"enum".field_values;
        var list: [values.len - 1]ItemId = undefined;
        for (values[1..], &list) |value, *item| item.* = @fromBackingInt(@intCast(value));
        break :blk list;
    };

    pub fn fromBlock(id: BlockId) ItemId {
        return @fromBackingInt(@intCast(@backingInt(id)));
    }

    /// What breaking `id` in survival gives (with a good enough tool), if anything.
    pub fn dropOf(id: BlockId) ?ItemId {
        return switch (id) {
            .air,
            .water,
            .leaves,
            .palm_fronds,
            .willow_leaves,
            .acacia_leaves,
            .glass,
            .ice,
            .bedrock,
            .tall_grass,
            .fern,
            => null,
            .grass, .snowy_grass, .dry_grass => .dirt,
            .dead_bush => .stick,
            .young_wheat => .wheat_seeds,
            .ripe_wheat => .wheat,
            .stone => .cobblestone,
            .coal_ore => .coal,
            .crystal_ore => .crystal,
            else => fromBlock(id),
        };
    }

    /// The block this places, or null for items that aren't blocks.
    pub fn block(self: ItemId) ?BlockId {
        const v = @backingInt(self);
        if (v == 0 or v >= first_item) return null;
        const id: BlockId = @fromBackingInt(@intCast(v));
        return if (std.enums.tagName(BlockId, id) != null) id else null;
    }

    /// Whether it is a known item (a damaged save can hold anything).
    pub fn isNamed(self: ItemId) bool {
        return self != .air and std.enums.tagName(ItemId, self) != null;
    }

    pub fn name(self: ItemId) []const u8 {
        return std.enums.tagName(ItemId, self) orelse "unknown";
    }

    /// The name shown to the player: its tag in title case ("Iron Pickaxe"), or
    /// "Unknown" for a value with no name.
    pub fn displayName(self: ItemId) []const u8 {
        return switch (self) {
            // tags that don't read well title-cased get a case of their own here
            inline else => |id| comptime titleCase(@tagName(id)),
            _ => "Unknown",
        };
    }

    fn titleCase(comptime tag: []const u8) []const u8 {
        comptime {
            @setEvalBranchQuota(10_000);
            var out: [tag.len]u8 = undefined;
            var word_start = true;
            for (tag, &out) |char, *o| {
                if (char == '_') {
                    o.* = ' ';
                    word_start = true;
                } else {
                    o.* = if (word_start) std.ascii.toUpper(char) else char;
                    word_start = false;
                }
            }
            const final = out;
            return &final;
        }
    }

    /// Most of it a slot holds.
    pub fn maxStack(self: ItemId) u8 {
        return if (self.maxDurability() != null) 1 else Stack.max;
    }

    /// Uses a new one has, for a tool or armor; null for everything else.
    pub fn maxDurability(self: ItemId) ?u16 {
        if (self.tool()) |t| return t.durability();
        if (self.armor()) |a| return a.durability();
        return null;
    }

    pub fn armor(self: ItemId) ?Armor {
        const i = itemIndex(self) orelse return null;
        return item_info[i].armor;
    }

    /// What eating one does, for food.
    pub fn food(self: ItemId) ?Food {
        return switch (self) {
            .apple => .{ .hunger = 4 },
            .golden_apple => .{ .hunger = 10, .health = 8 },
            .bread => .{ .hunger = 6 },
            else => null,
        };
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
        const v = @backingInt(self);
        if (v < first_item or v - first_item >= item_info.len) return null;
        return v - first_item;
    }
};

pub const Food = struct {
    /// hunger points it fills
    hunger: u8,
    /// health it gives back at once
    health: u8 = 0,
};

/// What a tool is made of, which decides how fast it works, what it can harvest and
/// how long it lasts.
pub const Material = enum {
    wooden,
    stone,
    iron,
    /// fast but soon worn out
    gold,
    /// the best and longest lasting, from the rare crystal near the bedrock
    crystal,

    /// 1 wood, 2 stone, 3 iron (`BlockId.minTier`)
    pub fn tier(self: Material) u2 {
        return switch (self) {
            .wooden => 1,
            .stone, .gold => 2,
            .iron, .crystal => 3,
        };
    }

    /// How many times faster than by hand it breaks the blocks it's made for.
    pub fn speed(self: Material) f32 {
        return switch (self) {
            .wooden => 2,
            .stone => 4,
            .iron => 6,
            .gold => 10,
            .crystal => 8,
        };
    }

    /// Blocks it breaks before wearing out.
    pub fn durability(self: Material) u16 {
        return switch (self) {
            .wooden => 60,
            .stone => 132,
            .iron => 250,
            .gold => 40,
            .crystal => 1000,
        };
    }
};

pub const Tool = struct {
    kind: block.ToolKind,
    material: Material,

    /// 1 wood, 2 stone, 3 iron (`BlockId.minTier`)
    pub fn tier(self: Tool) u2 {
        return self.material.tier();
    }

    pub fn speed(self: Tool) f32 {
        return self.material.speed();
    }

    pub fn durability(self: Tool) u16 {
        return self.material.durability();
    }

    /// Damage of a hit with it: most with a sword, a little less with an axe.
    pub fn attack(self: Tool) u8 {
        const sword: u8 = switch (self.material) {
            .wooden, .gold => 4,
            .stone => 5,
            .iron => 6,
            .crystal => 7,
        };
        return switch (self.kind) {
            .sword => sword,
            .axe => sword - 1,
            .pickaxe, .shovel => 2,
        };
    }
};

/// Damage of a hit with an empty hand or something that isn't a tool.
pub const hand_attack = 1;

const ItemInfo = struct {
    icon: Tile,
    tool: ?Tool,
    armor: ?Armor,
};

/// Per item from `first_item` on, in value order.
const item_info = blk: {
    @setEvalBranchQuota(20_000);
    const enum_info = @typeInfo(ItemId).@"enum";
    var count = 0;
    for (enum_info.field_values) |value| {
        if (value >= first_item) count += 1;
    }
    var info: [count]ItemInfo = undefined;
    for (enum_info.field_names, enum_info.field_values) |name, value| {
        if (value < first_item) continue;
        info[value - first_item] = .{
            .icon = @field(Tile, name),
            .tool = parseTool(name),
            .armor = parseArmor(name),
        };
    }
    break :blk info;
};

/// "<material>_<kind>", e.g. stone_pickaxe.
fn parseTool(comptime name: []const u8) ?Tool {
    const sep = std.mem.indexOfScalar(u8, name, '_') orelse return null;
    const kind = std.meta.stringToEnum(block.ToolKind, name[sep + 1 ..]) orelse return null;
    const material = std.meta.stringToEnum(Material, name[0..sep]) orelse
        @compileError("unknown tool material in " ++ name);
    return .{ .kind = kind, .material = material };
}

/// "<material>_<piece>", e.g. iron_helmet.
fn parseArmor(comptime name: []const u8) ?Armor {
    const sep = std.mem.indexOfScalar(u8, name, '_') orelse return null;
    const piece = std.meta.stringToEnum(Armor.Piece, name[sep + 1 ..]) orelse return null;
    const material = std.meta.stringToEnum(ArmorMaterial, name[0..sep]) orelse
        @compileError("unknown armor material in " ++ name);
    return .{ .piece = piece, .material = material };
}

pub const ArmorMaterial = enum { iron, gold };

/// A piece of armor: worn in its own slot, it takes some of the damage from hits.
pub const Armor = struct {
    piece: Piece,
    material: ArmorMaterial,

    /// in slot order
    pub const Piece = enum { helmet, chestplate, leggings, boots };

    /// Armor points; each takes 4% off the damage from a hit (Inventory.zig).
    pub fn points(self: Armor) u8 {
        const iron = [4]u8{ 2, 6, 5, 2 };
        const gold = [4]u8{ 2, 5, 3, 1 };
        const i = @backingInt(self.piece);
        return switch (self.material) {
            .iron => iron[i],
            .gold => gold[i],
        };
    }

    /// Hits it takes before wearing out.
    pub fn durability(self: Armor) u16 {
        const iron = [4]u16{ 165, 240, 225, 195 };
        const i = @backingInt(self.piece);
        return switch (self.material) {
            .iron => iron[i],
            .gold => iron[i] / 2,
        };
    }
};

/// Some number of one item, as held in an inventory slot or lying on the ground; empty
/// when `count` is 0.
pub const Stack = struct {
    item: ItemId = .air,
    count: u8 = 0,
    /// uses left, for a tool; 0 otherwise
    durability: u16 = 0,

    pub const max = 64;
    pub const empty: Stack = .{};

    /// `count` of `item`, a tool or armor at full durability.
    pub fn of(item: ItemId, count: u8) Stack {
        const durability: u16 = item.maxDurability() orelse 0;
        return .{
            .item = item,
            .count = count,
            .durability = durability,
        };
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
    try testing.expect(!@as(ItemId, @fromBackingInt(@intCast(5000))).isNamed());
    try testing.expectEqual(null, @as(ItemId, @fromBackingInt(@intCast(5000))).tool());
    try testing.expectEqual(4, ItemId.apple.food().?.hunger);
    try testing.expectEqual(null, ItemId.coal.food());
}

test "tools" {
    try testing.expectEqual(
        Tool{ .kind = .pickaxe, .material = .stone },
        ItemId.stone_pickaxe.tool().?,
    );
    try testing.expectEqual(2, ItemId.stone_pickaxe.tool().?.tier());
    try testing.expectEqual(
        Tool{ .kind = .shovel, .material = .wooden },
        ItemId.wooden_shovel.tool().?,
    );
    // gold is fast and fragile, crystal the best
    const gold = ItemId.gold_pickaxe.tool().?;
    const crystal = ItemId.crystal_pickaxe.tool().?;
    try testing.expect(gold.speed() > ItemId.iron_pickaxe.tool().?.speed());
    try testing.expect(gold.durability() < ItemId.wooden_pickaxe.tool().?.durability());
    try testing.expectEqual(3, crystal.tier());
    try testing.expect(crystal.durability() > ItemId.iron_pickaxe.tool().?.durability());
    try testing.expectEqual(Tool{ .kind = .sword, .material = .iron }, ItemId.iron_sword.tool().?);
    try testing.expect(ItemId.iron_sword.tool().?.attack() > ItemId.iron_axe.tool().?.attack());
    try testing.expect(ItemId.wooden_sword.tool().?.attack() > hand_attack);
}

test "armor" {
    try testing.expectEqual(
        Armor{ .piece = .chestplate, .material = .iron },
        ItemId.iron_chestplate.armor().?,
    );
    try testing.expectEqual(null, ItemId.iron_chestplate.tool());
    try testing.expectEqual(null, ItemId.iron_sword.armor());
    try testing.expectEqual(1, ItemId.gold_boots.maxStack());
    try testing.expectEqual(240, Stack.of(.iron_chestplate, 1).durability);
    try testing.expect(ItemId.gold_helmet.maxDurability().? < ItemId.iron_helmet.maxDurability().?);
    var iron: u8 = 0;
    var gold: u8 = 0;
    for ([_]ItemId{ .iron_helmet, .iron_chestplate, .iron_leggings, .iron_boots }) |id| iron += id.armor().?.points();
    for ([_]ItemId{ .gold_helmet, .gold_chestplate, .gold_leggings, .gold_boots }) |id| gold += id.armor().?.points();
    try testing.expectEqual(15, iron);
    try testing.expectEqual(11, gold);
    try testing.expectEqual(null, ItemId.iron_ingot.tool());
    try testing.expectEqual(1, ItemId.iron_axe.maxStack());
    try testing.expectEqual(64, ItemId.stick.maxStack());
    try testing.expectEqual(250, Stack.of(.iron_axe, 1).durability);
    try testing.expectEqual(0, Stack.of(.dirt, 3).durability);
    try testing.expect(!Stack.of(.iron_axe, 1).stacksWith(Stack.of(.iron_axe, 1)));
    try testing.expect(Stack.of(.coal, 1).stacksWith(Stack.of(.coal, 5)));
}

test "display names" {
    try testing.expectEqualStrings("Iron Pickaxe", ItemId.iron_pickaxe.displayName());
    try testing.expectEqualStrings("Dirt", ItemId.dirt.displayName());
    try testing.expectEqualStrings("Unknown", @as(ItemId, @fromBackingInt(9999)).displayName());
    for (ItemId.all) |id| {
        const shown = id.displayName();
        try testing.expect(shown.len > 0);
        try testing.expect(std.mem.indexOfScalar(u8, shown, '_') == null);
        try testing.expect(std.ascii.isUpper(shown[0]));
    }
}
