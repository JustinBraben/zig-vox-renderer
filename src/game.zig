//! Gameplay rules on top of the world: creative/survival, digging and placing,
//! the inventory, items and crafting, dropped items and the shades.

pub const Game = @import("game/Game.zig");
pub const Inventory = @import("game/Inventory.zig");
pub const Items = @import("game/Items.zig");
pub const Mobs = @import("game/Mobs.zig");
pub const Villagers = @import("game/Villagers.zig");
pub const jobs = @import("game/jobs.zig");
pub const Builder = @import("game/Builder.zig");
pub const Gatherer = @import("game/Gatherer.zig");
pub const Farmer = @import("game/Farmer.zig");
pub const Guard = @import("game/Guard.zig");
pub const Crops = @import("game/Crops.zig");
pub const Settlements = @import("game/Settlements.zig");
pub const entities = @import("game/entities.zig");
/// Functions that go over all the entities with some components.
pub const systems = struct {
    pub const draw = @import("game/systems/draw.zig");
    pub const step = @import("game/systems/step.zig");
};
pub const item = @import("game/item.zig");
pub const ItemId = item.ItemId;
pub const Stack = item.Stack;
pub const crafting = @import("game/crafting.zig");
pub const smelting = @import("game/smelting.zig");
pub const Containers = @import("game/Containers.zig");
pub const commands = @import("game/commands.zig");
pub const input = @import("game/input.zig");
pub const Orders = @import("game/Orders.zig");
pub const Blueprint = @import("game/Blueprint.zig");
pub const structures = @import("game/structures.zig");
pub const pathfind = @import("game/pathfind.zig");
pub const Route = @import("game/Route.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
