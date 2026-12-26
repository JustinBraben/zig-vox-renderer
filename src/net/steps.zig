//! A joined player's physics steps over the network: the client keeps the ones the host
//! hasn't had yet (`Outbox`) and sends them all, every frame, so a lost packet costs
//! nothing; the host runs the new ones (`Inbox`) through `Game.tickPlayer` for that
//! player's entity, so it moves them, digs, places and fills their inventory the way
//! `Game.tick` does the local player's.
//!
//! The host's game is the one that counts. The client predicts: it runs its own steps
//! at once (`Game.predict`, movement and the inventory only), and when the host says
//! where they are after a step (`protocol.You`), it starts from there and runs the steps
//! the host hasn't had again (`Outbox.steps`). Steps the host never got (lost beyond
//! the outbox) are skipped there, and so undone here.

const std = @import("std");
const input = @import("../game/input.zig");
const TickInput = input.TickInput;
const Kind = input.Step.Kind;
const protocol = @import("protocol.zig");
const Game = @import("../game/Game.zig");
const entities = @import("../game/entities.zig");
const Entity = entities.Entity;
const World = @import("../world.zig").World;
const Area = @import("../world.zig").Area;
const BlockId = @import("../world.zig").BlockId;

const log = std.log.scoped(.net);

/// The steps not yet heard of by the host, oldest first, encoded as `Inputs.steps` has
/// them.
pub const Outbox = struct {
    /// the number of the newest step added; 0 before the first
    last: u32 = 0,
    /// the last step the host said it has
    acked: u32 = 0,
    /// each step's length in `bytes`, from step `last - lens.len + 1`
    lens: [capacity]u16 = undefined,
    len_count: usize = 0,
    bytes: [protocol.max_inputs_len]u8 = undefined,
    byte_count: usize = 0,

    /// half a second of steps at 60 a second; older ones the host misses are lost
    pub const capacity = 30;

    /// Adds the next step, dropping the oldest if it's full.
    pub fn add(self: *Outbox, kind: Kind, tick: TickInput) void {
        var buf: [1 + TickInput.max_size]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        w.writeByte(@backingInt(kind)) catch unreachable;
        tick.write(&w) catch unreachable;
        const step = w.buffered();
        while (self.len_count == capacity or self.byte_count + step.len > self.bytes.len) {
            self.dropOldest();
        }
        @memcpy(self.bytes[self.byte_count..][0..step.len], step);
        self.byte_count += step.len;
        self.lens[self.len_count] = @intCast(step.len);
        self.len_count += 1;
        self.last += 1;
    }

    /// The host has every step up to `step`: those needn't go again.
    pub fn ack(self: *Outbox, step: u32) void {
        if (step <= self.acked or step > self.last) return;
        self.acked = step;
        while (self.len_count > 0 and self.first() <= step) self.dropOldest();
    }

    /// The steps to send, as `Inputs.steps`; the last is step `last`.
    pub fn pending(self: *const Outbox) []const u8 {
        return self.bytes[0..self.byte_count];
    }

    /// The steps held, oldest first: those the host hasn't said it has.
    pub fn steps(self: *const Outbox) Iterator {
        return .{ .reader = .fixed(self.pending()) };
    }

    pub const Iterator = struct {
        reader: std.Io.Reader,

        pub fn next(self: *Iterator) ?StepRead {
            // written by `add`, so they read
            return nextStep(&self.reader) catch unreachable;
        }
    };

    /// The number of the oldest step held.
    fn first(self: *const Outbox) u32 {
        return self.last + 1 - @as(u32, @intCast(self.len_count));
    }

    fn dropOldest(self: *Outbox) void {
        const len = self.lens[0];
        std.mem.copyForwards(
            u8,
            self.bytes[0 .. self.byte_count - len],
            self.bytes[len..self.byte_count],
        );
        self.byte_count -= len;
        std.mem.copyForwards(u16, self.lens[0 .. self.len_count - 1], self.lens[1..self.len_count]);
        self.len_count -= 1;
    }
};

/// how long a step is, in seconds: App's `physics_dt`
pub const dt = 1.0 / 60.0;

/// The host's side of a joined player's steps: which it has run.
pub const Inbox = struct {
    /// the last step run; null before the first `Inputs`
    applied: ?u32 = null,

    /// The steps of `inputs` not run yet, oldest first, as an iterator of `StepRead`s;
    /// counts them as run. With some lost before them for good, from the first in
    /// `inputs`.
    pub fn fresh(self: *Inbox, inputs: protocol.Inputs) error{BadSteps}!Fresh {
        if (self.applied) |done| if (inputs.last <= done) return .{ .reader = .fixed(""), .skip = 0 };
        var count: u32 = 0;
        {
            var r: std.Io.Reader = .fixed(inputs.steps);
            while (try nextStep(&r)) |_| count += 1;
        }
        if (count == 0 or count > inputs.last) return error.BadSteps;
        const first = inputs.last - count + 1;
        const done = self.applied orelse first - 1;
        self.applied = inputs.last;
        return .{
            .reader = .fixed(inputs.steps),
            .skip = if (done >= first) done - first + 1 else 0,
        };
    }

    pub const Fresh = struct {
        reader: std.Io.Reader,
        /// steps at the start that were run before
        skip: u32,

        pub fn next(self: *Fresh) ?StepRead {
            while (true) {
                // `fresh` read them all once already
                const read = (nextStep(&self.reader) catch unreachable) orelse return null;
                if (self.skip > 0) {
                    self.skip -= 1;
                    continue;
                }
                return read;
            }
        }
    };
};

/// `world`, with every block set through it added to `edits`, for the other players.
pub fn EditLog(comptime Inner: type) type {
    return struct {
        world: Inner,
        edits: *std.ArrayList(protocol.Edit),
        /// for `edits` past its capacity; null to drop them (logged)
        gpa: ?std.mem.Allocator = null,

        const Self = @This();

        pub fn getBlock(self: Self, x: i32, y: i32, z: i32) ?BlockId {
            return self.world.getBlock(x, y, z);
        }

        pub fn getLight(self: Self, x: i32, y: i32, z: i32) ?u8 {
            return self.world.getLight(x, y, z);
        }

        pub fn isSolid(self: Self, x: i32, y: i32, z: i32) bool {
            return self.world.isSolid(x, y, z);
        }

        pub fn solidWidth(self: Self, x: i32, y: i32, z: i32) f32 {
            return self.world.solidWidth(x, y, z);
        }

        pub fn isWater(self: Self, x: i32, y: i32, z: i32) bool {
            return self.world.isWater(x, y, z);
        }

        pub fn generatedBlock(self: Self, x: i32, y: i32, z: i32) BlockId {
            return self.world.generatedBlock(x, y, z);
        }

        pub fn setBlock(self: Self, x: i32, y: i32, z: i32, block: BlockId) !void {
            try self.world.setBlock(x, y, z, block);
            const edit: protocol.Edit = .{ .at = .{ x, y, z }, .id = block };
            if (self.gpa) |gpa| return self.edits.append(gpa, edit);
            self.edits.appendBounded(edit) catch {
                log.warn("too many block edits in one frame; the other players miss some", .{});
            };
        }
    };
}

/// The chunk columns around a joined player that the host must have to run their step;
/// smaller than the local player's, since the host loads around itself.
pub const remote_radius = 1;

/// The area a joined player's step at `feet` sees, on the host and as they predict it.
pub fn areaAround(feet: @Vector(3, f64), size: input.Step.AreaSize) Area {
    return Area.around(feet, @min(size.radius, remote_radius), size.min_y, size.max_y);
}

/// Runs one of player `who`'s steps in `game`, in `world` (a `*World`): through
/// `Game.tickPlayer` once the area around them is loaded, only its commands until then.
/// The blocks it sets go in `edits` (allocated with `gpa`).
pub fn run(
    game: *Game,
    world: *World,
    who: Entity,
    read: StepRead,
    area_size: input.Step.AreaSize,
    gpa: std.mem.Allocator,
    edits: *std.ArrayList(protocol.Edit),
) !Game.TickEvents {
    const area = areaAround(game.registry.get(entities.Body, who).motion.position, area_size);
    if (read.kind == .commands_only or !area.loaded(world)) {
        const presses = try game.commandsFor(who, read.tick);
        return .{ .closed_screen = presses.closed_screen };
    }
    const logged: EditLog(*World) = .{ .world = world, .edits = edits, .gpa = gpa };
    const view: Area.View(EditLog(*World)) = .{ .inner = logged, .area = area };
    return game.tickPlayer(view, who, read.tick, dt);
}

/// A joined player runs one of their own steps in `game`, in `world` (a `*World`), as
/// the host will (`run`): through `Game.predict`, for the area the host sees.
pub fn predict(
    game: *Game,
    world: *World,
    read: StepRead,
    area_size: input.Step.AreaSize,
) !void {
    const area = areaAround(game.bodyConst().motion.position, area_size);
    const kind: Kind = if (area.loaded(world)) read.kind else .commands_only;
    const view: Area.View(*World) = .{ .inner = world, .area = area };
    try game.predict(view, kind, read.tick, dt);
}

pub const StepRead = struct { kind: Kind, tick: TickInput };

fn nextStep(r: *std.Io.Reader) error{BadSteps}!?StepRead {
    const kind_byte = r.takeByte() catch return null;
    const kind = std.enums.fromInt(Kind, kind_byte) orelse return error.BadSteps;
    const tick = (TickInput.read(r) catch return error.BadSteps) orelse return error.BadSteps;
    return .{ .kind = kind, .tick = tick };
}

const testing = std.testing;

fn walk(yaw: f32) TickInput {
    return .{ .move = .{ .forward = 1 }, .yaw = yaw };
}

test "the outbox keeps what the host hasn't had, and drops the oldest when full" {
    var out: Outbox = .{};
    for (0..5) |i| out.add(.tick, walk(@floatFromInt(i)));
    try testing.expectEqual(5, out.last);
    out.ack(3);
    // steps 4 and 5 are left
    var r: std.Io.Reader = .fixed(out.pending());
    try testing.expectEqual(3, (try nextStep(&r)).?.tick.yaw);
    try testing.expectEqual(4, (try nextStep(&r)).?.tick.yaw);
    try testing.expectEqual(null, try nextStep(&r));
    // an old or impossible ack changes nothing
    out.ack(2);
    out.ack(99);
    try testing.expectEqual(2, out.len_count);
    for (0..Outbox.capacity * 2) |_| out.add(.tick, walk(0));
    try testing.expectEqual(Outbox.capacity, out.len_count);
    try testing.expect(out.pending().len <= protocol.max_inputs_len);
}

test "the inbox runs each step once, and skips what was lost" {
    var out: Outbox = .{};
    var inbox: Inbox = .{};
    for (0..3) |i| out.add(.tick, walk(@floatFromInt(i)));
    var fresh = try inbox.fresh(.{ .last = out.last, .steps = out.pending() });
    try testing.expectEqual(0, fresh.next().?.tick.yaw);
    try testing.expectEqual(1, fresh.next().?.tick.yaw);
    try testing.expectEqual(2, fresh.next().?.tick.yaw);
    try testing.expectEqual(null, fresh.next());
    // the same again, and one more: only the new one
    out.add(.tick, walk(3));
    fresh = try inbox.fresh(.{ .last = out.last, .steps = out.pending() });
    try testing.expectEqual(3, fresh.next().?.tick.yaw);
    try testing.expectEqual(null, fresh.next());
    fresh = try inbox.fresh(.{ .last = out.last, .steps = out.pending() });
    try testing.expectEqual(null, fresh.next());
    // acked, then steps 5 and 6 lost, and only 7 heard
    out.ack(4);
    for (4..7) |i| out.add(.tick, walk(@floatFromInt(i)));
    out.ack(6);
    fresh = try inbox.fresh(.{ .last = out.last, .steps = out.pending() });
    try testing.expectEqual(6, fresh.next().?.tick.yaw);
    try testing.expectEqual(null, fresh.next());
    try testing.expectEqual(7, inbox.applied.?);
    // steps that don't read are refused
    try testing.expectError(error.BadSteps, inbox.fresh(.{ .last = 9, .steps = "\x07" }));
}

test "the outbox gives back the steps held, for the client to run again" {
    var out: Outbox = .{};
    for (0..4) |i| out.add(.tick, walk(@floatFromInt(i)));
    out.ack(2);
    var it = out.steps();
    try testing.expectEqual(2, it.next().?.tick.yaw);
    try testing.expectEqual(3, it.next().?.tick.yaw);
    try testing.expectEqual(null, it.next());
}
