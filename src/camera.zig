//! The cameras. `Camera` is a position, a direction and the matrices drawn with them;
//! App keeps one at the player's eye, looking where they look, whichever way the game is
//! seen. `FirstPerson` turns it with the mouse and shows the world from it (or from
//! behind or in front of the player); `Orbit` watches from further away, with the mouse
//! free.

pub const Camera = @import("camera/Camera.zig");
pub const FirstPerson = @import("camera/FirstPerson.zig");
pub const Orbit = @import("camera/Orbit.zig");
pub const Cutaway = @import("camera/Cutaway.zig");

/// How the world is seen; F5 goes through them in this order.
pub const View = enum {
    /// from the player's eye
    first,
    /// looking where the player looks, from behind them
    behind,
    /// looking back at the player
    front,
    /// from further away, with the mouse free (`Orbit`)
    orbit,

    pub fn next(self: View) View {
        return switch (self) {
            .first => .behind,
            .behind => .front,
            .front => .orbit,
            .orbit => .first,
        };
    }
};

test {
    @import("std").testing.refAllDecls(@This());
}

test "F5 goes through every view and comes back" {
    const testing = @import("std").testing;
    var view: View = .first;
    var seen: usize = 0;
    while (true) {
        view = view.next();
        seen += 1;
        if (view == .first) break;
    }
    try testing.expectEqual(@typeInfo(View).@"enum".field_names.len, seen);
}
