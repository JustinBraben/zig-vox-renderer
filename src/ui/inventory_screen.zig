//! The inventory screen (E), the crafting table's, the chest's and the furnace's, built
//! as sprites over the HUD: the crafting grid and its result (or, in creative, a palette
//! of every item; or the chest's slots; or the furnace's), the armor worn (in the
//! survival inventory), the backpack, the hotbar, and the stack carried by the mouse
//! (`buildCursor`, drawn last, over the player's figure from `figureRect`). Sizes are
//! in HUD units.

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
const palette_rows = (ItemId.all.len + columns - 1) / columns;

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

    pub fn init(width: f32, height: f32, screen: Game.Screen, creative: bool) Layout {
        const u = hud.unit(height);
        const palette = creative and screen == .inventory;
        const top_h: f32 = if (palette) palette_rows * slot else 3 * slot;
        const h = pad + top_h + pad + 3 * slot + 4 + slot + pad;
        return .{
            .u = u,
            .x = @floor((width - panel_w * u) / 2),
            .y = @floor(@max(0, (height - h * u) / 2)),
            .w = panel_w * u,
            .h = h * u,
            .screen = screen,
            .grid_width = screen.gridWidth(),
            .palette = palette,
        };
    }

    /// Where the player's figure stands on the inventory screen, in pixels: right of
    /// the crafting result in survival, beside the panel in creative (if there's room).
    pub fn figureRect(self: Layout) ?Rect {
        if (self.screen != .inventory) return null;
        const u = self.u;
        const h = 3 * slot * u;
        if (self.palette) {
            const w = 3 * slot * u;
            if (self.x < w + pad * u) return null;
            return .{
                .x = self.x - w - pad * u,
                .y = self.y + pad * u,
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
            .y = self.y + pad * u,
            .w = w,
            .h = h,
        };
    }

    /// Top-left of a slot in pixels.
    pub const Entry = struct { ref: SlotRef, x: f32, y: f32 };

    pub const max_entries = Inventory.size + @as(usize, @max(9 + 1, 4 + 1 + 4, ItemId.all.len, Containers.chest_size));

    /// Every slot on screen.
    pub fn entries(self: Layout, buf: *[max_entries]Entry) []Entry {
        var n: usize = 0;
        const u = self.u;
        const left = self.x + pad * u;
        var y = self.y + pad * u;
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

/// A mouse button pressed at (x, y) pixels.
pub fn click(
    game: *Game,
    layout: Layout,
    x: f32,
    y: f32,
    button: Inventory.Button,
    shift: bool,
) void {
    const ref = layout.hitTest(x, y) orelse return;
    game.clickSlot(ref, button, shift);
}

/// A rectangle in window pixels.
pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };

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
    batch.rect(0, 0, width, height, no_texture, rgba(0, 0, 0, 110));
    batch.rect(layout.x, layout.y, layout.w, layout.h, no_texture, rgba(46, 46, 52, 235));
    hud.frame(batch, layout.x, layout.y, layout.w, layout.h, u, rgba(150, 150, 160, 255));

    const hovered = layout.hitTest(mx, my);
    const result = game.craftResult();
    const container = game.containerSlots();
    var hovered_stack: ?Stack = null;
    var buf: [Layout.max_entries]Layout.Entry = undefined;
    for (layout.entries(&buf)) |e| {
        const hover = if (hovered) |h| std.meta.eql(h, e.ref) else false;
        const stack: Stack = switch (e.ref) {
            .inventory => |i| game.inventory.slots[i],
            .craft => |i| game.craft[i],
            .result => result orelse .{},
            .palette => |id| .of(id, 1),
            .container => |i| if (i < container.len) container[i] else .{},
            .armor => |i| game.inventory.armor[i],
        };
        hud.slotBox(batch, e.x, e.y, u, true, stack, hover);
        if (hover and stack.count > 0) hovered_stack = stack;
        switch (e.ref) {
            .result => {
                arrow(batch, e.x - slot * u, e.y, u);
                hud.frame(batch, e.x, e.y, slot * u, slot * u, u, rgba(200, 200, 200, 255));
            },
            .inventory => |i| if (i == game.inventory.selected) hud.frame(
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
        const top = layout.y + pad * u;
        const burn: f32 = if (furnace) |f| (if (f.burn_total > 0) f.burn_left / f.burn_total else 0) else 0;
        flame(batch, fx, top + slot * u, u, burn);
        const progress: f32 = if (furnace) |f| f.progress else 0;
        arrow(batch, fx + slot * u, top + slot * u, u);
        arrowFill(batch, fx + slot * u, top + slot * u, u, progress);
    }
    return if (game.cursor.count == 0) hovered_stack else null;
}

/// The stack carried by the mouse at (mx, my), over everything else on the screen.
pub fn buildCursor(batch: *Batch, layout: Layout, game: *const Game, mx: f32, my: f32) void {
    hud.stackIcon(batch, game.cursor, mx, my, layout.u, true);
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
    for (0..Inventory.size) |_| _ = game.inventory.add(.dirt, 64);
    for (std.enums.values(Game.Screen)) |screen| {
        for ([_]bool{ false, true }) |creative| {
            game.openScreen(screen);
            for (game.grid()) |*s| s.* = .of(.planks, 63);
            const layout = Layout.init(1600, 900, screen, creative);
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
            game.cursor = .of(.coal, 50);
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

test "clicking moves stacks" {
    var game = try Game.init(testing.allocator, .{ 0, 0, 0 });
    defer game.deinit();
    game.inventory.slots[Inventory.hotbar] = .of(.log, 2);
    game.openScreen(.inventory);
    const layout = Layout.init(800, 600, .inventory, false);
    var buf: [Layout.max_entries]Layout.Entry = undefined;
    const all = layout.entries(&buf);
    const backpack_first = for (all) |e| {
        if (std.meta.eql(e.ref, SlotRef{ .inventory = Inventory.hotbar })) break e;
    } else unreachable;
    click(&game, layout, backpack_first.x + 2, backpack_first.y + 2, .left, false);
    try testing.expectEqual(Stack.of(.log, 2), game.cursor);
}

test "the hovered stack is returned for its tooltip only when nothing is carried" {
    var game = try Game.init(testing.allocator, .{ 0, 0, 0 });
    defer game.deinit();
    game.inventory.slots[0] = .of(.coal, 5);
    game.openScreen(.inventory);
    const layout = Layout.init(800, 600, .inventory, false);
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
    game.cursor = .of(.dirt, 1);
    try testing.expectEqual(null, build(&batch, 800, 600, layout, &game, mx, my));
}
