//! The files and folders the game and its tools read and write: whole files read into
//! memory, files written or replaced whole, and folders opened or created. New file
//! access goes through here rather than `std.Io.Dir`.
//!
//! Every path is relative to a `Dir`: `cwd()`, or one of the open functions' results.
//! What a failure means is the caller's to log. This file imports only `std`, so
//! build.zig also gives it to the tools, as the `file_system` module.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Dir = Io.Dir;

const log = std.log.scoped(.file_system);

/// The folder the program was started in, for paths from the command line.
pub fn cwd() Dir {
    return .cwd();
}

/// What `openExeDir` does when the folder is missing.
pub const Missing = enum { fail, create };

/// Opens `sub_path` next to the executable, so it doesn't matter where the program was
/// started. Logs the full path, whether it opened or not.
pub fn openExeDir(io: Io, gpa: Allocator, sub_path: []const u8, missing: Missing) !Dir {
    const exe_path = try std.process.executableDirPathAlloc(io, gpa);
    defer gpa.free(exe_path);
    const dir = openUnder(io, exe_path, sub_path, missing) catch |err| {
        log.err("opening {s}/{s} failed: {t}", .{ exe_path, sub_path, err });
        return err;
    };
    log.info("using {s}/{s}", .{ exe_path, sub_path });
    return dir;
}

fn openUnder(io: Io, absolute_path: []const u8, sub_path: []const u8, missing: Missing) !Dir {
    const parent = try Dir.openDirAbsolute(io, absolute_path, .{});
    defer parent.close(io);
    return switch (missing) {
        .fail => try parent.openDir(io, sub_path, .{}),
        .create => try openOrCreateDir(io, parent, sub_path),
    };
}

/// `saves/` next to the executable, where the game and the server keep their worlds;
/// created when missing.
pub fn openSavesDir(io: Io, gpa: Allocator) !Dir {
    return openExeDir(io, gpa, "saves", .create);
}

/// Opens the folder at `path`, creating it and the ones above it when missing.
pub fn openOrCreateDir(io: Io, dir: Dir, path: []const u8) !Dir {
    return dir.createDirPathOpen(io, path, .{});
}

/// Creates the folder at `path` and the ones above it, those that are missing.
pub fn createDirPath(io: Io, dir: Dir, path: []const u8) !void {
    return dir.createDirPath(io, path);
}

/// Opens the folder at `path` so that its entries can be listed with `iterate`.
pub fn openDirToList(io: Io, dir: Dir, path: []const u8) !Dir {
    return dir.openDir(io, path, .{ .iterate = true });
}

/// Reads the whole file; `error.StreamTooLong` when it has `max_size` bytes or more.
/// Free the result with `gpa`.
pub fn readFile(io: Io, gpa: Allocator, dir: Dir, path: []const u8, max_size: usize) ![]u8 {
    return dir.readFileAlloc(io, path, gpa, .limited(max_size));
}

/// `readFile`, or null when there's no such file.
pub fn readFileOptional(
    io: Io,
    gpa: Allocator,
    dir: Dir,
    path: []const u8,
    max_size: usize,
) !?[]u8 {
    return readFile(io, gpa, dir, path, max_size) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

/// `readFileOptional` with a 0 after the text, as the ZON parser wants it.
pub fn readTextOptional(
    io: Io,
    gpa: Allocator,
    dir: Dir,
    path: []const u8,
    max_size: usize,
) !?[:0]u8 {
    return dir.readFileAllocOptions(
        io,
        path,
        gpa,
        .limited(max_size),
        .of(u8),
        0,
    ) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

/// `readFile` into memory aligned for `T`, such as SPIR-V for `u32`.
pub fn readFileAligned(
    comptime T: type,
    io: Io,
    gpa: Allocator,
    dir: Dir,
    path: []const u8,
    max_size: usize,
) ![]align(@alignOf(T)) u8 {
    return dir.readFileAllocOptions(
        io,
        path,
        gpa,
        .limited(max_size),
        .of(T),
        null,
    );
}

/// Writes `data` as the whole file, in place: a crash midway leaves half of it. Use
/// `replaceFile` for anything the player would miss.
pub fn writeFile(io: Io, dir: Dir, path: []const u8, data: []const u8) !void {
    return dir.writeFile(io, .{ .sub_path = path, .data = data });
}

/// Writes `data` to `<path>.tmp` and renames it over `path`, so a crash midway leaves
/// the old file whole.
pub fn replaceFile(io: Io, dir: Dir, path: []const u8, data: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = std.fmt.bufPrint(&buf, "{s}.tmp", .{path}) catch return error.NameTooLong;
    try writeFile(io, dir, tmp, data);
    try dir.rename(tmp, dir, path, io);
}

const testing = std.testing;

test "a missing file is null only when optional" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const gpa = testing.allocator;
    try testing.expectError(error.FileNotFound, readFile(io, gpa, tmp.dir, "none", 16));
    try testing.expectEqual(null, try readFileOptional(io, gpa, tmp.dir, "none", 16));
    try testing.expectEqual(null, try readTextOptional(io, gpa, tmp.dir, "none", 16));
}

test "files read back as written, up to the size limit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const gpa = testing.allocator;
    try writeFile(io, tmp.dir, "file", "12345678");

    const data = try readFile(io, gpa, tmp.dir, "file", 9);
    defer gpa.free(data);
    try testing.expectEqualStrings("12345678", data);
    const text = (try readTextOptional(io, gpa, tmp.dir, "file", 9)).?;
    defer gpa.free(text);
    try testing.expectEqualStrings("12345678", text);
    const words = try readFileAligned(u32, io, gpa, tmp.dir, "file", 9);
    defer gpa.free(words);
    try testing.expectEqual(2, std.mem.bytesAsSlice(u32, words).len);

    try testing.expectError(error.StreamTooLong, readFile(io, gpa, tmp.dir, "file", 8));
    // too big isn't missing
    try testing.expectError(
        error.StreamTooLong,
        readFileOptional(io, gpa, tmp.dir, "file", 8),
    );
}

test "replacing a file leaves only the new one" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = testing.io;
    const gpa = testing.allocator;
    try replaceFile(io, tmp.dir, "file", "the old, longer text");
    try replaceFile(io, tmp.dir, "file", "new");
    const data = try readFile(io, gpa, tmp.dir, "file", 64);
    defer gpa.free(data);
    try testing.expectEqualStrings("new", data);

    var it = tmp.dir.iterate();
    try testing.expectEqualStrings("file", (try it.next(io)).?.name);
    try testing.expectEqual(null, try it.next(io));
}

test "nested folders are created once and opened again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    {
        const dir = try openOrCreateDir(io, tmp.dir, "a/b");
        defer dir.close(io);
        try writeFile(io, dir, "file", "");
    }
    try createDirPath(io, tmp.dir, "a/b");
    const again = try openOrCreateDir(io, tmp.dir, "a/b");
    defer again.close(io);
    const list = try openDirToList(io, tmp.dir, "a/b");
    defer list.close(io);
    var it = list.iterate();
    try testing.expectEqualStrings("file", (try it.next(io)).?.name);
    try testing.expectError(error.FileNotFound, openDirToList(io, tmp.dir, "a/c"));
}
