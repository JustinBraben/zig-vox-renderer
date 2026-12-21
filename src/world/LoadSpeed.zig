//! How much loading each frame may do: the world's generate and mesh budgets and the
//! distant terrain's tiles in flight.
//!
//! The hardware gives a first guess (`Tier`): what the machine is likely to take
//! without stutters. The budgets then follow what loading actually costs the main
//! thread. They grow while a frame's loading stays well under `steady_target_ms` and the
//! budgets are what held it back, and shrink at once when it goes over. While the
//! player waits on the loading screen (`burst`), the target and the caps are much
//! higher, since nobody is playing through those frames.

const std = @import("std");

const LoadSpeed = @This();

/// A first guess at what the machine can take, from its specs.
pub const Tier = enum {
    /// Apple GPUs, integrated GPUs with few cores: the budgets that keep flying smooth
    /// on a Retina Mac
    low,
    mid,
    /// a discrete GPU with plenty of memory and many cores
    high,

    pub fn name(self: Tier) []const u8 {
        return switch (self) {
            .low => "low",
            .mid => "mid",
            .high => "high",
        };
    }
};

/// What `tierFor` reads, from Vulkan and the OS.
pub const Hardware = struct {
    cpus: usize,
    discrete_gpu: bool,
    /// an Apple GPU, or Vulkan through MoltenVK
    apple: bool,
    /// the largest device-local memory heap
    gpu_memory_bytes: u64,
};

pub const Budgets = struct {
    /// columns added to the world per frame (`World.Config.gen_budget`)
    gen: u32,
    /// chunk mesh jobs started per frame (`World.Config.mesh_budget`)
    mesh: u32,
    /// distant terrain tiles being built at once (`Lod.Config.build_budget`)
    lod: u32,
};

/// Main-thread loading time per frame aimed for while playing, in ms.
pub const steady_target_ms = 3.0;
/// While the loading screen shows.
pub const burst_target_ms = 14.0;
/// The budgets grow by this share per frame, and shrink to `shrink` of themselves.
const grow = 0.12;
const shrink = 0.7;
/// They grow only while loading costs less than this share of the target.
const headroom = 0.6;

const min_budgets: Budgets = .{ .gen = 2, .mesh = 2, .lod = 2 };

tier: Tier,
gen: f32,
mesh: f32,
lod: f32,
burst: bool = false,

pub fn tierFor(hw: Hardware) Tier {
    const gib: u64 = 1 << 30;
    if (hw.apple) return .low;
    if (hw.discrete_gpu and hw.cpus >= 12 and hw.gpu_memory_bytes >= 6 * gib) return .high;
    if ((hw.discrete_gpu and hw.cpus >= 6) or hw.cpus >= 8) return .mid;
    return .low;
}

/// The most the budgets grow to, while playing or on the loading screen. The low
/// tier's steady caps are the budgets used before they adapted.
pub fn caps(tier: Tier, burst: bool) Budgets {
    return switch (tier) {
        .low => if (burst)
            .{ .gen = 64, .mesh = 32, .lod = 24 }
        else
            .{ .gen = 16, .mesh = 8, .lod = 8 },
        .mid => if (burst)
            .{ .gen = 96, .mesh = 48, .lod = 32 }
        else
            .{ .gen = 32, .mesh = 16, .lod = 16 },
        .high => if (burst)
            .{ .gen = 128, .mesh = 64, .lod = 64 }
        else
            .{ .gen = 64, .mesh = 32, .lod = 32 },
    };
}

/// Workers for the distant terrain (`Lod.startWorkers`).
pub fn lodWorkers(tier: Tier) usize {
    return switch (tier) {
        .low => 2,
        .mid => 3,
        .high => 4,
    };
}

/// Starts at the tier's steady caps.
pub fn init(tier: Tier) LoadSpeed {
    const start = caps(tier, false);
    return .{
        .tier = tier,
        .gen = @floatFromInt(start.gen),
        .mesh = @floatFromInt(start.mesh),
        .lod = @floatFromInt(start.lod),
    };
}

pub fn budgets(self: *const LoadSpeed) Budgets {
    return .{
        .gen = @intFromFloat(@round(self.gen)),
        .mesh = @intFromFloat(@round(self.mesh)),
        .lod = @intFromFloat(@round(self.lod)),
    };
}

/// What the last frame's loading did.
pub const Frame = struct {
    /// main-thread time spent loading: `World.Stats.update_ms` and `Lod.Stats.update_ms`
    cost_ms: f32,
    /// which budgets were used up, so more of them would have loaded more
    gen_full: bool,
    mesh_full: bool,
    lod_full: bool,
};

/// Moves the budgets after a frame; `burst` while the loading screen shows.
pub fn update(self: *LoadSpeed, frame: Frame, burst: bool) void {
    if (self.burst and !burst) self.clampTo(caps(self.tier, false));
    self.burst = burst;
    const target: f32 = if (burst) burst_target_ms else steady_target_ms;
    const cap = caps(self.tier, burst);
    if (frame.cost_ms > target) {
        self.gen *= shrink;
        self.mesh *= shrink;
        self.lod *= shrink;
    } else if (frame.cost_ms < target * headroom) {
        if (frame.gen_full) self.gen += @max(1, self.gen * grow);
        if (frame.mesh_full) self.mesh += @max(1, self.mesh * grow);
        if (frame.lod_full) self.lod += @max(1, self.lod * grow);
    }
    self.clampTo(cap);
}

fn clampTo(self: *LoadSpeed, cap: Budgets) void {
    self.gen = clampBudget(self.gen, min_budgets.gen, cap.gen);
    self.mesh = clampBudget(self.mesh, min_budgets.mesh, cap.mesh);
    self.lod = clampBudget(self.lod, min_budgets.lod, cap.lod);
}

fn clampBudget(value: f32, min: u32, max: u32) f32 {
    return std.math.clamp(value, @as(f32, @floatFromInt(min)), @as(f32, @floatFromInt(max)));
}

const testing = std.testing;

test "tiers from specs: a Mac stays low, a big discrete GPU is high" {
    const gib: u64 = 1 << 30;
    try testing.expectEqual(Tier.low, tierFor(.{
        .cpus = 12,
        .discrete_gpu = false,
        .apple = true,
        .gpu_memory_bytes = 16 * gib,
    }));
    try testing.expectEqual(Tier.high, tierFor(.{
        .cpus = 16,
        .discrete_gpu = true,
        .apple = false,
        .gpu_memory_bytes = 8 * gib,
    }));
    try testing.expectEqual(Tier.mid, tierFor(.{
        .cpus = 8,
        .discrete_gpu = false,
        .apple = false,
        .gpu_memory_bytes = 2 * gib,
    }));
    try testing.expectEqual(Tier.low, tierFor(.{
        .cpus = 4,
        .discrete_gpu = false,
        .apple = false,
        .gpu_memory_bytes = 2 * gib,
    }));
}

test "budgets grow while cheap and used up, and shrink on a slow frame" {
    var speed: LoadSpeed = .init(.mid);
    const start = speed.budgets();
    // cheap, but only meshing was held back
    speed.update(.{
        .cost_ms = 0.5,
        .gen_full = false,
        .mesh_full = true,
        .lod_full = false,
    }, false);
    try testing.expectEqual(start.gen, speed.budgets().gen);
    // already at the steady cap
    try testing.expectEqual(start.mesh, speed.budgets().mesh);

    speed.update(.{
        .cost_ms = 10,
        .gen_full = true,
        .mesh_full = true,
        .lod_full = true,
    }, false);
    try testing.expect(speed.budgets().mesh < start.mesh);
    try testing.expect(speed.budgets().gen < start.gen);

    // on the loading screen they grow past the steady caps, and come back to them after
    for (0..100) |_| speed.update(.{
        .cost_ms = 1,
        .gen_full = true,
        .mesh_full = true,
        .lod_full = true,
    }, true);
    try testing.expectEqual(caps(.mid, true), speed.budgets());
    speed.update(.{
        .cost_ms = 1,
        .gen_full = false,
        .mesh_full = false,
        .lod_full = false,
    }, false);
    try testing.expectEqual(caps(.mid, false), speed.budgets());

    // never below the minimum
    for (0..100) |_| speed.update(.{
        .cost_ms = 100,
        .gen_full = true,
        .mesh_full = true,
        .lod_full = true,
    }, false);
    try testing.expectEqual(min_budgets, speed.budgets());
}
