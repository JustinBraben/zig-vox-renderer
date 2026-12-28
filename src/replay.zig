//! `zig build replay -- <file>`: plays input recorded with `--record-input=<file>`
//! again, without a window or a GPU, and prints how the game ends up. It plays it twice
//! and says whether both came out the same, which they should: the game only changes
//! through `Game.tick` (game/input.zig).
//!
//! The world is generated from the recording's seed on this thread, before each step
//! the area around the player it saw (world/Area.zig), always in the same order. The
//! game played live loaded its chunks on worker threads, but each of its steps saw only
//! that area, all of it loaded, and waited where it wasn't (recorded as commands-only
//! steps), so the replay sees the same blocks.

const std = @import("std");
const World = @import("world.zig").World;
const Area = @import("world.zig").Area;
const Game = @import("game.zig").Game;
const input = @import("game.zig").input;
const file_system = @import("file_system.zig");

const physics_dt = 1.0 / 60.0;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: zig build replay -- <file recorded with --record-input>\n", .{});
        return error.BadArgument;
    }
    const data = try file_system.readFile(io, gpa, file_system.cwd(), args[1], 1 << 30);
    defer gpa.free(data);

    const first = play(gpa, io, data) catch |err| switch (err) {
        error.UnsupportedVersion => {
            std.debug.print(
                "{s} was recorded by another version of the game (this one reads version {d}); record it again\n",
                .{ args[1], input.Recording.version },
            );
            return err;
        },
        else => return err,
    };
    const second = try play(gpa, io, data);
    first.print();
    if (std.meta.eql(first, second)) {
        std.debug.print("played twice: the same both times\n", .{});
    } else {
        std.debug.print("played twice: NOT the same; the second time:\n", .{});
        second.print();
        return error.NotDeterministic;
    }
}

/// How the game ended up.
const Outcome = struct {
    steps: u64,
    position: [3]f64,
    health: u32,
    hunger: u32,
    creative: bool,
    selected: usize,
    /// `Game.digest`
    digest: u64,

    fn print(self: Outcome) void {
        std.debug.print(
            \\steps: {d} ({d:.1} s)
            \\position: {d:.3} {d:.3} {d:.3}
            \\health: {d}, hunger: {d}, {s}, slot {d}
            \\digest: {x:0>16}
            \\
        , .{
            self.steps,
            @as(f64, @floatFromInt(self.steps)) * physics_dt,
            self.position[0],
            self.position[1],
            self.position[2],
            self.health,
            self.hunger,
            if (self.creative) "creative" else "survival",
            self.selected + 1,
            self.digest,
        });
    }
};

fn play(gpa: std.mem.Allocator, io: std.Io, data: []const u8) !Outcome {
    var in: std.Io.Reader = .fixed(data);
    const header = try input.Recording.readHeader(&in);
    var world = try World.init(gpa, io, header.seed);
    defer world.deinit();
    var game = try Game.init(gpa, header.spawn);
    defer game.deinit();
    game.body().* = .init(header.position);
    game.setMode(if (header.creative) .creative else .survival);
    if (header.creative) game.body().setFlying(header.flying);
    game.setPeaceful(header.peaceful);
    game.setDifficulty(header.difficulty);
    game.seedRandom(header.seed);

    var steps: u64 = 0;
    var loaded: ?Area = null;
    while (try input.Step.read(&in)) |step| : (steps += 1) {
        switch (step.kind) {
            .tick => {
                const area = Area.around(
                    game.bodyConst().motion.position,
                    step.area.radius,
                    step.area.min_y,
                    step.area.max_y,
                );
                if (loaded == null or !std.meta.eql(loaded.?, area)) {
                    try area.load(&world);
                    loaded = area;
                }
                const view: Area.View(*World) = .{ .inner = &world, .area = area };
                _ = try game.tick(view, step.tick, step.daylight, physics_dt);
            },
            // the game paused (a menu open), with only settings changing
            .commands_only => _ = try game.applyCommands(step.tick),
        }
    }

    const player = game.bodyConst();
    return .{
        .steps = steps,
        .position = player.motion.position,
        .health = @intCast(game.healthConst().points),
        .hunger = @intCast(game.hungerConst().points),
        .creative = game.seat().mode == .creative,
        .selected = game.seat().inventory.selected,
        .digest = game.digest(),
    };
}
