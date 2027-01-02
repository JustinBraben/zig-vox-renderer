//! The game's entities, all in one registry (ecs.zig) that `Game` owns:
//!
//! - players: `Body` + `Health` + `Hunger` + `Seat` + `Orders`, the local one's handle
//!   kept by `Game` (Game.zig), and a `Route` while they go somewhere they were told
//!   to (Orders.zig)
//! - shades: `Body` + `Shade` + `Health` + `Lifetime`, and a `Route` while they go
//!   around something (Mobs.zig)
//! - villagers: what a player has, and a `Villager` (Villagers.zig)
//! - settlements: `Settlement`, the beds in them: `Bed`, and what is planted: `Crop`, all
//!   found by block position
//!   (Settlements.zig)
//! - dropped items: `Item` + `Lifetime` (Items.zig)
//! - chests: `Chest`, and furnaces: `Furnace`, found by block position (Containers.zig)
//! - planned blocks: `Planned` + `Clear`, `Place` or both, and a `Blocked` when that
//!   failed or a `Climbed` when the player climbed for it; and the scaffolds they
//!   climb: `Planned` + `Scaffold`. Found by position (Blueprint.zig). Whoever is
//!   climbing, a player or a builder, has a `Climb`
//! - in a joined game, the host's shades, villagers (`Body` + `Villager`) and dropped
//!   items, each with a `Mirrored`; and its settlements: `Settlement` + `Told`
//!
//! A view of `Body` alone walks the players, the villagers and the shades; a shade is
//! told apart by its `Shade`, and a villager from a player by its `Villager`.

const ecs = @import("../ecs.zig");
const Player = @import("../Player.zig");
const Containers = @import("Containers.zig");
const Blueprint = @import("Blueprint.zig");
const history = @import("../net/history.zig");

pub const Entity = ecs.Entity;

/// A box that walks, jumps, swims and collides with blocks the way the player does.
pub const Body = Player;
/// The way a `Body` is going.
pub const Route = @import("Route.zig");
/// What a player was told to do.
pub const Orders = @import("Orders.zig");
pub const Shade = @import("Mobs.zig").Shade;
pub const Villager = @import("Villagers.zig").Villager;
pub const Crop = @import("Crops.zig").Crop;
pub const Claimed = @import("jobs.zig").Claimed;
pub const Skipped = @import("jobs.zig").Skipped;
pub const Settlement = @import("Settlements.zig").Settlement;
pub const Told = @import("Settlements.zig").Told;
pub const Bed = @import("Settlements.zig").Bed;
pub const Item = @import("Items.zig").Item;
pub const Chest = Containers.Chest;
pub const Furnace = Containers.Furnace;
pub const Planned = Blueprint.Planned;
pub const Place = Blueprint.Place;
pub const Clear = Blueprint.Clear;
pub const Blocked = Blueprint.Blocked;
pub const Scaffold = Blueprint.Scaffold;
pub const Climbed = Blueprint.Climbed;
pub const Climb = Blueprint.Climb;
/// A player's mode, inventory and open screen (Game.zig).
pub const Seat = @import("Game.zig").Seat;

/// In a joined game, a shade, villager or dropped item the host has: where it was heard to be, to
/// put it where it was a moment ago each frame (net/Session.zig). Nothing else moves it.
pub const Mirrored = struct {
    /// its entity in the host's game
    id: Entity,
    /// the last look round (`protocol.Entities.seq`) it was in
    seq: u32,
    poses: Poses = .{},

    pub const Glimpse = struct {
        pos: [3]f64,
        yaw: f32,
    };

    pub const Poses = history.History(Glimpse, 8, lerp);

    fn lerp(a: Glimpse, b: Glimpse, t: f32) Glimpse {
        return .{
            .pos = history.lerpPos(a.pos, b.pos, t),
            .yaw = history.lerpYaw(a.yaw, b.yaw, t),
        };
    }
};

/// Health points out of `max`, and the red flash and stagger after being hurt.
pub const Health = struct {
    points: u8,
    max: u8,
    /// counts down after taking damage
    hurt_timer: f32 = 0,

    pub fn full(max: u8) Health {
        return .{ .points = max, .max = max };
    }

    /// Loses `amount` points, down to none, and starts the hurt timer at `seconds`.
    pub fn hurt(self: *Health, amount: u32, seconds: f32) void {
        self.points -|= @intCast(@min(amount, self.max));
        self.hurt_timer = seconds;
    }

    /// Gains `amount` points, up to `max`.
    pub fn heal(self: *Health, amount: u8) void {
        self.points = @min(self.max, self.points +| amount);
    }

    /// Counts the hurt timer down by `seconds`.
    pub fn tick(self: *Health, seconds: f32) void {
        self.hurt_timer = @max(self.hurt_timer - seconds, 0);
    }

    pub fn dead(self: Health) bool {
        return self.points == 0;
    }

    pub fn isFull(self: Health) bool {
        return self.points >= self.max;
    }

    pub fn hurting(self: Health) bool {
        return self.hurt_timer > 0;
    }
};

/// How full the player is, and the effort that empties it.
pub const Hunger = struct {
    points: u8,
    /// builds up with effort; every so much costs a point (Game.zig)
    exhaustion: f32 = 0,
    /// counts up to the next health point regained, or lost starving
    regen_timer: f32 = 0,
};

/// Seconds since an entity came, out of the most it lasts: `expire`
/// (systems/step.zig) takes it away once `age` goes past `max`.
pub const Lifetime = struct {
    age: f32 = 0,
    max: f32,

    pub fn expired(self: Lifetime) bool {
        return self.age > self.max;
    }
};

pub const Registry = ecs.Registry(.{
    Body,
    Route,
    Shade,
    Villager,
    Settlement,
    Told,
    Bed,
    Health,
    Hunger,
    Lifetime,
    Item,
    Chest,
    Furnace,
    Planned,
    Place,
    Clear,
    Blocked,
    Scaffold,
    Climbed,
    Climb,
    Crop,
    Claimed,
    Skipped,
    Seat,
    Orders,
    Mirrored,
});
