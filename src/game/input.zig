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
//! spawn point's f64 x, y, z, u8 creative, flying, peaceful, difficulty. Then per step:
//! u8 kind (0 a physics step, 1 commands only), f32 daylight, the area seen: u8 radius,
//! i8 lowest and highest chunk layer; then the `TickInput`: f32 forward, right, up, fly
//! speed, yaw, pitch, u8 flags (1 jump, 2 sprint), u8 command count, then per command a
//! u8 tag and its payload (`Command.write`).

const std = @import("std");
const Player = @import("../Player.zig");
const Mode = @import("Game.zig").Mode;
const Difficulty = @import("Game.zig").Difficulty;
const SlotRef = @import("Game.zig").SlotRef;
const Inventory = @import("Inventory.zig");
const ItemId = @import("item.zig").ItemId;
const Entity = @import("entities.zig").Entity;
const Job = @import("Villagers.zig").Job;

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
    /// a click in the open screen, on the slot under the mouse (`Game.clickSlot`)
    click_slot: Click,
    /// closes the open screen (`Game.closeScreen`)
    close_screen,
    /// moves the player's feet there, flying or not as before (a chat command's `/tp`)
    teleport: [3]f64,
    set_difficulty: Difficulty,
    /// creative only; survival ignores it
    set_flying: bool,
    /// the debug window's: one of `item` in hotbar slot `slot`
    set_slot: struct { slot: u8, item: ItemId },
    /// places one of `item`, from anywhere in the inventory, at `cell` (`Game.build`)
    build: Build,
    /// moves up to `count` of `item` from the chest at `cell` into the inventory
    /// (`Game.take`)
    take: Take,
    /// creative only: a villager where the player stands (`/villager`)
    spawn_villager,
    /// moves all of `item` from the inventory into the chest at `cell` (`Game.store`)
    store: Store,
    /// what a villager of a settlement does from now on
    set_job: SetJob,

    pub const Tag = std.meta.Tag(Command);

    pub const Build = struct { cell: [3]i32, item: ItemId };

    pub const Take = struct { cell: [3]i32, item: ItemId, count: u16 };

    pub const Store = struct { cell: [3]i32, item: ItemId };

    pub const SetJob = struct { villager: Entity, job: Job };

    pub const Click = struct {
        slot: SlotRef,
        button: Inventory.Button,
        shift: bool,
    };

    /// The most bytes `write` writes: the tag and the largest payload, `teleport`'s.
    pub const max_size = 1 + 3 * 8;

    fn write(self: Command, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeByte(@backingInt(@as(Tag, self)));
        switch (self) {
            .break_start,
            .break_stop,
            .place,
            .pick,
            .throw,
            .open_inventory,
            .toggle_fly,
            .close_screen,
            .spawn_villager,
            => {},
            .select_slot => |slot| try out.writeByte(slot),
            .scroll => |dir| try out.writeByte(@bitCast(dir)),
            .set_mode => |mode| try out.writeByte(@backingInt(mode)),
            .set_peaceful, .set_flying => |on| try out.writeByte(@intFromBool(on)),
            .set_difficulty => |difficulty| try out.writeByte(@backingInt(difficulty)),
            .click_slot => |click| {
                try out.writeByte(@backingInt(@as(std.meta.Tag(SlotRef), click.slot)));
                const value: u16 = switch (click.slot) {
                    .result => 0,
                    .palette => |id| @backingInt(id),
                    .inventory, .craft, .container, .armor => |i| @intCast(i),
                };
                try out.writeInt(u16, value, .little);
                try out.writeByte(@backingInt(click.button));
                try out.writeByte(@intFromBool(click.shift));
            },
            .teleport => |to| for (to) |v| try out.writeInt(u64, @bitCast(v), .little),
            .set_slot => |set| {
                try out.writeByte(set.slot);
                try out.writeInt(u16, @backingInt(set.item), .little);
            },
            .build => |build| {
                for (build.cell) |v| try out.writeInt(i32, v, .little);
                try out.writeInt(u16, @backingInt(build.item), .little);
            },
            .take => |take| {
                for (take.cell) |v| try out.writeInt(i32, v, .little);
                try out.writeInt(u16, @backingInt(take.item), .little);
                try out.writeInt(u16, take.count, .little);
            },
            .store => |store| {
                for (store.cell) |v| try out.writeInt(i32, v, .little);
                try out.writeInt(u16, @backingInt(store.item), .little);
            },
            .set_job => |set| {
                try out.writeInt(u32, @bitCast(set.villager), .little);
                try out.writeByte(@backingInt(set.job));
            },
        }
    }

    fn read(in: *std.Io.Reader) error{ ReadFailed, BadCommand, EndOfStream }!Command {
        const tag = std.enums.fromInt(Tag, try in.takeByte()) orelse return error.BadCommand;
        return switch (tag) {
            .break_start => .break_start,
            .break_stop => .break_stop,
            .place => .place,
            .pick => .pick,
            .throw => .throw,
            .open_inventory => .open_inventory,
            .toggle_fly => .toggle_fly,
            .close_screen => .close_screen,
            .spawn_villager => .spawn_villager,
            .select_slot => .{ .select_slot = try in.takeByte() },
            .scroll => .{ .scroll = @bitCast(try in.takeByte()) },
            .set_mode => .{ .set_mode = try readEnum(Mode, try in.takeByte()) },
            .set_peaceful => .{ .set_peaceful = try in.takeByte() != 0 },
            .set_flying => .{ .set_flying = try in.takeByte() != 0 },
            .set_difficulty => .{ .set_difficulty = try readEnum(Difficulty, try in.takeByte()) },
            .click_slot => blk: {
                const slot_tag = try readEnum(std.meta.Tag(SlotRef), try in.takeByte());
                const value = try in.takeInt(u16, .little);
                const slot: SlotRef = switch (slot_tag) {
                    .result => .result,
                    .palette => .{ .palette = try readEnum(ItemId, value) },
                    .inventory => .{ .inventory = try below(value, Inventory.size) },
                    .craft => .{ .craft = try below(value, 9) },
                    .armor => .{ .armor = try below(value, @as(Inventory, .{}).armor.len) },
                    // checked against the open container's slots when clicked
                    .container => .{ .container = value },
                };
                break :blk .{ .click_slot = .{
                    .slot = slot,
                    .button = try readEnum(Inventory.Button, try in.takeByte()),
                    .shift = try in.takeByte() != 0,
                } };
            },
            .teleport => blk: {
                var to: [3]f64 = undefined;
                for (&to) |*v| {
                    v.* = @bitCast(try in.takeInt(u64, .little));
                    if (!std.math.isFinite(v.*)) return error.BadCommand;
                }
                break :blk .{ .teleport = to };
            },
            .set_slot => blk: {
                const slot = try in.takeByte();
                if (slot >= Inventory.hotbar) return error.BadCommand;
                break :blk .{ .set_slot = .{
                    .slot = slot,
                    .item = try readEnum(ItemId, try in.takeInt(u16, .little)),
                } };
            },
            .build => blk: {
                var cell: [3]i32 = undefined;
                for (&cell) |*v| {
                    v.* = try in.takeInt(i32, .little);
                    // blocks next to it are looked at too, which must not overflow
                    if (@abs(v.*) > 1 << 30) return error.BadCommand;
                }
                break :blk .{ .build = .{
                    .cell = cell,
                    .item = try readEnum(ItemId, try in.takeInt(u16, .little)),
                } };
            },
            .take => blk: {
                var cell: [3]i32 = undefined;
                for (&cell) |*v| {
                    v.* = try in.takeInt(i32, .little);
                    // blocks next to it are looked at too, which must not overflow
                    if (@abs(v.*) > 1 << 30) return error.BadCommand;
                }
                break :blk .{ .take = .{
                    .cell = cell,
                    .item = try readEnum(ItemId, try in.takeInt(u16, .little)),
                    .count = try in.takeInt(u16, .little),
                } };
            },
            .store => blk: {
                var cell: [3]i32 = undefined;
                for (&cell) |*v| {
                    v.* = try in.takeInt(i32, .little);
                    // blocks next to it are looked at too, which must not overflow
                    if (@abs(v.*) > 1 << 30) return error.BadCommand;
                }
                break :blk .{ .store = .{
                    .cell = cell,
                    .item = try readEnum(ItemId, try in.takeInt(u16, .little)),
                } };
            },
            .set_job => .{ .set_job = .{
                .villager = @bitCast(try in.takeInt(u32, .little)),
                .job = try readEnum(Job, try in.takeByte()),
            } },
        };
    }

    fn readEnum(comptime E: type, value: anytype) error{BadCommand}!E {
        return std.enums.fromInt(E, value) orelse error.BadCommand;
    }

    fn below(value: u16, limit: usize) error{BadCommand}!usize {
        if (value >= limit) return error.BadCommand;
        return value;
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
    pub const max_size = 6 * 4 + 1 + 1 + Command.max_size * max_commands;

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
        for (self.commands()) |command| try command.write(out);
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
        for (0..count) |_| _ = tick.add(try Command.read(in));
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
    /// version 1 had a byte for every command's payload, and no step kinds; version 2 no
    /// step areas; version 3 no `build` command; before version 5, shades went straight
    /// at the player; version 5 no `take` command; before version 7, a chest stayed open
    /// however far the player went; before version 8, no homes stood in the terrain;
    /// before version 9, grass and wheat dropped no seeds
    pub const version = 9;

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

/// One recorded step: the player's input, the daylight the shades saw, and how much of
/// the world the step saw (world/Area.zig).
pub const Step = struct {
    pub const Kind = enum(u8) {
        /// a physics step: `Game.tick`, its area all loaded
        tick,
        /// only the commands (`Game.applyCommands`): the game paused, or its area not
        /// all loaded yet
        commands_only,
    };

    /// The size of the area around the player's chunk column that a step sees.
    pub const AreaSize = struct {
        /// in chunk columns
        radius: u8 = 3,
        /// the chunk layers, inclusive
        min_y: i8 = -2,
        max_y: i8 = 7,
    };

    kind: Kind = .tick,
    daylight: f32,
    area: AreaSize = .{},
    tick: TickInput,

    pub fn write(self: *const Step, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeByte(@backingInt(self.kind));
        try out.writeInt(u32, @bitCast(self.daylight), .little);
        try out.writeByte(self.area.radius);
        try out.writeByte(@bitCast(self.area.min_y));
        try out.writeByte(@bitCast(self.area.max_y));
        try self.tick.write(out);
    }

    /// The next step from `in`, or null at the end of the input.
    pub fn read(in: *std.Io.Reader) error{ ReadFailed, BadCommand, EndOfStream }!?Step {
        const kind = in.takeByte() catch |err| switch (err) {
            // a file cut off between steps ends there
            error.EndOfStream => return null,
            error.ReadFailed => return error.ReadFailed,
        };
        const bits = try in.takeInt(u32, .little);
        const area: AreaSize = .{
            .radius = try in.takeByte(),
            .min_y = @bitCast(try in.takeByte()),
            .max_y = @bitCast(try in.takeByte()),
        };
        if (area.min_y > area.max_y) return error.BadCommand;
        const tick = (try TickInput.read(in)) orelse return error.EndOfStream;
        return .{
            .kind = std.enums.fromInt(Kind, kind) orelse return error.BadCommand,
            .daylight = @bitCast(bits),
            .area = area,
            .tick = tick,
        };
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
    const header: Recording = .{
        .seed = 0xfeed,
        .position = .{ 1.5, 70, -2.5 },
        .spawn = .{ 0.5, 64, 0.5 },
        .creative = true,
        .flying = true,
        .peaceful = true,
        .difficulty = .hard,
    };
    var a: TickInput = .{
        .move = .{ .forward = 1, .right = -1, .jump = true, .sprint = true, .fly_speed = 10 },
        .yaw = 123.5,
        .pitch = -20,
    };
    _ = a.add(.break_start);
    _ = a.add(.{ .scroll = -1 });
    _ = a.add(.{ .set_mode = .creative });
    _ = a.add(.{ .set_peaceful = true });
    var b: TickInput = .{ .yaw = 1, .pitch = 2 };
    _ = b.add(.{ .click_slot = .{ .slot = .{ .palette = .iron_pickaxe }, .button = .right, .shift = true } });
    _ = b.add(.close_screen);
    _ = b.add(.{ .teleport = .{ -1e6, 80.25, 3.5 } });
    _ = b.add(.{ .set_difficulty = .easy });
    _ = b.add(.{ .set_flying = true });
    _ = b.add(.{ .set_slot = .{ .slot = 8, .item = .coal } });
    _ = b.add(.{ .click_slot = .{ .slot = .{ .armor = 3 }, .button = .left, .shift = false } });
    _ = b.add(.{ .build = .{ .cell = .{ -70000, 12, 9 }, .item = .planks } });
    _ = a.add(.{ .store = .{ .cell = .{ 5, -12, 9 }, .item = .glass } });
    _ = a.add(.{ .set_job = .{ .villager = .{ .index = 77, .version = 3 }, .job = .builder } });
    var buf: [4 * TickInput.max_size]u8 = undefined;
    var out: std.Io.Writer = .fixed(&buf);
    try header.writeHeader(&out);
    try (Step{ .daylight = 0.25, .tick = a }).write(&out);
    try (Step{
        .kind = .commands_only,
        .daylight = 1,
        .area = .{ .radius = 1, .min_y = -4, .max_y = 0 },
        .tick = b,
    }).write(&out);

    var in: std.Io.Reader = .fixed(out.buffered());
    try testing.expectEqual(header, try Recording.readHeader(&in));
    const first = (try Step.read(&in)).?;
    try testing.expectEqual(0.25, first.daylight);
    try testing.expect(first.tick.eql(a));
    const second = (try Step.read(&in)).?;
    try testing.expectEqual(Step.Kind.commands_only, second.kind);
    try testing.expectEqual(Step.AreaSize{ .radius = 1, .min_y = -4, .max_y = 0 }, second.area);
    try testing.expect(second.tick.eql(b));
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
    buf[out.end - 1] = 0xff;
    var in: std.Io.Reader = .fixed(out.buffered());
    try testing.expectError(error.BadCommand, TickInput.read(&in));
    // cut off in the middle of a step
    var cut: std.Io.Reader = .fixed(buf[0..5]);
    try testing.expectError(error.EndOfStream, TickInput.read(&cut));
    // a slot that isn't there
    out = .fixed(&buf);
    tick = .{};
    _ = tick.add(.{ .click_slot = .{ .slot = .{ .inventory = 0 }, .button = .left, .shift = false } });
    try tick.write(&out);
    buf[out.end - 4] = 200;
    in = .fixed(out.buffered());
    try testing.expectError(error.BadCommand, TickInput.read(&in));
    // an old version
    var old: std.Io.Reader = .fixed("VOXI\x02\x00\x00\x00");
    try testing.expectError(error.UnsupportedVersion, Recording.readHeader(&old));
}
