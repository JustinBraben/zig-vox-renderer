//! The game's entities, all in one registry (ecs.zig) that `Game` owns:
//!
//! - shades: `Body` + `Shade` + `Health` (Mobs.zig)
//! - dropped items: `Item` (Items.zig)
//! - chests: `Chest`, and furnaces: `Furnace`, found by block position (Containers.zig)
//!
//! The player isn't one of them, though its health is a `Health` too (in `Game`).

const ecs = @import("../ecs.zig");
const Player = @import("../Player.zig");
const Containers = @import("Containers.zig");

pub const Entity = ecs.Entity;

/// A box that walks, jumps, swims and collides with blocks the way the player does.
pub const Body = Player;
pub const Shade = @import("Mobs.zig").Shade;
pub const Item = @import("Items.zig").Item;
pub const Chest = Containers.Chest;
pub const Furnace = Containers.Furnace;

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

pub const Registry = ecs.Registry(.{
    Body,
    Shade,
    Health,
    Item,
    Chest,
    Furnace,
});
