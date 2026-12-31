//! The gatherer's job: a villager (Villagers.zig) digs what is marked to be dug
//! (`Blueprint.Clear`) on their settlement's land, and brings what lies on it to its
//! chests: what they dug, and what anyone else left.
//!
//! They dig with the best tool there is in storage, and leave blocks that would give
//! nothing without a better one: `Villager.lacks` then says which. Tools go back when
//! there is nothing left to do.

const std = @import("std");
const pathfind = @import("pathfind.zig");
const Game = @import("Game.zig");
const Blueprint = @import("Blueprint.zig");
const Inventory = @import("Inventory.zig");
const Settlements = @import("Settlements.zig");
const Order = @import("Orders.zig").Order;
const jobs = @import("jobs.zig");
const ItemId = @import("item.zig").ItemId;
const BlockId = @import("../world.zig").BlockId;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Villager = entities.Villager;
const Item = entities.Item;

/// with this much on them, tools aside, they go and put it away
const full_load = 48;
/// what lies this near (blocks, level) is picked up before they dig on
const near = 6.0;

/// The next thing for the gatherer whom `game` acts for to do. As `jobs.next`.
pub fn next(game: *Game, world: anytype, hearth: [3]i32, settlement: Entity) !?Order {
    const registry = &game.registry;
    const who = game.player;
    const own = registry.get(Villager, who);
    const carried = load(&game.seatConst().inventory);
    if (carried >= full_load) {
        if (putLoadAway(game, world, settlement)) |order| return order;
        // no room for more
        own.lacks = .chest;
        return null;
    }

    const lying = nearestItem(game, settlement);
    if (lying) |item| if (item.distance <= near * near) return fetch(game, item);

    var stock_buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    const stock = Settlements.stored(registry, &game.containers, settlement, &stock_buf);
    const pos = game.bodyConst().motion.position;
    var best: ?jobs.Best = null;
    var it = registry.view(.{ Blueprint.Planned, Blueprint.Clear });
    while (it.next()) |e| {
        const cell = it.get(Blueprint.Planned, e).cell;
        if (!Settlements.covers(hearth, cell) or registry.has(jobs.Skipped, e)) continue;
        if (!Settlements.owns(registry, settlement, cell)) continue;
        if (jobs.claimedByOther(registry, e, who) or jobs.playerIsOn(registry, cell)) continue;
        const id = world.getBlock(cell[0], cell[1], cell[2]) orelse continue;
        if (!Blueprint.clearable(id)) continue;
        const here: jobs.Best = .{
            .e = e,
            .cell = cell,
            .distance = Blueprint.levelDistance(pos, cell),
        };
        if (best) |b| {
            if (cell[1] < b.cell[1]) continue;
            if (cell[1] == b.cell[1] and !here.before(b)) continue;
        }
        if (id.minTier() > 0 and toolFor(game, stock, id) == null) {
            own.lacks = simplestFor(id);
            continue;
        }
        best = here;
    }
    if (best) |b| {
        const id = world.getBlock(b.cell[0], b.cell[1], b.cell[2]).?;
        if (toolFor(game, stock, id)) |tool| {
            if (game.seatConst().inventory.countOf(tool) == 0) {
                if (jobs.chestFor(game, world, settlement, tool, .take)) |chest| return .{ .take = .{
                    .cell = chest,
                    .item = tool,
                    .count = 1,
                } };
            }
            hold(&game.seat().inventory, tool);
        } else holdNoTool(&game.seat().inventory);
        try jobs.claim(registry, b.e, who);
        return .{ .dig = b.cell };
    }
    if (lying) |item| return fetch(game, item);
    if (jobs.putAway(game, world, settlement)) |order| return order;
    if (carried > 0) own.lacks = .chest;
    return null;
}

const Lying = struct { e: Entity, distance: f64 };

fn fetch(game: *Game, item: Lying) !?Order {
    try jobs.claim(&game.registry, item.e, game.player);
    const at = game.registry.get(Item, item.e).motion.position;
    return .{ .walk = pathfind.cellAt(at + @Vector(3, f64){ 0, 0.1, 0 }) };
}

/// The nearest item lying on the land of `settlement` that nobody is on and that the
/// villager has room for.
fn nearestItem(game: *Game, settlement: Entity) ?Lying {
    const registry = &game.registry;
    const pos = game.bodyConst().motion.position;
    var best: ?Lying = null;
    var it = registry.view(.{Item});
    while (it.next()) |e| {
        const item = it.get(Item, e);
        const cell = pathfind.cellAt(item.motion.position);
        const distance = Blueprint.levelDistance(pos, cell);
        if (best) |b| if (distance >= b.distance) continue;
        if (registry.has(jobs.Skipped, e) or jobs.claimedByOther(registry, e, game.player)) continue;
        if (!Settlements.owns(registry, settlement, cell)) continue;
        for (game.seatConst().inventory.slots) |slot| {
            if (slot.count == 0 or (slot.item == item.stack.item and slot.roomFor(slot.item) > 0)) break;
        } else continue;
        best = .{ .e = e, .distance = distance };
    }
    return best;
}

/// How many things are carried, tools aside.
fn load(inventory: *const Inventory) u32 {
    var n: u32 = 0;
    for (inventory.slots) |slot| {
        if (slot.count > 0 and slot.item.tool() == null) n += slot.count;
    }
    return n;
}

/// What they carry goes into a chest, but for tools, which they still need.
fn putLoadAway(game: *const Game, world: anytype, settlement: Entity) ?Order {
    for (game.seatConst().inventory.slots) |slot| {
        if (slot.count == 0 or slot.item.tool() != null) continue;
        const chest = jobs.chestFor(game, world, settlement, slot.item, .store) orelse continue;
        return .{ .store = .{ .cell = chest, .item = slot.item } };
    }
    return null;
}

/// The fastest tool carried or in `stock` that digs `id` for its drop; null when hands do
/// as well.
fn toolFor(game: *const Game, stock: []const Blueprint.Need, id: BlockId) ?ItemId {
    const kind = id.toolKind() orelse return null;
    var best: ?ItemId = null;
    for (std.enums.values(ItemId)) |item| {
        const tool = item.tool() orelse continue;
        if (tool.kind != kind or !Game.canHarvest(id, tool)) continue;
        if (best) |b| if (tool.speed() <= b.tool().?.speed()) continue;
        if (jobs.has(game, stock, item)) best = item;
    }
    return best;
}

/// The least tool that digs `id` for its drop.
fn simplestFor(id: BlockId) ?ItemId {
    const kind = id.toolKind() orelse return null;
    var best: ?ItemId = null;
    for (std.enums.values(ItemId)) |item| {
        const tool = item.tool() orelse continue;
        if (tool.kind != kind or !Game.canHarvest(id, tool)) continue;
        // gold digs like stone, but nobody would make one for it
        if (tool.material == .gold) continue;
        if (best) |b| if (tool.tier() >= b.tool().?.tier()) continue;
        best = item;
    }
    return best;
}

/// Takes `tool`, which is carried, in hand.
fn hold(inventory: *Inventory, tool: ItemId) void {
    for (&inventory.slots, 0..) |*slot, i| {
        if (slot.count == 0 or slot.item != tool) continue;
        if (i < Inventory.hotbar) {
            inventory.selected = @intCast(i);
        } else {
            std.mem.swap(@TypeOf(slot.*), slot, &inventory.slots[0]);
            inventory.selected = 0;
        }
        return;
    }
}

/// So as not to wear a tool on what it is no good for.
fn holdNoTool(inventory: *Inventory) void {
    for (inventory.slots[0..Inventory.hotbar], 0..) |slot, i| {
        if (slot.count > 0 and slot.item.tool() != null) continue;
        inventory.selected = @intCast(i);
        return;
    }
}

const testing = std.testing;
const Villagers = @import("Villagers.zig");
const Items = @import("Items.zig");
const Builder = @import("Builder.zig");
const TestWorld = Game.TestWorld;
const test_dt = 1.0 / 60.0;

fn stockOf(game: *const Game, item: ItemId) u32 {
    const settlement = game.settlements.at(&game.registry, .{ 0, 0, 0 }).?;
    var buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    for (Settlements.stored(&game.registry, &game.containers, settlement, &buf)) |kind| {
        if (kind.item == item) return kind.count;
    }
    return 0;
}

test "a gatherer digs what's marked with a tool from storage, and stores what drops" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Builder.testSettlement(&world, &.{ .of(.wooden_pickaxe, 1), .of(.stone_pickaxe, 1) });
    defer game.deinit();
    const e = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .gatherer);
    for (6..9) |x| for (5..7) |z| {
        const cell = [3]i32{ @intCast(x), 0, @intCast(z) };
        try world.setBlock(cell[0], 0, cell[2], if (x == 6) .dirt else .stone);
        try testing.expect(try game.blueprint.putClear(&game.registry, cell));
    };
    // what someone left there, and what lies on nobody's land
    _ = try Items.spawn(&game.registry, .of(.glass, 3), .{ -8.5, 0, 2.5 }, .{ 0, 0, 0 }, 0);
    _ = try Items.spawn(&game.registry, .of(.glass, 3), .{ 50.5, 0, 2.5 }, .{ 0, 0, 0 }, 0);
    for (0..60 * 90) |_| {
        try Villagers.step(&game, &world, test_dt);
        _ = game.step(&world, test_dt);
    }
    try testing.expectEqual(0, game.blueprint.count());
    try testing.expectEqual(4, stockOf(&game, .cobblestone));
    try testing.expectEqual(2, stockOf(&game, .dirt));
    try testing.expectEqual(3, stockOf(&game, .glass));
    try testing.expectEqual(1, Items.count(&game.registry));
    // the better tool was used, and both are back
    try testing.expectEqual(1, stockOf(&game, .wooden_pickaxe));
    try testing.expectEqual(1, stockOf(&game, .stone_pickaxe));
    const chest = game.registry.storageConst(entities.Chest).values.items[0];
    for (chest.slots) |slot| if (slot.count > 0) if (slot.item.tool()) |tool| {
        const uses: u16 = if (slot.item == .stone_pickaxe) 4 else 0;
        try testing.expectEqual(tool.durability() - uses, slot.durability);
    };
    try testing.expectEqual(null, game.registry.get(Villager, e).lacks);
}

test "a gatherer leaves what needs a better tool, and says which" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Builder.testSettlement(&world, &.{.of(.wooden_pickaxe, 1)});
    defer game.deinit();
    const e = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .gatherer);
    try world.setBlock(6, 0, 5, .iron_ore);
    _ = try game.blueprint.putClear(&game.registry, .{ 6, 0, 5 });
    for (0..60 * 20) |_| try Villagers.step(&game, &world, test_dt);
    try testing.expectEqual(.iron_ore, world.getBlock(6, 0, 5).?);
    try testing.expectEqual(ItemId.stone_pickaxe, game.registry.get(Villager, e).lacks.?);
}

test "builders leave the digging to a gatherer, but for what they build on" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Builder.testSettlement(&world, &.{.of(.planks, 1)});
    defer game.deinit();
    _ = try Builder.testVillager(&game, .{ 1.5, 0, 3.5 }, .builder);
    const lazy = try Builder.testVillager(&game, .{ 1.5, 0, -3.5 }, .gatherer);
    // they don't get to it
    game.registry.get(Villager, lazy).rest = 1000;
    for ([_]i32{ 5, 8 }) |x| {
        try world.setBlock(x, 0, 5, .dirt);
        _ = try game.blueprint.putClear(&game.registry, .{ x, 0, 5 });
    }
    _ = try game.blueprint.put(&game.registry, .{ 8, 0, 5 }, .planks);
    for (0..60 * 25) |_| try Villagers.step(&game, &world, test_dt);
    try testing.expectEqual(.dirt, world.getBlock(5, 0, 5).?);
    try testing.expectEqual(.planks, world.getBlock(8, 0, 5).?);
}
