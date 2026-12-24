//! A small immediate-mode widget kit for the menus, drawn with ui_batch.zig: labels,
//! buttons, checkboxes, radio buttons, sliders, number and text fields, and panels. Each frame the
//! caller fills an `Input` from SDL's events, makes a `Ui` and calls the widgets, which
//! draw themselves and say whether they were used. Sizes are in UI units, `Ui.scale`
//! pixels each, so the menus grow with the window.

const std = @import("std");
const ui_batch = @import("../gfx/ui_batch.zig");
const Batch = ui_batch.Batch;
pub const Rect = ui_batch.Rect;
const Style = ui_batch.Style;
pub const rgba = ui_batch.rgba;
const Font = @import("Font.zig");

/// One frame's mouse and keyboard, in window pixels.
pub const Input = struct {
    mouse: [2]f32 = .{ -1, -1 },
    /// the left button: held, went down this frame, came up this frame
    down: bool = false,
    pressed: bool = false,
    released: bool = false,
    /// wheel notches this frame, positive away from the user
    wheel: f32 = 0,
    /// text typed this frame, as UTF-8
    text_buf: [64]u8 = undefined,
    text_len: u8 = 0,
    backspaces: u8 = 0,
    enter: bool = false,
    escape: bool = false,
    /// Ctrl+Z
    undo: bool = false,
    /// the first key that went down this frame (an SDL scancode), for rebinding
    key: ?u16 = null,
    /// the first mouse button that went down this frame (SDL's number), for rebinding
    button: ?u8 = null,

    pub fn press(self: *Input) void {
        self.down = true;
        self.pressed = true;
    }

    pub fn release(self: *Input) void {
        self.down = false;
        self.released = true;
    }

    /// Adds typed text; what doesn't fit in this frame is dropped.
    pub fn addText(self: *Input, text: []const u8) void {
        const n = @min(text.len, self.text_buf.len - self.text_len);
        @memcpy(self.text_buf[self.text_len..][0..n], text[0..n]);
        self.text_len += @intCast(n);
    }

    pub fn typed(self: *const Input) []const u8 {
        return self.text_buf[0..self.text_len];
    }

    /// Forgets what only lasts a frame, keeping the mouse and the button held.
    pub fn nextFrame(self: *Input) void {
        self.* = .{ .mouse = self.mouse, .down = self.down };
    }
};

/// What the widgets remember between frames.
pub const Memory = struct {
    /// the widget the left button went down on, 0 for none
    active: u32 = 0,
    /// the number field taking keys, 0 for none
    focus: u32 = 0,
    /// the focused field's digits
    edit_buf: [20]u8 = undefined,
    edit_len: u8 = 0,

    fn editText(self: *const Memory) []const u8 {
        return self.edit_buf[0..self.edit_len];
    }

    fn editValue(self: *const Memory) u64 {
        return std.fmt.parseInt(u64, self.editText(), 10) catch 0;
    }

    fn setEdit(self: *Memory, value: u64) void {
        const text = std.fmt.bufPrint(&self.edit_buf, "{d}", .{value}) catch unreachable;
        self.edit_len = @intCast(text.len);
    }
};

/// A widget's identity across frames, from its name (and an index, for lists).
pub fn id(comptime name: []const u8) u32 {
    return comptime nonzero(std.hash.Fnv1a_32.hash(name));
}

pub fn idIndex(comptime name: []const u8, i: usize) u32 {
    var h: std.hash.Fnv1a_32 = .init();
    h.update(name);
    h.update(std.mem.asBytes(&@as(u64, i)));
    return nonzero(h.final());
}

/// `v` on the nearest step from `min`, within `min`..`max`.
fn snap(v: f32, min: f32, max: f32, step: f32) f32 {
    const steps = @round((std.math.clamp(v, min, max) - min) / step);
    return @min(min + steps * step, max);
}

fn nonzero(h: u32) u32 {
    return if (h == 0) 1 else h;
}

/// The menus' colors (sRGB) and sizes (UI units).
pub const theme = struct {
    pub const text = rgba(232, 236, 244, 255);
    pub const text_dim = rgba(150, 160, 180, 255);
    pub const warning = rgba(255, 186, 92, 255);
    pub const accent = rgba(92, 152, 255, 255);

    pub const panel_top = rgba(36, 41, 54, 238);
    pub const panel_bottom = rgba(24, 27, 36, 238);
    pub const panel_border = rgba(255, 255, 255, 30);
    pub const panel_radius = 16;
    pub const shadow = rgba(0, 0, 0, 150);

    pub const control_radius = 8;
    pub const border = rgba(255, 255, 255, 26);
    pub const line = rgba(255, 255, 255, 22);

    pub const body_size = 16;
    pub const heading_size = 13;
};

pub const ButtonKind = enum {
    normal,
    /// the screen's main action, in the accent color
    primary,
    /// a row of a list: flat until hovered
    row,
};

/// Where something sits across the width it's given.
pub const Align = enum {
    left,
    center,
    right,

    /// The left edge of something `w` wide in `r`.
    fn x(self: Align, r: Rect, w: f32) f32 {
        return switch (self) {
            .left => r.x,
            .center => r.x + (r.w - w) / 2,
            .right => r.x + r.w - w,
        };
    }
};

pub const Ui = struct {
    batch: *Batch,
    font: *const Font,
    input: *const Input,
    memory: *Memory,
    /// pixels per UI unit
    scale: f32,
    /// seconds, for the caret's blink
    time: f64,
    /// laying out only: nothing reacts, and `batch` should be `Batch.empty`
    dry: bool = false,

    /// `units` UI units in pixels.
    pub fn px(self: *const Ui, units: f32) f32 {
        return units * self.scale;
    }

    pub fn hovered(self: *const Ui, r: Rect) bool {
        return !self.dry and r.contains(self.input.mouse);
    }

    /// Call after the frame's widgets: lets go of the widget pressed once the button is up.
    pub fn finish(self: *Ui) void {
        if (!self.dry and !self.input.down) self.memory.active = 0;
    }

    /// Whether `r` was clicked: the button went down and came up again over it.
    fn clicked(self: *Ui, widget: u32, r: Rect) bool {
        if (self.dry) return false;
        const over = r.contains(self.input.mouse);
        if (self.input.pressed and over) self.memory.active = widget;
        return self.input.released and over and self.memory.active == widget;
    }

    fn pressing(self: *const Ui, widget: u32, r: Rect) bool {
        return self.hovered(r) and self.input.down and self.memory.active == widget;
    }

    /// `text` with its pen at `x`, centered by its capitals on `cy`.
    pub fn text(self: *Ui, x: f32, cy: f32, size_units: f32, color: u32, str: []const u8) void {
        const size = self.px(size_units);
        self.batch.text(self.font, x, cy + self.font.capHeight(size) / 2, size, color, str);
    }

    /// How wide `str` is in the widgets' text size, in pixels.
    pub fn textWidth(self: *const Ui, str: []const u8) f32 {
        return self.font.measure(str, self.px(theme.body_size));
    }

    /// `str` across `r` by `alignment`, centered up and down.
    pub fn textAligned(
        self: *Ui,
        r: Rect,
        alignment: Align,
        size_units: f32,
        color: u32,
        str: []const u8,
    ) void {
        const w = if (alignment == .left) 0 else self.font.measure(str, self.px(size_units));
        self.text(alignment.x(r, w), r.y + r.h / 2, size_units, color, str);
    }

    /// `str` in the middle of `r`.
    pub fn textCentered(self: *Ui, r: Rect, size_units: f32, color: u32, str: []const u8) void {
        self.textAligned(r, .center, size_units, color, str);
    }

    /// `str` against the left of `r`, centered up and down.
    pub fn label(self: *Ui, r: Rect, color: u32, str: []const u8) void {
        self.textAligned(r, .left, theme.body_size, color, str);
    }

    /// The window-like box everything sits on, with its shadow.
    pub fn panel(self: *Ui, r: Rect) void {
        const radius = self.px(theme.panel_radius);
        self.batch.shadow(r.offset(0, self.px(8)), radius, self.px(28), theme.shadow);
        self.batch.rect(r, .{
            .top = theme.panel_top,
            .bottom = theme.panel_bottom,
            .border = theme.panel_border,
            .border_width = @max(1, self.px(1)),
            .radius = radius,
        });
    }

    /// A box with `title` and, dimmer and smaller under it, `detail`, its top-left just
    /// right of and above `anchor`; flipped left of it or moved up to stay inside a
    /// `width` × `height` window. Returns where it went.
    pub fn tooltip(
        self: *Ui,
        anchor: [2]f32,
        width: f32,
        height: f32,
        title: []const u8,
        detail: ?[]const u8,
    ) Rect {
        const pad = self.px(10);
        const title_h = self.px(22);
        const detail_h = self.px(18);
        var w = self.font.measure(title, self.px(theme.body_size));
        if (detail) |d| w = @max(w, self.font.measure(d, self.px(theme.heading_size)));
        w = @round(w + 2 * pad);
        const h = @round(2 * self.px(4) + title_h + if (detail != null) detail_h else 0);
        const gap = self.px(14);
        var x = @round(anchor[0] + gap);
        if (x + w > width) x = @round(anchor[0] - gap - w);
        const y = @round(std.math.clamp(anchor[1] - self.px(12), 0, @max(0, height - h)));
        const r: Rect = .{ .x = @max(0, x), .y = y, .w = w, .h = h };

        self.batch.shadow(r.offset(0, self.px(3)), self.px(6), self.px(10), theme.shadow);
        self.batch.rect(r, .{
            .top = theme.panel_top,
            .bottom = theme.panel_bottom,
            .border = rgba(255, 255, 255, 50),
            .border_width = @max(1, self.px(1)),
            .radius = self.px(6),
        });
        const top = r.y + self.px(4);
        self.text(r.x + pad, top + title_h / 2, theme.body_size, theme.text, title);
        if (detail) |d| {
            self.text(r.x + pad, top + title_h + detail_h / 2, theme.heading_size, theme.text_dim, d);
        }
        return r;
    }

    /// A thin line across the middle of `r`.
    pub fn separator(self: *Ui, r: Rect) void {
        const h = @max(1, @round(self.px(1)));
        const line: Rect = .{
            .x = r.x,
            .y = @round(r.y + (r.h - h) / 2),
            .w = r.w,
            .h = h,
        };
        self.batch.rect(line, .{ .top = theme.line });
    }

    pub fn button(self: *Ui, widget: u32, r: Rect, str: []const u8, kind: ButtonKind) bool {
        const result = self.clicked(widget, r);
        const hover = self.hovered(r);
        const down = self.pressing(widget, r);
        const colors: [2]u32 = switch (kind) {
            .normal => if (down)
                .{ rgba(40, 45, 58, 255), rgba(46, 51, 66, 255) }
            else if (hover)
                .{ rgba(76, 84, 106, 255), rgba(62, 69, 88, 255) }
            else
                .{ rgba(60, 66, 84, 255), rgba(49, 54, 69, 255) },
            .primary => if (down)
                .{ rgba(50, 98, 196, 255), rgba(56, 108, 210, 255) }
            else if (hover)
                .{ rgba(112, 168, 255, 255), rgba(78, 136, 240, 255) }
            else
                .{ rgba(92, 152, 255, 255), rgba(62, 118, 226, 255) },
            .row => if (down)
                .{ rgba(255, 255, 255, 14), rgba(255, 255, 255, 14) }
            else if (hover)
                .{ rgba(255, 255, 255, 26), rgba(255, 255, 255, 20) }
            else
                .{ rgba(255, 255, 255, 8), rgba(255, 255, 255, 6) },
        };
        self.batch.rect(r, .{
            .top = colors[0],
            .bottom = colors[1],
            .border = if (kind == .row) 0 else theme.border,
            .border_width = if (kind == .row) 0 else @max(1, self.px(1)),
            .radius = self.px(theme.control_radius),
        });
        if (kind == .row) {
            self.text(r.x + self.px(12), r.y + r.h / 2, theme.body_size, theme.text, str);
        } else {
            self.textCentered(r, theme.body_size, theme.text, str);
        }
        return result;
    }

    /// A box ticked when `checked`, then `str`; true when clicked (to flip it).
    pub fn checkbox(self: *Ui, widget: u32, r: Rect, checked: bool, str: []const u8) bool {
        return self.toggle(widget, r, checked, str, false);
    }

    /// A round button filled when `selected`, then `str`; true when clicked.
    pub fn radio(self: *Ui, widget: u32, r: Rect, selected: bool, str: []const u8) bool {
        return self.toggle(widget, r, selected, str, true);
    }

    /// How wide a checkbox or radio button with `str` is, in pixels.
    pub fn toggleWidth(self: *const Ui, str: []const u8) f32 {
        return self.px(20) + self.px(10) + self.textWidth(str);
    }

    fn toggle(self: *Ui, widget: u32, r: Rect, on: bool, str: []const u8, round: bool) bool {
        const size = self.px(20);
        const w = self.toggleWidth(str);
        const area: Rect = .{ .x = r.x, .y = r.y, .w = @min(r.w, w), .h = r.h };
        const result = self.clicked(widget, area);
        const hover = self.hovered(area);
        const box: Rect = .{
            .x = r.x,
            .y = @round(r.y + (r.h - size) / 2),
            .w = size,
            .h = size,
        };
        const radius = if (round) size / 2 else self.px(5);
        self.batch.rect(box, .{
            .top = if (on)
                theme.accent
            else if (hover)
                rgba(64, 71, 90, 255)
            else
                rgba(30, 34, 44, 255),
            .border = rgba(255, 255, 255, if (on) 50 else if (hover) 70 else 45),
            .border_width = @max(1, self.px(1.5)),
            .radius = radius,
        });
        if (on) {
            const dot = box.inset(size * 0.3);
            self.batch.rect(dot, .{
                .top = rgba(255, 255, 255, 255),
                .radius = if (round) dot.w / 2 else self.px(2),
            });
        }
        self.text(box.x + size + self.px(10), r.y + r.h / 2, theme.body_size, theme.text, str);
        return result;
    }

    /// A field for a whole number: click to type into it, Enter or Esc or a click
    /// elsewhere to finish. True on a frame that changed `value`.
    pub fn numberField(self: *Ui, widget: u32, r: Rect, value: *u64) bool {
        const m = self.memory;
        var changed = false;
        if (!self.dry) {
            const over = r.contains(self.input.mouse);
            if (self.input.pressed) {
                if (over and m.focus != widget) {
                    m.focus = widget;
                    m.setEdit(value.*);
                } else if (!over and m.focus == widget) {
                    m.focus = 0;
                }
            }
            if (m.focus == widget) {
                // follow changes made elsewhere (the Random button)
                if (m.editValue() != value.*) m.setEdit(value.*);
                for (0..self.input.backspaces) |_| m.edit_len -|= 1;
                for (self.input.typed()) |char| {
                    if (char < '0' or char > '9' or m.edit_len == m.edit_buf.len) continue;
                    m.edit_buf[m.edit_len] = char;
                    m.edit_len += 1;
                    // a digit that would overflow is refused
                    _ = std.fmt.parseInt(u64, m.editText(), 10) catch {
                        m.edit_len -= 1;
                    };
                }
                const v = m.editValue();
                if (v != value.*) {
                    value.* = v;
                    changed = true;
                }
                if (self.input.enter or self.input.escape) m.focus = 0;
            }
        }

        const focused = !self.dry and m.focus == widget;
        const hover = self.hovered(r);
        self.batch.rect(r, .{
            .top = rgba(16, 18, 24, 255),
            .bottom = rgba(22, 25, 32, 255),
            .border = if (focused) theme.accent else if (hover) rgba(255, 255, 255, 60) else theme.border,
            .border_width = @max(1, self.px(if (focused) 1.5 else 1)),
            .radius = self.px(theme.control_radius),
        });
        var buf: [20]u8 = undefined;
        const shown = if (focused) m.editText() else std.fmt.bufPrint(&buf, "{d}", .{value.*}) catch "?";
        const x = r.x + self.px(12);
        self.text(x, r.y + r.h / 2, theme.body_size, theme.text, shown);
        if (focused and @mod(self.time, 1.0) < 0.6) {
            const size = self.px(theme.body_size);
            const caret_x = x + self.font.measure(shown, size) + self.px(1);
            const caret_h = size * 1.1;
            self.batch.rect(.{
                .x = @round(caret_x),
                .y = @round(r.y + (r.h - caret_h) / 2),
                .w = @max(1, @round(self.px(1.5))),
                .h = caret_h,
            }, .{ .top = theme.accent });
        }
        return changed;
    }

    /// A track filling `track` with a knob at `value`, from `min` to `max` in steps of
    /// `step`. Pressing on the track and dragging moves the knob; the wheel steps it while
    /// the mouse is over `row`, the line it's in with its name. True on a frame that
    /// changed `value`.
    pub fn slider(
        self: *Ui,
        widget: u32,
        track: Rect,
        row: Rect,
        value: *f32,
        min: f32,
        max: f32,
        step: f32,
    ) bool {
        const knob = self.px(16);
        // the knob's center travels between these
        const left = track.x + knob / 2;
        const right = track.x + track.w - knob / 2;
        var changed = false;
        if (!self.dry) {
            var v = value.*;
            if (self.input.pressed and track.contains(self.input.mouse)) {
                self.memory.active = widget;
            }
            if (self.input.down and self.memory.active == widget) {
                const along = (self.input.mouse[0] - left) / @max(right - left, 1);
                const t = std.math.clamp(along, 0, 1);
                v = min + t * (max - min);
            } else if (self.input.wheel != 0 and row.contains(self.input.mouse)) {
                v += std.math.sign(self.input.wheel) * step;
            }
            v = snap(v, min, max, step);
            if (v != value.*) {
                value.* = v;
                changed = true;
            }
        }

        const t = if (max > min) std.math.clamp((value.* - min) / (max - min), 0, 1) else 0;
        const cx = left + t * (right - left);
        const bar_h = self.px(6);
        const bar: Rect = .{
            .x = track.x,
            .y = @round(track.y + (track.h - bar_h) / 2),
            .w = track.w,
            .h = bar_h,
        };
        self.batch.rect(bar, .{ .top = rgba(16, 18, 24, 255), .radius = bar_h / 2 });
        self.batch.rect(.{ .x = bar.x, .y = bar.y, .w = cx - bar.x, .h = bar.h }, .{
            .top = theme.accent,
            .radius = bar_h / 2,
        });
        const held = !self.dry and self.memory.active == widget and self.input.down;
        const hover = self.hovered(track);
        self.batch.rect(.{
            .x = @round(cx - knob / 2),
            .y = @round(track.y + (track.h - knob) / 2),
            .w = knob,
            .h = knob,
        }, .{
            .top = if (held)
                rgba(200, 214, 240, 255)
            else if (hover)
                rgba(255, 255, 255, 255)
            else
                rgba(232, 236, 244, 255),
            .border = rgba(0, 0, 0, 80),
            .border_width = @max(1, self.px(1)),
            .radius = knob / 2,
        });
        return changed;
    }

    /// `slider` for a whole number, in steps of 1.
    pub fn sliderInt(
        self: *Ui,
        widget: u32,
        track: Rect,
        row: Rect,
        value: *i32,
        min: i32,
        max: i32,
    ) bool {
        var v: f32 = @floatFromInt(value.*);
        const lo: f32 = @floatFromInt(min);
        const hi: f32 = @floatFromInt(max);
        if (!self.slider(widget, track, row, &v, lo, hi, 1)) return false;
        value.* = @intFromFloat(v);
        return true;
    }

    /// A one-line field editing `buf[0..len.*]`: click to type into it, Enter or a click
    /// elsewhere to finish; Esc is left to the caller. `placeholder` shows, dim, while
    /// it's empty. True on a frame that changed the text.
    pub fn textField(
        self: *Ui,
        widget: u32,
        r: Rect,
        buf: []u8,
        len: *usize,
        placeholder: []const u8,
    ) bool {
        const m = self.memory;
        var changed = false;
        if (!self.dry) {
            const over = r.contains(self.input.mouse);
            if (self.input.pressed) {
                if (over) m.focus = widget else if (m.focus == widget) m.focus = 0;
            }
            if (m.focus == widget) {
                for (0..self.input.backspaces) |_| {
                    if (len.* == 0) break;
                    // a whole UTF-8 sequence at a time
                    len.* -= 1;
                    while (len.* > 0 and buf[len.*] & 0xc0 == 0x80) len.* -= 1;
                    changed = true;
                }
                for (self.input.typed()) |char| {
                    // control characters (a pasted newline) and what doesn't fit are dropped
                    if (char < ' ' or char == 0x7f or len.* == buf.len) continue;
                    buf[len.*] = char;
                    len.* += 1;
                    changed = true;
                }
                if (self.input.enter) m.focus = 0;
            }
        }

        const focused = !self.dry and m.focus == widget;
        const hover = self.hovered(r);
        self.batch.rect(r, .{
            .top = rgba(16, 18, 24, 255),
            .bottom = rgba(22, 25, 32, 255),
            .border = if (focused) theme.accent else if (hover) rgba(255, 255, 255, 60) else theme.border,
            .border_width = @max(1, self.px(if (focused) 1.5 else 1)),
            .radius = self.px(theme.control_radius),
        });
        const shown = buf[0..len.*];
        const x = r.x + self.px(12);
        if (shown.len == 0) {
            self.text(x, r.y + r.h / 2, theme.body_size, theme.text_dim, placeholder);
        } else {
            self.text(x, r.y + r.h / 2, theme.body_size, theme.text, shown);
        }
        if (focused and @mod(self.time, 1.0) < 0.6) {
            const size = self.px(theme.body_size);
            const caret_x = x + self.font.measure(shown, size) + self.px(1);
            const caret_h = size * 1.1;
            self.batch.rect(.{
                .x = @round(caret_x),
                .y = @round(r.y + (r.h - caret_h) / 2),
                .w = @max(1, @round(self.px(1.5))),
                .h = caret_h,
            }, .{ .top = theme.accent });
        }
        return changed;
    }
};

/// Rectangles one under another down a column.
pub const Column = struct {
    x: f32,
    y: f32,
    w: f32,

    /// The next `h` pixels.
    pub fn take(self: *Column, h: f32) Rect {
        const r: Rect = .{ .x = self.x, .y = self.y, .w = self.w, .h = h };
        self.y += h;
        return r;
    }

    pub fn skip(self: *Column, h: f32) void {
        self.y += h;
    }
};

/// Rows of `n` cells that line up, down a `Column`. Rows that aren't in the table (one
/// thing across all of it) come from the column itself.
pub fn Table(comptime n: usize) type {
    return struct {
        columns: [n]TableColumn,
        /// pixels between two columns
        gap: f32,

        const Self = @This();

        pub const Row = struct {
            all: Rect,
            cells: [n]Rect,
        };

        /// The narrowest the table can be without its cells running into each other.
        pub fn minWidth(self: *const Self) f32 {
            var w = self.gap * @as(f32, @floatFromInt(n - 1));
            for (self.columns) |column| w += column.w;
            return w;
        }

        /// The next row down `col`, `h` pixels tall. Width past `minWidth` goes to the
        /// columns that grow, in equal shares.
        pub fn row(self: *const Self, col: *Column, h: f32) Row {
            var growing: f32 = 0;
            for (self.columns) |column| {
                if (column.grows) growing += 1;
            }
            const all = col.take(h);
            const share = @max(0, all.w - self.minWidth()) / @max(1, growing);
            var result: Row = .{ .all = all, .cells = undefined };
            var x = all.x;
            for (self.columns, &result.cells) |column, *cell| {
                const w = column.w + if (column.grows) share else 0;
                cell.* = .{ .x = x, .y = all.y, .w = w, .h = h };
                x += w + self.gap;
            }
            return result;
        }

        /// `str` in the row's cell `i`, aligned as its column is.
        pub fn text(
            self: *const Self,
            ui: *Ui,
            r: Row,
            i: usize,
            color: u32,
            str: []const u8,
        ) void {
            ui.textAligned(r.cells[i], self.columns[i].alignment, theme.body_size, color, str);
        }
    };
}

pub const TableColumn = struct {
    /// pixels, the least it gets if it `grows`
    w: f32,
    alignment: Align = .left,
    /// takes a share of the width the columns leave over
    grows: bool = false,
};

const testing = std.testing;

const TestUi = struct {
    font_buf: [@import("font_format.zig").atlas_offset + 4]u8 = undefined,
    font: Font = undefined,
    input: Input = .{},
    memory: Memory = .{},
    batch: Batch = .empty,

    fn init(self: *TestUi) !void {
        self.font = try Font.parse(Font.testBytes(&self.font_buf, 5, 0));
    }

    fn ui(self: *TestUi) Ui {
        return .{
            .batch = &self.batch,
            .font = &self.font,
            .input = &self.input,
            .memory = &self.memory,
            .scale = 1,
            .time = 0,
        };
    }

    /// One frame calling `f(ui)`, then the input moves on.
    fn frame(self: *TestUi, f: anytype, args: anytype) @typeInfo(@TypeOf(f)).@"fn".return_type.? {
        var u = self.ui();
        const result = @call(.auto, f, .{&u} ++ args);
        u.finish();
        self.input.nextFrame();
        return result;
    }
};

const test_box: Rect = .{ .x = 10, .y = 10, .w = 100, .h = 30 };
/// a slider's track in the right half of `test_box`, its row
const test_track: Rect = .{ .x = 60, .y = 10, .w = 50, .h = 30 };

test "a table's cells line up, and the growing column takes what's left" {
    const table: Table(3) = .{
        .columns = .{
            .{ .w = 40 },
            .{ .w = 30, .alignment = .right },
            .{ .w = 50, .grows = true },
        },
        .gap = 10,
    };
    try testing.expectEqual(@as(f32, 140), table.minWidth());
    var col: Column = .{ .x = 5, .y = 7, .w = 200 };
    const first = table.row(&col, 20);
    const second = table.row(&col, 30);
    try testing.expectEqual(Rect{ .x = 5, .y = 7, .w = 200, .h = 20 }, first.all);
    try testing.expectEqual(Rect{ .x = 5, .y = 7, .w = 40, .h = 20 }, first.cells[0]);
    try testing.expectEqual(Rect{ .x = 55, .y = 7, .w = 30, .h = 20 }, first.cells[1]);
    try testing.expectEqual(Rect{ .x = 95, .y = 7, .w = 110, .h = 20 }, first.cells[2]);
    for (first.cells, second.cells) |a, b| {
        try testing.expectEqual(a.x, b.x);
        try testing.expectEqual(a.w, b.w);
        try testing.expectEqual(@as(f32, 27), b.y);
    }
}

test "things align left, center and right" {
    try testing.expectEqual(@as(f32, 10), Align.left.x(test_box, 40));
    try testing.expectEqual(@as(f32, 40), Align.center.x(test_box, 40));
    try testing.expectEqual(@as(f32, 70), Align.right.x(test_box, 40));
}

test "a button clicks when pressed and released over it" {
    var t: TestUi = .{};
    try t.init();
    const b = id("b");
    t.input.mouse = .{ 20, 20 };
    try testing.expect(!t.frame(Ui.button, .{ b, test_box, "Go", ButtonKind.normal }));
    t.input.press();
    try testing.expect(!t.frame(Ui.button, .{ b, test_box, "Go", ButtonKind.normal }));
    t.input.release();
    try testing.expect(t.frame(Ui.button, .{ b, test_box, "Go", ButtonKind.normal }));

    // released elsewhere: no click
    t.input.press();
    try testing.expect(!t.frame(Ui.button, .{ b, test_box, "Go", ButtonKind.normal }));
    t.input.mouse = .{ 500, 500 };
    t.input.release();
    try testing.expect(!t.frame(Ui.button, .{ b, test_box, "Go", ButtonKind.normal }));

    // pressed elsewhere and dragged on: no click
    t.input.press();
    try testing.expect(!t.frame(Ui.button, .{ b, test_box, "Go", ButtonKind.normal }));
    t.input.mouse = .{ 20, 20 };
    t.input.release();
    try testing.expect(!t.frame(Ui.button, .{ b, test_box, "Go", ButtonKind.normal }));

    // laying out never clicks
    t.input.press();
    t.input.release();
    var u = t.ui();
    u.dry = true;
    try testing.expect(!u.button(b, test_box, "Go", .normal));
}

test "a slider follows a drag on its track, snapped to its steps and clamped" {
    var t: TestUi = .{};
    try t.init();
    const s = id("scale");
    // track from x 60 to 110; the knob's 16 wide, so its center runs 68..102
    var value: f32 = 1;
    t.input.mouse = .{ 30, 20 };
    // a press on the label isn't a drag
    t.input.press();
    try testing.expect(!t.frame(Ui.slider, .{ s, test_track, test_box, &value, 0.5, 1, 0.05 }));
    t.input.release();
    _ = t.frame(Ui.slider, .{ s, test_track, test_box, &value, 0.5, 1, 0.05 });
    try testing.expectEqual(@as(f32, 1), value);

    // pressed at the track's middle: halfway, 0.75
    t.input.mouse = .{ 85, 20 };
    t.input.press();
    try testing.expect(t.frame(Ui.slider, .{ s, test_track, test_box, &value, 0.5, 1, 0.05 }));
    try testing.expectApproxEqAbs(@as(f32, 0.75), value, 1e-5);
    // dragged past the left end, even off the slider: the minimum
    t.input.mouse = .{ -40, 90 };
    try testing.expect(t.frame(Ui.slider, .{ s, test_track, test_box, &value, 0.5, 1, 0.05 }));
    try testing.expectEqual(@as(f32, 0.5), value);
    // a little right of it snaps to a step
    t.input.mouse = .{ 68 + 34 * 0.22, 20 };
    _ = t.frame(Ui.slider, .{ s, test_track, test_box, &value, 0.5, 1, 0.05 });
    try testing.expectApproxEqAbs(@as(f32, 0.6), value, 1e-5);
    t.input.release();
    _ = t.frame(Ui.slider, .{ s, test_track, test_box, &value, 0.5, 1, 0.05 });

    // the mouse moving after the release changes nothing
    t.input.mouse = .{ 100, 20 };
    try testing.expect(!t.frame(Ui.slider, .{ s, test_track, test_box, &value, 0.5, 1, 0.05 }));
}

test "the wheel steps a slider, and a whole-number slider keeps whole numbers" {
    var t: TestUi = .{};
    try t.init();
    const s = id("distance");
    var value: i32 = 8;
    t.input.mouse = .{ 30, 20 };
    t.input.wheel = 1;
    try testing.expect(t.frame(Ui.sliderInt, .{ s, test_track, test_box, &value, 2, 24 }));
    try testing.expectEqual(9, value);
    t.input.wheel = -3;
    _ = t.frame(Ui.sliderInt, .{ s, test_track, test_box, &value, 2, 24 });
    try testing.expectEqual(8, value);
    // clamped at the ends
    value = 24;
    t.input.wheel = 1;
    try testing.expect(!t.frame(Ui.sliderInt, .{ s, test_track, test_box, &value, 2, 24 }));
    try testing.expectEqual(24, value);
    // not over the slider: nothing
    t.input.mouse = .{ 300, 300 };
    t.input.wheel = -1;
    try testing.expect(!t.frame(Ui.sliderInt, .{ s, test_track, test_box, &value, 2, 24 }));
}

test "a number field takes digits and backspace once clicked" {
    var t: TestUi = .{};
    try t.init();
    const f = id("seed");
    var value: u64 = 42;
    t.input.mouse = .{ 20, 20 };
    // typing before it has focus does nothing
    t.input.addText("7");
    try testing.expect(!t.frame(Ui.numberField, .{ f, test_box, &value }));
    try testing.expectEqual(@as(u64, 42), value);

    t.input.press();
    t.input.release();
    try testing.expect(!t.frame(Ui.numberField, .{ f, test_box, &value }));
    try testing.expectEqual(f, t.memory.focus);

    t.input.addText("1x");
    try testing.expect(t.frame(Ui.numberField, .{ f, test_box, &value }));
    try testing.expectEqual(@as(u64, 421), value);

    t.input.backspaces = 3;
    try testing.expect(t.frame(Ui.numberField, .{ f, test_box, &value }));
    try testing.expectEqual(@as(u64, 0), value);
    try testing.expectEqual(@as(u8, 0), t.memory.edit_len);

    // digits past u64's range are refused
    t.input.addText("18446744073709551615");
    _ = t.frame(Ui.numberField, .{ f, test_box, &value });
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), value);
    t.input.addText("9");
    try testing.expect(!t.frame(Ui.numberField, .{ f, test_box, &value }));
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), value);

    // a change from elsewhere shows up in the text
    value = 5;
    t.input.addText("3");
    _ = t.frame(Ui.numberField, .{ f, test_box, &value });
    try testing.expectEqual(@as(u64, 53), value);

    // Enter finishes; so does a click elsewhere
    t.input.enter = true;
    _ = t.frame(Ui.numberField, .{ f, test_box, &value });
    try testing.expectEqual(@as(u32, 0), t.memory.focus);
    t.input.press();
    t.input.release();
    _ = t.frame(Ui.numberField, .{ f, test_box, &value });
    try testing.expectEqual(f, t.memory.focus);
    t.input.mouse = .{ 500, 500 };
    t.input.press();
    t.input.release();
    _ = t.frame(Ui.numberField, .{ f, test_box, &value });
    try testing.expectEqual(@as(u32, 0), t.memory.focus);
}

test "a text field takes text and backspace once clicked" {
    var t: TestUi = .{};
    try t.init();
    const f = id("search");
    var buf: [8]u8 = undefined;
    var len: usize = 0;
    t.input.mouse = .{ 20, 20 };
    t.input.addText("x");
    try testing.expect(!t.frame(Ui.textField, .{ f, test_box, &buf, &len, "Search" }));
    try testing.expectEqual(@as(usize, 0), len);

    t.input.press();
    t.input.release();
    _ = t.frame(Ui.textField, .{ f, test_box, &buf, &len, "Search" });
    try testing.expectEqual(f, t.memory.focus);

    // control characters and what doesn't fit are dropped
    t.input.addText("Jump\n caf\xc3\xa9!");
    try testing.expect(t.frame(Ui.textField, .{ f, test_box, &buf, &len, "Search" }));
    try testing.expectEqualStrings("Jump caf", buf[0..len]);

    len = 0;
    t.input.addText("\xc3\xa9a");
    _ = t.frame(Ui.textField, .{ f, test_box, &buf, &len, "Search" });
    // backspace takes the whole é
    t.input.backspaces = 2;
    try testing.expect(t.frame(Ui.textField, .{ f, test_box, &buf, &len, "Search" }));
    try testing.expectEqual(@as(usize, 0), len);
    t.input.backspaces = 1;
    try testing.expect(!t.frame(Ui.textField, .{ f, test_box, &buf, &len, "Search" }));

    // Esc keeps focus (the caller decides); Enter finishes
    t.input.escape = true;
    _ = t.frame(Ui.textField, .{ f, test_box, &buf, &len, "Search" });
    try testing.expectEqual(f, t.memory.focus);
    t.input.enter = true;
    _ = t.frame(Ui.textField, .{ f, test_box, &buf, &len, "Search" });
    try testing.expectEqual(@as(u32, 0), t.memory.focus);
}

test "input text is clipped to its buffer and cleared each frame" {
    var input: Input = .{};
    const a: [60]u8 = @splat('a');
    input.addText(&a);
    input.addText("bcdefgh");
    try testing.expectEqual(@as(usize, 64), input.typed().len);
    input.press();
    input.nextFrame();
    try testing.expectEqual(@as(usize, 0), input.typed().len);
    try testing.expect(input.down and !input.pressed);
}

test "ids differ by name and index" {
    try testing.expect(id("a") != id("b"));
    try testing.expect(idIndex("w", 0) != idIndex("w", 1));
    try testing.expect(id("a") != 0);
}

test "a tooltip sits right of its anchor and stays inside the window" {
    var t: TestUi = .{};
    try t.init();
    var u = t.ui();
    const right = u.tooltip(.{ 100, 100 }, 800, 600, "Iron Pickaxe", "Durability 3 / 250");
    try testing.expect(right.x > 100 and right.y < 100 and right.w > 0 and right.h > 0);

    // near the right edge it flips to the left; near the bottom it moves up
    const flipped = u.tooltip(.{ 790, 595 }, 800, 600, "Iron Pickaxe", null);
    try testing.expect(flipped.x + flipped.w < 790);
    try testing.expect(flipped.y + flipped.h <= 600);
    try testing.expect(flipped.x >= 0 and flipped.y >= 0);
}
