//! Survival and creative rules on top of the world and the player: the inventory and
//! crafting, chests and furnaces, breaking and placing blocks, tools, dropped items,
//! health and fall damage, hunger and food.
//!
//! Hunger drains slowly while playing survival, faster when walking and much faster
//! sprinting, digging and healing; by time spent moving, not distance, so movement
//! speeds can change without changing it. The difficulty changes it: never on easy,
//! twice as fast on hard, where shades also hit harder. Health only comes back with a
//! nearly full stomach; an empty one hurts, down to half a heart, and stops sprinting
//! long before that.
//!
//! In survival, blocks take time to break (`breakTime`: the right tool is faster, some
//! blocks need one) and drop an item, placing uses up blocks from the hotbar, tools wear
//! out, falls hurt and there is no flying. Creative breaks blocks at once, never runs
//! out of them and can pick any block it points at.

const std = @import("std");
const Allocator = std.mem.Allocator;
const BlockId = @import("../world.zig").BlockId;
const raycast = @import("../world.zig").raycast;
const Terrain = @import("../world.zig").Terrain;
const math = @import("../math.zig");
const Player = @import("../Player.zig");
const Inventory = @import("Inventory.zig");
const Items = @import("Items.zig");
const Mobs = @import("Mobs.zig");
const Villagers = @import("Villagers.zig");
const Guard = @import("Guard.zig");
const Crops = @import("Crops.zig");
const Settlements = @import("Settlements.zig");
const input = @import("input.zig");
const systems = @import("../game.zig").systems;
const entities = @import("entities.zig");
const Entity = entities.Entity;
const Registry = entities.Registry;
const Body = entities.Body;
const Health = entities.Health;
const Route = entities.Route;
const Orders = entities.Orders;
const Hunger = entities.Hunger;
const Finder = @import("pathfind.zig").Finder;
const crafting = @import("crafting.zig");
const smelting = @import("smelting.zig");
const Containers = @import("Containers.zig");
const Blueprint = @import("Blueprint.zig");
const Furnace = Containers.Furnace;
const item = @import("item.zig");
const ItemId = item.ItemId;
const Stack = item.Stack;
const Tool = item.Tool;

const Pos = @Vector(3, f64);

const Game = @This();

pub const Mode = enum { survival, creative };

/// How hard survival is: easy keeps hunger full, hard drains it twice as fast and
/// shades hit `hard_damage` times as hard. Peaceful is separate.
pub const Difficulty = enum(u8) {
    easy,
    medium,
    hard,

    pub fn name(self: Difficulty) []const u8 {
        return switch (self) {
            .easy => "Easy",
            .medium => "Medium",
            .hard => "Hard",
        };
    }

    /// The next one, wrapping from hard back to easy.
    pub fn next(self: Difficulty) Difficulty {
        return switch (self) {
            .easy => .medium,
            .medium => .hard,
            .hard => .easy,
        };
    }
};

/// exhaustion multiplier on hard
const hard_exhaustion = 2.0;
/// shade damage multiplier on hard, rounded up
const hard_damage = 1.5;

pub const max_health = 20;
/// falls up to this many blocks don't hurt; each block beyond costs 1 health
const safe_fall = 3;
/// seconds per health point regained
const regen_seconds = 4;

pub const max_hunger = 20;
/// health only comes back with at least this much hunger
const regen_hunger = 16;
/// at or below this the player is too hungry to sprint
pub const sprint_hunger = 6;
/// seconds per health point lost starving, which stops at 1 health
const starve_seconds = 4;
/// exhaustion that costs one hunger point
const exhaustion_per_point = 4.0;
/// exhaustion per second standing, per second walking or sprinting at full speed
/// (on top of standing), per block broken and per health point regained
const exhaustion_idle = 0.02;
const exhaustion_walk = 0.086;
const exhaustion_sprint = 0.56;
const exhaustion_dig = 0.025;
const exhaustion_heal = 2.0;
/// one in this many leaves broken in survival drops an apple
const apple_odds = 12;
/// and one in this many tufts of grass seeds
const seed_odds = 8;
/// seconds between the player's hits
const attack_cooldown = 0.3;
/// most coal a shade drops
const shade_coal = 2;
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
    /// an armor slot, by `Armor.Piece`
    armor: usize,
};

/// What happened in a `step`.
pub const Events = struct {
    /// blocks picked up
    picked: u32 = 0,
    died: bool = false,
};

/// A player's own part of the game, next to their `Body`, `Health` and `Hunger`: their
/// mode, inventory and what they are doing with it. Every player has one, the local
/// player and, on a host, each joined player.
pub const Seat = struct {
    mode: Mode = .survival,
    inventory: Inventory = .{},
    /// counts down after the player hits something
    attack_timer: f32 = 0,
    /// position of the chest or furnace whose screen is open
    container: ?[3]i32 = null,
    mining: ?Mining = null,
    /// the break button is down (`tick`'s `break_start` until `break_stop`): survival digs
    break_held: bool = false,
    screen: ?Screen = null,
    /// the crafting table, chest or furnace it was opened at: too far from it, it closes
    opened_at: ?[3]i32 = null,
    /// the crafting grid, row by row, `screen.gridWidth()` wide
    craft: [9]Stack = @splat(.{}),
    /// the stack carried by the mouse in a screen
    cursor: Stack = .{},
};

allocator: Allocator,
/// no shades: none spawn and any around are gone (survival is otherwise unchanged)
peaceful: bool = false,
difficulty: Difficulty = .medium,
/// the players, shades, dropped items, chests, furnaces and planned blocks (entities.zig)
registry: Registry,
/// the player acted for: the local player's entity, or while `tickPlayer` runs for
/// another player, theirs. `body`, `health`, `seat` and the rest are this player's.
/// A `Body`, a `Health`, a `Hunger`, a `Seat` and `Orders`
player: Entity,
/// the player at this game's window, which is never destroyed; null on a dedicated
/// server
local: ?Entity,
mobs: Mobs = .{},
/// finds the ways for every `Route` (Route.zig), the players' and the shades'
finder: Finder = .{},
containers: Containers = .{},
/// the settlements and their beds, by the blocks they are
settlements: Settlements = .{},
/// the world's terrain, whose homes wanderers live in (Villagers.zig); null for none
terrain: ?Terrain = null,
/// seconds before homes are looked for again
home_timer: f64 = 0,
/// what is planned to be built; planning and building it only makes orders (Orders.zig)
blueprint: Blueprint = .{},
/// where players come back after dying
spawn: Pos,
rng: std.Random.DefaultPrng,
/// in `predict`: what would change the world is left to the host
predicting: bool = false,

/// A game with the player standing at `spawn`.
pub fn init(allocator: Allocator, spawn: Pos) !Game {
    var registry: Registry = .init(allocator);
    errdefer registry.deinit();
    const player = try registry.create();
    _ = try registry.emplace(Body, player, .init(spawn));
    _ = try registry.emplace(Health, player, .full(max_health));
    _ = try registry.emplace(Hunger, player, .{ .points = max_hunger });
    _ = try registry.emplace(Seat, player, .{});
    _ = try registry.emplace(Orders, player, .{});
    return .{
        .allocator = allocator,
        .registry = registry,
        .player = player,
        .local = player,
        .spawn = spawn,
        .rng = .init(0x5eed),
    };
}

/// A game with no player of its own (a dedicated server): players join with
/// `addPlayer`, and come back to `spawn` after dying.
pub fn initAlone(allocator: Allocator, spawn: Pos) Game {
    return .{
        .allocator = allocator,
        .registry = .init(allocator),
        // never valid: set to a joined player's while acting for them
        .player = .{ .index = std.math.maxInt(Entity.Index), .version = std.math.maxInt(Entity.Version) },
        .local = null,
        .spawn = spawn,
        .rng = .init(0x5eed),
    };
}

/// The random state of the game and the shades, as saved with the world.
pub const RandomState = struct {
    game: [4]u64,
    mobs: [4]u64,
};

/// Starts the drops' and the shades' randomness over from the world's `seed`, so a new
/// world (or one saved before the state was) plays the same every time.
pub fn seedRandom(self: *Game, seed: u64) void {
    self.rng = .init(seed ^ 0x5eed);
    self.mobs.rng = .init(seed ^ 0x5ade);
}

pub fn randomState(self: *const Game) RandomState {
    return .{ .game = self.rng.s, .mobs = self.mobs.rng.s };
}

pub fn setRandomState(self: *Game, state: RandomState) void {
    self.rng.s = state.game;
    self.mobs.rng.s = state.mobs;
}

/// A hash of the inventory, the random state and how many entities there are, to tell
/// whether two games came out the same (`zig build replay`, `--record-input`).
pub fn digest(self: *const Game) u64 {
    var hash: std.hash.Wyhash = .init(0);
    for (self.seatConst().inventory.slots ++ self.seatConst().inventory.armor) |slot| {
        hash.update(std.mem.asBytes(&@backingInt(slot.item)));
        hash.update(std.mem.asBytes(&slot.count));
        hash.update(std.mem.asBytes(&slot.durability));
    }
    const random = self.randomState();
    hash.update(std.mem.sliceAsBytes(&random.game));
    hash.update(std.mem.sliceAsBytes(&random.mobs));
    // planned blocks aren't in the recorded input, and change nothing until built
    const alive: u64 = self.registry.alive() - self.registry.len(entities.Planned);
    hash.update(std.mem.asBytes(&alive));
    return hash.final();
}

pub fn deinit(self: *Game) void {
    self.registry.deinit();
    self.finder.deinit(self.allocator);
    self.containers.deinit(self.allocator);
    self.settlements.deinit(self.allocator);
    self.blueprint.deinit(self.allocator);
}

/// Takes away the shades, villagers, settlements, dropped items, chests and furnaces, leaving the player and the
/// blueprint.
pub fn clearEntities(self: *Game) void {
    Mobs.clear(&self.registry);
    Villagers.clear(&self.registry);
    Items.clear(&self.registry);
    self.containers.clear(&self.registry);
    self.settlements.clear(&self.registry);
}

/// The player's body. Like any component pointer it only stays good until a body is
/// next added or removed (a shade spawning or going away), so get it again after that.
pub fn body(self: *Game) *Player {
    return self.registry.get(Body, self.player);
}

pub fn bodyConst(self: *const Game) *const Player {
    return self.registry.storageConst(Body).getConst(self.player).?;
}

/// The way the player is going, if they were told to go somewhere (Orders.zig).
pub fn route(self: *const Game) ?*const Route {
    return self.registry.storageConst(Route).getConst(self.player);
}

/// The player's own state: their mode, inventory and open screen. Good until a seat is
/// next added or removed (a player joining or leaving).
pub fn seat(self: *Game) *Seat {
    return self.registry.get(Seat, self.player);
}

pub fn seatConst(self: *const Game) *const Seat {
    return self.registry.storageConst(Seat).getConst(self.player).?;
}

/// What the player was told to do. Good until orders are next added or removed (a
/// player joining or leaving).
pub fn orders(self: *Game) *Orders {
    return self.registry.get(Orders, self.player);
}

pub fn ordersConst(self: *const Game) *const Orders {
    return self.registry.storageConst(Orders).getConst(self.player).?;
}

pub fn health(self: *Game) *Health {
    return self.registry.get(Health, self.player);
}

pub fn healthConst(self: *const Game) *const Health {
    return self.registry.storageConst(Health).getConst(self.player).?;
}

pub fn hunger(self: *Game) *Hunger {
    return self.registry.get(Hunger, self.player);
}

pub fn hungerConst(self: *const Game) *const Hunger {
    return self.registry.storageConst(Hunger).getConst(self.player).?;
}

pub fn setMode(self: *Game, mode: Mode) void {
    self.seat().mode = mode;
    self.seat().mining = null;
    switch (mode) {
        .survival => self.body().setFlying(false),
        .creative => self.seat().inventory.fillEmpty(),
    }
}

pub fn setDifficulty(self: *Game, difficulty: Difficulty) void {
    self.difficulty = difficulty;
}

/// Turns peaceful on or off; turning it on clears away the shades.
pub fn setPeaceful(self: *Game, peaceful: bool) void {
    self.peaceful = peaceful;
    if (peaceful) Mobs.clear(&self.registry);
}

/// One fixed step, after the player's: shades and dropped items running out of time,
/// fall damage, dropped items, healing, dying. `world` as for `systems.step.items`.
/// With more than one player, `stepEntities` once and `stepPlayer` for each.
pub fn step(self: *Game, world: anytype, dt: f64) Events {
    self.stepEntities(world, dt);
    return self.stepPlayer(dt);
}

/// One fixed step of what isn't anyone's: shades and dropped items running out of time,
/// dropped items falling, furnaces burning. `world` as for `systems.step.items`.
pub fn stepEntities(self: *Game, world: anytype, dt: f64) void {
    systems.step.all(&self.registry, world, dt);
}

/// One fixed step of the player acted for (`player`), after they moved: fall damage,
/// picking up dropped items, hunger, healing, dying.
pub fn stepPlayer(self: *Game, dt: f64) Events {
    var events: Events = .{};
    const player = self.body();
    const hp = self.health();
    const food = self.hunger();
    const own = self.seat();
    const seconds: f32 = @floatCast(dt);
    own.attack_timer = @max(own.attack_timer - seconds, 0);
    if (player.takeLanding()) |fall| {
        if (own.mode == .survival and fall > safe_fall) self.hurt(@intFromFloat(@ceil(fall - safe_fall)));
    }
    events.picked = Items.collect(&self.registry, player, &own.inventory, null);

    hp.tick(seconds);
    if (own.mode == .survival and self.difficulty == .easy) {
        food.points = max_hunger;
        food.exhaustion = 0;
    } else if (own.mode == .survival and !player.flying) {
        const d = player.motion.moved();
        const moved: f32 = @floatCast(@sqrt(d[0] * d[0] + d[2] * d[2]));
        const speed = moved / seconds;
        const sprinting = speed > (Player.walk_speed + Player.sprint_speed) / 2.0;
        // how much of full speed, so slow or blocked movement costs less
        const full: f32 = if (sprinting) Player.sprint_speed else Player.walk_speed;
        const effort = std.math.clamp(speed / full, 0, 1);
        const rate: f32 = if (sprinting) exhaustion_sprint else exhaustion_walk;
        self.exhaust(seconds * (exhaustion_idle + effort * rate));
    }
    if (hp.dead()) {
        self.respawn();
        events.died = true;
    } else if (own.mode != .survival) {
        food.regen_timer = 0;
    } else if (!hp.isFull() and food.points >= regen_hunger) {
        food.regen_timer += seconds;
        if (food.regen_timer >= regen_seconds) {
            hp.heal(1);
            food.regen_timer = 0;
            self.exhaust(exhaustion_heal);
        }
    } else if (food.points == 0 and hp.points > 1) {
        food.regen_timer += seconds;
        // hurt() starts the timer over
        if (food.regen_timer >= starve_seconds) self.hurt(1);
    } else {
        food.regen_timer = 0;
    }
    return events;
}

/// the most players a game has: the host and everyone joined
pub const max_players = 32;
/// the most guards that shades go for
const max_guards = 64;

/// One fixed step of the shades (Mobs.zig), after the players': they spawn, chase and
/// hit players in survival unless peaceful, and guards. `world` as for `Mobs.step`; `daylight` 0 at
/// night to 1 by day.
pub fn stepMobs(self: *Game, world: anytype, daylight: f32, dt: f64) !void {
    const most = max_players + max_guards;
    var targets: [most]Mobs.Target = undefined;
    var who: [most]Entity = undefined;
    var n: usize = 0;
    {
        var it = self.registry.view(.{ Seat, Body });
        while (it.next()) |e| {
            if (n == max_players) break;
            if (self.registry.has(entities.Villager, e)) continue;
            targets[n] = .{
                .body = it.get(Body, e).*,
                .hostile = it.get(Seat, e).mode == .survival and !self.peaceful,
            };
            who[n] = e;
            n += 1;
        }
    }
    if (!self.peaceful) {
        var it = self.registry.view(.{ entities.Villager, Body });
        while (it.next()) |e| {
            if (n == most) break;
            const own = it.get(entities.Villager, e);
            if (own.job != .guard or own.out or own.following) continue;
            targets[n] = .{
                .body = it.get(Body, e).*,
                .hostile = true,
                .guard = true,
            };
            who[n] = e;
            n += 1;
        }
    }
    var events: [most]Mobs.Events = @splat(.{});
    try self.mobs.stepAround(
        &self.registry,
        &self.finder,
        world,
        targets[0..n],
        .{ .daylight = daylight },
        dt,
        events[0..n],
    );
    const acting = self.player;
    defer self.player = acting;
    for (who[0..n], events[0..n]) |e, ev| {
        if (ev.damage == 0) continue;
        self.player = e;
        const damage = if (self.difficulty == .hard)
            @as(u32, @intFromFloat(@ceil(@as(f32, @floatFromInt(ev.damage)) * hard_damage)))
        else
            ev.damage;
        self.hurt(self.seat().inventory.absorb(damage));
        // shades spawning or going away may have moved the player's body
        const player = self.body();
        player.motion.velocity += ev.knock;
        player.on_ground = false;
        if (self.registry.has(entities.Villager, e)) Guard.wounded(self, e);
    }
}

/// One fixed step of the world without a player of its own (a dedicated server), or
/// between the players' steps: `stepEntities`, `stepMobs`, then the crops and the villagers.
pub fn stepWorld(self: *Game, world: anytype, daylight: f32, dt: f64) !void {
    self.stepEntities(world, dt);
    try self.stepMobs(world, daylight, dt);
    try Crops.step(&self.settlements, &self.registry, world, dt);
    try Villagers.step(self, world, dt);
}

/// Adds a player at `at`, in `mode`, with a full health and stomach and nothing
/// carried, for a player joining. They're acted for with `tickPlayer`.
pub fn addPlayer(self: *Game, at: Pos, mode: Mode) !Entity {
    const e = try self.registry.create();
    errdefer self.registry.destroy(e);
    var body_init: Body = .init(at);
    body_init.setFlying(false);
    _ = try self.registry.emplace(Body, e, body_init);
    _ = try self.registry.emplace(Health, e, .full(max_health));
    _ = try self.registry.emplace(Hunger, e, .{ .points = max_hunger });
    _ = try self.registry.emplace(Seat, e, .{ .mode = mode });
    _ = try self.registry.emplace(Orders, e, .{});
    if (mode == .creative) self.registry.get(Seat, e).inventory.fillEmpty();
    return e;
}

/// Takes away a player who left. Not the local one.
pub fn removePlayer(self: *Game, e: Entity) void {
    std.debug.assert(self.local == null or !self.local.?.eql(e));
    if (self.player.eql(e)) self.player = self.local orelse e;
    self.registry.destroy(e);
}

/// How many players there are.
pub fn playerCount(self: *const Game) usize {
    // in a joined game, villagers have no `Seat`
    var n: usize = 0;
    var it = self.registry.viewConst(.{Seat});
    while (it.next()) |e| n += @intFromBool(!self.registry.has(entities.Villager, e));
    return n;
}

/// What happened in a `tick`, for the sounds.
pub const TickEvents = struct {
    /// items picked up
    picked: bool = false,
    /// health went down, or the player died
    hurt: bool = false,
    died: bool = false,
    /// a shade was hit
    hit: bool = false,
    /// a block was broken
    dug: bool = false,
    /// a block was placed
    placed: bool = false,
    /// food was eaten
    ate: bool = false,
    /// the open screen was closed (`close_screen`)
    closed_screen: bool = false,
    /// what a villager said
    talk: Villagers.Talk = .none,

    /// Adds what also happened in `other`, for the steps of one frame.
    pub fn add(self: *TickEvents, other: TickEvents) void {
        self.picked = self.picked or other.picked;
        if (other.talk != .none) self.talk = other.talk;
        self.hurt = self.hurt or other.hurt;
        self.died = self.died or other.died;
        self.hit = self.hit or other.hit;
        self.dug = self.dug or other.dug;
        self.placed = self.placed or other.placed;
        self.ate = self.ate or other.ate;
        self.closed_screen = self.closed_screen or other.closed_screen;
    }
};

/// How far the player reaches blocks, and shades to look at.
pub const block_reach = 5;
/// How close a shade must be to be hit.
pub const attack_reach = 3.5;

/// The presses among a step's commands, which `tick` acts on once the player has moved.
pub const Presses = struct {
    /// the break button went down: creative breaks, a shade in front is hit
    clicked: bool = false,
    use: bool = false,
    pick: bool = false,
    throw: bool = false,
    /// blocks to place at a spot (`build`)
    builds: [input.TickInput.max_commands]input.Command.Build = undefined,
    build_count: usize = 0,
    /// what to take out of chests (`take`)
    takes: [input.TickInput.max_commands]input.Command.Take = undefined,
    take_count: usize = 0,
    /// what to put into chests (`store`)
    stores: [input.TickInput.max_commands]input.Command.Store = undefined,
    store_count: usize = 0,
    /// the open screen was closed
    closed_screen: bool = false,
};

/// Does `in`'s commands, in order, all but the presses at the world (breaking, placing,
/// picking, throwing), which it returns for `tick`. On its own, while the game is
/// paused (a menu open), it changes settings, the inventory and where the player is,
/// and those presses are dropped.
pub fn applyCommands(self: *Game, in: input.TickInput) !Presses {
    var presses: Presses = .{};
    for (in.commands()) |command| switch (command) {
        .break_start => {
            presses.clicked = true;
            self.seat().break_held = true;
        },
        .break_stop => self.seat().break_held = false,
        .place => presses.use = true,
        .pick => presses.pick = true,
        .throw => presses.throw = true,
        .build => |build_at| {
            presses.builds[presses.build_count] = build_at;
            presses.build_count += 1;
        },
        .take => |what| {
            presses.takes[presses.take_count] = what;
            presses.take_count += 1;
        },
        .store => |what| {
            presses.stores[presses.store_count] = what;
            presses.store_count += 1;
        },
        .select_slot => |slot| if (slot < Inventory.hotbar) {
            self.seat().inventory.selected = slot;
        },
        .scroll => |dir| self.seat().inventory.scroll(dir),
        .open_inventory => if (self.seat().screen == null) self.openScreen(.inventory),
        .toggle_fly => if (self.seat().mode == .creative) self.body().setFlying(!self.body().flying),
        .set_mode => |mode| self.setMode(mode),
        // the world's settings: the host's (or a single player's) to change
        .set_peaceful => |on| if (self.ownsWorld()) self.setPeaceful(on),
        .set_difficulty => |difficulty| if (self.ownsWorld()) self.setDifficulty(difficulty),
        .set_flying => |on| if (self.seat().mode == .creative) self.body().setFlying(on),
        .set_slot => |set| if (set.slot < Inventory.hotbar) {
            self.seat().inventory.slots[set.slot] = .of(set.item, 1);
        },
        .click_slot => |click| if (self.seat().screen != null) {
            self.clickSlot(click.slot, click.button, click.shift);
        },
        .close_screen => if (self.seat().screen != null) {
            try self.closeScreen(math.fromDirection(in.yaw, in.pitch));
            presses.closed_screen = true;
        },
        .teleport => |to| {
            const player = self.body();
            const flying = player.flying;
            player.* = .init(to);
            player.setFlying(flying);
            self.seat().mining = null;
        },
        .spawn_villager => if (self.seat().mode == .creative and !self.predicting) {
            _ = try Villagers.spawn(self, self.body().motion.position);
        },
        .set_job => |set| if (!self.predicting) Villagers.setJob(self, set.villager, set.job),
    };
    return presses;
}

/// One fixed step of the whole game with the player's `in`put: its commands
/// (`applyCommands`), the player's movement, `step`, `stepMobs`, then breaking,
/// placing, picking and throwing at what the player looks at after moving. Everything
/// the game does while played goes through here, so the same `TickInput`s give the same
/// game. `world` as for `step`, `stepMobs` and `dig`; `daylight` as for `stepMobs`.
pub fn tick(
    self: *Game,
    world: anytype,
    in: input.TickInput,
    daylight: f32,
    dt: f64,
) !TickEvents {
    var events: TickEvents = .{};
    const presses = try self.applyCommands(in);
    events.closed_screen = presses.closed_screen;
    const health_before = self.health().points;
    self.moveBy(world, in, dt);
    const stepped = self.step(world, dt);
    events.picked = stepped.picked > 0;
    events.died = stepped.died;
    try self.stepMobs(world, daylight, dt);
    try Crops.step(&self.settlements, &self.registry, world, dt);
    try Villagers.step(self, world, dt);
    events.hurt = events.died or self.health().points < health_before;
    try self.act(world, in, presses, dt, &events);
    return events;
}

/// One fixed step of player `who` alone with their `in`put, as `tick` steps the local
/// player but without the world's part (`stepWorld`), which runs once for everyone:
/// for a host moving a joined player by their steps.
pub fn tickPlayer(
    self: *Game,
    world: anytype,
    who: Entity,
    in: input.TickInput,
    dt: f64,
) !TickEvents {
    const acting = self.player;
    self.player = who;
    defer self.player = acting;
    var events: TickEvents = .{};
    const presses = try self.applyCommands(in);
    events.closed_screen = presses.closed_screen;
    const health_before = self.health().points;
    self.moveBy(world, in, dt);
    const stepped = self.stepPlayer(dt);
    events.picked = stepped.picked > 0;
    events.died = stepped.died;
    events.hurt = events.died or self.health().points < health_before;
    try self.act(world, in, presses, dt, &events);
    return events;
}

/// One fixed step of the villager `who` with the `in`put made for them (Villagers.zig):
/// like a player's, but falls don't hurt them, they never hunger, and what lies on the
/// ground stays there.
pub fn tickVillager(
    self: *Game,
    world: anytype,
    who: Entity,
    in: input.TickInput,
    dt: f64,
) !TickEvents {
    const acting = self.player;
    self.player = who;
    defer self.player = acting;
    var events: TickEvents = .{};
    const presses = try self.applyCommands(in);
    self.moveBy(world, in, dt);
    _ = self.body().takeLanding();
    self.hunger().* = .{ .points = max_hunger };
    self.health().tick(@floatCast(dt));
    self.seat().attack_timer = @max(self.seat().attack_timer - @as(f32, @floatCast(dt)), 0);
    try self.act(world, in, presses, dt, &events);
    return events;
}

/// Only the commands of a step for player `who` (`applyCommands`), as `tickPlayer` for
/// a step that waits for the world to load.
pub fn commandsFor(self: *Game, who: Entity, in: input.TickInput) !Presses {
    const acting = self.player;
    self.player = who;
    defer self.player = acting;
    return self.applyCommands(in);
}

/// Whether the player acted for may change the world's settings: the local one, unless
/// they only predict (a joined player).
fn ownsWorld(self: *const Game) bool {
    const local = self.local orelse return false;
    return local.eql(self.player) and !self.predicting;
}

/// A joined player's guess at their own step, before the host says how it went
/// (net/steps.zig): the commands that change only the player (the hotbar, screens,
/// clicks in them, the mode, flying, teleports), and for `kind` `.tick` the movement.
/// The world is left alone: nothing is dug, placed, thrown or hit.
pub fn predict(
    self: *Game,
    world: anytype,
    kind: input.Step.Kind,
    in: input.TickInput,
    dt: f64,
) !void {
    self.predicting = true;
    defer self.predicting = false;
    _ = try self.applyCommands(in);
    if (kind == .tick) self.moveBy(world, in, dt);
    _ = self.body().takeLanding();
}

/// The player acted for moves by `in`.
fn moveBy(self: *Game, world: anytype, in: input.TickInput, dt: f64) void {
    var movement = in.move;
    movement.sprint = movement.sprint and self.canSprint();
    self.body().step(world, movement, in.yaw, in.pitch, dt);
}

/// What the player acted for does at what they look at once moved: breaking, placing,
/// picking, throwing and hitting, by the `presses` of `in`.
fn act(
    self: *Game,
    world: anytype,
    in: input.TickInput,
    presses: Presses,
    dt: f64,
    events: *TickEvents,
) !void {
    const clicked = presses.clicked;
    const use_held = presses.use;
    const pick_target = presses.pick;
    const throw_held = presses.throw;
    // a screen open stops them doing anything there
    if (self.seat().screen != null) {
        self.seat().break_held = false;
        _ = try self.dig(world, null, false, false, @floatCast(dt));
        if (self.leftScreen()) {
            try self.closeScreen(math.fromDirection(in.yaw, in.pitch));
            events.closed_screen = true;
        }
        return;
    }
    const eye = self.body().eye(1);
    const forward = math.fromDirection(in.yaw, in.pitch);
    var target = raycast.cast(world, eye, forward, block_reach);
    // a shade in front of the block is hit instead, and keeps the block from being dug
    if (self.mobAt(eye, forward, block_reach)) |mob| {
        if (target == null or mob.distance < target.?.distance) {
            target = null;
            if (clicked and mob.distance <= attack_reach and self.seat().attack_timer == 0) {
                try self.attack(mob.entity, forward);
                events.hit = true;
            }
        }
    }
    events.dug = try self.dig(world, target, self.seat().break_held, clicked, @floatCast(dt));
    const villager = if (use_held)
        self.villagerAt(eye, forward, if (target) |hit| hit.distance else block_reach)
    else
        null;
    if (villager) |who| {
        events.talk = try Villagers.talk(self, who.entity);
    } else if (use_held and !events.dug) {
        const fed = .{ self.hunger().points, self.health().points };
        events.placed = try self.use(world, target);
        events.ate = self.hunger().points > fed[0] or self.health().points > fed[1];
    }
    for (presses.builds[0..presses.build_count]) |b| {
        if (try self.build(world, b.cell, b.item)) events.placed = true;
    }
    for (presses.takes[0..presses.take_count]) |t| {
        if (self.take(world, t.cell, t.item, t.count) > 0) events.picked = true;
    }
    for (presses.stores[0..presses.store_count]) |s| _ = self.store(world, s.cell, s.item);
    if (pick_target) if (target) |hit| self.pick(hit);
    if (throw_held) try self.throwHeld(forward);
}

/// The shade the player looks at from `origin` along `dir` (unit length), within `reach`.
pub fn mobAt(self: *const Game, origin: Pos, dir: math.Vec3, reach: f32) ?Mobs.Hit {
    return Mobs.raycast(&self.registry, origin, dir, reach);
}

/// The villager the player looks at, as `mobAt`.
pub fn villagerAt(self: *const Game, origin: Pos, dir: math.Vec3, reach: f32) ?Mobs.Hit {
    return Mobs.raycastKind(&self.registry, entities.Villager, origin, dir, reach);
}

/// The player hits `shade` with the held item, the way it looks (`forward`):
/// harder with a sword, which wears like a tool does. A shade killed drops some coal.
pub fn attack(self: *Game, shade: Entity, forward: math.Vec3) !void {
    if (self.seat().attack_timer > 0) return;
    self.seat().attack_timer = attack_cooldown;
    self.seat().mining = null;
    const tool = self.heldTool();
    const damage: u8 = if (self.seat().mode == .creative) Mobs.max_health else if (tool) |t| t.attack() else item.hand_attack;
    if (tool != null and self.seat().mode == .survival) self.wearHeld();
    self.exhaust(exhaustion_dig);
    const at = Mobs.hit(&self.registry, shade, damage, forward) orelse return;
    const coal = self.rng.random().uintAtMost(u8, shade_coal);
    if (coal == 0) return;
    const random = self.rng.random();
    _ = try Items.spawn(
        &self.registry,
        .of(.coal, coal),
        at + Pos{ 0, 1, 0 },
        .{ random.float(f64) * 2 - 1, 3, random.float(f64) * 2 - 1 },
        drop_pickup_delay,
    );
}

/// Adds `amount` of exhaustion, taking a hunger point for every `exhaustion_per_point`.
fn exhaust(self: *Game, amount: f32) void {
    if (self.difficulty == .easy) return;
    const food = self.hunger();
    food.exhaustion += if (self.difficulty == .hard) amount * hard_exhaustion else amount;
    while (food.exhaustion >= exhaustion_per_point) {
        food.exhaustion -= exhaustion_per_point;
        food.points -|= 1;
    }
}

/// Whether the player may sprint: always in creative, in survival unless too hungry.
pub fn canSprint(self: *const Game) bool {
    return self.seatConst().mode == .creative or self.hungerConst().points > sprint_hunger;
}

/// Eats one of the held food in survival, if it would fill some hunger or give back
/// some health. Returns whether it did.
pub fn eat(self: *Game) bool {
    if (self.seat().mode != .survival) return false;
    const id = self.seat().inventory.held() orelse return false;
    const food = id.food() orelse return false;
    const hp = self.health();
    const stomach = self.hunger();
    const heals = food.health > 0 and !hp.isFull();
    if (stomach.points >= max_hunger and !heals) return false;
    stomach.points = @min(max_hunger, stomach.points + food.hunger);
    hp.heal(food.health);
    _ = self.seat().inventory.takeOne();
    return true;
}

pub fn hurt(self: *Game, amount: u32) void {
    self.health().hurt(amount, hurt_seconds);
    self.hunger().regen_timer = 0;
}

/// Back at the spawn point with full health; the hotbar is kept.
fn respawn(self: *Game) void {
    self.body().* = .init(self.spawn);
    self.health().points = max_health;
    self.hunger().* = .{ .points = max_hunger };
    self.seat().mining = null;
}

/// The chests, furnaces and dropped items, as saved in `entities.dat`: the containers
/// (Containers.zig), then the items (Items.zig).
pub fn encodeEntities(self: *const Game, out: *std.ArrayList(u8)) !void {
    try self.containers.encode(&self.registry, self.allocator, out);
    try Items.encode(&self.registry, self.allocator, out);
}

/// Replaces the containers and dropped items with those in `data` (from
/// `encodeEntities`). Files saved before items were have no items. On error, what was
/// read so far is kept.
pub fn decodeEntities(self: *Game, data: []const u8) !void {
    Items.clear(&self.registry);
    const used = try self.containers.decode(&self.registry, data);
    if (used == data.len) return;
    try Items.decode(&self.registry, data[used..]);
}

/// Breaks the block at `target`: in survival over time while `held` (returning to 0
/// when the target changes or the button is let go), in creative at once when
/// `clicked`. Returns whether it broke. `world.setBlock(x, y, z, BlockId) !void`.
pub fn dig(
    self: *Game,
    world: anytype,
    target: ?raycast.Hit,
    held: bool,
    clicked: bool,
    dt: f32,
) !bool {
    const hit = target orelse {
        self.seat().mining = null;
        return false;
    };
    const b = hit.block;
    if (self.seat().mode == .creative) {
        self.seat().mining = null;
        if (!clicked) return false;
        try world.setBlock(b[0], b[1], b[2], .air);
        try self.spillContainer(b);
        try self.uprootAbove(world, b);
        return true;
    }
    if (!held) {
        self.seat().mining = null;
        return false;
    }
    var mining: Mining = .{ .block = b };
    if (self.seat().mining) |m| {
        if (std.meta.eql(m.block, b)) mining = m;
    }
    const tool = self.heldTool();
    mining.progress += dt / breakTime(hit.id, tool);
    if (mining.progress < 1) {
        self.seat().mining = mining;
        return false;
    }
    self.seat().mining = null;
    try world.setBlock(b[0], b[1], b[2], .air);
    try self.spillContainer(b);
    try self.uprootAbove(world, b);
    // cutting grass and flowers doesn't wear a tool
    if (tool != null and !hit.id.isPlant()) self.wearHeld();
    self.exhaust(exhaustion_dig);
    const drop = if (canHarvest(hit.id, tool)) ItemId.dropOf(hit.id) else null;
    if (drop) |id| try self.dropAt(b, .of(id, 1));
    try self.dropMore(b, hit.id);
    if (hit.id == .ripe_wheat) try self.settlements.harvested(&self.registry, b);
    return true;
}

/// A plant standing on the broken block `b` goes with it, dropping what it drops in
/// survival. `world.getBlock(x, y, z) ?BlockId` as well.
fn uprootAbove(self: *Game, world: anytype, b: [3]i32) !void {
    const above = [3]i32{ b[0], b[1] + 1, b[2] };
    const id = world.getBlock(above[0], above[1], above[2]) orelse return;
    if (!id.isPlant()) return;
    try world.setBlock(above[0], above[1], above[2], .air);
    self.settlements.remove(&self.registry, above);
    if (self.seat().mode == .creative) return;
    if (ItemId.dropOf(id)) |drop| try self.dropAt(above, .of(drop, 1));
    try self.dropMore(above, id);
}

/// What the block `id`, broken at `b` in survival, drops now and then, or besides
/// `ItemId.dropOf`.
fn dropMore(self: *Game, b: [3]i32, id: BlockId) !void {
    const random = self.rng.random();
    const more: Stack = switch (id) {
        .leaves => if (random.uintLessThan(u32, apple_odds) == 0) .of(.apple, 1) else return,
        .tall_grass => if (random.uintLessThan(u32, seed_odds) == 0) .of(.wheat_seeds, 1) else return,
        // enough to plant again, and for a field to get bigger
        .ripe_wheat => .of(.wheat_seeds, random.intRangeAtMost(u8, 1, 2)),
        else => return,
    };
    try self.dropAt(b, more);
}

/// Pops `stack` out of block `b` as a dropped item.
fn dropAt(self: *Game, b: [3]i32, stack: Stack) !void {
    const random = self.rng.random();
    const center: Pos = .{ @as(f64, @floatFromInt(b[0])) + 0.5, @as(f64, @floatFromInt(b[1])) + 0.25, @as(f64, @floatFromInt(b[2])) + 0.5 };
    const velocity: Pos = .{ random.float(f64) * 2 - 1, 3, random.float(f64) * 2 - 1 };
    _ = try Items.spawn(&self.registry, stack, center, velocity, drop_pickup_delay);
}

/// The chest or furnace that was at the broken block `b`, if any, goes away and drops
/// everything it held. So does the settlement or the bed that it was.
fn spillContainer(self: *Game, b: [3]i32) !void {
    self.settlements.remove(&self.registry, b);
    const entity = self.containers.take(b) orelse return;
    defer self.registry.destroy(entity);
    if (self.seat().container) |open| {
        if (std.meta.eql(open, b)) self.seat().container = null;
    }
    // spawning items doesn't move the container's slots
    for (Containers.slots(&self.registry, entity)) |stack| {
        if (stack.count > 0) try self.dropAt(b, stack);
    }
}

fn heldTool(self: *const Game) ?Tool {
    const id = self.seatConst().inventory.held() orelse return null;
    return id.tool();
}

/// One use off the held tool, which breaks when it's worn out.
fn wearHeld(self: *Game) void {
    const slot = self.seat().inventory.selectedSlot();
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
    const m = self.seatConst().mining orelse return null;
    return .{ .block = m.block, .stage = @intFromFloat(m.progress * 10) };
}

/// Right click, at `target` if anything: opens a crafting table, chest or furnace,
/// eats the held food, or places the held block (see `place`). Returns whether a block
/// was placed.
pub fn use(self: *Game, world: anytype, target: ?raycast.Hit) !bool {
    if (target) |hit| {
        if (hit.id == .crafting_table or Containers.Kind.of(hit.id) != null) return self.place(world, hit);
    }
    if (self.eat()) return false;
    if (self.seat().inventory.wear(self.seat().inventory.selected)) return false;
    return self.place(world, target orelse return false);
}

/// Right click on `hit`: opens a crafting table, chest or furnace, or places the
/// selected block against the face, using one up in survival. Returns whether a block
/// was placed. `world.getBlock(x, y, z) ?BlockId` as well.
pub fn place(self: *Game, world: anytype, hit: raycast.Hit) !bool {
    if (hit.id == .crafting_table) {
        self.openScreen(.table);
        self.seat().opened_at = hit.block;
        return false;
    }
    if (Containers.Kind.of(hit.id)) |kind| {
        // one placed before containers had contents (or lost with a damaged save) starts empty
        _ = try self.containers.getOrCreate(&self.registry, hit.block, hit.id);
        self.seat().container = hit.block;
        self.openScreen(switch (kind) {
            .chest => .chest,
            .furnace => .furnace,
        });
        self.seat().opened_at = hit.block;
        return false;
    }
    // one that did nothing so far: lost with a damaged save, on another settlement's land
    // when it was placed, or a bed that came with a wanderer's home
    if ((hit.id == .hearth or hit.id == .bed) and !self.settlements.map.contains(hit.block)) {
        try self.settlements.placed(&self.registry, hit.block, hit.id);
    }
    if (std.meta.eql(hit.normal, .{ 0, 0, 0 })) return false;
    const id = (self.seat().inventory.held() orelse return false).block() orelse return false;
    // grass and flowers make way, like air
    const p = if (hit.id.isPlant()) hit.block else hit.adjacent();
    if (world.getBlock(p[0], p[1], p[2]) == null) return false;
    if (id.isPlant() and !onSoil(world, p)) return false;
    if (id.isSolid() and self.anyoneIn(p)) return false;
    try self.putBlock(world, p, id);
    if (self.seat().mode == .survival) _ = self.seat().inventory.takeOne();
    return true;
}

/// Whether any player stands in block `p`.
fn anyoneIn(self: *const Game, p: [3]i32) bool {
    var it = self.registry.viewConst(.{ Seat, Body });
    while (it.next()) |e| {
        if (it.get(Body, e).intersectsBlock(p[0], p[1], p[2])) return true;
    }
    return false;
}

fn putBlock(self: *Game, world: anytype, p: [3]i32, id: BlockId) !void {
    try world.setBlock(p[0], p[1], p[2], id);
    if (Containers.Kind.of(id) != null) try self.containers.create(&self.registry, p, id);
    try self.settlements.placed(&self.registry, p, id);
}

/// Plants only grow on soil.
const onSoil = Crops.soilUnder;

/// Whether `build` would place a block, or the first reason it wouldn't.
pub const BuildCheck = enum {
    ok,
    /// something is there already
    occupied,
    /// not carried, or not a block
    no_item,
    /// no block next to it (or no soil under a plant)
    no_support,
    /// out of the player's reach
    too_far,
    /// the player stands there
    in_player,
};

/// Whether the player can place `what` at `cell` from where they are.
/// `world.getBlock(x, y, z) ?BlockId`, null where it isn't loaded, which is too far.
pub fn checkBuild(self: *const Game, world: anytype, cell: [3]i32, what: ItemId) BuildCheck {
    const id = what.block() orelse return .no_item;
    if (self.seatConst().inventory.countOf(what) == 0) return .no_item;
    switch (roomFor(world, cell, id)) {
        .ok => {},
        else => |no| return no,
    }
    const player = self.bodyConst();
    if (cellDistance(player.eye(1), cell) > block_reach) return .too_far;
    if (id.isSolid() and self.anyoneIn(cell)) return .in_player;
    return .ok;
}

/// The part of `checkBuild` that is about the world: whether the block `id` could go at
/// `cell` whoever placed it, `.too_far` where the world isn't loaded.
pub fn roomFor(world: anytype, cell: [3]i32, id: BlockId) BuildCheck {
    const there = world.getBlock(cell[0], cell[1], cell[2]) orelse return .too_far;
    // like air, water, grass and flowers make way
    if (there != .air and there != .water and !there.isPlant()) return .occupied;
    if (id.isPlant()) {
        if (!onSoil(world, cell)) return .no_support;
    } else for ([_][3]i32{
        .{ 0, -1, 0 },
        .{ 0, 1, 0 },
        .{ 1, 0, 0 },
        .{ -1, 0, 0 },
        .{ 0, 0, 1 },
        .{ 0, 0, -1 },
    }) |d| {
        const next = world.getBlock(cell[0] + d[0], cell[1] + d[1], cell[2] + d[2]) orelse continue;
        if (next.isSolid()) break;
    } else return .no_support;
    return .ok;
}

/// How far the nearest point of the block `cell` is from `eye`.
pub fn cellDistance(eye: Pos, cell: [3]i32) f64 {
    const from: [3]f64 = eye;
    var sum: f64 = 0;
    for (from, cell) |v, min| {
        const lo: f64 = @floatFromInt(min);
        const d = v - std.math.clamp(v, lo, lo + 1);
        sum += d * d;
    }
    return @sqrt(sum);
}

/// Places `what` at `cell` if `checkBuild` allows it, using one up in survival, from
/// whichever slot has it. Unlike `place`, the player needn't see the face it goes
/// against. Returns whether it was placed.
pub fn build(self: *Game, world: anytype, cell: [3]i32, what: ItemId) !bool {
    if (self.checkBuild(world, cell, what) != .ok) return false;
    try self.putBlock(world, cell, what.block().?);
    if (self.seat().mode == .survival) _ = self.seat().inventory.takeOneOf(what);
    return true;
}

/// Moves up to `count` of `what` from the chest at `cell` into the player's inventory, as
/// many as fit, if they reach it. Returns how many.
pub fn take(self: *Game, world: anytype, cell: [3]i32, what: ItemId, count: u32) u32 {
    if (world.getBlock(cell[0], cell[1], cell[2]) != .chest) return 0;
    if (cellDistance(self.bodyConst().eye(1), cell) > block_reach) return 0;
    const entity = self.containers.get(cell) orelse return 0;
    const chest = self.registry.tryGet(Containers.Chest, entity) orelse return 0;
    var left = count;
    for (&chest.slots) |*slot| {
        if (slot.count == 0 or slot.item != what) continue;
        var stack = slot.*;
        stack.count = @intCast(@min(slot.count, left));
        const moved = stack.count - self.seat().inventory.addStack(stack);
        slot.count -= moved;
        if (slot.count == 0) slot.* = .{};
        left -= moved;
        // full, or enough
        if (moved < stack.count or left == 0) break;
    }
    return count - left;
}

/// Moves all of `what` that the player carries into the chest at `cell`, as many as fit,
/// if they reach it. Returns how many.
pub fn store(self: *Game, world: anytype, cell: [3]i32, what: ItemId) u32 {
    if (world.getBlock(cell[0], cell[1], cell[2]) != .chest) return 0;
    if (cellDistance(self.bodyConst().eye(1), cell) > block_reach) return 0;
    const entity = self.containers.get(cell) orelse return 0;
    const chest = self.registry.tryGet(Containers.Chest, entity) orelse return 0;
    var moved: u32 = 0;
    for (&self.seat().inventory.slots) |*slot| {
        if (slot.count == 0 or slot.item != what) continue;
        const left = Inventory.addTo(chest.slots[0..], slot.*);
        moved += slot.count - left;
        slot.count = left;
        if (left > 0) break;
        slot.* = .{};
    }
    return moved;
}

/// The block to outline for `use` at `hit`: where the held block would go, or `hit`'s
/// own when it would be opened, or nothing would be placed.
pub fn useCell(self: *const Game, hit: raycast.Hit) [3]i32 {
    if (hit.id == .crafting_table or Containers.Kind.of(hit.id) != null) return hit.block;
    if (hit.id.isPlant()) return hit.block;
    const stack = self.seatConst().inventory.slots[self.seatConst().inventory.selected];
    if (stack.count == 0 or stack.item.block() == null) return hit.block;
    return hit.adjacent();
}

/// Creative's pick block: the targeted block into the hotbar.
pub fn pick(self: *Game, hit: raycast.Hit) void {
    if (self.seat().mode == .creative) self.seat().inventory.pick(.fromBlock(hit.id));
}

/// Throws one of the selected item the way the player looks.
pub fn throwHeld(self: *Game, forward: math.Vec3) !void {
    var one = self.seat().inventory.selectedSlot().*;
    if (one.count == 0) return;
    one.count = 1;
    if (self.seat().mode == .survival) _ = self.seat().inventory.takeOne();
    try self.throwStack(forward, one);
}

fn throwStack(self: *Game, forward: math.Vec3, stack: Stack) !void {
    // the host throws it
    if (self.predicting) return;
    const dir: Pos = @floatCast(forward);
    const from = self.body().eye(1) - Pos{ 0, 0.3, 0 } + dir * @as(Pos, @splat(0.3));
    const velocity = dir * @as(Pos, @splat(throw_speed)) + Pos{ 0, 1.5, 0 };
    _ = try Items.spawn(&self.registry, stack, from, velocity, throw_pickup_delay);
}

pub fn openScreen(self: *Game, screen: Screen) void {
    self.seat().screen = screen;
    self.seat().opened_at = null;
    self.seat().mining = null;
    self.seat().break_held = false;
}

/// Closes the open screen, putting what's in the crafting grid and on the cursor back
/// in the inventory; what doesn't fit is thrown out in front of the player.
pub fn closeScreen(self: *Game, forward: math.Vec3) !void {
    self.seat().screen = null;
    for (self.seat().craft ++ [1]Stack{self.seat().cursor}) |stack| {
        if (stack.count == 0) continue;
        var left = stack;
        left.count = self.seat().inventory.addStack(stack);
        if (left.count > 0) try self.throwStack(forward, left);
    }
    self.seat().craft = @splat(.{});
    self.seat().cursor = .{};
    self.seat().container = null;
    self.seat().opened_at = null;
}

/// Whether the player went too far from what the open screen belongs to.
fn leftScreen(self: *Game) bool {
    const cell = self.seat().opened_at orelse return false;
    const middle = @as(Pos, @floatFromInt(@as(@Vector(3, i32), cell))) + @as(Pos, @splat(0.5));
    const d = middle - self.body().eye(1);
    // a block reached at its near side has its middle a little further away
    const farthest = block_reach + 1.5;
    return @reduce(.Add, d * d) > farthest * farthest;
}

/// The slots of the open chest or furnace; empty when none is open.
pub fn containerSlots(self: *Game) []Stack {
    const pos = self.seat().container orelse return &.{};
    const entity = self.containers.get(pos) orelse return &.{};
    return Containers.slots(&self.registry, entity);
}

/// The open furnace, if a furnace is open.
pub fn openFurnace(self: *Game) ?*Furnace {
    const pos = self.seat().container orelse return null;
    const entity = self.containers.get(pos) orelse return null;
    return self.registry.tryGet(Furnace, entity);
}

/// The open screen's crafting grid.
pub fn grid(self: *Game) []Stack {
    const screen = self.seat().screen orelse return self.seat().craft[0..0];
    const w = screen.gridWidth();
    return self.seat().craft[0 .. w * w];
}

/// What the crafting grid makes, if anything.
pub fn craftResult(self: *Game) ?Stack {
    const screen = self.seat().screen orelse return null;
    return crafting.match(self.grid(), screen.gridWidth());
}

/// A click on a slot of the open screen; `shift` moves stacks straight across
/// between the hotbar, the backpack and the crafting grid.
pub fn clickSlot(self: *Game, slot: SlotRef, button: Inventory.Button, shift: bool) void {
    switch (slot) {
        .inventory => |i| {
            if (shift) {
                if (self.moveToContainer(i)) return;
                if (self.seat().screen == .inventory and self.seat().inventory.wear(i)) return;
                self.seat().inventory.quickMove(i);
            } else {
                Inventory.click(&self.seat().inventory.slots[i], &self.seat().cursor, button);
            }
        },
        .craft => |i| {
            const s = &self.grid()[i];
            if (shift) {
                s.count = self.seat().inventory.addStack(s.*);
                if (s.count == 0) s.* = .{};
            } else {
                Inventory.click(s, &self.seat().cursor, button);
            }
        },
        .result => self.takeResult(shift),
        .armor => |i| {
            const s = &self.seat().inventory.armor[i];
            if (shift) {
                s.count = self.seat().inventory.addStack(s.*);
                if (s.count == 0) s.* = .{};
            } else if (self.seat().cursor.count == 0 or Inventory.fitsArmor(self.seat().cursor, i)) {
                // one piece at most: swap with the cursor
                std.mem.swap(Stack, s, &self.seat().cursor);
            }
        },
        .container => |i| {
            const slots = self.containerSlots();
            if (i >= slots.len) return;
            const s = &slots[i];
            const is_furnace = self.openFurnace() != null;
            if (shift) {
                s.count = self.seat().inventory.addStack(s.*);
                if (s.count == 0) s.* = .{};
            } else if (is_furnace and i == Furnace.output) {
                takeAll(s, &self.seat().cursor);
            } else if (is_furnace and i == Furnace.fuel and self.seat().cursor.count > 0 and !smelting.isFuel(self.seat().cursor.item)) {
                return;
            } else {
                Inventory.click(s, &self.seat().cursor, button);
            }
        },
        .palette => |id| {
            if (self.seat().mode != .creative) return;
            if (shift) {
                _ = self.seat().inventory.add(id, id.maxStack());
            } else {
                self.seat().cursor = .of(id, if (button == .left) id.maxStack() else 1);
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
    const stack = &self.seat().inventory.slots[i];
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
        if (self.seat().cursor.count == 0) {
            self.seat().cursor = result;
        } else if (self.seat().cursor.stacksWith(result) and self.seat().cursor.roomFor(result.item) >= result.count) {
            self.seat().cursor.count += result.count;
        } else return;
        crafting.consume(self.grid());
        return;
    }
    for (0..Stack.max) |_| {
        const result = self.craftResult() orelse return;
        var trial = self.seat().inventory;
        if (trial.addStack(result) != 0) return;
        self.seat().inventory = trial;
        crafting.consume(self.grid());
    }
}

/// For tests: stone below y = 0, plus whatever was set.
pub const TestWorld = struct {
    blocks: std.AutoHashMapUnmanaged([3]i32, BlockId) = .empty,

    pub fn deinit(self: *TestWorld) void {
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

    pub fn solidWidth(self: *const TestWorld, x: i32, y: i32, z: i32) f32 {
        return self.getBlock(x, y, z).?.solidWidth();
    }

    pub fn isWater(self: *const TestWorld, x: i32, y: i32, z: i32) bool {
        return self.getBlock(x, y, z).? == .water;
    }

    /// dark everywhere
    pub fn getLight(_: *const TestWorld, _: i32, _: i32, _: i32) ?u8 {
        return 0;
    }

    /// what `Area.View` falls back to outside its area
    pub fn generatedBlock(_: *const TestWorld, _: i32, y: i32, _: i32) BlockId {
        return if (y < 0) .stone else .air;
    }
};

const testing = std.testing;

/// The slots of the container at `pos`, if there is one.
fn containerAt(self: *Game, pos: [3]i32) ?[]Stack {
    return Containers.slots(&self.registry, self.containers.get(pos) orelse return null);
}
const test_dt = 1.0 / 60.0;

fn hitAt(block: [3]i32, id: BlockId) raycast.Hit {
    return .{
        .block = block,
        .normal = .{ 0, 1, 0 },
        .id = id,
        .distance = 2,
    };
}

test "survival: digging takes the block's time, and its drop is picked up" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    try world.setBlock(1, -1, 0, .dirt);
    const target = hitAt(.{ 1, -1, 0 }, .dirt);

    const steps: usize = @intFromFloat(@ceil(breakTime(.dirt, null) / test_dt));
    for (0..steps - 1) |_| try testing.expect(!try game.dig(&world, target, true, false, test_dt));
    try testing.expectEqual(BlockId.dirt, world.getBlock(1, -1, 0).?);
    try testing.expect(try game.dig(&world, target, true, false, 2 * test_dt));
    try testing.expectEqual(BlockId.air, world.getBlock(1, -1, 0).?);
    try testing.expectEqual(null, game.seat().mining);

    for (0..120) |_| {
        game.body().step(&world, .{}, 0, 0, test_dt);
        _ = game.step(&world, test_dt);
    }
    try testing.expectEqual(ItemId.dirt, game.seat().inventory.held().?);
    try testing.expectEqual(0, Items.count(&game.registry));
}

test "survival: bedrock never breaks" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    try world.setBlock(1, -1, 0, .bedrock);
    const target = hitAt(.{ 1, -1, 0 }, .bedrock);
    for (0..600) |_| try testing.expect(!try game.dig(&world, target, true, false, test_dt));
    try testing.expectEqual(BlockId.bedrock, world.getBlock(1, -1, 0).?);
}

test "survival: letting go or looking away starts over" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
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
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    game.setMode(.creative);
    const target = hitAt(.{ 3, -1, 0 }, .stone);
    try testing.expect(!try game.dig(&world, target, true, false, 10));
    try testing.expect(try game.dig(&world, target, true, true, 0));
    try testing.expectEqual(0, Items.count(&game.registry));

    const held = game.seat().inventory.held().?;
    try testing.expect(try game.place(&world, hitAt(.{ 3, -1, 2 }, .stone)));
    try testing.expectEqual(held.block().?, world.getBlock(3, 0, 2).?);
    try testing.expectEqual(held, game.seat().inventory.held().?);
}

test "survival: placing uses up blocks, and not inside the player" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    try testing.expect(!try game.place(&world, hitAt(.{ 3, -1, 0 }, .stone)));
    _ = game.seat().inventory.add(.planks, 1);
    try testing.expect(!try game.place(&world, hitAt(.{ 0, -1, 0 }, .stone)));
    try testing.expect(try game.place(&world, hitAt(.{ 3, -1, 0 }, .stone)));
    try testing.expectEqual(BlockId.planks, world.getBlock(3, 0, 0).?);
    try testing.expectEqual(null, game.seat().inventory.held());
}

test "falls hurt in survival only; dying respawns with full health" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 10, 0.5 });
    for (0..120) |_| {
        game.body().step(&world, .{}, 0, 0, test_dt);
        _ = game.step(&world, test_dt);
    }
    try testing.expectEqual(max_health - 7, game.health().points);

    game.setMode(.creative);
    game.body().* = .init(.{ 0.5, 10, 0.5 });
    for (0..120) |_| {
        game.body().step(&world, .{}, 0, 0, test_dt);
        _ = game.step(&world, test_dt);
    }
    try testing.expectEqual(max_health - 7, game.health().points);

    game.setMode(.survival);
    game.body().* = .init(.{ 30.5, 40, 30.5 });
    var died = false;
    for (0..240) |_| {
        game.body().step(&world, .{}, 0, 0, test_dt);
        died = died or game.step(&world, test_dt).died;
    }
    try testing.expect(died);
    try testing.expectEqual(max_health, game.health().points);
    try testing.expectEqual(0.5, game.body().motion.position[0]);
}

test "heals over time in survival" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    game.hurt(3);
    try testing.expectEqual(max_health - 3, game.health().points);
    for (0..@as(usize, regen_seconds) * 60 + 5) |_| _ = game.step(&world, test_dt);
    try testing.expectEqual(max_health - 2, game.health().points);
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
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.seat().inventory.slots[0] = .of(.wooden_pickaxe, 1);
    game.seat().inventory.slots[0].durability = 2;
    try world.setBlock(1, -1, 0, .iron_ore);
    try testing.expect(try game.dig(&world, hitAt(.{ 1, -1, 0 }, .iron_ore), true, false, 100));
    try testing.expectEqual(0, Items.count(&game.registry));
    try testing.expectEqual(1, game.seat().inventory.slots[0].durability);
    try testing.expect(try game.dig(&world, hitAt(.{ 2, -1, 0 }, .stone), true, false, 100));
    try testing.expectEqual(1, Items.count(&game.registry));
    try testing.expectEqual(Stack{}, game.seat().inventory.slots[0]);
}

test "crafting: grid to cursor, shift-crafting, and closing gives everything back" {
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    game.seat().inventory.slots[0] = .of(.log, 3);
    game.openScreen(.inventory);
    game.clickSlot(.{ .inventory = 0 }, .left, false);
    game.clickSlot(.{ .craft = 3 }, .left, false);
    try testing.expectEqual(Stack.of(.planks, 4), game.craftResult().?);
    game.clickSlot(.result, .left, false);
    game.clickSlot(.result, .left, false);
    try testing.expectEqual(Stack.of(.planks, 8), game.seat().cursor);
    try testing.expectEqual(Stack.of(.log, 1), game.seat().craft[3]);

    game.clickSlot(.{ .inventory = 5 }, .left, false);
    game.clickSlot(.result, .left, true);
    try testing.expectEqual(Stack.of(.planks, 12), game.seat().inventory.slots[5]);
    try testing.expectEqual(null, game.craftResult());

    // planks in all four slots of the 2×2 grid make a crafting table
    for (0..4) |i| {
        game.clickSlot(.{ .inventory = 5 }, .left, false);
        game.clickSlot(.{ .craft = i }, .right, false);
        game.clickSlot(.{ .inventory = 5 }, .left, false);
    }
    try testing.expectEqual(ItemId.crafting_table, game.craftResult().?.item);
    game.clickSlot(.{ .inventory = 5 }, .left, false);
    try testing.expectEqual(Stack.of(.planks, 8), game.seat().cursor);

    try game.closeScreen(.{ 0, 0, 1 });
    try testing.expectEqual(null, game.seat().screen);
    try testing.expectEqual(Stack{}, game.seat().cursor);
    var planks: u32 = 0;
    for (game.seat().inventory.slots) |slot| {
        if (slot.item == .planks) planks += slot.count;
    }
    try testing.expectEqual(12, planks);
    try testing.expectEqual(0, Items.count(&game.registry));
}

test "a crafting table opens the 3×3 grid instead of being built on" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    _ = game.seat().inventory.add(.dirt, 1);
    try testing.expect(!try game.place(&world, hitAt(.{ 3, -1, 0 }, .crafting_table)));
    try testing.expectEqual(Screen.table, game.seat().screen.?);
    try testing.expectEqual(9, game.grid().len);
}

test "a placed chest opens, holds items, and spills them when broken" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    game.seat().inventory.slots[0] = .of(.chest, 1);
    game.seat().inventory.slots[1] = .of(.coal, 20);
    try testing.expect(try game.place(&world, hitAt(.{ 3, -1, 0 }, .stone)));
    try testing.expectEqual(BlockId.chest, world.getBlock(3, 0, 0).?);
    try testing.expect(game.containers.get(.{ 3, 0, 0 }) != null);

    try testing.expect(!try game.place(&world, hitAt(.{ 3, 0, 0 }, .chest)));
    try testing.expectEqual(Screen.chest, game.seat().screen.?);
    try testing.expectEqual(0, game.grid().len);
    try testing.expectEqual(Containers.chest_size, game.containerSlots().len);

    // shift-click in, a click back out
    game.clickSlot(.{ .inventory = 1 }, .left, true);
    try testing.expectEqual(Stack{}, game.seat().inventory.slots[1]);
    try testing.expectEqual(Stack.of(.coal, 20), game.containerSlots()[0]);
    game.clickSlot(.{ .container = 0 }, .right, false);
    try testing.expectEqual(Stack.of(.coal, 10), game.seat().cursor);
    game.clickSlot(.{ .container = 5 }, .left, false);
    try testing.expectEqual(Stack.of(.coal, 10), game.containerSlots()[5]);

    // closing keeps the contents in the chest
    try game.closeScreen(.{ 0, 0, 1 });
    try testing.expectEqual(null, game.seat().container);
    try testing.expectEqual(0, game.containerSlots().len);
    try testing.expectEqual(Stack.of(.coal, 10), game.containerAt(.{ 3, 0, 0 }).?[5]);

    // breaking it drops the chest and both stacks
    try testing.expect(try game.dig(&world, hitAt(.{ 3, 0, 0 }, .chest), true, false, 100));
    try testing.expectEqual(null, game.containers.get(.{ 3, 0, 0 }));
    try testing.expectEqual(3, Items.count(&game.registry));
}

test "walking away from a chest closes it, but the inventory stays open" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    try world.setBlock(3, 0, 0, .chest);
    for ([_]BlockId{ .chest, .crafting_table }) |id| {
        game.body().* = .init(.{ 0.5, 0, 0.5 });
        _ = try game.place(&world, hitAt(.{ 3, 0, 0 }, id));
        try testing.expect(!(try game.tick(&world, .{}, 1, 0.05)).closed_screen);
        try testing.expect(game.seat().screen != null);
        game.seat().cursor = .of(.coal, 3);
        game.body().* = .init(.{ -6.5, 0, 0.5 });
        try testing.expect((try game.tick(&world, .{}, 1, 0.05)).closed_screen);
        try testing.expectEqual(null, game.seat().screen);
        try testing.expectEqual(null, game.seat().container);
        // what was carried isn't lost
        try testing.expectEqual(0, game.seat().cursor.count);
    }
    try testing.expectEqual(6, game.seat().inventory.countOf(.coal));
    game.openScreen(.inventory);
    game.body().* = .init(.{ 20.5, 0, 0.5 });
    try testing.expect(!(try game.tick(&world, .{}, 1, 0.05)).closed_screen);
}

test "a furnace takes fuel and smeltables by shift-click, and its output can only be taken" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    try world.setBlock(2, 0, 0, .furnace);
    // no entity yet (placed before furnaces had one): opening makes an empty one
    _ = try game.place(&world, hitAt(.{ 2, 0, 0 }, .furnace));
    try testing.expectEqual(Screen.furnace, game.seat().screen.?);
    try testing.expect(game.openFurnace() != null);

    game.seat().inventory.slots[0] = .of(.iron_ore, 2);
    game.seat().inventory.slots[1] = .of(.coal, 3);
    game.seat().inventory.slots[2] = .of(.dirt, 5);
    game.clickSlot(.{ .inventory = 0 }, .left, true);
    game.clickSlot(.{ .inventory = 1 }, .left, true);
    // neither smelts nor burns: moves to the backpack as usual
    game.clickSlot(.{ .inventory = 2 }, .left, true);
    const slots = game.containerSlots();
    try testing.expectEqual(Stack.of(.iron_ore, 2), slots[Furnace.input]);
    try testing.expectEqual(Stack.of(.coal, 3), slots[Furnace.fuel]);
    try testing.expectEqual(Stack.of(.dirt, 5), game.seat().inventory.slots[Inventory.hotbar]);

    // dirt doesn't go in as fuel, or anywhere into the output
    game.clickSlot(.{ .inventory = Inventory.hotbar }, .left, false);
    game.clickSlot(.{ .container = Furnace.fuel }, .left, false);
    try testing.expectEqual(Stack.of(.coal, 3), slots[Furnace.fuel]);
    game.clickSlot(.{ .container = Furnace.output }, .left, false);
    try testing.expectEqual(Stack{}, slots[Furnace.output]);
    try testing.expectEqual(Stack.of(.dirt, 5), game.seat().cursor);
    game.clickSlot(.{ .inventory = Inventory.hotbar }, .left, false);

    for (0..@as(usize, 2 * smelting.smelt_seconds) * 60 + 10) |_| _ = game.step(
        &world,
        test_dt,
    );
    try testing.expectEqual(Stack.of(.iron_ingot, 2), slots[Furnace.output]);
    try testing.expectEqual(Stack.of(.coal, 2), slots[Furnace.fuel]);
    game.clickSlot(.{ .container = Furnace.output }, .right, false);
    try testing.expectEqual(Stack.of(.iron_ingot, 2), game.seat().cursor);
    try testing.expectEqual(Stack{}, slots[Furnace.output]);
}

test "chests, furnaces and dropped items survive saving" {
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const chest = try game.containers.getOrCreate(
        &game.registry,
        .{ 4, 5, 6 },
        .chest,
    );
    Containers.slots(&game.registry, chest)[3] = .of(.coal, 9);
    _ = try Items.spawn(&game.registry, .of(.dirt, 2), .{ 1, 2, 3 }, .{ 0, 0, 0 }, 0);
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(testing.allocator);
    try game.encodeEntities(&data);

    var loaded = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer loaded.deinit();
    try loaded.decodeEntities(data.items);
    try testing.expectEqual(Stack.of(.coal, 9), loaded.containerAt(.{ 4, 5, 6 }).?[3]);
    try testing.expectEqual(1, Items.count(&loaded.registry));
    try testing.expectEqual(
        Stack.of(.dirt, 2),
        loaded.registry.storage(Items.Item).values.items[0].stack,
    );

    // a file from before dropped items were saved has only the containers
    var old: std.ArrayList(u8) = .empty;
    defer old.deinit(testing.allocator);
    try game.containers.encode(&game.registry, testing.allocator, &old);
    try loaded.decodeEntities(old.items);
    try testing.expectEqual(0, Items.count(&loaded.registry));
    try testing.expect(loaded.containers.get(.{ 4, 5, 6 }) != null);
}

test "hunger drains with effort, and only a full stomach heals" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });

    // standing still for a minute costs less than a point; sprinting for one costs many
    for (0..60 * 60) |_| _ = game.step(&world, test_dt);
    try testing.expectEqual(max_hunger, game.hunger().points);
    for (0..60 * 60) |_| {
        game.body().step(&world, .{ .forward = 1, .sprint = true }, 0, 0, test_dt);
        _ = game.step(&world, test_dt);
    }
    try testing.expect(game.hunger().points < max_hunger - 5);

    // too hungry to heal or sprint; starving hurts down to 1 health
    game.hunger().points = regen_hunger - 1;
    game.hurt(4);
    for (0..@as(usize, regen_seconds) * 60 * 3) |_| _ = game.step(&world, test_dt);
    try testing.expectEqual(max_health - 4, game.health().points);
    game.hunger().points = sprint_hunger;
    try testing.expect(!game.canSprint());
    game.hunger().points = 0;
    for (0..60 * 60 * 2) |_| _ = game.step(&world, test_dt);
    try testing.expectEqual(1, game.health().points);

    // healing costs hunger
    game.hunger().points = max_hunger;
    for (0..@as(usize, regen_seconds) * 60 * 4 + 5) |_| _ = game.step(&world, test_dt);
    try testing.expectEqual(5, game.health().points);
    try testing.expect(game.hunger().points < max_hunger);
}

/// Hunger points a minute of sprinting on flat ground costs.
fn sprintMinute(game: *Game, world: *TestWorld) u8 {
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    game.hunger().* = .{ .points = max_hunger };
    for (0..60 * 60) |_| {
        game.body().step(world, .{ .forward = 1, .sprint = true }, 0, 0, test_dt);
        _ = game.step(world, test_dt);
    }
    return max_hunger - game.hunger().points;
}

test "hunger goes by time spent moving, not by distance" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    // the rates at full speed, whatever the speeds are: about 0.58 exhaustion a second
    const expected = 60 * (exhaustion_idle + exhaustion_sprint) / exhaustion_per_point;
    const cost: f32 = @floatFromInt(sprintMinute(&game, &world));
    try testing.expect(@abs(cost - expected) <= 1.5);
}

test "easy never gets hungry, and heals" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.setDifficulty(.easy);
    try testing.expectEqual(0, sprintMinute(&game, &world));
    // even after being made hungry
    game.hunger().points = 3;
    _ = game.step(&world, test_dt);
    try testing.expectEqual(max_hunger, game.hunger().points);
    game.hurt(4);
    for (0..@as(usize, regen_seconds) * 60 * 4 + 5) |_| _ = game.step(&world, test_dt);
    try testing.expectEqual(max_health, game.health().points);
    try testing.expectEqual(max_hunger, game.hunger().points);
}

test "hard drains hunger twice as fast, and shades hit harder" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const medium = sprintMinute(&game, &world);
    game.setDifficulty(.hard);
    const hard = sprintMinute(&game, &world);
    try testing.expect(hard >= 2 * medium - 1 and hard <= 2 * medium + 1);

    game.health().* = .full(max_health);
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    _ = try game.mobs.spawn(&game.registry, .{ 1.5, 0, 0.5 });
    try game.stepMobs(&world, 1, test_dt);
    try testing.expectEqual(max_health - 5, game.health().points);
}

test "eating fills hunger and uses up the food; a golden apple heals" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    game.seat().inventory.slots[0] = .of(.apple, 2);
    // not hungry: nothing happens
    try testing.expect(!try game.use(&world, null));
    try testing.expectEqual(2, game.seat().inventory.slots[0].count);

    game.hunger().points = 10;
    _ = try game.use(&world, hitAt(.{ 3, -1, 0 }, .stone));
    try testing.expectEqual(14, game.hunger().points);
    try testing.expectEqual(1, game.seat().inventory.slots[0].count);
    try testing.expectEqual(BlockId.air, world.getBlock(3, 0, 0).?);

    game.seat().inventory.slots[0] = .of(.golden_apple, 1);
    game.hunger().points = max_hunger;
    game.hurt(10);
    try testing.expect(game.eat());
    try testing.expectEqual(max_health - 2, game.health().points);
    try testing.expectEqual(null, game.seat().inventory.held());
}

test "plants: a flower drops and replants on soil only; grass drops nothing" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    try world.setBlock(3, -1, 0, .dirt);
    try world.setBlock(3, 0, 0, .poppy);
    try world.setBlock(4, -1, 0, .grass);
    try world.setBlock(4, 0, 0, .tall_grass);

    // breaking the dirt under the poppy pops the poppy too
    var steps: usize = 0;
    while (!try game.dig(&world, hitAt(.{ 3, -1, 0 }, .dirt), true, false, test_dt)) steps += 1;
    try testing.expectEqual(BlockId.air, world.getBlock(3, 0, 0).?);
    try testing.expectEqual(2, Items.count(&game.registry));

    // tall grass breaks almost at once and leaves nothing
    steps = 0;
    while (!try game.dig(&world, hitAt(.{ 4, 0, 0 }, .tall_grass), true, false, test_dt)) steps += 1;
    try testing.expect(steps < 5);
    try testing.expectEqual(BlockId.air, world.getBlock(4, 0, 0).?);
    try testing.expectEqual(2, Items.count(&game.registry));

    // a poppy in hand goes on grass, not on stone
    game.seat().inventory.slots[game.seat().inventory.selected] = .of(.poppy, 2);
    try testing.expect(!try game.place(&world, hitAt(.{ 6, -1, 0 }, .stone)));
    try testing.expect(try game.place(&world, hitAt(.{ 4, -1, 0 }, .grass)));
    try testing.expectEqual(BlockId.poppy, world.getBlock(4, 0, 0).?);
    // a block placed against a plant takes its place
    game.seat().inventory.slots[game.seat().inventory.selected] = .of(.dirt, 1);
    try testing.expect(try game.place(&world, hitAt(.{ 4, 0, 0 }, .poppy)));
    try testing.expectEqual(BlockId.dirt, world.getBlock(4, 0, 0).?);
}

test "leaves sometimes drop an apple" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    for (0..200) |i| {
        const x: i32 = @intCast(i);
        try world.setBlock(x, 5, 0, .leaves);
        try testing.expect(try game.dig(&world, hitAt(.{ x, 5, 0 }, .leaves), true, false, 100));
    }
    const apples = Items.count(&game.registry);
    try testing.expect(apples > 200 / apple_odds / 3 and apples < 200 / apple_odds * 3);
    for (game.registry.storage(Items.Item).values.items) |it| try testing.expectEqual(
        ItemId.apple,
        it.stack.item,
    );
}

test "shades hurt and push the player; swords kill them faster and they drop coal" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    const first = try game.mobs.spawn(&game.registry, .{ 1.5, 0, 0.5 });
    try game.stepMobs(&world, 1, test_dt);
    try testing.expectEqual(max_health - Mobs.attack_damage, game.health().points);
    try testing.expect(game.body().motion.velocity[0] < 0);

    // by hand it takes a hit per health point; a crystal sword three
    var hits: usize = 0;
    while (game.registry.valid(first)) : (hits += 1) {
        try game.attack(first, .{ 1, 0, 0 });
        game.seat().attack_timer = 0;
    }
    try testing.expectEqual(Mobs.max_health, hits);

    game.seat().inventory.slots[0] = .of(.crystal_sword, 1);
    Items.clear(&game.registry);
    var drops: usize = 0;
    for (0..20) |_| {
        const shade = try game.mobs.spawn(&game.registry, .{ 1.5, 0, 0.5 });
        hits = 0;
        while (game.registry.valid(shade)) : (hits += 1) {
            try game.attack(shade, .{ 1, 0, 0 });
            game.seat().attack_timer = 0;
        }
        try testing.expectEqual(3, hits);
    }
    for (game.registry.storage(Items.Item).values.items) |it| {
        try testing.expectEqual(ItemId.coal, it.stack.item);
        drops += it.stack.count;
    }
    try testing.expect(drops > 5 and drops < 40);
    try testing.expectEqual(
        ItemId.crystal_sword.tool().?.durability() - 60,
        game.seat().inventory.slots[0].durability,
    );
}

test "with two players, shades go for the nearer, and items to whoever walks over them" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const local = game.player;
    const other = try game.addPlayer(.{ 20.5, 0, 0.5 }, .survival);
    try testing.expectEqual(2, game.playerCount());
    _ = try game.mobs.spawn(&game.registry, .{ 19.5, 0, 0.5 });
    try game.stepMobs(&world, 1, test_dt);
    try testing.expectEqual(max_health, game.health().points);
    try testing.expect(game.player.eql(local));
    try testing.expectEqual(max_health - Mobs.attack_damage, game.registry.get(Health, other).points);

    _ = try Items.spawn(&game.registry, .of(.planks, 3), .{ 20.5, 0, 0.5 }, .{ 0, 0, 0 }, 0);
    _ = try game.tickPlayer(&world, other, .{}, test_dt);
    try testing.expectEqual(3, game.registry.get(Seat, other).inventory.countOf(.planks));
    try testing.expectEqual(0, game.seat().inventory.countOf(.planks));

    // a block doesn't go inside the other player either
    game.registry.get(Body, other).* = .init(.{ 2.5, 0, 0.5 });
    game.seat().inventory.slots[0] = .of(.planks, 1);
    try testing.expectEqual(.in_player, game.checkBuild(&world, .{ 2, 0, 0 }, .planks));
    game.removePlayer(other);
    try testing.expectEqual(1, game.playerCount());
}

test "peaceful clears the shades, and none spawn or hit" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    _ = try game.mobs.spawn(&game.registry, .{ 1.5, 0, 0.5 });
    _ = try game.mobs.spawn(&game.registry, .{ 3.5, 0, 0.5 });
    game.setPeaceful(true);
    try testing.expectEqual(0, Mobs.count(&game.registry));

    // one left over (or spawned some other way) does no harm, and none spawn in the dark
    _ = try game.mobs.spawn(&game.registry, .{ 1.5, 0, 0.5 });
    for (0..1000) |_| try game.stepMobs(&world, 0, test_dt);
    try testing.expectEqual(max_health, game.health().points);
    try testing.expectEqual(1, Mobs.count(&game.registry));
}

test "armor goes on by shift-click, right click or the cursor, and softens hits from shades" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 0.5, 0, 0.5 });
    game.seat().inventory.slots[0] = .of(.iron_helmet, 1);
    game.seat().inventory.slots[1] = .of(.iron_chestplate, 1);
    game.seat().inventory.slots[Inventory.hotbar] = .of(.iron_leggings, 1);
    game.seat().inventory.slots[2] = .of(.coal, 5);

    // right click with armor in hand puts it on
    _ = try game.use(&world, null);
    try testing.expectEqual(ItemId.iron_helmet, game.seat().inventory.armor[0].item);
    try testing.expectEqual(Stack{}, game.seat().inventory.slots[0]);

    game.openScreen(.inventory);
    game.clickSlot(.{ .inventory = Inventory.hotbar }, .left, true);
    try testing.expectEqual(ItemId.iron_leggings, game.seat().inventory.armor[2].item);
    // the wrong piece doesn't go in; the right one does, from the cursor
    game.clickSlot(.{ .inventory = 2 }, .left, false);
    game.clickSlot(.{ .armor = 1 }, .left, false);
    try testing.expectEqual(Stack{}, game.seat().inventory.armor[1]);
    game.clickSlot(.{ .inventory = 2 }, .left, false);
    game.clickSlot(.{ .inventory = 1 }, .left, false);
    game.clickSlot(.{ .armor = 1 }, .left, false);
    try testing.expectEqual(ItemId.iron_chestplate, game.seat().inventory.armor[1].item);
    try testing.expectEqual(Stack{}, game.seat().cursor);
    try testing.expectEqual(13, game.seat().inventory.armorPoints());

    // 3 damage through 13 points: 3 * 12 / 25 = 1.44, so 1
    try game.closeScreen(.{ 0, 0, 1 });
    _ = try game.mobs.spawn(&game.registry, .{ 1.5, 0, 0.5 });
    try game.stepMobs(&world, 0, test_dt);
    try testing.expectEqual(max_health - 1, game.health().points);
    try testing.expectEqual(
        ItemId.iron_chestplate.maxDurability().? - 1,
        game.seat().inventory.armor[1].durability,
    );

    // shift-click takes it off again
    game.openScreen(.inventory);
    game.clickSlot(.{ .armor = 0 }, .left, true);
    try testing.expectEqual(Stack{}, game.seat().inventory.armor[0]);
    try testing.expectEqual(11, game.seat().inventory.armorPoints());
}

test "falls go straight through armor" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.seat().inventory.armor[1] = .of(.iron_chestplate, 1);
    game.body().* = .init(.{ 0.5, 10, 0.5 });
    for (0..120) |_| {
        game.body().step(&world, .{}, 0, 0, test_dt);
        _ = game.step(&world, test_dt);
    }
    try testing.expectEqual(max_health - 7, game.health().points);
}

test "the player's entity outlives shades coming and going, and clearing the rest" {
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.body().* = .init(.{ 7.5, 3, 0.5 });
    game.health().points = 9;
    // enough shades that the bodies' storage grows and moves
    for (0..40) |i| _ = try game.mobs.spawn(
        &game.registry,
        .{ @floatFromInt(i), 0, 30.5 },
    );
    _ = try Items.spawn(&game.registry, .of(.dirt, 1), .{ 1, 2, 3 }, .{ 0, 0, 0 }, 0);
    _ = try game.containers.getOrCreate(&game.registry, .{ 4, 5, 6 }, .chest);
    try testing.expectEqual(Pos{ 7.5, 3, 0.5 }, game.body().motion.position);

    game.clearEntities();
    try testing.expect(game.registry.valid(game.player));
    try testing.expectEqual(1, game.registry.alive());
    try testing.expectEqual(0, Mobs.count(&game.registry));
    try testing.expectEqual(0, Items.count(&game.registry));
    try testing.expectEqual(null, game.containers.get(.{ 4, 5, 6 }));
    try testing.expectEqual(Pos{ 7.5, 3, 0.5 }, game.body().motion.position);
    try testing.expectEqual(9, game.health().points);
}

test "shades and dropped items vanish when their time is up, the player doesn't" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const shade = try game.mobs.spawn(&game.registry, .{ 5.5, 0, 0.5 });
    const drop = try Items.spawn(&game.registry, .of(.dirt, 1), .{ 9, 0, 9 }, .{ 0, 0, 0 }, 0);
    game.registry.get(entities.Lifetime, shade).age = Mobs.lifetime - 0.001;
    _ = game.step(&world, test_dt);
    try testing.expect(!game.registry.valid(shade));
    try testing.expect(game.registry.valid(drop));
    game.registry.get(entities.Lifetime, drop).age = Items.lifetime - 0.001;
    _ = game.step(&world, test_dt);
    try testing.expect(!game.registry.valid(drop));
    try testing.expect(game.registry.valid(game.player));
    try testing.expectEqual(1, game.registry.alive());
}

/// One step of `in` with `commands`, looking at `yaw`, `pitch`.
fn tickWith(
    game: *Game,
    world: *TestWorld,
    move: Player.Input,
    yaw: f32,
    pitch: f32,
    commands: []const input.Command,
    daylight: f32,
) !TickEvents {
    var in: input.TickInput = .{ .move = move, .yaw = yaw, .pitch = pitch };
    for (commands) |command| try testing.expect(in.add(command));
    return game.tick(world, in, daylight, test_dt);
}

test "building checks the place, the reach and what's carried" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.setPeaceful(true);
    game.setMode(.survival);
    game.seat().inventory = .{};
    game.seat().inventory.slots[30] = .of(.planks, 2);
    game.seat().inventory.slots[31] = .of(.poppy, 1);
    game.seat().inventory.slots[32] = .of(.coal, 1);

    try testing.expectEqual(.ok, game.checkBuild(&world, .{ 2, 0, 0 }, .planks));
    try testing.expectEqual(.no_item, game.checkBuild(&world, .{ 2, 0, 0 }, .glass));
    try testing.expectEqual(.no_item, game.checkBuild(&world, .{ 2, 0, 0 }, .coal));
    try testing.expectEqual(.occupied, game.checkBuild(&world, .{ 2, -1, 0 }, .planks));
    try testing.expectEqual(.no_support, game.checkBuild(&world, .{ 2, 2, 0 }, .planks));
    try testing.expectEqual(.no_support, game.checkBuild(&world, .{ 2, 0, 0 }, .poppy));
    try testing.expectEqual(.too_far, game.checkBuild(&world, .{ 9, 0, 0 }, .planks));
    try testing.expectEqual(.in_player, game.checkBuild(&world, .{ 0, 0, 0 }, .planks));

    // through a step, looking elsewhere, from the backpack
    const events = try tickWith(&game, &world, .{}, 0, 60, &.{
        .{ .build = .{ .cell = .{ 2, 0, 0 }, .item = .planks } },
        .{ .build = .{ .cell = .{ 9, 0, 0 }, .item = .planks } },
    }, 1);
    try testing.expect(events.placed);
    try testing.expectEqual(.planks, world.getBlock(2, 0, 0).?);
    try testing.expectEqual(.air, world.getBlock(9, 0, 0).?);
    try testing.expectEqual(1, game.seat().inventory.slots[30].count);
}

test "taking from a chest: only what's asked for, what fits and what's in reach" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.setPeaceful(true);
    game.setMode(.survival);
    game.seat().inventory = .{};
    for ([_][3]i32{ .{ 3, 0, 0 }, .{ 9, 0, 0 } }) |cell| {
        try world.setBlock(cell[0], cell[1], cell[2], .chest);
        try game.containers.create(&game.registry, cell, .chest);
        const slots = Containers.slots(&game.registry, game.containers.get(cell).?);
        slots[4] = .of(.planks, 40);
        slots[9] = .of(.planks, 40);
        slots[10] = .of(.glass, 5);
    }
    const events = try tickWith(&game, &world, .{}, 0, 60, &.{
        .{ .take = .{ .cell = .{ 3, 0, 0 }, .item = .planks, .count = 50 } },
        // too far, and nothing there
        .{ .take = .{ .cell = .{ 9, 0, 0 }, .item = .planks, .count = 1 } },
        .{ .take = .{ .cell = .{ 2, 0, 0 }, .item = .planks, .count = 1 } },
    }, 1);
    try testing.expect(events.picked);
    try testing.expectEqual(50, game.seat().inventory.countOf(.planks));
    try testing.expectEqual(0, game.seat().inventory.countOf(.glass));
    const slots = Containers.slots(&game.registry, game.containers.get(.{ 3, 0, 0 }).?);
    try testing.expectEqual(Stack{}, slots[4]);
    try testing.expectEqual(30, slots[9].count);
    // no room but on the planks' own stack
    for (&game.seat().inventory.slots) |*slot| if (slot.count == 0) {
        slot.* = .of(.dirt, 1);
    };
    try testing.expectEqual(0, game.take(&world, .{ 3, 0, 0 }, .glass, 5));
    try testing.expectEqual(5, slots[10].count);
    try testing.expectEqual(14, game.take(&world, .{ 3, 0, 0 }, .planks, 30));
    try testing.expectEqual(16, slots[9].count);
}

test "tick: survival digs the block looked at while the button is held, by steps" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.setPeaceful(true);
    try world.setBlock(0, -1, 0, .dirt);
    const down = -90;
    const steps: usize = @intFromFloat(@ceil(breakTime(.dirt, null) / test_dt));

    // let go halfway: it starts over
    _ = try tickWith(&game, &world, .{}, 0, down, &.{.break_start}, 1);
    for (0..steps / 2) |_| _ = try tickWith(&game, &world, .{}, 0, down, &.{}, 1);
    _ = try tickWith(&game, &world, .{}, 0, down, &.{.break_stop}, 1);
    try testing.expectEqual(null, game.seat().mining);
    try testing.expectEqual(BlockId.dirt, world.getBlock(0, -1, 0).?);

    // held: broken on the step its time is up, not before
    var events = try tickWith(&game, &world, .{}, 0, down, &.{.break_start}, 1);
    for (1..steps - 1) |_| {
        try testing.expect(!events.dug);
        events = try tickWith(&game, &world, .{}, 0, down, &.{}, 1);
    }
    try testing.expect(!events.dug);
    events = try tickWith(&game, &world, .{}, 0, down, &.{}, 1);
    try testing.expect(events.dug);
    try testing.expectEqual(BlockId.air, world.getBlock(0, -1, 0).?);
}

test "tick: commands change the hotbar, the mode and peaceful, and open the inventory" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    _ = try tickWith(&game, &world, .{}, 0, 0, &.{
        .{ .select_slot = 4 },
        .{ .scroll = 1 },
        .{ .select_slot = 200 },
        .{ .set_mode = .creative },
        .toggle_fly,
        .{ .set_peaceful = true },
    }, 1);
    try testing.expectEqual(5, game.seat().inventory.selected);
    try testing.expectEqual(Mode.creative, game.seat().mode);
    try testing.expect(game.bodyConst().flying);
    try testing.expect(game.peaceful);
    // back to survival, which can't fly
    _ = try tickWith(&game, &world, .{}, 0, -90, &.{ .{ .set_mode = .survival }, .open_inventory }, 1);
    try testing.expect(!game.bodyConst().flying);
    try testing.expectEqual(Screen.inventory, game.seat().screen.?);
    // a screen open: presses do nothing to the world
    _ = try tickWith(&game, &world, .{}, 0, -90, &.{.break_start}, 1);
    try testing.expect(!game.seat().break_held);
    try testing.expectEqual(null, game.seat().mining);
}

test "tick: creative breaks on the press and places on the next" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.setPeaceful(true);
    game.setMode(.creative);
    // a block in front of the eye, one away
    try world.setBlock(0, 1, -2, .dirt);
    var events = try tickWith(&game, &world, .{}, 0, 0, &.{ .break_start, .break_stop }, 1);
    try testing.expect(events.dug);
    try testing.expectEqual(BlockId.air, world.getBlock(0, 1, -2).?);
    // the stone below, looked at from above: a block goes on top of it
    game.seat().inventory.selected = 0;
    game.seat().inventory.slots[0] = .of(.planks, 1);
    events = try tickWith(&game, &world, .{}, 0, -60, &.{.place}, 1);
    try testing.expect(events.placed);
}

test "tick: the same steps give the same game" {
    var worlds: [2]TestWorld = .{ .{}, .{} };
    defer for (&worlds) |*w| w.deinit();
    var games: [2]Game = undefined;
    for (&games, 0..) |*g, i| {
        g.* = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
        g.seedRandom(42);
        try worlds[i].setBlock(0, -1, -3, .leaves);
        try worlds[i].setBlock(0, -1, -4, .dirt);
    }
    defer for (&games) |*g| g.deinit();

    for (&games, &worlds) |*game, *world| {
        // at night, so shades come; walk, jump, dig and throw on fixed steps
        for (0..600) |i| {
            const move: Player.Input = .{
                .forward = if (i < 60) 1 else 0,
                .jump = i % 90 == 0,
                .sprint = i < 30,
            };
            var commands: [2]input.Command = undefined;
            var n: usize = 0;
            if (i == 100) {
                commands[n] = .break_start;
                n += 1;
            }
            if (i == 400) {
                commands[n] = .break_stop;
                n += 1;
                commands[n] = .throw;
                n += 1;
            }
            _ = try tickWith(game, world, move, @floatFromInt(i % 360), -45, commands[0..n], 0);
        }
    }
    try testing.expectEqual(games[0].bodyConst().motion.position, games[1].bodyConst().motion.position);
    try testing.expectEqual(games[0].healthConst().points, games[1].healthConst().points);
    try testing.expectEqual(games[0].hungerConst().*, games[1].hungerConst().*);
    try testing.expectEqual(games[0].seatConst().inventory, games[1].seatConst().inventory);
    try testing.expectEqual(games[0].randomState(), games[1].randomState());
    try testing.expectEqual(Mobs.count(&games[0].registry), Mobs.count(&games[1].registry));
    try testing.expectEqual(Items.count(&games[0].registry), Items.count(&games[1].registry));
    try testing.expectEqual(worlds[0].blocks.count(), worlds[1].blocks.count());
}

test "the random state comes back as saved" {
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.seedRandom(7);
    const saved = game.randomState();
    const first = game.rng.random().int(u64);
    const shade_first = game.mobs.rng.random().int(u64);
    game.setRandomState(saved);
    try testing.expectEqual(first, game.rng.random().int(u64));
    try testing.expectEqual(shade_first, game.mobs.rng.random().int(u64));
    // another world's seed is another state
    game.seedRandom(8);
    try testing.expect(!std.meta.eql(saved, game.randomState()));
}

fn clickCommand(slot: SlotRef, button: Inventory.Button, shift: bool) input.Command {
    return .{ .click_slot = .{ .slot = slot, .button = button, .shift = shift } };
}

test "tick: clicks in a screen and closing it are commands too" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.setPeaceful(true);
    game.seat().inventory.slots[0] = .of(.log, 3);
    game.seat().inventory.slots[1] = .of(.dirt, 5);

    // no screen open: a click does nothing
    _ = try tickWith(&game, &world, .{}, 0, 0, &.{clickCommand(.{ .inventory = 0 }, .left, false)}, 1);
    try testing.expectEqual(Stack{}, game.seat().cursor);

    // logs into the crafting grid, dirt shift-clicked into the backpack, in one step
    var events = try tickWith(&game, &world, .{}, 0, 0, &.{
        .open_inventory,
        clickCommand(.{ .inventory = 0 }, .left, false),
        clickCommand(.{ .craft = 3 }, .left, false),
        clickCommand(.{ .inventory = 1 }, .left, true),
    }, 1);
    try testing.expect(!events.closed_screen);
    try testing.expectEqual(Stack.of(.log, 3), game.seat().craft[3]);
    try testing.expectEqual(Stack{}, game.seat().inventory.slots[1]);
    try testing.expectEqual(Stack.of(.dirt, 5), game.seat().inventory.slots[Inventory.hotbar]);

    // closing gives the grid back to the inventory
    events = try tickWith(&game, &world, .{}, 0, 0, &.{.close_screen}, 1);
    try testing.expect(events.closed_screen);
    try testing.expectEqual(null, game.seat().screen);
    try testing.expectEqual(Stack{}, game.seat().craft[3]);
    try testing.expectEqual(Stack.of(.log, 3), game.seat().inventory.slots[0]);
    // and again does nothing
    events = try tickWith(&game, &world, .{}, 0, 0, &.{.close_screen}, 1);
    try testing.expect(!events.closed_screen);
}

test "tick: a teleport moves the player and keeps flying as it was" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    game.setPeaceful(true);
    game.setMode(.creative);
    game.body().setFlying(true);
    _ = try game.applyCommands(blk: {
        var in: input.TickInput = .{};
        _ = in.add(.{ .teleport = .{ 100.5, 50, -20.5 } });
        break :blk in;
    });
    try testing.expectEqual(Pos{ 100.5, 50, -20.5 }, game.bodyConst().motion.position);
    try testing.expect(game.bodyConst().flying);
    // nothing to interpolate from: the camera doesn't sweep there
    try testing.expectEqual(Pos{ 100.5, 50, -20.5 }, game.bodyConst().motion.interpolated(0));

    game.setMode(.survival);
    _ = try tickWith(&game, &world, .{}, 0, 0, &.{.{ .teleport = .{ 0.5, 0, 0.5 } }}, 1);
    try testing.expect(!game.bodyConst().flying);
    try testing.expectEqual(0.5, game.bodyConst().motion.position[0]);
}

test "commands alone, while paused: settings and the hotbar change, nothing moves" {
    var game = try Game.init(testing.allocator, .{ 0.5, 10, 0.5 });
    defer game.deinit();
    var in: input.TickInput = .{};
    for ([_]input.Command{
        .{ .set_peaceful = true },
        .{ .set_difficulty = .hard },
        .{ .set_mode = .creative },
        .{ .set_flying = true },
        .{ .set_slot = .{ .slot = 2, .item = .coal } },
        // dropped: there is no step to act on them
        .place,
        .throw,
    }) |command| try testing.expect(in.add(command));
    const presses = try game.applyCommands(in);
    try testing.expect(presses.use and presses.throw);
    try testing.expect(game.peaceful);
    try testing.expectEqual(Difficulty.hard, game.difficulty);
    try testing.expect(game.bodyConst().flying);
    try testing.expectEqual(Stack.of(.coal, 1), game.seat().inventory.slots[2]);
    try testing.expectEqual(Pos{ 0.5, 10, 0.5 }, game.bodyConst().motion.position);
    try testing.expectEqual(0, Items.count(&game.registry));
}

/// A `TestWorld` that differs outside `area`: a stone wall, and bright light.
const OtherOutside = struct {
    inner: *TestWorld,
    area: @import("../world.zig").Area,

    fn outside(self: OtherOutside, x: i32, y: i32, z: i32) bool {
        return !self.area.containsBlock(x, y, z);
    }

    pub fn getBlock(self: OtherOutside, x: i32, y: i32, z: i32) ?BlockId {
        if (self.outside(x, y, z) and y >= 0 and y < 4) return .stone;
        return self.inner.getBlock(x, y, z);
    }

    pub fn getLight(self: OtherOutside, x: i32, y: i32, z: i32) ?u8 {
        if (self.outside(x, y, z)) return 0xf0;
        return self.inner.getLight(x, y, z);
    }

    pub fn setBlock(self: OtherOutside, x: i32, y: i32, z: i32, id: BlockId) !void {
        try self.inner.setBlock(x, y, z, id);
    }

    pub fn generatedBlock(self: OtherOutside, x: i32, y: i32, z: i32) BlockId {
        return self.inner.generatedBlock(x, y, z);
    }
};

test "tick: through an area's view, what is beyond the area changes nothing" {
    const Area = @import("../world.zig").Area;
    // the player stays in the middle column; the area is the columns around it
    const area = Area.around(.{ 16, 0, 16 }, 1, -1, 1);
    var worlds: [2]TestWorld = .{ .{}, .{} };
    defer for (&worlds) |*w| w.deinit();
    var games: [2]Game = undefined;
    for (&games) |*g| {
        g.* = try Game.init(testing.allocator, .{ 16, 0, 16 });
        g.seedRandom(3);
    }
    defer for (&games) |*g| g.deinit();

    for (0..2) |n| {
        const plain: Area.View(*TestWorld) = .{ .inner = &worlds[n], .area = area };
        const other: Area.View(OtherOutside) = .{
            .inner = .{ .inner = &worlds[n], .area = area },
            .area = area,
        };
        for (0..1200) |i| {
            var in: input.TickInput = .{
                .move = .{ .forward = if ((i / 100) % 2 == 0) 1 else -1, .jump = i % 40 == 0 },
                .yaw = 90,
                .pitch = -40,
            };
            if (i == 300) _ = in.add(.break_start);
            if (i == 500) _ = in.add(.break_stop);
            // at night, so shades come and look for dark places
            _ = if (n == 0)
                try games[n].tick(plain, in, 0, test_dt)
            else
                try games[n].tick(other, in, 0, test_dt);
        }
    }
    try testing.expectEqual(games[0].bodyConst().motion.position, games[1].bodyConst().motion.position);
    try testing.expectEqual(games[0].digest(), games[1].digest());
    try testing.expectEqual(Mobs.count(&games[0].registry), Mobs.count(&games[1].registry));
    try testing.expectEqual(worlds[0].blocks.count(), worlds[1].blocks.count());
}
