//! The command line (opened with `/`) and the messages above the hotbar: what
//! commands answered. The App feeds it keys and typed text and runs what it submits
//! (game/commands.zig).

const std = @import("std");
const widgets = @import("widgets.zig");
const rgba = @import("../gfx/ui_batch.zig").rgba;
const commands = @import("../game/commands.zig");

const CommandLine = @This();

/// Messages kept, newest last.
const max_messages = 6;
/// Earlier lines Up and Down go back through.
const max_history = 16;
/// Messages show for this long, fading out over the last second.
const message_ns = 10 * std.time.ns_per_s;
const fade_ns = std.time.ns_per_s;

open: bool = false,
/// the slash that opened the line may arrive as typed text too
swallow_slash: bool = false,
buf: [commands.max_line_len]u8 = undefined,
len: usize = 0,
history: [max_history]Line = undefined,
history_len: usize = 0,
/// how far back Up has gone; 0 is the line being typed
recalled: usize = 0,
messages: [max_messages]Message = undefined,
message_count: usize = 0,

const Line = struct {
    buf: [commands.max_line_len]u8 = undefined,
    len: usize = 0,

    fn of(text: []const u8) Line {
        var l: Line = .{ .len = @min(text.len, commands.max_line_len) };
        @memcpy(l.buf[0..l.len], text[0..l.len]);
        return l;
    }

    fn slice(self: *const Line) []const u8 {
        return self.buf[0..self.len];
    }
};

const Message = struct {
    text: [160]u8 = undefined,
    len: usize = 0,
    /// when it was added
    time: i128,
};

/// Opens the line with "/" typed.
pub fn start(self: *CommandLine) void {
    self.open = true;
    self.swallow_slash = true;
    self.setLine("/");
    self.recalled = 0;
}

pub fn close(self: *CommandLine) void {
    self.open = false;
}

pub fn line(self: *const CommandLine) []const u8 {
    return self.buf[0..self.len];
}

fn setLine(self: *CommandLine, text: []const u8) void {
    self.len = @min(text.len, self.buf.len);
    @memcpy(self.buf[0..self.len], text[0..self.len]);
}

/// Adds typed text (printable ASCII; the rest is dropped).
pub fn typeText(self: *CommandLine, text_in: []const u8) void {
    var text = text_in;
    if (self.swallow_slash) {
        self.swallow_slash = false;
        if (text.len > 0 and text[0] == '/' and std.mem.eql(u8, self.line(), "/")) text = text[1..];
    }
    for (text) |char| {
        if (char < ' ' or char > '~' or self.len == self.buf.len) continue;
        self.buf[self.len] = char;
        self.len += 1;
    }
}

pub fn backspace(self: *CommandLine) void {
    self.swallow_slash = false;
    self.len -|= 1;
}

/// Up (`back` true) or Down through the lines submitted before.
pub fn recall(self: *CommandLine, back: bool) void {
    self.swallow_slash = false;
    if (back and self.recalled < self.history_len) self.recalled += 1;
    if (!back and self.recalled > 0) self.recalled -= 1;
    if (self.recalled == 0) return self.setLine("/");
    self.setLine(self.history[self.history_len - self.recalled].slice());
}

/// Closes the line and returns what was typed, if anything; it's kept for Up. The
/// slice lasts until the next `submit`.
pub fn submit(self: *CommandLine) ?[]const u8 {
    self.open = false;
    const text = std.mem.trim(u8, self.line(), " ");
    if (text.len == 0 or std.mem.eql(u8, text, "/")) return null;
    if (self.history_len == max_history) {
        std.mem.copyForwards(Line, self.history[0 .. max_history - 1], self.history[1..]);
        self.history_len -= 1;
    }
    self.history[self.history_len] = .of(text);
    self.history_len += 1;
    return self.history[self.history_len - 1].slice();
}

/// Shows `text` above the hotbar, from `now` (nanoseconds).
pub fn say(self: *CommandLine, text: []const u8, now: i128) void {
    if (self.message_count == max_messages) {
        std.mem.copyForwards(Message, self.messages[0 .. max_messages - 1], self.messages[1..]);
        self.message_count -= 1;
    }
    var m: Message = .{ .time = now, .len = @min(text.len, 160) };
    @memcpy(m.text[0..m.len], text[0..m.len]);
    self.messages[self.message_count] = m;
    self.message_count += 1;
}

/// Draws the messages (all of them while the line is open, recent ones otherwise) and
/// the line, at the bottom left above `bottom` (pixels from the top).
pub fn draw(self: *const CommandLine, ui: *widgets.Ui, bottom: f32, now: i128) void {
    const size = widgets.theme.body_size;
    const row = @round(ui.px(size * 1.6));
    const pad = @round(ui.px(8));
    var y = bottom - pad;
    if (self.open) {
        y -= row;
        ui.batch.rect(
            .{ .x = pad, .y = y, .w = ui.px(560), .h = row },
            .{ .top = rgba(0, 0, 0, 170) },
        );
        ui.text(pad * 2, y + row / 2, size, widgets.theme.text, self.line());
        // the caret
        const w = ui.font.measure(self.line(), ui.px(size));
        ui.batch.rect(.{
            .x = pad * 2 + w + ui.px(1),
            .y = y + row * 0.2,
            .w = @max(1, ui.px(1.5)),
            .h = row * 0.6,
        }, .{ .top = widgets.theme.text });
        y -= ui.px(4);
    }
    var i = self.message_count;
    while (i > 0) {
        i -= 1;
        const m = &self.messages[i];
        const age = now - m.time;
        if (!self.open and age > message_ns) break;
        const left: f32 = @floatFromInt(@max(0, message_ns - age));
        const alpha: f32 = if (self.open) 1 else @min(1, left / fade_ns);
        if (alpha <= 0) break;
        y -= row;
        const a: u8 = @intFromFloat(alpha * 255);
        const text = m.text[0..m.len];
        const w = ui.font.measure(text, ui.px(size));
        ui.batch.rect(
            .{ .x = pad, .y = y, .w = w + pad * 2, .h = row },
            .{ .top = rgba(0, 0, 0, @intFromFloat(alpha * 130)) },
        );
        ui.text(pad * 2, y + row / 2, size, rgba(232, 236, 244, a), text);
    }
}

const testing = std.testing;

test "the line opens with a slash, once" {
    var cl: CommandLine = .{};
    cl.start();
    cl.typeText("/locate");
    try testing.expectEqualStrings("/locate", cl.line());
    // the tab is dropped
    cl.typeText(" biome\tx");
    try testing.expectEqualStrings("/locate biomex", cl.line());
    cl.backspace();
    cl.backspace();
    cl.typeText("e plains");
    try testing.expectEqualStrings("/locate biome plains", cl.submit().?);
    try testing.expect(!cl.open);
}

test "up and down go through what was submitted" {
    var cl: CommandLine = .{};
    for ([_][]const u8{ "/tp 1 2", "/help" }) |l| {
        cl.start();
        cl.swallow_slash = false;
        cl.setLine(l);
        _ = cl.submit();
    }
    cl.start();
    // nothing typed: nothing to run
    try testing.expectEqual(null, cl.submit());
    cl.start();
    cl.recall(true);
    try testing.expectEqualStrings("/help", cl.line());
    cl.recall(true);
    cl.recall(true);
    try testing.expectEqualStrings("/tp 1 2", cl.line());
    cl.recall(false);
    cl.recall(false);
    try testing.expectEqualStrings("/", cl.line());
}

test "messages keep the newest" {
    var cl: CommandLine = .{};
    for (0..10) |i| {
        var buf: [8]u8 = undefined;
        cl.say(std.fmt.bufPrint(&buf, "m{d}", .{i}) catch unreachable, @intCast(i));
    }
    try testing.expectEqual(max_messages, cl.message_count);
    try testing.expectEqualStrings("m9", cl.messages[max_messages - 1].text[0..2]);
}
