//! Hot reload for shaders (`-Dhot` only): notices when `zig build game -Dhot` or
//! `zig build shaders` installed new SPIR-V under `assets/shaders/`, so `App` can rebuild
//! its pipelines from it. A rebuild is only due when the shaders' bytes changed: glslc
//! is cached, so an unchanged shader is neither compiled again nor reloaded.

const std = @import("std");
const Assets = @import("../Assets.zig");

const log = std.log.scoped(.shaders);

const ShaderWatch = @This();

/// Every shader `assets/shaders/<name>.spv` the pipelines load; build.zig's
/// `shader_sources` compiles the same ones.
pub const names = [_][]const u8{
    "voxel.vert",
    "voxel.frag",
    "sky.vert",
    "sky.frag",
    "outline.vert",
    "outline.frag",
    "overlay.vert",
    "overlay.frag",
    "ui.vert",
    "ui.frag",
};

/// How often the files are looked at.
const poll_interval_ns = 250 * std.time.ns_per_ms;
const spirv_magic: u32 = 0x07230203;

/// What a poll sees of one file; a change means it was written.
const Stamp = struct {
    mtime: i96 = 0,
    size: u64 = 0,
};

/// off in plain builds; the hot-reload guest turns it on
enabled: bool = false,
/// hash of the shaders the pipelines were last built from
loaded_hash: u64 = 0,
stamps: [names.len]Stamp = @splat(.{}),
/// the stamps changed at the last poll: the files may still be being written, so they
/// are read once a poll finds them unchanged
settling: bool = false,
next_poll_ns: i128 = 0,

/// Takes the shaders the pipelines were just built from as the loaded ones.
pub fn init(assets: *const Assets) ShaderWatch {
    var self: ShaderWatch = .{};
    _ = self.restamp(assets);
    self.loaded_hash = hashShaders(assets) orelse 0;
    return self;
}

/// Looks at the files at most every `poll_interval_ns`; returns the hash of new shaders
/// when they changed and finished being written, for `App` to rebuild its pipelines
/// from and then pass to `loaded`.
pub fn poll(self: *ShaderWatch, assets: *const Assets, now_ns: i128) ?u64 {
    if (!self.enabled or now_ns < self.next_poll_ns) return null;
    self.next_poll_ns = now_ns + poll_interval_ns;
    if (self.restamp(assets)) {
        self.settling = true;
        return null;
    }
    if (!self.settling) return null;
    self.settling = false;
    return self.changed(assets);
}

/// Reads the shaders now, without waiting for a poll; returns their hash when they
/// differ from the loaded ones. For right after a game-code reload, so new code and
/// new shaders switch together.
pub fn check(self: *ShaderWatch, assets: *const Assets) ?u64 {
    if (!self.enabled) return null;
    _ = self.restamp(assets);
    self.settling = false;
    return self.changed(assets);
}

/// The pipelines now run (or tried to run) the shaders with `hash`. A failed rebuild
/// counts too, so it isn't retried until the shaders change again.
pub fn loaded(self: *ShaderWatch, hash: u64) void {
    self.loaded_hash = hash;
}

fn changed(self: *const ShaderWatch, assets: *const Assets) ?u64 {
    const hash = hashShaders(assets) orelse return null;
    return if (hash == self.loaded_hash) null else hash;
}

/// Updates the stamps; returns whether any changed.
fn restamp(self: *ShaderWatch, assets: *const Assets) bool {
    var any = false;
    for (names, &self.stamps) |name, *stamp| {
        // a missing file (mid-install) reads as a zero stamp
        const new: Stamp = if (assets.statShader(name)) |now|
            .{ .mtime = now.mtime, .size = now.size }
        else |_|
            .{};
        if (!std.meta.eql(new, stamp.*)) any = true;
        stamp.* = new;
    }
    return any;
}

/// Hash of every shader's bytes, or null when one is missing or isn't SPIR-V (yet).
fn hashShaders(assets: *const Assets) ?u64 {
    var hasher: std.hash.Wyhash = .init(0);
    for (names) |name| {
        const spv = assets.readShader(name) catch return null;
        defer assets.gpa.free(spv);
        if (!isSpirv(spv)) {
            log.warn("assets/shaders/{s}.spv isn't SPIR-V; keeping the running shaders", .{name});
            return null;
        }
        hasher.update(spv);
    }
    return hasher.final();
}

fn isSpirv(spv: []const u8) bool {
    return spv.len >= 20 and spv.len % 4 == 0 and
        std.mem.readInt(u32, spv[0..4], .little) == spirv_magic;
}

test isSpirv {
    var spv: [20]u8 = @splat(0);
    std.mem.writeInt(u32, spv[0..4], spirv_magic, .little);
    try std.testing.expect(isSpirv(&spv));
    try std.testing.expect(!isSpirv(spv[0..18]));
    spv[0] = 0;
    try std.testing.expect(!isSpirv(&spv));
}
