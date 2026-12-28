//! Everything tweakable from the debug UI. Colors are sRGB.

const std = @import("std");
const cameras = @import("camera.zig");

const Settings = @This();

/// how the window sits on the screen; F11 switches between windowed and borderless
display_mode: DisplayMode = .borderless,
vsync: bool = true,
/// the world is drawn at this fraction of the window's resolution and upscaled; the HUD
/// and menus stay sharp. See `renderScale`.
render_scale: f32 = 1,
show_demo: bool = false,
/// the "Renderer" debug window: stats and settings; F3 or the pause menu opens it
show_debug: bool = false,
/// the "Performance" window with the frame time graphs
show_perf: bool = false,

// camera
fov_deg: f32 = 70,
/// fly mode speed, blocks per second
move_speed: f32 = 24,
mouse_sensitivity: f32 = 0.12,

// lighting
/// draw the sky gradient (sun, sunsets, stars) and fade fog into it; otherwise the
/// sky is flat `sky_color`
skybox: bool = true,
/// hours, 0..24; the sun is at `sun_azimuth`, `sun_elevation` at noon
time_of_day: f32 = 12,
/// advance `time_of_day`, one day every `day_minutes`
day_cycle: bool = false,
day_minutes: f32 = 10,
sun_azimuth: f32 = 35,
sun_elevation: f32 = 45,
sun_color: [3]f32 = .{ 1.0, 0.94, 0.82 },
sun_intensity: f32 = 1.1,
sky_color: [3]f32 = .{ 0.62, 0.76, 0.92 },
ground_color: [3]f32 = .{ 0.55, 0.50, 0.44 },
ambient_intensity: f32 = 0.9,
/// light given off by lamps
block_light_color: [3]f32 = .{ 1.0, 0.85, 0.62 },
block_light_intensity: f32 = 1.3,
ao_enabled: bool = true,
ao_strength: f32 = 1.0,
fog_enabled: bool = true,
/// derive fog start/end from the render distance
fog_auto: bool = true,
fog_start: f32 = 120,
fog_end: f32 = 250,

// world
render_distance: i32 = 8,
min_chunk_y: i32 = -2,
max_chunk_y: i32 = 7,
seed: u64 = 1337,
/// pick the loading budgets below from the hardware and what loading costs
/// (`LoadSpeed`), instead of using `gen_budget`, `mesh_budget` and `lod_budget`
load_auto: bool = true,
gen_budget: i32 = 16,
mesh_budget: i32 = 8,
frustum_culling: bool = true,
/// skip chunks hidden behind what the previous frame drew (needs GPU culling)
occlusion_culling: bool = true,
/// leaves drawn solid, without the faces between them (cheaper)
fast_leaves: bool = false,
/// draw the ink lines of a cel-shaded texture pack (`texture_pack.Style.ink_edges`)
ink_outlines: bool = true,

// blocks told to break (Shift + click in the third-person camera)
order_tint: [3]f32 = .{ 1.0, 0.95, 0.82 },
/// how much of the next one's own look the tint covers; the later ones get less
order_tint_strength: f32 = 0.6,

// distant terrain
lod_enabled: bool = true,
/// coarsest level; a level-k cell is 2^k blocks wide
lod_levels: i32 = 6,
/// root tiles in each direction around the camera
lod_root_radius: i32 = 3,
/// tiles split when closer than this many of their own widths
lod_split_dist: i32 = 3,
lod_budget: i32 = 8,

master_volume: f32 = 0.5,

/// show the player's controls on screen, outside blueprint mode
controls_help: bool = true,
/// show blueprint mode's
blueprint_help: bool = true,
/// how the world is seen (F5)
camera_view: cameras.View = .orbit,
/// where the inventory floats in the third-person camera: 0 at the left and the top of
/// the window, 1 at the right and the bottom
inventory_at: [2]f32 = .{ 0, 0 },

pub const DisplayMode = enum {
    /// the display to itself, at the desktop's resolution and refresh rate
    fullscreen,
    /// a window without a frame that fills the screen
    borderless,
    /// a window with a frame, of any size
    windowed,

    /// What F11 changes to: windowed, or borderless from there.
    pub fn toggled(self: DisplayMode) DisplayMode {
        return if (self == .windowed) .borderless else .windowed;
    }
};

/// Sun azimuth at `time_of_day`, in degrees: 15 per hour.
pub fn sunAzimuth(self: *const Settings) f32 {
    return self.sun_azimuth + (self.time_of_day - 12) * 15;
}

/// Sun elevation at `time_of_day`, in degrees: rising at 6, `sun_elevation` at noon,
/// setting at 18 and as far below the horizon at midnight.
pub fn sunElevation(self: *const Settings) f32 {
    return self.sun_elevation * @sin(std.math.pi * (self.time_of_day - 6) / 12);
}

/// 1 by day, 0 by night, ramping up through dawn and down through dusk.
pub fn daylight(self: *const Settings) f32 {
    return smoothstep(-6, 10, self.sunElevation());
}

/// Sunlight reaching the ground: none once the sun is below the horizon.
pub fn sunlight(self: *const Settings) f32 {
    return smoothstep(-2, 6, self.sunElevation());
}

/// What the Graphics screen of the menus changes, and what else about the screen is
/// remembered, saved in saves/graphics.zon: the fields of the same names, with their
/// defaults.
pub const Graphics = struct {
    display_mode: DisplayMode = defaults.display_mode,
    render_scale: f32 = defaults.render_scale,
    vsync: bool = defaults.vsync,
    fov_deg: f32 = defaults.fov_deg,
    render_distance: i32 = defaults.render_distance,
    lod_enabled: bool = defaults.lod_enabled,
    lod_levels: i32 = defaults.lod_levels,
    load_auto: bool = defaults.load_auto,
    fast_leaves: bool = defaults.fast_leaves,
    ink_outlines: bool = defaults.ink_outlines,
    fog_enabled: bool = defaults.fog_enabled,
    ao_enabled: bool = defaults.ao_enabled,
    skybox: bool = defaults.skybox,
    /// not on the Graphics screen: a key changes them (`controls.Action.blueprint_help`)
    controls_help: bool = defaults.controls_help,
    blueprint_help: bool = defaults.blueprint_help,
    /// likewise (`controls.Action.camera_view`)
    camera_view: cameras.View = defaults.camera_view,
    /// likewise (dragged there)
    inventory_at: [2]f32 = defaults.inventory_at,

    const defaults: Settings = .{};

    /// graphics.zon's text: missing fields keep their defaults and unknown ones are
    /// skipped, so files from other versions still load. Values out of range are only
    /// brought in by `applyGraphics`.
    pub fn parse(
        gpa: std.mem.Allocator,
        text: [:0]const u8,
    ) error{ OutOfMemory, ParseZon }!Graphics {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        var g: Graphics = .{};
        try std.zon.parse.updateFromSlice(Graphics, &g, .{
            .gpa = gpa,
            .arena = arena.allocator(),
            .source = text,
            .diagnostics = &diagnostics,
            .ignore_unknown_fields = true,
        });
        return g;
    }

    pub fn write(self: Graphics, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try std.zon.stringify.serialize(self, .{}, out);
        try out.writeByte('\n');
    }
};

pub const fov_range = [2]f32{ 50, 110 };
pub const render_distance_range = [2]i32{ 2, 32 };
pub const lod_levels_range = [2]i32{ 1, 8 };

/// The settings the Graphics screen changes.
pub fn graphics(self: *const Settings) Graphics {
    var g: Graphics = undefined;
    inline for (@typeInfo(Graphics).@"struct".field_names) |name| {
        @field(g, name) = @field(self, name);
    }
    return g;
}

/// Takes the Graphics screen's settings from `g`, each brought within its range.
pub fn applyGraphics(self: *Settings, g: Graphics) void {
    inline for (@typeInfo(Graphics).@"struct".field_names) |name| {
        @field(self, name) = @field(g, name);
    }
    self.render_scale = self.renderScale();
    self.fov_deg = std.math.clamp(self.fov_deg, fov_range[0], fov_range[1]);
    self.render_distance = std.math.clamp(
        self.render_distance,
        render_distance_range[0],
        render_distance_range[1],
    );
    for (&self.inventory_at) |*at| at.* = std.math.clamp(at.*, 0, 1);
    self.lod_levels = std.math.clamp(self.lod_levels, lod_levels_range[0], lod_levels_range[1]);
}

pub const min_render_scale = 0.5;
pub const render_scale_step = 0.05;

/// `render_scale` within 50–100%, in steps of 5%.
pub fn renderScale(self: *const Settings) f32 {
    const scale = std.math.clamp(self.render_scale, min_render_scale, 1);
    const steps = @round(scale / render_scale_step);
    return steps * render_scale_step;
}

/// guaranteed view distance in blocks: the voxel chunks, or the distant terrain when enabled
pub fn viewDistance(self: *const Settings) f32 {
    const chunks: f32 = @floatFromInt(self.render_distance * 32);
    if (!self.lod_enabled) return chunks;
    const lod: f32 = @floatFromInt(self.lod_root_radius * (@as(i32, 32) << @intCast(self.lod_levels)));
    return @max(chunks, lod);
}

/// fog (start, end) in blocks, or null when disabled
pub fn fogRange(self: *const Settings) ?[2]f32 {
    if (!self.fog_enabled) return null;
    if (self.fog_auto) {
        const end = self.viewDistance();
        return .{ end * 0.45, end - 8 };
    }
    return .{ self.fog_start, @max(self.fog_end, self.fog_start + 1) };
}

fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const t = std.math.clamp((x - edge0) / (edge1 - edge0), 0, 1);
    return t * t * (3 - 2 * t);
}

test "F11 goes to a window, and from there to borderless" {
    const testing = std.testing;
    try testing.expectEqual(DisplayMode.windowed, DisplayMode.borderless.toggled());
    try testing.expectEqual(DisplayMode.borderless, DisplayMode.windowed.toggled());
    try testing.expectEqual(DisplayMode.windowed, DisplayMode.fullscreen.toggled());
}

test "graphics.zon round trips, and partial or odd files still load" {
    const testing = std.testing;
    var settings: Settings = .{};
    settings.render_scale = 0.7;
    settings.display_mode = .fullscreen;
    settings.vsync = false;
    settings.render_distance = 12;
    settings.fog_enabled = false;
    settings.blueprint_help = false;
    settings.controls_help = false;
    settings.camera_view = .behind;
    settings.inventory_at = .{ 0.25, 0.5 };
    var buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try settings.graphics().write(&out);
    var text_buf: [1025]u8 = undefined;
    @memcpy(text_buf[0..out.end], out.buffered());
    text_buf[out.end] = 0;
    const text = text_buf[0..out.end :0];
    const read = try Graphics.parse(testing.allocator, text);
    try testing.expectEqual(settings.graphics(), read);

    // missing fields keep their defaults, unknown ones are skipped, and values out of
    // range are brought in
    const partial = try Graphics.parse(
        testing.allocator,
        ".{ .render_distance = 99, .render_scale = 0.12, .shiny = true }",
    );
    try testing.expectEqual(true, partial.vsync);
    try testing.expectEqual(true, partial.controls_help);
    // one from before the camera was remembered starts with the third-person one
    try testing.expectEqual(cameras.View.orbit, partial.camera_view);
    // and one from before there were display modes, with the borderless window
    try testing.expectEqual(DisplayMode.borderless, partial.display_mode);
    var applied: Settings = .{};
    applied.applyGraphics(partial);
    try testing.expectEqual(render_distance_range[1], applied.render_distance);
    try testing.expectEqual(@as(f32, min_render_scale), applied.render_scale);
    try testing.expectEqual(@as(f32, 70), applied.fov_deg);

    try testing.expectError(error.ParseZon, Graphics.parse(testing.allocator, "not zon"));
}
