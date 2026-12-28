//! For tests that check a shader has the same numbers as the Zig code: reads the GLSL when
//! the test runs, so shaders are never part of a binary. build.zig's `addTestRun` runs the
//! tests from the repo's folder and lists the files read here as their inputs, so changing
//! a shader runs them again.

const std = @import("std");
const testing = std.testing;
const file_system = @import("../file_system.zig");

/// Reads `assets/shaders/<name>` (e.g. "voxel.vert"); free the result with
/// `testing.allocator`.
pub fn read(comptime name: []const u8) ![]u8 {
    const path = "assets/shaders/" ++ name;
    return file_system.readFile(
        testing.io,
        testing.allocator,
        file_system.cwd(),
        path,
        1024 * 1024,
    ) catch |err| {
        std.debug.print("reading {s} failed: {s} (tests run from the repo's folder)\n", .{ path, @errorName(err) });
        return err;
    };
}
