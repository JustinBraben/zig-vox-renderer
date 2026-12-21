//! Files installed next to the executable under `assets/` (see build.zig): compiled
//! shaders in `shaders/`, textures in `textures/`, the menus' baked font in `fonts/`,
//! player skins in `skins/` (fetched with `zig build skin`, never in git). Paths are resolved against the
//! executable's directory, so it runs from any working directory.

const std = @import("std");
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.assets);

const Assets = @This();

/// Largest file `read` accepts.
const max_file_size = 256 * 1024 * 1024;

io: std.Io,
gpa: Allocator,
/// `<exe dir>/assets`
dir: std.Io.Dir,

pub fn init(io: std.Io, gpa: Allocator) !Assets {
    const exe_dir = try std.process.executableDirPathAlloc(io, gpa);
    defer gpa.free(exe_dir);
    const path = try std.fs.path.join(gpa, &.{ exe_dir, "assets" });
    defer gpa.free(path);

    const dir = std.Io.Dir.openDirAbsolute(io, path, .{}) catch |err| {
        log.err(
            "assets not found at {s}: {s} (run `zig build` to install them)",
            .{ path, @errorName(err) },
        );
        return error.AssetsNotFound;
    };
    log.info("loading assets from {s}", .{path});
    return .{ .io = io, .gpa = gpa, .dir = dir };
}

pub fn deinit(self: *Assets) void {
    self.dir.close(self.io);
}

/// Reads `assets/<path>`; free the result with `self.gpa`.
pub fn read(self: *const Assets, path: []const u8) ![]u8 {
    return self.dir.readFileAlloc(self.io, path, self.gpa, .limited(max_file_size)) catch |err| {
        log.err("reading assets/{s} failed: {s}", .{ path, @errorName(err) });
        return err;
    };
}

/// Reads the SPIR-V for `name` (e.g. "voxel.vert"); free the result with `self.gpa`.
pub fn readShader(self: *const Assets, name: []const u8) ![]align(@alignOf(u32)) u8 {
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "shaders/{s}.spv", .{name});
    return self.dir.readFileAllocOptions(
        self.io,
        path,
        self.gpa,
        .limited(max_file_size),
        .of(u32),
        null,
    ) catch |err| {
        log.err("reading assets/{s} failed: {s}", .{ path, @errorName(err) });
        return err;
    };
}

/// The skins in `assets/skins/`: their file names without `.png`, sorted. None when
/// there's no such folder. Free with `freeNames`.
pub fn listSkins(self: *const Assets) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer freeNames(self.gpa, names.items);
    defer names.deinit(self.gpa);
    const dir = self.dir.openDir(self.io, "skins", .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(self.io);
    var it = dir.iterate();
    while (try it.next(self.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".png")) continue;
        const name = try self.gpa.dupe(u8, entry.name[0 .. entry.name.len - ".png".len]);
        errdefer self.gpa.free(name);
        try names.append(self.gpa, name);
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return names.toOwnedSlice(self.gpa);
}

pub fn freeNames(gpa: Allocator, names: []const []const u8) void {
    for (names) |name| gpa.free(name);
    gpa.free(names);
}

/// Last change of `assets/<path>`, for noticing that it was rewritten.
pub fn stat(self: *const Assets, path: []const u8) !struct { mtime: i96, size: u64 } {
    const st = try self.dir.statFile(self.io, path, .{});
    return .{ .mtime = st.mtime.nanoseconds, .size = st.size };
}
