//! Minecraft-format player skins (64×64 PNGs, or legacy 64×32 ones): where each body
//! part's faces are on the image, the base layer and the outer layer (hat, jacket,
//! sleeves, trousers). The outer layer is turned into small cubes, one per opaque
//! pixel, so it stands off the body ("3D skin layers"); see `Shell`.
//!
//! Figure-local space, in skin pixels: +X is the figure's right, +Y up, +Z the way it
//! faces; the feet are at y = 0 and the figure is 32 pixels tall.
//!
//! No GPU or image decoding here, so it's tested; `Texture.decodeRgba` decodes PNGs.

const std = @import("std");

/// Width and height of a skin in pixels.
pub const size = 64;
/// Pixels from the feet to the top of the head.
pub const height_px = 32;
/// Most skins at once: the default, the player's own, and one per other player
/// (`protocol.max_clients` plus the host), then what the villagers wear.
pub const slot_count = villager_slot + villager_clothes.len;
/// The first of the villagers' skins.
pub const villager_slot = 19;
/// The built-in skin, and the player's own.
pub const default_slot = 0;
pub const own_slot = 1;

/// Arm width: 4 pixels ("Steve") or 3 ("Alex").
pub const Model = enum { classic, slim };

pub const Part = enum { head, body, right_arm, left_arm, right_leg, left_leg };

/// In mesher order: +X (the figure's right side), -X, +Y, -Y, +Z (front), -Z.
pub const Face = enum(u3) { right, left, top, bottom, front, back };

/// A rectangle on the skin image, in pixels.
pub const Rect = struct { x: u8, y: u8, w: u8, h: u8 };

/// A part's box: its size (x, y, z), its lowest corner in figure-local pixels, the
/// point it turns about, and where its base and outer layers start on the image.
pub const Box = struct {
    dims: [3]u8,
    min: [3]i8,
    pivot: [3]f32,
    base: [2]u8,
    outer: [2]u8,

    /// Where `face` of the layer starting at `origin` is on the image.
    pub fn rect(self: Box, origin: [2]u8, face: Face) Rect {
        const w = self.dims[0];
        const h = self.dims[1];
        const d = self.dims[2];
        const u = origin[0];
        const v = origin[1];
        return switch (face) {
            .right => .{ .x = u, .y = v + d, .w = d, .h = h },
            .front => .{ .x = u + d, .y = v + d, .w = w, .h = h },
            .left => .{
                .x = u + d + w,
                .y = v + d,
                .w = d,
                .h = h,
            },
            .back => .{
                .x = u + 2 * d + w,
                .y = v + d,
                .w = w,
                .h = h,
            },
            .top => .{ .x = u + d, .y = v, .w = w, .h = d },
            .bottom => .{ .x = u + d + w, .y = v, .w = w, .h = d },
        };
    }

    /// The cell (in the box's own pixels, 0..dims) just outside `face` that texel
    /// (i, j) of the face's rectangle covers; one past the box on the face's side.
    pub fn shellCell(self: Box, face: Face, i: i32, j: i32) [3]i32 {
        const w: i32 = self.dims[0];
        const h: i32 = self.dims[1];
        const d: i32 = self.dims[2];
        return switch (face) {
            .right => .{ w, h - 1 - j, i },
            .left => .{ -1, h - 1 - j, d - 1 - i },
            .top => .{ w - 1 - i, h, j },
            .bottom => .{ w - 1 - i, -1, d - 1 - j },
            .front => .{ w - 1 - i, h - 1 - j, d },
            .back => .{ i, h - 1 - j, -1 },
        };
    }
};

pub fn box(part: Part, model: Model) Box {
    const arm: u8 = if (model == .slim) 3 else 4;
    const arm_i: i8 = @intCast(arm);
    return switch (part) {
        .head => .{
            .dims = .{ 8, 8, 8 },
            .min = .{ -4, 24, -4 },
            .pivot = .{ 0, 24, 0 },
            .base = .{ 0, 0 },
            .outer = .{ 32, 0 },
        },
        .body => .{
            .dims = .{ 8, 12, 4 },
            .min = .{ -4, 12, -2 },
            .pivot = .{ 0, 24, 0 },
            .base = .{ 16, 16 },
            .outer = .{ 16, 32 },
        },
        .right_arm => .{
            .dims = .{ arm, 12, 4 },
            .min = .{ 4, 12, -2 },
            .pivot = .{ 4 + @as(f32, @floatFromInt(arm)) / 2, 22, 0 },
            .base = .{ 40, 16 },
            .outer = .{ 40, 32 },
        },
        .left_arm => .{
            .dims = .{ arm, 12, 4 },
            .min = .{ -4 - arm_i, 12, -2 },
            .pivot = .{ -4 - @as(f32, @floatFromInt(arm)) / 2, 22, 0 },
            .base = .{ 32, 48 },
            .outer = .{ 48, 48 },
        },
        .right_leg => .{
            .dims = .{ 4, 12, 4 },
            .min = .{ 0, 0, -2 },
            .pivot = .{ 2, 12, 0 },
            .base = .{ 0, 16 },
            .outer = .{ 0, 32 },
        },
        .left_leg => .{
            .dims = .{ 4, 12, 4 },
            .min = .{ -4, 0, -2 },
            .pivot = .{ -2, 12, 0 },
            .base = .{ 16, 48 },
            .outer = .{ 0, 48 },
        },
    };
}

/// A skin's pixels, RGBA8 with R in the low byte (as `sprites.rgba`), rows top down.
pub const Skin = struct {
    pixels: [size * size]u32,
    model: Model,

    pub fn at(self: *const Skin, x: i32, y: i32) u32 {
        return self.pixels[@intCast(y * size + x)];
    }

    fn set(self: *Skin, x: i32, y: i32, color: u32) void {
        self.pixels[@intCast(y * size + x)] = color;
    }

    /// From decoded RGBA8 `bytes` (`width` × `height`, 64×64 or 64×32). A legacy 64×32
    /// skin gets its left arm and leg mirrored from the right ones, as Minecraft does.
    /// `model` overrides the arm width, otherwise told by the pixels.
    pub fn fromRgba(bytes: []const u8, width: u32, height: u32, model: ?Model) !Skin {
        if (width != size or (height != size and height != size / 2)) return error.NotASkin;
        if (bytes.len < @as(usize, width) * height * 4) return error.NotASkin;
        var skin: Skin = .{ .pixels = @splat(0), .model = .classic };
        for (0..@as(usize, width) * height) |i| {
            skin.pixels[i] = std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
        }
        const legacy = height == size / 2;
        if (legacy) {
            skin.mirrorLimb(.right_arm, .left_arm);
            skin.mirrorLimb(.right_leg, .left_leg);
            // old skins often filled the hat with an opaque color: then it's left out
            if (skin.layerOpaque(.head)) skin.clearOuter(.head);
        }
        skin.model = model orelse if (legacy) .classic else detectModel(&skin);
        skin.fillBase();
        return skin;
    }

    /// Slim skins leave the two columns past their 3-pixel arms' back clear.
    fn detectModel(skin: *const Skin) Model {
        return if (skin.at(54, 20) >> 24 == 0 and skin.at(55, 20) >> 24 == 0) .slim else .classic;
    }

    /// Copies the base layer of `from` into `to`'s, mirrored: left and right sides
    /// swap and every face is flipped sideways.
    fn mirrorLimb(skin: *Skin, from: Part, to: Part) void {
        const src = box(from, .classic);
        const dst = box(to, .classic);
        for (std.enums.values(Face)) |face| {
            const from_face: Face = switch (face) {
                .right => .left,
                .left => .right,
                else => face,
            };
            const s = src.rect(src.base, from_face);
            const d = dst.rect(dst.base, face);
            for (0..d.h) |y| for (0..d.w) |x| {
                const color = skin.at(@intCast(s.x + s.w - 1 - x), @intCast(s.y + y));
                skin.set(@intCast(d.x + x), @intCast(d.y + y), color);
            };
        }
    }

    fn layerOpaque(skin: *const Skin, part: Part) bool {
        const b = box(part, .classic);
        for (std.enums.values(Face)) |face| {
            const r = b.rect(b.outer, face);
            for (0..r.h) |y| for (0..r.w) |x| {
                if (skin.at(@intCast(r.x + x), @intCast(r.y + y)) >> 24 != 0xff) return false;
            };
        }
        return true;
    }

    fn clearOuter(skin: *Skin, part: Part) void {
        const b = box(part, .classic);
        for (std.enums.values(Face)) |face| {
            const r = b.rect(b.outer, face);
            for (0..r.h) |y| for (0..r.w) |x| skin.set(@intCast(r.x + x), @intCast(r.y + y), 0);
        }
    }

    /// The base layer is drawn solid, like Minecraft does: no holes in the body.
    fn fillBase(skin: *Skin) void {
        for (std.enums.values(Part)) |part| {
            const b = box(part, skin.model);
            for (std.enums.values(Face)) |face| {
                const r = b.rect(b.base, face);
                for (0..r.h) |y| for (0..r.w) |x| {
                    const px: i32 = @intCast(r.x + x);
                    const py: i32 = @intCast(r.y + y);
                    skin.set(px, py, skin.at(px, py) | 0xff00_0000);
                };
            }
        }
    }
};

/// One cube of the outer layer: its cell in the part's own pixels (the base box is
/// 0..dims; the layer is the cells one outside it), which of its faces show (bit
/// `@intFromEnum(Face)`), and its color.
pub const Voxel = struct {
    cell: [3]i8,
    faces: u8,
    color: u32,
};

/// Most outer-layer cubes a part can have: the cells around the largest box (the
/// body or head), with room to spare.
pub const max_part_voxels = 10 * 14 * 10;

/// The outer layer of a skin as cubes, per part; built once when the skin is set.
pub const Shell = struct {
    lens: [part_count]u16,
    storage: [part_count][max_part_voxels]Voxel,

    const part_count = std.enums.values(Part).len;

    /// Builds into `self` (large: keep it on the heap).
    pub fn build(self: *Shell, skin: *const Skin) void {
        for (std.enums.values(Part), 0..) |p, i| {
            self.lens[i] = @intCast(buildPart(skin, box(p, skin.model), &self.storage[i]));
        }
    }

    pub fn part(self: *const Shell, p: Part) []const Voxel {
        const i = @backingInt(p);
        return self.storage[i][0..self.lens[i]];
    }
};

/// Every skin in use, by slot, as the GPU's skin textures are to hold them (`dirty`
/// says which changed since they were uploaded), with their outer layers built.
/// Slot `default_slot` is the built-in skin, `own_slot` the player's; the rest are
/// lent to other players, but for the villagers' at the end. Large: keep it on the heap.
pub const Library = struct {
    skins: [slot_count]Skin,
    shells: [slot_count]Shell,
    /// who each lent slot is for (a key the caller picks, such as a player's id)
    owners: [slot_count]?u32,
    dirty: std.StaticBitSet(slot_count),

    pub fn init(self: *Library) void {
        self.owners = @splat(null);
        self.dirty = .empty;
        for (0..villager_slot) |slot| self.set(@intCast(slot), default());
        for (villager_clothes, villager_slot..) |clothes, slot| self.set(@intCast(slot), plain(clothes));
    }

    pub fn set(self: *Library, slot: u32, skin: Skin) void {
        self.skins[slot] = skin;
        self.shells[slot].build(&self.skins[slot]);
        self.dirty.set(slot);
    }

    /// The slot lent to `owner`, lending it a free one if it has none; null when all
    /// are taken.
    pub fn slotFor(self: *Library, owner: u32) ?u32 {
        for (self.owners, 0..) |o, slot| if (o == owner) return @intCast(slot);
        for (self.owners[own_slot + 1 .. villager_slot], own_slot + 1..) |*o, slot| if (o.* == null) {
            o.* = owner;
            return @intCast(slot);
        };
        return null;
    }

    /// Takes a lent slot back, and clears it.
    pub fn release(self: *Library, slot: u32) void {
        if (self.owners[slot] == null) return;
        self.owners[slot] = null;
        self.set(slot, default());
    }
};

/// The grid of cells around one box: one cell bigger than it on every side.
const Grid = struct {
    dims: [3]i32,
    cells: [max_part_voxels]u32 = @splat(0),

    fn index(self: *const Grid, c: [3]i32) ?usize {
        for (c, self.dims) |v, n| if (v < -1 or v > n) return null;
        const sx = self.dims[0] + 2;
        const sy = self.dims[1] + 2;
        return @intCast((c[2] + 1) * sx * sy + (c[1] + 1) * sx + (c[0] + 1));
    }

    fn get(self: *const Grid, c: [3]i32) u32 {
        return if (self.index(c)) |i| self.cells[i] else 0;
    }

    fn put(self: *Grid, c: [3]i32, color: u32) void {
        if (self.index(c)) |i| self.cells[i] = color;
    }

    fn inside(self: *const Grid, c: [3]i32) bool {
        for (c, self.dims) |v, n| if (v < 0 or v >= n) return false;
        return true;
    }

    /// How many axes `c` is outside the box on.
    fn outside(self: *const Grid, c: [3]i32) u32 {
        var n: u32 = 0;
        for (c, self.dims) |v, d| {
            if (v < 0 or v >= d) n += 1;
        }
        return n;
    }
};

const face_dirs = [6][3]i32{
    .{ 1, 0, 0 },
    .{ -1, 0, 0 },
    .{ 0, 1, 0 },
    .{ 0, -1, 0 },
    .{ 0, 0, 1 },
    .{ 0, 0, -1 },
};

/// Puts each opaque outer-layer pixel of `b` into its cell, closes the edges and
/// corners where both (or all three) faces around them are covered, and lists the
/// cubes with the faces that show: not those against another cube or the body.
fn buildPart(skin: *const Skin, b: Box, out: *[max_part_voxels]Voxel) usize {
    var grid: Grid = .{ .dims = .{ b.dims[0], b.dims[1], b.dims[2] } };
    for (std.enums.values(Face)) |face| {
        const r = b.rect(b.outer, face);
        for (0..r.h) |j| for (0..r.w) |i| {
            const color = skin.at(@intCast(r.x + i), @intCast(r.y + j));
            if (color >> 24 == 0) continue;
            grid.put(b.shellCell(face, @intCast(i), @intCast(j)), color);
        };
    }
    // edges (outside on two axes), then corners (on three): filled from neighbors on
    // the faces, so hair and hoods close round the corners
    for ([2]u32{ 2, 3 }) |want| {
        var z: i32 = -1;
        while (z <= grid.dims[2]) : (z += 1) {
            var y: i32 = -1;
            while (y <= grid.dims[1]) : (y += 1) {
                var x: i32 = -1;
                while (x <= grid.dims[0]) : (x += 1) {
                    const c = [3]i32{ x, y, z };
                    if (grid.outside(c) != want) continue;
                    var color: u32 = 0;
                    var all = true;
                    for (0..3) |axis| {
                        if (c[axis] >= 0 and c[axis] < grid.dims[axis]) continue;
                        // step back inside along this axis
                        var n = c;
                        n[axis] = if (c[axis] < 0) 0 else grid.dims[axis] - 1;
                        const neighbor = grid.get(n);
                        if (neighbor == 0) all = false else color = neighbor;
                    }
                    if (all) grid.put(c, color);
                }
            }
        }
    }

    var n: usize = 0;
    var z: i32 = -1;
    while (z <= grid.dims[2]) : (z += 1) {
        var y: i32 = -1;
        while (y <= grid.dims[1]) : (y += 1) {
            var x: i32 = -1;
            while (x <= grid.dims[0]) : (x += 1) {
                const c = [3]i32{ x, y, z };
                const color = grid.get(c);
                if (color == 0 or grid.inside(c)) continue;
                var faces: u8 = 0;
                for (face_dirs, 0..) |d, f| {
                    const next = [3]i32{ c[0] + d[0], c[1] + d[1], c[2] + d[2] };
                    if (grid.get(next) != 0 or grid.inside(next)) continue;
                    faces |= @as(u8, 1) << @intCast(f);
                }
                if (faces == 0) continue;
                out[n] = .{
                    .cell = .{ @intCast(x), @intCast(y), @intCast(z) },
                    .faces = faces,
                    .color = color | 0xff00_0000,
                };
                n += 1;
            }
        }
    }
    return n;
}

/// The colors of a plain skin.
const Clothes = struct {
    skin_tone: u32,
    shirt: u32,
    trousers: u32,
    hair: u32,
};

/// What villagers wear: earthy, so that players stand out among them.
const villager_clothes = [_]Clothes{
    .{
        .skin_tone = rgba(226, 184, 150),
        .shirt = rgba(150, 88, 52),
        .trousers = rgba(84, 66, 50),
        .hair = rgba(112, 62, 30),
    },
    .{
        .skin_tone = rgba(150, 104, 74),
        .shirt = rgba(104, 122, 66),
        .trousers = rgba(70, 60, 52),
        .hair = rgba(34, 26, 24),
    },
    .{
        .skin_tone = rgba(204, 154, 116),
        .shirt = rgba(182, 146, 78),
        .trousers = rgba(66, 74, 84),
        .hair = rgba(152, 146, 140),
    },
    .{
        .skin_tone = rgba(106, 72, 52),
        .shirt = rgba(140, 62, 58),
        .trousers = rgba(92, 80, 60),
        .hair = rgba(24, 20, 20),
    },
};

/// The slot of the skin that the villager `who` wears.
pub fn villagerSlot(who: u8) u32 {
    return villager_slot + @as(u32, @intCast(who % villager_clothes.len));
}

/// The built-in skin: plain clothes in the colors players had before skins.
pub fn default() Skin {
    return plain(.{
        .skin_tone = rgba(222, 178, 140),
        .shirt = rgba(52, 110, 190),
        .trousers = rgba(48, 52, 82),
        .hair = rgba(70, 48, 30),
    });
}

fn plain(clothes: Clothes) Skin {
    const skin_tone = clothes.skin_tone;
    const shirt = clothes.shirt;
    const trousers = clothes.trousers;
    const hair = clothes.hair;
    const eyes = rgba(30, 30, 40);
    var skin: Skin = .{ .pixels = @splat(0), .model = .classic };
    const colors = [_]struct { Part, u32 }{
        .{ .head, skin_tone },
        .{ .body, shirt },
        .{ .right_arm, shirt },
        .{ .left_arm, shirt },
        .{ .right_leg, trousers },
        .{ .left_leg, trousers },
    };
    for (colors) |entry| {
        const part, const color = entry;
        const b = box(part, .classic);
        for (std.enums.values(Face)) |face| {
            const r = b.rect(b.base, face);
            for (0..r.h) |y| for (0..r.w) |x| skin.set(@intCast(r.x + x), @intCast(r.y + y), color);
            // hands
            if (part == .right_arm or part == .left_arm) if (face != .top) {
                const from: usize = if (face == .bottom) 0 else r.h - 3;
                for (from..r.h) |y| for (0..r.w) |x| {
                    skin.set(@intCast(r.x + x), @intCast(r.y + y), skin_tone);
                };
            };
        }
    }
    // hair on top and round the back and sides, eyes in front
    const head = box(.head, .classic);
    for (std.enums.values(Face)) |face| {
        const r = head.rect(head.base, face);
        const rows: usize = switch (face) {
            .top => r.h,
            .bottom => 0,
            .front => 2,
            .back => 6,
            else => 3,
        };
        for (0..rows) |y| for (0..r.w) |x| skin.set(@intCast(r.x + x), @intCast(r.y + y), hair);
    }
    const front = head.rect(head.base, .front);
    for ([2]u8{ 1, 5 }) |x| {
        skin.set(front.x + x, front.y + 4, eyes);
        skin.set(front.x + x + 1, front.y + 4, eyes);
    }
    return skin;
}

fn rgba(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | @as(u32, g) << 8 | @as(u32, b) << 16 | 0xff00_0000;
}

/// Whether `png` starts like a PNG of a skin's size: 64×64 or 64×32. Doesn't decode it.
pub fn looksLikeSkin(png: []const u8) bool {
    const signature = "\x89PNG\r\n\x1a\n";
    if (png.len < 24 or !std.mem.eql(u8, png[0..8], signature)) return false;
    if (!std.mem.eql(u8, png[12..16], "IHDR")) return false;
    const w = std.mem.readInt(u32, png[16..20], .big);
    const h = std.mem.readInt(u32, png[20..24], .big);
    return w == size and (h == size or h == size / 2);
}

/// The model a skin's file name asks for: a name ending in `-slim` or `-classic`
/// (before `.png`).
pub fn modelFromName(name: []const u8) ?Model {
    const stem = if (std.mem.endsWith(u8, name, ".png")) name[0 .. name.len - 4] else name;
    if (std.mem.endsWith(u8, stem, "-slim")) return .slim;
    if (std.mem.endsWith(u8, stem, "-classic")) return .classic;
    return null;
}

const testing = std.testing;

test "every face's rectangle is on the image, base and outer layers apart" {
    for ([2]Model{ .classic, .slim }) |model| {
        for (std.enums.values(Part)) |part| {
            const b = box(part, model);
            for (std.enums.values(Face)) |face| for ([2][2]u8{ b.base, b.outer }) |origin| {
                const r = b.rect(origin, face);
                try testing.expect(r.x + r.w <= size and r.y + r.h <= size);
            };
        }
    }
    // the head's front is at (8, 8), its hat's at (40, 8); the right arm's front at (44, 20)
    const head = box(.head, .classic);
    try testing.expectEqual(Rect{ .x = 8, .y = 8, .w = 8, .h = 8 }, head.rect(head.base, .front));
    try testing.expectEqual(Rect{ .x = 40, .y = 8, .w = 8, .h = 8 }, head.rect(head.outer, .front));
    const arm = box(.right_arm, .classic);
    try testing.expectEqual(Rect{ .x = 44, .y = 20, .w = 4, .h = 12 }, arm.rect(arm.base, .front));
    // the parts stack up to 32 pixels, the arms beside the body
    try testing.expectEqual(height_px, @as(i32, head.min[1]) + head.dims[1]);
    try testing.expectEqual(4, box(.right_arm, .slim).min[0]);
    try testing.expectEqual(-7, box(.left_arm, .slim).min[0]);
}

fn testRgba(height: u32, fill: fn (x: u32, y: u32) u32) [size * size * 4]u8 {
    var bytes: [size * size * 4]u8 = @splat(0);
    for (0..height) |y| for (0..size) |x| {
        const color = fill(@intCast(x), @intCast(y));
        std.mem.writeInt(u32, bytes[(y * size + x) * 4 ..][0..4], color, .little);
    };
    return bytes;
}

test "slim arms are told by the clear columns past them, or by the file name" {
    const Fill = struct {
        fn slim(x: u32, y: u32) u32 {
            return if (x >= 54 and x < 56 and y >= 16 and y < 32) 0 else 0xff80_8080;
        }
        fn classic(_: u32, _: u32) u32 {
            return 0xff80_8080;
        }
    };
    const slim = testRgba(size, Fill.slim);
    try testing.expectEqual(.slim, (try Skin.fromRgba(&slim, size, size, null)).model);
    const classic = testRgba(size, Fill.classic);
    try testing.expectEqual(.classic, (try Skin.fromRgba(&classic, size, size, null)).model);
    try testing.expectEqual(.classic, (try Skin.fromRgba(&slim, size, size, .classic)).model);
    try testing.expectEqual(.slim, modelFromName("alex-slim.png").?);
    try testing.expectEqual(null, modelFromName("neku-sakuraba.png"));
    try testing.expectError(error.NotASkin, Skin.fromRgba(&classic, 32, 32, null));
}

test "a legacy 64x32 skin gets its left limbs mirrored from the right ones" {
    const Fill = struct {
        // every pixel's color says where it is
        fn coords(x: u32, y: u32) u32 {
            return 0xff00_0000 | x | y << 8;
        }
    };
    const bytes = testRgba(size / 2, Fill.coords);
    const skin = try Skin.fromRgba(&bytes, size, size / 2, null);
    const right = box(.right_arm, .classic);
    const left = box(.left_arm, .classic);
    // the left arm's front is the right arm's, flipped sideways
    const rf = right.rect(right.base, .front);
    const lf = left.rect(left.base, .front);
    try testing.expectEqual(skin.at(rf.x + rf.w - 1, rf.y), skin.at(lf.x, lf.y));
    // its outer side (-X) is the right arm's outer side (+X), flipped
    const rs = right.rect(right.base, .right);
    const ls = left.rect(left.base, .left);
    try testing.expectEqual(skin.at(rs.x + rs.w - 1, rs.y + 3), skin.at(ls.x, ls.y + 3));
    // the hat was opaque everywhere, so it's gone
    const hat = box(.head, .classic).rect(box(.head, .classic).outer, .front);
    try testing.expectEqual(0, skin.at(hat.x, hat.y));
}

test "the outer layer's cubes show only their open faces" {
    var skin: Skin = default();
    // a hat that covers only the head's front, all 8×8
    const head = box(.head, .classic);
    const front = head.rect(head.outer, .front);
    for (0..8) |y| for (0..8) |x| skin.set(
        front.x + @as(u8, @intCast(x)),
        front.y + @as(u8, @intCast(y)),
        0xff00_00ff,
    );
    const shell = try testing.allocator.create(Shell);
    defer testing.allocator.destroy(shell);
    shell.build(&skin);
    const voxels = shell.part(.head);
    try testing.expectEqual(64, voxels.len);
    var shown: usize = 0;
    for (voxels) |v| {
        try testing.expectEqual(8, v.cell[2]);
        // never the face against the head
        try testing.expect(v.faces & (1 << @backingInt(Face.back)) == 0);
        shown += @popCount(v.faces);
    }
    // the front of every cube, and the rim round the sides: 64 + 4 * 8
    try testing.expectEqual(64 + 4 * 8, shown);
    // the default skin has no outer layer
    try testing.expectEqual(0, shell.part(.body).len);

    // the top too: the edge between them closes
    const top = head.rect(head.outer, .top);
    for (0..8) |x| skin.set(top.x + @as(u8, @intCast(x)), top.y + 7, 0xff00_ff00);
    shell.build(&skin);
    try testing.expectEqual(64 + 8 + 8, shell.part(.head).len);
}

test "slots are lent to owners, kept, and taken back" {
    const lib = try testing.allocator.create(Library);
    defer testing.allocator.destroy(lib);
    lib.init();
    try testing.expectEqual(slot_count, lib.dirty.count());
    lib.dirty = .empty;
    const a = lib.slotFor(7).?;
    try testing.expect(a > own_slot);
    try testing.expectEqual(a, lib.slotFor(7).?);
    const b = lib.slotFor(8).?;
    try testing.expect(a != b);
    lib.release(a);
    try testing.expect(lib.dirty.isSet(a));
    try testing.expectEqual(a, lib.slotFor(9).?);
    // two are lent; the rest past `own_slot` can be
    var more: u32 = 0;
    while (lib.slotFor(100 + more) != null) more += 1;
    try testing.expectEqual(villager_slot - own_slot - 1 - 2, more);
}

test "a PNG header of a skin's size is recognized" {
    var png: [24]u8 = undefined;
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    @memcpy(png[8..12], &[4]u8{ 0, 0, 0, 13 });
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 64, .big);
    std.mem.writeInt(u32, png[20..24], 32, .big);
    try testing.expect(looksLikeSkin(&png));
    std.mem.writeInt(u32, png[20..24], 128, .big);
    try testing.expect(!looksLikeSkin(&png));
    try testing.expect(!looksLikeSkin("not a png at all, really not"));
}
