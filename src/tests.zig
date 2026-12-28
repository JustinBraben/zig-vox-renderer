//! Root for `zig build test`. The `world` and `game` namespaces pull in all their
//! files' tests; `gfx`, `ui` and `sounds` need Vulkan, SDL or dvui for some of their
//! files, so only the parts without those are referenced.

test {
    _ = @import("Args.zig");
    _ = @import("camera.zig");
    _ = @import("controls.zig");
    _ = @import("ecs.zig");
    _ = @import("math.zig");
    _ = @import("Motion.zig");
    _ = @import("Player.zig");
    _ = @import("Settings.zig");
    _ = @import("sounds.zig").synth;
    _ = @import("time.zig");
    _ = @import("world.zig");
    _ = @import("game.zig");
    _ = @import("game/systems/draw.zig");
    _ = @import("game/systems/step.zig");
    _ = @import("file_system.zig");
    _ = @import("net/protocol.zig");
    _ = @import("net/Session.zig");
    _ = @import("gfx.zig").sprites;
    _ = @import("gfx.zig").markers;
    _ = @import("gfx/skin.zig");
    _ = @import("gfx/texture_pack.zig");
    _ = @import("net/figures.zig");
    _ = @import("net/steps.zig");
    _ = @import("net/history.zig");
    _ = @import("ui.zig").hud;
    _ = @import("ui.zig").inventory_screen;
    _ = @import("ui.zig").CommandLine;
    _ = @import("ui.zig").Banner;
    _ = @import("ui.zig").controls_help;
    _ = @import("ui.zig").menu;
    _ = @import("ui/controls_screen.zig");
    _ = @import("ui/graphics_screen.zig");
    _ = @import("ui/Font.zig");
    _ = @import("ui/widgets.zig");
    _ = @import("gfx/ui_batch.zig");
    _ = @import("gfx/AssetWatch.zig");
    _ = @import("ui/perf_history.zig");
    _ = @import("hot_reload/layout.zig");
}
