//! Root of the hot-reloadable game library (`-Dhot`): exports `App` behind the C ABI
//! that `api.Api` describes. The host owns the state's memory, so it survives a
//! reload; only this library's code is swapped.

const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");

const App = @import("app");
const layout = @import("layout.zig");
const HostContext = @import("api.zig").HostContext;

const log = std.log.scoped(.hot);

/// What lives in the host's state buffer.
///
/// The game gets its own `Io` rather than the host's: every build numbers Zig errors
/// its own way, so an `error.FileNotFound` coming back through the host's code would be
/// read as some other error here. Across reloads the same goes for two builds of the
/// game, and their `Io.Threaded`s can't share a thread pool either, so each build runs
/// its own: the old one shuts its down in `before_reload` (after the world's workers
/// stopped) and the new one starts another in `reloaded`, at the same address. The
/// `Io` that `App` holds, and copies into the world, the saves and dvui, points at
/// `threaded` and `io_vtable` here, so all those copies move to the new build at once.
const State = struct {
    gpa: std.mem.Allocator,
    threaded: std.Io.Threaded,
    io_vtable: std.Io.VTable,
    app: App,

    fn io(self: *State) std.Io {
        return .{ .userdata = &self.threaded, .vtable = &self.io_vtable };
    }

    /// Starts this build's `Io` and points `io_vtable` at its functions.
    fn startIo(self: *State) void {
        self.threaded = .init(self.gpa, .{});
        self.io_vtable = self.threaded.io().vtable.*;
    }
};

fn state(ptr: *anyopaque) *State {
    return @ptrCast(@alignCast(ptr));
}

fn stateSize() callconv(.c) usize {
    return @sizeOf(State);
}

fn stateAlign() callconv(.c) usize {
    return @alignOf(State);
}

fn stateLayout() callconv(.c) u64 {
    return layout.fingerprint(State);
}

fn init(ptr: *anyopaque, ctx: *const HostContext) callconv(.c) bool {
    if (builtin.os.tag == .windows) {
        // see src/main.zig
        dvui.Backend.Common.windowsAttachConsole() catch {};
    }
    // `--help` or a bad option: nothing to start (the host owns the strings)
    const args = (App.Args.fromCommandLine(ctx.args) catch return false) orelse return false;
    const s = state(ptr);
    s.gpa = ctx.gpa;
    s.startIo();
    s.app.init(ctx.gpa, s.io(), ctx.environ, &args) catch |err| {
        log.err("starting the game failed: {t}", .{err});
        s.threaded.deinit();
        return false;
    };
    // installing new shaders or textures while the game runs reloads them
    s.app.shader_watch.enabled = true;
    s.app.texture_watch.enabled = true;
    return true;
}

fn iterate(ptr: *anyopaque) callconv(.c) bool {
    return state(ptr).app.iterate() catch |err| {
        log.err("frame failed: {t}", .{err});
        return false;
    };
}

fn deinit(ptr: *anyopaque) callconv(.c) void {
    const s = state(ptr);
    s.app.deinit();
    s.threaded.deinit();
}

fn beforeReload(ptr: *anyopaque) callconv(.c) void {
    const s = state(ptr);
    s.app.beforeReload();
    s.threaded.deinit();
}

fn reloaded(ptr: *anyopaque) callconv(.c) void {
    const s = state(ptr);
    s.startIo();
    s.app.reloaded();
}

comptime {
    @export(&stateSize, .{ .name = "vox_state_size" });
    @export(&stateAlign, .{ .name = "vox_state_align" });
    @export(&stateLayout, .{ .name = "vox_state_layout" });
    @export(&init, .{ .name = "vox_init" });
    @export(&iterate, .{ .name = "vox_iterate" });
    @export(&deinit, .{ .name = "vox_deinit" });
    @export(&beforeReload, .{ .name = "vox_before_reload" });
    @export(&reloaded, .{ .name = "vox_reloaded" });
}
