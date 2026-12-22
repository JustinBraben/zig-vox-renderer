//! A joined player's physics steps over the network: the client keeps the ones the host
//! hasn't had yet (`Outbox`) and sends them all, every frame, so a lost packet costs
//! nothing; the host moves a body by them (`Body`), the way `Game.tick` moves the
//! player's own.
//!
//! Only the body moves on the host: its inventory, health and hunger stay the player's
//! own, and of the commands only those that move it (teleport, flying, the mode) count.
//! Where the host's body and the player's own part (a step lost beyond the outbox, a
//! respawn, a block edit not heard yet), the host takes the player's word, until
//! the client predicts and corrects.

const std = @import("std");
const Player = @import("../Player.zig");
const input = @import("../game/input.zig");
const TickInput = input.TickInput;
const Kind = input.Step.Kind;
const protocol = @import("protocol.zig");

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

/// A joined player's body on the host, moved by their steps.
pub const Body = struct {
    player: Player,
    /// the last step moved by; null before the first `Inputs`
    applied: ?u32 = null,
    /// whether they may fly, as their mode commands say
    creative: bool,
    /// where they looked in the last step, in degrees
    yaw: f32 = 0,
    pitch: f32 = 0,

    /// how far (blocks) the host's body may stray from where the player says they are
    /// before it takes their word
    pub const resync_distance = 1.0;

    pub fn init(creative: bool) Body {
        return .{ .player = .init(.{ 0, 0, 0 }), .creative = creative };
    }

    /// Where the body is and looks, for the others.
    pub fn pose(self: *const Body) protocol.Pose {
        return .{
            .pos = self.player.motion.position,
            .yaw = self.yaw,
            .pitch = self.pitch,
            .flying = self.player.flying,
        };
    }

    pub const Result = enum {
        /// moved by the new steps, and where the player says
        moved,
        /// moved, then put where the player says, the two having parted
        resynced,
        /// nothing new
        stale,
    };

    /// Moves the body by the steps of `inputs` it hasn't had, in `world`
    /// (`isSolid`, `isWater`), `seconds` each. The first time, or with steps
    /// missing, it starts where the player says.
    pub fn apply(
        self: *Body,
        world: anytype,
        inputs: protocol.Inputs,
        seconds: f64,
    ) error{BadSteps}!Result {
        if (self.applied) |done| if (inputs.last <= done) return .stale;
        // the steps in the message, then the first new one among them
        var count: u32 = 0;
        {
            var r: std.Io.Reader = .fixed(inputs.steps);
            while (try nextStep(&r)) |read| {
                count += 1;
                self.yaw = read.tick.yaw;
                self.pitch = read.tick.pitch;
            }
        }
        if (count == 0 or count > inputs.last) return error.BadSteps;
        const first = inputs.last - count + 1;
        const done = self.applied orelse {
            self.place(inputs);
            return .resynced;
        };
        if (first - 1 > done) {
            // some were lost for good
            self.place(inputs);
            return .resynced;
        }
        var r: std.Io.Reader = .fixed(inputs.steps);
        var number = first;
        while (try nextStep(&r)) |read| : (number += 1) {
            if (number <= done) continue;
            self.step(world, read.kind, read.tick, seconds);
        }
        self.applied = inputs.last;
        const d = self.player.motion.position - @as(@Vector(3, f64), inputs.pos);
        if (@sqrt(@reduce(.Add, d * d)) > resync_distance or self.player.flying != inputs.flying) {
            self.place(inputs);
            return .resynced;
        }
        return .moved;
    }

    /// One step, as `Game.tick` moves the player: the commands that move the body,
    /// then, for a step that isn't commands only, the movement.
    pub fn step(
        self: *Body,
        world: anytype,
        kind: Kind,
        tick: TickInput,
        seconds: f64,
    ) void {
        const player = &self.player;
        for (tick.commands()) |command| switch (command) {
            .toggle_fly => if (self.creative) player.setFlying(!player.flying),
            .set_flying => |on| if (self.creative) player.setFlying(on),
            .set_mode => |mode| {
                self.creative = mode == .creative;
                if (!self.creative) player.setFlying(false);
            },
            .teleport => |to| {
                const flying = player.flying;
                player.* = .init(to);
                player.setFlying(flying);
            },
            else => {},
        };
        if (kind == .tick) player.step(world, tick.move, tick.yaw, tick.pitch, seconds);
    }

    fn place(self: *Body, inputs: protocol.Inputs) void {
        self.player = .init(inputs.pos);
        self.player.setFlying(inputs.flying);
        self.applied = inputs.last;
    }
};

const StepRead = struct { kind: Kind, tick: TickInput };

fn nextStep(r: *std.Io.Reader) error{BadSteps}!?StepRead {
    const kind_byte = r.takeByte() catch return null;
    const kind = std.enums.fromInt(Kind, kind_byte) orelse return error.BadSteps;
    const tick = (TickInput.read(r) catch return error.BadSteps) orelse return error.BadSteps;
    return .{ .kind = kind, .tick = tick };
}

const testing = std.testing;

/// Flat ground: stone below y 0.
const Flat = struct {
    pub fn isSolid(_: Flat, _: i32, y: i32, _: i32) bool {
        return y < 0;
    }
    pub fn isWater(_: Flat, _: i32, _: i32, _: i32) bool {
        return false;
    }
};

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

test "the host's body moves as the player's own, from the steps it hasn't had" {
    var own = Player.init(.{ 0.5, 0, 0.5 });
    var out: Outbox = .{};
    var body: Body = .init(false);
    // the first message places it, at rest as the player is
    out.add(.commands_only, .{});
    var inputs: protocol.Inputs = .{
        .last = out.last,
        .steps = out.pending(),
        .pos = own.motion.position,
        .flying = false,
    };
    try testing.expectEqual(.resynced, try body.apply(Flat{}, inputs, dt));
    // then, with some messages lost (and nothing acked), every step still arrives
    for (0..40) |i| {
        const yaw: f32 = @floatFromInt(i * 3);
        out.add(.tick, walk(yaw));
        own.step(Flat{}, walk(yaw).move, yaw, 0, dt);
        if (i % 3 != 0) continue;
        inputs = .{
            .last = out.last,
            .steps = out.pending(),
            .pos = own.motion.position,
            .flying = false,
        };
        try testing.expectEqual(.moved, try body.apply(Flat{}, inputs, dt));
        out.ack(body.applied.?);
    }
    try testing.expectEqual(own.motion.position, body.player.motion.position);
    // a message heard again moves nothing
    try testing.expectEqual(.stale, try body.apply(Flat{}, inputs, dt));
}

test "the host's body takes the player's word once they part, and obeys mode commands" {
    var body: Body = .init(false);
    var out: Outbox = .{};
    out.add(.tick, .{});
    _ = try body.apply(Flat{}, .{
        .last = 1,
        .steps = out.pending(),
        .pos = .{ 0, 0, 0 },
        .flying = false,
    }, dt);
    out.ack(1);

    // survival: flying is refused, until the mode changes
    var fly: TickInput = .{};
    _ = fly.add(.toggle_fly);
    body.step(Flat{}, .commands_only, fly, dt);
    try testing.expect(!body.player.flying);
    var creative: TickInput = .{};
    _ = creative.add(.{ .set_mode = .creative });
    _ = creative.add(.toggle_fly);
    body.step(Flat{}, .commands_only, creative, dt);
    try testing.expect(body.player.flying);

    // the player says they're far off (respawned, say): the host goes with it
    out.add(.tick, .{});
    const result = try body.apply(Flat{}, .{
        .last = out.last,
        .steps = out.pending(),
        .pos = .{ 40, 5, 40 },
        .flying = false,
    }, dt);
    try testing.expectEqual(.resynced, result);
    try testing.expectEqual(@Vector(3, f64){ 40, 5, 40 }, body.player.motion.position);

    // steps that don't read are refused
    try testing.expectError(error.BadSteps, body.apply(Flat{}, .{
        .last = 9,
        .steps = "\x07",
        .pos = .{ 0, 0, 0 },
        .flying = false,
    }, dt));
}
