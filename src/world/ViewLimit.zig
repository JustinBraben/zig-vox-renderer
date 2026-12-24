//! How far this machine can draw chunks, and how far it does right now.
//!
//! Every chunk column within the render distance keeps its meshes in the GPU's memory
//! and its blocks and light in the system's, so the cost grows with the square of the
//! distance. `estimate` turns the memory there is and what a column costs (a typical
//! figure, then what the terrain around the player really takes) into the largest
//! distance that fits.
//!
//! Terrain varies, so the estimate can be too high. `ViewLimit` therefore also watches
//! the mesh arena: while meshes wait for room it can't get, it draws one ring of columns
//! less, and it takes a ring back once there is clearly room again. The distance the
//! player asked for (`Settings.render_distance`) is never changed.

const std = @import("std");

const ViewLimit = @This();

const mib = 1 << 20;

/// The meshes of a chunk column, in bytes, until the world has been measured. Default
/// terrain takes about 190 KiB (`zig build bench-cpu`); this leaves some room.
pub const typical_column_bytes = 216 * 1024;
/// The distant terrain's tiles at the default settings, with room to spare.
pub const lod_bytes = 18 * mib;
/// The blocks and light of a chunk column in system memory: about 0.3 MiB (`bench-cpu`),
/// with room to spare.
pub const column_ram_bytes = 448 * 1024;
/// Never drawn less than this, however little memory there is.
pub const min_distance = 2;
/// The largest distance estimated.
pub const max_distance = 64;

/// The memory the world may use.
pub const Machine = struct {
    /// the most the mesh arena can hold, in bytes
    mesh_bytes: u64,
    /// system memory for the loaded chunks
    ram_bytes: u64,
    /// the GPU's memory is the system's, so the meshes come out of `ram_bytes` too
    shared: bool,
};

/// What the GPU reports, for `meshBytes`.
pub const Gpu = struct {
    /// what this program may use, and what it uses (0 when unknown)
    budget: u64,
    usage: u64,
    /// the largest single buffer
    max_buffer: u64,
    /// the mesh arena now, part of `usage`
    arena: u64,
    /// `--mesh-budget`, to try out a smaller GPU
    cap: ?u64 = null,
};

/// The most the mesh arena can hold. The arena grows by copying itself into a larger
/// buffer, so both have to fit for a moment; and some memory stays free for the
/// textures, the window and other programs.
pub fn meshBytes(gpu: Gpu) u64 {
    const headroom = @max(gpu.budget / 10, 256 * mib);
    const others = gpu.usage -| gpu.arena;
    const available = gpu.budget -| others -| headroom;
    const reachable = @max(gpu.arena, available -| gpu.arena);
    // vertex offsets in a draw are signed 32-bit, and each mesh quad (12 bytes) takes 4
    const most = @min(gpu.max_buffer, (1 << 29) * 12 - 12);
    return @min(reachable, most, gpu.cap orelse most);
}

/// The mesh memory distance `r` takes, with the ring of columns kept past it as the
/// camera moves.
pub fn meshNeed(r: i32, column_bytes: u64) u64 {
    return square(2 * r + 3) * column_bytes + lod_bytes;
}

/// System memory for the chunks loaded at distance `r` (`World` keeps two rings more).
pub fn ramNeed(r: i32) u64 {
    return square(2 * r + 5) * column_ram_bytes;
}

fn square(n: i32) u64 {
    const wide: u64 = @intCast(@max(n, 0));
    return wide * wide;
}

/// The largest distance whose chunks fit in the machine's memory.
pub fn estimate(machine: Machine, column_bytes: u64) i32 {
    var r: i32 = min_distance;
    while (r < max_distance) : (r += 1) {
        const mesh = meshNeed(r + 1, column_bytes);
        const ram = ramNeed(r + 1) + if (machine.shared) mesh else 0;
        if (mesh > machine.mesh_bytes or ram > machine.ram_bytes) break;
    }
    return r;
}

/// Frames to wait after drawing a ring less: its meshes are only free once the GPU is
/// done with them.
const settle_frames = 8;
/// After running out of room, columns the camera has to move before trying a ring more.
const retry_columns = 4;

machine: Machine,
/// a column's meshes, in bytes: `typical_column_bytes`, then as measured
column_bytes: u64 = typical_column_bytes,
/// the distance asked for
wanted: i32 = min_distance,
/// the distance drawn: `wanted`, or less when that doesn't fit
drawn: i32 = min_distance,
/// `estimate`'s answer
fits: i32,
/// where the arena last ran out of room, and what it could hold then
blocked: ?struct { column: [2]i32, mesh_bytes: u64 } = null,
wait: u32 = 0,

pub fn init(machine: Machine, wanted: i32) ViewLimit {
    var self: ViewLimit = .{ .machine = machine, .fits = estimate(machine, typical_column_bytes) };
    self.setWanted(wanted);
    return self;
}

/// The player's render distance; drawn at once as far as the estimate allows.
pub fn setWanted(self: *ViewLimit, wanted: i32) void {
    if (wanted == self.wanted) return;
    self.wanted = wanted;
    self.drawn = @min(wanted, self.fits);
    self.blocked = null;
}

/// The memory changed, or the world was measured: `column_bytes` of meshes per column.
pub fn measure(self: *ViewLimit, machine: Machine, column_bytes: ?u64) void {
    self.machine = machine;
    // flat or empty land here says little about the next hills
    if (column_bytes) |bytes| self.column_bytes = @max(bytes, typical_column_bytes * 3 / 4);
    self.fits = estimate(machine, self.column_bytes);
}

/// The distance to tell the player this machine fits.
pub fn limit(self: *const ViewLimit) i32 {
    return if (self.blocked != null) @min(self.fits, self.drawn) else self.fits;
}

/// Less is drawn than asked for.
pub fn reduced(self: *const ViewLimit) bool {
    return self.drawn < self.wanted;
}

pub const Frame = struct {
    /// the camera's chunk column
    column: [2]i32,
    /// meshes wait for room, and the arena can't grow
    out_of_room: bool,
    /// everything within the drawn distance is loaded
    settled: bool,
    /// the arena's use, in bytes
    used: u64,
};

/// Adjusts `drawn` after a frame.
pub fn update(self: *ViewLimit, frame: Frame) void {
    if (self.wait > 0) {
        self.wait -= 1;
        return;
    }
    if (frame.out_of_room) {
        self.blocked = .{ .column = frame.column, .mesh_bytes = self.machine.mesh_bytes };
        if (self.drawn > min_distance) {
            self.drawn -= 1;
            self.wait = settle_frames;
        }
        return;
    }
    if (!frame.settled or self.drawn >= @min(self.wanted, self.fits)) return;
    if (self.blocked) |b| {
        const moved = @max(
            @abs(frame.column[0] - b.column[0]),
            @abs(frame.column[1] - b.column[1]),
        );
        if (moved < retry_columns and self.machine.mesh_bytes <= b.mesh_bytes) return;
    }
    // a quarter more than the ring should take
    const ring = meshNeed(self.drawn + 1, self.column_bytes) - meshNeed(self.drawn, self.column_bytes);
    if (frame.used + ring + ring / 4 > self.machine.mesh_bytes) return;
    self.drawn += 1;
    self.wait = settle_frames;
    self.blocked = null;
}

const testing = std.testing;
const gib: u64 = 1 << 30;
const roomy: Machine = .{ .mesh_bytes = 8 * gib, .ram_bytes = 16 * gib, .shared = false };

test "more memory never means a shorter distance, and the estimate fits" {
    var last: i32 = 0;
    for ([_]u64{ 0, 64, 128, 256, 512, 1024, 2048, 4096 }) |size| {
        var machine = roomy;
        machine.mesh_bytes = size * mib;
        const r = estimate(machine, typical_column_bytes);
        try testing.expect(r >= last and r >= min_distance);
        if (r > min_distance) {
            try testing.expect(meshNeed(r, typical_column_bytes) <= machine.mesh_bytes);
        }
        // one more doesn't fit, unless it's as far as is estimated
        if (r < max_distance) try testing.expect(meshNeed(r + 1, typical_column_bytes) > machine.mesh_bytes);
        last = r;
    }
}

test "little system memory limits the distance, sooner when the GPU shares it" {
    var machine = roomy;
    machine.ram_bytes = 1 * gib;
    const own = estimate(machine, typical_column_bytes);
    try testing.expect(own < estimate(roomy, typical_column_bytes));
    machine.shared = true;
    try testing.expect(estimate(machine, typical_column_bytes) < own);
}

test "the arena leaves room for others, and for its old buffer while it grows" {
    var gpu: Gpu = .{
        .budget = 4 * gib,
        .usage = 1 * gib,
        .max_buffer = 16 * gib,
        .arena = 512 * mib,
    };
    // 4 GiB, less 512 MiB of other things, a tenth free, and the old buffer
    try testing.expectEqual(4 * gib - 1 * gib - 4 * gib / 10, meshBytes(gpu));
    gpu.max_buffer = 1 * gib;
    try testing.expectEqual(1 * gib, meshBytes(gpu));
    gpu.cap = 256 * mib;
    try testing.expectEqual(256 * mib, meshBytes(gpu));
    // over budget: what it has already
    gpu = .{ .budget = 1 * gib, .usage = 2 * gib, .max_buffer = 16 * gib, .arena = 512 * mib };
    try testing.expectEqual(512 * mib, meshBytes(gpu));
}

test "a distance that fits is drawn as asked" {
    var view: ViewLimit = .init(roomy, 12);
    try testing.expectEqual(12, view.drawn);
    view.setWanted(20);
    try testing.expectEqual(20, view.drawn);
    try testing.expect(!view.reduced());
}

test "running out of room draws a ring less at a time, without flickering back" {
    var view: ViewLimit = .init(roomy, 12);
    const full: Frame = .{
        .column = .{ 0, 0 },
        .out_of_room = true,
        .settled = false,
        .used = 0,
    };
    view.update(full);
    try testing.expectEqual(11, view.drawn);
    // the ring's memory isn't back yet
    for (0..settle_frames) |_| view.update(full);
    try testing.expectEqual(11, view.drawn);
    view.update(full);
    try testing.expectEqual(10, view.drawn);
    try testing.expectEqual(12, view.wanted);
    try testing.expectEqual(10, view.limit());

    // settled in the same place: stays, however long
    var calm = full;
    calm.out_of_room = false;
    calm.settled = true;
    for (0..100) |_| view.update(calm);
    try testing.expectEqual(10, view.drawn);
    // elsewhere, but with no room for a ring: stays
    calm.column = .{ 10, 0 };
    calm.used = view.machine.mesh_bytes;
    for (0..100) |_| view.update(calm);
    try testing.expectEqual(10, view.drawn);
    // with room: back to what was asked, and no further
    calm.used = 0;
    for (0..100) |_| view.update(calm);
    try testing.expectEqual(12, view.drawn);
    try testing.expect(!view.reduced());
}

test "never less than the minimum, even with no memory at all" {
    var view: ViewLimit = .init(.{ .mesh_bytes = 0, .ram_bytes = 0, .shared = true }, 24);
    for (0..100) |_| view.update(.{
        .column = .{ 0, 0 },
        .out_of_room = true,
        .settled = false,
        .used = 0,
    });
    try testing.expectEqual(min_distance, view.drawn);
}
