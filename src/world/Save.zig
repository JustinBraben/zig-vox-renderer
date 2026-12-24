//! Saved worlds: the edited chunks and the player, one folder per seed
//! (`world-<seed>/`) inside the saves folder.
//!
//! Only chunks that differ from the generated terrain are saved. They are grouped in
//! region files of `region_size`² chunk columns (`r.<x>.<z>.dat`), each read the first
//! time a chunk in it is needed and rewritten by `flush` when one of them changed.
//! Blocks are run-length encoded; light isn't saved, it is recomputed on load.
//!
//! Region file, little endian: "VOXR", u32 version, u32 chunk count, then per chunk
//! i32 x, y, z, u32 byte count and the encoded blocks: runs of (u16 length, u8 block).
//!
//! player.dat, little endian: "VOXP", u32 version, f64 x, y, z, f32 yaw, pitch,
//! time of day, u8 flying; since version 2 also u8 creative, health, selected slot,
//! then per slot: in version 2, u8 block, count for the 9 hotbar slots; since version 3,
//! u16 item, u8 count, u16 durability for every inventory slot; since version 4, u8 hunger;
//! since version 5, the four armor slots like the inventory's; since version 6, u8 peaceful;
//! since version 7, u8 difficulty (0 easy, 1 medium, 2 hard); since version 8, u8 1 if
//! the random state follows, then the game's and the shades' (4 u64 each).
//!
//! `listWorlds` finds the worlds that were played, for the world picker.
//!
//! entities.dat holds the chests and furnaces, as game/Containers.zig encodes them,
//! then the dropped items, as game/Items.zig does.
//! blueprint.dat holds the planned structure, as game/Blueprint.zig encodes it.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Chunk = @import("Chunk.zig");
const BlockId = @import("block.zig").BlockId;
const Inventory = @import("../game.zig").Inventory;
const Difficulty = @import("../game.zig").Game.Difficulty;
const RandomState = @import("../game.zig").Game.RandomState;

const log = std.log.scoped(.save);

const Save = @This();

/// Chunk columns per region side.
pub const region_size = 16;

const region_magic = "VOXR";
const player_magic = "VOXP";
const region_version = 1;
const player_version = 8;
/// Largest file read.
const max_file_size = 64 * 1024 * 1024;

const Region = struct {
    /// a chunk in it changed since it was last written
    dirty: bool = false,
    /// the file couldn't be read; it is never overwritten, to keep what's left of it
    broken: bool = false,
};

/// What `writePlayer` keeps of the player.
pub const Player = struct {
    position: [3]f64,
    yaw: f32,
    pitch: f32,
    flying: bool,
    time_of_day: f32,
    /// version 1 saves predate survival mode, so they load in creative
    creative: bool = true,
    health: u8 = 20,
    inventory: Inventory = .{},
    /// saves from before hunger start full
    hunger: u8 = 20,
    /// saves from before version 6 load as not peaceful
    peaceful: bool = false,
    /// saves from before version 7 load as medium, today's game before there was a choice
    difficulty: Difficulty = .medium,
    /// saves from before version 8 have none: the game starts it from the world's seed
    random: ?RandomState = null,
};

io: Io,
allocator: Allocator,
/// the world's folder; null keeps everything in memory only
dir: ?Io.Dir = null,
/// encoded blocks of every saved chunk in the regions read so far
chunks: std.AutoHashMapUnmanaged(Chunk.Pos, []u8) = .empty,
regions: std.AutoHashMapUnmanaged([2]i32, Region) = .empty,

/// A save that keeps everything in memory.
pub fn memory(io: Io, allocator: Allocator) Save {
    return .{ .io = io, .allocator = allocator };
}

/// Opens (creating it when needed) the world of `seed` inside `saves`.
pub fn open(io: Io, allocator: Allocator, saves: Io.Dir, seed: u64) !Save {
    var buf: [32]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "world-{d}", .{seed});
    try saves.createDirPath(io, name);
    const dir = try saves.openDir(io, name, .{});
    return .{
        .io = io,
        .allocator = allocator,
        .dir = dir,
    };
}

pub fn deinit(self: *Save) void {
    var it = self.chunks.valueIterator();
    while (it.next()) |data| self.allocator.free(data.*);
    self.chunks.deinit(self.allocator);
    self.regions.deinit(self.allocator);
    if (self.dir) |dir| dir.close(self.io);
}

pub fn regionOf(pos: Chunk.Pos) [2]i32 {
    return .{ @divFloor(pos.x, region_size), @divFloor(pos.z, region_size) };
}

/// The saved blocks of the chunk at `pos`, or null when it isn't saved. Free the
/// result with `allocator`.
pub fn load(self: *Save, allocator: Allocator, pos: Chunk.Pos) !?*Chunk.Blocks {
    try self.readRegion(regionOf(pos));
    const data = self.chunks.get(pos) orelse return null;
    const blocks = try allocator.create(Chunk.Blocks);
    errdefer allocator.destroy(blocks);
    decode(data, blocks) catch |err| {
        log.warn("saved chunk {d} {d} {d} is damaged: {t}", .{ pos.x, pos.y, pos.z, err });
        allocator.destroy(blocks);
        return null;
    };
    return blocks;
}

/// Saves the blocks of the chunk at `pos` (`uniform` when `blocks` is null), to be
/// written by the next `flush`.
pub fn store(self: *Save, pos: Chunk.Pos, blocks: ?*const Chunk.Blocks, uniform: BlockId) !void {
    const region = regionOf(pos);
    try self.readRegion(region);
    const data = try encode(self.allocator, blocks, uniform);
    errdefer self.allocator.free(data);
    const entry = try self.chunks.getOrPut(self.allocator, pos);
    if (entry.found_existing) self.allocator.free(entry.value_ptr.*);
    entry.value_ptr.* = data;
    self.regions.getPtr(region).?.dirty = true;
}

/// Reads every region file of the world, so `encodedChunks` lists all its saved
/// chunks (to send them to a player joining over the network).
pub fn readAll(self: *Save) !void {
    const world = self.dir orelse return;
    const dir = try world.openDir(self.io, ".", .{ .iterate = true });
    defer dir.close(self.io);
    var it = dir.iterate();
    while (try it.next(self.io)) |entry| {
        if (entry.kind != .file) continue;
        const region = parseRegionName(entry.name) orelse continue;
        try self.readRegion(region);
    }
}

/// The saved chunks of the regions read so far, encoded as in the region files.
pub fn encodedChunks(self: *const Save) std.AutoHashMapUnmanaged(Chunk.Pos, []u8).Iterator {
    return self.chunks.iterator();
}

/// Keeps a chunk's encoded blocks, as `encodedChunks` gave them on another machine, in
/// place of what was saved. Checked when loaded, like a region file.
pub fn putEncoded(self: *Save, pos: Chunk.Pos, data: []const u8) !void {
    const region = regionOf(pos);
    try self.readRegion(region);
    const copy = try self.allocator.dupe(u8, data);
    errdefer self.allocator.free(copy);
    const entry = try self.chunks.getOrPut(self.allocator, pos);
    if (entry.found_existing) self.allocator.free(entry.value_ptr.*);
    entry.value_ptr.* = copy;
    self.regions.getPtr(region).?.dirty = true;
}

/// The region of a region file's name ("r.<x>.<z>.dat"), or null for any other name.
fn parseRegionName(name: []const u8) ?[2]i32 {
    if (!std.mem.startsWith(u8, name, "r.") or !std.mem.endsWith(u8, name, ".dat")) return null;
    var parts = std.mem.splitScalar(u8, name["r.".len .. name.len - ".dat".len], '.');
    const x = std.fmt.parseInt(i32, parts.next() orelse return null, 10) catch return null;
    const z = std.fmt.parseInt(i32, parts.next() orelse return null, 10) catch return null;
    if (parts.next() != null) return null;
    return .{ x, z };
}

/// Writes every region that changed.
pub fn flush(self: *Save) !void {
    const dir = self.dir orelse return;
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(self.allocator);
    var it = self.regions.iterator();
    while (it.next()) |entry| {
        const region = entry.value_ptr;
        if (!region.dirty or region.broken) continue;
        data.clearRetainingCapacity();
        try self.encodeRegion(entry.key_ptr.*, &data);
        var name_buf: [64]u8 = undefined;
        const name = regionName(&name_buf, entry.key_ptr.*);
        try writeAtomically(self.io, dir, name, data.items);
        region.dirty = false;
    }
}

/// magic, version, position, yaw, pitch, time of day, then flying, creative, health and
/// the selected slot, the inventory, hunger, armor, peaceful, difficulty and the random state
const player_size = player_magic.len + 4 + 3 * 8 + 4 * 3 + 4 + 5 * Inventory.size + 1 +
    5 * 4 + 1 + 1 + 1 + 8 * 8;

pub fn writePlayer(self: *Save, player: Player) !void {
    const dir = self.dir orelse return;
    try writePlayerFile(self.io, dir, "player.dat", player);
}

/// A player who joined this world over the network, as `player.dat` holds the world's
/// own (its time of day, peaceful, difficulty and random state go unused), in
/// `players/` under their `name`.
pub fn writeJoined(self: *Save, name: []const u8, player: Player) !void {
    const dir = self.dir orelse return;
    var buf: [joined_path_len]u8 = undefined;
    try dir.createDirPath(self.io, "players");
    try writePlayerFile(self.io, dir, joinedPath(&buf, name), player);
}

/// The player who joined under `name` as last written, or null when there is none.
pub fn readJoined(self: *Save, name: []const u8) ?Player {
    const dir = self.dir orelse return null;
    var buf: [joined_path_len]u8 = undefined;
    return readPlayerFile(self.io, dir, joinedPath(&buf, name));
}

const joined_path_len = "players/".len + 3 * 64 + ".dat".len;

/// `players/<name>.dat`, with the name in lower case (names are told apart without it)
/// and anything but letters, digits, `-` and `_` written as `%XX`, so any name makes
/// one plain file name.
fn joinedPath(buf: *[joined_path_len]u8, name: []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll("players/") catch unreachable;
    for (name[0..@min(name.len, 64)]) |char| {
        const lower = std.ascii.toLower(char);
        if (std.ascii.isAlphanumeric(lower) or lower == '-' or lower == '_') {
            w.writeByte(lower) catch unreachable;
        } else {
            w.print("%{X:0>2}", .{char}) catch unreachable;
        }
    }
    w.writeAll(".dat") catch unreachable;
    return w.buffered();
}

fn writePlayerFile(io: Io, dir: Io.Dir, path: []const u8, player: Player) !void {
    var data: [player_size]u8 = undefined;
    var w: Writer = .{ .buf = &data };
    w.bytes(player_magic);
    w.int(u32, player_version);
    for (player.position) |v| w.int(u64, @bitCast(v));
    w.int(u32, @bitCast(player.yaw));
    w.int(u32, @bitCast(player.pitch));
    w.int(u32, @bitCast(player.time_of_day));
    w.int(u8, @intFromBool(player.flying));
    w.int(u8, @intFromBool(player.creative));
    w.int(u8, player.health);
    w.int(u8, @intCast(player.inventory.selected));
    for (player.inventory.slots) |slot| {
        w.int(u16, @backingInt(slot.item));
        w.int(u8, slot.count);
        w.int(u16, slot.durability);
    }
    w.int(u8, player.hunger);
    for (player.inventory.armor) |slot| {
        w.int(u16, @backingInt(slot.item));
        w.int(u8, slot.count);
        w.int(u16, slot.durability);
    }
    w.int(u8, @intFromBool(player.peaceful));
    w.int(u8, @backingInt(player.difficulty));
    w.int(u8, @intFromBool(player.random != null));
    const random = player.random orelse std.mem.zeroes(RandomState);
    for (random.game ++ random.mobs) |v| w.int(u64, v);
    std.debug.assert(w.at == data.len);
    try writeAtomically(io, dir, path, &data);
}

/// The player as last written, or null when there is none (or it can't be read).
pub fn readPlayer(self: *Save) ?Player {
    const dir = self.dir orelse return null;
    return readPlayerIn(self.io, dir);
}

fn readPlayerIn(io: Io, dir: Io.Dir) ?Player {
    return readPlayerFile(io, dir, "player.dat");
}

fn readPlayerFile(io: Io, dir: Io.Dir, path: []const u8) ?Player {
    var buf: [2 * player_size]u8 = undefined;
    const data = dir.readFile(io, path, &buf) catch return null;
    var r: Reader = .{ .data = data };
    const player = readPlayerData(&r) catch {
        log.warn("{s} is damaged; starting at the spawn point", .{path});
        return null;
    };
    for (player.position) |v| if (!std.math.isFinite(v)) return null;
    return player;
}

fn readPlayerData(r: *Reader) !Player {
    if (!std.mem.eql(u8, try r.bytes(player_magic.len), player_magic)) return error.BadMagic;
    const v = try r.int(u32);
    if (v < 1 or v > player_version) return error.UnsupportedVersion;
    var player: Player = .{
        .position = undefined,
        .yaw = undefined,
        .pitch = undefined,
        .flying = undefined,
        .time_of_day = undefined,
    };
    for (&player.position) |*p| p.* = @bitCast(try r.int(u64));
    player.yaw = @bitCast(try r.int(u32));
    player.pitch = @bitCast(try r.int(u32));
    player.time_of_day = @bitCast(try r.int(u32));
    player.flying = try r.int(u8) != 0;
    if (v < 2) return player;
    player.creative = try r.int(u8) != 0;
    player.health = try r.int(u8);
    player.inventory.selected = try r.int(u8);
    if (v < 3) {
        // only the hotbar, of blocks; an item id is its block's id
        for (player.inventory.slots[0..Inventory.hotbar]) |*slot| {
            slot.item = @fromBackingInt(@intCast(try r.int(u8)));
            slot.count = try r.int(u8);
        }
    } else {
        for (&player.inventory.slots) |*slot| {
            slot.item = @fromBackingInt(@intCast(try r.int(u16)));
            slot.count = try r.int(u8);
            slot.durability = try r.int(u16);
        }
    }
    if (v >= 4) player.hunger = try r.int(u8);
    if (v >= 5) {
        for (&player.inventory.armor) |*slot| {
            slot.item = @fromBackingInt(@intCast(try r.int(u16)));
            slot.count = try r.int(u8);
            slot.durability = try r.int(u16);
        }
    }
    if (v >= 6) player.peaceful = try r.int(u8) != 0;
    if (v >= 7) player.difficulty = std.enums.fromInt(Difficulty, try r.int(u8)) orelse .medium;
    if (v >= 8) {
        const has_random = try r.int(u8) != 0;
        var random: RandomState = undefined;
        for (&random.game) |*s| s.* = try r.int(u64);
        for (&random.mobs) |*s| s.* = try r.int(u64);
        // an all-zero state would only ever give zeros
        const zero = std.mem.allEqual(u64, &random.game, 0) or std.mem.allEqual(u64, &random.mobs, 0);
        if (has_random and !zero) player.random = random;
    }
    player.inventory.sanitize();
    return player;
}

/// A saved world, for the world picker.
pub const WorldInfo = struct {
    seed: u64,
    creative: bool,
    /// when its player was last saved
    played: Io.Timestamp,
};

/// The seed of a world folder's name ("world-<seed>"), or null for any other name.
pub fn parseWorldName(name: []const u8) ?u64 {
    const prefix = "world-";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const digits = name[prefix.len..];
    if (digits.len == 0) return null;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

/// The worlds in `saves` with a saved player, most recently played first.
/// Free the result with `allocator`.
pub fn listWorlds(io: Io, allocator: Allocator, saves: Io.Dir) ![]WorldInfo {
    var list: std.ArrayList(WorldInfo) = .empty;
    errdefer list.deinit(allocator);
    const dir = try saves.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        const seed = parseWorldName(entry.name) orelse continue;
        const world = dir.openDir(io, entry.name, .{}) catch continue;
        defer world.close(io);
        const player = readPlayerIn(io, world) orelse continue;
        const stat = world.statFile(io, "player.dat", .{}) catch continue;
        try list.append(
            allocator,
            .{
                .seed = seed,
                .creative = player.creative,
                .played = stat.mtime,
            },
        );
    }
    std.mem.sort(WorldInfo, list.items, {}, playedLater);
    return list.toOwnedSlice(allocator);
}

fn playedLater(_: void, a: WorldInfo, b: WorldInfo) bool {
    if (a.played.nanoseconds != b.played.nanoseconds) return a.played.nanoseconds > b.played.nanoseconds;
    return a.seed < b.seed;
}

/// The world's files besides its regions and player, as the game encodes them.
pub const Extra = enum {
    /// chests, furnaces and dropped items (game/Containers.zig)
    entities,
    /// the planned structure (game/Blueprint.zig)
    blueprint,

    fn fileName(self: Extra) []const u8 {
        return switch (self) {
            .entities => "entities.dat",
            .blueprint => "blueprint.dat",
        };
    }

    fn contents(self: Extra) []const u8 {
        return switch (self) {
            .entities => "chests, furnaces and dropped items are",
            .blueprint => "the blueprint is",
        };
    }
};

/// Writes `data` as the world's `extra` file.
pub fn writeExtra(self: *Save, extra: Extra, data: []const u8) !void {
    const dir = self.dir orelse return;
    try writeAtomically(self.io, dir, extra.fileName(), data);
}

/// The `extra` file as last written, or null when there is none (or it can't be read).
/// Free the result with `allocator`.
pub fn readExtra(self: *Save, allocator: Allocator, extra: Extra) ?[]u8 {
    const dir = self.dir orelse return null;
    return dir.readFileAlloc(
        self.io,
        extra.fileName(),
        allocator,
        .limited(max_file_size),
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            log.err("reading {s} failed: {t}; {s} lost", .{
                extra.fileName(),
                err,
                extra.contents(),
            });
            return null;
        },
    };
}

/// Reads a region file the first time one of its chunks is asked for.
fn readRegion(self: *Save, region: [2]i32) !void {
    const entry = try self.regions.getOrPut(self.allocator, region);
    if (entry.found_existing) return;
    entry.value_ptr.* = .{};
    const dir = self.dir orelse return;
    var name_buf: [64]u8 = undefined;
    const name = regionName(&name_buf, region);
    const data = dir.readFileAlloc(
        self.io,
        name,
        self.allocator,
        .limited(max_file_size),
    ) catch |err| switch (err) {
        error.FileNotFound => return,
        else => {
            log.err("reading {s} failed: {t}; its edits are not loaded", .{ name, err });
            entry.value_ptr.broken = true;
            return;
        },
    };
    defer self.allocator.free(data);
    self.decodeRegion(data) catch |err| {
        log.err("{s} is damaged ({t}); its edits are not loaded", .{ name, err });
        entry.value_ptr.broken = true;
    };
}

fn decodeRegion(self: *Save, data: []const u8) !void {
    var r: Reader = .{ .data = data };
    if (!std.mem.eql(u8, try r.bytes(region_magic.len), region_magic)) return error.BadMagic;
    if (try r.int(u32) != region_version) return error.UnsupportedVersion;
    const count = try r.int(u32);
    for (0..count) |_| {
        const pos: Chunk.Pos = .{
            .x = try r.int(i32),
            .y = try r.int(i32),
            .z = try r.int(i32),
        };
        const encoded = try r.bytes(try r.int(u32));
        const copy = try self.allocator.dupe(u8, encoded);
        errdefer self.allocator.free(copy);
        const entry = try self.chunks.getOrPut(self.allocator, pos);
        if (entry.found_existing) self.allocator.free(entry.value_ptr.*);
        entry.value_ptr.* = copy;
    }
}

fn encodeRegion(self: *const Save, region: [2]i32, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(self.allocator, region_magic);
    try appendInt(self.allocator, out, u32, region_version);
    const count_at = out.items.len;
    try appendInt(self.allocator, out, u32, 0);
    var count: u32 = 0;
    var it = self.chunks.iterator();
    while (it.next()) |entry| {
        const pos = entry.key_ptr.*;
        if (!std.meta.eql(regionOf(pos), region)) continue;
        try appendInt(self.allocator, out, i32, pos.x);
        try appendInt(self.allocator, out, i32, pos.y);
        try appendInt(self.allocator, out, i32, pos.z);
        try appendInt(self.allocator, out, u32, @intCast(entry.value_ptr.len));
        try out.appendSlice(self.allocator, entry.value_ptr.*);
        count += 1;
    }
    std.mem.writeInt(u32, out.items[count_at..][0..4], count, .little);
}

fn regionName(buf: []u8, region: [2]i32) []const u8 {
    return std.fmt.bufPrint(buf, "r.{d}.{d}.dat", .{ region[0], region[1] }) catch unreachable;
}

/// Writes a temporary file and renames it over `name`, so a crash midway never leaves
/// a half-written file.
fn writeAtomically(io: Io, dir: Io.Dir, name: []const u8, data: []const u8) !void {
    var tmp_buf: [joined_path_len + 8]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.tmp", .{name});
    try dir.writeFile(io, .{ .sub_path = tmp, .data = data });
    try dir.rename(tmp, dir, name, io);
}

/// Run-length encoded blocks; `uniform` when `blocks` is null.
fn encode(allocator: Allocator, blocks: ?*const Chunk.Blocks, uniform: BlockId) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const all = blocks orelse {
        try appendRun(allocator, &out, Chunk.volume, uniform);
        return out.toOwnedSlice(allocator);
    };
    var run_start: usize = 0;
    for (1..Chunk.volume + 1) |i| {
        if (i < Chunk.volume and all[i] == all[run_start]) continue;
        try appendRun(allocator, &out, i - run_start, all[run_start]);
        run_start = i;
    }
    return out.toOwnedSlice(allocator);
}

fn appendRun(allocator: Allocator, out: *std.ArrayList(u8), length: usize, block: BlockId) !void {
    // a whole chunk doesn't fit in a u16
    var left = length;
    while (left > 0) {
        const n = @min(left, std.math.maxInt(u16));
        try appendInt(allocator, out, u16, @intCast(n));
        try out.append(allocator, @backingInt(block));
        left -= n;
    }
}

fn decode(data: []const u8, blocks: *Chunk.Blocks) !void {
    var r: Reader = .{ .data = data };
    var i: usize = 0;
    while (r.at < data.len) {
        const n = try r.int(u16);
        const block: BlockId = @fromBackingInt(@intCast(try r.int(u8)));
        if (n > Chunk.volume - i) return error.TooManyBlocks;
        @memset(blocks[i..][0..n], block);
        i += n;
    }
    if (i != Chunk.volume) return error.TooFewBlocks;
}

fn appendInt(allocator: Allocator, out: *std.ArrayList(u8), comptime T: type, value: T) !void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    try out.appendSlice(allocator, &buf);
}

const Writer = struct {
    buf: []u8,
    at: usize = 0,

    fn bytes(w: *Writer, data: []const u8) void {
        @memcpy(w.buf[w.at..][0..data.len], data);
        w.at += data.len;
    }

    fn int(w: *Writer, comptime T: type, value: T) void {
        std.mem.writeInt(T, w.buf[w.at..][0..@sizeOf(T)], value, .little);
        w.at += @sizeOf(T);
    }
};

const Reader = struct {
    data: []const u8,
    at: usize = 0,

    fn bytes(r: *Reader, n: usize) ![]const u8 {
        if (n > r.data.len - r.at) return error.EndOfData;
        defer r.at += n;
        return r.data[r.at..][0..n];
    }

    fn int(r: *Reader, comptime T: type) !T {
        return std.mem.readInt(T, (try r.bytes(@sizeOf(T)))[0..@sizeOf(T)], .little);
    }
};

const testing = std.testing;

fn testBlocks() !*Chunk.Blocks {
    const blocks = try testing.allocator.create(Chunk.Blocks);
    for (blocks, 0..) |*b, i| b.* = if (i % 7 == 0) .stone else if (i < Chunk.volume / 2) .dirt else .air;
    return blocks;
}

test "blocks survive encoding" {
    const blocks = try testBlocks();
    defer testing.allocator.destroy(blocks);
    const data = try encode(testing.allocator, blocks, .air);
    defer testing.allocator.free(data);
    var decoded: Chunk.Blocks = undefined;
    try decode(data, &decoded);
    try testing.expectEqualSlices(BlockId, blocks, &decoded);

    // a uniform chunk is longer than one run
    const uniform = try encode(testing.allocator, null, .stone);
    defer testing.allocator.free(uniform);
    try decode(uniform, &decoded);
    try testing.expect(std.mem.allEqual(BlockId, &decoded, .stone));

    try testing.expectError(error.TooFewBlocks, decode(data[0 .. data.len - 3], &decoded));
}

test "saved chunks and the player come back after reopening" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const blocks = try testBlocks();
    defer testing.allocator.destroy(blocks);
    var player: Player = .{
        .position = .{ 1.5, 70, -3.25 },
        .yaw = 90,
        .pitch = -10,
        .flying = true,
        .time_of_day = 18.5,
        .creative = false,
        .health = 7,
        .hunger = 11,
        .peaceful = true,
        .difficulty = .hard,
        .random = .{ .game = .{ 1, 2, 3, 4 }, .mobs = .{ 5, 6, 7, 8 } },
    };
    _ = player.inventory.add(.cobblestone, 70);
    player.inventory.slots[20] = .of(.iron_pickaxe, 1);
    player.inventory.slots[20].durability = 17;
    _ = player.inventory.add(.coal, 3);
    player.inventory.armor[1] = .of(.iron_chestplate, 1);
    player.inventory.armor[1].durability = 99;
    player.inventory.selected = 4;
    {
        var save = try open(testing.io, testing.allocator, tmp.dir, 42);
        defer save.deinit();
        try save.store(.{ .x = -1, .y = 2, .z = 17 }, blocks, .air);
        try save.store(.{ .x = 3, .y = 0, .z = 3 }, null, .planks);
        try save.flush();
        try save.writePlayer(player);
    }
    var save = try open(testing.io, testing.allocator, tmp.dir, 42);
    defer save.deinit();
    const a = (try save.load(testing.allocator, .{ .x = -1, .y = 2, .z = 17 })).?;
    defer testing.allocator.destroy(a);
    try testing.expectEqualSlices(BlockId, blocks, a);
    const b = (try save.load(testing.allocator, .{ .x = 3, .y = 0, .z = 3 })).?;
    defer testing.allocator.destroy(b);
    try testing.expect(std.mem.allEqual(BlockId, b, .planks));
    try testing.expectEqual(null, try save.load(testing.allocator, .{ .x = 3, .y = 1, .z = 3 }));
    try testing.expectEqual(player, save.readPlayer().?);

    // the same player in version 6, before difficulty: medium
    {
        var buf: [2 * player_size]u8 = undefined;
        const data = try save.dir.?.readFile(testing.io, "player.dat", &buf);
        std.mem.writeInt(u32, data[player_magic.len..][0..4], 6, .little);
        var r: Reader = .{ .data = data[0 .. data.len - 1 - 1 - 8 * 8] };
        const old = try readPlayerData(&r);
        try testing.expectEqual(Difficulty.medium, old.difficulty);
        try testing.expect(old.peaceful);
    }
    // in version 7, before the random state: none
    {
        var buf: [2 * player_size]u8 = undefined;
        const data = try save.dir.?.readFile(testing.io, "player.dat", &buf);
        std.mem.writeInt(u32, data[player_magic.len..][0..4], 7, .little);
        var r: Reader = .{ .data = data[0 .. data.len - 1 - 8 * 8] };
        const old = try readPlayerData(&r);
        try testing.expectEqual(Difficulty.hard, old.difficulty);
        try testing.expectEqual(null, old.random);
    }

    // another seed is another world
    var other = try open(testing.io, testing.allocator, tmp.dir, 43);
    defer other.deinit();
    try testing.expectEqual(null, try other.load(testing.allocator, .{ .x = 3, .y = 0, .z = 3 }));
    try testing.expectEqual(null, other.readPlayer());
}

test "the blueprint has a file of its own, missing in older saves" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var save = try open(testing.io, testing.allocator, tmp.dir, 3);
    defer save.deinit();
    try save.writeExtra(.entities, "chests");
    try testing.expectEqual(null, save.readExtra(testing.allocator, .blueprint));
    try save.writeExtra(.blueprint, "a hut");
    const data = save.readExtra(testing.allocator, .blueprint).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("a hut", data);
    const entities = save.readExtra(testing.allocator, .entities).?;
    defer testing.allocator.free(entities);
    try testing.expectEqualStrings("chests", entities);
}

test "players who joined are kept by name, whatever it is" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var save = try open(testing.io, testing.allocator, tmp.dir, 3);
    defer save.deinit();
    try testing.expectEqual(null, save.readJoined("Alex"));
    var alex: Player = .{
        .position = .{ 1, 2, 3 },
        .yaw = 0,
        .pitch = 0,
        .flying = false,
        .time_of_day = 0,
        .creative = false,
        .health = 7,
    };
    alex.inventory.slots[4] = .of(.planks, 9);
    try save.writeJoined("Alex", alex);
    try save.writeJoined("../a b", alex);
    const back = save.readJoined("alex").?;
    try testing.expectEqual(7, back.health);
    try testing.expectEqual(9, back.inventory.slots[4].count);
    try testing.expect(save.readJoined("../a b") != null);
    // the world's own player is apart
    try testing.expectEqual(null, save.readPlayer());
    var buf: [joined_path_len]u8 = undefined;
    try testing.expectEqualStrings("players/%2E%2E%2Fa%20b.dat", joinedPath(&buf, "../a b"));
}

test "world folder names" {
    try testing.expectEqual(42, parseWorldName("world-42"));
    try testing.expectEqual(0, parseWorldName("world-0"));
    try testing.expectEqual(null, parseWorldName("world-"));
    try testing.expectEqual(null, parseWorldName("world-+5"));
    try testing.expectEqual(null, parseWorldName("world-12a"));
    try testing.expectEqual(null, parseWorldName("world-99999999999999999999999"));
    try testing.expectEqual(null, parseWorldName("other"));
}

test "only worlds with a player are listed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var a = try open(testing.io, testing.allocator, tmp.dir, 7);
        defer a.deinit();
        try a.writePlayer(.{
            .position = .{ 0, 0, 0 },
            .yaw = 0,
            .pitch = 0,
            .flying = false,
            .time_of_day = 12,
            .creative = false,
        });
        var b = try open(testing.io, testing.allocator, tmp.dir, 8);
        defer b.deinit();
        try b.writePlayer(.{
            .position = .{ 0, 0, 0 },
            .yaw = 0,
            .pitch = 0,
            .flying = false,
            .time_of_day = 12,
        });
        // opened but never played
        var c = try open(testing.io, testing.allocator, tmp.dir, 9);
        defer c.deinit();
    }
    try tmp.dir.createDirPath(testing.io, "not-a-world");
    const worlds = try listWorlds(testing.io, testing.allocator, tmp.dir);
    defer testing.allocator.free(worlds);
    try testing.expectEqual(2, worlds.len);
    for (worlds) |w| {
        try testing.expect(w.seed == 7 or w.seed == 8);
        try testing.expectEqual(w.seed == 8, w.creative);
    }
}

test "a version 1 player loads in creative with full health" {
    var data: [player_magic.len + 4 + 3 * 8 + 4 * 3 + 1]u8 = undefined;
    var w: Writer = .{ .buf = &data };
    w.bytes(player_magic);
    w.int(u32, 1);
    for ([3]f64{ 1, 2, 3 }) |v| w.int(u64, @bitCast(v));
    for ([3]f32{ 10, 20, 6 }) |v| w.int(u32, @bitCast(v));
    w.int(u8, 1);
    var r: Reader = .{ .data = &data };
    const player = try readPlayerData(&r);
    try testing.expectEqual([3]f64{ 1, 2, 3 }, player.position);
    try testing.expect(player.flying and player.creative);
    try testing.expectEqual(20, player.health);
    try testing.expectEqual(null, player.inventory.held());
}

test "a version 2 player keeps its hotbar" {
    var data: [player_magic.len + 4 + 3 * 8 + 4 * 3 + 4 + 2 * 9]u8 = undefined;
    var w: Writer = .{ .buf = &data };
    w.bytes(player_magic);
    w.int(u32, 2);
    for ([3]f64{ 1, 2, 3 }) |v| w.int(u64, @bitCast(v));
    for ([3]f32{ 10, 20, 6 }) |v| w.int(u32, @bitCast(v));
    w.int(u8, 0);
    w.int(u8, 0);
    w.int(u8, 15);
    w.int(u8, 2);
    for (0..9) |i| {
        w.int(u8, if (i == 2) @backingInt(BlockId.iron_ore) else 0);
        w.int(u8, if (i == 2) 5 else 0);
    }
    var r: Reader = .{ .data = &data };
    const player = try readPlayerData(&r);
    try testing.expect(!player.creative);
    try testing.expectEqual(15, player.health);
    try testing.expectEqual(.iron_ore, player.inventory.held().?);
    try testing.expectEqual(5, player.inventory.slots[2].count);
    for (player.inventory.slots[3..]) |slot| try testing.expectEqual(0, slot.count);
}

test "region file names" {
    try std.testing.expectEqual([2]i32{ -3, 12 }, parseRegionName("r.-3.12.dat").?);
    try std.testing.expectEqual(null, parseRegionName("r.1.2.3.dat"));
    try std.testing.expectEqual(null, parseRegionName("player.dat"));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqual([2]i32{ 5, -7 }, parseRegionName(regionName(&buf, .{ 5, -7 })).?);
}

test "encoded chunks move from one save to another" {
    const allocator = std.testing.allocator;
    var from: Save = .memory(std.testing.io, allocator);
    defer from.deinit();
    const blocks = try allocator.create(Chunk.Blocks);
    defer allocator.destroy(blocks);
    @memset(blocks, .stone);
    blocks[Chunk.index(1, 2, 3)] = .planks;
    const pos: Chunk.Pos = .{ .x = -2, .y = 1, .z = 40 };
    try from.store(pos, blocks, .air);

    var to: Save = .memory(std.testing.io, allocator);
    defer to.deinit();
    var it = from.encodedChunks();
    while (it.next()) |entry| try to.putEncoded(entry.key_ptr.*, entry.value_ptr.*);
    const loaded = (try to.load(allocator, pos)).?;
    defer allocator.destroy(loaded);
    try std.testing.expectEqualSlices(BlockId, blocks, loaded);
    try std.testing.expectEqual(null, try to.load(allocator, .{ .x = 0, .y = 0, .z = 0 }));
}
