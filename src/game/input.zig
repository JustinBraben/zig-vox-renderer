//! The player's input as the game sees it: one `TickInput` per fixed physics step,
//! with what is held down, where the player looks and the one-off `Command`s
//! (presses) that land on that step.
//!
//! The App turns SDL events into `Command`s and pushes them on an `ActionQueue`; each
//! physics step takes what is queued into its `TickInput` and gives that to
//! `Game.tick`. Since the game only changes through `Game.tick`, the same world, seed
//! and `TickInput`s give the same game, whatever the frame rate: what the recorded
//! input files (`Recording`) and the tests rely on.
//!
//! Nothing here touches SDL.
//!
//! Recorded input file (`--record-input`, played back by `zig build replay`), little
//! endian: "VOXI", u32 version, u64 world seed, the player's start: f64 x, y, z, the
//! spawn point's f64 x, y, z, u8 creative, flying, peaceful, difficulty; then per step: f32
//! daylight, then the `TickInput`: f32 forward, right, up, fly speed, yaw, pitch, u8
//! flags (1 jump, 2 sprint), u8 command count, then per command u8 tag, u8 payload.

const std = @import("std");
const Player = @import("../Player.zig");
const Mode = @import("Game.zig").Mode;
const Difficulty = @import("Game.zig").Difficulty;

/// A one-off action, done on the step it lands on.
pub const Command = union(enum) {
    /// the break button went down: creative breaks at once, survival starts digging
    break_start,
    /// the break button came up: survival stops digging
    break_stop,
    /// right click: open, eat, wear or place
    place,
    /// creative's pick block
    pick,
    /// throw one of the selected item
    throw,
    /// a hotbar slot, 0-based
    select_slot: u8,
    /// the mouse wheel: +1 the next slot, -1 the previous one
    scroll: i8,
    open_inventory,
    /// creative only; survival ignores it
    toggle_fly,
    set_mode: Mode,
    set_peaceful: bool,

    pub const Tag = std.meta.Tag(Command);

    fn payload(self: Command) u8 {
        return switch (self) {
            .select_slot => |slot| slot,
            .scroll => |dir| @bitCast(dir),
            .set_mode => |mode| @backingInt(mode),
            .set_peaceful => |on| @intFromBool(on),
            else => 0,
        };
    }

    fn fromParts(tag: u8, value: u8) error{BadCommand}!Command {
        const t = std.enums.fromInt(Tag, tag) orelse return error.BadCommand;
        return switch (t) {
            .break_start => .break_start,
            .break_stop => .break_stop,
            .place => .place,
            .pick => .pick,
            .throw => .throw,
            .select_slot => .{ .select_slot = value },
            .scroll => .{ .scroll = @bitCast(value) },
            .open_inventory => .open_inventory,
            .toggle_fly => .toggle_fly,
            .set_mode => .{ .set_mode = std.enums.fromInt(Mode, value) orelse return error.BadCommand },
            .set_peaceful => .{ .set_peaceful = value != 0 },
        };
    }
};

/// Everything the player does in one physics step.
pub const TickInput = struct {
    /// the most commands one step takes; more wait for the next step
    pub const max_commands = 8;

    /// what is held down: moving, jumping, sprinting
    move: Player.Input = .{},
    /// where the player looks, in degrees, as `Camera`
    yaw: f32 = 0,
    pitch: f32 = 0,
    command_buf: [max_commands]Command = undefined,
    command_count: u8 = 0,

    pub fn commands(self: *const TickInput) []const Command {
        return self.command_buf[0..self.command_count];
    }

    /// Adds `command`; false (and left out) when the step is full.
    pub fn add(self: *TickInput, command: Command) bool {
        if (self.command_count == max_commands) return false;
        self.command_buf[self.command_count] = command;
        self.command_count += 1;
        return true;
    }

    pub fn eql(a: TickInput, b: TickInput) bool {
        if (!std.meta.eql(a.move, b.move) or a.yaw != b.yaw or a.pitch != b.pitch) return false;
        if (a.command_count != b.command_count) return false;
        for (a.commands(), b.commands()) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    /// The most bytes `write` writes.
    pub const max_size = 6 * 4 + 1 + 1 + 2 * max_commands;

    pub fn write(self: *const TickInput, out: *std.Io.Writer) std.Io.Writer.Error!void {
        for ([_]f32{
            self.move.forward,
            self.move.right,
            self.move.up,
            self.move.fly_speed,
            self.yaw,
            self.pitch,
        }) |v| try out.writeInt(u32, @bitCast(v), .little);
        const flags = @as(u8, @intFromBool(self.move.jump)) | @as(u8, @intFromBool(self.move.sprint)) << 1;
        try out.writeByte(flags);
        try out.writeByte(self.command_count);
        for (self.commands()) |command| {
            try out.writeByte(@backingInt(@as(Command.Tag, command)));
            try out.writeByte(command.payload());
        }
    }

    /// The next step from `in`, or null at the end of the input.
    pub fn read(in: *std.Io.Reader) error{ ReadFailed, BadCommand, EndOfStream }!?TickInput {
        var floats: [6]f32 = undefined;
        for (&floats, 0..) |*v, i| {
            const bits = in.takeInt(u32, .little) catch |err| switch (err) {
                // a file cut off between steps ends there
                error.EndOfStream => if (i == 0) return null else return error.EndOfStream,
                error.ReadFailed => return error.ReadFailed,
            };
            v.* = @bitCast(bits);
        }
        const flags = try in.takeByte();
        const count = try in.takeByte();
        if (count > max_commands) return error.BadCommand;
        var tick: TickInput = .{
            .move = .{
                .forward = floats[0],
                .right = floats[1],
                .up = floats[2],
                .fly_speed = floats[3],
                .jump = flags & 1 != 0,
                .sprint = flags & 2 != 0,
            },
            .yaw = floats[4],
            .pitch = floats[5],
        };
        for (0..count) |_| {
            const tag = try in.takeByte();
            const value = try in.takeByte();
            _ = tick.add(try Command.fromParts(tag, value));
        }
        return tick;
    }
};

/// The commands waiting for the next physics step, oldest first.
pub const ActionQueue = struct {
    pub const capacity = 64;

    buf: [capacity]Command = undefined,
    head: usize = 0,
    len: usize = 0,

    /// Adds `command` at the back; false (and left out) when the queue is full.
    pub fn push(self: *ActionQueue, command: Command) bool {
        if (self.len == capacity) return false;
        self.buf[(self.head + self.len) % capacity] = command;
        self.len += 1;
        return true;
    }

    /// The oldest command, taken off the queue.
    pub fn pop(self: *ActionQueue) ?Command {
        if (self.len == 0) return null;
        const command = self.buf[self.head];
        self.head = (self.head + 1) % capacity;
        self.len -= 1;
        return command;
    }

    /// Moves the oldest commands into `tick`, as many as it has room for.
    pub fn drainInto(self: *ActionQueue, tick: *TickInput) void {
        while (self.len > 0 and tick.command_count < TickInput.max_commands) {
            _ = tick.add(self.pop().?);
        }
    }

    /// Whether a command of this kind is waiting.
    pub fn has(self: *const ActionQueue, tag: Command.Tag) bool {
        for (0..self.len) |i| {
            if (self.buf[(self.head + i) % capacity] == tag) return true;
        }
        return false;
    }

    pub fn clear(self: *ActionQueue) void {
        self.head = 0;
        self.len = 0;
    }
};

/// The recorded input file's header: the world, fresh from its seed, and how the
/// player starts in it.
pub const Recording = struct {
    pub const magic = "VOXI";
    pub const version = 1;

    /// the world the input was played in
    seed: u64,
    /// the player's feet on the first step
    position: [3]f64,
    /// where the player comes back after dying
    spawn: [3]f64,
    creative: bool,
    flying: bool,
    peaceful: bool,
    difficulty: Difficulty,

    pub fn writeHeader(self: Recording, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeAll(magic);
        try out.writeInt(u32, version, .little);
        try out.writeInt(u64, self.seed, .little);
        for (self.position ++ self.spawn) |v| try out.writeInt(u64, @bitCast(v), .little);
        try out.writeByte(@intFromBool(self.creative));
        try out.writeByte(@intFromBool(self.flying));
        try out.writeByte(@intFromBool(self.peaceful));
        try out.writeByte(@backingInt(self.difficulty));
    }

    pub fn readHeader(in: *std.Io.Reader) error{
        ReadFailed,
        EndOfStream,
        BadMagic,
        UnsupportedVersion,
        BadDifficulty,
    }!Recording {
        if (!std.mem.eql(u8, try in.takeArray(magic.len), magic)) return error.BadMagic;
        if (try in.takeInt(u32, .little) != version) return error.UnsupportedVersion;
        var self: Recording = undefined;
        self.seed = try in.takeInt(u64, .little);
        for (&self.position) |*v| v.* = @bitCast(try in.takeInt(u64, .little));
        for (&self.spawn) |*v| v.* = @bitCast(try in.takeInt(u64, .little));
        self.creative = try in.takeByte() != 0;
        self.flying = try in.takeByte() != 0;
        self.peaceful = try in.takeByte() != 0;
        self.difficulty = std.enums.fromInt(Difficulty, try in.takeByte()) orelse
            return error.BadDifficulty;
        return self;
    }
};

/// One recorded physics step: the player's input, and the daylight the shades saw.
pub const Step = struct {
    daylight: f32,
    tick: TickInput,

    pub fn write(self: *const Step, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeInt(u32, @bitCast(self.daylight), .little);
        try self.tick.write(out);
    }

    /// The next step from `in`, or null at the end of the input.
    pub fn read(in: *std.Io.Reader) error{ ReadFailed, BadCommand, EndOfStream }!?Step {
        const bits = in.takeInt(u32, .little) catch |err| switch (err) {
            // a file cut off between steps ends there
            error.EndOfStream => return null,
            error.ReadFailed => return error.ReadFailed,
        };
        const tick = try TickInput.read(in) orelse return error.EndOfStream;
        return .{ .daylight = @bitCast(bits), .tick = tick };
    }
};

const testing = std.testing;

test "the queue gives commands back in order and refuses more than it holds" {
    var queue: ActionQueue = .{};
    try testing.expect(queue.push(.place));
    try testing.expect(queue.push(.{ .select_slot = 3 }));
    try testing.expectEqual(Command.place, queue.pop().?);
    try testing.expectEqual(Command{ .select_slot = 3 }, queue.pop().?);
    try testing.expectEqual(null, queue.pop());
    try testing.expect(!queue.has(.break_stop));

    // wrapping around the end of the buffer
    for (0..ActionQueue.capacity) |i| try testing.expect(queue.push(.{ .select_slot = @intCast(i % 9) }));
    try testing.expect(!queue.push(.throw));
    try testing.expect(queue.has(.select_slot));
    try testing.expect(!queue.has(.throw));
    for (0..ActionQueue.capacity) |i| {
        try testing.expectEqual(Command{ .select_slot = @intCast(i % 9) }, queue.pop().?);
    }
    try testing.expectEqual(null, queue.pop());
}

test "each step takes at most max_commands, the rest wait for the next" {
    var queue: ActionQueue = .{};
    const n = TickInput.max_commands + 3;
    for (0..n) |i| try testing.expect(queue.push(.{ .scroll = @intCast(i) }));
    var first: TickInput = .{};
    queue.drainInto(&first);
    try testing.expectEqual(TickInput.max_commands, first.commands().len);
    try testing.expectEqual(Command{ .scroll = 0 }, first.commands()[0]);
    var second: TickInput = .{};
    queue.drainInto(&second);
    try testing.expectEqual(3, second.commands().len);
    try testing.expectEqual(Command{ .scroll = TickInput.max_commands }, second.commands()[0]);
    var third: TickInput = .{};
    queue.drainInto(&third);
    try testing.expectEqual(0, third.commands().len);
}

test "recorded steps read back the same" {
    var buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    const header: Recording = .{
        .seed = 0xfeed,
        .position = .{ 1.5, 70, -2.5 },
        .spawn = .{ 0.5, 64, 0.5 },
        .creative = true,
        .flying = true,
        .peaceful = true,
        .difficulty = .hard,
    };
    try header.writeHeader(&out);
    var a: TickInput = .{
        .move = .{ .forward = 1, .right = -1, .jump = true, .sprint = true, .fly_speed = 10 },
        .yaw = 123.5,
        .pitch = -20,
    };
    _ = a.add(.break_start);
    _ = a.add(.{ .scroll = -1 });
    _ = a.add(.{ .set_mode = .creative });
    _ = a.add(.{ .set_peaceful = true });
    const b: TickInput = .{ .yaw = 1, .pitch = 2 };
    try (Step{ .daylight = 0.25, .tick = a }).write(&out);
    try (Step{ .daylight = 1, .tick = b }).write(&out);

    var in: std.Io.Reader = .fixed(out.buffered());
    try testing.expectEqual(header, try Recording.readHeader(&in));
    const first = (try Step.read(&in)).?;
    try testing.expectEqual(0.25, first.daylight);
    try testing.expect(first.tick.eql(a));
    try testing.expect((try Step.read(&in)).?.tick.eql(b));
    try testing.expectEqual(null, try Step.read(&in));
}

test "a damaged recording is an error" {
    var bad_magic: std.Io.Reader = .fixed("VOXX\x01\x00\x00\x00");
    try testing.expectError(error.BadMagic, Recording.readHeader(&bad_magic));
    var buf: [TickInput.max_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    var tick: TickInput = .{};
    _ = tick.add(.place);
    try tick.write(&out);
    // an unknown command
    buf[out.end - 2] = 0xff;
    var in: std.Io.Reader = .fixed(out.buffered());
    try testing.expectError(error.BadCommand, TickInput.read(&in));
    // cut off in the middle of a step
    var cut: std.Io.Reader = .fixed(buf[0..5]);
    try testing.expectError(error.EndOfStream, TickInput.read(&cut));
}
