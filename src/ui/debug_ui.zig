//! The "Renderer" debug window: stats plus every tweakable setting.

const std = @import("std");
const dvui = @import("dvui");

const Settings = @import("../Settings.zig");
const ActionQueue = @import("../game.zig").input.ActionQueue;
const Command = @import("../game.zig").input.Command;
const Camera = @import("../camera.zig").Camera;
const World = @import("../world.zig").World;
const Lod = @import("../world.zig").Lod;
const LoadSpeed = @import("../world.zig").LoadSpeed;
const ViewLimit = @import("../world.zig").ViewLimit;
const CullPipeline = @import("../gfx.zig").CullPipeline;
const Chunk = @import("../world.zig").Chunk;
const Terrain = @import("../world.zig").Terrain;
const ItemId = @import("../game.zig").ItemId;
const raycast = @import("../world.zig").raycast;
const Game = @import("../game.zig").Game;
const Items = @import("../game.zig").Items;
const Mobs = @import("../game.zig").Mobs;
const time = @import("../time.zig");

pub const Stats = struct {
    frame_ms: f32,
    camera: *const Camera,
    /// name of the biome under the camera
    biome: [:0]const u8,
    world: World.Stats,
    lod: Lod.Stats,
    /// null without GPU culling
    cull: ?CullPipeline.Stats,
    arena_used: u32,
    arena_capacity: u32,
    /// how far chunks are drawn, and what fits
    view_limit: *const ViewLimit,
    /// block under the crosshair
    target: ?raycast.Hit,
    /// packed light of the block in front of the targeted face
    target_light: ?u8,
    /// the loading budgets picked for this machine, used when `Settings.load_auto`
    load_speed: *const LoadSpeed,
};

pub const Actions = struct {
    regenerate: bool = false,
    volume_changed: bool = false,
    /// go to the nearest biome `Terrain.biome_names[i]`
    go_to_biome: ?usize = null,
};

/// The biomes Travel offers, as dvui takes them.
const biome_entries = blk: {
    var names: [Terrain.biome_names.len][]const u8 = undefined;
    for (&names, Terrain.biome_names) |*n, name| n.* = name;
    break :blk names;
};
/// the biome picked for Travel; starts over after a hot reload
var travel_choice: usize = 0;

/// `queue` gets what the window changes in the game, for its next step
/// (game/input.zig); the settings change at once.
pub fn draw(
    settings: *Settings,
    game: *Game,
    queue: *ActionQueue,
    stats: Stats,
) Actions {
    var actions: Actions = .{};

    var float = dvui.floatingWindow(@src(), .{ .open_flag = &settings.show_debug }, .{
        .min_size_content = .{ .w = 300, .h = 400 },
        .rect = .{ .x = 10, .y = 10, .w = 320, .h = 640 },
    });
    defer float.deinit();
    float.dragAreaSet(dvui.windowHeader(.{ .title = "Renderer", .open_flag = &settings.show_debug }));

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();

    var box = dvui.box(@src(), .{}, .{ .expand = .horizontal, .padding = .all(6) });
    defer box.deinit();

    if (dvui.expander(@src(), "Stats", .{ .default_expanded = true }, .{ .expand = .horizontal })) {
        var section = dvui.box(@src(), .{}, .{ .expand = .horizontal, .margin = .{ .x = 12 } });
        defer section.deinit();
        const fps = if (stats.frame_ms > 0) 1000.0 / stats.frame_ms else 0;
        dvui.label(@src(), "{d:.2} ms ({d:.0} fps)", .{ stats.frame_ms, fps }, .{});
        const p = stats.camera.position;
        const cp = Chunk.Pos.fromWorld(p);
        dvui.label(@src(), "pos {d:.1} {d:.1} {d:.1}", .{ p[0], p[1], p[2] }, .{});
        dvui.label(@src(), "chunk {d} {d} {d}", .{ cp.x, cp.y, cp.z }, .{});
        dvui.label(@src(), "biome: {s}", .{stats.biome}, .{});
        {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer row.deinit();
            dvui.labelNoFmt(@src(), "Travel to", .{}, .{ .gravity_y = 0.5 });
            _ = dvui.dropdown(@src(), &biome_entries, .{ .choice = &travel_choice }, .{}, .{});
            if (game.seat().mode != .creative) {
                dvui.labelNoFmt(@src(), "(creative only)", .{}, .{ .gravity_y = 0.5 });
            } else if (dvui.button(@src(), "Go", .{}, .{})) {
                actions.go_to_biome = travel_choice;
            }
        }
        const w = stats.world;
        dvui.label(
            @src(),
            "chunks: {d} loaded, {d} meshed, {d} drawn",
            .{ w.loaded, w.meshed, w.drawn },
            .{},
        );
        dvui.label(
            @src(),
            "pending: {d}  (+{d} gen, +{d} mesh)",
            .{ w.pending, w.generated_this_frame, w.meshed_this_frame },
            .{},
        );
        dvui.label(
            @src(),
            "workers: {d}, jobs: {d} columns, {d} meshes",
            .{ w.workers, w.gen_jobs, w.mesh_jobs },
            .{},
        );
        if (stats.cull) |c| dvui.label(
            @src(),
            "gpu culling: {d} of {d} draws visible ({d} outside view, {d} occluded)",
            .{ c.visible, c.visible + c.outside + c.occluded, c.outside, c.occluded },
            .{},
        );
        dvui.label(
            @src(),
            "drawn vertices: {d:.2} M",
            .{@as(f64, @floatFromInt(w.drawn_vertices)) / 1e6},
            .{},
        );
        dvui.label(
            @src(),
            "main thread: update {d:.2} ms (gen {d:.2}, of it light {d:.2}, mesh {d:.2}), draw {d:.2} ms",
            .{ w.update_ms, w.gen_ms, w.light_ms, w.mesh_ms, w.draw_ms },
            .{},
        );
        dvui.label(
            @src(),
            "avg: gen {d:.0} us/chunk, mesh {d:.0} us/chunk",
            .{
                time.perItemUs(w.gen_total_ns, w.gen_total),
                time.perItemUs(w.mesh_total_ns, w.mesh_total),
            },
            .{},
        );
        const used_mib = @as(f64, @floatFromInt(stats.arena_used)) * 8 / (1 << 20);
        const cap_mib = @as(f64, @floatFromInt(stats.arena_capacity)) * 8 / (1 << 20);
        const l = stats.lod;
        dvui.label(
            @src(),
            "far tiles: {d} built, {d} leaves, {d} drawn, {d} pending",
            .{ l.tiles, l.leaves, l.drawn, l.pending },
            .{},
        );
        dvui.label(
            @src(),
            "far vertices: {d:.2} M, cpu: update {d:.2} ms, draw {d:.2} ms",
            .{ @as(f64, @floatFromInt(l.drawn_vertices)) / 1e6, l.update_ms, l.draw_ms },
            .{},
        );
        const full = w.arena_full or l.arena_full;
        dvui.label(
            @src(),
            "mesh arena: {d:.1} / {d:.0} MiB{s}",
            .{ used_mib, cap_mib, if (full) " (waiting for room)" else "" },
            .{},
        );
        dvui.label(
            @src(),
            "render distance: {d} drawn of {d}, about {d} fit",
            .{ stats.view_limit.drawn, stats.view_limit.wanted, stats.view_limit.limit() },
            .{},
        );
        dvui.label(
            @src(),
            "mesh memory: up to {d} MiB, {d} KiB per column",
            .{ stats.view_limit.machine.mesh_bytes >> 20, stats.view_limit.column_bytes >> 10 },
            .{},
        );
        dvui.label(
            @src(),
            "VSync, render scale, view distance and the like: Graphics in the menus",
            .{},
            .{},
        );
        _ = dvui.checkbox(@src(), &settings.show_perf, "Performance graph", .{});
        _ = dvui.checkbox(@src(), &settings.show_demo, "dvui demo window", .{});
    }

    if (dvui.expander(
        @src(),
        "Player",
        .{ .default_expanded = true },
        .{ .expand = .horizontal },
    )) {
        var section = dvui.box(@src(), .{}, .{ .expand = .horizontal, .margin = .{ .x = 12 } });
        defer section.deinit();
        dvui.labelNoFmt(@src(), "Click the world to play, Esc for the menu", .{}, .{});
        dvui.labelNoFmt(@src(), "Keys and buttons: Esc > Controls", .{}, .{});
        {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer row.deinit();
            dvui.labelNoFmt(@src(), "Mode", .{}, .{ .gravity_y = 0.5 });
            if (dvui.radio(
                @src(),
                game.seat().mode == .survival,
                "Survival",
                .{},
            )) push(queue, .{ .set_mode = .survival });
            if (dvui.radio(
                @src(),
                game.seat().mode == .creative,
                "Creative",
                .{},
            )) push(queue, .{ .set_mode = .creative });
        }
        {
            var peaceful = game.peaceful;
            if (dvui.checkbox(
                @src(),
                &peaceful,
                "Peaceful: no shades (P)",
                .{},
            )) push(queue, .{ .set_peaceful = peaceful });
        }
        {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer row.deinit();
            dvui.labelNoFmt(@src(), "Difficulty", .{}, .{ .gravity_y = 0.5 });
            const names = [_][]const u8{ "Easy", "Medium", "Hard" };
            var choice: usize = @backingInt(game.difficulty);
            if (dvui.dropdown(@src(), &names, .{ .choice = &choice }, .{}, .{})) {
                push(queue, .{ .set_difficulty = @fromBackingInt(@intCast(choice)) });
            }
        }
        if (game.seat().mode == .survival) dvui.label(
            @src(),
            "health {d} / {d}",
            .{ game.health().points, Game.max_health },
            .{},
        );
        if (game.seat().mode == .survival) dvui.label(
            @src(),
            "hunger {d} / {d}",
            .{ game.hunger().points, Game.max_hunger },
            .{},
        );
        // after peaceful, which may take shades and so move the player's body
        const player = game.body();
        const p = player.motion.position;
        const v = player.motion.velocity;
        dvui.label(@src(), "feet {d:.2} {d:.2} {d:.2}", .{ p[0], p[1], p[2] }, .{});
        dvui.label(
            @src(),
            "velocity {d:.2} {d:.2} {d:.2}{s}",
            .{ v[0], v[1], v[2], if (player.on_ground) " (on ground)" else "" },
            .{},
        );
        if (game.seat().inventory.held()) |held| {
            dvui.label(@src(), "holding: {s}", .{held.name()}, .{});
        } else {
            dvui.labelNoFmt(@src(), "holding: nothing", .{}, .{});
        }
        dvui.label(
            @src(),
            "dropped items: {d}, shades: {d}",
            .{ Items.count(&game.registry), Mobs.count(&game.registry) },
            .{},
        );
        if (stats.target) |t| {
            dvui.label(
                @src(),
                "target: {s} at {d} {d} {d}, face {d} {d} {d}",
                .{ @tagName(t.id), t.block[0], t.block[1], t.block[2], t.normal[0], t.normal[1], t.normal[2] },
                .{},
            );
        } else {
            dvui.labelNoFmt(@src(), "target: none", .{}, .{});
        }
        if (stats.target_light) |l| dvui.label(
            @src(),
            "light in front: sky {d}, block {d}",
            .{ l >> 4, l & 0xf },
            .{},
        );
        if (game.seat().mode == .creative) {
            var flying = game.body().flying;
            if (dvui.checkbox(@src(), &flying, "Fly (F)", .{})) push(queue, .{ .set_flying = flying });
            dvui.labelNoFmt(@src(), "Put in the selected slot:", .{}, .{});
            var grid = dvui.flexbox(@src(), .{}, .{ .expand = .horizontal });
            defer grid.deinit();
            for (ItemId.all, 0..) |id, i| {
                if (dvui.button(@src(), @tagName(id), .{}, .{ .id_extra = i, .margin = .all(1) })) {
                    push(queue, .{ .set_slot = .{ .slot = @intCast(game.seat().inventory.selected), .item = id } });
                }
            }
        }
    }

    if (dvui.expander(@src(), "Camera", .{}, .{ .expand = .horizontal })) {
        var section = dvui.box(@src(), .{}, .{ .expand = .horizontal, .margin = .{ .x = 12 } });
        defer section.deinit();
        _ = dvui.sliderEntry(
            @src(),
            "Fly speed: {d:0.0}",
            .{
                .value = &settings.move_speed,
                .min = 1,
                .max = 200,
                .interval = 1,
            },
            .{ .expand = .horizontal },
        );
        _ = dvui.sliderEntry(
            @src(),
            "Mouse: {d:0.02}",
            .{
                .value = &settings.mouse_sensitivity,
                .min = 0.01,
                .max = 0.5,
                .interval = 0.01,
            },
            .{ .expand = .horizontal },
        );
    }

    if (dvui.expander(
        @src(),
        "Lighting",
        .{ .default_expanded = true },
        .{ .expand = .horizontal },
    )) {
        var section = dvui.box(@src(), .{}, .{ .expand = .horizontal, .margin = .{ .x = 12 } });
        defer section.deinit();

        heading(@src(), "Time of day");
        _ = dvui.sliderEntry(
            @src(),
            "Hour: {d:0.1}",
            .{
                .value = &settings.time_of_day,
                .min = 0,
                .max = 24,
                .interval = 0.1,
            },
            .{ .expand = .horizontal },
        );
        _ = dvui.checkbox(@src(), &settings.day_cycle, "Day cycle", .{});
        _ = dvui.sliderEntry(
            @src(),
            "Day length (min): {d:0.0}",
            .{
                .value = &settings.day_minutes,
                .min = 1,
                .max = 60,
                .interval = 1,
            },
            .{ .expand = .horizontal },
        );

        heading(@src(), "Sun");
        _ = dvui.sliderEntry(
            @src(),
            "Azimuth at noon: {d:0.0}",
            .{
                .value = &settings.sun_azimuth,
                .min = 0,
                .max = 360,
                .interval = 1,
            },
            .{ .expand = .horizontal },
        );
        _ = dvui.sliderEntry(
            @src(),
            "Elevation at noon: {d:0.0}",
            .{
                .value = &settings.sun_elevation,
                .min = 10,
                .max = 90,
                .interval = 1,
            },
            .{ .expand = .horizontal },
        );
        _ = dvui.sliderEntry(
            @src(),
            "Intensity: {d:0.02}",
            .{
                .value = &settings.sun_intensity,
                .min = 0,
                .max = 3,
            },
            .{ .expand = .horizontal },
        );
        colorSliders(@src(), &settings.sun_color);

        heading(@src(), "Ambient");
        _ = dvui.sliderEntry(
            @src(),
            "Intensity: {d:0.02}",
            .{
                .value = &settings.ambient_intensity,
                .min = 0,
                .max = 2,
            },
            .{ .expand = .horizontal },
        );
        dvui.labelNoFmt(@src(), "Sky (also clear + fog color without the sky gradient)", .{}, .{});
        colorSliders(@src(), &settings.sky_color);
        dvui.labelNoFmt(@src(), "Ground", .{}, .{});
        colorSliders(@src(), &settings.ground_color);

        heading(@src(), "Block light (lamps)");
        _ = dvui.sliderEntry(
            @src(),
            "Intensity: {d:0.02}",
            .{
                .value = &settings.block_light_intensity,
                .min = 0,
                .max = 3,
            },
            .{ .expand = .horizontal },
        );
        colorSliders(@src(), &settings.block_light_color);

        heading(@src(), "Ambient occlusion");
        _ = dvui.sliderEntry(
            @src(),
            "Strength: {d:0.02}",
            .{
                .value = &settings.ao_strength,
                .min = 0,
                .max = 1,
            },
            .{ .expand = .horizontal },
        );

        heading(@src(), "Fog");
        _ = dvui.checkbox(@src(), &settings.fog_auto, "Follow view distance", .{});
        if (!settings.fog_auto) {
            _ = dvui.sliderEntry(
                @src(),
                "Start: {d:0.0}",
                .{
                    .value = &settings.fog_start,
                    .min = 0,
                    .max = 1024,
                    .interval = 1,
                },
                .{ .expand = .horizontal },
            );
            _ = dvui.sliderEntry(
                @src(),
                "End: {d:0.0}",
                .{
                    .value = &settings.fog_end,
                    .min = 0,
                    .max = 1024,
                    .interval = 1,
                },
                .{ .expand = .horizontal },
            );
        }
    }

    if (dvui.expander(
        @src(),
        "Blocks to break",
        .{ .default_expanded = false },
        .{ .expand = .horizontal },
    )) {
        _ = dvui.sliderEntry(
            @src(),
            "Tint strength: {d:0.02}",
            .{
                .value = &settings.order_tint_strength,
                .min = 0,
                .max = 1,
            },
            .{ .expand = .horizontal },
        );
        colorSliders(@src(), &settings.order_tint);
    }

    if (dvui.expander(@src(), "World", .{ .default_expanded = true }, .{ .expand = .horizontal })) {
        var section = dvui.box(@src(), .{}, .{ .expand = .horizontal, .margin = .{ .x = 12 } });
        defer section.deinit();
        intSlider(@src(), "Min chunk y: {d:0.0}", &settings.min_chunk_y, -4, settings.max_chunk_y);
        intSlider(@src(), "Max chunk y: {d:0.0}", &settings.max_chunk_y, settings.min_chunk_y, 8);
        _ = dvui.checkbox(@src(), &settings.load_auto, "Automatic loading speed", .{});
        if (settings.load_auto) {
            const speed = stats.load_speed;
            const budgets = speed.budgets();
            dvui.label(
                @src(),
                "{s} tier{s}: gen {d}, mesh {d}, tiles {d} / frame",
                .{
                    speed.tier.name(),
                    if (speed.burst) " (loading screen)" else "",
                    budgets.gen,
                    budgets.mesh,
                    budgets.lod,
                },
                .{},
            );
        } else {
            intSlider(@src(), "Gen / frame: {d:0.0}", &settings.gen_budget, 1, 128);
            intSlider(@src(), "Mesh / frame: {d:0.0}", &settings.mesh_budget, 1, 64);
        }
        _ = dvui.checkbox(@src(), &settings.frustum_culling, "Frustum culling", .{});
        if (stats.cull != null) {
            _ = dvui.checkbox(@src(), &settings.occlusion_culling, "Occlusion culling", .{});
        }

        heading(@src(), "Distant terrain");
        intSlider(@src(), "Root radius: {d:0.0}", &settings.lod_root_radius, 1, 8);
        intSlider(@src(), "Split distance: {d:0.0}", &settings.lod_split_dist, 1, 6);
        if (!settings.load_auto) {
            intSlider(@src(), "Tiles building at once: {d:0.0}", &settings.lod_budget, 1, 64);
        }
        dvui.label(@src(), "view distance: {d:.0} blocks", .{settings.viewDistance()}, .{});

        {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer row.deinit();
            dvui.labelNoFmt(@src(), "Seed", .{}, .{ .gravity_y = 0.5 });
            _ = dvui.textEntryNumber(
                @src(),
                u64,
                .{ .value = &settings.seed },
                .{ .expand = .horizontal },
            );
        }
        {
            var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
            defer row.deinit();
            if (dvui.button(@src(), "Regenerate", .{}, .{})) actions.regenerate = true;
            if (dvui.button(@src(), "Random seed", .{}, .{})) {
                settings.seed = @as(u64, @truncate(@as(u128, @bitCast(dvui.frameTimeNS())))) % 1_000_000_000;
                actions.regenerate = true;
            }
            if (dvui.button(@src(), "Reset settings", .{}, .{})) {
                const seed = settings.seed;
                settings.* = .{};
                settings.seed = seed;
            }
        }
    }

    if (dvui.expander(@src(), "Sound", .{ .default_expanded = true }, .{ .expand = .horizontal })) {
        var section = dvui.box(@src(), .{}, .{ .expand = .horizontal, .margin = .{ .x = 12 } });
        defer section.deinit();
        if (dvui.sliderEntry(
            @src(),
            "Master volume: {d:0.2}",
            .{
                .value = &settings.master_volume,
                .min = 0.0,
                .max = 1.0,
            },
            .{ .expand = .horizontal },
        )) {
            actions.volume_changed = true;
        }
    }

    dvui.Examples.show_demo_window = settings.show_demo;
    dvui.Examples.demo(.lite);
    settings.show_demo = dvui.Examples.show_demo_window;

    return actions;
}

fn push(queue: *ActionQueue, command: Command) void {
    if (!queue.push(command)) std.log.warn("too many presses waiting; {t} is dropped", .{command});
}

fn heading(src: std.builtin.SourceLocation, text: []const u8) void {
    dvui.labelNoFmt(src, text, .{}, .{ .font = .theme(.heading), .margin = .{ .y = 4 } });
}

fn intSlider(
    src: std.builtin.SourceLocation,
    comptime label_fmt: []const u8,
    value: *i32,
    min: i32,
    max: i32,
) void {
    var f: f32 = @floatFromInt(value.*);
    if (dvui.sliderEntry(
        src,
        label_fmt,
        .{
            .value = &f,
            .min = @floatFromInt(min),
            .max = @floatFromInt(max),
            .interval = 1,
        },
        .{ .expand = .horizontal },
    )) {
        value.* = std.math.clamp(@as(i32, @intFromFloat(@round(f))), min, max);
    }
}

fn colorSliders(src: std.builtin.SourceLocation, color: *[3]f32) void {
    var vbox = dvui.box(src, .{}, .{ .expand = .horizontal });
    defer vbox.deinit();
    _ = dvui.sliderEntry(
        @src(),
        "R: {d:0.2}",
        .{ .value = &color[0], .min = 0, .max = 1 },
        .{ .expand = .horizontal },
    );
    _ = dvui.sliderEntry(
        @src(),
        "G: {d:0.2}",
        .{ .value = &color[1], .min = 0, .max = 1 },
        .{ .expand = .horizontal },
    );
    _ = dvui.sliderEntry(
        @src(),
        "B: {d:0.2}",
        .{ .value = &color[2], .min = 0, .max = 1 },
        .{ .expand = .horizontal },
    );
}
