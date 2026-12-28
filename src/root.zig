//! zig-vox-renderer: a voxel game and renderer in Zig, on Vulkan 1.3, SDL3 and dvui.
//!
//! This file is only the front page of the API docs (`zig build docs`); the game starts
//! in `main.zig`, which runs `App`. Good places to start reading:
//!
//! - `App`: the whole game as one value, one frame at a time
//! - `world`: chunks, terrain generation, lighting, meshing and saving
//! - `game`: survival and creative rules, items, crafting and shades
//! - `camera`: the first-person and third-person cameras
//! - `gfx`: the Vulkan renderer
//! - `ui`: the HUD, the menus and the debug windows
//! - `sounds`: the sound effects, most of them synthesized
//! - `net`: LAN multiplayer
//! - `ecs`: the entity component system behind shades and dropped items

pub const App = @import("App.zig");

pub const world = @import("world.zig");
pub const game = @import("game.zig");
pub const camera = @import("camera.zig");
pub const gfx = @import("gfx.zig");
pub const ui = @import("ui.zig");
pub const sounds = @import("sounds.zig");
pub const net = @import("net.zig");
pub const ecs = @import("ecs.zig");
pub const benchmarks = @import("benchmarks.zig");

pub const Player = @import("Player.zig");
pub const Motion = @import("Motion.zig");
pub const controls = @import("controls.zig");
pub const Settings = @import("Settings.zig");
pub const Assets = @import("Assets.zig");
pub const file_system = @import("file_system.zig");
pub const math = @import("math.zig");
pub const time = @import("time.zig");
