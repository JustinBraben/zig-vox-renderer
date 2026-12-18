//! The hot-reload host (`zig build run -Dhot`): a thin exe that loads the game as a
//! library (`guest.zig`), owns the `App`'s memory, and swaps in the library's new
//! code whenever `zig build game -Dhot` rewrites it. It never imports the game itself.
//! This file is not reloadable: changing it needs the game closed and rebuilt, since
//! Windows can't overwrite the running exe.
//!
//! A replaced build stays loaded: the state still points into it (dvui's embedded fonts,
//! string literals, jobs' `run` functions), so unloading it would leave those dangling.
//! rl keeps replaced builds loaded as its rollback history, which is why the reloader
//! has crash handling on; guest calls go through `get()`, so nothing is fault-guarded.

const std = @import("std");
const rl = @import("rl");
const api = @import("api.zig");

const log = std.log.scoped(.hot);

/// Replaced builds kept loaded (about 18 MB each in Debug); one more reload than this
/// needs a restart.
const kept_builds = 16;
const Reloader = rl.Reloader(api.Api, .{
    .crash_handling = true,
    .rollback_depth = kept_builds,
});

/// How many frames a new build that can't be read yet (still being written) is retried.
const probe_retry_frames = 120;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    const exe_dir = try std.process.executableDirPathAlloc(io, gpa);
    defer gpa.free(exe_dir);
    const guest_path = try std.fs.path.join(gpa, &.{ exe_dir, rl.libName(api.guest_name) });
    defer gpa.free(guest_path);
    const probe_path = try std.fs.path.join(gpa, &.{
        exe_dir,
        rl.lib_prefix ++ api.guest_name ++ ".probe" ++ rl.lib_suffix,
    });
    defer gpa.free(probe_path);

    var reloader = try Reloader.init(gpa, io, .{ .source_path = guest_path });
    defer reloader.deinit();
    try reloader.load();

    const layout = reloader.get().state_layout();
    var state = try rl.State.alloc(gpa, reloader.get().state_size(), reloader.get().state_align());
    defer state.free(gpa);

    const ctx: api.HostContext = .{
        .gpa = gpa,
        .environ = init.environ_map,
        .args = try init.minimal.args.toSlice(init.arena.allocator()),
    };
    if (!reloader.get().init(state.ptr, &ctx)) return error.GuestInitFailed;
    defer reloader.get().deinit(state.ptr);

    var watcher = try rl.Watcher.start(gpa, .{ .path = guest_path });
    defer watcher.stop();

    log.info(
        "hot reload on: edit the game and run `zig build game -Dhot` to swap in the new code",
        .{},
    );

    // above 0 while a new build is waiting to be read
    var retry_frames: u32 = 0;
    while (reloader.get().iterate(state.ptr)) {
        if (watcher.pending()) retry_frames = probe_retry_frames;
        if (retry_frames == 0) continue;

        const new_layout = probeLayout(io, guest_path, probe_path) catch |err| {
            retry_frames -= 1;
            if (retry_frames == 0) log.warn(
                "couldn't read the new build ({t}); keeping the running code",
                .{err},
            );
            continue;
        };
        retry_frames = 0;
        if (new_layout != layout) {
            log.err("the new build changes App's memory layout; restart the game to use it", .{});
            continue;
        }
        if (reloader.history_len == kept_builds) {
            log.err(
                "{d} replaced builds are loaded already; restart the game to reload",
                .{kept_builds},
            );
            continue;
        }

        reloader.get().before_reload(state.ptr);
        reloader.reload(.{}) catch |err| {
            log.warn("reload failed, keeping the running code: {t}", .{err});
            reloader.get().reloaded(state.ptr);
            continue;
        };
        reloader.get().reloaded(state.ptr);
        log.info("reloaded the game code (build {d}) (test edit) MORE", .{reloader.version});
    }
}

/// The new build's `state_layout`, read from a copy so the build output isn't locked
/// while `zig build` may still write to it.
fn probeLayout(io: std.Io, guest_path: []const u8, probe_path: []const u8) !u64 {
    const cwd = std.Io.Dir.cwd();
    try cwd.copyFile(guest_path, cwd, probe_path, io, .{});
    defer cwd.deleteFile(io, probe_path) catch {};
    var lib = try rl.DynLib.open(probe_path);
    defer lib.close();
    const stateLayout = lib.lookup(
        *const fn () callconv(.c) u64,
        api.Api.symbol_prefix ++ "state_layout",
    ) orelse return error.SymbolNotFound;
    return stateLayout();
}
