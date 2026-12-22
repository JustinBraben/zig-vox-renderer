//! `zig build replay -- <file>`: plays input recorded with `--record-input=<file>`
//! again, without a window or a GPU, and prints how the game ends up. It plays it twice
//! and says whether both came out the same, which they should: the game only changes
//! through `Game.tick` (game/input.zig).
//!
//! The world is generated from the recording's seed on this thread, the chunks around
//! the player before each step, always in the same order. The game played live loaded
//! its chunks on worker threads instead, so where the player went near terrain that
//! wasn't loaded yet, the replay can differ from what was played (see the README TODO).

const std = @import("std");
const World = @import("world.zig").World;
const Chunk = @import("world.zig").Chunk;
const Game = @import("game.zig").Game;
const input = @import("game.zig").input;

const physics_dt = 1.0 / 60.0;
/// chunks loaded around the player's, sideways
const load_radius = 2;
/// and up and down
const load_height = 1;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 2) {
        std.debug.print("usage: zig build replay -- <file recorded with --record-input>\n", .{});
        return error.BadArgument;
    }
    const data = try std.Io.Dir.cwd().readFileAlloc(io, args[1], gpa, .limited(1 << 30));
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
    /// a hash of the inventory, the random state, and the shades and items about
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
    var loaded_around: ?Chunk.Pos = null;
    while (try input.Step.read(&in)) |step| : (steps += 1) {
        const p = game.bodyConst().motion.position;
        const at = Chunk.Pos.fromBlock(
            @intFromFloat(@floor(p[0])),
            @intFromFloat(@floor(p[1])),
            @intFromFloat(@floor(p[2])),
        );
        if (loaded_around == null or !std.meta.eql(loaded_around.?, at)) {
            try loadAround(&world, at);
            loaded_around = at;
        }
        switch (step.kind) {
            .tick => _ = try game.tick(&world, step.tick, step.daylight, physics_dt),
            // the game paused (a menu open), with only settings changing
            .commands_only => _ = try game.applyCommands(step.tick),
        }
    }

    var hash: std.hash.Wyhash = .init(0);
    for (game.inventory.slots ++ game.inventory.armor) |slot| {
        hash.update(std.mem.asBytes(&@backingInt(slot.item)));
        hash.update(std.mem.asBytes(&slot.count));
        hash.update(std.mem.asBytes(&slot.durability));
    }
    const random = game.randomState();
    hash.update(std.mem.sliceAsBytes(&random.game));
    hash.update(std.mem.sliceAsBytes(&random.mobs));
    const alive: u64 = game.registry.alive();
    hash.update(std.mem.asBytes(&alive));
    const player = game.bodyConst();
    return .{
        .steps = steps,
        .position = player.motion.position,
        .health = @intCast(game.healthConst().points),
        .hunger = @intCast(game.hungerConst().points),
        .creative = game.mode == .creative,
        .selected = game.inventory.selected,
        .digest = hash.final(),
    };
}

/// Generates the chunks around `center` that aren't yet, in a fixed order.
fn loadAround(world: *World, center: Chunk.Pos) !void {
    var dy: i32 = -load_height;
    while (dy <= load_height) : (dy += 1) {
        var dz: i32 = -load_radius;
        while (dz <= load_radius) : (dz += 1) {
            var dx: i32 = -load_radius;
            while (dx <= load_radius) : (dx += 1) {
                const pos = center.offset(dx, dy, dz);
                if (world.chunks.contains(pos)) continue;
                try world.generateChunk(pos);
            }
        }
    }
}
