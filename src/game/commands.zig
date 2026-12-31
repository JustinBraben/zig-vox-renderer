//! Commands typed on the command line, run by whoever runs the world: the game itself
//! single-player or when hosting, the host for a player who joined it. Creative only.
//!
//! - `/locate biome <name>`: the nearest dry land well inside a biome.
//! - `/locate home`: the nearest home of a wanderer (Villagers.zig).
//! - `/tp <x> <z>` lands on the surface there; `/tp <x> <y> <z>` goes exactly there.
//!   A coordinate of `~` is where you are, `~5` five blocks on from it.
//! - `/villager`: someone to live where you stand. The player's own game asks for them
//!   with a `Command`, so this only checks it (`isVillager`).
//! - `/help`: the commands and the biome names.

const std = @import("std");
const Terrain = @import("../world.zig").Terrain;

/// Longest command line passed on to the host.
pub const max_line_len = 120;
/// How far `/locate` looks, in blocks.
pub const locate_radius = 10_000;
/// Coordinates `/tp` goes to stay within this far of the origin.
const max_coordinate = 10_000_000;

pub const Result = struct {
    buf: [160]u8 = undefined,
    len: u8 = 0,
    /// where `/locate` found the biome: feet on its surface
    found: ?[3]f64 = null,
    /// where `/tp` moves the player's feet
    teleport: ?[3]f64 = null,

    pub fn text(self: *const Result) []const u8 {
        return self.buf[0..self.len];
    }

    fn say(comptime fmt: []const u8, args: anytype) Result {
        var r: Result = .{};
        const written = std.fmt.bufPrint(&r.buf, fmt, args) catch blk: {
            // too long: cut off
            break :blk r.buf[0..];
        };
        r.len = @intCast(written.len);
        return r;
    }
};

/// Whether `line` asks for a villager.
pub fn isVillager(line: []const u8) bool {
    const word = std.mem.trim(u8, line, " /");
    return std.ascii.eqlIgnoreCase(word, "villager");
}

/// Runs `line` for a player whose feet are at `from`.
pub fn run(terrain: *const Terrain, from: [3]f64, creative: bool, line: []const u8) Result {
    var words = std.mem.tokenizeScalar(u8, std.mem.trim(u8, line, " "), ' ');
    const first = words.next() orelse return .{};
    const name = if (first[0] == '/') first[1..] else first;
    if (std.ascii.eqlIgnoreCase(name, "help")) return help();
    const known = std.ascii.eqlIgnoreCase(name, "locate") or std.ascii.eqlIgnoreCase(name, "tp");
    if (!known) return .say("Unknown command /{s}. Try /help.", .{name});
    if (!creative) return .say("Commands need creative mode.", .{});
    if (std.ascii.eqlIgnoreCase(name, "tp")) return teleport(terrain, from, &words);
    return locate(terrain, from, &words);
}

fn help() Result {
    var r: Result = .say("Commands: /locate biome <name>, /locate home, /tp <x> [y] <z>, /villager. Biomes:", .{});
    appendBiomeNames(&r);
    return r;
}

fn appendBiomeNames(r: *Result) void {
    for (Terrain.biome_names) |name| {
        const rest = r.buf[r.len..];
        const written = std.fmt.bufPrint(rest, " {s}", .{name}) catch return;
        // typed with underscores
        for (written) |*char| {
            if (char.* == ' ') char.* = '_';
        }
        written[0] = ' ';
        r.len += @intCast(written.len);
    }
}

fn locate(terrain: *const Terrain, from: [3]f64, words: anytype) Result {
    const kind = words.next() orelse "";
    const usage: Result = .say("Usage: /locate biome <name> or /locate home", .{});
    const fx: i32 = @intFromFloat(@floor(from[0]));
    const fz: i32 = @intFromFloat(@floor(from[2]));
    if (std.ascii.eqlIgnoreCase(kind, "home")) {
        const home = terrain.findHome(fx, fz, locate_radius) orelse
            return .say("No home within {d} blocks.", .{locate_radius});
        const at = home.outside();
        return found("home", fx, fz, at[0], at[1] - 1, at[2]);
    }
    if (!std.ascii.eqlIgnoreCase(kind, "biome")) return usage;
    const typed = words.next() orelse return usage;
    const target = Terrain.biomeByName(typed) orelse {
        var r: Result = .say("No biome {s}. Biomes:", .{typed});
        appendBiomeNames(&r);
        return r;
    };
    const name = switch (target) {
        .base => |id| Terrain.biome_names[@backingInt(id)],
        .relief => |i| Terrain.biome_names[Terrain.biome.base.len + i],
    };
    const at = terrain.findBiome(fx, fz, target, locate_radius) orelse
        return .say("No {s} within {d} blocks.", .{ name, locate_radius });
    const x, const h, const z = terrain.spawnColumn(at[0], at[1]);
    return found(name, fx, fz, x, h, z);
}

/// Says that the nearest `name` to (fx, fz) is at (x, z), on ground `h` high.
fn found(name: []const u8, fx: i32, fz: i32, x: i32, h: i32, z: i32) Result {
    const dx: f64 = @floatFromInt(x - fx);
    const dz: f64 = @floatFromInt(z - fz);
    var r: Result = .say("Nearest {s}: {d} {d} {d}, {d:.0} blocks away", .{
        name,
        x,
        h + 1,
        z,
        @sqrt(dx * dx + dz * dz),
    });
    r.found = feet(x, h, z);
    return r;
}

/// Feet on top of the column at (x, z) with surface height `h`.
fn feet(x: i32, h: i32, z: i32) [3]f64 {
    return .{
        @as(f64, @floatFromInt(x)) + 0.5,
        @floatFromInt(h + 1),
        @as(f64, @floatFromInt(z)) + 0.5,
    };
}

fn teleport(terrain: *const Terrain, from: [3]f64, words: anytype) Result {
    const usage: Result = .say("Usage: /tp <x> <z> or /tp <x> <y> <z>", .{});
    var args: [3][]const u8 = undefined;
    var n: usize = 0;
    while (words.next()) |word| {
        if (n == args.len) return usage;
        args[n] = word;
        n += 1;
    }
    switch (n) {
        2 => {
            const x = coordinate(args[0], from[0]) orelse return usage;
            const z = coordinate(args[1], from[2]) orelse return usage;
            const cx, const h, const cz = terrain.spawnColumn(
                @intFromFloat(@floor(x)),
                @intFromFloat(@floor(z)),
            );
            var r: Result = .say("Teleported to {d} {d} {d}", .{ cx, h + 1, cz });
            r.teleport = feet(cx, h, cz);
            return r;
        },
        3 => {
            const x = coordinate(args[0], from[0]) orelse return usage;
            const y = coordinate(args[1], from[1]) orelse return usage;
            const z = coordinate(args[2], from[2]) orelse return usage;
            var r: Result = .say("Teleported to {d:.1} {d:.1} {d:.1}", .{ x, y, z });
            r.teleport = .{ x, y, z };
            return r;
        },
        else => return usage,
    }
}

/// A typed coordinate: a number, or `~` (where you are) with an optional offset.
fn coordinate(word: []const u8, here: f64) ?f64 {
    const relative = word[0] == '~';
    const number = if (relative) word[1..] else word;
    const offset = if (relative and number.len == 0)
        0
    else
        std.fmt.parseFloat(f64, number) catch return null;
    const v = if (relative) here + offset else offset;
    if (!std.math.isFinite(v) or @abs(v) > max_coordinate) return null;
    return v;
}

const testing = std.testing;

test "tp goes to the surface, or exactly where asked" {
    const terrain: Terrain = .{ .seed = 7 };
    const from = [3]f64{ 10, 40, 20 };
    const surface = run(&terrain, from, true, "/tp 100 -50");
    const x, const h, const z = terrain.spawnColumn(100, -50);
    try testing.expectEqual(feet(x, h, z), surface.teleport.?);

    const exact = run(&terrain, from, true, "/tp 1.5 90 ~-4");
    try testing.expectEqual([3]f64{ 1.5, 90, 16 }, exact.teleport.?);
    const relative = run(&terrain, from, true, "tp ~ ~1 ~");
    try testing.expectEqual([3]f64{ 10, 41, 20 }, relative.teleport.?);

    for ([_][]const u8{ "/tp", "/tp 1", "/tp a b", "/tp 1 2 3 4", "/tp 1e99 0" }) |bad| {
        const r = run(&terrain, from, true, bad);
        try testing.expectEqual(@as(?[3]f64, null), r.teleport);
        try testing.expect(std.mem.startsWith(u8, r.text(), "Usage"));
    }
}

test "commands need creative mode" {
    const terrain: Terrain = .{ .seed = 7 };
    const r = run(&terrain, .{ 0, 40, 0 }, false, "/tp 0 0");
    try testing.expectEqual(@as(?[3]f64, null), r.teleport);
    try testing.expectEqualStrings("Commands need creative mode.", r.text());
    // help is for everyone
    const help_text = run(&terrain, .{ 0, 40, 0 }, false, "/help").text();
    try testing.expect(std.mem.indexOf(u8, help_text, "tropical_coast") != null);
}

test "locate finds the nearest home" {
    const terrain: Terrain = .{ .seed = 7 };
    const r = run(&terrain, .{ 300, 40, -200 }, true, "/locate home");
    const at = r.found.?;
    const near = terrain.findHome(300, -200, locate_radius).?;
    try testing.expectEqual(near.outside()[0], @as(i32, @intFromFloat(@floor(at[0]))));
    // none of the cells around is nearer
    var cz: i32 = -8;
    while (cz < 8) : (cz += 1) {
        var cx: i32 = -8;
        while (cx < 8) : (cx += 1) {
            const other = terrain.homeIn(.{ cx, cz }) orelse continue;
            const a = [2]i64{ near.x - 300, near.z + 200 };
            const b = [2]i64{ other.x - 300, other.z + 200 };
            try testing.expect(a[0] * a[0] + a[1] * a[1] <= b[0] * b[0] + b[1] * b[1]);
        }
    }
}

test "locate finds a biome by any name that fits it" {
    const terrain: Terrain = .{ .seed = 7 };
    const r = run(&terrain, .{ 0, 40, 0 }, true, "/locate biome TROPICAL");
    const at = r.found.?;
    const x: i32 = @intFromFloat(@floor(at[0]));
    const z: i32 = @intFromFloat(@floor(at[2]));
    try testing.expectEqual(.@"tropical coast", terrain.biomeAt(x, z));
    try testing.expectEqual(@as(f64, @floatFromInt(terrain.height(x, z) + 1)), at[1]);
    try testing.expect(std.mem.startsWith(u8, r.text(), "Nearest tropical coast: "));
    try testing.expectEqual(@as(?[3]f64, null), r.teleport);

    const unknown = run(&terrain, .{ 0, 40, 0 }, true, "/locate biome volcano");
    try testing.expectEqual(@as(?[3]f64, null), unknown.found);
    try testing.expect(std.mem.indexOf(u8, unknown.text(), "plains tropical_coast desert taiga swamp savanna mountains") != null);
    const no_name = run(&terrain, .{ 0, 40, 0 }, true, "/locate");
    try testing.expect(std.mem.startsWith(u8, no_name.text(), "Usage"));
    const unknown_command = run(&terrain, .{ 0, 40, 0 }, true, "/fly");
    try testing.expect(std.mem.startsWith(u8, unknown_command.text(), "Unknown"));
}
