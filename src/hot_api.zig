//! What the hot-reload host (`hot_host.zig`) and the game library (`hot_guest.zig`)
//! agree on: the library's name, its exported functions, and what the host hands it.
//! Only built with `-Dhot`.

const std = @import("std");

/// Base name of the game library: `vox_game.dll` / `libvox_game.so`.
pub const guest_name = "vox_game";

/// What `App.init` needs from the process, owned by the host so it outlives every
/// reload. The allocator's vtable points into the host, which is never unloaded; its
/// calls return no errors, so it is safe to share. The game makes its own `Io` (see
/// `hot_guest.State`), since the errors `Io` returns can't cross between builds.
pub const HostContext = struct {
    gpa: std.mem.Allocator,
    environ: *std.process.Environ.Map,
    args: []const [:0]const u8,
};

/// The game library's exports, as `rl.Reloader` looks them up (`vox_init`, ...).
pub const Api = struct {
    pub const symbol_prefix = "vox_";
    /// `@sizeOf(App)` / `@alignOf(App)`: the host allocates the state once
    pub const state_size = fn () callconv(.c) usize;
    pub const state_align = fn () callconv(.c) usize;
    /// `layout.fingerprint(App)`: a build with another one can't take over the state
    pub const state_layout = fn () callconv(.c) u64;
    /// `App.init` into the host's state buffer; false when it failed (logged)
    pub const init = fn (state: *anyopaque, ctx: *const HostContext) callconv(.c) bool;
    /// one frame; false to quit, also when the frame failed (logged)
    pub const iterate = fn (state: *anyopaque) callconv(.c) bool;
    pub const deinit = fn (state: *anyopaque) callconv(.c) void;
    /// called on the running code just before a reload
    pub const before_reload = fn (state: *anyopaque) callconv(.c) void;
    /// called on the new code right after a reload, or on the running code again when
    /// the reload failed
    pub const reloaded = fn (state: *anyopaque) callconv(.c) void;
};
