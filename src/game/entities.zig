//! The game's entities, all in one registry (ecs.zig) that `Game` owns:
//!
//! - shades: `Body` + `Shade` (Mobs.zig)
//! - dropped items: `Item` (Items.zig)
//!
//! The player isn't one of them, and neither are chests and furnaces, which are kept
//! by block position (Containers.zig).

const ecs = @import("../ecs.zig");
const Player = @import("../Player.zig");

pub const Entity = ecs.Entity;

/// A box that walks, jumps, swims and collides with blocks the way the player does.
pub const Body = Player;
pub const Shade = @import("Mobs.zig").Shade;
pub const Item = @import("Items.zig").Item;

pub const Registry = ecs.Registry(.{ Body, Shade, Item });
