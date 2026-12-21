//! Hot reload for assets (`-Dhot` only): notices when a build installed new files under
//! `assets/`, so `App` can rebuild what it made from them. `ShaderWatch` watches the
//! SPIR-V that `zig build game -Dhot` or `zig build shaders` installs, and `App` rebuilds
//! its pipelines; `TextureWatch` watches the images that `zig build game -Dhot` or
//! `zig build textures` installs, and `App` uploads them again. A reload is only due
//! when the files' bytes changed: the build skips files that didn't change, and an
//! unchanged file isn't reloaded.

const std = @import("std");
const Assets = @import("../Assets.zig");

const log = std.log.scoped(.assets);

/// Every shader `assets/shaders/<name>.spv` the pipelines load; build.zig's
/// `shader_sources` compiles the same ones.
pub const shader_names = [_][]const u8{
    "voxel.vert",
    "voxel.frag",
    "cull.comp",
    "depth_reduce.comp",
    "sky.vert",
    "sky.frag",
    "outline.vert",
    "outline.frag",
    "overlay.vert",
    "overlay.frag",
    "ui.vert",
    "ui.frag",
};

/// The block atlas, under `assets/`.
pub const block_atlas_path = "textures/blocks.png";

/// The skybox's faces `assets/textures/skybox/<name>.jpg`, in Vulkan cube layer order:
/// +X, -X, +Y, -Y, +Z, -Z.
pub const skybox_faces = [6][]const u8{ "right", "left", "top", "bottom", "front", "back" };

pub fn skyboxPath(comptime face: []const u8) []const u8 {
    return "textures/skybox/" ++ face ++ ".jpg";
}

pub const ShaderWatch = AssetWatch(&shader_paths, isSpirv);
pub const TextureWatch = AssetWatch(&texture_paths, isImage);

const shader_paths = blk: {
    var paths: [shader_names.len][]const u8 = undefined;
    for (shader_names, &paths) |name, *path| path.* = "shaders/" ++ name ++ ".spv";
    break :blk paths;
};

const texture_paths = blk: {
    var paths: [1 + skybox_faces.len][]const u8 = undefined;
    paths[0] = block_atlas_path;
    for (skybox_faces, paths[1..]) |face, *path| path.* = skyboxPath(face);
    break :blk paths;
};

/// How often the files are looked at.
const poll_interval_ns = 250 * std.time.ns_per_ms;

/// What a poll sees of one file; a change means it was written.
const Stamp = struct {
    mtime: i96 = 0,
    size: u64 = 0,
};

/// Watches the files `paths` (relative to `assets/`). `isValid` tells whether a file's
/// bytes are complete enough to load: until every file passes, the running assets stay.
pub fn AssetWatch(
    comptime paths: []const []const u8,
    comptime isValid: fn ([]const u8) bool,
) type {
    return struct {
        const Self = @This();

        /// off in plain builds; the hot-reload guest turns it on
        enabled: bool = false,
        /// hash of the files the running assets were last made from
        loaded_hash: u64 = 0,
        stamps: [paths.len]Stamp = @splat(.{}),
        /// the stamps changed at the last poll: the files may still be being written, so
        /// they are read once a poll finds them unchanged
        settling: bool = false,
        next_poll_ns: i128 = 0,

        /// Takes the files the running assets were just made from as the loaded ones.
        pub fn init(assets: *const Assets) Self {
            var self: Self = .{};
            _ = self.restamp(assets);
            self.loaded_hash = hashFiles(assets) orelse 0;
            return self;
        }

        /// Looks at the files at most every `poll_interval_ns`; returns the hash of new
        /// files when they changed and finished being written, for `App` to reload from
        /// and then pass to `loaded`.
        pub fn poll(self: *Self, assets: *const Assets, now_ns: i128) ?u64 {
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

        /// Reads the files now, without waiting for a poll; returns their hash when they
        /// differ from the loaded ones. For right after a game-code reload, so new code
        /// and new assets switch together.
        pub fn check(self: *Self, assets: *const Assets) ?u64 {
            if (!self.enabled) return null;
            _ = self.restamp(assets);
            self.settling = false;
            return self.changed(assets);
        }

        /// The running assets are now (or failed to be) made from the files with `hash`.
        /// A failed reload counts too, so it isn't retried until the files change again.
        pub fn loaded(self: *Self, hash: u64) void {
            self.loaded_hash = hash;
        }

        fn changed(self: *const Self, assets: *const Assets) ?u64 {
            const hash = hashFiles(assets) orelse return null;
            return if (hash == self.loaded_hash) null else hash;
        }

        /// Updates the stamps; returns whether any changed.
        fn restamp(self: *Self, assets: *const Assets) bool {
            var any = false;
            for (paths, &self.stamps) |path, *stamp| {
                // a missing file (mid-install) reads as a zero stamp
                const new: Stamp = if (assets.stat(path)) |now|
                    .{ .mtime = now.mtime, .size = now.size }
                else |_|
                    .{};
                if (!std.meta.eql(new, stamp.*)) any = true;
                stamp.* = new;
            }
            return any;
        }

        /// Hash of every file's bytes, or null when one is missing or not valid (yet).
        fn hashFiles(assets: *const Assets) ?u64 {
            var hasher: std.hash.Wyhash = .init(0);
            for (paths) |path| {
                const bytes = assets.read(path) catch return null;
                defer assets.gpa.free(bytes);
                if (!isValid(bytes)) {
                    log.warn("assets/{s} isn't a complete file; keeping the running one", .{path});
                    return null;
                }
                hasher.update(bytes);
            }
            return hasher.final();
        }
    };
}

const spirv_magic: u32 = 0x07230203;

fn isSpirv(spv: []const u8) bool {
    return spv.len >= 20 and spv.len % 4 == 0 and
        std.mem.readInt(u32, spv[0..4], .little) == spirv_magic;
}

const png_signature = "\x89PNG\r\n\x1a\n";
const png_end = "IEND\xae\x42\x60\x82";

/// A PNG that ends with its IEND chunk, or a JPEG that ends with its EOI marker: a
/// file that is still being written doesn't.
fn isImage(bytes: []const u8) bool {
    if (std.mem.startsWith(u8, bytes, png_signature))
        return std.mem.endsWith(u8, bytes, png_end);
    if (std.mem.startsWith(u8, bytes, "\xff\xd8\xff"))
        return std.mem.endsWith(u8, bytes, "\xff\xd9");
    return false;
}

test isSpirv {
    var spv: [20]u8 = @splat(0);
    std.mem.writeInt(u32, spv[0..4], spirv_magic, .little);
    try std.testing.expect(isSpirv(&spv));
    try std.testing.expect(!isSpirv(spv[0..18]));
    spv[0] = 0;
    try std.testing.expect(!isSpirv(&spv));
}

test isImage {
    try std.testing.expect(isImage(png_signature ++ "chunks" ++ png_end));
    try std.testing.expect(!isImage(png_signature ++ "chunks"));
    try std.testing.expect(isImage("\xff\xd8\xff\xe0 data \xff\xd9"));
    try std.testing.expect(!isImage("\xff\xd8\xff\xe0 data"));
    try std.testing.expect(!isImage("not an image"));
}

test "texture paths" {
    try std.testing.expectEqualStrings("textures/skybox/right.jpg", texture_paths[1]);
    try std.testing.expectEqualStrings("shaders/ui.frag.spv", shader_paths[shader_names.len - 1]);
}
