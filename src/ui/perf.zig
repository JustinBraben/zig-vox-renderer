//! The "Performance" window: graphs of the last few seconds of frames, split into CPU
//! phases and GPU sections, to see where a spike comes from.

const std = @import("std");
const dvui = @import("dvui");

const GpuTimer = @import("../gfx.zig").GpuTimer;

const perf_history = @import("perf_history.zig");
pub const Phase = perf_history.Phase;
pub const Sample = perf_history.Sample;
pub const PhaseTimer = perf_history.PhaseTimer;
pub const History = perf_history.History;

comptime {
    std.debug.assert(GpuTimer.section_count == perf_history.gpu_sections);
}

fn rgb(r: u8, g: u8, b: u8) dvui.Color {
    return .{ .r = r, .g = g, .b = b };
}

const frame_color = rgb(0xf0, 0xf0, 0xf0);
const gpu_total_color = rgb(0xff, 0x9f, 0x40);
const reference_color = rgb(0x80, 0x80, 0x80);
const phase_colors = [Phase.count]dvui.Color{
    rgb(0x7f, 0x7f, 0x7f), // wait
    rgb(0x4e, 0xa8, 0xde), // update
    rgb(0x6c, 0xc6, 0x4b), // record
    rgb(0xd9, 0x6c, 0xd6), // ui
    rgb(0xe8, 0xc5, 0x47), // present
};
const section_colors = [GpuTimer.section_count]dvui.Color{
    rgb(0xe8, 0x5c, 0x5c), // uploads
    rgb(0xe8, 0xc5, 0x47), // cull
    rgb(0x4e, 0xa8, 0xde), // world
    rgb(0x6c, 0xc6, 0x4b), // scene
    rgb(0xd9, 0x6c, 0xd6), // ui
    rgb(0x9a, 0x7b, 0xe0), // pyramid
};

pub fn draw(history: *History, show: *bool) void {
    if (!show.*) return;
    var float = dvui.floatingWindow(@src(), .{ .open_flag = show }, .{
        .min_size_content = .{ .w = 360, .h = 420 },
        .rect = .{ .x = 340, .y = 10, .w = 460, .h = 640 },
    });
    defer float.deinit();
    float.dragAreaSet(dvui.windowHeader(.{ .title = "Performance", .open_flag = show }));

    var scroll = dvui.scrollArea(@src(), .{}, .{ .expand = .both });
    defer scroll.deinit();
    var box = dvui.box(@src(), .{}, .{ .expand = .both, .padding = .all(6) });
    defer box.deinit();

    {
        var row = dvui.box(@src(), .{ .dir = .horizontal }, .{ .expand = .horizontal });
        defer row.deinit();
        _ = dvui.checkbox(@src(), &history.paused, "Pause", .{ .gravity_y = 0.5 });
        if (dvui.button(@src(), "Clear", .{}, .{})) history.clear();
    }

    const stats = history.stats() orelse {
        dvui.labelNoFmt(@src(), "no frames yet", .{}, .{});
        return;
    };
    dvui.label(
        @src(),
        "now {d:.2} ms | avg {d:.2} | min {d:.2} | max {d:.2}",
        .{ stats.last_ms, stats.avg_ms, stats.min_ms, stats.max_ms },
        .{},
    );
    dvui.label(
        @src(),
        "avg {d:.0} fps, 1% low {d:.0} fps",
        .{ if (stats.avg_ms > 0) 1000 / stats.avg_ms else 0, stats.low_1_fps },
        .{},
    );
    {
        const w = history.get(stats.worst);
        const c = w.cpu;
        dvui.label(
            @src(),
            "worst: {d:.2} ms, {d} frames ago",
            .{ w.frame_ms, history.len - 1 - stats.worst },
            .{},
        );
        dvui.label(
            @src(),
            "  cpu: wait {d:.2}, update {d:.2}, record {d:.2}, ui {d:.2}, present {d:.2}",
            .{ c[0], c[1], c[2], c[3], c[4] },
            .{},
        );
        if (w.gpu) |g| {
            dvui.label(
                @src(),
                "  gpu: uploads {d:.2}, cull {d:.2}, world {d:.2}, scene {d:.2}, ui {d:.2}, pyramid {d:.2}",
                .{ g[0], g[1], g[2], g[3], g[4], g[5] },
                .{},
            );
        }
    }

    // frame time and GPU total, with the 60 and 30 fps lines
    legend(
        @src(),
        &.{ "frame", "gpu total", "16.7 / 33.3 ms" },
        &.{ frame_color, gpu_total_color, reference_color },
    );
    {
        var top: f32 = 0;
        for (0..history.len) |i| top = @max(top, history.get(i).frame_ms);
        var y_axis: dvui.PlotWidget.Axis = .{
            .name = "ms",
            .min = 0,
            .max = niceMax(@max(top, 20)),
            .gridline_color = gridColor(),
        };
        var x_axis = xAxis();
        var plot = dvui.plot(
            @src(),
            .{
                .x_axis = &x_axis,
                .y_axis = &y_axis,
                .mouse_hover = true,
            },
            .{ .expand = .horizontal, .min_size_content = .height(140) },
        );
        defer plot.deinit();
        referenceLine(plot, 1000.0 / 60.0);
        referenceLine(plot, 1000.0 / 30.0);
        series(plot, history, frame_color, 1.5, frameMs);
        series(plot, history, gpu_total_color, 1.5, gpuTotal);
    }

    // CPU phases, stacked
    legend(@src(), &.{ "wait", "update", "record", "ui", "present" }, &phase_colors);
    {
        var top: f32 = 0;
        for (0..history.len) |i| {
            var sum: f32 = 0;
            for (history.get(i).cpu) |t| sum += t;
            top = @max(top, sum);
        }
        var y_axis: dvui.PlotWidget.Axis = .{
            .name = "cpu ms",
            .min = 0,
            .max = niceMax(@max(top, 5)),
            .gridline_color = gridColor(),
        };
        var x_axis = xAxis();
        var plot = dvui.plot(
            @src(),
            .{
                .x_axis = &x_axis,
                .y_axis = &y_axis,
                .mouse_hover = true,
            },
            .{ .expand = .horizontal, .min_size_content = .height(140) },
        );
        defer plot.deinit();
        inline for (0..Phase.count) |p| {
            series(plot, history, phase_colors[p], 1, struct {
                fn f(s: Sample) ?f32 {
                    var sum: f32 = 0;
                    for (s.cpu[0 .. p + 1]) |t| sum += t;
                    return sum;
                }
            }.f);
        }
    }

    // GPU sections, stacked
    legend(
        @src(),
        &.{ "uploads", "cull", "world", "scene", "ui", "pyramid" },
        &section_colors,
    );
    {
        var top: f32 = 0;
        for (0..history.len) |i| top = @max(top, history.get(i).gpuTotal() orelse 0);
        var y_axis: dvui.PlotWidget.Axis = .{
            .name = "gpu ms",
            .min = 0,
            .max = niceMax(@max(top, 2)),
            .gridline_color = gridColor(),
        };
        var x_axis = xAxis();
        var plot = dvui.plot(
            @src(),
            .{
                .x_axis = &x_axis,
                .y_axis = &y_axis,
                .mouse_hover = true,
            },
            .{ .expand = .horizontal, .min_size_content = .height(140) },
        );
        defer plot.deinit();
        inline for (0..GpuTimer.section_count) |p| {
            series(plot, history, section_colors[p], 1, struct {
                fn f(s: Sample) ?f32 {
                    const gpu = s.gpu orelse return null;
                    var sum: f32 = 0;
                    for (gpu[0 .. p + 1]) |t| sum += t;
                    return sum;
                }
            }.f);
        }
    }
}

fn frameMs(s: Sample) ?f32 {
    return s.frame_ms;
}

fn gpuTotal(s: Sample) ?f32 {
    return s.gpuTotal();
}

fn xAxis() dvui.PlotWidget.Axis {
    return .{
        .min = 0,
        .max = History.capacity - 1,
        .ticks = .{ .locations = .none },
    };
}

fn gridColor() dvui.Color {
    return dvui.themeGet().color(.content, .text).opacity(0.15);
}

/// The y axis top: 1, 2 or 5 times a power of ten, at or above `v`.
fn niceMax(v: f32) f64 {
    const exp = @floor(std.math.log10(@as(f64, v)));
    const base = std.math.pow(f64, 10, exp);
    for ([_]f64{ 1, 2, 5, 10 }) |m| {
        if (m * base >= v) return m * base;
    }
    return 10 * base;
}

/// One line over the history, newest at the right edge; broken where `value` is null.
fn series(
    plot: *dvui.PlotWidget,
    history: *const History,
    color: dvui.Color,
    thick: f32,
    comptime value: fn (Sample) ?f32,
) void {
    const offset = History.capacity - history.len;
    var line: ?dvui.PlotWidget.Line = null;
    for (0..history.len) |i| {
        if (value(history.get(i))) |y| {
            if (line == null) line = plot.line();
            line.?.point(@floatFromInt(offset + i), y);
        } else if (line) |*l| {
            l.stroke(thick, color);
            l.deinit();
            line = null;
        }
    }
    if (line) |*l| {
        l.stroke(thick, color);
        l.deinit();
    }
}

fn referenceLine(plot: *dvui.PlotWidget, y: f64) void {
    var line = plot.line();
    defer line.deinit();
    line.point(0, y);
    line.point(History.capacity - 1, y);
    line.stroke(1, reference_color);
}

fn legend(
    src: std.builtin.SourceLocation,
    names: []const []const u8,
    colors: []const dvui.Color,
) void {
    var row = dvui.box(
        src,
        .{ .dir = .horizontal },
        .{ .expand = .horizontal, .margin = .{ .y = 6 } },
    );
    defer row.deinit();
    for (names, colors, 0..) |name, color, i| {
        dvui.labelNoFmt(
            @src(),
            name,
            .{},
            .{
                .id_extra = i,
                .color_text = .{ .color = color },
                .margin = .{ .w = 8 },
            },
        );
    }
}
