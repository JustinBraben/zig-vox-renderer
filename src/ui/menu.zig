//! The title screen (pick a saved world or make a new one), the Join screen (play in a
//! world someone hosts), the pause menu and the Controls screen (controls_screen.zig),
//! drawn over the world with the shader-drawn widgets of widgets.zig. The game doesn't
//! run while any is open.

const std = @import("std");

const WorldInfo = @import("../world.zig").Save.WorldInfo;
const widgets = @import("widgets.zig");
const Ui = widgets.Ui;
const Rect = widgets.Rect;
const Column = widgets.Column;
const id = widgets.id;
const theme = widgets.theme;
const Batch = @import("../gfx/ui_batch.zig").Batch;
const rgba = @import("../gfx/ui_batch.zig").rgba;
const controls_screen = @import("controls_screen.zig");
const graphics_screen = @import("graphics_screen.zig");
const Settings = @import("../Settings.zig");
const Bindings = @import("../controls.zig").Bindings;
const Difficulty = @import("../game.zig").Game.Difficulty;

pub const Screen = enum { title, join, paused, controls, graphics };

pub const State = struct {
    /// the open menu; null while playing
    screen: ?Screen = .title,
    /// the saved worlds, most recently played first (see `Save.listWorlds`)
    worlds: []const WorldInfo = &.{},
    /// the first world shown in the list
    scroll: usize = 0,
    /// the seed and mode for "Create world"
    new_seed: u64 = 0,
    new_creative: bool = false,
    /// whether the game is in peaceful (shown in the pause menu)
    peaceful: bool = false,
    /// the game's difficulty (shown in the pause menu)
    difficulty: Difficulty = .medium,
    /// the screen the Controls screen goes back to
    controls_from: Screen = .paused,
    /// the screen the Graphics screen goes back to
    graphics_from: Screen = .paused,
    controls: controls_screen.State = .{},
    /// the Join screen's fields
    name_buf: [16]u8 = preset(16, "player"),
    name_len: usize = "player".len,
    address_buf: [64]u8 = preset(64, "127.0.0.1"),
    address_len: usize = "127.0.0.1".len,
    /// the skins in assets/skins, by file name without `.png`; `skin` is the one worn,
    /// 0 for the built-in one and `i + 1` for `skins[i]`
    skins: []const []const u8 = &.{},
    skin: usize = 0,
    /// the texture packs in assets/textures/packs, by folder name; `pack` is the one worn
    packs: []const []const u8 = &.{},
    pack: usize = 0,
    /// a line for the player, such as why the last game ended; shown on the next screen
    notice_buf: [160]u8 = undefined,
    notice_len: usize = 0,

    pub fn name(self: *const State) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    pub fn address(self: *const State) []const u8 {
        return self.address_buf[0..self.address_len];
    }

    /// The name of the skin worn, or null for the built-in one.
    pub fn skinName(self: *const State) ?[]const u8 {
        return if (self.skin == 0 or self.skin > self.skins.len) null else self.skins[self.skin - 1];
    }

    /// The name of the texture pack worn, or null when there's none.
    pub fn packName(self: *const State) ?[]const u8 {
        return if (self.pack < self.packs.len) self.packs[self.pack] else null;
    }

    pub fn notice(self: *const State) []const u8 {
        return self.notice_buf[0..self.notice_len];
    }

    /// Shows `fmt` as the notice, cut short if it's long.
    pub fn setNotice(self: *State, comptime fmt: []const u8, args: anytype) void {
        var w: std.Io.Writer = .fixed(&self.notice_buf);
        w.print(fmt, args) catch {};
        self.notice_len = w.end;
    }

    pub fn exists(self: *const State, seed: u64) bool {
        for (self.worlds) |w| if (w.seed == seed) return true;
        return false;
    }
};

fn preset(comptime n: usize, comptime text: []const u8) [n]u8 {
    var buf: [n]u8 = @splat(0);
    @memcpy(buf[0..text.len], text);
    return buf;
}

/// What the game is doing on the network, for the menus.
pub const Net = union(enum) {
    /// playing alone
    offline,
    /// open to LAN
    hosting: struct { port: u16, players: usize },
    /// asking to join, then loading the world: `total` chunks once the host said
    joining: struct { received: u32, total: ?u32 },
    /// playing in someone else's world
    joined,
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
    /// go on to the next difficulty: easy, medium, hard, easy, ...
    cycle_difficulty,
    /// save and go back to the title screen
    to_title,
    /// the Controls screen changed the bindings: save them
    controls_changed,
    /// the Graphics screen was left: save the settings it changes
    graphics_closed,
    /// let others on the network join the world being played
    open_lan,
    /// join the game at `State.address` as `State.name`
    join,
    /// another skin was picked (`State.skin`)
    skin_changed,
    /// another texture pack was picked (`State.pack`)
    texture_pack_changed,
    /// stop joining
    cancel_join,
    /// leave someone else's game, for the title screen
    disconnect,
    quit,
};

/// A seed for a new world from a clock reading, below a billion so it's easy to read
/// and type. The reading is mixed first: the clock may only count milliseconds.
pub fn seedFrom(ns: i128) u64 {
    const bits: u64 = @truncate(@as(u128, @bitCast(ns)));
    return (bits *% 0x9e3779b97f4a7c15 >> 20) % 1_000_000_000;
}

/// the panel's content width, in UI units
const content_width = 400;
/// space around the panel's content
const padding = 28;
/// the least space between the panel and the window's edges
const margin = 12;
const button_height = 40;
const row_height = 36;
/// the most saved worlds listed at once; the wheel scrolls through the rest
const visible_worlds = 5;

/// The UI scale for a window `height` pixels tall: one unit is a pixel at 900.
pub fn scaleFor(height: f32) f32 {
    return std.math.clamp(height / 900, 0.6, 4);
}

/// The open menus' inputs: `bindings` is what the Controls screen shows and changes.
pub const Context = struct {
    bindings: *Bindings,
    /// what the Graphics screen shows and changes
    settings: *Settings,
    /// the window's size in pixels
    window: [2]u32 = .{ 0, 0 },
    /// the largest render distance that fits this machine (`ViewLimit.limit`)
    distance_limit: i32 = Settings.render_distance_range[1],
    /// seeds the Random button
    now_ns: i128,
    net: Net = .offline,
};

/// Draws the open menu, if any, over a `width` × `height` window, and returns what
/// was picked.
pub fn draw(ui: *Ui, state: *State, width: f32, height: f32, ctx: Context) Action {
    const screen = state.screen orelse return .none;

    // dim the world: lightly on the title screen (and its Controls), which shows it turning
    const over_title = screen == .title or
        (screen == .controls and state.controls_from == .title) or
        (screen == .graphics and state.graphics_from == .title);
    const dim: [2]u8 = if (over_title) .{ 40, 150 } else .{ 120, 170 };
    ui.batch.rect(.{ .x = 0, .y = 0, .w = width, .h = height }, .{
        .top = rgba(8, 10, 18, dim[0]),
        .bottom = rgba(8, 10, 18, dim[1]),
    });

    const layout = fit(ui, state, screen, width, height, ctx);
    var fitted = ui.*;
    fitted.scale = layout.scale;
    fitted.panel(layout.panel);

    const pad = fitted.px(padding);
    var action: Action = .none;
    _ = body(&fitted, state, screen, .{
        .x = layout.panel.x + pad,
        .y = layout.panel.y + pad,
        .w = layout.panel.w - 2 * pad,
    }, ctx, &action);
    fitted.finish();
    return action;
}

/// Where a screen's panel goes, and the UI scale it's drawn at.
const Layout = struct { scale: f32, panel: Rect };

/// Centers `screen`'s panel in the window, at a smaller scale than `ui`'s if it would
/// come closer than `margin` to the window's edges.
fn fit(ui: *const Ui, state: *State, screen: Screen, width: f32, height: f32, ctx: Context) Layout {
    // lay it out without drawing to find its size, at most twice
    var empty: Batch = .empty;
    var measure = ui.*;
    measure.batch = &empty;
    measure.dry = true;
    var size = panelSize(&measure, state, screen, ctx);
    const edge = 2 * measure.px(margin);
    // sizes grow with the scale, so this much smaller fits
    const shrink = @min(width / (size[0] + edge), height / (size[1] + edge));
    if (shrink < 1) {
        measure.scale *= @max(shrink, 0.05);
        size = panelSize(&measure, state, screen, ctx);
    }
    return .{
        .scale = measure.scale,
        .panel = .{
            .x = @round((width - size[0]) / 2),
            .y = @round((height - size[1]) / 2),
            .w = size[0],
            .h = size[1],
        },
    };
}

/// A screen's panel's width and height in pixels, at the scale of `ui`, which is dry.
fn panelSize(ui: *Ui, state: *State, screen: Screen, ctx: Context) [2]f32 {
    const content_w = switch (screen) {
        .controls => ui.px(controls_screen.content_width),
        .graphics => graphics_screen.contentWidth(ui, ctx.settings, ctx.window),
        else => ui.px(content_width),
    };
    var ignored: Action = .none;
    const content_h = body(ui, state, screen, .{ .x = 0, .y = 0, .w = content_w }, ctx, &ignored);
    const pad = 2 * ui.px(padding);
    return .{ content_w + pad, content_h + pad };
}

/// Lays out (and draws, unless `ui.dry`) a screen's content down `col`; returns its height.
fn body(ui: *Ui, state: *State, screen: Screen, col: Column, ctx: Context, action: *Action) f32 {
    var c = col;
    switch (screen) {
        .title => title(ui, state, &c, ctx.now_ns, action),
        .join => joinScreen(ui, state, &c, ctx.net, action),
        .paused => paused(ui, state, &c, ctx.bindings, ctx.net, action),
        .controls => switch (controls_screen.draw(ui, &state.controls, ctx.bindings, &c)) {
            .none => {},
            .changed => action.* = .controls_changed,
            .back => state.screen = state.controls_from,
        },
        .graphics => switch (graphics_screen.draw(ui, ctx.settings, ctx.window, ctx.distance_limit, &c)) {
            .none => {},
            .back => {
                state.screen = state.graphics_from;
                action.* = .graphics_closed;
            },
        },
    }
    return c.y - col.y;
}

fn title(ui: *Ui, state: *State, col: *Column, now_ns: i128, action: *Action) void {
    ui.textCentered(col.take(ui.px(52)), 44, theme.text, "zig-vox");
    col.skip(ui.px(14));
    noticeLine(ui, state, col);

    heading(ui, col, "YOUR WORLDS");
    worldList(ui, state, col, action);

    col.skip(ui.px(8));
    ui.separator(col.take(ui.px(16)));
    col.skip(ui.px(4));
    heading(ui, col, "NEW WORLD");
    {
        const row = col.take(ui.px(button_height));
        const label_w = ui.px(56);
        const random_w = ui.px(96);
        const gap = ui.px(8);
        ui.label(.{ .x = row.x, .y = row.y, .w = label_w, .h = row.h }, theme.text_dim, "Seed");
        _ = ui.numberField(id("seed"), .{
            .x = row.x + label_w,
            .y = row.y,
            .w = row.w - label_w - random_w - gap,
            .h = row.h,
        }, &state.new_seed);
        if (ui.button(id("random"), .{
            .x = row.x + row.w - random_w,
            .y = row.y,
            .w = random_w,
            .h = row.h,
        }, "Random", .normal)) state.new_seed = seedFrom(now_ns);
    }
    col.skip(ui.px(8));
    {
        const row = col.take(ui.px(28));
        const label_w = ui.px(56);
        const option_w = ui.px(128);
        ui.label(.{ .x = row.x, .y = row.y, .w = label_w, .h = row.h }, theme.text_dim, "Mode");
        const survival: Rect = .{ .x = row.x + label_w, .y = row.y, .w = option_w, .h = row.h };
        if (ui.radio(id("survival"), survival, !state.new_creative, "Survival")) state.new_creative = false;
        if (ui.radio(id("creative"), survival.offset(option_w, 0), state.new_creative, "Creative")) {
            state.new_creative = true;
        }
    }
    col.skip(ui.px(10));
    const exists = state.exists(state.new_seed);
    if (exists) {
        ui.label(
            col.take(ui.px(22)),
            theme.text_dim,
            "That seed is already a saved world; it will be opened.",
        );
        col.skip(ui.px(6));
    }
    if (ui.button(
        id("create"),
        col.take(ui.px(button_height)),
        if (exists) "Open world" else "Create world",
        .primary,
    )) {
        action.* = .{ .play = .{
            .seed = state.new_seed,
            .creative = if (exists) null else state.new_creative,
        } };
    }

    col.skip(ui.px(8));
    ui.separator(col.take(ui.px(16)));
    col.skip(ui.px(4));
    if (ui.button(id("open_join"), col.take(ui.px(button_height)), "Join a game", .normal)) {
        state.notice_len = 0;
        state.screen = .join;
    }
    col.skip(ui.px(10));
    if (ui.button(id("title_controls"), col.take(ui.px(button_height)), "Controls", .normal)) {
        openControls(ui, state, .title);
    }
    col.skip(ui.px(10));
    if (ui.button(id("title_graphics"), col.take(ui.px(button_height)), "Graphics", .normal)) {
        openGraphics(state, .title);
    }
    col.skip(ui.px(10));
    if (ui.button(id("quit"), col.take(ui.px(button_height)), "Quit", .normal)) action.* = .quit;
}

/// The saved worlds, a few rows at a time; the wheel over them scrolls.
fn worldList(ui: *Ui, state: *State, col: *Column, action: *Action) void {
    if (state.worlds.len == 0) {
        ui.label(col.take(ui.px(row_height)), theme.text_dim, "No saved worlds yet.");
        return;
    }
    const shown = @min(state.worlds.len, visible_worlds);
    const gap = ui.px(4);
    const n: f32 = @floatFromInt(shown);
    const area = col.take(n * ui.px(row_height) + (n - 1) * gap);
    const max_scroll = state.worlds.len - shown;
    if (ui.hovered(area) and ui.input.wheel != 0) {
        state.scroll = if (ui.input.wheel > 0) state.scroll -| 1 else state.scroll + 1;
    }
    state.scroll = @min(state.scroll, max_scroll);

    const scrollbar_w = if (max_scroll > 0) ui.px(10) else 0;
    for (0..shown) |i| {
        const index = state.scroll + i;
        const w = state.worlds[index];
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(
            &buf,
            "Seed {d}   ({s})",
            .{ w.seed, if (w.creative) "creative" else "survival" },
        ) catch "?";
        const row: Rect = .{
            .x = area.x,
            .y = area.y + @as(f32, @floatFromInt(i)) * (ui.px(row_height) + gap),
            .w = area.w - scrollbar_w,
            .h = ui.px(row_height),
        };
        if (ui.button(widgets.idIndex("world", index), row, text, .row)) {
            action.* = .{ .play = .{ .seed = w.seed, .creative = null } };
        }
    }

    if (max_scroll > 0) controls_screen.scrollbar(ui, area, state.scroll, max_scroll, shown, state.worlds.len);
}

/// The notice, if any, in a line of its own.
fn noticeLine(ui: *Ui, state: *const State, col: *Column) void {
    if (state.notice_len == 0) return;
    ui.label(col.take(ui.px(22)), theme.accent, state.notice());
    col.skip(ui.px(8));
}

/// Joining a game someone hosts: name and address, then how it's going.
fn joinScreen(ui: *Ui, state: *State, col: *Column, net: Net, action: *Action) void {
    ui.textCentered(col.take(ui.px(44)), 32, theme.text, "Join a game");
    col.skip(ui.px(14));
    noticeLine(ui, state, col);
    switch (net) {
        .joining => |j| {
            var buf: [96]u8 = undefined;
            const text = if (j.total) |total| std.fmt.bufPrint(
                &buf,
                "Loading the world: {d} / {d} chunks",
                .{ j.received, total },
            ) catch "Loading the world" else std.fmt.bufPrint(
                &buf,
                "Connecting to {s}...",
                .{state.address()},
            ) catch "Connecting...";
            ui.label(col.take(ui.px(row_height)), theme.text, text);
            col.skip(ui.px(10));
            if (ui.button(id("cancel_join"), col.take(ui.px(button_height)), "Cancel", .normal)) {
                action.* = .cancel_join;
            }
            return;
        },
        else => {},
    }
    const label_w = ui.px(80);
    {
        const row = col.take(ui.px(button_height));
        ui.label(.{ .x = row.x, .y = row.y, .w = label_w, .h = row.h }, theme.text_dim, "Name");
        _ = ui.textField(
            id("join_name"),
            .{ .x = row.x + label_w, .y = row.y, .w = row.w - label_w, .h = row.h },
            &state.name_buf,
            &state.name_len,
            "your name",
        );
    }
    col.skip(ui.px(8));
    skinRow(ui, state, col, label_w, action);
    col.skip(ui.px(8));
    {
        const row = col.take(ui.px(button_height));
        ui.label(.{ .x = row.x, .y = row.y, .w = label_w, .h = row.h }, theme.text_dim, "Address");
        _ = ui.textField(
            id("join_address"),
            .{ .x = row.x + label_w, .y = row.y, .w = row.w - label_w, .h = row.h },
            &state.address_buf,
            &state.address_len,
            "192.168.1.20",
        );
    }
    col.skip(ui.px(4));
    ui.label(
        col.take(ui.px(22)),
        theme.text_dim,
        "The host's IP address; add :port if it isn't 7777.",
    );
    col.skip(ui.px(10));
    if (ui.button(id("join"), col.take(ui.px(button_height)), "Join", .primary) or
        (!ui.dry and ui.input.enter and ui.memory.focus == 0))
    {
        action.* = .join;
    }
    col.skip(ui.px(10));
    if (ui.button(id("join_back"), col.take(ui.px(button_height)), "Back", .normal)) {
        state.notice_len = 0;
        state.screen = .title;
    }
}

fn openGraphics(state: *State, from: Screen) void {
    state.graphics_from = from;
    state.screen = .graphics;
}

fn openControls(ui: *Ui, state: *State, from: Screen) void {
    state.controls_from = from;
    state.screen = .controls;
    controls_screen.open(&state.controls, ui.memory);
}

fn paused(
    ui: *Ui,
    state: *State,
    col: *Column,
    bindings: *const Bindings,
    net: Net,
    action: *Action,
) void {
    ui.textCentered(col.take(ui.px(44)), 32, theme.text, "Paused");
    col.skip(ui.px(18));
    noticeLine(ui, state, col);
    const gap = ui.px(10);
    if (ui.button(id("back"), col.take(ui.px(button_height)), "Back to game", .primary)) {
        action.* = .back_to_game;
    }
    col.skip(gap);
    switch (net) {
        .offline => {
            if (ui.button(id("open_lan"), col.take(ui.px(button_height)), "Open to LAN", .normal)) {
                action.* = .open_lan;
            }
            col.skip(gap);
        },
        .hosting => |h| {
            var buf: [64]u8 = undefined;
            const text = std.fmt.bufPrint(
                &buf,
                "Open to LAN on port {d} - {d} {s}",
                .{ h.port, h.players, if (h.players == 1) "player" else "players" },
            ) catch "Open to LAN";
            ui.label(col.take(ui.px(row_height)), theme.text_dim, text);
            col.skip(gap);
        },
        .joining, .joined => {},
    }
    var key_buf: [16]u8 = undefined;
    var label_buf: [48]u8 = undefined;
    const peaceful_label = std.fmt.bufPrint(
        &label_buf,
        "Peaceful: no shades ({s})",
        .{bindings.get(.toggle_peaceful).name(&key_buf)},
    ) catch "Peaceful: no shades";
    if (ui.checkbox(
        id("peaceful"),
        col.take(ui.px(32)),
        state.peaceful,
        peaceful_label,
    )) action.* = .toggle_peaceful;
    col.skip(gap);
    var difficulty_buf: [32]u8 = undefined;
    const difficulty_label = std.fmt.bufPrint(
        &difficulty_buf,
        "Difficulty: {s}",
        .{state.difficulty.name()},
    ) catch "Difficulty";
    if (ui.button(id("difficulty"), col.take(ui.px(button_height)), difficulty_label, .normal)) {
        action.* = .cycle_difficulty;
    }
    col.skip(gap);
    skinRow(ui, state, col, ui.px(80), action);
    col.skip(gap);
    packRow(ui, state, col, ui.px(80), action);
    col.skip(gap);
    if (ui.button(id("controls"), col.take(ui.px(button_height)), "Controls", .normal)) {
        openControls(ui, state, .paused);
    }
    col.skip(gap);
    if (ui.button(id("graphics"), col.take(ui.px(button_height)), "Graphics", .normal)) {
        openGraphics(state, .paused);
    }
    col.skip(gap);
    if (ui.button(id("debug"), col.take(ui.px(button_height)), "Settings and debug windows", .normal)) {
        action.* = .show_debug;
    }
    col.skip(gap);
    if (net == .joined) {
        if (ui.button(id("disconnect"), col.take(ui.px(button_height)), "Disconnect", .normal)) {
            action.* = .disconnect;
        }
    } else if (ui.button(
        id("to_title"),
        col.take(ui.px(button_height)),
        "Save and quit to title",
        .normal,
    )) {
        action.* = .to_title;
    }
    col.skip(gap);
    if (ui.button(id("quit_game"), col.take(ui.px(button_height)), "Quit game", .normal)) action.* = .quit;
}

/// "Skin  < name >": steps through the skins in assets/skins and the built-in one.
fn skinRow(ui: *Ui, state: *State, col: *Column, label_w: f32, action: *Action) void {
    const name = state.skinName() orelse if (state.skins.len == 0)
        "Default (none in assets/skins)"
    else
        "Default";
    if (cycleRow(ui, col, "skin", label_w, "Skin", &state.skin, state.skins.len + 1, name)) {
        action.* = .skin_changed;
    }
}

/// "Textures  < name >": steps through the texture packs in assets/textures/packs.
fn packRow(ui: *Ui, state: *State, col: *Column, label_w: f32, action: *Action) void {
    var buf: [64]u8 = undefined;
    const name = if (state.packName()) |n| displayName(&buf, n) else "None found";
    if (cycleRow(ui, col, "pack", label_w, "Textures", &state.pack, state.packs.len, name)) {
        action.* = .texture_pack_changed;
    }
}

/// A folder name for show: "ukiyo_e" as "Ukiyo e".
fn displayName(buf: []u8, name: []const u8) []const u8 {
    const n = @min(buf.len, name.len);
    for (buf[0..n], name[0..n], 0..) |*out, c, i| {
        out.* = if (c == '_') ' ' else if (i == 0) std.ascii.toUpper(c) else c;
    }
    return buf[0..n];
}

/// "<label>  < shown >": arrows that step `index` through `count` choices, wrapping;
/// returns whether it changed. `key` names the arrows' widgets.
fn cycleRow(
    ui: *Ui,
    col: *Column,
    comptime key: []const u8,
    label_w: f32,
    label: []const u8,
    index: *usize,
    count: usize,
    shown: []const u8,
) bool {
    const row = col.take(ui.px(button_height));
    const arrow_w = ui.px(44);
    ui.label(.{
        .x = row.x,
        .y = row.y,
        .w = label_w,
        .h = row.h,
    }, theme.text_dim, label);
    const prev: Rect = .{
        .x = row.x + label_w,
        .y = row.y,
        .w = arrow_w,
        .h = row.h,
    };
    const next: Rect = .{
        .x = row.x + row.w - arrow_w,
        .y = row.y,
        .w = arrow_w,
        .h = row.h,
    };
    var changed = false;
    if (ui.button(id(key ++ "_prev"), prev, "<", .normal) and count > 1) {
        index.* = (index.* + count - 1) % count;
        changed = true;
    }
    if (ui.button(id(key ++ "_next"), next, ">", .normal) and count > 1) {
        index.* = (index.* + 1) % count;
        changed = true;
    }
    ui.textCentered(.{
        .x = prev.x + arrow_w,
        .y = row.y,
        .w = next.x - prev.x - arrow_w,
        .h = row.h,
    }, 18, theme.text, shown);
    return changed;
}

fn heading(ui: *Ui, col: *Column, text: []const u8) void {
    const r = col.take(ui.px(20));
    ui.text(r.x, r.y + r.h / 2, theme.heading_size, theme.text_dim, text);
    col.skip(ui.px(8));
}

test "seedFrom stays below a billion and mixes the clock" {
    try std.testing.expect(seedFrom(0) < 1_000_000_000);
    try std.testing.expect(seedFrom(1_000_000) != seedFrom(2_000_000));
    try std.testing.expect(seedFrom(std.math.maxInt(i128)) < 1_000_000_000);
}

test "the panel is laid out the same with and without drawing" {
    const Font = @import("Font.zig");
    const format = @import("font_format.zig");
    var font_buf: [format.atlas_offset + 4]u8 = undefined;
    const font = try Font.parse(Font.testBytes(&font_buf, 5, 0));
    var input: widgets.Input = .{};
    var memory: widgets.Memory = .{};
    var vertices: [4096]@import("../gfx/ui_batch.zig").Vertex = undefined;
    var batch: Batch = .{ .vertices = &vertices };
    var ui: Ui = .{
        .batch = &batch,
        .font = &font,
        .input = &input,
        .memory = &memory,
        .scale = 1,
        .time = 0,
    };
    const worlds = [_]WorldInfo{
        .{ .seed = 1, .creative = false, .played = .zero },
        .{ .seed = 2, .creative = true, .played = .zero },
    };
    var state: State = .{ .worlds = &worlds, .new_seed = 2 };
    var bindings: Bindings = .defaults;
    var settings: Settings = .{};
    const ctx: Context = .{ .bindings = &bindings, .settings = &settings, .now_ns = 0 };
    var ignored: Action = .none;
    state.setNotice("Disconnected: {s}", .{"the host stopped the game"});
    for (std.enums.values(Screen)) |screen| {
        state.screen = screen;
        var empty: Batch = .empty;
        var dry = ui;
        dry.batch = &empty;
        dry.dry = true;
        const a = body(&dry, &state, screen, .{ .x = 0, .y = 0, .w = 400 }, ctx, &ignored);
        const b = body(&ui, &state, screen, .{ .x = 50, .y = 70, .w = 400 }, ctx, &ignored);
        try std.testing.expectEqual(a, b);
        try std.testing.expect(a > 0);
    }
    try std.testing.expect(batch.len > 0);
    try std.testing.expectEqual(Action.none, ignored);
}

test "every screen's panel stays inside the window" {
    const Font = @import("Font.zig");
    const format = @import("font_format.zig");
    var font_buf: [format.atlas_offset + 4]u8 = undefined;
    const font = try Font.parse(Font.testBytes(&font_buf, 5, 0));
    var input: widgets.Input = .{};
    var memory: widgets.Memory = .{};
    var batch: Batch = .empty;
    const world: WorldInfo = .{ .seed = 1, .creative = false, .played = .zero };
    const worlds: [visible_worlds + 1]WorldInfo = @splat(world);
    var state: State = .{ .worlds = &worlds };
    var bindings: Bindings = .defaults;
    var settings: Settings = .{};
    const sizes = [_][2]u32{
        .{ 320, 240 },
        .{ 400, 1400 },
        .{ 1600, 300 },
        .{ 1280, 720 },
        .{ 2560, 1369 },
        .{ 7680, 4320 },
    };
    for (sizes) |size| {
        const width: f32 = @floatFromInt(size[0]);
        const height: f32 = @floatFromInt(size[1]);
        const ui: Ui = .{
            .batch = &batch,
            .font = &font,
            .input = &input,
            .memory = &memory,
            .scale = scaleFor(height),
            .time = 0,
        };
        const ctx: Context = .{
            .bindings = &bindings,
            .settings = &settings,
            .window = size,
            .now_ns = 0,
        };
        for (std.enums.values(Screen)) |screen| {
            const layout = fit(&ui, &state, screen, width, height, ctx);
            const panel = layout.panel;
            try std.testing.expect(layout.scale <= ui.scale);
            try std.testing.expect(panel.x >= 0 and panel.x + panel.w <= width);
            try std.testing.expect(panel.y >= 0 and panel.y + panel.h <= height);
        }
    }
}

test "clicking a saved world plays it" {
    const Font = @import("Font.zig");
    const format = @import("font_format.zig");
    var font_buf: [format.atlas_offset + 4]u8 = undefined;
    const font = try Font.parse(Font.testBytes(&font_buf, 5, 0));
    var input: widgets.Input = .{};
    var memory: widgets.Memory = .{};
    var batch: Batch = .empty;
    const worlds = [_]WorldInfo{.{ .seed = 77, .creative = false, .played = .zero }};
    var state: State = .{ .worlds = &worlds };
    var bindings: Bindings = .defaults;
    var settings: Settings = .{};
    const ctx: Context = .{ .bindings = &bindings, .settings = &settings, .now_ns = 0 };
    const width = 1600;
    const height = 900;

    // hover, press and release over the list's first row
    var frame: usize = 0;
    var action: Action = .none;
    while (frame < 3) : (frame += 1) {
        var ui: Ui = .{
            .batch = &batch,
            .font = &font,
            .input = &input,
            .memory = &memory,
            .scale = 1,
            .time = 0,
        };
        // the row's center: panel content starts at padding, the list after
        // the title (52 + 14) and the heading (20 + 8)
        var probe: Ui = ui;
        probe.dry = true;
        var empty: Batch = .empty;
        probe.batch = &empty;
        var ignored: Action = .none;
        const content_h = body(&probe, &state, .title, .{ .x = 0, .y = 0, .w = content_width }, ctx, &ignored);
        const panel_y = @round(@max(12, (height - (content_h + 2 * padding)) / 2));
        const panel_x = @round((width - (content_width + 2 * padding)) / 2.0);
        input.mouse = .{ panel_x + padding + 20, panel_y + padding + 52 + 14 + 20 + 8 + row_height / 2 };
        if (frame == 1) input.press();
        if (frame == 2) input.release();
        action = draw(&ui, &state, width, height, ctx);
        input.nextFrame();
    }
    try std.testing.expectEqual(@as(u64, 77), action.play.seed);
    try std.testing.expectEqual(@as(?bool, null), action.play.creative);
}

test "the Graphics screen goes back where it was opened from, and asks for a save" {
    const Font = @import("Font.zig");
    const format = @import("font_format.zig");
    var font_buf: [format.atlas_offset + 4]u8 = undefined;
    const font = try Font.parse(Font.testBytes(&font_buf, 5, 0));
    var input: widgets.Input = .{};
    var memory: widgets.Memory = .{};
    var batch: Batch = .empty;
    var state: State = .{};
    var bindings: Bindings = .defaults;
    var settings: Settings = .{};
    const ctx: Context = .{
        .bindings = &bindings,
        .settings = &settings,
        .window = .{ 3200, 1800 },
        .now_ns = 0,
    };
    var ui: Ui = .{
        .batch = &batch,
        .font = &font,
        .input = &input,
        .memory = &memory,
        .scale = 1,
        .time = 0,
    };
    for ([_]Screen{ .title, .paused }) |from| {
        openGraphics(&state, from);
        input.escape = true;
        var action: Action = .none;
        _ = body(&ui, &state, .graphics, .{ .x = 0, .y = 0, .w = 460 }, ctx, &action);
        input.nextFrame();
        try std.testing.expectEqual(Action.graphics_closed, action);
        try std.testing.expectEqual(@as(?Screen, from), state.screen);
    }
}
