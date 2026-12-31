//! Crops: seeds planted on soil, which grow until they can be harvested. Each is an entity
//! (entities.zig) with a `Crop`, found by its block as settlements and beds are, and kept
//! with them (Settlements.zig).
//!
//! They grow wherever they are; one out of sight looks the part once it's back. On a
//! settlement's land, a harvest leaves the patch bare for its farmers to plant again
//! (Farmer.zig). Digging up what isn't ripe, or the ground under it, ends the patch.

const std = @import("std");
const BlockId = @import("../world.zig").BlockId;
const Settlements = @import("Settlements.zig");
const entities = @import("entities.zig");
const Registry = entities.Registry;

pub const Crop = struct {
    cell: [3]i32,
    /// seconds since it was planted
    age: f32 = 0,
    /// harvested, and not planted again yet
    bare: bool = false,

    /// Whether it is there to harvest.
    pub fn ripe(self: Crop) bool {
        return !self.bare and self.age >= ripeAge(self.cell);
    }

    /// The block it is by now, unless it's bare.
    pub fn block(self: Crop) BlockId {
        const grown = self.age / ripeAge(self.cell);
        return if (grown >= 1) .ripe_wheat else if (grown >= young) .young_wheat else .wheat_seeds;
    }
};

/// seconds they take to ripen, give or take `spread` of it, so that not all of a field
/// turns at once
const ripe_seconds = 480.0;
const spread = 0.2;
/// how far along seeds become young wheat
const young = 0.4;
/// seconds between looks at them
const interval = 1.0;

fn ripeAge(cell: [3]i32) f32 {
    const part: f32 = @floatFromInt(std.hash.Wyhash.hash(0, std.mem.asBytes(&cell)) % 1000);
    return ripe_seconds * (1 - spread + 2 * spread * part / 1000);
}

/// The crop that the block `id`, put at `cell`, is; null when it's none.
pub fn planted(cell: [3]i32, id: BlockId) ?Crop {
    return switch (id) {
        .wheat_seeds => .{ .cell = cell },
        .young_wheat => .{ .cell = cell, .age = ripeAge(cell) * young },
        .ripe_wheat => .{ .cell = cell, .age = ripeAge(cell) },
        else => null,
    };
}

/// Lets `dt` seconds pass for every crop, and forgets those whose place is taken.
/// `world` as for `Game.tick`.
pub fn step(settlements: *Settlements, registry: *Registry, world: anytype, dt: f64) !void {
    settlements.grow_timer += dt;
    if (settlements.grow_timer < interval) return;
    const seconds: f32 = @floatCast(settlements.grow_timer);
    settlements.grow_timer = 0;
    var it = registry.view(.{Crop});
    while (it.next()) |e| {
        const crop = it.get(Crop, e);
        const cell = crop.cell;
        if (!crop.bare) crop.age += seconds;
        const there = world.getBlock(cell[0], cell[1], cell[2]) orelse continue;
        const stays = if (crop.bare)
            !there.isSolid() and there != .water and soilUnder(world, cell) and
                Settlements.around(registry, cell) != null
        else
            planted(cell, there) != null;
        if (!stays) {
            settlements.remove(registry, cell);
        } else if (!crop.bare and there != crop.block()) {
            try world.setBlock(cell[0], cell[1], cell[2], crop.block());
        }
    }
}

/// Whether plants can stand at `cell`.
pub fn soilUnder(world: anytype, cell: [3]i32) bool {
    const below = world.getBlock(cell[0], cell[1] - 1, cell[2]) orelse return false;
    return below == .grass or below == .dirt;
}

const testing = std.testing;
const Game = @import("Game.zig");
const TestWorld = Game.TestWorld;

test "seeds grow until they are ripe, and are gone with their block" {
    var world: TestWorld = .{};
    defer world.deinit();
    var game = try Game.init(testing.allocator, .{ 0.5, 0, 0.5 });
    defer game.deinit();
    const cell = [3]i32{ 4, 0, 4 };
    try world.setBlock(4, -1, 4, .dirt);
    try world.setBlock(4, 0, 4, .wheat_seeds);
    try game.settlements.placed(&game.registry, cell, .wheat_seeds);
    var seen: [3]bool = @splat(false);
    for (0..@intFromFloat(ripe_seconds * (1 + spread) + 2)) |_| {
        try step(&game.settlements, &game.registry, &world, 1);
        switch (world.getBlock(4, 0, 4).?) {
            .wheat_seeds => seen[0] = true,
            .young_wheat => seen[1] = true,
            .ripe_wheat => seen[2] = true,
            else => return error.NoCrop,
        }
    }
    try testing.expectEqual([3]bool{ true, true, true }, seen);
    try testing.expect(game.registry.storageConst(Crop).values.items[0].ripe());

    try world.setBlock(4, 0, 4, .stone);
    try step(&game.settlements, &game.registry, &world, 1);
    try testing.expectEqual(0, game.registry.len(Crop));
}
