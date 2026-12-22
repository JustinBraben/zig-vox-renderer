//! One big device-local vertex buffer that chunk meshes are sub-allocated from,
//! plus a shared quad index buffer.
//!
//! Meshes are written to a host-visible staging buffer per frame in flight and copied
//! into place by `recordUploads` at the start of the frame. Freed ranges are only
//! reused once every frame that could still be drawing from them has finished on the GPU.
//!
//! The arena can `grow`: a larger buffer takes the old one's place, with the meshes copied
//! to the same offsets on the GPU, so ranges stay valid. Until the frames drawing from the
//! old buffer have finished, both take up memory. It never shrinks.
//!
//! A headless arena (`initHeadless`) has no buffers: it hands out ranges and counts
//! what would be staged exactly as the real one does, so the world can load without a
//! GPU (`zig build bench-cpu`).

const std = @import("std");
const Allocator = std.mem.Allocator;

const VulkanContext = @import("VulkanContext.zig");
const vk = VulkanContext.vk;
const VkMemory = @import("dvui_vulkan_renderer").VkMemory;
const Buffer = @import("Buffer.zig");
const mesher = @import("../world.zig").mesher;
const Chunk = @import("../world.zig").Chunk;

pub const Vertex = mesher.Vertex;
pub const Range = Chunk.MeshRange;

/// Worst case for a 32³ chunk is a 3D checkerboard: half the blocks with 6 open faces.
pub const max_quads_per_chunk = Chunk.volume / 2 * 6;

/// Vertices one frame can upload (16 MiB of staging per frame in flight); more than
/// the worst-case chunk.
pub const staging_vertices = 2 * 1024 * 1024;

const MeshArena = @This();

allocator: Allocator,
/// null when headless
gpu: ?Gpu,
capacity: u32,
used: u32 = 0,
/// vertices the chunk meshes leave free (`fits`), for the distant terrain
reserve: u32 = 0,
/// the buffer before the last `grow`, until no frame uses it
outgrown: ?Outgrown = null,
/// sorted by `first`, adjacent ranges merged
free_list: std.ArrayList(Range) = .empty,
pending: std.ArrayList(Pending) = .empty,
frames_in_flight: u64,
/// one per frame in flight
staging: []Staging,
/// the current frame's `staging`
slot: usize = 0,

pub const Gpu = struct {
    device: vk.DeviceProxy,
    memory: VkMemory,
    vertices: Buffer,
    indices: Buffer,
};

const Outgrown = struct {
    buffer: Buffer,
    /// the frame that copies it into the new buffer
    frame: u64,
    copied: bool = false,
};

const Pending = struct {
    range: Range,
    frame: u64,
};

const Staging = struct {
    /// null when headless
    buffer: ?Buffer,
    /// vertices written this frame
    used: u32 = 0,
    copies: std.ArrayList(vk.BufferCopy) = .empty,
};

pub fn init(
    allocator: Allocator,
    device: vk.DeviceProxy,
    memory: VkMemory,
    vertex_capacity: u32,
    frames_in_flight: u64,
) !MeshArena {
    var vertices = try vertexBuffer(device, memory, vertex_capacity);
    errdefer vertices.deinit();

    const staging = try allocator.alloc(Staging, frames_in_flight);
    errdefer allocator.free(staging);
    var staged: usize = 0;
    errdefer for (staging[0..staged]) |*s| s.buffer.?.deinit();
    for (staging) |*s| {
        s.* = .{ .buffer = try Buffer.init(
            device,
            memory,
            staging_vertices * @sizeOf(Vertex),
            .{ .transfer_src = true },
            .host_visible,
        ) };
        staged += 1;
    }

    var indices = try Buffer.init(
        device,
        memory,
        max_quads_per_chunk * 6 * @sizeOf(u32),
        .{ .index_buffer = true },
        .host_visible,
    );
    errdefer indices.deinit();
    for (indices.slice([6]u32), 0..) |*quad, i| {
        const base: u32 = @intCast(i * 4);
        quad.* = .{ base, base + 1, base + 2, base + 2, base + 3, base };
    }

    var self: MeshArena = .{
        .allocator = allocator,
        .gpu = .{
            .device = device,
            .memory = memory,
            .vertices = vertices,
            .indices = indices,
        },
        .capacity = vertex_capacity,
        .frames_in_flight = frames_in_flight,
        .staging = staging,
    };
    try self.free_list.append(allocator, .{ .first = 0, .count = vertex_capacity });
    return self;
}

fn vertexBuffer(device: vk.DeviceProxy, memory: VkMemory, capacity: u32) !Buffer {
    return .init(
        device,
        memory,
        @as(vk.DeviceSize, capacity) * @sizeOf(Vertex),
        .{
            .vertex_buffer = true,
            .transfer_src = true,
            .transfer_dst = true,
        },
        .device_local,
    );
}

/// An arena without buffers, for loading the world without a GPU.
pub fn initHeadless(
    allocator: Allocator,
    vertex_capacity: u32,
    frames_in_flight: u64,
) !MeshArena {
    const staging = try allocator.alloc(Staging, frames_in_flight);
    errdefer allocator.free(staging);
    for (staging) |*s| s.* = .{ .buffer = null };
    var self: MeshArena = .{
        .allocator = allocator,
        .gpu = null,
        .capacity = vertex_capacity,
        .frames_in_flight = frames_in_flight,
        .staging = staging,
    };
    try self.free_list.append(allocator, .{ .first = 0, .count = vertex_capacity });
    return self;
}

pub fn deinit(self: *MeshArena) void {
    self.free_list.deinit(self.allocator);
    self.pending.deinit(self.allocator);
    for (self.staging) |*s| {
        s.copies.deinit(self.allocator);
        if (s.buffer) |*b| b.deinit();
    }
    self.allocator.free(self.staging);
    if (self.outgrown) |*old| old.buffer.deinit();
    if (self.gpu) |*gpu| {
        gpu.vertices.deinit();
        gpu.indices.deinit();
    }
}

/// Whether this frame can still upload `count` more vertices.
pub fn canStage(self: *const MeshArena, count: usize) bool {
    return self.staging[self.slot].used + count <= staging_vertices;
}

/// Whether meshes of `first` and then `second` vertices (either may be 0) can both be
/// uploaded, leaving `keep` vertices free.
pub fn fits(self: *const MeshArena, first: usize, second: usize, keep: u32) bool {
    if (first + second == 0) return true;
    if (self.used + first + second + keep > self.capacity) return false;
    // as `upload` places them: each in the first hole it fits
    var placed_first = first == 0;
    var placed_second = second == 0;
    for (self.free_list.items) |hole| {
        var left: usize = hole.count;
        if (!placed_first and left >= first) {
            placed_first = true;
            left -= first;
            // `second` may go in an earlier hole, too small for `first`
            for (self.free_list.items) |earlier| {
                if (earlier.first >= hole.first) break;
                if (earlier.count >= second) placed_second = true;
            }
        }
        if (placed_first and !placed_second and left >= second) placed_second = true;
        if (placed_first and placed_second) return true;
    }
    return false;
}

/// Whether the free space is down to about what one frame can upload.
pub fn low(self: *const MeshArena) bool {
    return self.capacity - self.used < staging_vertices + self.reserve;
}

/// Whether the buffer before the last `grow` still takes up memory.
pub fn growing(self: *const MeshArena) bool {
    return self.outgrown != null;
}

/// Makes room for `capacity` vertices, as of `frame`, whose `recordUploads` is still to
/// come. Returns false, changing nothing, when the GPU has no memory for it. Not while
/// `growing`.
pub fn grow(self: *MeshArena, capacity: u32, frame: u64) !bool {
    std.debug.assert(capacity > self.capacity and !self.growing());
    try self.free_list.ensureUnusedCapacity(self.allocator, 1);
    if (self.gpu) |*gpu| {
        const larger = vertexBuffer(gpu.device, gpu.memory, capacity) catch |err| switch (err) {
            error.OutOfDeviceMemory, error.OutOfHostMemory => return false,
            else => return err,
        };
        self.outgrown = .{ .buffer = gpu.vertices, .frame = frame };
        gpu.vertices = larger;
    }
    const added: Range = .{ .first = self.capacity, .count = capacity - self.capacity };
    const holes = self.free_list.items;
    if (holes.len > 0 and holes[holes.len - 1].first + holes[holes.len - 1].count == added.first) {
        holes[holes.len - 1].count += added.count;
    } else {
        self.free_list.appendAssumeCapacity(added);
    }
    self.capacity = capacity;
    return true;
}

/// Allocates a range for `data` and stages it to be copied there by `recordUploads`
/// (`canStage` must allow it). Returns null when the arena is full.
pub fn upload(self: *MeshArena, data: []const Vertex) !?Range {
    std.debug.assert(data.len > 0 and data.len <= max_quads_per_chunk * 4);
    std.debug.assert(self.canStage(data.len));
    const count: u32 = @intCast(data.len);
    const s = &self.staging[self.slot];
    try s.copies.ensureUnusedCapacity(self.allocator, 1);
    for (self.free_list.items, 0..) |*hole, i| {
        if (hole.count < count) continue;
        const range: Range = .{ .first = hole.first, .count = count };
        hole.first += count;
        hole.count -= count;
        if (hole.count == 0) _ = self.free_list.orderedRemove(i);
        self.used += count;
        defer s.used += count;
        const buffer = s.buffer orelse return range;
        @memcpy(buffer.slice(Vertex)[s.used..][0..count], data);
        s.copies.appendAssumeCapacity(.{
            .src_offset = @as(vk.DeviceSize, s.used) * @sizeOf(Vertex),
            .dst_offset = @as(vk.DeviceSize, range.first) * @sizeOf(Vertex),
            .size = @as(vk.DeviceSize, count) * @sizeOf(Vertex),
        });
        return range;
    }
    return null;
}

/// Records the copies of this frame's uploads into place, before anything draws, after
/// moving the meshes over from the buffer the arena outgrew.
pub fn recordUploads(self: *MeshArena, cmd: vk.CommandBuffer) void {
    const s = &self.staging[self.slot];
    const move = if (self.outgrown) |old| !old.copied else false;
    if (s.copies.items.len == 0 and !move) return;
    const gpu = &self.gpu.?;
    if (move) {
        const old = &self.outgrown.?;
        // the last frames' uploads into the old buffer, before reading it
        transferBarrier(gpu.device, cmd);
        gpu.device.cmdCopyBuffer(cmd, old.buffer.handle, gpu.vertices.handle, &.{.{
            .src_offset = 0,
            .dst_offset = 0,
            .size = old.buffer.size,
        }});
        // this frame's uploads may overwrite ranges just copied
        transferBarrier(gpu.device, cmd);
        old.copied = true;
    }
    if (s.copies.items.len > 0) gpu.device.cmdCopyBuffer(cmd, s.buffer.?.handle, gpu.vertices.handle, s.copies.items);
    gpu.device.cmdPipelineBarrier2(cmd, &.{
        .memory_barrier_count = 1,
        .p_memory_barriers = &.{.{
            .src_stage_mask = .{ .copy = true },
            .src_access_mask = .{ .transfer_write = true },
            .dst_stage_mask = .{ .vertex_attribute_input = true },
            .dst_access_mask = .{ .vertex_attribute_read = true },
        }},
    });
    s.copies.clearRetainingCapacity();
}

fn transferBarrier(device: vk.DeviceProxy, cmd: vk.CommandBuffer) void {
    device.cmdPipelineBarrier2(cmd, &.{
        .memory_barrier_count = 1,
        .p_memory_barriers = &.{.{
            .src_stage_mask = .{ .copy = true },
            .src_access_mask = .{ .transfer_write = true },
            .dst_stage_mask = .{ .copy = true },
            .dst_access_mask = .{ .transfer_read = true, .transfer_write = true },
        }},
    });
}

/// Releases `range` once `frame` and every earlier frame have completed.
pub fn free(self: *MeshArena, range: Range, frame: u64) !void {
    try self.pending.append(self.allocator, .{ .range = range, .frame = frame });
}

/// Call after waiting on the fence for `frame`'s slot; returns ranges that the GPU is
/// done with, and starts the frame's uploads.
pub fn retire(self: *MeshArena, frame: u64) !void {
    self.slot = @intCast(frame % self.frames_in_flight);
    // copied by the frame that last used this slot, which has finished
    std.debug.assert(self.staging[self.slot].copies.items.len == 0);
    self.staging[self.slot].used = 0;
    if (self.outgrown) |*old| if (old.frame + self.frames_in_flight <= frame) {
        old.buffer.deinit();
        self.outgrown = null;
    };
    var i: usize = 0;
    while (i < self.pending.items.len) {
        const p = self.pending.items[i];
        if (p.frame + self.frames_in_flight <= frame) {
            try self.release(p.range);
            _ = self.pending.swapRemove(i);
        } else {
            i += 1;
        }
    }
}

/// Releases every pending range immediately; only valid while the GPU is idle.
pub fn retireAll(self: *MeshArena) !void {
    for (self.pending.items) |p| try self.release(p.range);
    self.pending.clearRetainingCapacity();
}

fn release(self: *MeshArena, range: Range) !void {
    self.used -= range.count;
    const items = self.free_list.items;
    // first free range that starts after this one
    var i: usize = 0;
    while (i < items.len and items[i].first < range.first) i += 1;

    const merges_prev = i > 0 and items[i - 1].first + items[i - 1].count == range.first;
    const merges_next = i < items.len and range.first + range.count == items[i].first;
    if (merges_prev and merges_next) {
        items[i - 1].count += range.count + items[i].count;
        _ = self.free_list.orderedRemove(i);
    } else if (merges_prev) {
        items[i - 1].count += range.count;
    } else if (merges_next) {
        items[i].first = range.first;
        items[i].count += range.count;
    } else {
        try self.free_list.insert(self.allocator, i, range);
    }
}
