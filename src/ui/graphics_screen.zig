//! The Graphics screen of the menus: the settings a player would change (render scale,
//! VSync, field of view, render distance, distant terrain, loading speed, leaves, fog,
//! ambient occlusion, sky, ink outlines). It changes `Settings` as it goes, so the world shows each change at
//! once; the caller saves them (graphics.zon) when the screen is left. The other
//! rendering settings are developer tools, in the debug window.

const std = @import("std");

const Settings = @import("../Settings.zig");
const widgets = @import("widgets.zig");
const Ui = widgets.Ui;
const Column = widgets.Column;
const id = widgets.id;
const theme = widgets.theme;

/// the screen's content width, in UI units
pub const content_width = 460;
const row_height = 36;
const button_height = 40;

pub const Result = enum { none, back };

/// Lays out (and draws, unless `ui.dry`) the screen down `col`. `window` is the window's
/// size in pixels, for the resolution the render scale gives; `distance_limit` is the
/// largest render distance that fits this machine.
pub fn draw(
    ui: *Ui,
    settings: *Settings,
    window: [2]u32,
    distance_limit: i32,
    col: *Column,
) Result {
    const row = ui.px(row_height);
    const gap = ui.px(6);
    ui.textCentered(col.take(ui.px(44)), 32, theme.text, "Graphics");
    col.skip(ui.px(12));

    var buf: [64]u8 = undefined;
    const scale = settings.renderScale();
    const label = std.fmt.bufPrint(&buf, "Render scale: {d:.0}% ({d} x {d})", .{
        scale * 100,
        scaled(window[0], scale),
        scaled(window[1], scale),
    }) catch "Render scale";
    _ = ui.slider(
        id("render_scale"),
        col.take(row),
        &settings.render_scale,
        Settings.min_render_scale,
        1,
        Settings.render_scale_step,
        label,
    );
    col.skip(gap);
    checkbox(ui, col, id("vsync"), &settings.vsync, "VSync");
    col.skip(gap);

    const fov = std.fmt.bufPrint(
        &buf,
        "Field of view: {d:.0}",
        .{settings.fov_deg},
    ) catch "Field of view";
    _ = ui.slider(
        id("fov"),
        col.take(row),
        &settings.fov_deg,
        Settings.fov_range[0],
        Settings.fov_range[1],
        1,
        fov,
    );
    col.skip(gap);
    const distance = std.fmt.bufPrint(
        &buf,
        "Render distance: {d} chunks",
        .{settings.render_distance},
    ) catch "Render distance";
    _ = ui.sliderInt(
        id("render_distance"),
        col.take(row),
        &settings.render_distance,
        Settings.render_distance_range[0],
        Settings.render_distance_range[1],
        distance,
    );
    // always takes its line, so the slider doesn't move while it's dragged
    var limit_buf: [96]u8 = undefined;
    const over = settings.render_distance > distance_limit;
    ui.label(
        col.take(ui.px(22)),
        if (over) theme.warning else theme.text_dim,
        distanceNote(&limit_buf, settings, distance_limit),
    );
    col.skip(gap);
    checkbox(ui, col, id("lod"), &settings.lod_enabled, "Distant terrain");
    if (settings.lod_enabled) {
        const reach = std.fmt.bufPrint(
            &buf,
            "Distant terrain reach: {d} ({d:.0} blocks)",
            .{ settings.lod_levels, settings.viewDistance() },
        ) catch "Distant terrain reach";
        _ = ui.sliderInt(
            id("lod_levels"),
            col.take(row),
            &settings.lod_levels,
            Settings.lod_levels_range[0],
            Settings.lod_levels_range[1],
            reach,
        );
    }
    checkbox(ui, col, id("load_auto"), &settings.load_auto, "Load terrain as fast as this machine allows");
    col.skip(gap);
    checkbox(ui, col, id("fast_leaves"), &settings.fast_leaves, "Fast leaves (solid, cheaper)");
    checkbox(ui, col, id("fog"), &settings.fog_enabled, "Fog");
    checkbox(ui, col, id("ao"), &settings.ao_enabled, "Ambient occlusion");
    checkbox(ui, col, id("sky"), &settings.skybox, "Sky gradient (sun, sunsets, stars)");
    checkbox(ui, col, id("ink"), &settings.ink_outlines, "Ink outlines (cel-shaded texture packs)");

    col.skip(ui.px(16));
    const back = col.take(ui.px(button_height));
    if (ui.button(id("graphics_back"), back, "Back", .primary)) return .back;
    if (!ui.dry and ui.input.escape) return .back;
    return .none;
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

fn checkbox(ui: *Ui, col: *Column, widget: u32, value: *bool, label: []const u8) void {
    if (ui.checkbox(widget, col.take(ui.px(32)), value.*, label)) value.* = !value.*;
}

fn scaled(pixels: u32, scale: f32) u32 {
    return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(pixels)) * scale))));
}
