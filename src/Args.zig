//! The game's command line (`zig build run -- ...`), read in one pass by `parse`.
//! Every option is listed once, in `options`, which `printHelp` also prints from.
//!
//! Strings are slices of the arguments themselves, which `main` keeps for the whole run.

const std = @import("std");
const LoadSpeed = @import("world.zig").LoadSpeed;

const Args = @This();

const log = std.log.scoped(.args);

/// `--bench[=...]`: what the benchmark measures (see `benchmarks/Bench.zig`).
pub const BenchSpec = struct {
    pub const Kind = enum {
        /// a fixed camera
        still,
        /// then a fast flight, weaving
        fly,
        /// raising the render distance until frames miss the target
        limit,
    };

    kind: Kind = .still,
    /// null: 12 for `still`, the game's own for `fly`; unused by `limit`
    render_distance: ?i32 = null,
};

/// `--record=`: a scene to save as frames (see `benchmarks/Record.zig`).
pub const Scene = enum {
    /// the title screen, turning around once
    title,
    /// the path of `--bench=fly`
    fly,
    /// a day and a night from one spot, noon to noon
    day,
};

/// `--help` or `-h`: print the options and quit
help: bool = false,
/// `--record-input=<file>`: record the input for `zig build replay`
record_input: ?[]const u8 = null,
/// `--mesh-budget=<MiB>`: the mesh buffer's size cap
mesh_budget_mib: ?u32 = null,
/// `--render-scale=<scale>`
render_scale: ?f32 = null,
/// `--vsync`: turn VSync on, even for the benchmark
vsync: bool = false,
bench: ?BenchSpec = null,
/// `--target-fps=<fps>`, for `--bench=limit`
target_fps: ?f32 = null,
record: ?Scene = null,
/// `--record-dir=<dir>`, where `--record` saves its frames
record_dir: ?[]const u8 = null,
/// `--load-tier=low|mid|high`, instead of this machine's
load_tier: ?LoadSpeed.Tier = null,
/// `--host`: open the world played last to LAN
host: bool = false,
/// `--join=<address>`
join: ?[]const u8 = null,
/// `--name=<name>`: the player's name when joining
name: ?[]const u8 = null,

/// What was wrong with the command line: after `parse` returns `error.BadArgument`,
/// `message`; and whether or not it did, the arguments it skipped.
pub const Diagnostic = struct {
    buf: [256]u8 = undefined,
    message: []const u8 = "",
    /// unknown options and words that aren't options, the first `ignored.len` of them
    ignored: [8][]const u8 = undefined,
    ignored_count: usize = 0,

    fn ignore(d: *Diagnostic, arg: []const u8) void {
        if (d.ignored_count < d.ignored.len) d.ignored[d.ignored_count] = arg;
        d.ignored_count += 1;
    }

    /// the skipped arguments that were kept
    pub fn ignoredArgs(d: *const Diagnostic) []const []const u8 {
        return d.ignored[0..@min(d.ignored_count, d.ignored.len)];
    }

    fn fail(d: *Diagnostic, comptime fmt: []const u8, args: anytype) error{BadArgument} {
        d.message = std.fmt.bufPrint(&d.buf, fmt, args) catch &d.buf;
        return error.BadArgument;
    }
};

const Id = enum {
    help,
    host,
    join,
    name,
    vsync,
    render_scale,
    load_tier,
    mesh_budget,
    record_input,
    bench,
    target_fps,
    record,
    record_dir,
};

const Value = enum {
    /// `--flag`
    none,
    /// `--flag=<value>`
    required,
    /// `--flag` or `--flag=<value>`
    optional,
};

const Option = struct {
    id: Id,
    /// without the leading `--`
    name: []const u8,
    value: Value = .none,
    /// how the value is written, for `--help`
    format: []const u8 = "",
    help: []const u8,
};

const options = [_]Option{
    .{
        .id = .help,
        .name = "help",
        .help = "print these options and quit (also -h)",
    },
    .{
        .id = .host,
        .name = "host",
        .help = "open the world played last (or a new creative one) to LAN",
    },
    .{
        .id = .join,
        .name = "join",
        .value = .required,
        .format = "<address>",
        .help = "join a LAN game",
    },
    .{
        .id = .name,
        .name = "name",
        .value = .required,
        .format = "<name>",
        .help = "the player's name when joining",
    },
    .{
        .id = .vsync,
        .name = "vsync",
        .help = "turn VSync on, even for --bench",
    },
    .{
        .id = .render_scale,
        .name = "render-scale",
        .value = .required,
        .format = "<scale>",
        .help = "draw the world at this fraction of the window's resolution",
    },
    .{
        .id = .load_tier,
        .name = "load-tier",
        .value = .required,
        .format = "low|mid|high",
        .help = "load at this tier's speed instead of this machine's",
    },
    .{
        .id = .mesh_budget,
        .name = "mesh-budget",
        .value = .required,
        .format = "<MiB>",
        .help = "cap the mesh buffer at this size",
    },
    .{
        .id = .record_input,
        .name = "record-input",
        .value = .required,
        .format = "<file>",
        .help = "record the input, for `zig build replay -- <file>`",
    },
    .{
        .id = .bench,
        .name = "bench",
        .value = .optional,
        .format = "[fly][,]<distance>|limit",
        .help = "measure loading and frame times, print them and quit",
    },
    .{
        .id = .target_fps,
        .name = "target-fps",
        .value = .required,
        .format = "<fps>",
        .help = "the frame rate --bench=limit holds to (default: by load tier)",
    },
    .{
        .id = .record,
        .name = "record",
        .value = .required,
        .format = "title|fly|day",
        .help = "save a scene's frames for tools/make_gif.py and quit",
    },
    .{
        .id = .record_dir,
        .name = "record-dir",
        .value = .required,
        .format = "<dir>",
        .help = "where --record saves its frames",
    },
};

/// Reads `args`, the first of which is the program's path. Options given more than once
/// take their last value; unknown ones are skipped, and listed in `diag`.
pub fn parse(args: []const [:0]const u8, diag: *Diagnostic) error{BadArgument}!Args {
    var result: Args = .{};
    if (args.len == 0) return result;
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-h")) {
            result.help = true;
            continue;
        }
        if (!std.mem.startsWith(u8, arg, "--")) {
            diag.ignore(arg);
            continue;
        }
        const body = arg[2..];
        const eq = std.mem.indexOfScalar(u8, body, '=');
        const name = body[0 .. eq orelse body.len];
        const value: ?[]const u8 = if (eq) |i| body[i + 1 ..] else null;
        const option = find(name) orelse {
            diag.ignore(arg);
            continue;
        };
        switch (option.value) {
            .none => if (value != null) return diag.fail("--{s} takes no value", .{name}),
            .required => if (value == null) {
                return diag.fail("--{s} needs a value: --{s}={s}", .{ name, name, option.format });
            },
            .optional => {},
        }
        try result.set(option.id, value, diag);
    }
    if (result.record != null and result.record_dir == null) {
        return diag.fail("--record needs --record-dir=<dir>", .{});
    }
    return result;
}

/// `parse` for the game's entry points: warns of what it skipped, and prints what's wrong
/// (then returns the error) or the `--help` text (then null, for the game to quit).
pub fn fromCommandLine(args: []const [:0]const u8) error{BadArgument}!?Args {
    var diag: Diagnostic = .{};
    const parsed = parse(args, &diag);
    for (diag.ignoredArgs()) |arg| log.warn("ignoring {s}: not an option (see --help)", .{arg});
    if (diag.ignored_count > diag.ignored.len) {
        log.warn("ignoring {d} more", .{diag.ignored_count - diag.ignored.len});
    }
    const result = parsed catch |err| {
        log.err("{s} (see --help)", .{diag.message});
        return err;
    };
    if (result.help) {
        printHelp();
        return null;
    }
    return result;
}

fn find(name: []const u8) ?*const Option {
    for (&options) |*option| if (std.mem.eql(u8, option.name, name)) return option;
    return null;
}

fn set(self: *Args, id: Id, value: ?[]const u8, diag: *Diagnostic) !void {
    const v = value orelse "";
    switch (id) {
        .help => self.help = true,
        .host => self.host = true,
        .vsync => self.vsync = true,
        .join => self.join = v,
        .name => self.name = v,
        .record_input => self.record_input = v,
        .record_dir => self.record_dir = v,
        .render_scale => self.render_scale = try positiveFloat("render-scale", v, diag),
        .target_fps => self.target_fps = try positiveFloat("target-fps", v, diag),
        .mesh_budget => self.mesh_budget_mib = std.fmt.parseInt(u32, v, 10) catch {
            return diag.fail("--mesh-budget: \"{s}\" isn't a whole number of MiB", .{v});
        },
        .load_tier => self.load_tier = std.meta.stringToEnum(LoadSpeed.Tier, v) orelse {
            return diag.fail("--load-tier: \"{s}\" isn't low, mid or high", .{v});
        },
        .record => self.record = std.meta.stringToEnum(Scene, v) orelse {
            return diag.fail("--record: \"{s}\" isn't title, fly or day", .{v});
        },
        .bench => self.bench = try parseBench(v, diag),
    }
}

fn positiveFloat(comptime name: []const u8, v: []const u8, diag: *Diagnostic) !f32 {
    const x = std.fmt.parseFloat(f32, v) catch {
        return diag.fail("--" ++ name ++ ": \"{s}\" isn't a number", .{v});
    };
    if (!(x > 0)) return diag.fail("--" ++ name ++ ": {s} isn't more than 0", .{v});
    return x;
}

/// `--bench`'s value: empty, `limit`, or `[fly][,][render_distance]`
fn parseBench(v: []const u8, diag: *Diagnostic) !BenchSpec {
    if (std.mem.eql(u8, v, "limit")) return .{ .kind = .limit };
    var spec: BenchSpec = .{};
    var rest = v;
    if (std.mem.startsWith(u8, rest, "fly")) {
        spec.kind = .fly;
        rest = std.mem.trimStart(u8, rest["fly".len..], ",");
    }
    if (rest.len > 0) spec.render_distance = std.fmt.parseInt(i32, rest, 10) catch {
        return diag.fail("--bench: \"{s}\" isn't fly, limit or a render distance", .{v});
    };
    return spec;
}

/// Prints every option, for `--help`.
pub fn printHelp() void {
    std.debug.print("usage: zig_vox_renderer [options]\n\noptions:\n", .{});
    const width = comptime blk: {
        var w: usize = 0;
        for (options) |option| w = @max(w, usage(option).len);
        break :blk w;
    };
    const line = std.fmt.comptimePrint("  {{s: <{d}}}  {{s}}\n", .{width});
    inline for (options) |option| std.debug.print(line, .{ comptime usage(option), option.help });
}

/// `--name`, `--name=<format>` or `--name[=<format>]`
fn usage(comptime option: Option) []const u8 {
    return switch (option.value) {
        .none => "--" ++ option.name,
        .required => "--" ++ option.name ++ "=" ++ option.format,
        .optional => "--" ++ option.name ++ "[=" ++ option.format ++ "]",
    };
}

fn testParse(args: []const [:0]const u8) !Args {
    var diag: Diagnostic = .{};
    return parse(args, &diag);
}

fn expectFails(args: []const [:0]const u8, message: []const u8) !void {
    var diag: Diagnostic = .{};
    try std.testing.expectError(error.BadArgument, parse(args, &diag));
    try std.testing.expectEqualStrings(message, diag.message);
}

test "no options" {
    const args = try testParse(&.{"game"});
    try std.testing.expectEqual(Args{}, args);
    try std.testing.expectEqual(Args{}, try testParse(&.{}));
}

test "every option" {
    const args = try testParse(&.{
        "game",
        "--host",
        "--join=127.0.0.1",
        "--name=alex",
        "--vsync",
        "--render-scale=0.5",
        "--load-tier=mid",
        "--mesh-budget=256",
        "--record-input=in.bin",
        "--bench=fly,8",
        "--target-fps=90",
        "--record=day",
        "--record-dir=out",
        "--help",
    });
    try std.testing.expect(args.host);
    try std.testing.expectEqualStrings("127.0.0.1", args.join.?);
    try std.testing.expectEqualStrings("alex", args.name.?);
    try std.testing.expect(args.vsync);
    try std.testing.expectEqual(0.5, args.render_scale.?);
    try std.testing.expectEqual(.mid, args.load_tier.?);
    try std.testing.expectEqual(256, args.mesh_budget_mib.?);
    try std.testing.expectEqualStrings("in.bin", args.record_input.?);
    try std.testing.expectEqual(BenchSpec{ .kind = .fly, .render_distance = 8 }, args.bench.?);
    try std.testing.expectEqual(90, args.target_fps.?);
    try std.testing.expectEqual(.day, args.record.?);
    try std.testing.expectEqualStrings("out", args.record_dir.?);
    try std.testing.expect(args.help);
}

test "-h asks for help" {
    try std.testing.expect((try testParse(&.{ "game", "-h" })).help);
}

test "the last of a repeated option wins" {
    const args = try testParse(&.{ "game", "--name=a", "--name=b" });
    try std.testing.expectEqualStrings("b", args.name.?);
}

test "unknown options and stray words are skipped" {
    var diag: Diagnostic = .{};
    const args = try parse(&.{ "game", "--vsnc", "--made-up=3", "stray", "--host" }, &diag);
    try std.testing.expect(!args.vsync);
    try std.testing.expect(args.host);
    const ignored = diag.ignoredArgs();
    try std.testing.expectEqual(3, ignored.len);
    try std.testing.expectEqualStrings("--vsnc", ignored[0]);
    try std.testing.expectEqualStrings("--made-up=3", ignored[1]);
    try std.testing.expectEqualStrings("stray", ignored[2]);
}

test "bench variants" {
    const Case = struct { arg: [:0]const u8, spec: BenchSpec };
    const cases = [_]Case{
        .{ .arg = "--bench", .spec = .{} },
        .{ .arg = "--bench=", .spec = .{} },
        .{ .arg = "--bench=4", .spec = .{ .render_distance = 4 } },
        .{ .arg = "--bench=fly", .spec = .{ .kind = .fly } },
        .{ .arg = "--bench=fly,8", .spec = .{ .kind = .fly, .render_distance = 8 } },
        .{ .arg = "--bench=fly8", .spec = .{ .kind = .fly, .render_distance = 8 } },
        .{ .arg = "--bench=limit", .spec = .{ .kind = .limit } },
    };
    for (cases) |case| {
        const args = try testParse(&.{ "game", case.arg });
        try std.testing.expectEqual(case.spec, args.bench.?);
    }
}

test "bad values" {
    try expectFails(&.{ "game", "--bench=fast" }, "--bench: \"fast\" isn't fly, limit or a render distance");
    try expectFails(&.{ "game", "--load-tier=ultra" }, "--load-tier: \"ultra\" isn't low, mid or high");
    try expectFails(&.{ "game", "--record=night", "--record-dir=x" }, "--record: \"night\" isn't title, fly or day");
    try expectFails(&.{ "game", "--mesh-budget=lots" }, "--mesh-budget: \"lots\" isn't a whole number of MiB");
    try expectFails(&.{ "game", "--render-scale=big" }, "--render-scale: \"big\" isn't a number");
    try expectFails(&.{ "game", "--target-fps=0" }, "--target-fps: 0 isn't more than 0");
    try expectFails(&.{ "game", "--target-fps=nan" }, "--target-fps: nan isn't more than 0");
}

test "values where they don't belong, and missing ones" {
    try expectFails(&.{ "game", "--host=yes" }, "--host takes no value");
    try expectFails(&.{ "game", "--join" }, "--join needs a value: --join=<address>");
}

test "--record needs --record-dir" {
    try expectFails(&.{ "game", "--record=fly" }, "--record needs --record-dir=<dir>");
    const args = try testParse(&.{ "game", "--record-dir=out", "--record=fly" });
    try std.testing.expectEqual(.fly, args.record.?);
}

test "help lists every option" {
    inline for (options) |option| {
        try std.testing.expect(option.help.len > 0);
        try std.testing.expect((option.value == .none) == (option.format.len == 0));
    }
}
