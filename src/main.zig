//! Entry point: runs `App` one frame at a time until it asks to quit.

const std = @import("std");
const builtin = @import("builtin");
const dvui = @import("dvui");

const App = @import("App.zig");

pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag == .windows) {
        // on windows graphical apps have no console, so output goes to nowhere - attach it manually. related: https://github.com/ziglang/zig/issues/4196
        dvui.Backend.Common.windowsAttachConsole() catch {};
    }

    // the strings in `args` point into the arena, which lasts the whole run
    const raw_args = try init.minimal.args.toSlice(init.arena.allocator());
    // a bad option has been explained already: no error trace on top
    const args = App.Args.fromCommandLine(raw_args) catch std.process.exit(2) orelse return;

    // several of the app's fields point at others, so it lives at one address
    const app = try init.gpa.create(App);
    defer init.gpa.destroy(app);
    try app.init(
        init.gpa,
        init.io,
        init.environ_map,
        &args,
    );
    defer app.deinit();

    while (try app.iterate()) {}
}
