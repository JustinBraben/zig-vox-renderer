//! The inventory screen (E) and the crafting table's, built as sprites over the HUD:
//! the crafting grid and its result (or, in creative, a palette of every item), the
//! backpack, the hotbar, and the stack carried by the mouse. Sizes are in HUD units.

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
            .grid_width = screen.gridWidth(),
            .palette = palette,
        };
    }

    /// Top-left of a slot in pixels.
    pub const Entry = struct { ref: SlotRef, x: f32, y: f32 };

    pub const max_entries = Inventory.size + 9 + 1 + ItemId.all.len;

    /// Every slot on screen.
    pub fn entries(self: Layout, buf: *[max_entries]Entry) []Entry {
        var n: usize = 0;
        const u = self.u;
        const left = self.x + pad * u;
        var y = self.y + pad * u;
        if (self.palette) {
            for (ItemId.all, 0..) |id, i| {
                buf[n] = .{ .ref = .{ .palette = id }, .x = left + @as(f32, @floatFromInt(i % columns)) * slot * u, .y = y + @as(f32, @floatFromInt(i / columns)) * slot * u };
                n += 1;
            }
            y += palette_rows * slot * u;
        } else {
            // grid, a gap with the arrow, then the result, centered as a group and
            // vertically in a 3-slot-tall band
            const gw: f32 = @floatFromInt(self.grid_width);
            const group = (gw + 2) * slot * u;
            const gx = self.x + (self.w - group) / 2;
            const gy = y + (3 - gw) * slot * u / 2;
            for (0..self.grid_width * self.grid_width) |i| {
                buf[n] = .{ .ref = .{ .craft = i }, .x = gx + @as(f32, @floatFromInt(i % self.grid_width)) * slot * u, .y = gy + @as(f32, @floatFromInt(i / self.grid_width)) * slot * u };
                n += 1;
            }
            buf[n] = .{ .ref = .result, .x = gx + (gw + 1) * slot * u, .y = y + slot * u };
            n += 1;
            y += 3 * slot * u;
        }
        y += pad * u;
        for (Inventory.hotbar..Inventory.size) |i| {
            const k = i - Inventory.hotbar;
            buf[n] = .{ .ref = .{ .inventory = i }, .x = left + @as(f32, @floatFromInt(k % columns)) * slot * u, .y = y + @as(f32, @floatFromInt(k / columns)) * slot * u };
            n += 1;
        }
        y += (3 * slot + 4) * u;
        for (0..Inventory.hotbar) |i| {
            buf[n] = .{ .ref = .{ .inventory = i }, .x = left + @as(f32, @floatFromInt(i)) * slot * u, .y = y };
            n += 1;
        }
        return buf[0..n];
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
pub fn click(game: *Game, layout: Layout, x: f32, y: f32, button: Inventory.Button, shift: bool) void {
    const ref = layout.hitTest(x, y) orelse return;
    game.clickSlot(ref, button, shift);
}

/// Draws the open screen, with the mouse at (mx, my) pixels.
pub fn build(batch: *Batch, width: f32, height: f32, layout: Layout, game: *Game, mx: f32, my: f32) void {
    const u = layout.u;
    batch.rect(0, 0, width, height, no_texture, rgba(0, 0, 0, 110));
    batch.rect(layout.x, layout.y, layout.w, layout.h, no_texture, rgba(46, 46, 52, 235));
    hud.frame(batch, layout.x, layout.y, layout.w, layout.h, u, rgba(150, 150, 160, 255));

    const hovered = layout.hitTest(mx, my);
    const result = game.craftResult();
    var buf: [Layout.max_entries]Layout.Entry = undefined;
    for (layout.entries(&buf)) |e| {
        const hover = if (hovered) |h| std.meta.eql(h, e.ref) else false;
        const stack: Stack = switch (e.ref) {
            .inventory => |i| game.inventory.slots[i],
            .craft => |i| game.craft[i],
            .result => result orelse .{},
            .palette => |id| .of(id, 1),
        };
        hud.slotBox(batch, e.x, e.y, u, true, stack, hover);
        switch (e.ref) {
            .result => {
                arrow(batch, e.x - slot * u, e.y, u);
                hud.frame(batch, e.x, e.y, slot * u, slot * u, u, rgba(200, 200, 200, 255));
            },
            .inventory => |i| if (i == game.inventory.selected) hud.frame(batch, e.x, e.y, slot * u, slot * u, u, rgba(240, 240, 240, 255)),
            else => {},
        }
    }
    hud.stackIcon(batch, game.cursor, mx, my, u, true);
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
    var game = Game.init(testing.allocator, .{ 0, 0, 0 });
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
            build(&batch, 1600, 900, layout, &game, 800, 450);
            try testing.expect(batch.len > 0 and batch.len < storage.len / 2);
        }
    }
}

test "clicking moves stacks" {
    var game = Game.init(testing.allocator, .{ 0, 0, 0 });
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
