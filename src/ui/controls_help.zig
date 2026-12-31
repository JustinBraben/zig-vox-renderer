//! The lines of the controls listed on the left of the screen while playing, for how the
//! world is seen and what the player can do now, with the keys as bound.

const std = @import("std");
const controls = @import("../controls.zig");
const HelpLine = @import("hud.zig").HelpLine;

pub const State = struct {
    /// the third-person camera with the free mouse, rather than first person and the like
    orbit: bool,
    /// its build mode
    build: bool = false,
    /// its settlement mode
    settlement: bool = false,
    /// it follows the player
    locked: bool = true,
    creative: bool,
    flying: bool,
    /// whether the controls are listed, or only the key that shows them
    shown: bool,
};

pub const max_lines = 17;

/// The lines, and the text of their keys, which they point into: it must stay where it is.
pub const List = struct {
    buf: [max_lines]HelpLine = undefined,
    keys: [max_lines][80]u8 = undefined,
    len: usize = 0,

    pub fn lines(self: *const List) []const HelpLine {
        return self.buf[0..self.len];
    }

    pub fn build(self: *List, bindings: *const controls.Bindings, state: State) void {
        self.len = 0;
        if (!state.shown) return self.bound(bindings, &.{.blueprint_help}, "Show controls");

        const moves = [_]controls.Action{ .move_forward, .move_left, .move_back, .move_right };
        const free_camera = state.orbit and !state.locked;
        self.bound(bindings, &moves, if (free_camera) "Move the camera" else "Move");
        if (free_camera) {
            self.bound(bindings, &.{ .jump, .descend }, "Camera up / down");
        } else if (state.flying) {
            self.bound(bindings, &.{ .jump, .descend }, "Fly up / down");
        } else {
            self.bound(bindings, &.{.jump}, "Jump");
        }
        self.bound(bindings, &.{.sprint}, "Sprint");
        if (state.orbit) {
            self.add("Left click", if (state.settlement)
                "Give a villager a job"
            else if (state.build) "Place / use" else "Break / attack");
            self.add("Right click", "Walk there");
            self.add("Shift + click", "Queue it for later");
            self.add("Middle drag", "Turn the camera");
            self.add("Mouse wheel", "Zoom");
            self.add("1-9", "Pick a hotbar slot");
        } else {
            self.bound(bindings, &.{.break_block}, "Break / attack");
            self.bound(bindings, &.{.place_block}, "Place / use");
            self.add("1-9 or wheel", "Pick a hotbar slot");
        }
        self.bound(bindings, &.{.inventory}, "Inventory");
        if (state.orbit) {
            self.bound(
                bindings,
                &.{.build_mode},
                if (state.build) "Leave build mode" else "Build mode",
            );
            self.bound(
                bindings,
                &.{ .blueprint_mode, .settlement_mode },
                "Blueprint / settlement mode",
            );
            if (!state.locked) self.bound(bindings, &.{.camera_lock}, "Lock the camera");
        } else {
            self.bound(bindings, &.{.camera_view}, "Change the camera");
        }
        self.bound(
            bindings,
            &.{.toggle_mode},
            if (state.creative) "Survival mode" else "Creative mode",
        );
        if (state.creative) {
            self.bound(bindings, &.{.toggle_fly}, if (state.flying) "Stop flying" else "Fly");
        }
        self.add("Esc", if (state.orbit) "Stop, go back or menu" else "Menu");
        self.bound(bindings, &.{.blueprint_help}, "Hide these controls");
    }

    fn add(self: *List, keys: []const u8, does: []const u8) void {
        self.buf[self.len] = .{ .keys = keys, .does = does };
        self.len += 1;
    }

    /// A line for the inputs that `actions` are bound to.
    fn bound(
        self: *List,
        bindings: *const controls.Bindings,
        actions: []const controls.Action,
        does: []const u8,
    ) void {
        var out: std.Io.Writer = .fixed(&self.keys[self.len]);
        for (actions, 0..) |action, i| {
            var name: [16]u8 = undefined;
            // the buffer has room for four of the longest names
            if (i > 0) out.writeAll(if (actions.len == 2) " / " else " ") catch {};
            out.writeAll(bindings.get(action).name(&name)) catch {};
        }
        self.add(out.buffered(), does);
    }
};

const testing = std.testing;

/// The keys of the line that says `does`.
fn keysFor(list: *const List, does: []const u8) ?[]const u8 {
    for (list.lines()) |line| if (std.mem.eql(u8, line.does, does)) return line.keys;
    return null;
}

test "the lines follow the bindings" {
    var bindings: controls.Bindings = .defaults;
    var list: List = .{};
    const state: State = .{ .orbit = true, .creative = false, .flying = false, .shown = true };
    list.build(&bindings, state);
    try testing.expectEqualStrings("W A S D", keysFor(&list, "Move").?);
    try testing.expectEqualStrings("Space", keysFor(&list, "Jump").?);
    _ = bindings.swap(.jump, .{ .key = .z });
    _ = bindings.swap(.blueprint_help, .{ .key = .k });
    list.build(&bindings, state);
    try testing.expectEqualStrings("Z", keysFor(&list, "Jump").?);
    try testing.expectEqualStrings("K", keysFor(&list, "Hide these controls").?);
}

test "the lines follow what the player can do" {
    const bindings: controls.Bindings = .defaults;
    var list: List = .{};
    var state: State = .{ .orbit = true, .creative = false, .flying = false, .shown = true };
    list.build(&bindings, state);
    try testing.expectEqualStrings("Left click", keysFor(&list, "Break / attack").?);
    try testing.expectEqual(null, keysFor(&list, "Fly"));
    try testing.expectEqual(null, keysFor(&list, "Lock the camera"));

    state.build = true;
    state.creative = true;
    state.locked = false;
    list.build(&bindings, state);
    try testing.expectEqualStrings("Left click", keysFor(&list, "Place / use").?);
    try testing.expectEqualStrings("F", keysFor(&list, "Fly").?);
    try testing.expectEqualStrings("C", keysFor(&list, "Lock the camera").?);
    // the most there are
    try testing.expectEqual(max_lines, list.len);

    state.shown = false;
    list.build(&bindings, state);
    try testing.expectEqual(1, list.len);
    try testing.expectEqualStrings("H", keysFor(&list, "Show controls").?);

    list.build(&bindings, .{ .orbit = false, .creative = true, .flying = true, .shown = true });
    try testing.expectEqualStrings("Mouse Right", keysFor(&list, "Place / use").?);
    try testing.expectEqualStrings("Space / Left Ctrl", keysFor(&list, "Fly up / down").?);
    try testing.expectEqual(null, keysFor(&list, "Walk there"));
}
