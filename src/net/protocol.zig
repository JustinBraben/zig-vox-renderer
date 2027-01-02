//! The game's messages over client_server: what a joining player is sent (the world's
//! seed and its edited chunks), block edits, everyone's steps and where everyone is.
//!
//! One player hosts: their game is the one that counts, and a `Server` beside it lets
//! others join. The host owns everything: each joined player is an entity in the
//! host's `Game`, which their steps (`Inputs`) move and act for, digging and placing in
//! the host's world, filling their inventory. The host passes on every block edit and
//! tells each player where they are and what they carry after their last step (`You`);
//! the player predicts meanwhile (steps.zig). Everyone's skin (a PNG) is passed round
//! too. A joined player's commands (`/locate`, `/tp`; game/commands.zig) are run by the
//! host, which answers that player alone. What they say (`chat`) goes to everyone.
//! The shades and dropped items near each player go to them (`Entities`), to be drawn
//! where they were a moment ago. The blueprint (game/Blueprint.zig) is one for everyone,
//! the host's: `Plan` tells what changed in it, both ways. The chest or furnace a player has open comes in `You`.

const std = @import("std");
const ItemId = @import("../game.zig").ItemId;
const Job = @import("../game.zig").Villagers.Job;
const cs = @import("client_server");
const BlockId = @import("../world.zig").block.BlockId;
const skin = @import("../gfx/skin.zig");
const Game = @import("../game/Game.zig");
const entities = @import("../game/entities.zig");
const Stack = @import("../game/item.zig").Stack;
const Containers = @import("../game/Containers.zig");
const Blueprint = @import("../game/Blueprint.zig");
const commands = @import("../game/commands.zig");

pub const ClientId = cs.ClientId;
pub const DisconnectReason = cs.DisconnectReason;
pub const Delivery = cs.Delivery;

/// the UDP port "Open to LAN" listens on, and joining goes to by default
pub const default_port = 7777;
/// at most this many players besides the host: their poses must fit one packet
pub const max_clients = 16;
pub const max_name_len = 16;
/// largest skin PNG passed on; a 64×64 one is a few KiB
pub const max_skin_len = 32 * 1024;

/// The host isn't a client of its own server; it goes by this id in `players`.
pub const host_id: ClientId = .{ .index = 0xffff, .generation = 0xffff };
/// and by this name
pub const host_name = "host";

/// Where a player is and looks: the feet's position, and the camera's angles in degrees.
pub const Pose = struct {
    pos: [3]f64,
    yaw: f32,
    pitch: f32,
    flying: bool,
};

/// One block set to `id`.
pub const Edit = struct {
    at: [3]i32,
    id: BlockId,
};

pub const Join = struct {
    name: []const u8,
};

/// A line typed on the command line, for the host to run.
pub const Command = struct {
    /// at most `commands.max_line_len` bytes; longer lines are ignored
    line: []const u8,
    /// the player's mode; commands need creative (trusted, as on a LAN)
    creative: bool,
};

/// The host's answer to a `Command`, as `commands.Result` has it.
pub const CommandResult = struct {
    text: []const u8,
    found: ?[3]f64,
    teleport: ?[3]f64,
};

/// Something a player said, as the host passes it on.
pub const Chat = struct {
    /// who said it, by the host's list of players
    name: []const u8,
    text: []const u8,
};

/// The newest physics steps of a joined player, for the host to move them with.
pub const Inputs = struct {
    /// the number of the last step in `steps`; the first step is 1
    last: u32,
    /// the steps the host hasn't said it has (`PlayerPose.step`), oldest first: each a
    /// u8 kind (`game/input.zig` `Step.Kind`) and the `TickInput` as `TickInput.write`
    /// writes it. At most `max_inputs_len` bytes; older steps that don't fit are left out
    steps: []const u8,
};

/// as many bytes of steps as fit one packet, beside the rest of `Inputs`
pub const max_inputs_len = 1000;

/// What is planned at some blocks now, at most `max_plan` of them.
pub const Plan = []const Blueprint.Shared;
pub const max_plan = 512;

pub const ClientMsg = union(enum(u8)) {
    /// the player's newest steps; sequenced, and every one holds all the host lacks
    inputs: Inputs = 0,
    /// the player's skin, a PNG (empty for the built-in one); the host passes it on.
    /// Sent once ready, and again when it changes
    skin: []const u8 = 2,
    /// the player typed a command; the host answers with `command_result`
    command: Command = 3,
    /// the player changed the blueprint; the host answers everyone with its own `plan`
    /// for the same blocks
    plan: Plan = 4,
    /// the player said something (`validChat`); the host sends everyone, them too, `chat`
    chat: []const u8 = 5,
};

pub const Welcome = struct {
    seed: u64,
    creative: bool,
    spawn: [3]f64,
    /// the joining player's own id, to leave out of `players`
    you: ClientId,
    /// how many `chunk` messages come before `ready`
    chunks: u32,
};

pub const ChunkData = struct {
    pos: [3]i32,
    /// the blocks as the save keeps them (`Save.encodedChunks`)
    data: []const u8,
};

pub const Player = struct {
    id: ClientId,
    name: []const u8,
};

pub const Skin = struct {
    id: ClientId,
    /// a PNG, or empty for the built-in skin
    png: []const u8,
};

pub const PlayerPose = struct {
    id: ClientId,
    pose: Pose,
    /// the last of their steps the host has moved them by (0 for none, and the host)
    step: u32 = 0,
};

pub const Players = struct {
    /// the host's clock (`Server.time`) when it was sent
    time: i64,
    /// the host's time of day, in hours
    time_of_day: f32,
    /// the host's world settings
    peaceful: bool,
    difficulty: Game.Difficulty,
    poses: []const PlayerPose,
};

/// A joined player as the host has them after their step `step`: what they predict
/// from (steps.zig).
pub const You = struct {
    /// the last of their steps the host has run (0 for none yet)
    step: u32,
    body: entities.Body,
    health: entities.Health,
    hunger: entities.Hunger,
    seat: Game.Seat,
    /// the open chest's slots (empty with none open)
    chest: []const Stack,
    /// the open furnace
    furnace: ?entities.Furnace,
    /// what happened to them since the last `You`, for the sounds
    events: Game.TickEvents,
};

/// A shade, a villager or a dropped item a player is near, as the host has it.
pub const Seen = struct {
    /// its entity in the host's game
    id: entities.Entity,
    pos: [3]f64,
    what: union(enum(u8)) {
        shade: struct {
            yaw: f32,
            hurting: bool,
        },
        item: Stack,
        villager: Villager,
    },

    pub const Villager = struct {
        yaw: f32,
        pitch: f32,
        who: u8,
        home: ?[3]i32,
        following: bool,
        job: Job,
        lacks: ?ItemId,
        hungry: bool,
        out: bool,
    };
};

/// What a player can't see of a settlement for themselves: they have no other word of the
/// hearths and beds, nor of what is in the chests.
pub const Settlement = struct {
    hearth: [3]i32,
    villagers: u16,
    beds: u16,
    /// at most `Settlements.Told.max_kinds` of them
    stored: []const Kind,

    pub const Kind = struct { item: ItemId, count: u32 };
};

/// the most settlements players are told of
pub const max_settlements = 64;

/// Part of what a player is near: all the parts of one `seq` together are all of it, so
/// what isn't in any of them is gone.
pub const Entities = struct {
    /// the host's clock (`Server.time`) when it was sent
    time: i64,
    /// counts up with each look round
    seq: u32,
    part: u8,
    parts: u8,
    seen: []const Seen,
};

/// as many `Seen` as fit one packet, and the most parts of one look round
pub const seen_per_part = 18;
pub const max_parts = 26;

pub const ServerMsg = union(enum(u8)) {
    /// first, to a player just accepted
    welcome: Welcome = 0,
    /// one edited chunk of the world, between `welcome` and `ready`
    chunk: ChunkData = 1,
    /// the world is all sent: play
    ready: void = 2,
    /// a block was set, by anyone
    block: Edit = 3,
    /// someone is playing (sent to a new player for everyone there already)
    joined: Player = 4,
    left: ClientId = 5,
    /// everyone's poses, the host's included; sequenced, all in one message so the
    /// newest always has every player
    players: Players = 6,
    /// someone's skin, the host's too (sent to a new player for everyone there already)
    skin: Skin = 7,
    /// the answer to this player's `command`
    command_result: CommandResult = 8,
    /// the player as the host has them; sequenced, after their steps run
    you: You = 9,
    /// shades, villagers and dropped items near the player; unreliable, a few parts each time
    entities: Entities = 10,
    /// what is planned in the blueprint at some blocks; all of it before `ready`
    plan: Plan = 11,
    /// someone said something
    chat: Chat = 12,
    /// all the settlements, when something about them changed
    settlements: []const Settlement = 13,
};

pub const Net = cs.Protocol(.{
    .id = "VOX1".*,
    .version = 13,
    .Join = Join,
    .ClientMsg = ClientMsg,
    .ServerMsg = ServerMsg,
});

pub const config: cs.Config = .{
    .max_clients = max_clients,
};

/// Whether `name` is fit to play under: 1 to `max_name_len` printable ASCII characters,
/// not all spaces.
pub fn validName(name: []const u8) bool {
    return printable(name, max_name_len);
}

/// Whether `text` may be said in chat: 1 to `commands.max_line_len` printable ASCII
/// characters, not all spaces.
pub fn validChat(text: []const u8) bool {
    return printable(text, commands.max_line_len);
}

fn printable(text: []const u8, max_len: usize) bool {
    if (text.len == 0 or text.len > max_len) return false;
    var blank = true;
    for (text) |char| {
        if (char < ' ' or char > '~') return false;
        if (char != ' ') blank = false;
    }
    return !blank;
}

/// Whether `png` may be passed on as a skin: empty, or a PNG of a skin's size within
/// `max_skin_len`. Decoding it may still fail; then the built-in skin is shown.
pub fn validSkin(png: []const u8) bool {
    return png.len == 0 or (png.len <= max_skin_len and skin.looksLikeSkin(png));
}

/// An address to join, as typed: an IP address or "localhost", with an optional port
/// (`default_port` otherwise): "192.168.1.20", "localhost:7778", "[::1]:7777".
pub fn parseAddress(text_in: []const u8) error{BadAddress}!std.Io.net.IpAddress {
    const text = std.mem.trim(u8, text_in, " ");
    var host = text;
    var port: u16 = default_port;
    if (std.mem.startsWith(u8, text, "[")) {
        // [IPv6]:port
        const end = std.mem.indexOfScalar(u8, text, ']') orelse return error.BadAddress;
        host = text[1..end];
        const rest = text[end + 1 ..];
        if (rest.len > 0) {
            if (rest[0] != ':') return error.BadAddress;
            port = parsePort(rest[1..]) orelse return error.BadAddress;
        }
    } else if (std.mem.indexOfScalar(u8, text, ':')) |colon| {
        // one colon is a port; more is an IPv6 address without one
        if (std.mem.indexOfScalarPos(u8, text, colon + 1, ':') == null) {
            host = text[0..colon];
            port = parsePort(text[colon + 1 ..]) orelse return error.BadAddress;
        }
    }
    if (std.ascii.eqlIgnoreCase(host, "localhost")) host = "127.0.0.1";
    return std.Io.net.IpAddress.parse(host, port) catch error.BadAddress;
}

fn parsePort(text: []const u8) ?u16 {
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    return if (port == 0) null else port;
}

const testing = std.testing;
const codec = cs.codec;

fn roundTrip(comptime T: type, value: T) !T {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const bytes = try codec.encodeAlloc(testing.allocator, value);
    defer testing.allocator.free(bytes);
    const back = try codec.decodeBytes(T, bytes, arena.allocator());
    // the arena goes away: compare what was decoded here
    try testing.expectEqualDeep(value, back);
    return value;
}

test "chat is printable text of a line at most" {
    try testing.expect(validChat("hello, ~all~!"));
    const long: [commands.max_line_len + 1]u8 = @splat('x');
    try testing.expect(validChat(long[0..commands.max_line_len]));
    for ([_][]const u8{ "", "   ", "a\nb", "caf\xc3\xa9", &long }) |bad| {
        try testing.expect(!validChat(bad));
    }
}

test "messages survive encoding" {
    _ = try roundTrip(ClientMsg, .{ .inputs = .{
        .last = 12,
        .steps = "\x00\x01\x02",
    } });
    _ = try roundTrip(ServerMsg, .{ .welcome = .{
        .seed = 123456789,
        .creative = false,
        .spawn = .{ 0.5, 64, 0.5 },
        .you = .{ .index = 3, .generation = 7 },
        .chunks = 42,
    } });
    _ = try roundTrip(ServerMsg, .{ .chunk = .{ .pos = .{ 1, -2, 3 }, .data = "\x00\x80\x03" } });
    _ = try roundTrip(ServerMsg, .ready);
    const plan = [_]Blueprint.Shared{
        .{ .at = .{ 1, -2, 3 }, .place = .planks, .clear = true },
        .{ .at = .{ 4, 5, -6 } },
    };
    _ = try roundTrip(ClientMsg, .{ .plan = &plan });
    _ = try roundTrip(ServerMsg, .{ .plan = &plan });
    _ = try roundTrip(ServerMsg, .{ .joined = .{ .id = host_id, .name = "host" } });
    _ = try roundTrip(ServerMsg, .{ .left = .{ .index = 1, .generation = 2 } });
    _ = try roundTrip(ClientMsg, .{ .skin = "\x89PNG" });
    _ = try roundTrip(ServerMsg, .{ .skin = .{ .id = host_id, .png = "\x89PNG" } });
    _ = try roundTrip(ClientMsg, .{ .command = .{ .line = "/tp 1 2", .creative = true } });
    _ = try roundTrip(ServerMsg, .{ .command_result = .{
        .text = "Nearest plains: 1 2 3",
        .found = .{ 1.5, 3, 3.5 },
        .teleport = null,
    } });
    _ = try roundTrip(ClientMsg, .{ .chat = "hello" });
    _ = try roundTrip(ServerMsg, .{ .chat = .{ .name = "alex", .text = "hello" } });
    const poses = [_]PlayerPose{
        .{ .id = host_id, .pose = .{
            .pos = .{ 1, 2, 3 },
            .yaw = 4,
            .pitch = 5,
            .flying = false,
        } },
        .{
            .id = .{ .index = 0, .generation = 1 },
            .pose = .{
                .pos = .{ 6, 7, 8 },
                .yaw = 9,
                .pitch = 0,
                .flying = true,
            },
            .step = 77,
        },
    };
    _ = try roundTrip(ServerMsg, .{ .players = .{
        .time = 99,
        .time_of_day = 13.5,
        .peaceful = true,
        .difficulty = .hard,
        .poses = &poses,
    } });
}

test "everyone's poses fit one packet" {
    var poses: [max_clients + 1]PlayerPose = undefined;
    for (&poses) |*p| p.* = .{
        .id = host_id,
        .pose = .{ .pos = .{ 0, 0, 0 }, .yaw = 0, .pitch = 0, .flying = false },
        .step = std.math.maxInt(u32),
    };
    const msg: Net.ToClient = .{ .game = .{ .players = .{
        .time = 0,
        .time_of_day = 0,
        .peaceful = false,
        .difficulty = .medium,
        .poses = &poses,
    } } };
    const bytes = try codec.encodeAlloc(testing.allocator, msg);
    defer testing.allocator.free(bytes);
    try testing.expect(bytes.len <= cs.packet.max_entry_data);
}

test "a full set of inputs fits one packet" {
    const steps: [max_inputs_len]u8 = @splat(0xff);
    const msg: Net.ToServer = .{ .game = .{ .inputs = .{
        .last = std.math.maxInt(u32),
        .steps = &steps,
    } } };
    const bytes = try codec.encodeAlloc(testing.allocator, msg);
    defer testing.allocator.free(bytes);
    try testing.expect(bytes.len <= cs.packet.max_entry_data);
}

test "a player's state, with a chest open, fits one packet" {
    var seat: Game.Seat = .{
        .screen = .chest,
        .container = .{ 1, 2, 3 },
        .mining = .{ .block = .{ 4, 5, 6 } },
        .cursor = .of(.planks, 64),
    };
    for (&seat.inventory.slots) |*slot| slot.* = .of(.iron_pickaxe, 1);
    for (&seat.inventory.armor) |*slot| slot.* = .of(.iron_pickaxe, 1);
    for (&seat.craft) |*slot| slot.* = .of(.planks, 64);
    const chest: [Containers.chest_size]Stack = @splat(.of(.iron_pickaxe, 1));
    const msg: Net.ToClient = .{ .game = .{ .you = .{
        .step = std.math.maxInt(u32),
        .body = .init(.{ 1, 2, 3 }),
        .health = .full(20),
        .hunger = .{ .points = 20 },
        .seat = seat,
        .chest = &chest,
        .furnace = .{},
        .events = .{},
    } } };
    const bytes = try codec.encodeAlloc(testing.allocator, msg);
    defer testing.allocator.free(bytes);
    try testing.expect(bytes.len <= cs.packet.max_entry_data);
    _ = try roundTrip(ServerMsg, msg.game);
}

test "a part of what's seen fits one packet" {
    var seen: [seen_per_part]Seen = undefined;
    for (&seen) |*one| one.* = .{
        .id = .{ .index = 1, .version = 2 },
        .pos = .{ 1e300, 1e300, 1e300 },
        .what = .{ .villager = .{
            .yaw = 1,
            .pitch = 2,
            .who = 255,
            .home = @splat(std.math.maxInt(i32)),
            .following = true,
            .job = .builder,
            .lacks = .iron_pickaxe,
            .hungry = true,
            .out = true,
        } },
    };
    const msg: Net.ToClient = .{ .game = .{ .entities = .{
        .time = std.math.maxInt(i64),
        .seq = std.math.maxInt(u32),
        .part = max_parts - 1,
        .parts = max_parts,
        .seen = &seen,
    } } };
    const bytes = try codec.encodeAlloc(testing.allocator, msg);
    defer testing.allocator.free(bytes);
    try testing.expect(bytes.len <= cs.packet.max_entry_data);
    _ = try roundTrip(ServerMsg, msg.game);
}

test "settlements read back the same" {
    const stored = [_]Settlement.Kind{ .{ .item = .planks, .count = 1728 }, .{ .item = .glass, .count = 1 } };
    _ = try roundTrip(ServerMsg, .{ .settlements = &.{
        .{ .hearth = .{ 1, -2, 3 }, .villagers = 2, .beds = 3, .stored = &stored },
        .{ .hearth = .{ 9, 9, 9 }, .villagers = 0, .beds = 0, .stored = &.{} },
    } });
}

test "names" {
    try testing.expect(validName("Steve"));
    try testing.expect(validName("a b"));
    try testing.expect(!validName(""));
    try testing.expect(!validName("   "));
    try testing.expect(!validName("seventeen chars!!"));
    try testing.expect(!validName("tab\there"));
}

test "skins" {
    try testing.expect(validSkin(""));
    try testing.expect(!validSkin("not a png"));
    var big: [max_skin_len + 1]u8 = @splat(0);
    try testing.expect(!validSkin(&big));
}

test "addresses" {
    const a = try parseAddress("192.168.1.20");
    try testing.expectEqual(default_port, a.getPort());
    try testing.expectEqual(7778, (try parseAddress("localhost:7778")).getPort());
    try testing.expectEqual(7777, (try parseAddress(" [::1]:7777 ")).getPort());
    try testing.expectEqual(default_port, (try parseAddress("::1")).getPort());
    try testing.expectError(error.BadAddress, parseAddress("example.com"));
    try testing.expectError(error.BadAddress, parseAddress("10.0.0.1:0"));
    try testing.expectError(error.BadAddress, parseAddress("10.0.0.1:70000"));
    try testing.expectError(error.BadAddress, parseAddress(""));
}
