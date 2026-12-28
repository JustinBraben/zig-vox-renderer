//! The Graphics screen of the menus: the settings a player would change (display mode, render scale,
//! VSync, field of view, render distance, distant terrain, loading speed, leaves, fog,
//! ambient occlusion, sky, ink outlines). It changes `Settings` as it goes, so the world shows each change at
//! once; the caller saves them (graphics.zon) when the screen is left. The other
//! rendering settings are developer tools, in the debug window.

const std = @import("std");

const Settings = @import("../Settings.zig");
const widgets = @import("widgets.zig");
const Ui = widgets.Ui;
const Column = widgets.Column;
const Table = widgets.Table;
const id = widgets.id;
const theme = widgets.theme;

/// the least the screen's content is wide, in UI units
const min_content_width = 460;
/// the least a slider's track is wide
const min_track_width = 200;
const column_gap = 20;
const row_height = 36;
const button_height = 40;

pub const Result = enum { none, back };

/// The settings with a slider: a row of the table each, with its name, value and track.
const Slider = enum {
    render_scale,
    fov,
    render_distance,
    lod_levels,

    fn name(self: Slider) []const u8 {
        return switch (self) {
            .render_scale => "Render scale",
            .fov => "Field of view",
            .render_distance => "Render distance",
            .lod_levels => "Distant terrain reach",
        };
    }

    /// The setting's value as the row shows it.
    fn value(self: Slider, buf: []u8, settings: *const Settings, window: [2]u32) []const u8 {
        const scale = settings.renderScale();
        return switch (self) {
            .render_scale => std.fmt.bufPrint(buf, "{d:.0}% ({d} x {d})", .{
                scale * 100,
                scaled(window[0], scale),
                scaled(window[1], scale),
            }),
            .fov => std.fmt.bufPrint(buf, "{d:.0}", .{settings.fov_deg}),
            .render_distance => std.fmt.bufPrint(buf, "{d} chunks", .{settings.render_distance}),
            .lod_levels => std.fmt.bufPrint(
                buf,
                "{d} ({d:.0} blocks)",
                .{ settings.lod_levels, settings.viewDistance() },
            ),
        } catch "";
    }
};

/// The settings with a checkbox.
const Check = enum {
    vsync,
    lod,
    load_auto,
    fast_leaves,
    fog,
    ao,
    sky,
    ink,

    fn label(self: Check) []const u8 {
        return switch (self) {
            .vsync => "VSync",
            .lod => "Distant terrain",
            .load_auto => "Load terrain as fast as this machine allows",
            .fast_leaves => "Fast leaves (solid, cheaper)",
            .fog => "Fog",
            .ao => "Ambient occlusion",
            .sky => "Sky gradient (sun, sunsets, stars)",
            .ink => "Ink outlines (cel-shaded texture packs)",
        };
    }

    fn value(self: Check, settings: *Settings) *bool {
        return switch (self) {
            .vsync => &settings.vsync,
            .lod => &settings.lod_enabled,
            .load_auto => &settings.load_auto,
            .fast_leaves => &settings.fast_leaves,
            .fog => &settings.fog_enabled,
            .ao => &settings.ao_enabled,
            .sky => &settings.skybox,
            .ink => &settings.ink_outlines,
        };
    }
};

const display_mode_name = "Display mode";

fn displayModeLabel(mode: Settings.DisplayMode) []const u8 {
    return switch (mode) {
        .fullscreen => "Fullscreen",
        .borderless => "Borderless",
        .windowed => "Windowed",
    };
}

/// How wide the display mode's row is, in pixels.
fn displayModeWidth(ui: *const Ui) f32 {
    var w = ui.textWidth(display_mode_name);
    for (std.enums.values(Settings.DisplayMode)) |mode| {
        w += ui.px(column_gap) + ui.toggleWidth(displayModeLabel(mode));
    }
    return w;
}

/// The display mode's name and a radio button for each.
fn displayModeRow(ui: *Ui, col: *Column, settings: *Settings) void {
    const row = col.take(ui.px(row_height));
    ui.label(row, theme.text, display_mode_name);
    var x = row.x + ui.textWidth(display_mode_name);
    for (std.enums.values(Settings.DisplayMode), 0..) |mode, i| {
        const label = displayModeLabel(mode);
        x += ui.px(column_gap);
        const w = ui.toggleWidth(label);
        const area: widgets.Rect = .{
            .x = x,
            .y = row.y,
            .w = w,
            .h = row.h,
        };
        const selected = settings.display_mode == mode;
        if (ui.radio(widgets.idIndex("display_mode", i), area, selected, label)) {
            settings.display_mode = mode;
        }
        x += w;
    }
}

/// The sliders' table: names, values and tracks. The values' column fits the largest of
/// each, so nothing moves while a slider is dragged.
fn sliderTable(ui: *const Ui, settings: *const Settings, window: [2]u32) Table(3) {
    var largest = settings.*;
    largest.render_scale = 1;
    largest.fov_deg = Settings.fov_range[1];
    largest.render_distance = Settings.render_distance_range[1];
    largest.lod_levels = Settings.lod_levels_range[1];
    largest.lod_enabled = true;

    var name_w: f32 = 0;
    var value_w: f32 = 0;
    for (std.enums.values(Slider)) |slider| {
        var buf: [64]u8 = undefined;
        name_w = @max(name_w, ui.textWidth(slider.name()));
        // the one shown too, for a font whose digits aren't all as wide
        value_w = @max(value_w, ui.textWidth(slider.value(&buf, &largest, window)));
        value_w = @max(value_w, ui.textWidth(slider.value(&buf, settings, window)));
    }
    return .{
        .columns = .{
            .{ .w = name_w },
            .{ .w = value_w, .alignment = .right },
            .{ .w = ui.px(min_track_width), .grows = true },
        },
        .gap = ui.px(column_gap),
    };
}

/// How wide the screen's content is, in pixels: enough for its longest line.
pub fn contentWidth(ui: *const Ui, settings: *const Settings, window: [2]u32) f32 {
    var w = @max(ui.px(min_content_width), sliderTable(ui, settings, window).minWidth());
    w = @max(w, displayModeWidth(ui));
    for (std.enums.values(Check)) |check| w = @max(w, ui.toggleWidth(check.label()));
    // the longest notes: past what fits, with and without distant terrain
    var over = settings.*;
    over.render_distance = Settings.render_distance_range[1];
    for ([_]bool{ false, true }) |lod| {
        var buf: [96]u8 = undefined;
        over.lod_enabled = lod;
        w = @max(w, ui.textWidth(distanceNote(&buf, &over, over.render_distance - 1)));
    }
    return @ceil(w);
}

/// Lays out (and draws, unless `ui.dry`) the screen down `col`, `contentWidth` wide.
/// `window` is the window's size in pixels, for the resolution the render scale gives;
/// `distance_limit` is the largest render distance that fits this machine.
pub fn draw(
    ui: *Ui,
    settings: *Settings,
    window: [2]u32,
    distance_limit: i32,
    col: *Column,
) Result {
    const gap = ui.px(6);
    ui.textCentered(col.take(ui.px(44)), 32, theme.text, "Graphics");
    col.skip(ui.px(12));

    displayModeRow(ui, col, settings);
    col.skip(gap);
    const table = sliderTable(ui, settings, window);
    {
        const row = sliderRow(ui, &table, col, .render_scale, settings, window);
        _ = ui.slider(
            id("render_scale"),
            row.cells[2],
            row.all,
            &settings.render_scale,
            Settings.min_render_scale,
            1,
            Settings.render_scale_step,
        );
    }
    col.skip(gap);
    checkbox(ui, col, .vsync, settings);
    col.skip(gap);
    {
        const row = sliderRow(ui, &table, col, .fov, settings, window);
        _ = ui.slider(
            id("fov"),
            row.cells[2],
            row.all,
            &settings.fov_deg,
            Settings.fov_range[0],
            Settings.fov_range[1],
            1,
        );
    }
    col.skip(gap);
    {
        const row = sliderRow(ui, &table, col, .render_distance, settings, window);
        _ = ui.sliderInt(
            id("render_distance"),
            row.cells[2],
            row.all,
            &settings.render_distance,
            Settings.render_distance_range[0],
            Settings.render_distance_range[1],
        );
    }
    // always takes its line, so the slider doesn't move while it's dragged
    var limit_buf: [96]u8 = undefined;
    const over = settings.render_distance > distance_limit;
    ui.label(
        col.take(ui.px(22)),
        if (over) theme.warning else theme.text_dim,
        distanceNote(&limit_buf, settings, distance_limit),
    );
    col.skip(gap);
    checkbox(ui, col, .lod, settings);
    if (settings.lod_enabled) {
        const row = sliderRow(ui, &table, col, .lod_levels, settings, window);
        _ = ui.sliderInt(
            id("lod_levels"),
            row.cells[2],
            row.all,
            &settings.lod_levels,
            Settings.lod_levels_range[0],
            Settings.lod_levels_range[1],
        );
    }
    checkbox(ui, col, .load_auto, settings);
    col.skip(gap);
    checkbox(ui, col, .fast_leaves, settings);
    checkbox(ui, col, .fog, settings);
    checkbox(ui, col, .ao, settings);
    checkbox(ui, col, .sky, settings);
    checkbox(ui, col, .ink, settings);

    col.skip(ui.px(16));
    const back = col.take(ui.px(button_height));
    if (ui.button(id("graphics_back"), back, "Back", .primary)) return .back;
    if (!ui.dry and ui.input.escape) return .back;
    return .none;
}

/// The table's next row, with `slider`'s name and value; its track goes in the last cell.
fn sliderRow(
    ui: *Ui,
    table: *const Table(3),
    col: *Column,
    slider: Slider,
    settings: *const Settings,
    window: [2]u32,
) Table(3).Row {
    var buf: [64]u8 = undefined;
    const row = table.row(col, ui.px(row_height));
    table.text(ui, row, 0, theme.text, slider.name());
    table.text(ui, row, 1, theme.text, slider.value(&buf, settings, window));
    return row;
}

/// What this machine makes of the render distance chosen.
fn distanceNote(buf: []u8, settings: *const Settings, limit: i32) []const u8 {
    if (limit >= Settings.render_distance_range[1]) return "This machine fits all of it";
    const note = if (settings.render_distance <= limit)
        std.fmt.bufPrint(buf, "This machine fits about {d}", .{limit})
    else if (settings.lod_enabled)
        std.fmt.bufPrint(buf, "This machine fits about {d}: distant terrain past that", .{limit})
    else
        std.fmt.bufPrint(buf, "This machine fits about {d}: nothing drawn past that", .{limit});
    return note catch "";
}

test "the render distance's note warns only past the limit" {
    const testing = std.testing;
    var buf: [96]u8 = undefined;
    var settings: Settings = .{ .render_distance = 12 };
    try testing.expectEqualStrings("This machine fits all of it", distanceNote(&buf, &settings, 40));
    try testing.expectEqualStrings("This machine fits about 16", distanceNote(&buf, &settings, 16));
    settings.render_distance = 20;
    try testing.expectEqualStrings(
        "This machine fits about 16: distant terrain past that",
        distanceNote(&buf, &settings, 16),
    );
}

test "names and values stay clear of their sliders, which don't move as values change" {
    const testing = std.testing;
    const Font = @import("Font.zig");
    var font_buf: [@import("font_format.zig").atlas_offset + 4]u8 = undefined;
    const font = try Font.parse(Font.testBytes(&font_buf, 5, 0));
    var batch: @import("../gfx/ui_batch.zig").Batch = .empty;
    var memory: widgets.Memory = .{};
    const input: widgets.Input = .{};
    const window = [2]u32{ 7680, 4320 };
    for ([_]f32{ 0.3, 1, 2.5 }) |scale| {
        const ui: Ui = .{
            .batch = &batch,
            .font = &font,
            .input = &input,
            .memory = &memory,
            .scale = scale,
            .time = 0,
        };
        const low: Settings = .{
            .render_scale = Settings.min_render_scale,
            .fov_deg = Settings.fov_range[0],
            .render_distance = Settings.render_distance_range[0],
            .lod_levels = Settings.lod_levels_range[0],
            .lod_enabled = false,
        };
        const high: Settings = .{
            .render_scale = 1,
            .fov_deg = Settings.fov_range[1],
            .render_distance = Settings.render_distance_range[1],
            .lod_levels = Settings.lod_levels_range[1],
        };
        const width = contentWidth(&ui, &high, window);
        try testing.expectEqual(width, contentWidth(&ui, &low, window));
        try testing.expect(displayModeWidth(&ui) <= width);
        var track_x: ?f32 = null;
        for ([_]Settings{ low, high }) |settings| {
            const table = sliderTable(&ui, &settings, window);
            var col: Column = .{ .x = 0, .y = 0, .w = width };
            const row = table.row(&col, ui.px(row_height));
            for (std.enums.values(Slider)) |slider| {
                var buf: [64]u8 = undefined;
                const value = slider.value(&buf, &settings, window);
                try testing.expect(value.len > 0);
                try testing.expect(ui.textWidth(slider.name()) <= row.cells[0].w);
                try testing.expect(ui.textWidth(value) <= row.cells[1].w);
            }
            const track = row.cells[2];
            try testing.expect(row.cells[1].x + row.cells[1].w < track.x);
            try testing.expectApproxEqAbs(width, track.x + track.w, 0.01);
            if (track_x) |x| try testing.expectEqual(x, track.x);
            track_x = track.x;
        }
    }
}

fn checkbox(ui: *Ui, col: *Column, comptime check: Check, settings: *Settings) void {
    const value = check.value(settings);
    const widget = id(@tagName(check));
    if (ui.checkbox(widget, col.take(ui.px(32)), value.*, check.label())) value.* = !value.*;
}

fn scaled(pixels: u32, scale: f32) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(pixels)) * scale))));
}
