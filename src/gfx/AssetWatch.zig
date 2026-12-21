//! Hot reload for assets (`-Dhot` only): notices when a build installed new files under
//! `assets/`, so `App` can rebuild what it made from them. `ShaderWatch` watches the
//! SPIR-V that `zig build game -Dhot` or `zig build shaders` installs, and `App` rebuilds
//! its pipelines; `TextureWatch` watches the images that `zig build game -Dhot` or
//! `zig build textures` installs, and `App` uploads them again. A reload is only due
//! when the files' bytes changed: the build skips files that didn't change, and an
//! unchanged file isn't reloaded.

const std = @import("std");
const Assets = @import("../Assets.zig");
const texture_pack = @import("texture_pack.zig");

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
    "ink.vert",
    "ink.frag",
    "ui.vert",
    "ui.frag",
};

pub const ShaderWatch = AssetWatch(&shader_files, isSpirv);
/// Watches the texture pack worn: its folder is given to `init` and `watch`.
pub const TextureWatch = AssetWatch(&texture_files, isPackFile);

const shader_files = blk: {
    var files: [shader_names.len][]const u8 = undefined;
    for (shader_names, &files) |name, *file| file.* = name ++ ".spv";
    break :blk files;
};

/// A pack's files; pack.zon may be missing.
const texture_files = [_][]const u8{ texture_pack.atlas_file, texture_pack.style_file };

/// How often the files are looked at.
const poll_interval_ns = 250 * std.time.ns_per_ms;

/// What a poll sees of one file; a change means it was written.
const Stamp = struct {
    mtime: i96 = 0,
    size: u64 = 0,
};

/// Watches the files `paths` in a folder under `assets/`. The first file must be there;
/// the others may be missing. `isValid` tells whether a file's bytes are complete
/// enough to load: until every file passes, the running assets stay.
pub fn AssetWatch(
    comptime paths: []const []const u8,
    comptime isValid: fn (path: []const u8, bytes: []const u8) bool,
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
        /// the folder under `assets/` the files are in
        dir_buf: [std.fs.max_name_bytes + 32]u8 = undefined,
        dir_len: usize = 0,

        /// Takes the files in `dir` the running assets were just made from as the loaded
        /// ones.
        pub fn init(assets: *const Assets, dir: []const u8) Self {
            var self: Self = .{};
            self.watch(assets, dir);
            return self;
        }

        /// Watches the files in `dir` from now on, taking them as loaded.
        pub fn watch(self: *Self, assets: *const Assets, dir: []const u8) void {
            self.dir_len = @min(dir.len, self.dir_buf.len);
            @memcpy(self.dir_buf[0..self.dir_len], dir[0..self.dir_len]);
            _ = self.restamp(assets);
            self.settling = false;
            self.loaded_hash = self.hashFiles(assets) orelse 0;
        }

        /// `<dir>/<file>`, in `buf`.
        fn filePath(self: *const Self, buf: []u8, file: []const u8) []const u8 {
            return std.fmt.bufPrint(buf, "{s}/{s}", .{ self.dir_buf[0..self.dir_len], file }) catch "";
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
            const hash = self.hashFiles(assets) orelse return null;
            return if (hash == self.loaded_hash) null else hash;
        }

        /// Updates the stamps; returns whether any changed.
        fn restamp(self: *Self, assets: *const Assets) bool {
            var any = false;
            for (paths, &self.stamps) |file, *stamp| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                // a missing file (mid-install) reads as a zero stamp
                const new: Stamp = if (assets.stat(self.filePath(&buf, file))) |now|
                    .{ .mtime = now.mtime, .size = now.size }
                else |_|
                    .{};
                if (!std.meta.eql(new, stamp.*)) any = true;
                stamp.* = new;
            }
            return any;
        }

        /// Hash of every file's bytes, or null when the first is missing or one is not
        /// valid (yet).
        fn hashFiles(self: *const Self, assets: *const Assets) ?u64 {
            var hasher: std.hash.Wyhash = .init(0);
            for (paths, 0..) |file, i| {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const path = self.filePath(&buf, file);
                const bytes: ?[]u8 = if (i == 0)
                    assets.read(path) catch return null
                else
                    assets.readOptional(path) catch return null;
                const found = bytes orelse {
                    hasher.update("missing");
                    continue;
                };
                defer assets.gpa.free(found);
                if (!isValid(path, found)) {
                    log.warn("assets/{s} isn't a complete file; keeping the running one", .{path});
                    return null;
                }
                hasher.update(found);
            }
            return hasher.final();
        }
    };
}

const spirv_magic: u32 = 0x07230203;

fn isSpirv(_: []const u8, spv: []const u8) bool {
    return spv.len >= 20 and spv.len % 4 == 0 and
        std.mem.readInt(u32, spv[0..4], .little) == spirv_magic;
}

const png_signature = "\x89PNG\r\n\x1a\n";
const png_end = "IEND\xae\x42\x60\x82";

/// A pack's atlas when complete (see `isImage`), or any pack.zon: a half-written one
/// fails to parse, and the reload keeps the running pack.
fn isPackFile(path: []const u8, bytes: []const u8) bool {
    return std.mem.endsWith(u8, path, ".zon") or isImage(bytes);
}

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
    try std.testing.expect(isSpirv("", &spv));
    try std.testing.expect(!isSpirv("", spv[0..18]));
    spv[0] = 0;
    try std.testing.expect(!isSpirv("", &spv));
}

test isImage {
    try std.testing.expect(isImage(png_signature ++ "chunks" ++ png_end));
    try std.testing.expect(!isImage(png_signature ++ "chunks"));
    try std.testing.expect(isImage("\xff\xd8\xff\xe0 data \xff\xd9"));
    try std.testing.expect(!isImage("\xff\xd8\xff\xe0 data"));
    try std.testing.expect(!isImage("not an image"));
}

test "watched files" {
    try std.testing.expectEqualStrings("blocks.png", texture_files[0]);
    try std.testing.expectEqualStrings("ui.frag.spv", shader_files[shader_names.len - 1]);
    try std.testing.expect(isPackFile("textures/packs/x/pack.zon", ".{"));
    try std.testing.expect(!isPackFile("textures/packs/x/blocks.png", png_signature));
}
