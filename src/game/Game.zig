//! Survival and creative rules on top of the world and the player: the inventory and
//! crafting, chests and furnaces, breaking and placing blocks, tools, dropped items,
//! health and fall damage.
//!
//! In survival, blocks take time to break (`breakTime`: the right tool is faster, some
//! blocks need one) and drop an item, placing uses up blocks from the hotbar, tools wear
//! out, falls hurt and there is no flying. Creative breaks blocks at once, never runs
//! out of them and can pick any block it points at.

const std = @import("std");
const Allocator = std.mem.Allocator;
const BlockId = @import("../world.zig").BlockId;
const raycast = @import("../world.zig").raycast;
const math = @import("../math.zig");
const Player = @import("../Player.zig");
const Inventory = @import("Inventory.zig");
const Items = @import("Items.zig");
const crafting = @import("crafting.zig");
const smelting = @import("smelting.zig");
const Containers = @import("Containers.zig");
const Furnace = Containers.Furnace;
const item = @import("item.zig");
const ItemId = item.ItemId;
const Stack = item.Stack;
const Tool = item.Tool;

const Pos = @Vector(3, f64);

const Game = @This();

pub const Mode = enum { survival, creative };

pub const max_health = 20;
/// falls up to this many blocks don't hurt; each block beyond costs 1 health
const safe_fall = 3;
/// seconds per health point regained
const regen_seconds = 4;
/// seconds the screen flashes red after being hurt
pub const hurt_seconds = 0.5;
/// seconds before a broken block's drop can be picked up
const drop_pickup_delay = 0.25;
/// seconds before a thrown block can be picked up again, and how fast it's thrown
const throw_pickup_delay = 1.5;
const throw_speed = 6;

/// A block being broken in survival.
pub const Mining = struct {
    block: [3]i32,
    /// 0..1 of the block's break time
    progress: f32 = 0,
};

/// An open inventory screen, and the size of its crafting grid.
pub const Screen = enum {
    /// E: the inventory with a 2×2 grid
    inventory,
    /// right click on a crafting table: 3×3
    table,
    /// right click on a chest or a furnace: its slots instead of a grid
    chest,
    furnace,

    pub fn gridWidth(self: Screen) usize {
        return switch (self) {
            .inventory => 2,
            .table => 3,
            .chest, .furnace => 0,
        };
    }
};

/// A slot of an open screen.
pub const SlotRef = union(enum) {
    inventory: usize,
    craft: usize,
    result,
    /// creative's item palette
    palette: ItemId,
    /// a slot of the open chest, or of the furnace (`Furnace.input`, `fuel`, `output`)
    container: usize,
};

/// What happened in a `step`.
pub const Events = struct {
    /// blocks picked up
    picked: u32 = 0,
    died: bool = false,
};

allocator: Allocator,
mode: Mode = .survival,
inventory: Inventory = .{},
health: u8 = max_health,
items: Items = .{},
containers: Containers = .{},
/// position of the chest or furnace whose screen is open
container: ?[3]i32 = null,
mining: ?Mining = null,
regen_timer: f32 = 0,
/// counts down from `hurt_seconds` after taking damage
hurt_timer: f32 = 0,
/// where the player comes back after dying
spawn: Pos,
screen: ?Screen = null,
/// the crafting grid, row by row, `screen.gridWidth()` wide
craft: [9]Stack = @splat(.{}),
/// the stack carried by the mouse in a screen
cursor: Stack = .{},
rng: std.Random.DefaultPrng,

pub fn init(allocator: Allocator, spawn: Pos) Game {
    return .{ .allocator = allocator, .spawn = spawn, .rng = .init(0x5eed) };
}

pub fn deinit(self: *Game) void {
    self.items.deinit(self.allocator);
    self.containers.deinit(self.allocator);
}

pub fn setMode(self: *Game, mode: Mode, player: *Player) void {
    self.mode = mode;
    self.mining = null;
    switch (mode) {
        .survival => player.setFlying(false),
        .creative => self.inventory.fillEmpty(),
    }
}

/// One fixed step, after the player's: fall damage, dropped items, healing, dying.
/// `world` as for `Items.step`.
pub fn step(self: *Game, world: anytype, player: *Player, dt: f64) Events {
    var events: Events = .{};
    if (player.takeLanding()) |fall| {
        if (self.mode == .survival and fall > safe_fall) self.hurt(@intFromFloat(@ceil(fall - safe_fall)));
    }
    self.items.step(world, dt);
    self.containers.step(@floatCast(dt));
    events.picked = self.items.collect(player, &self.inventory);

    const seconds: f32 = @floatCast(dt);
    self.hurt_timer = @max(self.hurt_timer - seconds, 0);
    if (self.health == 0) {
        self.respawn(player);
        events.died = true;
    } else if (self.health < max_health and self.mode == .survival) {
        self.regen_timer += seconds;
        if (self.regen_timer >= regen_seconds) {
            self.health += 1;
            self.regen_timer = 0;
        }
    } else {
        self.regen_timer = 0;
    }
    return events;
}

pub fn hurt(self: *Game, amount: u32) void {
    self.health -|= @intCast(@min(amount, max_health));
    self.hurt_timer = hurt_seconds;
    self.regen_timer = 0;
}

/// Back at the spawn point with full health; the hotbar is kept.
fn respawn(self: *Game, player: *Player) void {
    player.* = .init(self.spawn);
    self.health = max_health;
    self.mining = null;
}

/// The chests, furnaces and dropped items, as saved in `entities.dat`: the containers
/// (Containers.zig), then the items (Items.zig).
pub fn encodeEntities(self: *const Game, out: *std.ArrayList(u8)) !void {
    try self.containers.encode(self.allocator, out);
    try self.items.encode(self.allocator, out);
}

/// Replaces the containers and dropped items with those in `data` (from
/// `encodeEntities`). Files saved before items were have no items. On error, what was
/// read so far is kept.
pub fn decodeEntities(self: *Game, data: []const u8) !void {
    self.items.items.clearRetainingCapacity();
    const used = try self.containers.decode(self.allocator, data);
    if (used == data.len) return;
    try self.items.decode(self.allocator, data[used..]);
}

/// Breaks the block at `target`: in survival over time while `held` (returning to 0
/// when the target changes or the button is let go), in creative at once when
/// `clicked`. Returns whether it broke. `world.setBlock(x, y, z, BlockId) !void`.
pub fn dig(self: *Game, world: anytype, target: ?raycast.Hit, held: bool, clicked: bool, dt: f32) !bool {
    const hit = target orelse {
        self.mining = null;
        return false;
    };
    const b = hit.block;
    if (self.mode == .creative) {
        self.mining = null;
        if (!clicked) return false;
        try world.setBlock(b[0], b[1], b[2], .air);
        try self.spillContainer(b);
        return true;
    }
    if (!held) {
        self.mining = null;
        return false;
    }
    var mining: Mining = .{ .block = b };
    if (self.mining) |m| {
        if (std.meta.eql(m.block, b)) mining = m;
    }
    const tool = self.heldTool();
    mining.progress += dt / breakTime(hit.id, tool);
    if (mining.progress < 1) {
        self.mining = mining;
        return false;
    }
    self.mining = null;
    try world.setBlock(b[0], b[1], b[2], .air);
    try self.spillContainer(b);
    if (tool != null) self.wearHeld();
    const drop = if (canHarvest(hit.id, tool)) ItemId.dropOf(hit.id) else null;
    if (drop) |id| try self.dropAt(b, .of(id, 1));
    return true;
}

/// Pops `stack` out of block `b` as a dropped item.
fn dropAt(self: *Game, b: [3]i32, stack: Stack) !void {
    const random = self.rng.random();
    const center: Pos = .{ @as(f64, @floatFromInt(b[0])) + 0.5, @as(f64, @floatFromInt(b[1])) + 0.25, @as(f64, @floatFromInt(b[2])) + 0.5 };
    const velocity: Pos = .{ random.float(f64) * 2 - 1, 3, random.float(f64) * 2 - 1 };
    try self.items.spawn(self.allocator, stack, center, velocity, drop_pickup_delay);
}

/// The chest or furnace that was at the broken block `b`, if any, goes away and drops
/// everything it held.
fn spillContainer(self: *Game, b: [3]i32) !void {
    var entity = self.containers.remove(b) orelse return;
    if (self.container) |open| {
        if (std.meta.eql(open, b)) self.container = null;
    }
    for (entity.slots()) |stack| {
        if (stack.count > 0) try self.dropAt(b, stack);
    }
}

fn heldTool(self: *const Game) ?Tool {
    const id = self.inventory.held() orelse return null;
    return id.tool();
}

/// One use off the held tool, which breaks when it's worn out.
fn wearHeld(self: *Game) void {
    const slot = self.inventory.selectedSlot();
    slot.durability -|= 1;
    if (slot.durability == 0) slot.* = .{};
}

/// Seconds to break `id` in survival holding `tool`: its speed when it's the right
/// kind, three times as long when the block needs a better tool than that.
pub fn breakTime(id: BlockId, tool: ?Tool) f32 {
    var seconds = id.breakSeconds();
    if (fits(id, tool)) seconds /= tool.?.speed();
    if (!canHarvest(id, tool)) seconds *= 3;
    return seconds;
}

/// Whether breaking `id` with `tool` gives its drop.
pub fn canHarvest(id: BlockId, tool: ?Tool) bool {
    const tier = id.minTier();
    return tier == 0 or (fits(id, tool) and tool.?.tier() >= tier);
}

fn fits(id: BlockId, tool: ?Tool) bool {
    const t = tool orelse return false;
    return id.toolKind() == t.kind;
}

/// The crack stage (0..`Tile.crack_stages`) of the block being broken, if any.
pub fn crack(self: *const Game) ?struct { block: [3]i32, stage: usize } {
    const m = self.mining orelse return null;
    return .{ .block = m.block, .stage = @intFromFloat(m.progress * 10) };
}

/// Right click on `hit`: opens a crafting table, chest or furnace, or places the
/// selected block against the face, using one up in survival. Returns whether a block
/// was placed. `world.getBlock(x, y, z) ?BlockId` as well.
pub fn place(self: *Game, world: anytype, player: *const Player, hit: raycast.Hit) !bool {
    if (hit.id == .crafting_table) {
        self.openScreen(.table);
        return false;
    }
    if (Containers.Kind.of(hit.id)) |kind| {
        // one placed before containers had contents (or lost with a damaged save) starts empty
        _ = try self.containers.getOrCreate(self.allocator, hit.block, hit.id);
        self.container = hit.block;
        self.openScreen(switch (kind) {
            .chest => .chest,
            .furnace => .furnace,
        });
        return false;
    }
    if (std.meta.eql(hit.normal, .{ 0, 0, 0 })) return false;
    const id = (self.inventory.held() orelse return false).block() orelse return false;
    const p = hit.adjacent();
    if (world.getBlock(p[0], p[1], p[2]) == null) return false;
    if (id.isSolid() and player.intersectsBlock(p[0], p[1], p[2])) return false;
    try world.setBlock(p[0], p[1], p[2], id);
    if (Containers.Kind.of(id) != null) try self.containers.create(self.allocator, p, id);
    if (self.mode == .survival) _ = self.inventory.takeOne();
    return true;
}

/// Creative's pick block: the targeted block into the hotbar.
pub fn pick(self: *Game, hit: raycast.Hit) void {
    if (self.mode == .creative) self.inventory.pick(.fromBlock(hit.id));
}

/// Throws one of the selected item the way the player looks.
pub fn throwHeld(self: *Game, player: *const Player, forward: math.Vec3) !void {
    var one = self.inventory.selectedSlot().*;
    if (one.count == 0) return;
    one.count = 1;
    if (self.mode == .survival) _ = self.inventory.takeOne();
    try self.throwStack(player, forward, one);
}

fn throwStack(self: *Game, player: *const Player, forward: math.Vec3, stack: Stack) !void {
    const dir: Pos = @floatCast(forward);
    const from = player.eye(1) - Pos{ 0, 0.3, 0 } + dir * @as(Pos, @splat(0.3));
    const velocity = dir * @as(Pos, @splat(throw_speed)) + Pos{ 0, 1.5, 0 };
    try self.items.spawn(self.allocator, stack, from, velocity, throw_pickup_delay);
}

pub fn openScreen(self: *Game, screen: Screen) void {
    self.screen = screen;
    self.mining = null;
}

/// Closes the open screen, putting what's in the crafting grid and on the cursor back
/// in the inventory; what doesn't fit is thrown out in front of the player.
pub fn closeScreen(self: *Game, player: *const Player, forward: math.Vec3) !void {
    self.screen = null;
    for (self.craft ++ [1]Stack{self.cursor}) |stack| {
        if (stack.count == 0) continue;
        var left = stack;
        left.count = self.inventory.addStack(stack);
        if (left.count > 0) try self.throwStack(player, forward, left);
    }
    self.craft = @splat(.{});
    self.cursor = .{};
    self.container = null;
}

/// The slots of the open chest or furnace; empty when none is open.
pub fn containerSlots(self: *Game) []Stack {
    const pos = self.container orelse return &.{};
    const entity = self.containers.get(pos) orelse return &.{};
    return entity.slots();
}

/// The open furnace, if a furnace is open.
pub fn openFurnace(self: *Game) ?*Furnace {
    const pos = self.container orelse return null;
    const entity = self.containers.get(pos) orelse return null;
    return switch (entity.*) {
        .furnace => |*f| f,
        .chest => null,
    };
}

/// The open screen's crafting grid.
pub fn grid(self: *Game) []Stack {
    const screen = self.screen orelse return self.craft[0..0];
    const w = screen.gridWidth();
    return self.craft[0 .. w * w];
}

/// What the crafting grid makes, if anything.
pub fn craftResult(self: *Game) ?Stack {
    const screen = self.screen orelse return null;
    return crafting.match(self.grid(), screen.gridWidth());
}

/// A click on a slot of the open screen; `shift` moves stacks straight across
/// between the hotbar, the backpack and the crafting grid.
pub fn clickSlot(self: *Game, slot: SlotRef, button: Inventory.Button, shift: bool) void {
    switch (slot) {
        .inventory => |i| {
            if (shift) {
                if (!self.moveToContainer(i)) self.inventory.quickMove(i);
            } else {
                Inventory.click(&self.inventory.slots[i], &self.cursor, button);
            }
        },
        .craft => |i| {
            const s = &self.grid()[i];
            if (shift) {
                s.count = self.inventory.addStack(s.*);
                if (s.count == 0) s.* = .{};
            } else {
                Inventory.click(s, &self.cursor, button);
            }
        },
        .result => self.takeResult(shift),
        .container => |i| {
            const slots = self.containerSlots();
            if (i >= slots.len) return;
            const s = &slots[i];
            const is_furnace = self.openFurnace() != null;
            if (shift) {
                s.count = self.inventory.addStack(s.*);
                if (s.count == 0) s.* = .{};
            } else if (is_furnace and i == Furnace.output) {
                takeAll(s, &self.cursor);
            } else if (is_furnace and i == Furnace.fuel and self.cursor.count > 0 and !smelting.isFuel(self.cursor.item)) {
                return;
            } else {
                Inventory.click(s, &self.cursor, button);
            }
        },
        .palette => |id| {
            if (self.mode != .creative) return;
            if (shift) {
                _ = self.inventory.add(id, id.maxStack());
            } else {
                self.cursor = .of(id, if (button == .left) id.maxStack() else 1);
            }
        },
    }
}

/// Shift-click on inventory slot `i` with a chest or furnace open: into the chest, or
/// into the furnace's input if it smelts, else its fuel if it burns. Returns false when
/// nothing is open or the furnace takes neither, so the stack moves within the inventory.
fn moveToContainer(self: *Game, i: usize) bool {
    const slots = self.containerSlots();
    if (slots.len == 0) return false;
    const stack = &self.inventory.slots[i];
    if (stack.count == 0) return true;
    const to: []Stack = if (self.openFurnace() != null)
        if (smelting.result(stack.item) != null)
            slots[Furnace.input..][0..1]
        else if (smelting.isFuel(stack.item))
            slots[Furnace.fuel..][0..1]
        else
            return false
    else
        slots;
    stack.count = Inventory.addTo(to, stack.*);
    if (stack.count == 0) stack.* = .{};
    return true;
}

/// Picks up all of an output slot, which nothing can be put into: onto an empty
/// cursor, or onto the same item when all of it fits.
fn takeAll(slot: *Stack, cursor: *Stack) void {
    if (slot.count == 0) return;
    if (cursor.count == 0) {
        cursor.* = slot.*;
    } else if (cursor.stacksWith(slot.*) and cursor.roomFor(slot.item) >= slot.count) {
        cursor.count += slot.count;
    } else return;
    slot.* = .{};
}

/// Takes what the grid crafts onto the cursor, or with `shift` crafts as many as fit
/// into the inventory.
fn takeResult(self: *Game, shift: bool) void {
    if (!shift) {
        const result = self.craftResult() orelse return;
        if (self.cursor.count == 0) {
            self.cursor = result;
        } else if (self.cursor.stacksWith(result) and self.cursor.roomFor(result.item) >= result.count) {
            self.cursor.count += result.count;
        } else return;
        crafting.consume(self.grid());
        return;
    }
    for (0..Stack.max) |_| {
        const result = self.craftResult() orelse return;
        var trial = self.inventory;
        if (trial.addStack(result) != 0) return;
        self.inventory = trial;
        crafting.consume(self.grid());
    }
}

/// Stone below y = 0, plus whatever was set.
const TestWorld = struct {
    blocks: std.AutoHashMapUnmanaged([3]i32, BlockId) = .empty,

    fn deinit(self: *TestWorld) void {
        self.blocks.deinit(std.testing.allocator);
    }

    pub fn getBlock(self: *const TestWorld, x: i32, y: i32, z: i32) ?BlockId {
        return self.blocks.get(.{ x, y, z }) orelse if (y < 0) .stone else .air;
    }

    pub fn setBlock(self: *TestWorld, x: i32, y: i32, z: i32, id: BlockId) !void {
        try self.blocks.put(std.testing.allocator, .{ x, y, z }, id);
    }

    pub fn isSolid(self: *const TestWorld, x: i32, y: i32, z: i32) bool {
        return self.getBlock(x, y, z).?.isSolid();
    }

    pub fn isWater(self: *const TestWorld, x: i32, y: i32, z: i32) bool {
        return self.getBlock(x, y, z).? == .water;
    }
};

const testing = std.testing;
const test_dt = 1.0 / 60.0;

fn hitAt(block: [3]i32, id: BlockId) raycast.Hit {
    return .{ .block = block, .normal = .{ 0, 1, 0 }, .id = id, .distance = 2 };
}

test "survival: digging takes the block's time, and its drop is picked up" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    var player = Player.init(.{ 0.5, 0, 0.5 });
    try world.setBlock(1, -1, 0, .dirt);
    const target = hitAt(.{ 1, -1, 0 }, .dirt);

    const steps: usize = @intFromFloat(@ceil(breakTime(.dirt, null) / test_dt));
    for (0..steps - 1) |_| try testing.expect(!try game.dig(&world, target, true, false, test_dt));
    try testing.expectEqual(BlockId.dirt, world.getBlock(1, -1, 0).?);
    try testing.expect(try game.dig(&world, target, true, false, 2 * test_dt));
    try testing.expectEqual(BlockId.air, world.getBlock(1, -1, 0).?);
    try testing.expectEqual(null, game.mining);

    for (0..120) |_| {
        player.step(&world, .{}, 0, 0, test_dt);
        _ = game.step(&world, &player, test_dt);
    }
    try testing.expectEqual(ItemId.dirt, game.inventory.held().?);
    try testing.expectEqual(0, game.items.items.items.len);
}

test "survival: bedrock never breaks" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    try world.setBlock(1, -1, 0, .bedrock);
    const target = hitAt(.{ 1, -1, 0 }, .bedrock);
    for (0..600) |_| try testing.expect(!try game.dig(&world, target, true, false, test_dt));
    try testing.expectEqual(BlockId.bedrock, world.getBlock(1, -1, 0).?);
}

test "survival: letting go or looking away starts over" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    _ = try game.dig(&world, hitAt(.{ 0, -1, 0 }, .stone), true, false, 1);
    try testing.expect(game.crack().?.stage > 0);
    _ = try game.dig(&world, hitAt(.{ 1, -1, 0 }, .stone), true, false, test_dt);
    try testing.expectEqual(0, game.crack().?.stage);
    _ = try game.dig(&world, hitAt(.{ 1, -1, 0 }, .stone), false, false, test_dt);
    try testing.expectEqual(null, game.crack());
}

test "creative: breaks on click, drops nothing, places without using up" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    var player = Player.init(.{ 0.5, 0, 0.5 });
    game.setMode(.creative, &player);
    const target = hitAt(.{ 3, -1, 0 }, .stone);
    try testing.expect(!try game.dig(&world, target, true, false, 10));
    try testing.expect(try game.dig(&world, target, true, true, 0));
    try testing.expectEqual(0, game.items.items.items.len);

    const held = game.inventory.held().?;
    try testing.expect(try game.place(&world, &player, hitAt(.{ 3, -1, 2 }, .stone)));
    try testing.expectEqual(held.block().?, world.getBlock(3, 0, 2).?);
    try testing.expectEqual(held, game.inventory.held().?);
}

test "survival: placing uses up blocks, and not inside the player" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const player = Player.init(.{ 0.5, 0, 0.5 });
    try testing.expect(!try game.place(&world, &player, hitAt(.{ 3, -1, 0 }, .stone)));
    _ = game.inventory.add(.planks, 1);
    try testing.expect(!try game.place(&world, &player, hitAt(.{ 0, -1, 0 }, .stone)));
    try testing.expect(try game.place(&world, &player, hitAt(.{ 3, -1, 0 }, .stone)));
    try testing.expectEqual(BlockId.planks, world.getBlock(3, 0, 0).?);
    try testing.expectEqual(null, game.inventory.held());
}

test "falls hurt in survival only; dying respawns with full health" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    var player = Player.init(.{ 0.5, 10, 0.5 });
    for (0..120) |_| {
        player.step(&world, .{}, 0, 0, test_dt);
        _ = game.step(&world, &player, test_dt);
    }
    try testing.expectEqual(max_health - 7, game.health);

    game.setMode(.creative, &player);
    player = Player.init(.{ 0.5, 10, 0.5 });
    for (0..120) |_| {
        player.step(&world, .{}, 0, 0, test_dt);
        _ = game.step(&world, &player, test_dt);
    }
    try testing.expectEqual(max_health - 7, game.health);

    game.setMode(.survival, &player);
    player = Player.init(.{ 30.5, 40, 30.5 });
    var died = false;
    for (0..240) |_| {
        player.step(&world, .{}, 0, 0, test_dt);
        died = died or game.step(&world, &player, test_dt).died;
    }
    try testing.expect(died);
    try testing.expectEqual(max_health, game.health);
    try testing.expectEqual(0.5, player.position[0]);
}

test "heals over time in survival" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    var player = Player.init(.{ 0.5, 0, 0.5 });
    game.hurt(3);
    try testing.expectEqual(max_health - 3, game.health);
    for (0..@as(usize, regen_seconds) * 60 + 5) |_| _ = game.step(&world, &player, test_dt);
    try testing.expectEqual(max_health - 2, game.health);
}

test "tools: the right one is faster, some blocks need one, and they wear out" {
    const wood = ItemId.wooden_pickaxe.tool().?;
    const stone = ItemId.stone_pickaxe.tool().?;
    try testing.expect(breakTime(.stone, wood) < breakTime(.stone, null));
    try testing.expect(breakTime(.stone, stone) < breakTime(.stone, wood));
    try testing.expectEqual(breakTime(.dirt, null), breakTime(.dirt, wood));
    try testing.expect(breakTime(.dirt, ItemId.wooden_shovel.tool().?) < breakTime(.dirt, null));
    try testing.expect(!canHarvest(.stone, null));
    try testing.expect(canHarvest(.stone, wood));
    try testing.expect(!canHarvest(.iron_ore, wood));
    try testing.expect(canHarvest(.iron_ore, stone));
    try testing.expect(!canHarvest(.iron_ore, ItemId.iron_axe.tool().?));
    try testing.expect(canHarvest(.log, null));

    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.inventory.slots[0] = .of(.wooden_pickaxe, 1);
    game.inventory.slots[0].durability = 2;
    try world.setBlock(1, -1, 0, .iron_ore);
    try testing.expect(try game.dig(&world, hitAt(.{ 1, -1, 0 }, .iron_ore), true, false, 100));
    try testing.expectEqual(0, game.items.items.items.len);
    try testing.expectEqual(1, game.inventory.slots[0].durability);
    try testing.expect(try game.dig(&world, hitAt(.{ 2, -1, 0 }, .stone), true, false, 100));
    try testing.expectEqual(1, game.items.items.items.len);
    try testing.expectEqual(Stack{}, game.inventory.slots[0]);
}

test "crafting: grid to cursor, shift-crafting, and closing gives everything back" {
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const player = Player.init(.{ 0.5, 0, 0.5 });
    game.inventory.slots[0] = .of(.log, 3);
    game.openScreen(.inventory);
    game.clickSlot(.{ .inventory = 0 }, .left, false);
    game.clickSlot(.{ .craft = 3 }, .left, false);
    try testing.expectEqual(Stack.of(.planks, 4), game.craftResult().?);
    game.clickSlot(.result, .left, false);
    game.clickSlot(.result, .left, false);
    try testing.expectEqual(Stack.of(.planks, 8), game.cursor);
    try testing.expectEqual(Stack.of(.log, 1), game.craft[3]);

    game.clickSlot(.{ .inventory = 5 }, .left, false);
    game.clickSlot(.result, .left, true);
    try testing.expectEqual(Stack.of(.planks, 12), game.inventory.slots[5]);
    try testing.expectEqual(null, game.craftResult());

    // planks in all four slots of the 2×2 grid make a crafting table
    for (0..4) |i| {
        game.clickSlot(.{ .inventory = 5 }, .left, false);
        game.clickSlot(.{ .craft = i }, .right, false);
        game.clickSlot(.{ .inventory = 5 }, .left, false);
    }
    try testing.expectEqual(ItemId.crafting_table, game.craftResult().?.item);
    game.clickSlot(.{ .inventory = 5 }, .left, false);
    try testing.expectEqual(Stack.of(.planks, 8), game.cursor);

    try game.closeScreen(&player, .{ 0, 0, 1 });
    try testing.expectEqual(null, game.screen);
    try testing.expectEqual(Stack{}, game.cursor);
    var planks: u32 = 0;
    for (game.inventory.slots) |slot| {
        if (slot.item == .planks) planks += slot.count;
    }
    try testing.expectEqual(12, planks);
    try testing.expectEqual(0, game.items.items.items.len);
}

test "a crafting table opens the 3×3 grid instead of being built on" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const player = Player.init(.{ 0.5, 0, 0.5 });
    _ = game.inventory.add(.dirt, 1);
    try testing.expect(!try game.place(&world, &player, hitAt(.{ 3, -1, 0 }, .crafting_table)));
    try testing.expectEqual(Screen.table, game.screen.?);
    try testing.expectEqual(9, game.grid().len);
}

test "a placed chest opens, holds items, and spills them when broken" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const player = Player.init(.{ 0.5, 0, 0.5 });
    game.inventory.slots[0] = .of(.chest, 1);
    game.inventory.slots[1] = .of(.coal, 20);
    try testing.expect(try game.place(&world, &player, hitAt(.{ 3, -1, 0 }, .stone)));
    try testing.expectEqual(BlockId.chest, world.getBlock(3, 0, 0).?);
    try testing.expect(game.containers.get(.{ 3, 0, 0 }) != null);

    try testing.expect(!try game.place(&world, &player, hitAt(.{ 3, 0, 0 }, .chest)));
    try testing.expectEqual(Screen.chest, game.screen.?);
    try testing.expectEqual(0, game.grid().len);
    try testing.expectEqual(Containers.chest_size, game.containerSlots().len);

    // shift-click in, a click back out
    game.clickSlot(.{ .inventory = 1 }, .left, true);
    try testing.expectEqual(Stack{}, game.inventory.slots[1]);
    try testing.expectEqual(Stack.of(.coal, 20), game.containerSlots()[0]);
    game.clickSlot(.{ .container = 0 }, .right, false);
    try testing.expectEqual(Stack.of(.coal, 10), game.cursor);
    game.clickSlot(.{ .container = 5 }, .left, false);
    try testing.expectEqual(Stack.of(.coal, 10), game.containerSlots()[5]);

    // closing keeps the contents in the chest
    try game.closeScreen(&player, .{ 0, 0, 1 });
    try testing.expectEqual(null, game.container);
    try testing.expectEqual(0, game.containerSlots().len);
    try testing.expectEqual(Stack.of(.coal, 10), game.containers.get(.{ 3, 0, 0 }).?.chest[5]);

    // breaking it drops the chest and both stacks
    try testing.expect(try game.dig(&world, hitAt(.{ 3, 0, 0 }, .chest), true, false, 100));
    try testing.expectEqual(null, game.containers.get(.{ 3, 0, 0 }));
    try testing.expectEqual(3, game.items.items.items.len);
}

test "a furnace takes fuel and smeltables by shift-click, and its output can only be taken" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    var player = Player.init(.{ 0.5, 0, 0.5 });
    try world.setBlock(2, 0, 0, .furnace);
    // no entity yet (placed before furnaces had one): opening makes an empty one
    _ = try game.place(&world, &player, hitAt(.{ 2, 0, 0 }, .furnace));
    try testing.expectEqual(Screen.furnace, game.screen.?);
    try testing.expect(game.openFurnace() != null);

    game.inventory.slots[0] = .of(.iron_ore, 2);
    game.inventory.slots[1] = .of(.coal, 3);
    game.inventory.slots[2] = .of(.dirt, 5);
    game.clickSlot(.{ .inventory = 0 }, .left, true);
    game.clickSlot(.{ .inventory = 1 }, .left, true);
    // neither smelts nor burns: moves to the backpack as usual
    game.clickSlot(.{ .inventory = 2 }, .left, true);
    const slots = game.containerSlots();
    try testing.expectEqual(Stack.of(.iron_ore, 2), slots[Furnace.input]);
    try testing.expectEqual(Stack.of(.coal, 3), slots[Furnace.fuel]);
    try testing.expectEqual(Stack.of(.dirt, 5), game.inventory.slots[Inventory.hotbar]);

    // dirt doesn't go in as fuel, or anywhere into the output
    game.clickSlot(.{ .inventory = Inventory.hotbar }, .left, false);
    game.clickSlot(.{ .container = Furnace.fuel }, .left, false);
    try testing.expectEqual(Stack.of(.coal, 3), slots[Furnace.fuel]);
    game.clickSlot(.{ .container = Furnace.output }, .left, false);
    try testing.expectEqual(Stack{}, slots[Furnace.output]);
    try testing.expectEqual(Stack.of(.dirt, 5), game.cursor);
    game.clickSlot(.{ .inventory = Inventory.hotbar }, .left, false);

    for (0..@as(usize, 2 * smelting.smelt_seconds) * 60 + 10) |_| _ = game.step(&world, &player, test_dt);
    try testing.expectEqual(Stack.of(.iron_ingot, 2), slots[Furnace.output]);
    try testing.expectEqual(Stack.of(.coal, 2), slots[Furnace.fuel]);
    game.clickSlot(.{ .container = Furnace.output }, .right, false);
    try testing.expectEqual(Stack.of(.iron_ingot, 2), game.cursor);
    try testing.expectEqual(Stack{}, slots[Furnace.output]);
}

test "chests, furnaces and dropped items survive saving" {
    var game = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    (try game.containers.getOrCreate(testing.allocator, .{ 4, 5, 6 }, .chest)).chest[3] = .of(.coal, 9);
    try game.items.spawn(testing.allocator, .of(.dirt, 2), .{ 1, 2, 3 }, .{ 0, 0, 0 }, 0);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try game.encodeEntities(&data);

    var loaded = Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer loaded.deinit();
    try loaded.decodeEntities(data.items);
    try testing.expectEqual(Stack.of(.coal, 9), loaded.containers.get(.{ 4, 5, 6 }).?.chest[3]);
    try testing.expectEqual(1, loaded.items.items.items.len);
    try testing.expectEqual(Stack.of(.dirt, 2), loaded.items.items.items[0].stack);

    // a file from before dropped items were saved has only the containers
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(testing.allocator);
    try game.containers.encode(testing.allocator, &old);
    try loaded.decodeEntities(old.items);
    try testing.expectEqual(0, loaded.items.items.items.len);
    try testing.expect(loaded.containers.get(.{ 4, 5, 6 }) != null);
}
