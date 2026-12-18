//! On-screen UI: the in-game HUD, the inventory screen, the title and pause menus and the dvui debug panel. The dvui SDL/Vulkan backend
//! (ui/SdlVkBackend.zig) is its own build module, imported as `sdl_vk_backend`.

pub const hud = @import("ui/hud.zig");
pub const inventory_screen = @import("ui/inventory_screen.zig");
pub const menu = @import("ui/menu.zig");
pub const debug_ui = @import("ui/debug_ui.zig");
pub const perf = @import("ui/perf.zig");
