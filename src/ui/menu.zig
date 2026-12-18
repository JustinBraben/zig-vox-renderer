//! The title screen (pick a saved world or make a new one) and the pause menu, drawn
//! with dvui over the world. The game doesn't run while either is open.

const std = @import("std");
const dvui = @import("dvui");

const WorldInfo = @import("../world.zig").Save.WorldInfo;

pub const Screen = enum { title, paused };

pub const State = struct {
    /// the open menu; null while playing
    screen: ?Screen = .title,
    /// the saved worlds, most recently played first (see `Save.listWorlds`)
    worlds: []const WorldInfo = &.{},
    /// the seed and mode for "Create world"
    new_seed: u64 = 0,
    new_creative: bool = false,
    /// whether the game is in peaceful (shown in the pause menu)
    peaceful: bool = false,

    pub fn exists(self: *const State, seed: u64) bool {
        for (self.worlds) |w| if (w.seed == seed) return true;
        return false;
    }
};

pub const Action = union(enum) {
    none,
    /// play the world of `seed`; `creative` is the mode of a new world, null for a saved one
    play: struct { seed: u64, creative: ?bool },
    /// close the pause menu and capture the mouse again
    back_to_game,
    /// close the pause menu but keep the mouse free, for the debug windows
    show_debug,
    /// turn peaceful (no shades) on or off
    toggle_peaceful,
    /// save and go back to the title screen
    to_title,
    quit,
};

/// A seed for a new world, from the clock.
pub fn randomSeed() u64 {
    return seedFrom(dvui.frameTimeNS());
}

/// A seed from a clock reading, below a billion so it's easy to read and type. The reading
/// is mixed first: the clock may only count milliseconds.
pub fn seedFrom(ns: i128) u64 {
    const bits: u64 = @truncate(@as(u128, @bitCast(ns)));
    return (bits *% 0x9e3779b97f4a7c15 >> 20) % 1_000_000_000;
}

pub fn draw(state: *State) Action {
    const screen = state.screen orelse return .none;
    var action: Action = .none;

    var panel = dvui.box(@src(), .{}, .{
        .gravity_x = 0.5,
        .gravity_y = 0.5,
        .min_size_content = .{ .w = 380 },
        .background = true,
        .style = .window,
        .border = .all(1),
        .corners = .all(8),
        .padding = .all(16),
    });
    defer panel.deinit();

    switch (screen) {
        .title => title(state, &action),
        .paused => paused(state, &action),
    }
    return action;
}

fn title(state: *State, action: *Action) void {
    dvui.labelNoFmt(
        @src(),
        "zig-vox",
        .{},
        .{
            .font = dvui.Font.theme(.title).larger(12),
            .gravity_x = 0.5,
            .margin = .{ .h = 12 },
        },
    );

    heading(@src(), "Your worlds");
    if (state.worlds.len == 0) {
        dvui.labelNoFmt(@src(), "No saved worlds yet.", .{}, .{});
    } else {
        var scroll = dvui.scrollArea(
            @src(),
            .{},
            .{ .expand = .horizontal, .max_size_content = .height(220) },
        );
        defer scroll.deinit();
        for (state.worlds, 0..) |w, i| {
            var buf: [64]u8 = undefined;
            const text = std.fmt.bufPrint(
                &buf,
                "Seed {d}  ({s})",
                .{ w.seed, if (w.creative) "creative" else "survival" },
            ) catch "?";
            if (dvui.button(@src(), text, .{}, .{ .id_extra = i, .expand = .horizontal })) {
                action.* = .{ .play = .{ .seed = w.seed, .creative = null } };
            }
        }
    }

    _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 10, .h = 6 } });
    heading(@src(), "New world");
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        dvui.labelNoFmt(@src(), "Seed", .{}, .{ .gravity_y = 0.5 });
        _ = dvui.textEntryNumber(
            @src(),
            u64,
            .{ .value = &state.new_seed, .min = 0 },
            .{ .expand = .horizontal },
        );
        if (dvui.button(@src(), "Random", .{}, .{})) state.new_seed = randomSeed();
    }
    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        dvui.labelNoFmt(@src(), "Mode", .{}, .{ .gravity_y = 0.5 });
        if (dvui.radio(@src(), !state.new_creative, "Survival", .{})) state.new_creative = false;
        if (dvui.radio(@src(), state.new_creative, "Creative", .{})) state.new_creative = true;
    }
    const exists = state.exists(state.new_seed);
    if (exists) dvui.labelNoFmt(
        @src(),
        "That seed is already a saved world; it will be opened.",
        .{},
        .{},
    );
    if (dvui.button(
        @src(),
        if (exists) "Open world" else "Create world",
        .{},
        .{ .expand = .horizontal, .style = .highlight },
    )) {
        action.* = .{ .play = .{
            .seed = state.new_seed,
            .creative = if (exists) null else state.new_creative,
        } };
    }

    _ = dvui.separator(@src(), .{ .expand = .horizontal, .margin = .{ .y = 10, .h = 6 } });
    if (dvui.button(@src(), "Quit", .{}, .{ .expand = .horizontal })) action.* = .quit;
}

fn paused(state: *const State, action: *Action) void {
    dvui.labelNoFmt(
        @src(),
        "Paused",
        .{},
        .{
            .font = dvui.Font.theme(.title).larger(6),
            .gravity_x = 0.5,
            .margin = .{ .h = 12 },
        },
    );
    if (dvui.button(
        @src(),
        "Back to game",
        .{},
        .{ .expand = .horizontal, .style = .highlight },
    )) action.* = .back_to_game;
    var peaceful = state.peaceful;
    if (dvui.checkbox(
        @src(),
        &peaceful,
        "Peaceful: no shades (P)",
        .{ .margin = .{ .y = 4, .h = 4 } },
    )) action.* = .toggle_peaceful;
    if (dvui.button(
        @src(),
        "Settings and debug windows",
        .{},
        .{ .expand = .horizontal },
    )) action.* = .show_debug;
    if (dvui.button(
        @src(),
        "Save and quit to title",
        .{},
        .{ .expand = .horizontal },
    )) action.* = .to_title;
    if (dvui.button(@src(), "Quit game", .{}, .{ .expand = .horizontal })) action.* = .quit;
}

fn heading(src: std.builtin.SourceLocation, text: []const u8) void {
    dvui.labelNoFmt(src, text, .{}, .{ .font = .theme(.heading), .margin = .{ .y = 4, .h = 4 } });
}
