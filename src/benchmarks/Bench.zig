//! `--bench[=render_distance]`: loads the world around a fixed camera with vsync off,
//! then measures steady-state frames, prints the results and exits (printed rather
//! than logged so it also shows in release builds). `--bench=fly[,render_distance]`
//! then also flies fast for `fly_seconds`, weaving, and reports the frame-time spikes
//! that loading new terrain on the way causes.
//!
//! `--bench=limit` finds how far this machine can reasonably draw: it raises the render
//! distance step by step, turns the camera once around at each, and stops when the
//! distance doesn't fit in memory or frames miss the target (`--target-fps=`, or by the
//! machine's `LoadSpeed` tier).
//!
//! While loading it also times how long the player would wait: until the columns
//! around the camera are ready (what the loading screen waits for), and until the
//! distant terrain has nothing left to build.

const std = @import("std");
const World = @import("../world.zig").World;
const Lod = @import("../world.zig").Lod;
const CullPipeline = @import("../gfx.zig").CullPipeline;
const GpuTimer = @import("../gfx.zig").GpuTimer;
const LoadSpeed = @import("../world.zig").LoadSpeed;
const ViewLimit = @import("../world.zig").ViewLimit;
const MeshArena = @import("../gfx.zig").MeshArena;
const Settings = @import("../Settings.zig");
const debug_ui = @import("../ui.zig").debug_ui;

const Bench = @This();

const steady_frames = 600;
const fly_seconds = 10;
/// blocks per second
pub const fly_speed = 60;
/// frames over this are counted as stutters
const spike_ms = 20;
const max_samples = 8192;
/// the slowest frames printed with their breakdown
const worst_shown = 6;

/// `--bench=limit`: the first distance, and how much farther each next one is
const limit_first = 4;
const limit_step = 4;
/// frames to turn once around in, after some for the last loading to pass
const turn_frames = 720;
const settle_frames = 60;
/// frame rates the summary lists the farthest distance for
const listed_fps = [_]f32{ 60, 120, 250 };

/// The state of `--bench=limit`.
const Limit = struct {
    target_fps: f32 = 60,
    distance: i32 = limit_first,
    load_start_ns: ?i128 = null,
    load_ms: f64 = 0,
    /// since loading ended; the turn starts at `settle_frames`
    frames: u32 = 0,
    frame_ms: [turn_frames]f32 = undefined,
    gpu_ms: f64 = 0,
    gpu_frames: u32 = 0,
    /// the farthest distance measured, and those that held `target_fps` and `listed_fps`
    farthest: i32 = 0,
    held_target: ?i32 = null,
    held: [listed_fps.len]?i32 = @splat(null),

    const Stop = enum { memory, slow, farthest };

    fn printSummary(l: *const Limit, why: Stop) void {
        switch (why) {
            .memory => std.debug.print("bench: stopped: {d} doesn't fit in memory\n", .{l.distance}),
            .slow => std.debug.print("bench: stopped: too slow for {d:.0} FPS\n", .{l.target_fps}),
            .farthest => std.debug.print(
                "bench: stopped: {d} is the farthest the game offers\n",
                .{l.distance},
            ),
        }
        for (l.held, listed_fps) |held, fps| {
            if (held) |r| {
                std.debug.print("bench: {d:.0} FPS: {s}{d}\n", .{
                    fps,
                    if (r == l.farthest) "at least " else "",
                    r,
                });
            } else std.debug.print("bench: {d:.0} FPS: less than {d}\n", .{ fps, limit_first });
        }
        if (l.held_target) |r| {
            std.debug.print("bench: recommended render distance: {d}\n", .{r});
        } else std.debug.print(
            "bench: recommended render distance: less than {d}; try a lower render scale too\n",
            .{limit_first},
        );
    }
};

const Sample = struct {
    frame_ms: f32,
    world_ms: f32,
    gen_ms: f32,
    light_ms: f32,
    mesh_ms: f32,
    lod_ms: f32,
    draw_ms: f32,
    /// the GPU's frame, from `frames_in_flight` frames before
    gpu_ms: f32,
    gpu_world_ms: f32,
};

fly: bool = false,
limit: ?Limit = null,
/// when the flight started, once the steady frames are done
fly_start_ns: ?i128 = null,
samples: [max_samples]Sample = undefined,
sample_count: usize = 0,

load_start_ns: ?i128 = null,
load_ms: f64 = 0,
/// since `load_start_ns`, until the columns around the camera were first all ready
near_ms: ?f64 = null,
/// and until the distant terrain first had nothing left to build
lod_ms: ?f64 = null,
frames: u32 = 0,
frame_ms: f64 = 0,
update_ms: f64 = 0,
draw_ms: f64 = 0,
/// summed GPU section times, over the `gpu_frames` frames that had them
gpu_ms: [GpuTimer.section_count]f64 = @splat(0),
gpu_frames: u32 = 0,

/// A benchmark for a `--bench[=fly][,render_distance]` or `--bench=limit` argument, setting up the
/// settings it measures with; null for any other argument.
pub fn parseArg(arg: []const u8, settings: *Settings) !?Bench {
    if (!std.mem.startsWith(u8, arg, "--bench")) return null;
    var bench: Bench = .{};
    settings.vsync = false;
    const prefix = "--bench=";
    var rest: []const u8 = if (std.mem.startsWith(u8, arg, prefix)) arg[prefix.len..] else "";
    if (std.mem.eql(u8, rest, "limit")) {
        bench.limit = .{};
        settings.render_distance = limit_first;
        return bench;
    }
    // fly: the game's own render distance, unless given
    if (std.mem.startsWith(u8, rest, "fly")) {
        bench.fly = true;
        rest = std.mem.trimStart(u8, rest["fly".len..], ",");
    } else {
        settings.render_distance = 12;
    }
    if (rest.len > 0) settings.render_distance = try std.fmt.parseInt(i32, rest, 10);
    return bench;
}

/// The frame rate `--bench=limit` asks for: `--target-fps=`, or 120 on a fast machine
/// and 60 on others (a Mac is always in the low tier).
pub fn setTarget(self: *Bench, args: []const [:0]const u8, tier: LoadSpeed.Tier) !void {
    const l = &(self.limit orelse return);
    l.target_fps = if (tier == .high) 120 else 60;
    for (args) |arg| if (std.mem.startsWith(u8, arg, "--target-fps=")) {
        l.target_fps = try std.fmt.parseFloat(f32, arg["--target-fps=".len..]);
        if (!(l.target_fps > 0)) return error.BadArgument;
    };
}

/// Before a frame: the render distance being tried.
pub fn step(self: *const Bench, settings: *Settings) void {
    if (self.limit) |*l| settings.render_distance = l.distance;
}

/// While `--bench=limit` measures: where the camera looks, once around per distance.
pub fn turnYaw(self: *const Bench) ?f32 {
    const l = &(self.limit orelse return null);
    if (l.frames == 0) return null;
    return @as(f32, @floatFromInt(l.frames -| settle_frames)) * 360 / turn_frames;
}

pub fn isLoading(stats: *const World.Stats, lod: *const Lod.Stats) bool {
    return stats.pending > 0 or stats.gen_jobs > 0 or stats.mesh_jobs > 0 or
        stats.generated_this_frame > 0 or stats.meshed_this_frame > 0 or
        lod.pending > 0 or lod.built_this_frame > 0;
}

/// A frame of `--bench=limit`; returns true once it's over.
fn limitFrame(
    self: *Bench,
    stats: *const World.Stats,
    lod: *const Lod.Stats,
    gpu: ?GpuTimer.Times,
    view: *const ViewLimit,
    dt_ms: f32,
    now_ns: i128,
) bool {
    const l = &self.limit.?;
    const start = l.load_start_ns orelse {
        l.load_start_ns = now_ns;
        if (l.distance == limit_first) std.debug.print(
            "bench: finding the render distance that holds {d:.0} FPS, 19 frames of 20, looking all around; about {d} should fit in memory\n",
            .{ l.target_fps, view.fits },
        );
        return false;
    };
    if (l.frames == 0) {
        if (isLoading(stats, lod)) return false;
        // no farther than what was measured already
        if (view.reduced() and view.drawn <= l.farthest) {
            l.printSummary(.memory);
            return true;
        }
        l.load_ms = @as(f64, @floatFromInt(now_ns - start)) / std.time.ns_per_ms;
        l.frames = 1;
        return false;
    }
    if (l.frames >= settle_frames) {
        l.frame_ms[l.frames - settle_frames] = dt_ms;
        if (gpu) |times| {
            for (times) |t| l.gpu_ms += t;
            l.gpu_frames += 1;
        }
    }
    l.frames += 1;
    if (l.frames < settle_frames + turn_frames) return false;

    std.mem.sort(f32, &l.frame_ms, {}, std.sort.asc(f32));
    var total: f64 = 0;
    for (l.frame_ms) |ms| total += ms;
    const slow_ms = l.frame_ms[turn_frames * 95 / 100];
    std.debug.print(
        "bench: distance {d}: loaded in {d:.0} ms more, {d:.0} MiB of chunk meshes, {d} chunks; frame {d:.2} ms on average, {d:.2} ms or less for 95%, gpu {d:.2} ms\n",
        .{
            view.drawn,
            l.load_ms,
            @as(f64, @floatFromInt(stats.range_vertices)) * @sizeOf(MeshArena.Vertex) / (1 << 20),
            stats.loaded,
            total / turn_frames,
            slow_ms,
            if (l.gpu_frames > 0) l.gpu_ms / @as(f64, @floatFromInt(l.gpu_frames)) else 0,
        },
    );
    l.farthest = view.drawn;
    const held_target = slow_ms <= 1000 / l.target_fps;
    if (held_target) l.held_target = view.drawn;
    for (&l.held, listed_fps) |*held, fps| if (slow_ms <= 1000 / fps) {
        held.* = view.drawn;
    };

    const last = l.distance >= Settings.render_distance_range[1];
    if (held_target and !view.reduced() and !last) {
        l.distance = @min(l.distance + limit_step, Settings.render_distance_range[1]);
        l.load_start_ns = null;
        l.frames = 0;
        l.gpu_ms = 0;
        l.gpu_frames = 0;
        return false;
    }
    l.printSummary(if (!held_target) .slow else if (view.reduced()) .memory else .farthest);
    return true;
}

pub fn flying(self: *const Bench) bool {
    return self.fly_start_ns != null;
}

/// Where the flight looks: weaves left and right of the start direction, 60° either way every 5 s.
pub fn flyYaw(self: *const Bench, now_ns: i128) f32 {
    const start = self.fly_start_ns orelse return 0;
    const t: f32 = @floatCast(@as(f64, @floatFromInt(now_ns - start)) / std.time.ns_per_s);
    return weaveYaw(t);
}

/// `flyYaw`, `t` seconds into the flight.
pub fn weaveYaw(t: f32) f32 {
    return 60 * @sin(t * 2 * std.math.pi / 5);
}

/// Records a frame of the flight; returns true once it's over.
fn flyFrame(
    self: *Bench,
    stats: *const World.Stats,
    lod: *const Lod.Stats,
    gpu: ?GpuTimer.Times,
    dt_ms: f32,
    now_ns: i128,
) bool {
    const start = self.fly_start_ns.?;
    if (self.sample_count < max_samples) {
        var gpu_ms: f32 = 0;
        if (gpu) |times| for (times) |t| {
            gpu_ms += t;
        };
        self.samples[self.sample_count] = .{
            .frame_ms = dt_ms,
            .world_ms = stats.update_ms,
            .gen_ms = stats.gen_ms,
            .light_ms = stats.light_ms,
            .mesh_ms = stats.mesh_ms,
            .lod_ms = lod.update_ms,
            .draw_ms = stats.draw_ms + lod.draw_ms,
            .gpu_ms = gpu_ms,
            .gpu_world_ms = if (gpu) |times| times[@backingInt(GpuTimer.Section.world)] else 0,
        };
        self.sample_count += 1;
    }
    if (now_ns - start < fly_seconds * std.time.ns_per_s) return false;
    self.printFlight();
    return true;
}

fn printFlight(self: *Bench) void {
    const samples = self.samples[0..self.sample_count];
    if (samples.len == 0) return;
    var total: f64 = 0;
    var spikes: u32 = 0;
    for (samples) |sample| {
        total += sample.frame_ms;
        if (sample.frame_ms > spike_ms) spikes += 1;
    }
    std.mem.sort(Sample, samples, {}, struct {
        fn slower(_: void, a: Sample, b: Sample) bool {
            return a.frame_ms > b.frame_ms;
        }
    }.slower);
    const n: f64 = @floatFromInt(samples.len);
    std.debug.print(
        "bench: fly {d} s at {d} blocks/s: {d} frames, average {d:.2} ms, 99th percentile {d:.2} ms, worst {d:.2} ms, {d} over {d} ms\n",
        .{
            fly_seconds,
            fly_speed,
            samples.len,
            total / n,
            samples[samples.len / 100].frame_ms,
            samples[0].frame_ms,
            spikes,
            spike_ms,
        },
    );
    for (samples[0..@min(worst_shown, samples.len)]) |sample| std.debug.print(
        "bench:   {d:.2} ms: world {d:.2} (gen {d:.2}, of it light {d:.2}, mesh {d:.2}), lod {d:.2}, draw record {d:.2}, gpu {d:.2} (world {d:.2})\n",
        .{
            sample.frame_ms,
            sample.world_ms,
            sample.gen_ms,
            sample.light_ms,
            sample.mesh_ms,
            sample.lod_ms,
            sample.draw_ms,
            sample.gpu_ms,
            sample.gpu_world_ms,
        },
    );
}

/// Returns true once the benchmark is done. `near` is how much of the terrain around
/// the camera is ready (`World.nearProgress`).
pub fn frame(
    self: *Bench,
    stats: *const World.Stats,
    lod: *const Lod.Stats,
    near: World.Progress,
    cull: ?CullPipeline.Stats,
    gpu: ?GpuTimer.Times,
    arena_used: u32,
    view: *const ViewLimit,
    dt_ms: f32,
    now_ns: i128,
) bool {
    if (self.limit != null) return self.limitFrame(stats, lod, gpu, view, dt_ms, now_ns);
    if (self.flying()) return self.flyFrame(stats, lod, gpu, dt_ms, now_ns);
    const start = self.load_start_ns orelse {
        self.load_start_ns = now_ns;
        return false;
    };
    if (self.frames == 0 and self.load_ms == 0) {
        const since_ms = @as(f64, @floatFromInt(now_ns - start)) / std.time.ns_per_ms;
        if (self.near_ms == null and near.done()) self.near_ms = since_ms;
        if (self.lod_ms == null and lod.pending == 0 and lod.in_flight == 0 and lod.tiles > 0) {
            self.lod_ms = since_ms;
        }
        if (isLoading(stats, lod)) return false;
        self.load_ms = @as(f64, @floatFromInt(now_ns - start)) / std.time.ns_per_ms;
        return false;
    }
    self.frames += 1;
    self.frame_ms += dt_ms;
    self.update_ms += stats.update_ms + lod.update_ms;
    self.draw_ms += stats.draw_ms + lod.draw_ms;
    if (gpu) |times| {
        for (&self.gpu_ms, times) |*sum, t| sum.* += t;
        self.gpu_frames += 1;
    }
    if (self.frames < steady_frames) return false;

    const n: f64 = steady_frames;
    std.debug.print("bench: loaded {d} chunks ({d} meshed, {d} drawn, {d:.2} M vertices, {d:.0} MiB of meshes) in {d:.0} ms\n", .{
        stats.loaded, stats.meshed, stats.drawn, @as(f64, @floatFromInt(stats.drawn_vertices)) / 1e6, @as(f64, @floatFromInt(arena_used)) * @sizeOf(MeshArena.Vertex) / (1 << 20), self.load_ms,
    });
    if (view.reduced()) std.debug.print(
        "bench: only {d} of {d} chunks of render distance fit in memory\n",
        .{ view.drawn, view.wanted },
    );
    std.debug.print(
        "bench: the {d} columns around the camera ready in {d:.0} ms, distant terrain built in {d:.0} ms\n",
        .{
            near.total,
            self.near_ms orelse self.load_ms,
            self.lod_ms orelse self.load_ms,
        },
    );
    std.debug.print("bench: distant terrain {d} tiles ({d} leaves, {d} drawn, {d:.2} M vertices)\n", .{
        lod.tiles, lod.leaves, lod.drawn, @as(f64, @floatFromInt(lod.drawn_vertices)) / 1e6,
    });
    if (cull) |counts| std.debug.print(
        "bench: gpu culling: {d} of {d} draws visible ({d} outside view, {d} occluded)\n",
        .{
            counts.visible,
            counts.visible + counts.outside + counts.occluded,
            counts.outside,
            counts.occluded,
        },
    );
    const gen_us = debug_ui.perChunkUs(stats.gen_total_ns, stats.gen_total);
    const mesh_us = debug_ui.perChunkUs(stats.mesh_total_ns, stats.mesh_total);
    const gen_ms = @as(f64, @floatFromInt(stats.gen_total_ns)) / std.time.ns_per_ms;
    const mesh_ms = @as(f64, @floatFromInt(stats.mesh_total_ns)) / std.time.ns_per_ms;
    std.debug.print(
        "bench: gen {d} chunks, {d:.1} us/chunk ({d:.0} ms total)\n",
        .{ stats.gen_total, gen_us, gen_ms },
    );
    std.debug.print(
        "bench: mesh {d} chunks ({d} buried), {d:.1} us/chunk ({d:.0} ms total)\n",
        .{ stats.mesh_total, stats.mesh_skipped, mesh_us, mesh_ms },
    );
    std.debug.print(
        "bench: steady frame {d:.3} ms, update {d:.3} ms, draw record {d:.3} ms\n",
        .{ self.frame_ms / n, self.update_ms / n, self.draw_ms / n },
    );
    if (self.gpu_frames > 0) {
        const g: f64 = @floatFromInt(self.gpu_frames);
        var total: f64 = 0;
        for (self.gpu_ms) |t| total += t;
        std.debug.print(
            "bench: gpu {d:.3} ms: uploads {d:.3}, cull {d:.3}, world {d:.3}, scene {d:.3}, ui {d:.3}, pyramid {d:.3}\n",
            .{
                total / g,
                self.gpu_ms[0] / g,
                self.gpu_ms[1] / g,
                self.gpu_ms[2] / g,
                self.gpu_ms[3] / g,
                self.gpu_ms[4] / g,
                self.gpu_ms[5] / g,
            },
        );
    }
    if (self.fly) {
        self.fly_start_ns = now_ns;
        return false;
    }
    return true;
}
