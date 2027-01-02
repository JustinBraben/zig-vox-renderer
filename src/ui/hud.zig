//! The in-game HUD, built as sprites in window pixels: the hotbar with item icons,
//! counts and tool wear, hearts, hunger and armor in survival, and a red flash when hurt. Sizes are in HUD units,
//! a whole number of pixels that grows with the window.

const std = @import("std");
const sprites = @import("../gfx.zig").sprites;
const Batch = sprites.Batch;
const rgba = sprites.rgba;
const game = @import("../game.zig");
const Inventory = game.Inventory;
const Stack = game.Stack;
const BlockId = @import("../world.zig").BlockId;
const widgets = @import("widgets.zig");

pub const State = struct {
    inventory: *const Inventory,
    survival: bool,
    health: u8,
    max_health: u8,
    hunger: u8 = 20,
    max_hunger: u8 = 20,
    /// armor points worn, 0..25
    armor: u8 = 0,
    /// 1 right after being hurt, fading to 0
    hurt: f32,
};

pub const slot = 20;
const hotbar_w = Inventory.hotbar * slot + 2;
const hotbar_h = slot + 2;

const no_texture = sprites.no_texture;

/// HUD unit in pixels for a window `height` pixels tall.
pub fn unit(height: f32) f32 {
    return @max(1, @floor(height / 400));
}

pub fn build(batch: *Batch, width: f32, height: f32, state: State) void {
    if (state.hurt > 0) batch.rect(
        0,
        0,
        width,
        height,
        no_texture,
        rgba(200, 0, 0, @intFromFloat(90 * @min(state.hurt, 1))),
    );

    const u = unit(height);
    const x0 = @floor((width - hotbar_w * u) / 2);
    const y0 = height - (hotbar_h + 2) * u;
    batch.rect(x0, y0, hotbar_w * u, hotbar_h * u, no_texture, rgba(0, 0, 0, 120));
    for (state.inventory.slots[0..Inventory.hotbar], 0..) |stack, i| {
        const sx = x0 + (1 + @as(f32, @floatFromInt(i)) * slot) * u;
        const sy = y0 + u;
        slotBox(batch, sx, sy, u, state.survival, stack, false);
    }
    const selected = x0 + @as(f32, @floatFromInt(state.inventory.selected)) * slot * u;
    frame(batch, selected, y0, (slot + 2) * u, (slot + 2) * u, u, rgba(240, 240, 240, 255));

    if (state.survival) {
        hearts(batch, x0, y0 - 9 * u, u, state.health, state.max_health);
        food(batch, x0 + hotbar_w * u, y0 - 9 * u, u, state.hunger, state.max_hunger);
        if (state.armor > 0) shields(batch, x0, y0 - 17 * u, u, state.armor);
    }
}

/// y (pixels from the top) above the hotbar, hearts and armor of a window `height`
/// pixels tall, for messages.
pub fn messagesBottom(height: f32) f32 {
    return height - (hotbar_h + 2 + 18) * unit(height);
}

/// Pixels per UI unit for the HUD's text (see widgets.zig) in a window `height` pixels
/// tall: in step with the HUD unit, so names stay in proportion to the slots.
pub fn textScale(height: f32) f32 {
    return @max(0.75, unit(height) / 2);
}

/// The block looked at, top center: a box with its icon and, through `ui`, its name.
/// The box and icon go in `batch` (drawn under `ui`'s batch).
pub fn targetBanner(
    batch: *Batch,
    ui: *widgets.Ui,
    width: f32,
    height: f32,
    id: BlockId,
) widgets.Rect {
    const u = unit(height);
    const name = game.ItemId.fromBlock(id).displayName();
    const text_w = ui.font.measure(name, ui.px(widgets.theme.body_size));
    const box_h = slot * u;
    const box_w = @round((3 + 14 + 5 + 6) * u + text_w);
    const r: widgets.Rect = .{
        .x = @floor((width - box_w) / 2),
        .y = 4 * u,
        .w = box_w,
        .h = box_h,
    };
    batch.rect(r.x, r.y, r.w, r.h, no_texture, rgba(0, 0, 0, 150));
    frame(batch, r.x, r.y, r.w, r.h, u, rgba(120, 120, 130, 255));
    icon(batch, id, r.x + (3 + 7) * u, r.y + box_h / 2, 7 * u);
    ui.text(
        r.x + (3 + 14 + 5) * u,
        r.y + box_h / 2,
        widgets.theme.body_size,
        widgets.theme.text,
        name,
    );
    return r;
}

/// A line under the target banner, for the third-person camera's modes. Returns its box.
pub fn modeNote(ui: *widgets.Ui, width: f32, height: f32, note: []const u8) widgets.Rect {
    const w = @round(ui.font.measure(note, ui.px(widgets.theme.body_size)) + ui.px(24));
    const r: widgets.Rect = .{
        .x = @floor((width - w) / 2),
        .y = (4 + slot + 4) * unit(height),
        .w = w,
        .h = @round(ui.px(28)),
    };
    ui.batch.rect(r, .{ .top = widgets.rgba(10, 12, 18, 170), .radius = ui.px(6) });
    ui.textCentered(r, widgets.theme.body_size, widgets.theme.text, note);
    return r;
}

/// A short announcement (ui/Banner.zig), under where `modeNote` goes. Returns its box.
pub fn banner(ui: *widgets.Ui, width: f32, height: f32, str: []const u8) widgets.Rect {
    const u = unit(height);
    const w = @round(ui.font.measure(str, ui.px(banner_size)) + ui.px(40));
    const r: widgets.Rect = .{
        .x = @floor((width - w) / 2),
        .y = (4 + slot + 4) * u + @round(ui.px(28)) + 4 * u,
        .w = w,
        .h = @round(ui.px(40)),
    };
    ui.batch.rect(r, .{ .top = widgets.rgba(10, 12, 18, 200), .radius = ui.px(8) });
    ui.textCentered(r, banner_size, widgets.theme.warning, str);
    return r;
}

const banner_size = 20;

/// The kinds of block carried, in the order of the slots, for blueprint mode's palette.
pub fn blockKinds(inventory: *const Inventory, buf: *[Inventory.size]game.ItemId) []game.ItemId {
    var len: usize = 0;
    outer: for (inventory.slots) |stack| {
        if (stack.count == 0 or stack.item.block() == null) continue;
        for (buf[0..len]) |other| if (other == stack.item) continue :outer;
        buf[len] = stack.item;
        len += 1;
    }
    return buf[0..len];
}

/// Where the palette's slot `i` of `n` is: centered rows above the hotbar and hearts.
pub fn paletteSlot(i: usize, n: usize, width: f32, height: f32) widgets.Rect {
    const size = slot * unit(height);
    const per_row: usize = @intFromFloat(@max(1, @floor((width - size) / size)));
    const rows = (n + per_row - 1) / per_row;
    const row = i / per_row;
    const in_row = @min(per_row, n - row * per_row);
    const row_width = @as(f32, @floatFromInt(in_row)) * size;
    const up = @as(f32, @floatFromInt(rows - row)) * size;
    return .{
        .x = @floor((width - row_width) / 2) + @as(f32, @floatFromInt(i % per_row)) * size,
        .y = messagesBottom(height) - 4 * unit(height) - up,
        .w = size,
        .h = size,
    };
}

/// The palette's slot at (x, y), if any.
pub fn paletteAt(n: usize, width: f32, height: f32, x: f32, y: f32) ?usize {
    for (0..n) |i| if (paletteSlot(i, n, width, height).contains(.{ x, y })) return i;
    return null;
}

/// Blueprint mode's palette: every kind of block carried, the `chosen` one framed.
pub fn palette(
    batch: *Batch,
    width: f32,
    height: f32,
    kinds: []const game.ItemId,
    chosen: ?game.ItemId,
    mouse: [2]f32,
) void {
    const u = unit(height);
    for (kinds, 0..) |kind, i| {
        const r = paletteSlot(i, kinds.len, width, height);
        batch.rect(r.x, r.y, r.w, r.h, no_texture, rgba(0, 0, 0, 120));
        slotBox(batch, r.x, r.y, u, false, .of(kind, 1), r.contains(mouse));
        if (kind == chosen) frame(batch, r.x, r.y, r.w, r.h, u, rgba(240, 240, 240, 255));
    }
}

/// How dark the boxes of the controls and of blueprint mode's list are: the world shows through, and the
/// text has a shadow to stay readable over sand and snow.
const plan_box = rgba(0, 0, 0, 165);

/// A line of `helpBox`: the keys, and what they do.
pub const HelpLine = struct {
    keys: []const u8,
    does: []const u8,
    /// it's what a click does now
    lit: bool = false,
};

/// Blueprint mode's column on the right: the controls, and under them what the plan
/// takes. In window pixels.
pub const PlanColumn = struct {
    help: widgets.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    list: widgets.Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    /// how many of the list's kinds fit at once
    rows: usize = 0,

    /// `help_size` is `helpBoxSize`, and `needs` how many kinds the list has. The
    /// column ends above the palette of `palette_kinds`. The help is always whole; the
    /// list has the rest.
    pub fn init(
        width: f32,
        height: f32,
        help_size: [2]f32,
        needs: usize,
        palette_kinds: usize,
    ) PlanColumn {
        const u = unit(height);
        const margin = 4 * u;
        const bottom = (if (palette_kinds == 0)
            messagesBottom(height)
        else
            paletteSlot(0, palette_kinds, width, height).y) - margin;
        const room = @max(0, bottom - margin - help_size[1] - margin - 2 * list_pad * u);
        const rows = @min(needs, @as(usize, @intFromFloat(@floor(room / (slot * u)))));
        const list_h = if (rows == 0)
            0
        else
            @as(f32, @floatFromInt(rows)) * slot * u + 2 * list_pad * u;
        const total = help_size[1] + if (rows == 0) 0 else margin + list_h;
        const y = @max(margin, @floor((margin + bottom - total) / 2));
        const list_w = @max(92 * u, help_size[0]);
        return .{
            .help = .{
                .x = width - margin - help_size[0],
                .y = y,
                .w = help_size[0],
                .h = help_size[1],
            },
            .list = .{
                .x = width - margin - list_w,
                .y = y + help_size[1] + margin,
                .w = list_w,
                .h = list_h,
            },
            .rows = rows,
        };
    }

    const list_pad = 2;

    pub fn contains(self: PlanColumn, point: [2]f32) bool {
        return self.help.contains(point) or self.list.contains(point);
    }

    /// The list's `scroll`, in kinds from the top, after `notches` of the wheel (up is
    /// positive), kept within a list of `needs` kinds.
    pub fn scrolled(self: PlanColumn, scroll: f32, notches: f32, needs: usize) f32 {
        const most: f32 = @floatFromInt(needs - @min(needs, self.rows));
        return std.math.clamp(scroll - notches, 0, most);
    }
};

/// the most lines `settlementPanel` has over what is stored
pub const panel_lines = 12;
/// the most kinds of item it shows, in two columns
const panel_kinds = 24;

/// Settlement mode's panel on the right: `lines` about the settlement, and under them
/// what is `stored` in it.
pub fn settlementPanel(
    batch: *Batch,
    ui: *widgets.Ui,
    width: f32,
    height: f32,
    lines: []const HelpLine,
    stored: []const game.Blueprint.Need,
) void {
    const u = unit(height);
    const margin = 4 * u;
    const row = slot * u;
    const kinds = stored[0..@min(stored.len, panel_kinds)];
    const rows = (kinds.len + 1) / 2;
    const size = helpBoxSize(ui, lines);
    const w = @max(size[0], 100 * u);
    const list_h = if (rows == 0) 0 else @as(f32, @floatFromInt(rows)) * row + 4 * u;
    const x = width - margin - w;
    const y = @max(margin, @floor((messagesBottom(height) - size[1] - list_h) / 2));
    helpBox(batch, ui, .{
        .x = x,
        .y = y,
        .w = w,
        .h = size[1],
    }, lines);
    if (rows == 0) return;
    const top = y + size[1] + margin;
    batch.rect(x, top, w, list_h, no_texture, plan_box);
    for (kinds, 0..) |kind, i| {
        const cx = x + @as(f32, if (i % 2 == 0) 0 else 0.5) * w;
        const cy = top + 2 * u + (@as(f32, @floatFromInt(i / 2)) + 0.5) * row;
        itemIcon(batch, kind.item, cx + 12 * u, cy, 7 * u);
        var buf: [16]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "{d}", .{kind.count}) catch continue;
        shadowText(ui, cx + 24 * u, cy, widgets.theme.text, text);
    }
}

/// The size of the box `helpBox` draws.
pub fn helpBoxSize(ui: *const widgets.Ui, lines: []const HelpLine) [2]f32 {
    const size = ui.px(widgets.theme.body_size);
    var does_w: f32 = 0;
    for (lines) |line| does_w = @max(does_w, ui.font.measure(line.does, size));
    return .{
        @round(ui.px(help_pad) * 2 + helpKeysWidth(ui, lines) + ui.px(help_gap) + does_w),
        @round(ui.px(help_pad) + ui.px(help_row) * @as(f32, @floatFromInt(lines.len))),
    };
}

const help_pad = 10;
const help_gap = 14;
const help_row = 24;

fn helpKeysWidth(ui: *const widgets.Ui, lines: []const HelpLine) f32 {
    var w: f32 = 0;
    for (lines) |line| {
        w = @max(w, ui.font.measure(line.keys, ui.px(widgets.theme.body_size)));
    }
    return w;
}

/// Where the player's controls go, `size` (`helpBoxSize`) big: at the top left, which
/// leaves the most room for the messages at the bottom left.
pub fn controlsRect(height: f32, size: [2]f32) widgets.Rect {
    const margin = 4 * unit(height);
    return .{
        .x = margin,
        .y = margin,
        .w = size[0],
        .h = size[1],
    };
}

/// A list of controls in `r`: the player's (`controlsRect`), or blueprint mode's
/// (`PlanColumn.help`).
pub fn helpBox(
    batch: *Batch,
    ui: *widgets.Ui,
    r: widgets.Rect,
    lines: []const HelpLine,
) void {
    batch.rect(r.x, r.y, r.w, r.h, no_texture, plan_box);
    const keys_x = r.x + ui.px(help_pad);
    const does_x = keys_x + helpKeysWidth(ui, lines) + ui.px(help_gap);
    const row = ui.px(help_row);
    for (lines, 0..) |line, i| {
        const y = r.y + ui.px(help_pad) / 2 + @as(f32, @floatFromInt(i)) * row;
        if (line.lit) batch.rect(r.x, y, r.w, row, no_texture, rgba(92, 152, 255, 130));
        shadowText(ui, keys_x, y + row / 2, widgets.theme.warning, line.keys);
        shadowText(ui, does_x, y + row / 2, widgets.theme.text, line.does);
    }
}

/// Which of the `n` lines of a `helpBox` in `r` is at `point`, if any.
pub fn helpLineAt(r: widgets.Rect, n: usize, point: [2]f32) ?usize {
    if (!r.contains(point)) return null;
    const scale = r.h / (help_pad + help_row * @as(f32, @floatFromInt(n)));
    const down = @floor((point[1] - r.y - help_pad * scale / 2) / (help_row * scale));
    if (down < 0) return null;
    const i: usize = @intFromFloat(down);
    return if (i < n) i else null;
}

fn shadowText(ui: *widgets.Ui, x: f32, cy: f32, color: u32, str: []const u8) void {
    const d = @max(1, @round(ui.px(1)));
    ui.text(x + d, cy + d, widgets.theme.body_size, widgets.rgba(0, 0, 0, 220), str);
    ui.text(x, cy, widgets.theme.body_size, color, str);
}

/// What there is to build with.
pub const Have = union(enum) {
    carried: *const Inventory,
    /// in creative, where one of a kind is enough for any number
    endless: *const Inventory,
    /// in a settlement's chests
    stored: []const game.Blueprint.Need,

    fn countOf(self: Have, item: game.ItemId) u32 {
        return switch (self) {
            .carried, .endless => |inventory| inventory.countOf(item),
            .stored => |kinds| for (kinds) |kind| {
                if (kind.item == item) break kind.count;
            } else 0,
        };
    }
};

/// What the blueprint or a building takes against what there is, in `column.list` from
/// `scroll` kinds down, shortages in red. A bar on the right shows which part it is when it doesn't all fit.
pub fn needList(
    batch: *Batch,
    ui: *widgets.Ui,
    height: f32,
    column: PlanColumn,
    scroll: f32,
    needs: []const game.Blueprint.Need,
    have: Have,
) void {
    if (column.rows == 0) return;
    const u = unit(height);
    const row = slot * u;
    const r = column.list;
    batch.rect(r.x, r.y, r.w, r.h, no_texture, plan_box);
    const first: usize = @intFromFloat(@round(column.scrolled(scroll, 0, needs.len)));
    for (needs[first..][0..column.rows], 0..) |need, i| {
        const y = r.y + 2 * u + (@as(f32, @floatFromInt(i)) + 0.5) * row;
        const there = have.countOf(need.item);
        const short = if (have == .endless) there == 0 else there < need.count;
        if (need.item.block()) |id| icon(batch, id, r.x + 12 * u, y, 7 * u);
        var buf: [32]u8 = undefined;
        const text = if (have == .endless)
            std.fmt.bufPrint(&buf, "{d}", .{need.count}) catch return
        else
            std.fmt.bufPrint(&buf, "{d} / {d}", .{ need.count, there }) catch return;
        shadowText(
            ui,
            r.x + 24 * u,
            y,
            if (short) widgets.rgba(255, 150, 150, 255) else widgets.theme.text,
            text,
        );
    }
    if (needs.len == column.rows) return;
    const track = r.h - 4 * u;
    const kinds: f32 = @floatFromInt(needs.len);
    batch.rect(r.x + r.w - 4 * u, r.y + 2 * u, 2 * u, track, no_texture, rgba(255, 255, 255, 40));
    batch.rect(
        r.x + r.w - 4 * u,
        r.y + 2 * u + track * @as(f32, @floatFromInt(first)) / kinds,
        2 * u,
        track * @as(f32, @floatFromInt(column.rows)) / kinds,
        no_texture,
        rgba(255, 255, 255, 190),
    );
}

/// The loading screen over the world: a bar for how much of the terrain around the
/// player is ready, `ready` of `total` columns. Drawn with the menus' look.
pub fn loadingScreen(ui: *widgets.Ui, width: f32, height: f32, ready: u32, total: u32) void {
    const theme = widgets.theme;
    ui.batch.rect(.{
        .x = 0,
        .y = 0,
        .w = width,
        .h = height,
    }, .{
        .top = widgets.rgba(10, 12, 18, 190),
        .bottom = widgets.rgba(10, 12, 18, 230),
    });
    const w = @round(ui.px(340));
    const h = @round(ui.px(112));
    const r: widgets.Rect = .{
        .x = @round((width - w) / 2),
        .y = @round((height - h) / 2),
        .w = w,
        .h = h,
    };
    ui.panel(r);
    ui.textCentered(.{
        .x = r.x,
        .y = r.y + ui.px(14),
        .w = r.w,
        .h = ui.px(30),
    }, 20, theme.text, "Loading terrain");

    const pad = ui.px(28);
    const track: widgets.Rect = .{
        .x = r.x + pad,
        .y = @round(r.y + ui.px(56)),
        .w = r.w - 2 * pad,
        .h = @round(ui.px(10)),
    };
    ui.batch.rect(track, .{ .top = theme.border, .radius = track.h / 2 });
    const share: f32 = if (total == 0) 1 else @as(f32, @floatFromInt(ready)) / @as(f32, @floatFromInt(total));
    if (share > 0) ui.batch.rect(.{
        .x = track.x,
        .y = track.y,
        .w = @max(track.h, @round(track.w * share)),
        .h = track.h,
    }, .{ .top = theme.accent, .radius = track.h / 2 });

    var buf: [16]u8 = undefined;
    const percent = std.fmt.bufPrint(&buf, "{d:.0}%", .{share * 100}) catch "";
    ui.textCentered(.{
        .x = r.x,
        .y = track.y + track.h + ui.px(6),
        .w = r.w,
        .h = ui.px(26),
    }, theme.heading_size, theme.text_dim, percent);
}

/// A slot's background at (x, y) (its top-left, `slot` units square) and the stack in
/// it, counts shown when `counts`; lighter when `hovered`.
pub fn slotBox(
    batch: *Batch,
    x: f32,
    y: f32,
    u: f32,
    counts: bool,
    stack: Stack,
    hovered: bool,
) void {
    const shade: u8 = if (hovered) 170 else 110;
    batch.rect(
        x + u,
        y + u,
        (slot - 2) * u,
        (slot - 2) * u,
        no_texture,
        rgba(shade, shade, shade, 90),
    );
    stackIcon(batch, stack, x + slot / 2 * u, y + slot / 2 * u, u, counts);
}

/// `stack` centered on (cx, cy) in a slot: its icon, count (when `counts` and more
/// than one) and wear.
pub fn stackIcon(batch: *Batch, stack: Stack, cx: f32, cy: f32, u: f32, counts: bool) void {
    if (stack.count == 0) return;
    itemIcon(batch, stack.item, cx, cy, 7 * u);
    const corner = (slot / 2 - 1) * u;
    if (counts and stack.count > 1) number(batch, stack.count, cx + corner, cy + corner, u);
    if (stack.item.maxDurability()) |full| {
        if (stack.durability < full) wearBar(
            batch,
            cx - 7 * u,
            cy + 6 * u,
            14 * u,
            u,
            @as(f32, @floatFromInt(stack.durability)) / @as(f32, @floatFromInt(full)),
        );
    }
}

/// A block as an isometric cube, or another item's flat icon, `2 * w` across centered on
/// (cx, cy).
pub fn itemIcon(batch: *Batch, id: game.ItemId, cx: f32, cy: f32, w: f32) void {
    if (id.block()) |b| {
        icon(batch, b, cx, cy, w);
    } else if (id.icon()) |tile| {
        batch.rect(cx - w, cy - w, 2 * w, 2 * w, @backingInt(tile), sprites.white);
    }
}

/// Green when new, through yellow to red as `left` (0..1) runs out.
fn wearBar(batch: *Batch, x: f32, y: f32, w: f32, u: f32, left: f32) void {
    batch.rect(x, y, w, 2 * u, no_texture, rgba(20, 20, 20, 255));
    const r: u8 = @intFromFloat(255 * std.math.clamp(2 - 2 * left, 0, 1));
    const g: u8 = @intFromFloat(255 * std.math.clamp(2 * left, 0, 1));
    batch.rect(x, y, @max(u, @round(w * left / u) * u), u, no_texture, rgba(r, g, 40, 255));
}

/// An isometric cube `2 * w` across centered on (cx, cy): top, front (+Z) and right (+X)
/// faces. Plants are drawn flat instead, as their texture; a stalk is thin.
pub fn icon(batch: *Batch, id: BlockId, cx: f32, cy: f32, w: f32) void {
    const faces = sprites.Faces.of(id);
    if (id.isPlant()) {
        batch.rect(cx - w, cy - w, 2 * w, 2 * w, faces.layers[0], sprites.white);
        return;
    }
    // half as wide and as deep as the block is; the top's middle is `w / 2` up
    const k = w * id.width();
    const top = cy - w / 2;
    const t = [3]f32{ cx, top - k / 2, 0 };
    const l = [3]f32{ cx - k, top, 0 };
    const r = [3]f32{ cx + k, top, 0 };
    const c = [3]f32{ cx, top + k / 2, 0 };
    const bl = [3]f32{ cx - k, top + w, 0 };
    const br = [3]f32{ cx + k, top + w, 0 };
    const b = [3]f32{ cx, top + k / 2 + w, 0 };
    const side = sprites.stalkUv(id.width(), false);
    const end = sprites.stalkUv(id.width(), true);
    batch.quadUv(.{ t, r, c, l }, end, faces.layers[2], faces.colors[2]);
    batch.quadUv(.{ l, c, b, bl }, side, faces.layers[4], sprites.shade(faces.colors[4], 0.8));
    batch.quadUv(.{ c, r, br, b }, side, faces.layers[0], sprites.shade(faces.colors[0], 0.6));
}

/// A rectangle outline `u` thick.
pub fn frame(batch: *Batch, x: f32, y: f32, w: f32, h: f32, u: f32, color: u32) void {
    batch.rect(x, y, w, u, no_texture, color);
    batch.rect(x, y + h - u, w, u, no_texture, color);
    batch.rect(x, y + u, u, h - 2 * u, no_texture, color);
    batch.rect(x + w - u, y + u, u, h - 2 * u, no_texture, color);
}

/// 3×5 pixel digits, rows top to bottom, bit 2 the left column.
const digits = [10][5]u3{
    .{ 0b111, 0b101, 0b101, 0b101, 0b111 },
    .{ 0b010, 0b110, 0b010, 0b010, 0b111 },
    .{ 0b111, 0b001, 0b111, 0b100, 0b111 },
    .{ 0b111, 0b001, 0b111, 0b001, 0b111 },
    .{ 0b101, 0b101, 0b111, 0b001, 0b001 },
    .{ 0b111, 0b100, 0b111, 0b001, 0b111 },
    .{ 0b111, 0b100, 0b111, 0b101, 0b111 },
    .{ 0b111, 0b001, 0b001, 0b001, 0b001 },
    .{ 0b111, 0b101, 0b111, 0b101, 0b111 },
    .{ 0b111, 0b101, 0b111, 0b001, 0b111 },
};

/// `value` in white with a shadow, its bottom-right corner at (right, bottom).
pub fn number(batch: *Batch, value: u32, right: f32, bottom: f32, u: f32) void {
    var v = value;
    var x = right - 3 * u;
    while (true) {
        const d = digits[v % 10];
        for (d, 0..) |row, ry| {
            for (0..3) |rx| {
                if (row & (@as(u3, 4) >> @intCast(rx)) == 0) continue;
                const px = x + @as(f32, @floatFromInt(rx)) * u;
                const py = bottom - (5 - @as(f32, @floatFromInt(ry))) * u;
                batch.rect(px + u, py + u, u, u, no_texture, rgba(40, 40, 40, 255));
                batch.rect(px, py, u, u, no_texture, rgba(255, 255, 255, 255));
            }
        }
        v /= 10;
        if (v == 0) break;
        x -= 4 * u;
    }
}

const heart = [6]*const [7]u8{
    ".XX.XX.",
    "XXXXXXX",
    "XXXXXXX",
    ".XXXXX.",
    "..XXX..",
    "...X...",
};

/// One heart per 2 health, left to right; an odd point is half a heart.
fn hearts(batch: *Batch, x0: f32, y0: f32, u: f32, health: u8, max_health: u8) void {
    var i: u8 = 0;
    while (i < max_health / 2) : (i += 1) {
        const hx = x0 + @as(f32, @floatFromInt(i)) * 8 * u;
        // left columns red up to here
        const filled: usize = if (health >= 2 * i + 2) 7 else if (health == 2 * i + 1) 4 else 0;
        for (heart, 0..) |row, ry| {
            for (row, 0..) |ch, rx| {
                if (ch != 'X') continue;
                const shine = rx == 1 and ry == 1;
                const color = if (rx < filled) (if (shine) rgba(
                    255,
                    170,
                    170,
                    255,
                ) else rgba(
                    215,
                    30,
                    30,
                    255,
                )) else rgba(
                    45,
                    12,
                    12,
                    200,
                );
                batch.rect(
                    hx + @as(f32, @floatFromInt(rx)) * u,
                    y0 + @as(f32, @floatFromInt(ry)) * u,
                    u,
                    u,
                    no_texture,
                    color,
                );
            }
        }
    }
}

const shield = [6]*const [7]u8{
    "XX.X.XX",
    "XXXXXXX",
    ".XXXXX.",
    ".XXXXX.",
    ".XXXXX.",
    ".XXXXX.",
};

/// One chestplate per 2 armor points, left to right over the hearts; an odd point is half
/// of one. Only as many as there are points for.
fn shields(batch: *Batch, x0: f32, y0: f32, u: f32, points: u8) void {
    var i: u8 = 0;
    while (2 * i < points) : (i += 1) {
        const sx = x0 + @as(f32, @floatFromInt(i)) * 8 * u;
        const filled: usize = if (points >= 2 * i + 2) 7 else 4;
        for (shield, 0..) |row, ry| {
            for (row, 0..) |ch, rx| {
                if (ch != 'X') continue;
                const color = if (rx < filled) (if (rx == 1 and ry == 1) rgba(
                    250,
                    250,
                    255,
                    255,
                ) else rgba(
                    190,
                    196,
                    206,
                    255,
                )) else rgba(
                    40,
                    40,
                    48,
                    200,
                );
                batch.rect(
                    sx + @as(f32, @floatFromInt(rx)) * u,
                    y0 + @as(f32, @floatFromInt(ry)) * u,
                    u,
                    u,
                    no_texture,
                    color,
                );
            }
        }
    }
}

const apple = [6]*const [7]u8{
    "...S...",
    ".XXSXX.",
    "XXXXXXX",
    "XXXXXXX",
    "XXXXXXX",
    ".XX.XX.",
};

/// One apple per 2 hunger, right to left ending at `right`; an odd point is half an apple.
fn food(batch: *Batch, right: f32, y0: f32, u: f32, hunger: u8, max_hunger: u8) void {
    var i: u8 = 0;
    while (i < max_hunger / 2) : (i += 1) {
        const ax = right - @as(f32, @floatFromInt(i + 1)) * 8 * u;
        // right columns filled from here on, so a half apple empties from the left
        const from: usize = if (hunger >= 2 * i + 2) 0 else if (hunger == 2 * i + 1) 4 else 7;
        for (apple, 0..) |row, ry| {
            for (row, 0..) |ch, rx| {
                if (ch == '.') continue;
                const color = if (ch == 'S')
                    rgba(110, 80, 40, 255)
                else if (rx >= from)
                    (if (rx == 1 and ry == 2) rgba(255, 190, 150, 255) else rgba(200, 50, 30, 255))
                else
                    rgba(45, 20, 12, 200);
                batch.rect(
                    ax + @as(f32, @floatFromInt(rx)) * u,
                    y0 + @as(f32, @floatFromInt(ry)) * u,
                    u,
                    u,
                    no_texture,
                    color,
                );
            }
        }
    }
}

test "everything fits in a frame's batch" {
    var storage: [8192]sprites.Vertex = undefined;
    var batch: Batch = .{ .vertices = &storage };
    var inv: Inventory = .{};
    for (0..Inventory.size) |_| _ = inv.add(.dirt, 64);
    inv.slots[0] = .of(.iron_pickaxe, 1);
    inv.slots[0].durability = 3;
    inv.slots[1] = .of(.coal, 12);
    build(
        &batch,
        1600,
        900,
        .{
            .inventory = &inv,
            .survival = true,
            .health = 13,
            .max_health = 20,
            .hunger = 7,
            .max_hunger = 20,
            .armor = 15,
            .hurt = 0.5,
        },
    );
    try std.testing.expect(batch.len > 0 and batch.len < storage.len);
}

test "the target banner is centered at the top and fits the name" {
    const Font = @import("Font.zig");
    var font_buf: [@import("font_format.zig").atlas_offset + 4]u8 = undefined;
    const font = try Font.parse(Font.testBytes(&font_buf, 5, 0));
    var storage: [256]sprites.Vertex = undefined;
    var batch: Batch = .{ .vertices = &storage };
    var ui_storage: [256]@import("../gfx/ui_batch.zig").Vertex = undefined;
    var ui_vertices: @import("../gfx/ui_batch.zig").Batch = .{ .vertices = &ui_storage };
    const input: widgets.Input = .{};
    var memory: widgets.Memory = .{};
    var ui: widgets.Ui = .{
        .batch = &ui_vertices,
        .font = &font,
        .input = &input,
        .memory = &memory,
        .scale = textScale(900),
        .time = 0,
    };
    const short = targetBanner(&batch, &ui, 1600, 900, .dirt);
    const long = targetBanner(&batch, &ui, 1600, 900, .crafting_table);
    try std.testing.expect(long.w > short.w);
    try std.testing.expectApproxEqAbs(800, short.x + short.w / 2, 1);
    try std.testing.expect(short.y > 0 and short.y < 900 / 4);
    try std.testing.expect(batch.len > 0 and ui_vertices.len > 0);
    // the third-person camera's note goes under it
    const note = modeNote(&ui, 1600, 900, "Build mode");
    try std.testing.expect(note.y >= short.y + short.h);
    try std.testing.expectApproxEqAbs(800, note.x + note.w / 2, 1);
    // and a banner under that, at any size
    for ([_][2]f32{ .{ 640, 360 }, .{ 1600, 900 }, .{ 3840, 2160 } }) |size| {
        const w, const h = size;
        ui.scale = textScale(h);
        const above = modeNote(&ui, w, h, "Build mode");
        const under = banner(&ui, w, h, "Creative mode");
        try std.testing.expect(under.y >= above.y + above.h);
        try std.testing.expectApproxEqAbs(w / 2, under.x + under.w / 2, 1);
    }
}

test "the controls fit above the messages' end, however many there are" {
    const most: f32 = @import("controls_help.zig").max_lines;
    for ([_][2]f32{ .{ 640, 360 }, .{ 1280, 720 }, .{ 1600, 900 }, .{ 3840, 2160 } }) |size| {
        const w, const h = size;
        const scale = textScale(h);
        const r = controlsRect(h, .{ 360 * scale, (most * help_row + help_pad) * scale });
        try std.testing.expect(r.x >= 0 and r.x + r.w <= w);
        try std.testing.expect(r.y >= 0 and r.y + r.h <= messagesBottom(h));
    }
}

test "the catalog of buildings fits above the messages" {
    const lines: f32 = game.structures.catalog.len;
    for ([_][2]f32{ .{ 640, 360 }, .{ 1280, 720 }, .{ 1600, 900 }, .{ 3840, 2160 } }) |size| {
        const scale = textScale(size[1]);
        const r = controlsRect(size[1], .{ 300 * scale, (lines * help_row + help_pad) * scale });
        try std.testing.expect(r.y + r.h <= messagesBottom(size[1]));
    }
}

test "a line of a box of controls is found where it's drawn" {
    const r: widgets.Rect = .{ .x = 10, .y = 20, .w = 200, .h = 2 * (3 * help_row + help_pad) };
    for (0..3) |i| {
        const y = r.y + help_pad + (@as(f32, @floatFromInt(i)) + 0.5) * 2 * help_row;
        try std.testing.expectEqual(i, helpLineAt(r, 3, .{ 50, y }).?);
    }
    try std.testing.expectEqual(null, helpLineAt(r, 3, .{ 5, 50 }));
    try std.testing.expectEqual(null, helpLineAt(r, 3, .{ 50, r.y + 1 }));
    try std.testing.expectEqual(null, helpLineAt(r, 3, .{ 50, r.y + r.h - 1 }));
}

test "the palette shows each kind of block once, and finds what's clicked" {
    var inv: Inventory = .{};
    inv.slots[0] = .of(.dirt, 3);
    inv.slots[4] = .of(.coal, 3);
    inv.slots[9] = .of(.planks, 1);
    inv.slots[20] = .of(.dirt, 64);
    var buf: [Inventory.size]game.ItemId = undefined;
    const kinds = blockKinds(&inv, &buf);
    try std.testing.expectEqualSlices(game.ItemId, &.{ .dirt, .planks }, kinds);
    // in rows in a narrow window, each on screen and in a place of its own
    for ([_]f32{ 1600, 300 }) |width| for (0..Inventory.size) |i| {
        const r = paletteSlot(i, Inventory.size, width, 900);
        try std.testing.expect(r.x >= 0 and r.x + r.w <= width);
        const found = paletteAt(Inventory.size, width, 900, r.x + r.w / 2, r.y + r.h / 2);
        try std.testing.expectEqual(i, found.?);
    };
    try std.testing.expectEqual(null, paletteAt(2, 1600, 900, 5, 5));
}

test "blueprint mode's column stays on screen, its boxes apart, and scrolls to both ends" {
    for ([_][2]f32{ .{ 640, 360 }, .{ 1280, 720 }, .{ 1600, 900 }, .{ 3840, 2160 } }) |size| {
        const w, const h = size;
        const scale = textScale(h);
        // the controls shown, and hidden: a single line
        for ([_][2]f32{ .{ 360, 11 * help_row + help_pad }, .{ 260, help_row + help_pad } }) |units| {
            const help = [2]f32{ units[0] * scale, units[1] * scale };
            for ([_]usize{ 0, 1, 5, 40 }) |needs| for ([_]usize{ 0, 9, 36 }) |kinds| {
                const column: PlanColumn = .init(w, h, help, needs, kinds);
                try std.testing.expect(column.help.y >= 0 and column.help.x >= 0);
                try std.testing.expect(column.help.x + column.help.w <= w);
                try std.testing.expectEqual(help[1], column.help.h);
                try std.testing.expect(column.rows <= needs);
                if (needs == 0) continue;
                // there is always room for some of it
                try std.testing.expect(column.rows > 0);
                try std.testing.expect(column.list.y >= column.help.y + column.help.h);
                try std.testing.expect(column.list.x >= 0 and column.list.x + column.list.w <= w);
                const bottom = column.list.y + column.list.h;
                try std.testing.expect(bottom <= messagesBottom(h));
                if (kinds > 0) try std.testing.expect(bottom <= paletteSlot(0, kinds, w, h).y);

                const most: f32 = @floatFromInt(needs - column.rows);
                try std.testing.expectEqual(0, column.scrolled(0, 3, needs));
                try std.testing.expectEqual(@min(1, most), column.scrolled(0, -1, needs));
                try std.testing.expectEqual(most, column.scrolled(0, -100, needs));
            };
        }
    }
}
