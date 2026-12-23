//! The player's inventory: `size` slots of stacked items. The first `hotbar` of them
//! are the hotbar, one of which is selected; the rest are the backpack, only reached
//! through the inventory screen. Armor is worn in four more slots of its own.

const std = @import("std");
const item = @import("item.zig");
const ItemId = item.ItemId;
const Stack = item.Stack;
const BlockId = @import("../world.zig").BlockId;

const Inventory = @This();

pub const size = 36;
pub const hotbar = 9;

slots: [size]Stack = @splat(.{}),
/// worn armor, by `Armor.Piece`
armor: [4]Stack = @splat(.{}),
/// in 0..hotbar
selected: usize = 0,

pub const Button = enum { left, right };

/// Adds `count` of `id`; returns how many didn't fit.
pub fn add(self: *Inventory, id: ItemId, count: u8) u8 {
    return self.addStack(.of(id, count));
}

/// Adds `stack`, topping up stacks of the same item first, then filling empty slots
/// from the left (the hotbar first). Returns how many didn't fit.
pub fn addStack(self: *Inventory, stack: Stack) u8 {
    return addTo(self.slots[0..], stack);
}

/// `addStack` into `slots` only.
pub fn addTo(slots: []Stack, stack: Stack) u8 {
    var left = stack.count;
    if (left == 0) return 0;
    if (stack.item.maxStack() > 1) {
        for (slots) |*slot| {
            if (left == 0) break;
            if (slot.count == 0 or slot.item != stack.item) continue;
            const n = @min(left, slot.roomFor(stack.item));
            slot.count += n;
            left -= n;
        }
    }
    for (slots) |*slot| {
        if (left == 0) break;
        if (slot.count != 0) continue;
        const n = @min(left, stack.item.maxStack());
        slot.* = .{
            .item = stack.item,
            .count = n,
            .durability = stack.durability,
        };
        left -= n;
    }
    return left;
}

/// The item in the selected slot, if any.
pub fn held(self: *const Inventory) ?ItemId {
    const slot = self.slots[self.selected];
    return if (slot.count > 0) slot.item else null;
}

pub fn selectedSlot(self: *Inventory) *Stack {
    return &self.slots[self.selected];
}

/// Removes one from the selected slot and returns it, or null when it's empty.
pub fn takeOne(self: *Inventory) ?ItemId {
    const id = self.held() orelse return null;
    const slot = self.selectedSlot();
    slot.count -= 1;
    if (slot.count == 0) slot.* = .{};
    return id;
}

/// How many of `id` are carried, in all the slots.
pub fn countOf(self: *const Inventory, id: ItemId) u32 {
    var total: u32 = 0;
    for (self.slots) |slot| {
        if (slot.count > 0 and slot.item == id) total += slot.count;
    }
    return total;
}

/// Removes one of `id` from any slot; false when there is none.
pub fn takeOneOf(self: *Inventory, id: ItemId) bool {
    for (&self.slots) |*slot| {
        if (slot.count == 0 or slot.item != id) continue;
        slot.count -= 1;
        if (slot.count == 0) slot.* = .{};
        return true;
    }
    return false;
}

/// Selects the next (`delta` > 0) or previous hotbar slot, wrapping around.
pub fn scroll(self: *Inventory, delta: i32) void {
    self.selected = @intCast(@mod(@as(i32, @intCast(self.selected)) + delta, hotbar));
}

/// Creative mode's pick block: selects `id` if the hotbar has it, otherwise puts one in
/// the selected slot.
pub fn pick(self: *Inventory, id: ItemId) void {
    for (self.slots[0..hotbar], 0..) |slot, i| {
        if (slot.count > 0 and slot.item == id) {
            self.selected = i;
            return;
        }
    }
    self.slots[self.selected] = .of(id, 1);
}

/// Puts a block from the palette (`BlockId.placeable`) that the hotbar doesn't have yet
/// into every empty hotbar slot, so creative mode has something to build with.
pub fn fillEmpty(self: *Inventory) void {
    var next: usize = 0;
    for (self.slots[0..hotbar]) |*slot| {
        if (slot.count > 0) continue;
        while (next < BlockId.placeable.len and self.inHotbar(.fromBlock(BlockId.placeable[next]))) next += 1;
        if (next == BlockId.placeable.len) return;
        slot.* = .of(.fromBlock(BlockId.placeable[next]), 1);
    }
}

fn inHotbar(self: *const Inventory, id: ItemId) bool {
    for (self.slots[0..hotbar]) |slot| {
        if (slot.count > 0 and slot.item == id) return true;
    }
    return false;
}

/// Total armor points of what's worn.
pub fn armorPoints(self: *const Inventory) u8 {
    var points: u8 = 0;
    for (self.armor) |s| {
        if (s.count == 0) continue;
        if (s.item.armor()) |a| points += a.points();
    }
    return points;
}

/// What a hit of `damage` does through the armor worn, each armor point taking 4% off
/// (rounded, and never below 1); every piece worn takes one use, and breaks when it's
/// worn out.
pub fn absorb(self: *Inventory, damage: u32) u32 {
    if (damage == 0) return 0;
    const points = self.armorPoints();
    for (&self.armor) |*s| {
        if (s.count == 0) continue;
        s.durability -|= 1;
        if (s.durability == 0) s.* = .{};
    }
    return @max(1, (damage * (25 - @as(u32, points)) + 12) / 25);
}

/// Whether `stack` may go into armor slot `i`.
pub fn fitsArmor(stack: Stack, i: usize) bool {
    const a = stack.item.armor() orelse return false;
    return stack.count > 0 and @backingInt(a.piece) == i;
}

/// Puts on the armor in inventory slot `i` when its armor slot is empty. Returns
/// whether it did.
pub fn wear(self: *Inventory, i: usize) bool {
    const stack = self.slots[i];
    const a = stack.item.armor() orelse return false;
    if (stack.count == 0) return false;
    const slot = &self.armor[@backingInt(a.piece)];
    if (slot.count > 0) return false;
    slot.* = stack;
    self.slots[i] = .{};
    return true;
}

/// Empties slots holding something unknown (from a damaged save) and keeps counts,
/// durability and the selection in range.
pub fn sanitize(self: *Inventory) void {
    for (&self.slots) |*slot| slot.* = sanitized(slot.*);
    for (&self.armor, 0..) |*slot, i| {
        slot.* = sanitized(slot.*);
        if (slot.count > 0 and !fitsArmor(slot.*, i)) slot.* = .{};
    }
    self.selected = @min(self.selected, hotbar - 1);
}

pub fn sanitized(stack: Stack) Stack {
    if (stack.count == 0 or !stack.item.isNamed()) return .{};
    var out = stack;
    out.count = @min(out.count, out.item.maxStack());
    if (out.item.maxDurability()) |full| {
        out.durability = std.math.clamp(out.durability, 1, full);
    } else {
        out.durability = 0;
    }
    return out;
}

/// A click on `slot` with `cursor` the stack carried by the mouse. Left: pick the stack
/// up, put the carried one down, add onto the same item or swap. Right: pick half of it
/// up, or put one of the carried stack down.
pub fn click(slot: *Stack, cursor: *Stack, button: Button) void {
    if (cursor.count == 0) {
        if (slot.count == 0) return;
        const n = switch (button) {
            .left => slot.count,
            .right => slot.count - slot.count / 2,
        };
        cursor.* = slot.*;
        cursor.count = n;
        slot.count -= n;
        if (slot.count == 0) slot.* = .{};
        return;
    }
    const room = slot.roomFor(cursor.item);
    if (room > 0) {
        const n = switch (button) {
            .left => @min(room, cursor.count),
            .right => 1,
        };
        slot.* = .{
            .item = cursor.item,
            .count = slot.count + n,
            .durability = cursor.durability,
        };
        cursor.count -= n;
        if (cursor.count == 0) cursor.* = .{};
    } else if (slot.item != cursor.item or slot.item.maxStack() == 1) {
        std.mem.swap(Stack, slot, cursor);
    }
}

/// Shift-click: moves slot `i` between the hotbar and the backpack, as much as fits.
pub fn quickMove(self: *Inventory, i: usize) void {
    const stack = self.slots[i];
    if (stack.count == 0) return;
    const to = if (i < hotbar) self.slots[hotbar..] else self.slots[0..hotbar];
    const left = addTo(to, stack);
    self.slots[i].count = left;
    if (left == 0) self.slots[i] = .{};
}

const testing = std.testing;

test "adds onto existing stacks before empty slots, up to a full stack" {
    var inv: Inventory = .{};
    inv.slots[3] = .of(.dirt, 60);
    try testing.expectEqual(0, inv.add(.dirt, 10));
    try testing.expectEqual(Stack.of(.dirt, 64), inv.slots[3]);
    try testing.expectEqual(Stack.of(.dirt, 6), inv.slots[0]);

    try testing.expectEqual(0, inv.add(.stone, 1));
    try testing.expectEqual(Stack.of(.stone, 1), inv.slots[1]);
}

test "fills the hotbar, then the backpack, and returns what doesn't fit" {
    var inv: Inventory = .{};
    for (0..hotbar) |_| try testing.expectEqual(0, inv.add(.sand, 64));
    try testing.expectEqual(0, inv.add(.dirt, 3));
    try testing.expectEqual(Stack.of(.dirt, 3), inv.slots[hotbar]);
    for (0..size - hotbar - 1) |_| try testing.expectEqual(0, inv.add(.sand, 64));
    try testing.expectEqual(5, inv.add(.sand, 5));
    try testing.expectEqual(0, inv.add(.dirt, 3));
    try testing.expectEqual(1, inv.add(.coal, 1));
}

test "tools don't stack and keep their wear" {
    var inv: Inventory = .{};
    var worn = Stack.of(.stone_pickaxe, 1);
    worn.durability = 7;
    try testing.expectEqual(0, inv.addStack(worn));
    try testing.expectEqual(0, inv.add(.stone_pickaxe, 1));
    try testing.expectEqual(worn, inv.slots[0]);
    try testing.expectEqual(Stack.of(.stone_pickaxe, 1), inv.slots[1]);
    try testing.expectEqual(0, inv.add(.stone_pickaxe, 2));
    try testing.expectEqual(1, inv.slots[2].count);
    try testing.expectEqual(1, inv.slots[3].count);
}

test "taking the last one empties the slot" {
    var inv: Inventory = .{};
    _ = inv.add(.planks, 2);
    try testing.expectEqual(ItemId.planks, inv.takeOne().?);
    try testing.expectEqual(ItemId.planks, inv.takeOne().?);
    try testing.expectEqual(null, inv.takeOne());
    try testing.expectEqual(Stack{}, inv.slots[0]);
}

test "scrolling wraps within the hotbar, picking selects or replaces" {
    var inv: Inventory = .{};
    inv.scroll(-1);
    try testing.expectEqual(hotbar - 1, inv.selected);
    inv.scroll(1);
    try testing.expectEqual(0, inv.selected);

    _ = inv.add(.dirt, 1);
    _ = inv.add(.stone, 1);
    inv.selected = 4;
    inv.pick(.stone);
    try testing.expectEqual(1, inv.selected);
    inv.pick(.glass);
    try testing.expectEqual(Stack.of(.glass, 1), inv.slots[1]);
}

test "fills empty hotbar slots with blocks it doesn't have" {
    var inv: Inventory = .{};
    inv.slots[2] = .of(.grass, 5);
    inv.fillEmpty();
    for (inv.slots[0..hotbar], 0..) |slot, i| {
        try testing.expect(slot.count > 0 and slot.item.block() != null);
        for (inv.slots[i + 1 .. hotbar]) |other| try testing.expect(other.item != slot.item);
    }
    try testing.expectEqual(5, inv.slots[2].count);
    try testing.expectEqual(0, inv.slots[hotbar].count);
}

test "sanitize drops unknown items and clamps" {
    var inv: Inventory = .{};
    inv.slots[0] = .{ .item = @fromBackingInt(@intCast(4000)), .count = 3 };
    inv.slots[1] = .{
        .item = .dirt,
        .count = 200,
        .durability = 9,
    };
    inv.slots[2] = .{
        .item = .iron_axe,
        .count = 5,
        .durability = 9999,
    };
    inv.selected = 20;
    inv.sanitize();
    try testing.expectEqual(Stack{}, inv.slots[0]);
    try testing.expectEqual(Stack.of(.dirt, 64), inv.slots[1]);
    try testing.expectEqual(Stack.of(.iron_axe, 1), inv.slots[2]);
    try testing.expectEqual(hotbar - 1, inv.selected);
}

test "clicks: pick up, put down, merge, swap, split, one at a time" {
    var slot = Stack.of(.dirt, 10);
    var cursor: Stack = .{};
    click(&slot, &cursor, .right);
    try testing.expectEqual(Stack.of(.dirt, 5), cursor);
    try testing.expectEqual(Stack.of(.dirt, 5), slot);
    click(&slot, &cursor, .left);
    try testing.expectEqual(Stack.of(.dirt, 10), slot);
    try testing.expectEqual(Stack{}, cursor);
    click(&slot, &cursor, .left);
    try testing.expectEqual(Stack.of(.dirt, 10), cursor);
    try testing.expectEqual(Stack{}, slot);
    click(&slot, &cursor, .right);
    try testing.expectEqual(Stack.of(.dirt, 1), slot);
    try testing.expectEqual(Stack.of(.dirt, 9), cursor);

    var other = Stack.of(.coal, 2);
    click(&other, &cursor, .left);
    try testing.expectEqual(Stack.of(.dirt, 9), other);
    try testing.expectEqual(Stack.of(.coal, 2), cursor);
    // one at a time onto a different item swaps too
    click(&slot, &cursor, .right);
    try testing.expectEqual(Stack.of(.coal, 2), slot);

    var full = Stack.of(.sand, 60);
    var more = Stack.of(.sand, 10);
    click(&full, &more, .left);
    try testing.expectEqual(64, full.count);
    try testing.expectEqual(Stack.of(.sand, 6), more);
}

test "shift-click moves between the hotbar and the backpack" {
    var inv: Inventory = .{};
    inv.slots[0] = .of(.coal, 10);
    inv.slots[hotbar + 4] = .of(.coal, 60);
    inv.quickMove(0);
    try testing.expectEqual(Stack{}, inv.slots[0]);
    try testing.expectEqual(Stack.of(.coal, 64), inv.slots[hotbar + 4]);
    try testing.expectEqual(Stack.of(.coal, 6), inv.slots[hotbar]);
    inv.quickMove(hotbar + 4);
    try testing.expectEqual(Stack.of(.coal, 64), inv.slots[0]);
}
