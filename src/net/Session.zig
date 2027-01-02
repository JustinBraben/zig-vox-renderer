//! A multiplayer game in progress: hosting one ("Open to LAN", or a dedicated server
//! with no player of its own: `hostAlone`) or joined to one.
//!
//! The App drives it once a frame with `update`, giving it the world, the player's pose
//! and the blocks the player changed; it answers through the same `ctx` when a joined
//! world arrives (`welcome`) and is ready to play (`ready`). See protocol.zig for what
//! is shared.
//!
//! Skins: `setSkin` gives the player's own PNG, which goes to everyone; the others'
//! arrive into `players` (`Remote.skin_png`), and `updateSkins` lends each of them a
//! slot of the skin library to be drawn with.
//!
//! Lives on the heap and holds no function pointers, so it survives a hot reload: stop
//! its tasks with `suspendTasks` before one and `resumeTasks` after.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const protocol = @import("protocol.zig");
const Net = protocol.Net;
const ClientId = protocol.ClientId;
const Pose = protocol.Pose;
const Edit = protocol.Edit;
const figures = @import("figures.zig");
const steps = @import("steps.zig");
const history = @import("history.zig");
const game_input = @import("../game/input.zig");
const Game = @import("../game/Game.zig");
const entities = @import("../game/entities.zig");
const Entity = entities.Entity;
const Player = @import("../Player.zig");
const Settlements = @import("../game.zig").Settlements;
const Blueprint = @import("../game.zig").Blueprint;
const Mobs = @import("../game/Mobs.zig");
const Items = @import("../game/Items.zig");
const Containers = @import("../game/Containers.zig");
const ItemId = @import("../game/item.zig").ItemId;
const Stack = @import("../game/item.zig").Stack;
const BlockId = @import("../world.zig").BlockId;
const Area = @import("../world.zig").Area;
const World = @import("../world.zig").World;
const commands = @import("../game/commands.zig");
const Chunk = @import("../world.zig").Chunk;
const sprites = @import("../gfx/sprites.zig");
const skin = @import("../gfx/skin.zig");

comptime {
    // a skin slot for everyone else: every client, and the host
    std.debug.assert(skin.villager_slot >= skin.own_slot + 1 + protocol.max_clients + 1);
}

const log = std.log.scoped(.net);

const Session = @This();

/// poses are sent this often, in nanoseconds (20 Hz)
const pose_interval = std.time.ns_per_s / 20;
/// how far behind the newest pose other players are drawn, so there are two to
/// interpolate between even when one is late
const interp_delay = 100 * std.time.ns_per_ms;
/// a joining player's chunks are queued while less than this waits to be sent to them
const sync_window = 256 * 1024;

gpa: Allocator,
io: Io,
/// what arrived in a frame, freed at the next
arena: std.heap.ArenaAllocator,
role: union(enum) {
    host: Host,
    client: Client,
},
/// the other players, as last heard
players: std.ArrayList(Remote) = .empty,
last_pose_ns: i64 = 0,
last_settlements_ns: i64 = 0,
/// the player's own skin (a PNG, empty for the built-in one), and whether the others
/// are still to be sent it
own_skin: std.ArrayList(u8) = .empty,
skin_unsent: bool = true,

const Host = struct {
    server: *Net.Server,
    port: u16,
    /// whether the host plays too; a dedicated server doesn't
    playing: bool = true,
    /// joined clients, each with its pose history in `players` under the same id
    peers: std.ArrayList(Peer) = .empty,
};

const Peer = struct {
    id: ClientId,
    /// still being sent the world: what's left of it, and the edits made meanwhile
    sync: ?Sync,
};

const Sync = struct {
    chunks: std.ArrayList(Chunk.Pos),
    edits: std.ArrayList(Edit) = .empty,

    fn deinit(self: *Sync, gpa: Allocator) void {
        self.chunks.deinit(gpa);
        self.edits.deinit(gpa);
    }
};

const Client = struct {
    client: *Net.Client,
    address: std.Io.net.IpAddress,
    /// the player's steps the host hasn't had yet (`addStep`)
    outbox: steps.Outbox = .{},
    /// our own id, once welcomed
    you: ?ClientId = null,
    chunks_total: u32 = 0,
    chunks_received: u32 = 0,
    ready: bool = false,
    /// the host's shades and dropped items, by their entity there, to ours
    mirrors: std.AutoHashMapUnmanaged(Entity, Entity) = .empty,
    /// the newest look round heard of (`protocol.Entities.seq`), and its parts heard
    seen_seq: u32 = 0,
    parts_seen: u32 = 0,
    /// why it ended, once `update` returned `.ended`
    end_buf: [128]u8 = undefined,
    end_len: usize = 0,
};

/// Another player: their name, and their last few poses, oldest first, for drawing
/// them smoothly between the ones heard.
pub const Remote = struct {
    id: ClientId,
    name_buf: [protocol.max_name_len]u8 = undefined,
    name_len: usize = 0,
    poses: Poses = .{},
    /// their skin as heard (owned; empty for the built-in one), whether it changed
    /// since `updateSkins`, and the slot it was given there
    skin_png: []u8 = &.{},
    skin_changed: bool = false,
    skin_slot: u32 = skin.default_slot,
    /// for the swing of their arms and legs: where and when they were last drawn
    walk: figures.Walk = .{},
    drawn_at: ?[3]f64 = null,
    drawn_time: i64 = 0,
    /// on the host, a joined player's entity in the host's `Game` once they're in,
    /// and which of their steps it has run
    entity: ?Entity = null,
    inbox: steps.Inbox = .{},
    /// where they looked in their last step, in degrees
    yaw: f32 = 0,
    pitch: f32 = 0,
    /// what happened to them since their last `you`, whether one is to go, and when
    /// the last went
    events: Game.TickEvents = .{},
    you_due: bool = false,
    last_you_ns: i64 = 0,
    /// their health in the last `you`: hits from shades come between their steps
    sent_health: u8 = 0,
    /// the look rounds of what's near them sent so far (`protocol.Entities.seq`)
    seen_seq: u32 = 0,
    /// what they were last told of the settlements (`sendSettlements`)
    told: u64 = 0,

    pub const Poses = history.History(Pose, 16, lerp);

    pub fn name(self: *const Remote) []const u8 {
        return self.name_buf[0..self.name_len];
    }

    fn setSkin(self: *Remote, gpa: Allocator, png: []const u8) !void {
        const copy = try gpa.dupe(u8, png);
        gpa.free(self.skin_png);
        self.skin_png = copy;
        self.skin_changed = true;
    }

    fn deinit(self: *Remote, gpa: Allocator) void {
        gpa.free(self.skin_png);
    }

    fn setName(self: *Remote, text: []const u8) void {
        self.name_len = @min(text.len, self.name_buf.len);
        @memcpy(self.name_buf[0..self.name_len], text[0..self.name_len]);
    }
};

fn lerp(a: Pose, b: Pose, t: f32) Pose {
    return .{
        .pos = history.lerpPos(a.pos, b.pos, t),
        .yaw = history.lerpYaw(a.yaw, b.yaw, t),
        .pitch = std.math.lerp(a.pitch, b.pitch, t),
        .flying = if (t < 0.5) a.flying else b.flying,
    };
}

/// Starts hosting the world being played: listens for players on UDP `port`, on every
/// network interface.
pub fn host(gpa: Allocator, io: Io, port: u16) !*Session {
    return hostAs(gpa, io, port, true);
}

/// Starts hosting a world nobody plays here (a dedicated server): as `host`, but there
/// is no host player to see, and "host" is a name like any other.
pub fn hostAlone(gpa: Allocator, io: Io, port: u16) !*Session {
    return hostAs(gpa, io, port, false);
}

fn hostAs(gpa: Allocator, io: Io, port: u16, playing: bool) !*Session {
    const server = try Net.Server.create(gpa, io, protocol.config);
    errdefer server.destroy();
    try server.listenUdp(.{ .ip4 = .unspecified(port) });
    // the port the system picked, for 0
    const bound = server.udpAddress().?.getPort();
    const self = try gpa.create(Session);
    self.* = .{
        .gpa = gpa,
        .io = io,
        .arena = .init(gpa),
        .role = .{ .host = .{ .server = server, .port = bound, .playing = playing } },
    };
    log.info("open to LAN on UDP port {d}", .{bound});
    return self;
}

/// Asks the game at `address` to join as `name`; `update` tells how it goes.
pub fn join(gpa: Allocator, io: Io, address: std.Io.net.IpAddress, name: []const u8) !*Session {
    const client = try Net.Client.connectUdp(
        gpa,
        io,
        address,
        .{ .name = name },
        protocol.config,
    );
    errdefer client.destroy();
    const self = try gpa.create(Session);
    self.* = .{
        .gpa = gpa,
        .io = io,
        .arena = .init(gpa),
        .role = .{ .client = .{ .client = client, .address = address } },
    };
    return self;
}

/// Stops: a host tells its players the server stopped, a client says goodbye.
pub fn destroy(self: *Session) void {
    switch (self.role) {
        .host => |*h| {
            h.server.destroy();
            for (h.peers.items) |*peer| if (peer.sync) |*sync| sync.deinit(self.gpa);
            h.peers.deinit(self.gpa);
        },
        .client => |*c| {
            c.client.destroy();
            c.mirrors.deinit(self.gpa);
        },
    }
    for (self.players.items) |*r| r.deinit(self.gpa);
    self.players.deinit(self.gpa);
    self.own_skin.deinit(self.gpa);
    self.arena.deinit();
    self.gpa.destroy(self);
}

/// On the host, the areas the joined players' steps see (`steps.run`), for `World.keepAreas`
/// to keep loaded; as many as fit `out`.
pub fn playerAreas(
    self: *const Session,
    game: *Game,
    size: game_input.Step.AreaSize,
    out: []Area,
) []Area {
    if (self.role != .host) return out[0..0];
    var n: usize = 0;
    for (self.players.items) |*r| {
        const e = r.entity orelse continue;
        if (n == out.len) break;
        out[n] = steps.areaAround(game.registry.get(entities.Body, e).motion.position, size);
        n += 1;
    }
    return out[0..n];
}

/// On the host, writes every joined player to `world`'s save under their name, to come
/// back as they were (`Save.writeJoined`).
pub fn savePlayers(self: *Session, world: *World, game: *Game) void {
    if (self.role != .host) return;
    for (self.players.items) |*r| savePlayer(world, game, r);
}

/// Before `destroy`, on the host: saves the joined players, and takes them out of
/// `game`.
pub fn release(self: *Session, world: *World, game: *Game) void {
    if (self.role != .host) return;
    for (self.players.items) |*r| {
        const e = r.entity orelse continue;
        savePlayer(world, game, r);
        game.removePlayer(e);
        r.entity = null;
    }
}

fn savePlayer(world: *World, game: *Game, r: *const Remote) void {
    const e = r.entity orelse return;
    const reg = &game.registry;
    const body = reg.get(entities.Body, e);
    const seat = reg.get(Game.Seat, e);
    // what's in an open screen's grid and on the cursor counts as carried
    var inventory = seat.inventory;
    for (seat.craft ++ [1]Stack{seat.cursor}) |stack| _ = inventory.addStack(stack);
    world.save.writeJoined(r.name(), .{
        .position = body.motion.position,
        .yaw = r.yaw,
        .pitch = r.pitch,
        .flying = body.flying,
        .time_of_day = 0,
        .creative = seat.mode == .creative,
        .health = reg.get(entities.Health, e).points,
        .hunger = reg.get(entities.Hunger, e).points,
        .inventory = inventory,
    }) catch |err| log.err("saving {s} failed: {t}", .{ r.name(), err });
}

/// Hot reload: stops the receive task, which runs this build's code.
pub fn suspendTasks(self: *Session) void {
    switch (self.role) {
        .host => |h| h.server.suspendTasks(),
        .client => |c| c.client.suspendTasks(),
    }
}

pub fn resumeTasks(self: *Session) void {
    const result = switch (self.role) {
        .host => |h| h.server.resumeTasks(),
        .client => |c| c.client.resumeTasks(),
    };
    result catch |err| log.err("restarting the network after the reload failed: {t}", .{err});
}

/// Wears the skin `png` (empty for the built-in one): it goes to everyone, now and
/// whoever joins later. Too big or not a skin's PNG, the built-in one goes instead.
pub fn setSkin(self: *Session, png: []const u8) !void {
    self.own_skin.clearRetainingCapacity();
    if (protocol.validSkin(png)) try self.own_skin.appendSlice(self.gpa, png);
    self.skin_unsent = true;
}

/// Lends each other player whose skin changed a slot of `library`, set to their skin
/// as `decoder.decode(png) !skin.Skin` reads it (the built-in one if it can't), and
/// takes back the slots of those who left.
pub fn updateSkins(self: *Session, library: *skin.Library, decoder: anytype) void {
    for (self.players.items) |*r| {
        if (!r.skin_changed) continue;
        r.skin_changed = false;
        const slot = library.slotFor(ownerKey(r.id)) orelse {
            r.skin_slot = skin.default_slot;
            continue;
        };
        r.skin_slot = slot;
        const decoded = if (r.skin_png.len == 0) skin.default() else decoder.decode(r.skin_png) catch |err| blk: {
            log.warn("{s}'s skin doesn't load: {t}", .{ r.name(), err });
            break :blk skin.default();
        };
        library.set(slot, decoded);
    }
    for (library.owners, 0..) |owner, slot| {
        const key = owner orelse continue;
        for (self.players.items) |*r| {
            if (ownerKey(r.id) == key) break;
        } else library.release(@intCast(slot));
    }
}

/// Sends a command line for the host to run; its answer comes to `ctx.commandResult`.
/// Only for a joined player: the host runs its own commands.
pub fn sendCommand(self: *Session, line: []const u8, creative: bool) void {
    const c = switch (self.role) {
        .client => |*c| c,
        .host => return,
    };
    if (line.len > commands.max_line_len) return;
    c.client.send(.reliable, .{ .command = .{ .line = line, .creative = creative } }) catch |err| {
        log.warn("sending a command failed: {t}", .{err});
    };
}

/// Says `text` to everyone. A joined player's comes back from the host, as `ctx.chat`;
/// the host's own doesn't, so the host shows it itself.
pub fn sendChat(self: *Session, text: []const u8) void {
    if (!protocol.validChat(text)) return;
    switch (self.role) {
        .host => |*h| if (h.playing) passOnChat(h, protocol.host_name, text),
        .client => |*c| c.client.send(.reliable, .{ .chat = text }) catch |err| {
            log.warn("sending chat failed: {t}", .{err});
        },
    }
}

/// Sends what `name` said to every player who is in the game.
fn passOnChat(h: *Host, name: []const u8, text: []const u8) void {
    for (h.peers.items) |*peer| if (peer.sync == null) {
        h.server.send(peer.id, .reliable, .{ .chat = .{ .name = name, .text = text } }) catch |err| {
            log.warn("passing on chat failed: {t}", .{err});
        };
    };
}

/// A joined player took a physics step (`kind` as recorded); the host moves them by
/// it. Only for a client playing: the host moves itself, and steps before `ready` are
/// left out (the host starts their body where they say they are).
pub fn addStep(self: *Session, kind: game_input.Step.Kind, tick: game_input.TickInput) void {
    switch (self.role) {
        .client => |*c| if (c.ready) c.outbox.add(kind, tick),
        .host => {},
    }
}

fn ownerKey(id: ClientId) u32 {
    return @as(u32, id.index) << 16 | id.generation;
}

pub fn isHost(self: *const Session) bool {
    return self.role == .host;
}

/// A client that's waiting for the world: not ready to play.
pub fn isJoining(self: *const Session) bool {
    return switch (self.role) {
        .host => false,
        .client => |c| !c.ready,
    };
}

/// For the menus.
pub const Status = union(enum) {
    hosting: struct { port: u16, players: usize },
    /// waiting for the server to answer, then for the world: `total` is null until
    /// it said how many chunks
    joining: struct { received: u32, total: ?u32 },
    playing,
};

pub fn status(self: *const Session) Status {
    return switch (self.role) {
        .host => |h| .{ .hosting = .{ .port = h.port, .players = h.peers.items.len } },
        .client => |c| if (c.ready) .playing else .{ .joining = .{
            .received = c.chunks_received,
            .total = if (c.you != null) c.chunks_total else null,
        } },
    };
}

/// Why a client's session ended, once `update` said so.
pub fn endReason(self: *const Session) []const u8 {
    return switch (self.role) {
        .host => "",
        .client => |*c| c.end_buf[0..c.end_len],
    };
}

pub const Outcome = enum { ok, ended };

/// One frame: takes in what arrived, sends the world to joining players, passes on
/// block edits and says where the player is. `ctx` has:
///
/// - `world: *World`
/// - `game: *Game`: on the host, the game every joined player is an entity of, moved
///   by their steps; on a client, the game of its own player, as the host says it is.
///   Its blueprint is shared: what's `changed` in it goes to everyone
/// - `area: game_input.Step.AreaSize`, the area a step sees (`Area`)
/// - `edits: []const Edit`, the blocks the host's player set this frame (already set)
/// - `pose: Pose`, the player's, after their last step (`addStep`)
/// - `creative: bool` and `spawn: [3]f64`, the host's, for players who join
/// - `time_of_day: f32`, the host's, sent to players
/// - `fn setTimeOfDay(ctx, f32) void`: a client takes the host's
/// - `fn welcome(ctx, protocol.Welcome) !void`: a client is to start the host's world
/// - `fn ready(ctx) void`: and can play it now
/// - `fn commandResult(ctx, protocol.CommandResult) void`: a client hears the host's
///   answer to a command it sent (`sendCommand`)
/// - `fn chat(ctx, name, text) void`: someone said something; on a client, its own
///   player too
/// - `fn joined(ctx, name) void` and `fn left(ctx, name) void`: another player came or
///   went, while this one is playing
/// - `fn predict(ctx, Step.Kind, TickInput) !void`: a client runs one of its steps again
///   through `Game.predict`, from where the host says it is
/// - `fn corrected(ctx, [3]f64) void`: and its body moved by that much, from where it
///   was predicted to where it is now (to smooth the view over)
/// - `fn heard(ctx, Game.TickEvents) void`: what happened to the client's player on
///   the host, for the sounds
///
/// For a client, `.ended` means the connection is over (see `endReason`), and the
/// session should be destroyed.
pub fn update(self: *Session, ctx: anytype) !Outcome {
    _ = self.arena.reset(.retain_capacity);
    const arena = self.arena.allocator();
    switch (self.role) {
        .host => |*h| try self.updateHost(h, arena, ctx),
        .client => |*c| if (try self.updateClient(c, arena, ctx) == .ended) return .ended,
    }
    return .ok;
}

fn updateHost(self: *Session, h: *Host, arena: Allocator, ctx: anytype) !void {
    const server = h.server;
    // the blocks joined players set in their steps
    var edits: std.ArrayList(Edit) = .empty;
    for (try server.poll(arena)) |event| switch (event.kind) {
        .join_request => |request| {
            if (!protocol.validName(request.name)) {
                server.reject(event.client, "pick a name of 1 to 16 letters, digits or symbols");
            } else if (self.nameTaken(request.name, h.playing)) {
                server.reject(event.client, "that name is taken");
            } else {
                server.accept(event.client);
                self.welcome(h, event.client, request.name, ctx) catch |err| {
                    log.err("sending the world to {s} failed: {t}", .{ request.name, err });
                    server.kick(event.client, "the host couldn't send the world");
                    continue;
                };
                ctx.joined(request.name);
            }
        },
        .message => |msg| switch (msg) {
            .inputs => |inputs| {
                const r = self.remote(event.client) orelse continue;
                const e = r.entity orelse continue;
                var fresh = r.inbox.fresh(inputs) catch {
                    log.warn("{s} sent steps that don't read", .{r.name()});
                    continue;
                };
                var ran = false;
                while (fresh.next()) |read| {
                    r.yaw = read.tick.yaw;
                    r.pitch = read.tick.pitch;
                    r.events.add(try steps.run(
                        ctx.game,
                        ctx.world,
                        e,
                        read,
                        ctx.area,
                        arena,
                        &edits,
                    ));
                    ran = true;
                }
                if (!ran) continue;
                r.you_due = true;
                r.poses.push(server.time(), poseOf(ctx.game, r));
            },
            .skin => |png| {
                if (!protocol.validSkin(png)) continue;
                const r = self.remote(event.client) orelse continue;
                try r.setSkin(self.gpa, png);
                server.broadcastExcept(event.client, .reliable, .{ .skin = .{
                    .id = event.client,
                    .png = png,
                } }) catch |err| log.warn("passing on a skin failed: {t}", .{err});
            },
            .plan => |plan| {
                if (plan.len > protocol.max_plan or self.remote(event.client) == null) continue;
                const game: *Game = ctx.game;
                for (plan) |one| try game.blueprint.setShared(&game.registry, one, false);
            },
            .chat => |text| {
                if (!protocol.validChat(text)) continue;
                const r = self.remote(event.client) orelse continue;
                // still loading
                if (r.entity == null) continue;
                ctx.chat(r.name(), text);
                passOnChat(h, r.name(), text);
            },
            .command => |command| {
                if (command.line.len > commands.max_line_len) continue;
                // from where the player is
                var from: [3]f64 = ctx.spawn;
                if (self.remote(event.client)) |r| {
                    if (r.entity) |e| from = ctx.game.registry.get(entities.Body, e).motion.position;
                }
                const result = commands.run(
                    &ctx.world.terrain,
                    from,
                    command.creative,
                    command.line,
                );
                server.send(event.client, .reliable, .{ .command_result = .{
                    .text = result.text(),
                    .found = result.found,
                    .teleport = result.teleport,
                } }) catch |err| log.warn("answering a command failed: {t}", .{err});
            },
        },
        .disconnected => |reason| {
            const index = self.peerIndex(h, event.client) orelse continue;
            if (self.remote(event.client)) |r| {
                log.info("{s} left: {t} {s}", .{ r.name(), reason.kind, reason.message });
                ctx.left(r.name());
            }
            var peer = h.peers.swapRemove(index);
            if (peer.sync) |*sync| sync.deinit(self.gpa);
            if (self.remote(event.client)) |r| if (r.entity) |e| {
                savePlayer(ctx.world, ctx.game, r);
                ctx.game.removePlayer(e);
            };
            self.removeRemote(event.client);
            server.broadcast(.reliable, .{ .left = event.client }) catch |err| {
                log.warn("telling players someone left failed: {t}", .{err});
            };
        },
    };

    for (ctx.edits) |edit| try self.passOn(h, edit);
    for (edits.items) |edit| try self.passOn(h, edit);
    if (self.skin_unsent and h.playing) {
        self.skin_unsent = false;
        server.broadcast(.reliable, .{ .skin = .{
            .id = protocol.host_id,
            .png = self.own_skin.items,
        } }) catch |err| log.warn("sending the skin failed: {t}", .{err});
    }
    {
        // to those joining, all of the plan goes at the end
        const game: *Game = ctx.game;
        var plan = try game.blueprint.takeChanged(&game.registry, arena);
        while (plan.len > 0) {
            const part = plan[0..@min(plan.len, protocol.max_plan)];
            plan = plan[part.len..];
            for (h.peers.items) |*peer| if (peer.sync == null) {
                server.send(peer.id, .reliable, .{ .plan = part }) catch |err| {
                    log.warn("sending the blueprint failed: {t}", .{err});
                };
            };
        }
    }
    for (h.peers.items) |*peer| self.continueSync(h, peer, ctx) catch |err| {
        log.err("sending the world failed: {t}", .{err});
        server.kick(peer.id, "the host couldn't send the world");
    };

    const now = server.time();
    for (self.players.items) |*r| {
        if (r.entity == null) continue;
        if (!r.you_due and now - r.last_you_ns < pose_interval) continue;
        sendYou(server, r, ctx.game);
        r.you_due = false;
        r.last_you_ns = now;
        r.events = .{};
    }
    if (now - self.last_pose_ns >= pose_interval) {
        self.last_pose_ns = now;
        for (self.players.items) |*r| {
            if (r.entity == null) continue;
            try sendSeen(server, r, ctx.game, arena, now);
        }
        var poses: std.ArrayList(protocol.PlayerPose) = .empty;
        if (h.playing) try poses.append(arena, .{ .id = protocol.host_id, .pose = ctx.pose });
        for (self.players.items) |*r| {
            const newest = r.poses.newest() orelse continue;
            try poses.append(arena, .{
                .id = r.id,
                .pose = newest,
                .step = r.inbox.applied orelse 0,
            });
        }
        server.broadcast(.sequenced, .{ .players = .{
            .time = now,
            .time_of_day = ctx.time_of_day,
            .peaceful = ctx.game.peaceful,
            .difficulty = ctx.game.difficulty,
            .poses = poses.items,
        } }) catch |err| log.warn("sending poses failed: {t}", .{err});
    }
    if (now - self.last_settlements_ns >= settlements_interval) {
        self.last_settlements_ns = now;
        try self.sendSettlements(server, ctx.game, arena);
    }
    server.flush();
}

/// Tells the joined players about the settlements, those who know something else of them.
fn sendSettlements(self: *Session, server: *Net.Server, game: *Game, arena: Allocator) !void {
    if (self.players.items.len == 0) return;
    const reg = &game.registry;
    var all: std.ArrayList(protocol.Settlement) = .empty;
    var hash: std.hash.Wyhash = .init(0);
    const them = reg.storageConst(entities.Settlement);
    for (them.entities.items, them.values.items) |e, settlement| {
        if (all.items.len == protocol.max_settlements) break;
        const about = Settlements.about(reg, e);
        var buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
        const stock = Settlements.stored(reg, &game.containers, e, &buf);
        const kinds = try arena.alloc(
            protocol.Settlement.Kind,
            @min(stock.len, Settlements.Told.max_kinds),
        );
        for (kinds, stock[0..kinds.len]) |*to, kind| {
            to.* = .{ .item = kind.item, .count = kind.count };
            std.hash.autoHash(&hash, to.*);
        }
        const one: protocol.Settlement = .{
            .hearth = settlement.cell,
            .villagers = @intCast(@min(about.villagers, std.math.maxInt(u16))),
            .beds = @intCast(@min(about.beds, std.math.maxInt(u16))),
            .stored = kinds,
        };
        std.hash.autoHash(&hash, .{ one.hearth, one.villagers, one.beds });
        try all.append(arena, one);
    }
    // 0 is for nothing told, and with no settlements there is nothing to tell
    const now_told = if (all.items.len == 0) 0 else hash.final() | 1;
    for (self.players.items) |*r| {
        if (r.entity == null or r.told == now_told) continue;
        server.send(r.id, .reliable, .{ .settlements = all.items }) catch |err| {
            log.warn("telling a player of the settlements failed: {t}", .{err});
            continue;
        };
        r.told = now_told;
    }
}

/// The host's settlements, in place of those heard of before.
fn heardSettlements(all: []const protocol.Settlement, game: *Game) !void {
    game.settlements.clear(&game.registry);
    for (all[0..@min(all.len, protocol.max_settlements)]) |one| {
        // coordinates around it must not overflow
        for (one.hearth) |v| {
            if (@abs(v) > 1 << 30) break;
        } else {
            var told: Settlements.Told = .{ .villagers = one.villagers, .beds = one.beds };
            for (one.stored) |kind| {
                if (told.kind_count == told.kinds.len) break;
                if (!kind.item.isNamed()) continue;
                told.kinds[told.kind_count] = .{ .item = kind.item, .count = kind.count };
                told.kind_count += 1;
            }
            try game.settlements.hear(&game.registry, one.hearth, told);
        }
    }
}

/// Starts sending the world to a player just accepted: its seed and every saved chunk,
/// with the edits since the world was last saved stored first.
fn welcome(self: *Session, h: *Host, id: ClientId, name: []const u8, ctx: anytype) !void {
    const world: *World = ctx.world;
    try world.saveAll();
    try world.save.readAll();
    var chunks: std.ArrayList(Chunk.Pos) = .empty;
    errdefer chunks.deinit(self.gpa);
    var it = world.save.encodedChunks();
    while (it.next()) |entry| try chunks.append(self.gpa, entry.key_ptr.*);

    const server = h.server;
    try server.send(id, .reliable, .{ .welcome = .{
        .seed = world.terrain.seed,
        .creative = ctx.creative,
        .spawn = ctx.spawn,
        .you = id,
        .chunks = @intCast(chunks.items.len),
    } });
    // who's here already, and to them, who came
    if (h.playing) try server.send(id, .reliable, .{ .joined = .{ .id = protocol.host_id, .name = protocol.host_name } });
    for (self.players.items) |*r| {
        try server.send(id, .reliable, .{ .joined = .{ .id = r.id, .name = r.name() } });
    }
    try server.broadcastExcept(id, .reliable, .{ .joined = .{ .id = id, .name = name } });
    // and what they look like
    if (h.playing) try server.send(
        id,
        .reliable,
        .{ .skin = .{ .id = protocol.host_id, .png = self.own_skin.items } },
    );
    for (self.players.items) |*r| {
        if (r.skin_png.len == 0) continue;
        try server.send(id, .reliable, .{ .skin = .{ .id = r.id, .png = r.skin_png } });
    }

    try h.peers.ensureUnusedCapacity(self.gpa, 1);
    try self.players.ensureUnusedCapacity(self.gpa, 1);
    h.peers.appendAssumeCapacity(.{ .id = id, .sync = .{ .chunks = chunks } });
    var r: Remote = .{ .id = id };
    r.setName(name);
    self.players.appendAssumeCapacity(r);
    log.info("{s} joined; sending {d} chunks", .{ name, chunks.items.len });
}

/// Sends a joining player more of the world, as far as their send queue has room; then
/// the edits made meanwhile, and `ready`.
fn continueSync(self: *Session, h: *Host, peer: *Peer, ctx: anytype) !void {
    const world: *const World = ctx.world;
    const sync = &(peer.sync orelse return);
    const server = h.server;
    while (server.pendingBytes(peer.id) < sync_window) {
        const pos = sync.chunks.pop() orelse break;
        // the save keeps the chunk's newest stored blocks; later edits are in `edits`
        const data = world.save.chunks.get(pos) orelse continue;
        try server.send(peer.id, .reliable, .{ .chunk = .{
            .pos = .{ pos.x, pos.y, pos.z },
            .data = data,
        } });
    }
    if (sync.chunks.items.len > 0) return;
    for (sync.edits.items) |edit| try server.send(peer.id, .reliable, .{ .block = edit });
    {
        const game: *Game = ctx.game;
        const all = try game.blueprint.sharedAll(&game.registry, self.gpa);
        defer self.gpa.free(all);
        var plan = all;
        while (plan.len > 0) {
            const part = plan[0..@min(plan.len, protocol.max_plan)];
            plan = plan[part.len..];
            try server.send(peer.id, .reliable, .{ .plan = part });
        }
    }
    // in the game from now on: as they left it, if they played here before
    const r = self.remote(peer.id) orelse return error.NoSuchPlayer;
    const game: *Game = ctx.game;
    const saved = ctx.world.save.readJoined(r.name());
    const creative = if (saved) |p| p.creative else ctx.creative;
    const e = try game.addPlayer(if (saved) |p| p.position else ctx.spawn, if (creative) .creative else .survival);
    r.entity = e;
    if (saved) |p| {
        game.registry.get(entities.Body, e).setFlying(p.flying and creative);
        game.registry.get(entities.Health, e).points = @min(p.health, Game.max_health);
        game.registry.get(entities.Hunger, e).points = @min(p.hunger, Game.max_hunger);
        game.registry.get(Game.Seat, e).inventory = p.inventory;
        r.yaw = p.yaw;
        r.pitch = p.pitch;
    }
    // seen standing there before their first step
    r.poses.push(server.time(), poseOf(game, r));
    r.you_due = true;
    try server.send(peer.id, .reliable, .ready);
    sync.deinit(self.gpa);
    peer.sync = null;
}

/// how often what players are told of the settlements is looked at, in nanoseconds
const settlements_interval = std.time.ns_per_s / 2;

/// how far from a player (blocks, any way) the shades and dropped items they're sent are
pub const seen_distance = 64;

/// Sends a joined player the shades, villagers and dropped items near them, in parts.
fn sendSeen(server: *Net.Server, r: *Remote, game: *Game, arena: Allocator, now: i64) !void {
    const reg = &game.registry;
    const center = reg.get(entities.Body, r.entity.?).motion.position;
    var seen: std.ArrayList(protocol.Seen) = .empty;
    const most = protocol.seen_per_part * protocol.max_parts;
    {
        var it = reg.view(.{ entities.Body, entities.Shade });
        while (it.next()) |e| {
            const body = it.get(entities.Body, e);
            if (!within(center, body.motion.position) or seen.items.len == most) continue;
            try seen.append(arena, .{
                .id = e,
                .pos = body.motion.position,
                .what = .{ .shade = .{
                    .yaw = it.get(entities.Shade, e).yaw,
                    .hurting = if (reg.tryGet(entities.Health, e)) |hp| hp.hurting() else false,
                } },
            });
        }
    }
    {
        var it = reg.view(.{ entities.Body, entities.Villager });
        while (it.next()) |e| {
            const body = it.get(entities.Body, e);
            if (!within(center, body.motion.position) or seen.items.len == most) continue;
            const own = it.get(entities.Villager, e);
            try seen.append(arena, .{
                .id = e,
                .pos = body.motion.position,
                .what = .{ .villager = .{
                    .yaw = own.yaw,
                    .pitch = own.pitch,
                    .who = own.who,
                    .home = own.home,
                    .following = own.following,
                    .job = own.job,
                    .lacks = own.lacks,
                    .hungry = own.hungry(),
                    .out = own.out,
                } },
            });
        }
    }
    {
        var it = reg.view(.{entities.Item});
        while (it.next()) |e| {
            const item = it.get(entities.Item, e);
            if (!within(center, item.motion.position) or seen.items.len == most) continue;
            try seen.append(arena, .{
                .id = e,
                .pos = item.motion.position,
                .what = .{ .item = item.stack },
            });
        }
    }
    r.seen_seq +%= 1;
    const parts: u8 = @intCast(@max(1, std.math.divCeil(usize, seen.items.len, protocol.seen_per_part) catch unreachable));
    for (0..parts) |part| {
        const from = part * protocol.seen_per_part;
        const to = @min(seen.items.len, from + protocol.seen_per_part);
        server.send(r.id, .unreliable, .{ .entities = .{
            .time = now,
            .seq = r.seen_seq,
            .part = @intCast(part),
            .parts = parts,
            .seen = seen.items[from..to],
        } }) catch |err| log.warn("sending what's near a player failed: {t}", .{err});
    }
}

fn within(a: @Vector(3, f64), b: @Vector(3, f64)) bool {
    const d = @abs(a - b);
    return @reduce(.Max, d) <= seen_distance;
}

/// A part of what's near the player: their mirrors of the host's shades and items are
/// made or moved, and once every part of a look round is in, those it left out go.
fn heardSeen(self: *Session, c: *Client, msg: protocol.Entities, game: *Game) !void {
    if (msg.parts == 0 or msg.parts > protocol.max_parts or msg.part >= msg.parts) return;
    // an old look round (unreliable messages may come late)
    if (c.seen_seq != 0 and msg.seq -% c.seen_seq > std.math.maxInt(u32) / 2) return;
    if (msg.seq != c.seen_seq) {
        c.seen_seq = msg.seq;
        c.parts_seen = 0;
    }
    c.parts_seen |= @as(u32, 1) << @intCast(msg.part);
    const reg = &game.registry;
    for (msg.seen) |one| {
        const local = c.mirrors.get(one.id) orelse try self.mirror(c, one, game);
        // a shade can't turn into something else, but a handle can be reused once it's gone
        const mirrored = reg.tryGet(entities.Mirrored, local) orelse continue;
        const same = switch (one.what) {
            .shade => reg.has(entities.Shade, local),
            .villager => reg.has(entities.Villager, local),
            .item => reg.has(entities.Item, local),
        };
        if (!same) {
            self.unmirror(c, one.id, game);
            continue;
        }
        mirrored.seq = msg.seq;
        mirrored.poses.push(msg.time, .{
            .pos = one.pos,
            .yaw = switch (one.what) {
                .shade => |shade| shade.yaw,
                .villager => |villager| villager.yaw,
                .item => 0,
            },
        });
        switch (one.what) {
            .shade => |shade| reg.get(entities.Health, local).hurt_timer = if (shade.hurting) 1 else 0,
            .item => |stack| reg.get(entities.Item, local).stack = stack,
            .villager => |villager| tellVillager(reg.get(entities.Villager, local), villager),
        }
    }
    const all = if (msg.parts == 32) std.math.maxInt(u32) else (@as(u32, 1) << @intCast(msg.parts)) - 1;
    if (c.parts_seen != all) return;
    var it = reg.view(.{entities.Mirrored});
    while (it.next()) |e| {
        const mirrored = it.get(entities.Mirrored, e);
        if (mirrored.seq != c.seen_seq) {
            _ = c.mirrors.remove(mirrored.id);
            reg.destroy(e);
        }
    }
}

/// What the host says of a villager, but for how they turn, which is smoothed.
fn tellVillager(own: *entities.Villager, said: protocol.Seen.Villager) void {
    own.pitch = said.pitch;
    own.who = said.who;
    own.home = said.home;
    own.following = said.following;
    own.job = said.job;
    own.fed = if (said.hungry) 0 else 1;
    own.out = said.out;
    own.lacks = if (said.lacks) |item| if (item.isNamed()) item else null else null;
}

/// Our own entity for one of the host's shades, villagers or dropped items.
fn mirror(self: *Session, c: *Client, one: protocol.Seen, game: *Game) !Entity {
    const reg = &game.registry;
    const e = try reg.create();
    errdefer reg.destroy(e);
    _ = try reg.emplace(entities.Mirrored, e, .{ .id = one.id, .seq = 0 });
    switch (one.what) {
        .shade => |shade| {
            _ = try reg.emplace(entities.Body, e, .init(one.pos));
            _ = try reg.emplace(entities.Shade, e, .{ .yaw = shade.yaw });
            _ = try reg.emplace(entities.Health, e, .full(1));
        },
        .villager => |villager| {
            _ = try reg.emplace(entities.Body, e, .init(one.pos));
            _ = try reg.emplace(entities.Villager, e, .{
                .who = villager.who,
                .anchor = .{ 0, 0, 0 },
                .yaw = villager.yaw,
            });
        },
        .item => |stack| {
            _ = try reg.emplace(entities.Item, e, .{
                .stack = stack,
                .motion = .init(one.pos, .{ 0, 0, 0 }),
                .pickup_delay = std.math.inf(f32),
            });
            _ = try reg.emplace(entities.Lifetime, e, .{ .max = std.math.inf(f32) });
        },
    }
    try c.mirrors.put(self.gpa, one.id, e);
    return e;
}

fn unmirror(_: *Session, c: *Client, id: Entity, game: *Game) void {
    const e = c.mirrors.get(id) orelse return;
    _ = c.mirrors.remove(id);
    game.registry.destroy(e);
}

/// In a joined game, puts the host's shades, villagers and dropped items where they were a moment
/// ago (as other players are drawn), `seconds` after the last frame.
pub fn placeMirrors(self: *Session, game: *Game, seconds: f32) void {
    const time = self.drawTime() orelse return;
    const reg = &game.registry;
    var it = reg.view(.{entities.Mirrored});
    while (it.next()) |e| {
        const glimpse = it.get(entities.Mirrored, e).poses.at(time) orelse continue;
        const pos: @Vector(3, f64) = glimpse.pos;
        if (reg.tryGet(entities.Body, e)) |body| {
            const moved = pos - body.motion.position;
            body.motion.prev_position = pos;
            body.motion.position = pos;
            if (reg.tryGet(entities.Shade, e)) |shade| {
                shade.yaw = glimpse.yaw;
                shade.stride += @floatCast(@sqrt(moved[0] * moved[0] + moved[2] * moved[2]));
            }
            if (reg.tryGet(entities.Villager, e)) |villager| {
                villager.yaw = glimpse.yaw;
                villager.walk.update(
                    @floatCast(@sqrt(moved[0] * moved[0] + moved[2] * moved[2])),
                    seconds,
                );
            }
        }
        if (reg.tryGet(entities.Item, e)) |item| {
            item.motion.prev_position = pos;
            item.motion.position = pos;
        }
        if (reg.tryGet(entities.Lifetime, e)) |life| life.age += seconds;
        if (reg.tryGet(entities.Health, e)) |hp| hp.tick(seconds);
    }
}

/// Where a joined player is and looks, as the host has them.
fn poseOf(game: *Game, r: *const Remote) Pose {
    const body = game.registry.get(entities.Body, r.entity.?);
    return .{
        .pos = body.motion.position,
        .yaw = r.yaw,
        .pitch = r.pitch,
        .flying = body.flying,
    };
}

/// Tells a joined player where they are and what they carry, after their last step.
fn sendYou(server: *Net.Server, r: *Remote, game: *Game) void {
    const e = r.entity.?;
    const reg = &game.registry;
    const health = reg.get(entities.Health, e).*;
    if (health.points < r.sent_health) r.events.hurt = true;
    r.sent_health = health.points;
    const seat = reg.get(Game.Seat, e);
    var chest: []const Stack = &.{};
    var furnace: ?entities.Furnace = null;
    if (seat.container) |pos| if (game.containers.get(pos)) |c| {
        if (reg.tryGet(entities.Furnace, c)) |f| furnace = f.*;
        if (reg.tryGet(entities.Chest, c)) |box| chest = &box.slots;
    };
    server.send(r.id, .sequenced, .{ .you = .{
        .step = r.inbox.applied orelse 0,
        .body = reg.get(entities.Body, e).*,
        .health = health,
        .hunger = reg.get(entities.Hunger, e).*,
        .seat = seat.*,
        .chest = chest,
        .furnace = furnace,
        .events = r.events,
    } }) catch |err| log.warn("telling a player where they are failed: {t}", .{err});
}

/// Passes a block edit on to every player: now to those playing, after their world to
/// those still joining.
fn passOn(self: *Session, h: *Host, edit: Edit) !void {
    for (h.peers.items) |*peer| {
        if (peer.sync) |*sync| {
            try sync.edits.append(self.gpa, edit);
        } else {
            h.server.send(peer.id, .reliable, .{ .block = edit }) catch |err| {
                log.warn("sending a block edit failed: {t}", .{err});
            };
        }
    }
}

fn updateClient(self: *Session, c: *Client, arena: Allocator, ctx: anytype) !Outcome {
    const client = c.client;
    for (try client.poll(arena)) |event| switch (event) {
        .connected => {},
        .message => |msg| switch (msg) {
            .welcome => |w| {
                c.you = w.you;
                c.chunks_total = w.chunks;
                try ctx.welcome(w);
            },
            .chunk => |chunk| {
                const pos: Chunk.Pos = .{ .x = chunk.pos[0], .y = chunk.pos[1], .z = chunk.pos[2] };
                try ctx.world.save.putEncoded(pos, chunk.data);
                c.chunks_received += 1;
            },
            .ready => {
                c.ready = true;
                ctx.ready();
            },
            .block => |edit| try ctx.world.setBlockAnywhere(
                edit.at[0],
                edit.at[1],
                edit.at[2],
                edit.id,
            ),
            .joined => |p| {
                if (c.you != null and p.id.eql(c.you.?)) continue;
                const r = try self.remoteOrAdd(p.id);
                r.setName(p.name);
                log.info("{s} is playing", .{p.name});
                // before that, it's who was here already
                if (c.ready) ctx.joined(r.name());
            },
            .left => |id| {
                if (self.remote(id)) |r| {
                    log.info("{s} left", .{r.name()});
                    if (c.ready) ctx.left(r.name());
                }
                self.removeRemote(id);
            },
            .skin => |s| {
                if (c.you != null and s.id.eql(c.you.?)) continue;
                if (!protocol.validSkin(s.png)) continue;
                try (try self.remoteOrAdd(s.id)).setSkin(self.gpa, s.png);
            },
            .plan => |plan| {
                const game: *Game = ctx.game;
                for (plan) |one| try game.blueprint.setShared(&game.registry, one, true);
            },
            .chat => |said| if (protocol.validChat(said.text)) ctx.chat(said.name, said.text),
            .command_result => |result| ctx.commandResult(result),
            .you => |you| try reconcile(c, you, ctx),
            .entities => |part| try self.heardSeen(c, part, ctx.game),
            .settlements => |all| try heardSettlements(all, ctx.game),
            .players => |players| {
                ctx.setTimeOfDay(players.time_of_day);
                ctx.game.peaceful = players.peaceful;
                ctx.game.difficulty = players.difficulty;
                for (players.poses) |p| {
                    if (c.you != null and p.id.eql(c.you.?)) {
                        c.outbox.ack(p.step);
                        continue;
                    }
                    (try self.remoteOrAdd(p.id)).poses.push(players.time, p.pose);
                }
            },
        },
        .disconnected => |reason| {
            const text = describe(reason);
            c.end_len = @min(text.len, c.end_buf.len);
            @memcpy(c.end_buf[0..c.end_len], text[0..c.end_len]);
            return .ended;
        },
    };

    if (c.ready) {
        if (self.skin_unsent) {
            self.skin_unsent = false;
            client.send(.reliable, .{ .skin = self.own_skin.items }) catch |err| {
                log.warn("sending the skin failed: {t}", .{err});
            };
        }
        const game: *Game = ctx.game;
        var plan = try game.blueprint.takeChanged(&game.registry, arena);
        while (plan.len > 0) {
            const part = plan[0..@min(plan.len, protocol.max_plan)];
            plan = plan[part.len..];
            client.send(.reliable, .{ .plan = part }) catch |err| {
                log.warn("sending the blueprint failed: {t}", .{err});
            };
        }
        // every step the host lacks, each frame, so a lost one goes again with the next
        if (c.outbox.pending().len > 0) {
            client.send(.sequenced, .{ .inputs = .{
                .last = c.outbox.last,
                .steps = c.outbox.pending(),
            } }) catch |err| log.warn("sending the steps failed: {t}", .{err});
        }
    }
    client.flush();
    return .ok;
}

/// The host says where the player is after their step `you.step`: start from there,
/// and run the steps it hasn't had again.
fn reconcile(c: *Client, you: protocol.You, ctx: anytype) !void {
    c.outbox.ack(you.step);
    const game: *Game = ctx.game;
    const before = game.bodyConst().motion.position;
    game.body().* = you.body;
    game.health().* = you.health;
    game.hunger().* = you.hunger;
    game.seat().* = you.seat;
    // the open chest or furnace, as the host has it
    if (you.seat.container) |pos| {
        const id: BlockId = if (you.furnace != null) .furnace else .chest;
        const e = try game.containers.getOrCreate(&game.registry, pos, id);
        if (you.furnace) |f| {
            if (game.registry.tryGet(entities.Furnace, e)) |furnace| furnace.* = f;
        } else if (game.registry.tryGet(entities.Chest, e)) |chest| {
            const n = @min(chest.slots.len, you.chest.len);
            @memcpy(chest.slots[0..n], you.chest[0..n]);
        }
    }
    var it = c.outbox.steps();
    while (it.next()) |read| try ctx.predict(read.kind, read.tick);
    ctx.corrected(before - game.bodyConst().motion.position);
    ctx.heard(you.events);
}

/// What to tell the player about a lost connection.
fn describe(reason: protocol.DisconnectReason) []const u8 {
    if (reason.message.len > 0) return reason.message;
    return switch (reason.kind) {
        .left, .server_shutdown => "the host stopped the game",
        .kicked => "kicked by the host",
        .rejected => "the host turned the join down",
        .server_full => "the game is full",
        .version_mismatch => "the host runs another version of the game",
        .timed_out => "the connection timed out",
        .too_slow => "the connection was too slow",
        .protocol_error => "the host sent something this game doesn't understand",
        else => "the connection was lost",
    };
}

/// Draws the other players where they were a moment ago, in their skins from
/// `library` (see `updateSkins`).
pub fn drawPlayers(
    self: *Session,
    batch: *sprites.Batch,
    camera: @Vector(3, f64),
    library: *const skin.Library,
    light: anytype,
) void {
    const time = self.drawTime() orelse return;
    for (self.players.items) |*r| {
        const pose = r.poses.at(time) orelse continue;
        if (r.drawn_at) |was| {
            const dx = pose.pos[0] - was[0];
            const dz = pose.pos[2] - was[2];
            const dt: f32 = @floatCast(@as(f64, @floatFromInt(time - r.drawn_time)) / std.time.ns_per_s);
            r.walk.update(@floatCast(@sqrt(dx * dx + dz * dz)), dt);
        }
        r.drawn_at = pose.pos;
        r.drawn_time = time;
        const slot = r.skin_slot;
        figures.drawPlayer(batch, camera, pose, r.walk, .{
            .slot = slot,
            .model = library.skins[slot].model,
            .shell = &library.shells[slot],
        }, light);
    }
}

/// The host's time others are drawn at: a moment ago, so there are two poses heard to
/// draw them between. Null for a client that hasn't heard the host's clock.
fn drawTime(self: *const Session) ?i64 {
    return switch (self.role) {
        .host => |h| h.server.time() - interp_delay,
        .client => |c| blk: {
            const now = c.client.serverTime() orelse return null;
            const rtt = c.client.roundTrip() orelse std.Io.Duration.zero;
            const half_rtt: i64 = @intCast(@divTrunc(rtt.nanoseconds, 2));
            break :blk now - half_rtt - interp_delay;
        },
    };
}

fn nameTaken(self: *const Session, name: []const u8, host_plays: bool) bool {
    if (host_plays and std.ascii.eqlIgnoreCase(name, protocol.host_name)) return true;
    for (self.players.items) |*r| if (std.ascii.eqlIgnoreCase(r.name(), name)) return true;
    return false;
}

fn remote(self: *Session, id: ClientId) ?*Remote {
    for (self.players.items) |*r| if (r.id.eql(id)) return r;
    return null;
}

fn remoteOrAdd(self: *Session, id: ClientId) !*Remote {
    if (self.remote(id)) |r| return r;
    try self.players.append(self.gpa, .{ .id = id });
    return &self.players.items[self.players.items.len - 1];
}

fn removeRemote(self: *Session, id: ClientId) void {
    for (self.players.items, 0..) |*r, i| if (r.id.eql(id)) {
        r.deinit(self.gpa);
        _ = self.players.swapRemove(i);
        return;
    };
}

fn peerIndex(_: *const Session, h: *const Host, id: ClientId) ?usize {
    for (h.peers.items, 0..) |peer, i| if (peer.id.eql(id)) return i;
    return null;
}

const testing = std.testing;

fn testPose(x: f64, yaw: f32) Pose {
    return .{ .pos = .{ x, 0, 0 }, .yaw = yaw, .pitch = 0, .flying = false };
}

/// A player's side of a test game: a world and a game without a window.
const TestSide = struct {
    world: *World,
    game: *Game,
    area: game_input.Step.AreaSize = test_area,
    edits: []const Edit = &.{},
    pose: Pose = testPose(0, 0),
    creative: bool = true,
    spawn: [3]f64 = .{ 0.5, 80, 0.5 },
    time_of_day: f32 = 6,
    welcomed: ?protocol.Welcome = null,
    is_ready: bool = false,
    /// the last command answer heard, and where it said the biome is
    answer_buf: [160]u8 = undefined,
    answer_len: usize = 0,
    answer_found: ?[3]f64 = null,
    /// the chat, and who came and went, a line each
    chat_buf: [512]u8 = undefined,
    chat_len: usize = 0,
    /// what the host said happened to the player
    events: Game.TickEvents = .{},
    /// on the host: step the world (shades, items) each update, at night
    step_world: bool = false,
    /// on a client: take a step (standing still) each update, as a player does
    keep_stepping: bool = false,

    fn init(seed: u64) !TestSide {
        const world = try testing.allocator.create(World);
        errdefer testing.allocator.destroy(world);
        world.* = try World.init(testing.allocator, testing.io, seed);
        errdefer world.deinit();
        const game = try testing.allocator.create(Game);
        errdefer testing.allocator.destroy(game);
        game.* = try Game.init(testing.allocator, .{ 0.5, 80, 0.5 });
        return .{ .world = world, .game = game };
    }

    fn deinit(self: *TestSide) void {
        self.world.deinit();
        testing.allocator.destroy(self.world);
        self.game.deinit();
        testing.allocator.destroy(self.game);
    }

    pub fn welcome(self: *TestSide, w: protocol.Welcome) !void {
        // as `World.regenerate` does, without the GPU
        self.world.deinit();
        self.world.* = try World.init(testing.allocator, testing.io, w.seed);
        self.game.setMode(if (w.creative) .creative else .survival);
        self.welcomed = w;
    }

    pub fn ready(self: *TestSide) void {
        self.is_ready = true;
    }

    pub fn setTimeOfDay(self: *TestSide, hours: f32) void {
        self.time_of_day = hours;
    }

    pub fn commandResult(self: *TestSide, result: protocol.CommandResult) void {
        self.answer_len = @min(result.text.len, self.answer_buf.len);
        @memcpy(self.answer_buf[0..self.answer_len], result.text[0..self.answer_len]);
        self.answer_found = result.found;
    }

    pub fn chat(self: *TestSide, name: []const u8, text: []const u8) void {
        self.hear("<{s}> {s}\n", .{ name, text });
    }

    pub fn joined(self: *TestSide, name: []const u8) void {
        self.hear("{s} joined\n", .{name});
    }

    pub fn left(self: *TestSide, name: []const u8) void {
        self.hear("{s} left\n", .{name});
    }

    fn hear(self: *TestSide, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(self.chat_buf[self.chat_len..], fmt, args) catch unreachable;
        self.chat_len += written.len;
    }

    fn chatHeard(self: *const TestSide) []const u8 {
        return self.chat_buf[0..self.chat_len];
    }

    pub fn predict(self: *TestSide, kind: game_input.Step.Kind, tick: game_input.TickInput) !void {
        try steps.predict(self.game, self.world, .{ .kind = kind, .tick = tick }, self.area);
    }

    pub fn corrected(_: *TestSide, _: [3]f64) void {}

    pub fn heard(self: *TestSide, events: Game.TickEvents) void {
        self.events.add(events);
    }

    /// The player takes a step at once, and sends it to the host.
    fn step(self: *TestSide, session: *Session, tick: game_input.TickInput) !void {
        try self.predict(.tick, tick);
        session.addStep(.tick, tick);
    }

    fn answer(self: *const TestSide) []const u8 {
        return self.answer_buf[0..self.answer_len];
    }
};

/// one layer of sky (y 192 to 223), quick to generate
const test_area: game_input.Step.AreaSize = .{ .radius = 1, .min_y = 6, .max_y = 6 };

/// Generates the chunks of `test_area` around the column at (0, 0).
fn loadSky(world: *World) !void {
    const area = @import("../world.zig").Area.around(.{ 0.5, 200, 0.5 }, 1, 6, 6);
    try area.load(world);
}

fn localhost(port: u16) std.Io.net.IpAddress {
    return .{ .ip4 = .loopback(port) };
}

/// Updates both sides until `done` says so, or fails after a few seconds.
fn runUntil(
    host_session: *Session,
    host_side: *TestSide,
    client_session: *Session,
    client_side: *TestSide,
    done: anytype,
) !void {
    for (0..5000) |_| {
        if (host_side.step_world) try host_side.game.stepWorld(host_side.world, 0, steps.dt);
        if (client_side.keep_stepping and client_session.role.client.ready) {
            try client_side.step(client_session, .{});
        }
        _ = try host_session.update(host_side);
        if (try client_session.update(client_side) == .ended) return error.Ended;
        host_side.edits = &.{};
        client_side.edits = &.{};
        if (done.check()) return;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TimedOut;
}

test "a joining player gets the host's edits, and edits go both ways" {
    var host_side: TestSide = try .init(7);
    defer host_side.deinit();
    // an edit in a loaded chunk, not saved yet, and one far away, in the save only
    const near: Chunk.Pos = .{ .x = 0, .y = 2, .z = 0 };
    try host_side.world.generateChunk(near);
    try host_side.world.setBlock(3, 2 * Chunk.size + 4, 5, .glass);
    try host_side.world.setBlockAnywhere(20 * Chunk.size + 1, 70, -9 * Chunk.size + 2, .planks);

    const host_session = try Session.host(testing.allocator, testing.io, 0);
    defer host_session.destroy();
    const port = host_session.status().hosting.port;
    var client_side: TestSide = try .init(1);
    defer client_side.deinit();
    const client_session = try Session.join(testing.allocator, testing.io, localhost(port), "alex");
    defer client_session.destroy();

    try runUntil(host_session, &host_side, client_session, &client_side, struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return d.side.is_ready;
        }
    }{ .side = &client_side });
    try testing.expectEqual(7, client_side.welcomed.?.seed);
    try testing.expectEqual(1, host_session.status().hosting.players);

    // the client's world has both edits once those chunks load
    const cw = client_side.world;
    try cw.generateChunk(near);
    try testing.expectEqual(.glass, cw.getBlock(3, 2 * Chunk.size + 4, 5).?);
    try cw.generateChunk(Chunk.Pos.fromBlock(20 * Chunk.size + 1, 70, -9 * Chunk.size + 2));
    try testing.expectEqual(.planks, cw.getBlock(20 * Chunk.size + 1, 70, -9 * Chunk.size + 2).?);

    // the host places; the client sees it, and where the host is
    try host_side.world.setBlock(4, 2 * Chunk.size + 4, 5, .lamp);
    const place = [_]Edit{.{ .at = .{ 4, 2 * Chunk.size + 4, 5 }, .id = .lamp }};
    host_side.edits = &place;
    host_side.pose = testPose(42, 90);
    try runUntil(host_session, &host_side, client_session, &client_side, struct {
        world: *World,
        session: *Session,
        fn check(d: @This()) bool {
            const placed = d.world.getBlock(4, 2 * Chunk.size + 4, 5).? == .lamp;
            const r = d.session.remote(protocol.host_id) orelse return false;
            const newest = r.poses.newest() orelse return false;
            return placed and newest.pos[0] == 42;
        }
    }{ .world = cw, .session = client_session });
    try testing.expectEqualStrings("host", client_session.remote(protocol.host_id).?.name());
}

test "a second player with the same name is turned away" {
    var host_side: TestSide = try .init(7);
    defer host_side.deinit();
    const host_session = try Session.host(testing.allocator, testing.io, 0);
    defer host_session.destroy();
    const port = host_session.status().hosting.port;

    var first_side: TestSide = try .init(1);
    defer first_side.deinit();
    const first = try Session.join(testing.allocator, testing.io, localhost(port), "alex");
    defer first.destroy();
    try runUntil(host_session, &host_side, first, &first_side, struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return d.side.is_ready;
        }
    }{ .side = &first_side });

    var second_side: TestSide = try .init(1);
    defer second_side.deinit();
    const second = try Session.join(testing.allocator, testing.io, localhost(port), "ALEX");
    defer second.destroy();
    const never = struct {
        fn check(_: @This()) bool {
            return false;
        }
    }{};
    try testing.expectError(
        error.Ended,
        runUntil(host_session, &host_side, second, &second_side, never),
    );
    try testing.expectEqualStrings("that name is taken", second.endReason());
    try testing.expectEqual(null, second_side.welcomed);
}

/// The start of a 64×64 PNG: as much as `protocol.validSkin` looks at.
fn testSkinPng(comptime tag: u8) [25]u8 {
    var png: [25]u8 = undefined;
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    @memcpy(png[8..12], &[4]u8{ 0, 0, 0, 13 });
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], skin.size, .big);
    std.mem.writeInt(u32, png[20..24], skin.size, .big);
    png[24] = tag;
    return png;
}

test "skins go both ways and get a slot each" {
    var host_side: TestSide = try .init(7);
    defer host_side.deinit();
    const host_session = try Session.host(testing.allocator, testing.io, 0);
    defer host_session.destroy();
    const host_png = testSkinPng('h');
    try host_session.setSkin(&host_png);
    const port = host_session.status().hosting.port;
    var client_side: TestSide = try .init(1);
    defer client_side.deinit();
    const client_session = try Session.join(testing.allocator, testing.io, localhost(port), "alex");
    defer client_session.destroy();
    const client_png = testSkinPng('c');
    try client_session.setSkin(&client_png);
    // not a skin: the built-in one goes instead
    try testing.expectError(error.NotASkin, testDecoder.decode("nope"));

    try runUntil(host_session, &host_side, client_session, &client_side, struct {
        host: *Session,
        client: *Session,
        fn check(d: @This()) bool {
            const at_client = d.client.remote(protocol.host_id) orelse return false;
            if (d.host.players.items.len == 0) return false;
            const at_host = &d.host.players.items[0];
            return at_client.skin_png.len > 0 and at_host.skin_png.len > 0;
        }
    }{ .host = host_session, .client = client_session });
    try testing.expectEqual('h', client_session.remote(protocol.host_id).?.skin_png[24]);
    try testing.expectEqual('c', host_session.players.items[0].skin_png[24]);

    const library = try testing.allocator.create(skin.Library);
    defer testing.allocator.destroy(library);
    library.init();
    client_session.updateSkins(library, testDecoder);
    const slot = client_session.remote(protocol.host_id).?.skin_slot;
    try testing.expect(slot > skin.own_slot);
    // once they're gone, the slot is taken back
    client_session.removeRemote(protocol.host_id);
    client_session.updateSkins(library, testDecoder);
    try testing.expectEqual(null, library.owners[slot]);
}

const testDecoder = struct {
    fn decode(png: []const u8) !skin.Skin {
        if (png.len < 24) return error.NotASkin;
        return skin.default();
    }
};

test "a joined player's commands are run by the host" {
    var host_side: TestSide = try .init(7);
    defer host_side.deinit();
    const host_session = try Session.host(testing.allocator, testing.io, 0);
    defer host_session.destroy();
    const port = host_session.status().hosting.port;
    var client_side: TestSide = try .init(1);
    defer client_side.deinit();
    const client_session = try Session.join(testing.allocator, testing.io, localhost(port), "alex");
    defer client_session.destroy();
    const ready = struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return d.side.is_ready;
        }
    }{ .side = &client_side };
    try runUntil(host_session, &host_side, client_session, &client_side, ready);

    const answered = struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return d.side.answer_len > 0;
        }
    }{ .side = &client_side };
    client_session.sendCommand("/locate biome tropical", true);
    try runUntil(host_session, &host_side, client_session, &client_side, answered);
    try testing.expect(std.mem.startsWith(u8, client_side.answer(), "Nearest tropical coast: "));
    // found in the host's world, whose seed the client now has too
    const at = client_side.answer_found.?;
    const terrain = &client_side.world.terrain;
    try testing.expectEqual(.@"tropical coast", terrain.biomeAt(
        @intFromFloat(@floor(at[0])),
        @intFromFloat(@floor(at[2])),
    ));

    // the host checks the mode
    client_side.answer_len = 0;
    client_session.sendCommand("/tp 0 0", false);
    try runUntil(host_session, &host_side, client_session, &client_side, answered);
    try testing.expectEqualStrings("Commands need creative mode.", client_side.answer());
    try testing.expectEqual(null, client_side.answer_found);
}

/// Starts a host and a client joined to it, playing.
const TestGame = struct {
    host_side: TestSide,
    client_side: TestSide,
    host: *Session,
    client: *Session,

    fn start(self: *TestGame, creative: bool) !void {
        self.host_side = try .init(7);
        errdefer self.host_side.deinit();
        self.host_side.creative = creative;
        self.host_side.spawn = .{ 0.5, 200, 0.5 };
        try loadSky(self.host_side.world);
        self.host = try Session.host(testing.allocator, testing.io, 0);
        errdefer self.host.destroy();
        const port = self.host.status().hosting.port;
        self.client_side = try .init(1);
        errdefer self.client_side.deinit();
        self.client = try Session.join(testing.allocator, testing.io, localhost(port), "alex");
        errdefer self.client.destroy();
        try self.run(struct {
            side: *TestSide,
            fn check(d: @This()) bool {
                return d.side.is_ready;
            }
        }{ .side = &self.client_side });
        try loadSky(self.client_side.world);
        // the host's word on where they start
        try self.settle();
    }

    fn deinit(self: *TestGame) void {
        self.client.destroy();
        self.host.destroy();
        self.client_side.deinit();
        self.host_side.deinit();
    }

    fn run(self: *TestGame, done: anytype) !void {
        try runUntil(self.host, &self.host_side, self.client, &self.client_side, done);
    }

    /// Until the host has run every step the client took and said so.
    fn settle(self: *TestGame) !void {
        try self.run(struct {
            session: *Session,
            host: *Session,
            fn check(d: @This()) bool {
                const c = &d.session.role.client;
                if (d.host.players.items.len == 0) return false;
                const r = &d.host.players.items[0];
                return r.entity != null and !r.you_due and c.outbox.pending().len == 0 and
                    (r.inbox.applied orelse 0) == c.outbox.last;
            }
        }{ .session = self.client, .host = self.host });
        // and the `you` sent after the last has come (one lost is sent again after
        // `pose_interval`)
        for (0..80) |_| {
            _ = try self.host.update(&self.host_side);
            _ = try self.client.update(&self.client_side);
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
    }

    /// A stone floor at y 199 around the column at (0, 0), on both sides.
    fn floor(self: *TestGame) !void {
        var x: i32 = -8;
        while (x <= 8) : (x += 1) {
            var z: i32 = -8;
            while (z <= 8) : (z += 1) {
                try self.host_side.world.setBlock(x, 199, z, .stone);
                try self.client_side.world.setBlock(x, 199, z, .stone);
            }
        }
    }

    /// The client's player in the host's game.
    fn hostsBody(self: *TestGame) *Player {
        return self.host_side.game.registry.get(entities.Body, self.host.players.items[0].entity.?);
    }

    fn hostsSeat(self: *TestGame) *Game.Seat {
        return self.host_side.game.registry.get(Game.Seat, self.host.players.items[0].entity.?);
    }
};

test "the host moves a joined player by their steps; the player predicts and ends up there" {
    var t: TestGame = undefined;
    try t.start(true);
    defer t.deinit();
    try testing.expectEqual(t.hostsBody().motion.position, t.client_side.game.bodyConst().motion.position);

    // flying along: the client is there at once, before the host has heard
    var fly: game_input.TickInput = .{ .move = .{ .forward = 1, .up = 0.5 }, .yaw = 30 };
    _ = fly.add(.{ .set_flying = true });
    try t.client_side.step(t.client, fly);
    fly = .{ .move = .{ .forward = 1, .up = 0.5 }, .yaw = 30 };
    const start = t.client_side.game.bodyConst().motion.position;
    for (0..20) |_| try t.client_side.step(t.client, fly);
    const predicted = t.client_side.game.bodyConst().motion.position;
    try testing.expect(predicted[2] != start[2]);
    try t.settle();
    // the host moved them the same way, and its word changed nothing
    try testing.expectEqual(predicted, t.hostsBody().motion.position);
    try testing.expectEqual(predicted, t.client_side.game.bodyConst().motion.position);
    try testing.expect(t.hostsBody().flying);
    try testing.expectEqual(21, t.host.players.items[0].inbox.applied.?);

    // the host moves them elsewhere (a teleport there, say): the client goes with it
    t.hostsBody().* = .init(.{ 5.5, 200, 5.5 });
    t.host.players.items[0].you_due = true;
    try t.settle();
    try testing.expectEqual(@Vector(3, f64){ 5.5, 200, 5.5 }, t.client_side.game.bodyConst().motion.position);
}

test "a joined player digs and builds in the host's world, which everyone sees" {
    var t: TestGame = undefined;
    try t.start(true);
    defer t.deinit();
    try t.host_side.world.setBlock(0, 199, 0, .glass);
    try t.host_side.world.setBlock(4, 199, 0, .stone);
    const placed = [_]Edit{
        .{ .at = .{ 0, 199, 0 }, .id = .glass },
        .{ .at = .{ 4, 199, 0 }, .id = .stone },
    };
    t.host_side.edits = &placed;
    try t.settle();
    try testing.expectEqual(.glass, t.client_side.world.getBlock(0, 199, 0).?);

    // looking down at the glass from on it, in creative: one click breaks it
    var dig: game_input.TickInput = .{ .pitch = -90 };
    _ = dig.add(.break_start);
    try t.client_side.step(t.client, dig);
    try t.settle();
    try testing.expectEqual(.air, t.host_side.world.getBlock(0, 199, 0).?);
    try testing.expectEqual(.air, t.client_side.world.getBlock(0, 199, 0).?);
    try testing.expect(t.client_side.events.dug);

    // and a block put against the stone
    t.hostsSeat().inventory.slots[0] = .of(.planks, 1);
    var put: game_input.TickInput = .{};
    _ = put.add(.{ .build = .{ .cell = .{ 3, 199, 0 }, .item = .planks } });
    try t.client_side.step(t.client, put);
    try t.settle();
    try testing.expectEqual(.planks, t.host_side.world.getBlock(3, 199, 0).?);
    try testing.expectEqual(.planks, t.client_side.world.getBlock(3, 199, 0).?);
}

test "a joined player in survival can't build what they don't carry" {
    var t: TestGame = undefined;
    try t.start(false);
    defer t.deinit();
    try testing.expectEqual(.survival, t.client_side.game.seatConst().mode);
    try t.host_side.world.setBlock(4, 199, 0, .stone);
    try t.client_side.world.setBlock(4, 199, 0, .stone);
    var put: game_input.TickInput = .{};
    _ = put.add(.{ .build = .{ .cell = .{ 3, 199, 0 }, .item = .planks } });
    // the client even thinks it has some: the host knows better
    t.client_side.game.seat().inventory.slots[0] = .of(.planks, 5);
    try t.client_side.step(t.client, put);
    try t.settle();
    try testing.expectEqual(.air, t.host_side.world.getBlock(3, 199, 0).?);
    try testing.expectEqual(.air, t.client_side.world.getBlock(3, 199, 0).?);
    try testing.expectEqual(0, t.client_side.game.seatConst().inventory.countOf(.planks));
}

test "inventory clicks are predicted, and the host agrees" {
    var t: TestGame = undefined;
    try t.start(false);
    defer t.deinit();
    t.hostsSeat().inventory.slots[2] = .of(.planks, 10);
    t.host.players.items[0].you_due = true;
    try t.settle();
    try testing.expectEqual(10, t.client_side.game.seatConst().inventory.countOf(.planks));

    var click: game_input.TickInput = .{};
    _ = click.add(.open_inventory);
    _ = click.add(.{ .click_slot = .{ .slot = .{ .inventory = 2 }, .button = .left, .shift = false } });
    try t.client_side.step(t.client, click);
    // on the cursor at once
    try testing.expectEqual(10, t.client_side.game.seatConst().cursor.count);
    try t.settle();
    try testing.expectEqual(10, t.hostsSeat().cursor.count);
    try testing.expectEqual(10, t.client_side.game.seatConst().cursor.count);
    try testing.expectEqual(.inventory, t.client_side.game.seatConst().screen.?);
}

test "a shade on the host chases and hurts a joined player, who sees it" {
    var t: TestGame = undefined;
    try t.start(false);
    defer t.deinit();
    try t.floor();
    t.host_side.game.setPeaceful(false);
    const host_game = t.host_side.game;
    _ = try host_game.mobs.spawn(&host_game.registry, .{ 3.5, 200, 0.5 });
    t.host_side.step_world = true;
    t.client_side.keep_stepping = true;
    try t.run(struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return d.side.game.healthConst().points < Game.max_health;
        }
    }{ .side = &t.client_side });
    try testing.expect(t.client_side.events.hurt);
    try testing.expectEqual(1, Mobs.count(&t.client_side.game.registry));
    // drawn where the host has it, a moment ago
    t.client.placeMirrors(t.client_side.game, 0.016);
    var it = t.client_side.game.registry.view(.{ entities.Body, entities.Shade });
    const shade = it.next().?;
    const there = t.client_side.game.registry.get(entities.Body, shade).motion.position;
    try testing.expect(@abs(there[1] - 200) < 2);
}

test "a joined player sees the host's villagers and settlements, and gives them jobs" {
    var t: TestGame = undefined;
    try t.start(false);
    defer t.deinit();
    try t.floor();
    const Villagers = @import("../game.zig").Villagers;
    const Villager = entities.Villager;
    const host_game = t.host_side.game;
    const e = try Villagers.spawn(host_game, .{ 3.5, 200, 0.5 });
    t.host_side.step_world = true;
    t.client_side.keep_stepping = true;
    const seen_game = t.client_side.game;
    const Sees = struct {
        game: *Game,
        want: enum { villager, hungry, joins, home, builder },
        side: *TestSide,
        fn check(d: @This()) bool {
            const reg = &d.game.registry;
            const all = reg.storageConst(Villager).values.items;
            if (all.len == 0) return false;
            return switch (d.want) {
                .villager => true,
                .hungry => d.side.events.talk == .hungry,
                .joins => d.side.events.talk == .joins,
                .home => blk: {
                    const town = Settlements.nearest(reg, .{ 0, 200, 0 }) orelse break :blk false;
                    const about = Settlements.about(reg, town);
                    break :blk all[0].home != null and !all[0].following and
                        about.villagers == 1 and about.beds == 1;
                },
                .builder => all[0].job == .builder,
            };
        }
    };
    try t.run(Sees{ .game = seen_game, .want = .villager, .side = &t.client_side });
    try testing.expectEqual(1, seen_game.playerCount());
    t.client.placeMirrors(seen_game, 0.016);
    const mirrored = seen_game.registry.storageConst(Villager).entities.items[0];
    try testing.expectEqual(e, seen_game.registry.get(entities.Mirrored, mirrored).id);
    try testing.expectEqual(host_game.registry.get(Villager, e).who, seen_game.registry.get(Villager, mirrored).who);

    // a settlement on the host, with a chest
    try host_game.settlements.placed(&host_game.registry, .{ -4, 200, 0 }, .hearth);
    try host_game.settlements.placed(&host_game.registry, .{ -4, 200, 2 }, .bed);
    const chest = try host_game.containers.getOrCreate(&host_game.registry, .{ -4, 200, 4 }, .chest);
    host_game.registry.get(entities.Chest, chest).slots[0] = .of(.planks, 30);
    // the joined player talks to them, with food: the host decides
    t.hostsSeat().inventory.slots[t.hostsSeat().inventory.selected] = .of(.apple, 1);
    host_game.registry.get(entities.Body, e).* = .init(.{ 0.5, 200, -1.5 });
    host_game.registry.get(Villager, e).rest = 100;
    t.hostsBody().* = .init(.{ 0.5, 200, 0.5 });
    var use: game_input.TickInput = .{ .yaw = 0, .pitch = -10 };
    _ = use.add(.place);
    t.client.addStep(.tick, use);
    try t.run(Sees{ .game = seen_game, .want = .joins, .side = &t.client_side });
    try testing.expectEqual(0, t.hostsSeat().inventory.countOf(.apple));
    try t.run(Sees{ .game = seen_game, .want = .home, .side = &t.client_side });
    var buf: [Blueprint.max_kinds]Blueprint.Need = undefined;
    const town = Settlements.nearest(&seen_game.registry, .{ 0, 200, 0 }).?;
    try testing.expectEqualSlices(
        Blueprint.Need,
        &.{.{ .item = .planks, .count = 30 }},
        Settlements.stored(&seen_game.registry, &seen_game.containers, town, &buf),
    );

    // a job, by the host's name for them
    var job: game_input.TickInput = .{};
    _ = job.add(.{ .set_job = .{ .villager = e, .job = .builder } });
    try t.client_side.step(t.client, job);
    try t.run(Sees{ .game = seen_game, .want = .builder, .side = &t.client_side });
    try testing.expectEqual(.builder, host_game.registry.get(Villager, e).job);

    // the hearth goes, and the players hear of it
    host_game.settlements.remove(&host_game.registry, .{ -4, 200, 0 });
    try t.run(struct {
        game: *Game,
        fn check(d: @This()) bool {
            return d.game.registry.len(entities.Settlement) == 0;
        }
    }{ .game = seen_game });
}

test "a joined player picks up the host's items, and sees what they throw" {
    var t: TestGame = undefined;
    try t.start(false);
    defer t.deinit();
    try t.floor();
    const host_game = t.host_side.game;
    _ = try Items.spawn(&host_game.registry, .of(.planks, 4), .{ 0.5, 200, 0.5 }, .{ 0, 0, 0 }, 0.5);
    t.host_side.step_world = true;
    t.client_side.keep_stepping = true;
    try t.run(struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return d.side.game.seatConst().inventory.countOf(.planks) == 4;
        }
    }{ .side = &t.client_side });
    try testing.expect(t.client_side.events.picked);
    try testing.expectEqual(0, Items.count(&host_game.registry));
    // the host says what lies near less often than what they carry: until it does, the
    // client still has the item picked up, which would pass for the one thrown below
    try t.run(struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return Items.count(&d.side.game.registry) == 0;
        }
    }{ .side = &t.client_side });

    // one thrown: it lies on the host's floor, and the client sees it there
    t.client_side.keep_stepping = false;
    var throw: game_input.TickInput = .{ .yaw = 90, .pitch = -70 };
    _ = throw.add(.throw);
    try t.client_side.step(t.client, throw);
    try t.run(struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return Items.count(&d.side.game.registry) == 1;
        }
    }{ .side = &t.client_side });
    try testing.expectEqual(1, Items.count(&host_game.registry));
    try testing.expectEqual(3, t.hostsSeat().inventory.countOf(.planks));
}

test "two players fill one chest, and both see what's in it" {
    var t: TestGame = undefined;
    try t.start(false);
    defer t.deinit();
    try t.floor();
    const host_game = t.host_side.game;
    // a chest in the floor, under the client's feet
    try t.host_side.world.setBlock(0, 199, 0, .chest);
    try t.client_side.world.setBlock(0, 199, 0, .chest);
    try host_game.containers.create(&host_game.registry, .{ 0, 199, 0 }, .chest);
    t.hostsSeat().inventory.slots[0] = .of(.planks, 10);

    var open: game_input.TickInput = .{ .pitch = -90 };
    _ = open.add(.place);
    try t.client_side.step(t.client, open);
    var put: game_input.TickInput = .{ .pitch = -90 };
    _ = put.add(.{ .click_slot = .{ .slot = .{ .inventory = 0 }, .button = .left, .shift = true } });
    try t.client_side.step(t.client, put);
    try t.settle();
    try testing.expectEqual(.chest, t.client_side.game.seatConst().screen.?);
    const in_chest = Containers.slots(&host_game.registry, host_game.containers.get(.{ 0, 199, 0 }).?);
    try testing.expectEqual(10, in_chest[0].count);
    try testing.expectEqual(10, t.client_side.game.containerSlots()[0].count);

    // the host puts something in too: the client sees it with the chest open
    in_chest[1] = .of(.coal, 3);
    t.host.players.items[0].you_due = true;
    try t.settle();
    try testing.expectEqual(ItemId.coal, t.client_side.game.containerSlots()[1].item);
}

test "what a player is near comes in parts, and what's gone goes" {
    var t: TestGame = undefined;
    try t.start(true);
    defer t.deinit();
    const host_game = t.host_side.game;
    var items: [40]Entity = undefined;
    for (&items, 0..) |*e, i| e.* = try Items.spawn(
        &host_game.registry,
        .of(.planks, 1),
        .{ @floatFromInt(i), 200, 10 },
        .{ 0, 0, 0 },
        Items.lifetime,
    );
    // and one too far away to be sent
    _ = try Items.spawn(&host_game.registry, .of(.planks, 1), .{ 500, 200, 0 }, .{ 0, 0, 0 }, 0);
    const counted = struct {
        side: *TestSide,
        want: usize,
        fn check(d: @This()) bool {
            return Items.count(&d.side.game.registry) == d.want;
        }
    };
    try t.run(counted{ .side = &t.client_side, .want = 40 });
    for (items[0..10]) |e| host_game.registry.destroy(e);
    try t.run(counted{ .side = &t.client_side, .want = 30 });
    try testing.expectEqual(30, t.client.role.client.mirrors.count());
}

test "the host keeps a joined player's things for when they come back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t: TestGame = undefined;
    try t.start(false);
    defer t.deinit();
    try t.host_side.world.openSave(tmp.dir);
    t.hostsSeat().inventory.slots[3] = .of(.planks, 12);
    t.hostsBody().* = .init(.{ 2.5, 200, 2.5 });

    // they leave: the host saves them and takes them out of its game
    t.client.destroy();
    t.client = try Session.join(
        testing.allocator,
        testing.io,
        localhost(t.host.status().hosting.port),
        "Alex",
    );
    t.client_side.is_ready = false;
    try t.run(struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return d.side.is_ready;
        }
    }{ .side = &t.client_side });
    try t.settle();
    try testing.expectEqual(2, t.host_side.game.playerCount());
    try testing.expectEqual(12, t.client_side.game.seatConst().inventory.countOf(.planks));
    try testing.expectEqual(@Vector(3, f64){ 2.5, 200, 2.5 }, t.client_side.game.bodyConst().motion.position);
}

test "a host without a player: two players see each other, and one's digging reaches the other" {
    var server_side: TestSide = try .init(7);
    defer server_side.deinit();
    server_side.game.deinit();
    server_side.game.* = Game.initAlone(testing.allocator, .{ 0.5, 200, 0.5 });
    server_side.spawn = .{ 0.5, 200, 0.5 };
    try loadSky(server_side.world);
    try server_side.world.setBlock(0, 199, 0, .glass);
    const server = try Session.hostAlone(testing.allocator, testing.io, 0);
    defer server.destroy();
    const port = server.status().hosting.port;

    var sides: [2]TestSide = .{ try .init(1), try .init(1) };
    defer for (&sides) |*side| side.deinit();
    var clients: [2]*Session = undefined;
    clients[0] = try Session.join(testing.allocator, testing.io, localhost(port), "host");
    defer clients[0].destroy();
    clients[1] = try Session.join(testing.allocator, testing.io, localhost(port), "sam");
    defer clients[1].destroy();

    const Run = struct {
        fn until(
            s: *Session,
            s_side: *TestSide,
            cs: *[2]*Session,
            c_sides: *[2]TestSide,
            done: anytype,
        ) !void {
            for (0..5000) |_| {
                _ = try s.update(s_side);
                for (cs, c_sides) |c, *side| {
                    if (try c.update(side) == .ended) return error.Ended;
                }
                if (done.check()) return;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            return error.TimedOut;
        }
    };
    // "host" is a name like any other here; each sees the other and nobody else
    try Run.until(server, &server_side, &clients, &sides, struct {
        cs: *[2]*Session,
        fn check(d: @This()) bool {
            for (d.cs) |c| {
                if (c.players.items.len != 1 or c.players.items[0].poses.newest() == null) return false;
            }
            return true;
        }
    }{ .cs = &clients });
    try testing.expectEqualStrings("sam", clients[0].players.items[0].name());
    try testing.expectEqualStrings("host", clients[1].players.items[0].name());
    try testing.expectEqual(2, server_side.game.playerCount());

    // the first digs the glass under them; the second's world loses it too
    for (&sides) |*side| try loadSky(side.world);
    var dig: game_input.TickInput = .{ .pitch = -90 };
    _ = dig.add(.break_start);
    try sides[0].step(clients[0], dig);
    try Run.until(server, &server_side, &clients, &sides, struct {
        world: *World,
        fn check(d: @This()) bool {
            return d.world.getBlock(0, 199, 0) == .air;
        }
    }{ .world = sides[1].world });
    try testing.expectEqual(.air, server_side.world.getBlock(0, 199, 0).?);
}

test "the blueprint is one for everyone, and the host keeps it" {
    var host_side: TestSide = try .init(7);
    defer host_side.deinit();
    const host_plan = &host_side.game.blueprint;
    const host_reg = &host_side.game.registry;
    // more than fits one message
    for (0..700) |i| _ = try host_plan.put(host_reg, .{ @intCast(i), 200, 0 }, .planks);
    const host_session = try Session.host(testing.allocator, testing.io, 0);
    defer host_session.destroy();
    const port = host_session.status().hosting.port;
    var sides: [2]TestSide = undefined;
    var sessions: [2]*Session = undefined;
    for (&sides, &sessions, [_][]const u8{ "alex", "sam" }, 0..) |*side, *session, name, i| {
        errdefer for (sides[0..i], sessions[0..i]) |*s, joined| {
            joined.destroy();
            s.deinit();
        };
        side.* = try .init(1);
        errdefer side.deinit();
        session.* = try Session.join(testing.allocator, testing.io, localhost(port), name);
    }
    defer for (&sides, sessions) |*side, session| {
        session.destroy();
        side.deinit();
    };

    const Same = struct {
        host: *Game,
        sides: *[2]TestSide,

        fn check(d: @This()) bool {
            const plan = &d.host.blueprint;
            for (d.sides) |*side| {
                if (!side.is_ready or side.game.blueprint.count() != plan.count()) return false;
                var it = plan.map.keyIterator();
                while (it.next()) |cell| {
                    const here = side.game.blueprint.sharedAt(&side.game.registry, cell.*);
                    const there = plan.sharedAt(&d.host.registry, cell.*);
                    if (!std.meta.eql(here, there)) return false;
                }
            }
            return plan.changed.count() == 0;
        }
    };
    const same: Same = .{ .host = host_side.game, .sides = &sides };
    const settle = struct {
        fn settle(
            host_s: *Session,
            host_t: *TestSide,
            all: *[2]*Session,
            each: *[2]TestSide,
            done: Same,
            count: usize,
        ) !void {
            for (0..5000) |_| {
                _ = try host_s.update(host_t);
                for (all, each) |session, *side| {
                    if (try session.update(side) == .ended) return error.Ended;
                }
                if (done.host.blueprint.count() == count and done.check()) return;
                try testing.io.sleep(.fromMilliseconds(1), .awake);
            }
            return error.TimedOut;
        }
    }.settle;
    try settle(host_session, &host_side, &sessions, &sides, same, 700);

    // one adds and takes away, the other hears of it
    const alex = sides[0].game;
    _ = try alex.blueprint.putClear(&alex.registry, .{ 0, 200, 5 });
    _ = try alex.blueprint.put(&alex.registry, .{ 1, 200, 0 }, .glass);
    alex.blueprint.unplan(&alex.registry, .{ 2, 200, 0 });
    alex.blueprint.unplan(&alex.registry, .{ 3, 200, 0 });
    try settle(host_session, &host_side, &sessions, &sides, same, 699);
    try testing.expectEqual(.glass, sides[1].game.blueprint.itemAt(&sides[1].game.registry, .{ 1, 200, 0 }).?);

    // the host's plan is full, though alex doesn't know: it comes off theirs again
    var i: i32 = 0;
    while (host_plan.count() < @TypeOf(host_plan.*).capacity) : (i += 1) {
        _ = try host_plan.put(host_reg, .{ i, 210, 0 }, .planks);
    }
    _ = try alex.blueprint.put(&alex.registry, .{ 0, 220, 0 }, .planks);
    try settle(host_session, &host_side, &sessions, &sides, same, @TypeOf(host_plan.*).capacity);
    try testing.expectEqual(null, alex.blueprint.get(.{ 0, 220, 0 }));
}

/// Updates a host and the players in its game until `side` has heard `want` in all.
fn runUntilHeard(
    host_session: *Session,
    host_side: *TestSide,
    clients: []const *Session,
    sides: []const *TestSide,
    side: *const TestSide,
    want: []const u8,
) !void {
    for (0..5000) |_| {
        _ = try host_session.update(host_side);
        for (clients, sides) |client, client_side| {
            if (try client.update(client_side) == .ended) return error.Ended;
        }
        if (std.mem.eql(u8, side.chatHeard(), want)) return;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expectEqualStrings(want, side.chatHeard());
}

/// Two players join a host one after the other, talk, and one leaves.
fn testChat(playing: bool) !void {
    var host_side: TestSide = try .init(7);
    defer host_side.deinit();
    const host_session = try Session.hostAs(testing.allocator, testing.io, 0, playing);
    defer host_session.destroy();
    const port = host_session.status().hosting.port;

    var alex_side: TestSide = try .init(1);
    defer alex_side.deinit();
    const alex = try Session.join(testing.allocator, testing.io, localhost(port), "alex");
    defer alex.destroy();
    const alex_ready = struct {
        side: *TestSide,
        fn check(d: @This()) bool {
            return d.side.is_ready;
        }
    }{ .side = &alex_side };
    try runUntil(host_session, &host_side, alex, &alex_side, alex_ready);
    try testing.expectEqualStrings("alex joined\n", host_side.chatHeard());

    var sam_side: TestSide = try .init(1);
    defer sam_side.deinit();
    const sam = try Session.join(testing.allocator, testing.io, localhost(port), "sam");
    var sam_here = true;
    defer if (sam_here) sam.destroy();
    const both = [_]*Session{ alex, sam };
    const both_sides = [_]*TestSide{ &alex_side, &sam_side };
    try runUntilHeard(host_session, &host_side, &both, &both_sides, &alex_side, "sam joined\n");
    for (0..5000) |_| {
        if (sam_side.is_ready) break;
        _ = try host_session.update(&host_side);
        _ = try alex.update(&alex_side);
        _ = try sam.update(&sam_side);
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    } else return error.TimedOut;
    // not told who was here already
    try testing.expectEqualStrings("", sam_side.chatHeard());

    // the host drops what isn't fit to show, also from a client that doesn't check
    try alex.role.client.client.send(.reliable, .{ .chat = "a\nb" });
    alex.sendChat("hello");
    const hello = "<alex> hello\n";
    try runUntilHeard(host_session, &host_side, &both, &both_sides, &sam_side, hello);
    try runUntilHeard(host_session, &host_side, &both, &both_sides, &alex_side, "sam joined\n" ++ hello);
    try testing.expectEqualStrings("alex joined\nsam joined\n" ++ hello, host_side.chatHeard());

    // a host without a player has nothing to say
    host_session.sendChat("hi all");
    sam.sendChat("bye");
    const rest = if (playing) "<host> hi all\n<sam> bye\n" else "<sam> bye\n";
    var buf: [128]u8 = undefined;
    try runUntilHeard(
        host_session,
        &host_side,
        &both,
        &both_sides,
        &sam_side,
        try std.fmt.bufPrint(&buf, "{s}{s}", .{ hello, rest }),
    );

    sam.destroy();
    sam_here = false;
    try runUntilHeard(
        host_session,
        &host_side,
        both[0..1],
        both_sides[0..1],
        &alex_side,
        try std.fmt.bufPrint(&buf, "sam joined\n{s}{s}sam left\n", .{ hello, rest }),
    );
    try testing.expect(std.mem.endsWith(u8, host_side.chatHeard(), "<sam> bye\nsam left\n"));
}

test "chat reaches everyone, and so does who came and went" {
    try testChat(true);
}

test "chat works on a host without a player" {
    try testChat(false);
}
