//! The Controls screen of the menus: every action and its key or mouse button, filtered
//! by a search field. Clicking an action's input rebinds it to the next key or button;
//! one already in use asks before the two actions swap. Undo (or Ctrl+Z) steps back
//! through the changes made since the screen opened.

const std = @import("std");

const controls = @import("../controls.zig");
const Action = controls.Action;
const Bindings = controls.Bindings;
const widgets = @import("widgets.zig");
const Ui = widgets.Ui;
const Rect = widgets.Rect;
const Column = widgets.Column;
const id = widgets.id;
const idIndex = widgets.idIndex;
const theme = widgets.theme;
const rgba = @import("../gfx/ui_batch.zig").rgba;
const fade = @import("../gfx/ui_batch.zig").fade;

/// the screen's content width, in UI units
pub const content_width = 560;
const row_height = 34;
const button_height = 40;
/// the most list lines (headings and rows) shown at once; the wheel scrolls the rest
pub const visible_lines = 11;
/// how long rows changed by a swap or an undo glow, in seconds
const flash_seconds = 1.2;
const max_history = 32;

pub const search_id = id("controls_search");

pub const State = struct {
    query_buf: [32]u8 = undefined,
    query_len: usize = 0,
    /// the first list line shown
    scroll: usize = 0,
    /// the action waiting for its new input
    capturing: ?Action = null,
    /// an input already in use, waiting for Swap or Cancel
    conflict: ?Conflict = null,
    /// the bindings before each change, oldest first, for Undo
    history: [max_history]Bindings = undefined,
    history_len: usize = 0,
    /// rows changed by the last swap or undo, glowing until `flash_until` (seconds)
    flash: [2]?Action = .{ null, null },
    flash_until: f64 = 0,
    /// a note in place of the prompt, e.g. why a key was refused
    note: ?[]const u8 = null,

    pub const Conflict = struct {
        action: Action,
        input: controls.Input,
        /// the action `input` is bound to now
        other: Action,
    };

    pub fn query(self: *const State) []const u8 {
        return self.query_buf[0..self.query_len];
    }

    fn remember(self: *State, bindings: *const Bindings) void {
        if (self.history_len == max_history) {
            std.mem.copyForwards(Bindings, self.history[0 .. max_history - 1], self.history[1..]);
            self.history_len -= 1;
        }
        self.history[self.history_len] = bindings.*;
        self.history_len += 1;
    }

    fn flashRows(self: *State, a: ?Action, b: ?Action, now: f64) void {
        self.flash = .{ a, b };
        self.flash_until = now + flash_seconds;
    }

    fn flashing(self: *const State, action: Action, now: f64) ?f32 {
        if (now >= self.flash_until) return null;
        if (self.flash[0] != action and self.flash[1] != action) return null;
        return @floatCast((self.flash_until - now) / flash_seconds);
    }
};

pub const Result = enum {
    none,
    /// the bindings changed: save them
    changed,
    /// Back or Esc: leave the screen
    back,
};

/// A line of the list: a category's heading or an action's row.
const Line = union(enum) {
    heading: controls.Category,
    row: Action,
};

/// The headings and rows that match the search, in order.
fn lines(buf: *[Action.count * 2]Line, bindings: *const Bindings, query: []const u8) []const Line {
    var n: usize = 0;
    var last: ?controls.Category = null;
    for (0..Action.count) |i| {
        const action: Action = @fromBackingInt(@intCast(i));
        if (!controls.matches(action, bindings, query)) continue;
        const category = action.info().category;
        if (last != category) {
            buf[n] = .{ .heading = category };
            n += 1;
            last = category;
        }
        buf[n] = .{ .row = action };
        n += 1;
    }
    return buf[0..n];
}

/// Lays out (and draws, unless `ui.dry`) the screen down `col`.
pub fn draw(ui_in: *Ui, state: *State, bindings: *Bindings, col: *Column) Result {
    var result: Result = .none;
    // while waiting for an input, the widgets don't react: the key or click is the input
    var muted = ui_in.input.*;
    var ui_muted = ui_in.*;
    const capturing = !ui_in.dry and state.capturing != null;
    if (capturing) {
        muted.pressed = false;
        muted.released = false;
        muted.enter = false;
        muted.escape = false;
        muted.undo = false;
        muted.wheel = 0;
        muted.text_len = 0;
        muted.backspaces = 0;
        ui_muted.input = &muted;
    }
    const ui = &ui_muted;
    if (!ui_in.dry) result = keys(ui_in.input, state, bindings, ui.time);

    ui.textCentered(col.take(ui.px(52)), 32, theme.text, "Controls");
    col.skip(ui.px(10));

    const before = state.query_len;
    _ = ui.textField(
        search_id,
        col.take(ui.px(button_height)),
        &state.query_buf,
        &state.query_len,
        "Search actions or keys",
    );
    if (state.query_len != before) state.scroll = 0;
    col.skip(ui.px(12));

    var line_buf: [Action.count * 2]Line = undefined;
    const shown_lines = lines(&line_buf, bindings, state.query());
    if (list(ui, state, bindings, col, shown_lines)) result = .changed;

    col.skip(ui.px(8));
    if (prompt(ui, state, bindings, col)) result = .changed;
    col.skip(ui.px(8));
    ui.separator(col.take(ui.px(16)));
    col.skip(ui.px(4));

    // Undo, Reset all and Back along the bottom
    {
        const row = col.take(ui.px(button_height));
        const gap = ui.px(10);
        const w = (row.w - 2 * gap) / 3;
        const undo: Rect = .{ .x = row.x, .y = row.y, .w = w, .h = row.h };
        if (state.history_len > 0) {
            var buf: [24]u8 = undefined;
            const label = std.fmt.bufPrint(&buf, "Undo ({d})", .{state.history_len}) catch "Undo";
            if (ui.button(id("controls_undo"), undo, label, .normal)) {
                if (undoLast(state, bindings, ui.time)) result = .changed;
            }
        }
        const reset_all = undo.offset(w + gap, 0);
        if (ui.button(id("controls_reset_all"), reset_all, "Reset all", .normal)) {
            if (!std.meta.eql(bindings.*, Bindings.defaults)) {
                state.remember(bindings);
                bindings.* = .defaults;
                state.conflict = null;
                state.note = "All controls are back to their defaults.";
                result = .changed;
            }
        }
        if (ui.button(id("controls_back"), reset_all.offset(w + gap, 0), "Back", .primary)) {
            result = .back;
        }
    }
    if (result == .back) leave(state, ui_in.memory);
    return result;
}

/// The keyboard: the input being waited for, Swap or Cancel, Ctrl+Z, and Esc, which
/// cancels what's pending, then clears the search, then leaves.
fn keys(input: *const widgets.Input, state: *State, bindings: *Bindings, now: f64) Result {
    if (state.capturing) |action| {
        if (input.escape) {
            state.capturing = null;
            state.note = null;
            return .none;
        }
        const new: controls.Input = if (input.key) |sc|
            .{ .key = @fromBackingInt(@intCast(sc)) }
        else if (input.button) |b|
            .{ .mouse = @fromBackingInt(@intCast(b)) }
        else
            return .none;
        if (new == .key and new.key.reserved()) {
            state.note = "Esc and 1 - 9 are reserved; press another key.";
            return .none;
        }
        state.capturing = null;
        state.note = null;
        const other = bindings.actionFor(new);
        if (other == null or other == action) {
            if (bindings.get(action).eql(new)) return .none;
            state.remember(bindings);
            bindings.set(action, new);
            state.flashRows(action, null, now);
            return .changed;
        }
        state.conflict = .{ .action = action, .input = new, .other = other.? };
        return .none;
    }
    if (state.conflict != null) {
        if (input.enter) return if (confirmSwap(state, bindings, now)) .changed else .none;
        if (input.escape) {
            state.conflict = null;
            return .none;
        }
    }
    if (input.undo and undoLast(state, bindings, now)) return .changed;
    if (input.escape) {
        if (state.query_len > 0) {
            state.query_len = 0;
            state.scroll = 0;
            return .none;
        }
        return .back;
    }
    return .none;
}

fn confirmSwap(state: *State, bindings: *Bindings, now: f64) bool {
    const conflict = state.conflict orelse return false;
    state.conflict = null;
    state.remember(bindings);
    const other = bindings.swap(conflict.action, conflict.input);
    state.flashRows(conflict.action, other, now);
    return true;
}

/// Puts back the bindings from before the last change; false when there's none.
fn undoLast(state: *State, bindings: *Bindings, now: f64) bool {
    if (state.history_len == 0) return false;
    state.history_len -= 1;
    const old = state.history[state.history_len];
    // the rows that change back glow (the first two)
    var changed: [2]?Action = .{ null, null };
    var n: usize = 0;
    for (0..Action.count) |i| {
        if (old.inputs[i].eql(bindings.inputs[i])) continue;
        if (n < 2) changed[n] = @fromBackingInt(@intCast(i));
        n += 1;
    }
    bindings.* = old;
    state.conflict = null;
    state.capturing = null;
    state.note = null;
    state.flashRows(changed[0], changed[1], now);
    return true;
}

/// Forgets what only lasts while the screen is open.
fn leave(state: *State, memory: *widgets.Memory) void {
    state.* = .{};
    if (memory.focus == search_id) memory.focus = 0;
}

/// Opens the screen fresh, its search field taking keys.
pub fn open(state: *State, memory: *widgets.Memory) void {
    state.* = .{};
    memory.focus = search_id;
}

/// The list of matching actions; true when a row's Reset changed the bindings.
fn list(ui: *Ui, state: *State, bindings: *Bindings, col: *Column, shown_lines: []const Line) bool {
    const line_h = ui.px(row_height);
    const area = col.take(visible_lines * line_h);
    if (shown_lines.len == 0) {
        ui.label(
            .{ .x = area.x, .y = area.y, .w = area.w, .h = line_h },
            theme.text_dim,
            "No matching controls.",
        );
        return false;
    }
    const max_scroll = shown_lines.len -| visible_lines;
    if (ui.hovered(area) and ui.input.wheel != 0) {
        state.scroll = if (ui.input.wheel > 0) state.scroll -| 1 else state.scroll + 1;
    }
    state.scroll = @min(state.scroll, max_scroll);

    const scrollbar_w = if (max_scroll > 0) ui.px(14) else 0;
    var changed = false;
    const shown = @min(shown_lines.len - state.scroll, visible_lines);
    for (shown_lines[state.scroll..][0..shown], 0..) |line, i| {
        const r: Rect = .{
            .x = area.x,
            .y = area.y + @as(f32, @floatFromInt(i)) * line_h,
            .w = area.w - scrollbar_w,
            .h = line_h,
        };
        switch (line) {
            .heading => |category| {
                var upper: [16]u8 = undefined;
                const name = std.ascii.upperString(&upper, category.name());
                ui.text(r.x, r.y + r.h * 0.6, theme.heading_size, theme.text_dim, name);
            },
            .row => |action| if (actionRow(ui, state, bindings, action, r)) {
                changed = true;
            },
        }
    }
    if (max_scroll > 0) scrollbar(ui, area, state.scroll, max_scroll, shown, shown_lines.len);
    return changed;
}

/// One action: a dot when it's not the default, its name, its input (click to rebind)
/// and Reset. True when Reset changed the bindings.
fn actionRow(ui: *Ui, state: *State, bindings: *Bindings, action: Action, r: Rect) bool {
    const info = action.info();
    const index = @backingInt(action);
    const inner = r.inset(ui.px(2));
    if (state.flashing(action, ui.time)) |f| {
        ui.batch.rect(inner, .{ .top = fade(theme.accent, 0.35 * f), .radius = ui.px(6) });
    } else if (ui.hovered(inner)) {
        ui.batch.rect(inner, .{ .top = rgba(255, 255, 255, 10), .radius = ui.px(6) });
    }

    const changed_from_default = action.rebindable() and !bindings.isDefault(action);
    if (changed_from_default) {
        const d = ui.px(6);
        ui.batch.rect(.{
            .x = r.x + ui.px(4),
            .y = @round(r.y + (r.h - d) / 2),
            .w = d,
            .h = d,
        }, .{ .top = theme.accent, .radius = d / 2 });
    }
    ui.label(.{ .x = r.x + ui.px(18), .y = r.y, .w = r.w, .h = r.h }, theme.text, info.name);

    const reset_w = ui.px(64);
    const key_w = ui.px(160);
    const gap = ui.px(8);
    const key: Rect = .{
        .x = r.x + r.w - reset_w - gap - key_w,
        .y = r.y + ui.px(3),
        .w = key_w,
        .h = r.h - ui.px(6),
    };
    if (info.fixed) |fixed| {
        ui.batch.rect(key, .{
            .top = rgba(255, 255, 255, 6),
            .border = theme.border,
            .border_width = @max(1, ui.px(1)),
            .radius = ui.px(theme.control_radius),
        });
        ui.textCentered(key, theme.body_size, theme.text_dim, fixed);
        return false;
    }

    var buf: [16]u8 = undefined;
    const waiting = state.capturing == action;
    const label = if (waiting) "Press a key..." else bindings.get(action).name(&buf);
    if (ui.button(idIndex("controls_bind", index), key, label, if (waiting) .primary else .normal)) {
        state.capturing = action;
        state.conflict = null;
        state.note = null;
        ui.memory.focus = 0;
    }
    if (changed_from_default and ui.button(
        idIndex("controls_reset", index),
        .{ .x = r.x + r.w - reset_w, .y = key.y, .w = reset_w, .h = key.h },
        "Reset",
        .row,
    )) {
        state.capturing = null;
        const default = info.default;
        const other = bindings.actionFor(default);
        if (other != null and other != action) {
            state.conflict = .{ .action = action, .input = default, .other = other.? };
            return false;
        }
        state.remember(bindings);
        bindings.set(action, default);
        state.flashRows(action, null, ui.time);
        return true;
    }
    return false;
}

/// The line under the list: the swap question, what's being waited for, or a note.
/// True when Swap changed the bindings.
fn prompt(ui: *Ui, state: *State, bindings: *Bindings, col: *Column) bool {
    const r = col.take(ui.px(button_height));
    if (state.conflict) |conflict| {
        const button_w = ui.px(84);
        const gap = ui.px(8);
        const cancel: Rect = .{ .x = r.x + r.w - button_w, .y = r.y, .w = button_w, .h = r.h };
        const swap = cancel.offset(-button_w - gap, 0);
        var input_buf: [16]u8 = undefined;
        var old_buf: [16]u8 = undefined;
        const input_name = conflict.input.name(&input_buf);
        const other = conflict.other.info().name;
        var long_buf: [160]u8 = undefined;
        var short_buf: [96]u8 = undefined;
        fitLabel(
            ui,
            .{ .x = r.x, .y = r.y, .w = swap.x - gap - r.x, .h = r.h },
            theme.text,
            std.fmt.bufPrint(&long_buf, "{s} is used by {s}. Swap? ({s} gets {s})", .{
                input_name,
                other,
                other,
                bindings.get(conflict.action).name(&old_buf),
            }) catch "",
            std.fmt.bufPrint(&short_buf, "{s} is used by {s}. Swap?", .{ input_name, other }) catch "",
            "In use. Swap?",
        );
        if (ui.button(id("controls_cancel"), cancel, "Cancel", .normal)) state.conflict = null;
        if (ui.button(id("controls_swap"), swap, "Swap", .primary)) {
            return confirmSwap(state, bindings, ui.time);
        }
        return false;
    }
    if (state.note) |note| {
        ui.label(r, theme.text_dim, note);
    } else if (state.capturing) |action| {
        var buf: [96]u8 = undefined;
        fitLabel(
            ui,
            r,
            theme.text,
            std.fmt.bufPrint(&buf, "Press a key or button for {s} (Esc cancels)", .{
                action.info().name,
            }) catch "",
            "Press a key or mouse button (Esc cancels)",
            "Press a key (Esc cancels)",
        );
    } else {
        ui.label(r, theme.text_dim, "Click an input to change it.");
    }
    return false;
}

/// The first of `texts` that fits in `r`'s width (the last if none does), as a label.
fn fitLabel(ui: *Ui, r: Rect, color: u32, long: []const u8, medium: []const u8, short: []const u8) void {
    const size = ui.px(theme.body_size);
    for ([_][]const u8{ long, medium }) |text| {
        if (text.len > 0 and ui.font.measure(text, size) <= r.w) return ui.label(r, color, text);
    }
    ui.label(r, color, short);
}

/// A thin scrollbar down the right of `area`.
pub fn scrollbar(ui: *Ui, area: Rect, scroll: usize, max_scroll: usize, shown: usize, total: usize) void {
    const track: Rect = .{
        .x = area.x + area.w - ui.px(4),
        .y = area.y,
        .w = ui.px(4),
        .h = area.h,
    };
    ui.batch.rect(track, .{ .top = rgba(255, 255, 255, 12), .radius = track.w / 2 });
    const n: f32 = @floatFromInt(shown);
    const thumb_h = @max(track.w * 3, track.h * n / @as(f32, @floatFromInt(total)));
    const along = @as(f32, @floatFromInt(scroll)) / @as(f32, @floatFromInt(max_scroll));
    ui.batch.rect(.{
        .x = track.x,
        .y = track.y + (track.h - thumb_h) * along,
        .w = track.w,
        .h = thumb_h,
    }, .{ .top = rgba(255, 255, 255, 70), .radius = track.w / 2 });
}

const testing = std.testing;

const Harness = struct {
    font_buf: [@import("font_format.zig").atlas_offset + 4]u8 = undefined,
    font: @import("Font.zig") = undefined,
    input: widgets.Input = .{},
    memory: widgets.Memory = .{},
    batch: @import("../gfx/ui_batch.zig").Batch = .empty,
    state: State = .{},
    bindings: Bindings = .defaults,

    fn init(self: *Harness) !void {
        self.font = try @import("Font.zig").parse(@import("Font.zig").testBytes(&self.font_buf, 5, 0));
    }

    fn frame(self: *Harness) Result {
        var ui: Ui = .{
            .batch = &self.batch,
            .font = &self.font,
            .input = &self.input,
            .memory = &self.memory,
            .scale = 1,
            .time = 0,
        };
        var col: Column = .{ .x = 0, .y = 0, .w = content_width };
        const result = draw(&ui, &self.state, &self.bindings, &col);
        ui.finish();
        self.input.nextFrame();
        return result;
    }
};

test "a free key rebinds at once and Undo puts it back" {
    var h: Harness = .{};
    try h.init();
    h.state.capturing = .jump;
    h.input.key = @backingInt(controls.Key.z);
    try testing.expectEqual(Result.changed, h.frame());
    try testing.expect(h.bindings.get(.jump).eql(.{ .key = .z }));
    try testing.expectEqual(@as(?Action, null), h.state.capturing);

    h.input.undo = true;
    try testing.expectEqual(Result.changed, h.frame());
    try testing.expect(h.bindings.get(.jump).eql(.{ .key = .space }));
    try testing.expectEqual(@as(usize, 0), h.state.history_len);
}

test "a key in use asks first; Enter swaps, and Undo swaps back" {
    var h: Harness = .{};
    try h.init();
    h.state.capturing = .jump;
    h.input.key = @backingInt(controls.Key.q);
    try testing.expectEqual(Result.none, h.frame());
    try testing.expect(h.bindings.get(.jump).eql(.{ .key = .space }));
    try testing.expectEqual(Action.throw_item, h.state.conflict.?.other);

    // Esc cancels with nothing changed
    h.input.escape = true;
    try testing.expectEqual(Result.none, h.frame());
    try testing.expectEqual(@as(?State.Conflict, null), h.state.conflict);
    try testing.expectEqualDeep(Bindings.defaults, h.bindings);

    h.state.capturing = .jump;
    h.input.key = @backingInt(controls.Key.q);
    _ = h.frame();
    h.input.enter = true;
    try testing.expectEqual(Result.changed, h.frame());
    try testing.expect(h.bindings.get(.jump).eql(.{ .key = .q }));
    try testing.expect(h.bindings.get(.throw_item).eql(.{ .key = .space }));

    h.input.undo = true;
    try testing.expectEqual(Result.changed, h.frame());
    try testing.expectEqualDeep(Bindings.defaults, h.bindings);
}

test "reserved keys are refused and Esc cancels the wait" {
    var h: Harness = .{};
    try h.init();
    h.state.capturing = .jump;
    h.input.key = @backingInt(controls.Key.@"3");
    try testing.expectEqual(Result.none, h.frame());
    try testing.expectEqual(Action.jump, h.state.capturing.?);
    h.input.escape = true;
    try testing.expectEqual(Result.none, h.frame());
    try testing.expectEqual(@as(?Action, null), h.state.capturing);
    try testing.expectEqualDeep(Bindings.defaults, h.bindings);
}

test "Esc clears the search before it leaves" {
    var h: Harness = .{};
    try h.init();
    open(&h.state, &h.memory);
    h.input.addText("jump");
    _ = h.frame();
    try testing.expectEqualStrings("jump", h.state.query());
    h.input.escape = true;
    try testing.expectEqual(Result.none, h.frame());
    try testing.expectEqual(@as(usize, 0), h.state.query_len);
    h.input.escape = true;
    try testing.expectEqual(Result.back, h.frame());
    try testing.expectEqual(@as(u32, 0), h.memory.focus);
}

test "the search keeps only matching rows and their headings" {
    var buf: [Action.count * 2]Line = undefined;
    const b: Bindings = .defaults;
    const all = lines(&buf, &b, "");
    try testing.expectEqual(Action.count + 4, all.len);
    const found = lines(&buf, &b, "space");
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqual(controls.Category.movement, found[0].heading);
    try testing.expectEqual(Action.jump, found[1].row);
    try testing.expectEqual(@as(usize, 0), lines(&buf, &b, "zzz").len);
}
