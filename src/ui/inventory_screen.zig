//! The inventory screen (E), the crafting table's, the chest's and the furnace's, built
//! as sprites over the HUD: the crafting grid and its result (or, in creative, a palette
//! of every item; or the chest's slots; or the furnace's), the armor worn (in the
//! survival inventory), the backpack, the hotbar, and the stack carried by the mouse
//! (`buildCursor`, drawn last, over the player's figure from `figureRect`). Sizes are
//! in HUD units.
//!
//! In the third-person camera with the free mouse it floats (`Floating`): a title bar
//! drags it around and minimizes it, and the world stays in view.

const std = @import("std");
const sprites = @import("../gfx.zig").sprites;
const Batch = sprites.Batch;
const rgba = sprites.rgba;
const no_texture = sprites.no_texture;
const hud = @import("hud.zig");
const game_ns = @import("../game.zig");
const Game = game_ns.Game;
const Inventory = game_ns.Inventory;
const ItemId = game_ns.ItemId;
const Stack = game_ns.Stack;
const Containers = game_ns.Containers;
const Furnace = Containers.Furnace;
const SlotRef = Game.SlotRef;

const slot = hud.slot;
const pad = 6;
const columns = Inventory.hotbar;
const panel_w = columns * slot + 2 * pad;
const title_h = 14;
/// kept free around a floating panel
const margin = 4;
const palette_rows = (ItemId.all.len + columns - 1) / columns;

/// A panel that doesn't take up the window.
pub const Floating = struct {
    /// `Settings.inventory_at`
    at: [2]f32 = .{ 0, 0 },
    /// only the title bar shows
    minimized: bool = false,
};

/// Where everything goes for a window `width` × `height` pixels.
pub const Layout = struct {
    /// HUD unit in pixels
    u: f32,
    /// the panel's top-left and size, in pixels
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    screen: Game.Screen,
    grid_width: usize,
    /// the creative palette takes the crafting grid's place
    palette: bool,
    floating: ?Floating,

    /// In the middle of the window, or where it floats.
    pub fn init(
        width: f32,
        height: f32,
        screen: Game.Screen,
        creative: bool,
        floating: ?Floating,
    ) Layout {
        const u = hud.unit(height);
        const palette = creative and screen == .inventory;
        const top_h: f32 = if (palette) palette_rows * slot else 3 * slot;
        const title: f32 = if (floating != null) title_h else 0;
        const h = title + pad + top_h + pad + 3 * slot + 4 + slot + pad;
        const at: [2]f32 = if (floating) |f| f.at else .{ 0.5, 0.5 };
        const edge: f32 = if (floating != null) margin * u else 0;
        const free = freeRoom(width, height, panel_w * u, h * u, edge);
        return .{
            .u = u,
            .x = @floor(edge + at[0] * free[0]),
            .y = @floor(edge + at[1] * free[1]),
            .w = panel_w * u,
            .h = if (floating != null and floating.?.minimized) title * u else h * u,
            .screen = screen,
            .grid_width = screen.gridWidth(),
            .palette = palette,
            .floating = floating,
        };
    }

    /// How far a panel can move in the window.
    fn freeRoom(width: f32, height: f32, w: f32, h: f32, edge: f32) [2]f32 {
        return .{ @max(0, width - w - 2 * edge), @max(0, height - h - 2 * edge) };
    }

    /// `Floating.at` for the panel (not minimized) with its corner at (x, y), as far as
    /// the window goes.
    pub fn placeAt(self: Layout, width: f32, height: f32, x: f32, y: f32) [2]f32 {
        const edge = margin * self.u;
        const free = freeRoom(width, height, self.w, self.h, edge);
        var at: [2]f32 = .{ 0, 0 };
        if (free[0] > 0) at[0] = std.math.clamp((x - edge) / free[0], 0, 1);
        if (free[1] > 0) at[1] = std.math.clamp((y - edge) / free[1], 0, 1);
        return at;
    }

    pub fn minimized(self: Layout) bool {
        return if (self.floating) |f| f.minimized else false;
    }

    pub fn contains(self: Layout, x: f32, y: f32) bool {
        return Rect.contains(.{ .x = self.x, .y = self.y, .w = self.w, .h = self.h }, x, y);
    }

    /// The bar on top of a floating panel.
    pub fn titleBar(self: Layout) ?Rect {
        if (self.floating == null) return null;
        return .{ .x = self.x, .y = self.y, .w = self.w, .h = title_h * self.u };
    }

    /// The button in it that minimizes the panel, or brings it back.
    pub fn minimizeButton(self: Layout) ?Rect {
        const bar = self.titleBar() orelse return null;
        return .{ .x = bar.x + bar.w - bar.h, .y = bar.y, .w = bar.h, .h = bar.h };
    }

    /// Where the panel starts under its title bar.
    fn top(self: Layout) f32 {
        return self.y + if (self.titleBar()) |bar| bar.h else 0;
    }

    /// Where the player's figure stands on the inventory screen, in pixels: right of
    /// the crafting result in survival, beside the panel in creative (if there's room).
    pub fn figureRect(self: Layout) ?Rect {
        if (self.screen != .inventory or self.minimized()) return null;
        const u = self.u;
        const h = 3 * slot * u;
        if (self.palette) {
            const w = 3 * slot * u;
            if (self.x < w + pad * u) return null;
            return .{
                .x = self.x - w - pad * u,
                .y = self.top() + pad * u,
                .w = w,
                .h = h,
            };
        }
        // the crafting group is centered: grid, arrow, result
        const gw: f32 = @floatFromInt(self.grid_width);
        const group = (gw + 2) * slot * u;
        const right_of = self.x + (self.w + group) / 2 + pad * u;
        const w = self.x + self.w - pad * u - right_of;
        if (w <= 0) return null;
        return .{
            .x = right_of,
            .y = self.top() + pad * u,
            .w = w,
            .h = h,
        };
    }

    /// Top-left of a slot in pixels.
    pub const Entry = struct { ref: SlotRef, x: f32, y: f32 };

    pub const max_entries = Inventory.size + @as(usize, @max(9 + 1, 4 + 1 + 4, ItemId.all.len, Containers.chest_size));

    /// Every slot on screen.
    pub fn entries(self: Layout, buf: *[max_entries]Entry) []Entry {
        if (self.minimized()) return buf[0..0];
        var n: usize = 0;
        const u = self.u;
        const left = self.x + pad * u;
        var y = self.top() + pad * u;
        if (self.palette) {
            for (ItemId.all, 0..) |id, i| {
                buf[n] = .{
                    .ref = .{ .palette = id },
                    .x = left + @as(f32, @floatFromInt(i % columns)) * slot * u,
                    .y = y + @as(f32, @floatFromInt(i / columns)) * slot * u,
                };
                n += 1;
            }
            y += palette_rows * slot * u;
        } else if (self.screen == .chest) {
            for (0..Containers.chest_size) |i| {
                buf[n] = .{
                    .ref = .{ .container = i },
                    .x = left + @as(f32, @floatFromInt(i % columns)) * slot * u,
                    .y = y + @as(f32, @floatFromInt(i / columns)) * slot * u,
                };
                n += 1;
            }
            y += 3 * slot * u;
        } else if (self.screen == .furnace) {
            // input over the flame over the fuel, then the arrow and the output
            const fx = self.furnaceX();
            const at = [3][2]f32{ .{ 0, 0 }, .{ 0, 2 }, .{ 2, 1 } };
            for (at, 0..) |p, i| {
                buf[n] = .{
                    .ref = .{ .container = i },
                    .x = fx + p[0] * slot * u,
                    .y = y + p[1] * slot * u,
                };
                n += 1;
            }
            y += 3 * slot * u;
        } else {
            // grid, a gap with the arrow, then the result, centered as a group and
            // vertically in a 3-slot-tall band
            const gw: f32 = @floatFromInt(self.grid_width);
            const group = (gw + 2) * slot * u;
            const gx = self.x + (self.w - group) / 2;
            const gy = y + (3 - gw) * slot * u / 2;
            for (0..self.grid_width * self.grid_width) |i| {
                buf[n] = .{
                    .ref = .{ .craft = i },
                    .x = gx + @as(f32, @floatFromInt(i % self.grid_width)) * slot * u,
                    .y = gy + @as(f32, @floatFromInt(i / self.grid_width)) * slot * u,
                };
                n += 1;
            }
            buf[n] = .{
                .ref = .result,
                .x = gx + (gw + 1) * slot * u,
                .y = y + slot * u,
            };
            n += 1;
            // the armor worn, two by two at the left: helmet and chestplate over leggings and boots
            if (self.screen == .inventory) {
                for (0..4) |i| {
                    buf[n] = .{
                        .ref = .{ .armor = i },
                        .x = left + @as(f32, @floatFromInt(i % 2)) * slot * u,
                        .y = y + (0.5 + @as(f32, @floatFromInt(i / 2))) * slot * u,
                    };
                    n += 1;
                }
            }
            y += 3 * slot * u;
        }
        y += pad * u;
        for (Inventory.hotbar..Inventory.size) |i| {
            const k = i - Inventory.hotbar;
            buf[n] = .{
                .ref = .{ .inventory = i },
                .x = left + @as(f32, @floatFromInt(k % columns)) * slot * u,
                .y = y + @as(f32, @floatFromInt(k / columns)) * slot * u,
            };
            n += 1;
        }
        y += (3 * slot + 4) * u;
        for (0..Inventory.hotbar) |i| {
            buf[n] = .{
                .ref = .{ .inventory = i },
                .x = left + @as(f32, @floatFromInt(i)) * slot * u,
                .y = y,
            };
            n += 1;
        }
        return buf[0..n];
    }

    /// Left edge of the furnace's three columns (input and fuel, arrow, output), centered.
    fn furnaceX(self: Layout) f32 {
        return self.x + (self.w - 3 * slot * self.u) / 2;
    }

    /// The slot under (x, y) in pixels, if any.
    pub fn hitTest(self: Layout, x: f32, y: f32) ?SlotRef {
        var buf: [max_entries]Entry = undefined;
        for (self.entries(&buf)) |e| {
            if (x >= e.x and y >= e.y and x < e.x + slot * self.u and y < e.y + slot * self.u) return e.ref;
        }
        return null;
    }
};

/// A rectangle in window pixels.
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(self: Rect, x: f32, y: f32) bool {
        return x >= self.x and y >= self.y and x < self.x + self.w and y < self.y + self.h;
    }
};

/// Draws the open screen, with the mouse at (mx, my) pixels, all but the carried stack
/// (`buildCursor`). Returns the stack under the mouse, for its tooltip, when there is
/// one and nothing is carried.
pub fn build(
    batch: *Batch,
    width: f32,
    height: f32,
    layout: Layout,
    game: *Game,
    mx: f32,
    my: f32,
) ?Stack {
    const u = layout.u;
    if (layout.floating == null) batch.rect(0, 0, width, height, no_texture, rgba(0, 0, 0, 110));
    batch.rect(layout.x, layout.y, layout.w, layout.h, no_texture, rgba(46, 46, 52, 235));
    hud.frame(batch, layout.x, layout.y, layout.w, layout.h, u, rgba(150, 150, 160, 255));
    if (layout.titleBar()) |bar| titleBar(batch, layout, bar, mx, my);
    if (layout.minimized()) return null;

    const hovered = layout.hitTest(mx, my);
    const result = game.craftResult();
    const container = game.containerSlots();
    var hovered_stack: ?Stack = null;
    var buf: [Layout.max_entries]Layout.Entry = undefined;
    for (layout.entries(&buf)) |e| {
        const hover = if (hovered) |h| std.meta.eql(h, e.ref) else false;
        const stack: Stack = switch (e.ref) {
            .inventory => |i| game.seat().inventory.slots[i],
            .craft => |i| game.seat().craft[i],
            .result => result orelse .{},
            .palette => |id| .of(id, 1),
            .container => |i| if (i < container.len) container[i] else .{},
            .armor => |i| game.seat().inventory.armor[i],
        };
        hud.slotBox(batch, e.x, e.y, u, true, stack, hover);
        if (hover and stack.count > 0) hovered_stack = stack;
        switch (e.ref) {
            .result => {
                arrow(batch, e.x - slot * u, e.y, u);
                hud.frame(batch, e.x, e.y, slot * u, slot * u, u, rgba(200, 200, 200, 255));
            },
            .inventory => |i| if (i == game.seat().inventory.selected) hud.frame(
                batch,
                e.x,
                e.y,
                slot * u,
                slot * u,
                u,
                rgba(240, 240, 240, 255),
            ),
            else => {},
        }
    }
    if (layout.screen == .furnace) {
        const furnace = game.openFurnace();
        const fx = layout.furnaceX();
        const top = layout.top() + pad * u;
        const burn: f32 = if (furnace) |f| (if (f.burn_total > 0) f.burn_left / f.burn_total else 0) else 0;
        flame(batch, fx, top + slot * u, u, burn);
        const progress: f32 = if (furnace) |f| f.progress else 0;
        arrow(batch, fx + slot * u, top + slot * u, u);
        arrowFill(batch, fx + slot * u, top + slot * u, u, progress);
    }
    return if (game.seat().cursor.count == 0) hovered_stack else null;
}

/// The bar over a floating panel, with the button that minimizes it: a line, or a small
/// window to bring it back.
fn titleBar(batch: *Batch, layout: Layout, bar: Rect, mx: f32, my: f32) void {
    const u = layout.u;
    batch.rect(bar.x + u, bar.y + u, bar.w - 2 * u, bar.h - 2 * u, no_texture, rgba(70, 70, 80, 235));
    const button = layout.minimizeButton().?;
    // all of a minimized bar brings the panel back
    const lit = if (layout.minimized()) bar.contains(mx, my) else button.contains(mx, my);
    const color = if (lit) rgba(255, 255, 255, 255) else rgba(190, 190, 200, 255);
    if (layout.minimized()) {
        hud.frame(batch, button.x + 4 * u, button.y + 4 * u, 6 * u, 6 * u, u, color);
    } else batch.rect(button.x + 4 * u, button.y + 9 * u, 6 * u, u, no_texture, color);
}

/// The stack carried by the mouse at (mx, my), over everything else on the screen; while
/// minimized, it waits in the title bar.
pub fn buildCursor(batch: *Batch, layout: Layout, game: *const Game, mx: f32, my: f32) void {
    if (layout.minimized()) {
        const button = layout.minimizeButton().?;
        const middle = button.h / 2;
        hud.stackIcon(batch, game.seatConst().cursor, button.x - middle, button.y + middle, layout.u * 0.6, true);
        return;
    }
    hud.stackIcon(batch, game.seatConst().cursor, mx, my, layout.u, true);
}

/// The part of `arrow` done so far, `fraction` 0..1 from the left, drawn over it.
fn arrowFill(batch: *Batch, x: f32, y: f32, u: f32, fraction: f32) void {
    if (fraction <= 0) return;
    const color = rgba(250, 250, 250, 255);
    const end = 4 + 12 * @min(fraction, 1);
    batch.rect(x + 4 * u, y + 9 * u, (@min(end, 12) - 4) * u, 2 * u, no_texture, color);
    for (0..5) |i| {
        const fi: f32 = @floatFromInt(i);
        if (11 + fi >= end) break;
        batch.rect(x + (11 + fi) * u, y + (6 + fi) * u, u, (8 - 2 * fi) * u, no_texture, color);
    }
}

/// A flame in a slot-sized cell at (x, y): an outline, filled from the bottom by how
/// much of the fuel's burn time is left.
fn flame(batch: *Batch, x: f32, y: f32, u: f32, left: f32) void {
    // half-widths of the flame's rows, top to bottom
    const rows = [_]f32{ 1, 1, 2, 2, 3, 4, 4, 5, 5, 5, 4, 3 };
    const top = 4;
    const lit = @round(@as(f32, rows.len) * std.math.clamp(left, 0, 1));
    for (rows, 0..) |half, i| {
        const fi: f32 = @floatFromInt(i);
        const on = @as(f32, rows.len) - fi <= lit;
        const color = if (on) rgba(
            250,
            150 - @as(u8, @intCast(i * 6)),
            40,
            255,
        ) else rgba(
            80,
            80,
            88,
            255,
        );
        batch.rect(x + (10 - half) * u, y + (top + fi) * u, 2 * half * u, u, no_texture, color);
    }
}

/// A right-pointing arrow filling a slot-sized cell at (x, y).
fn arrow(batch: *Batch, x: f32, y: f32, u: f32) void {
    const color = rgba(200, 200, 200, 255);
    batch.rect(x + 4 * u, y + 9 * u, 8 * u, 2 * u, no_texture, color);
    for (0..5) |i| {
        const fi: f32 = @floatFromInt(i);
        batch.rect(x + (11 + fi) * u, y + (6 + fi) * u, u, (8 - 2 * fi) * u, no_texture, color);
    }
}

const testing = std.testing;

test "every slot is hit where it's drawn, and a full screen fits in a frame's batch" {
    var game = try Game.init(testing.allocator, .{ 0, 0, 0 });
    defer game.deinit();
    for (0..Inventory.size) |_| _ = game.seat().inventory.add(.dirt, 64);
    for (std.enums.values(Game.Screen)) |screen| {
        for ([_]bool{ false, true, false, true }, 0..) |creative, n| {
            game.openScreen(screen);
            for (game.grid()) |*s| s.* = .of(.planks, 63);
            const layout = Layout.init(
                1600,
                900,
                screen,
                creative,
                if (n < 2) null else .{ .at = .{ 1, 0.5 } },
            );
            var buf: [Layout.max_entries]Layout.Entry = undefined;
            const all = layout.entries(&buf);
            for (all) |e| {
                const hit = layout.hitTest(e.x + 1, e.y + 1).?;
                try testing.expect(std.meta.eql(hit, e.ref));
                try testing.expect(e.x >= layout.x and e.y >= layout.y and e.x < layout.x + layout.w and e.y < layout.y + layout.h);
            }
            try testing.expectEqual(null, layout.hitTest(0, 0));

            var storage: [1 << 15]sprites.Vertex = undefined;
            var batch: Batch = .{ .vertices = &storage };
            game.seat().cursor = .of(.coal, 50);
            _ = build(&batch, 1600, 900, layout, &game, 800, 450);
            buildCursor(&batch, layout, &game, 800, 450);
            if (layout.figureRect()) |r| {
                try testing.expect(r.w > 0 and r.h > 0);
                try testing.expect(r.x + r.w <= 1600 and r.y + r.h <= 900);
            }
            try testing.expect(batch.len > 0 and batch.len < storage.len / 2);
        }
    }
}

test "a floating panel stays in the window, where it's dragged" {
    for ([_][2]f32{ .{ 0, 0 }, .{ 1, 1 }, .{ 0.3, 0.8 } }) |at| {
        const layout = Layout.init(1600, 900, .chest, false, .{ .at = at });
        try testing.expect(layout.x >= 0 and layout.y >= 0);
        try testing.expect(layout.x + layout.w <= 1600 and layout.y + layout.h <= 900);
        // dropped where it is, it stays
        const same = layout.placeAt(1600, 900, layout.x, layout.y);
        for (same, at) |a, b| try testing.expectApproxEqAbs(b, a, 0.01);
        // past the edge, it stops there
        try testing.expectEqual([2]f32{ 1, 0 }, layout.placeAt(1600, 900, 5000, -5000));
    }
}

test "a minimized panel is its title bar only, at the same place" {
    const open = Layout.init(1600, 900, .inventory, false, .{ .at = .{ 0.5, 0.5 } });
    const layout = Layout.init(1600, 900, .inventory, false, .{
        .at = .{ 0.5, 0.5 },
        .minimized = true,
    });
    try testing.expectEqual(open.titleBar().?, layout.titleBar().?);
    try testing.expectEqual(layout.titleBar().?.h, layout.h);
    try testing.expectEqual(null, layout.figureRect());
    var buf: [Layout.max_entries]Layout.Entry = undefined;
    const slot_at = open.entries(&buf)[0];
    try testing.expect(open.hitTest(slot_at.x + 1, slot_at.y + 1) != null);
    try testing.expectEqual(null, layout.hitTest(slot_at.x + 1, slot_at.y + 1));
    // in the middle of the window without a title bar when it doesn't float
    try testing.expectEqual(null, Layout.init(1600, 900, .inventory, false, null).titleBar());
}

test "clicking moves stacks" {
    var game = try Game.init(testing.allocator, .{ 0, 0, 0 });
    defer game.deinit();
    game.seat().inventory.slots[Inventory.hotbar] = .of(.log, 2);
    game.openScreen(.inventory);
    const layout = Layout.init(800, 600, .inventory, false, null);
    var buf: [Layout.max_entries]Layout.Entry = undefined;
    const all = layout.entries(&buf);
    const backpack_first = for (all) |e| {
        if (std.meta.eql(e.ref, SlotRef{ .inventory = Inventory.hotbar })) break e;
    } else unreachable;
    game.clickSlot(layout.hitTest(backpack_first.x + 2, backpack_first.y + 2).?, .left, false);
    try testing.expectEqual(Stack.of(.log, 2), game.seat().cursor);
}

test "the hovered stack is returned for its tooltip only when nothing is carried" {
    var game = try Game.init(testing.allocator, .{ 0, 0, 0 });
    defer game.deinit();
    game.seat().inventory.slots[0] = .of(.coal, 5);
    game.openScreen(.inventory);
    const layout = Layout.init(800, 600, .inventory, false, null);
    var buf: [Layout.max_entries]Layout.Entry = undefined;
    const first = for (layout.entries(&buf)) |e| {
        if (std.meta.eql(e.ref, SlotRef{ .inventory = 0 })) break e;
    } else unreachable;
    var storage: [1 << 15]sprites.Vertex = undefined;
    var batch: Batch = .{ .vertices = &storage };
    const mx = first.x + 2;
    const my = first.y + 2;
    try testing.expectEqual(Stack.of(.coal, 5), build(&batch, 800, 600, layout, &game, mx, my).?);
    try testing.expectEqual(null, build(&batch, 800, 600, layout, &game, 0, 0));
    game.seat().cursor = .of(.dirt, 1);
    try testing.expectEqual(null, build(&batch, 800, 600, layout, &game, mx, my));
}
