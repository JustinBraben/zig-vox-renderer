//! `zig build server -- --seed=<n>`: a dedicated server. It hosts a world for players
//! to join over the LAN (net/Session.zig), as "Open to LAN" does, without a window, a
//! GPU or a player of its own.
//!
//! Every physics step it runs what is no one's (shades, dropped items, furnaces;
//! `Game.stepWorld`); the joined players' steps run as they arrive. The ground under
//! each player is kept loaded (`World.keepAreas`) and the rest unloaded. The world is
//! saved in `saves/world-<seed>` next to the executable, as the game saves it, every
//! 30 seconds and when Ctrl-C stops the server, so the game can open it too.

const std = @import("std");
const builtin = @import("builtin");
const World = @import("world.zig").World;
const Area = @import("world.zig").Area;
const Save = @import("world.zig").Save;
const Game = @import("game.zig").Game;
const input = @import("game.zig").input;
const net = @import("net.zig");
const Settings = @import("Settings.zig");
const time = @import("time.zig");
const file_system = @import("file_system.zig");

const log = std.log.scoped(.server);

const physics_dt = net.steps.dt;
const autosave_ns = 30 * std.time.ns_per_s;
/// how often chunks no player is near are unloaded
const unload_ns = 5 * std.time.ns_per_s;
/// chunks generated per step at most, around players who moved on or joined
const chunks_per_step = 8;
/// the area a player's step sees: as the game's default
const step_area: input.Step.AreaSize = .{};

const Options = struct {
    seed: ?u64 = null,
    port: u16 = net.protocol.default_port,
    creative: bool = false,
};

const usage =
    \\usage: zig build server -- [options]
    \\  --seed=<n>    the world to host (default: the one played last)
    \\  --port=<n>    the UDP port to listen on (default 7777)
    \\  --creative    players new to the world start in creative (default: survival,
    \\                or the world's own mode when it was played before)
    \\  --help        this
    \\
;

fn parseArgs(args: []const []const u8) !?Options {
    var options: Options = .{};
    for (args[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("{s}", .{usage});
            return null;
        } else if (std.mem.eql(u8, arg, "--creative")) {
            options.creative = true;
        } else if (std.mem.startsWith(u8, arg, "--seed=")) {
            options.seed = std.fmt.parseInt(u64, arg["--seed=".len..], 10) catch return error.BadArgument;
        } else if (std.mem.startsWith(u8, arg, "--port=")) {
            options.port = std.fmt.parseInt(u16, arg["--port=".len..], 10) catch return error.BadArgument;
        } else {
            std.debug.print("unknown option {s}\n{s}", .{ arg, usage });
            return error.BadArgument;
        }
    }
    return options;
}

var stopping: std.atomic.Value(bool) = .init(false);

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    stopping.store(true, .release);
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = (try parseArgs(args)) orelse return;

    const saves = try file_system.openSavesDir(io, gpa);
    defer saves.close(io);
    const seed = options.seed orelse lastPlayed(io, gpa, saves) orelse 0;

    var world = try World.init(gpa, io, seed);
    defer world.deinit();
    try world.openSave(saves);
    const spawn = spawnPoint(&world);
    var game = Game.initAlone(gpa, spawn);
    defer game.deinit();
    game.seedRandom(seed);

    // the world's settings, as the game saved them with its player
    var settings: Settings = .{};
    var saved: Save.Player = world.savedPlayer() orelse .{
        .position = spawn,
        .yaw = 0,
        .pitch = 0,
        .flying = false,
        .time_of_day = settings.time_of_day,
        .creative = options.creative,
    };
    if (options.creative) saved.creative = true;
    settings.time_of_day = saved.time_of_day;
    game.setPeaceful(saved.peaceful);
    game.setDifficulty(saved.difficulty);
    if (saved.random) |random| game.setRandomState(random);
    if (world.savedEntities(gpa)) |data| {
        defer gpa.free(data);
        game.decodeEntities(data) catch |err| log.err("entities.dat is damaged ({t})", .{err});
    }
    if (world.savedBlueprint(gpa)) |data| {
        defer gpa.free(data);
        game.blueprint.decode(&game.registry, data) catch |err| {
            log.err("blueprint.dat is damaged ({t}); the blueprint is lost", .{err});
        };
    }

    game.terrain = world.terrain;
    if (world.savedSettlements(gpa)) |data| {
        defer gpa.free(data);
        game.settlements.decode(&game.registry, data) catch |err| {
            log.err("settlements.dat is damaged ({t}); some settlements or villagers are lost", .{err});
        };
    }

    const session = try net.Session.hostAlone(gpa, io, options.port);
    defer session.destroy();
    defer session.release(&world, &game);
    log.info("hosting world {d} on UDP port {d}; Ctrl-C stops", .{ seed, session.status().hosting.port });

    if (builtin.os.tag != .windows) {
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(std.posix.SIG.INT, &action, null);
        std.posix.sigaction(std.posix.SIG.TERM, &action, null);
    }

    var clock: time.Stopwatch = .start(io);
    var last_ns: u64 = 0;
    var physics_ns: u64 = 0;
    var last_save_ns: u64 = 0;
    var last_unload_ns: u64 = 0;
    const step_ns: u64 = @intFromFloat(physics_dt * std.time.ns_per_s);
    while (!stopping.load(.acquire)) {
        const now = clock.ns();
        // at most a quarter second behind
        physics_ns += @min(now - last_ns, std.time.ns_per_s / 4);
        last_ns = now;

        if (try session.update(Context{
            .world = &world,
            .game = &game,
            .creative = saved.creative,
            .spawn = spawn,
            .time_of_day = settings.time_of_day,
        }) == .ended) break;

        var kept_buf: [net.protocol.max_clients]Area = undefined;
        const kept = session.playerAreas(&game, step_area, &kept_buf);
        while (physics_ns >= step_ns) : (physics_ns -= step_ns) {
            _ = try world.keepAreas(kept, chunks_per_step);
            try game.stepWorld(&world, settings.daylight(), physics_dt);
            const hours = physics_dt / (settings.day_minutes * 60) * 24;
            settings.time_of_day = @mod(settings.time_of_day + hours, 24);
        }
        if (now - last_unload_ns > unload_ns) {
            last_unload_ns = now;
            try world.unloadUnkept();
        }
        if (now - last_save_ns > autosave_ns) {
            last_save_ns = now;
            save(&world, &game, session, &saved, settings.time_of_day);
        }
        try io.sleep(.fromMilliseconds(2), .awake);
    }
    log.info("stopping", .{});
    save(&world, &game, session, &saved, settings.time_of_day);
}

/// The edited chunks, the joined players, the blueprint, the chests, furnaces and
/// dropped items, and
/// the world's settings (in `player.dat`, the game's own player kept where it was).
fn save(world: *World, game: *Game, session: *net.Session, saved: *Save.Player, time_of_day: f32) void {
    world.saveAll() catch |err| log.err("saving the world failed: {t}", .{err});
    session.savePlayers(world, game);
    saved.time_of_day = time_of_day;
    saved.peaceful = game.peaceful;
    saved.difficulty = game.difficulty;
    saved.random = game.randomState();
    world.savePlayer(saved.*) catch |err| log.err("saving the world's settings failed: {t}", .{err});
    saveBlueprint(world, game) catch |err| log.err("saving the blueprint failed: {t}", .{err});
    saveSettlements(world, game) catch |err| log.err("saving the settlements failed: {t}", .{err});
    var entities: std.ArrayList(u8) = .empty;
    defer entities.deinit(game.allocator);
    game.encodeEntities(&entities) catch |err| {
        log.err("saving the chests and dropped items failed: {t}", .{err});
        return;
    };
    world.saveEntities(entities.items) catch |err| log.err("saving the chests and dropped items failed: {t}", .{err});
}

fn saveBlueprint(world: *World, game: *const Game) !void {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(game.allocator);
    try game.blueprint.encode(&game.registry, &data);
    try world.saveBlueprint(data.items);
}

fn saveSettlements(world: *World, game: *const Game) !void {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(game.allocator);
    try game.settlements.encode(&game.registry, game.allocator, &data);
    try world.saveSettlements(data.items);
}

/// What `net.Session.update` asks of a host without a player.
const Context = struct {
    world: *World,
    game: *Game,
    area: input.Step.AreaSize = step_area,
    edits: []const net.protocol.Edit = &.{},
    /// unused: nobody plays here
    pose: net.protocol.Pose = .{ .pos = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0, .flying = false },
    creative: bool,
    spawn: [3]f64,
    time_of_day: f32,

    pub fn chat(_: Context, name: []const u8, text: []const u8) void {
        log.info("<{s}> {s}", .{ name, text });
    }
    // the session logs these
    pub fn joined(_: Context, _: []const u8) void {}
    pub fn left(_: Context, _: []const u8) void {}

    // only a joined game calls these
    pub fn welcome(_: Context, _: net.protocol.Welcome) !void {
        unreachable;
    }
    pub fn ready(_: Context) void {
        unreachable;
    }
    pub fn commandResult(_: Context, _: net.protocol.CommandResult) void {
        unreachable;
    }
    pub fn setTimeOfDay(_: Context, _: f32) void {
        unreachable;
    }
    pub fn predict(_: Context, _: input.Step.Kind, _: input.TickInput) !void {
        unreachable;
    }
    pub fn corrected(_: Context, _: [3]f64) void {
        unreachable;
    }
    pub fn heard(_: Context, _: Game.TickEvents) void {
        unreachable;
    }
};

fn spawnPoint(world: *const World) @Vector(3, f64) {
    const x, const h, const z = world.terrain.spawnColumn(0, 0);
    return .{ @as(f64, @floatFromInt(x)) + 0.5, @floatFromInt(h + 1), @as(f64, @floatFromInt(z)) + 0.5 };
}

/// The seed of the world played most recently, if any.
fn lastPlayed(io: std.Io, gpa: std.mem.Allocator, saves: std.Io.Dir) ?u64 {
    const worlds = Save.listWorlds(io, gpa, saves) catch return null;
    defer gpa.free(worlds);
    if (worlds.len == 0) return null;
    return worlds[0].seed;
}
