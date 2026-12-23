//! A short announcement at the top of the screen, such as "Creative mode". It shows for
//! `show_ns`, or until the next one takes its place.

const std = @import("std");
const ecs = @import("../ecs.zig");

const Banner = @This();

/// How long a banner shows.
pub const show_ns = 5 * std.time.ns_per_s;

/// takes the text away when its time is up
timers: Timers,
buf: [96]u8 = undefined,
len: usize = 0,

const Timers = ecs.Scheduler(*Banner);

/// Counts the time shown, then takes the text away.
const Expire = struct {
    left_ns: u64 = show_ns,

    pub fn update(
        self: *Expire,
        delta_ns: u64,
        banner: *Banner,
        control: *ecs.Control,
    ) void {
        self.left_ns -|= delta_ns;
        if (self.left_ns > 0) return;
        banner.len = 0;
        control.succeed();
    }
};

pub fn init(allocator: std.mem.Allocator) Banner {
    return .{ .timers = .init(allocator) };
}

pub fn deinit(self: *Banner) void {
    self.timers.deinit();
}

/// Shows `str` (cut to fit) in place of what was there, for the whole time.
pub fn show(self: *Banner, str: []const u8) void {
    self.clear();
    // without a timer it would never go away
    self.timers.attach(Expire{}) catch return;
    self.len = @min(str.len, self.buf.len);
    @memcpy(self.buf[0..self.len], str[0..self.len]);
}

/// Takes the banner away now.
pub fn clear(self: *Banner) void {
    self.timers.clear();
    self.len = 0;
}

/// Lets `delta_ns` of its time pass.
pub fn update(self: *Banner, delta_ns: u64) void {
    self.timers.update(delta_ns, self);
}

/// What it says now, if it shows.
pub fn text(self: *const Banner) ?[]const u8 {
    return if (self.len == 0) null else self.buf[0..self.len];
}

const testing = std.testing;

test "a banner goes away once its time is up" {
    var banner: Banner = .init(testing.allocator);
    defer banner.deinit();
    try testing.expectEqual(null, banner.text());
    banner.show("Creative mode");
    banner.update(show_ns - 1);
    try testing.expectEqualStrings("Creative mode", banner.text().?);
    banner.update(1);
    try testing.expectEqual(null, banner.text());
    try testing.expect(banner.timers.empty());
}

test "a new banner replaces the old one and has the whole time" {
    var banner: Banner = .init(testing.allocator);
    defer banner.deinit();
    banner.show("Flying on");
    banner.update(show_ns - 1);
    banner.show("Flying off");
    try testing.expectEqual(1, banner.timers.len());
    banner.update(show_ns - 1);
    try testing.expectEqualStrings("Flying off", banner.text().?);
    banner.clear();
    try testing.expectEqual(null, banner.text());
    try testing.expect(banner.timers.empty());
}
