//! Face-culled chunk meshing with per-vertex ambient occlusion and smooth lighting.
//!
//! Input is a padded (32+2)³ block volume and its light: the chunk plus a one-block
//! border from its neighbors, so faces, AO and light at chunk edges are correct. Output is one
//! 12-byte `Quad` per visible face, which voxel.vert turns into its 4 corners (drawn with a
//! shared `0,1,2, 2,3,0` index pattern), split into the solid mesh (opaque and cutout
//! blocks) and the translucent one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Chunk = @import("Chunk.zig");
const Tile = @import("block.zig").Tile;
const BlockId = @import("block.zig").BlockId;
const stalk_width = @import("block.zig").stalk_width;

pub const padded_size = Chunk.size + 2;
pub const Padded = [padded_size * padded_size * padded_size]BlockId;
/// Packed light levels (see light.zig) of a padded volume.
pub const PaddedLight = [padded_size * padded_size * padded_size]u8;

pub const Options = struct {
    /// mesh leaves as opaque blocks: no faces between them, and their gaps drawn dark
    /// instead of see-through
    fast_leaves: bool = false,
};

/// Index into a padded volume; coordinates are chunk-local + 1 (0..33).
pub fn paddedIndex(x: usize, y: usize, z: usize) usize {
    return x + z * padded_size + y * padded_size * padded_size;
}

/// One visible face in 12 bytes. voxel.vert builds its 4 corners from it: corner
/// `gl_VertexIndex % 4` of quad `gl_VertexIndex / 4`.
///   words[0]: x:6 y:6 z:6 face:3 rotate:1 back:1 solid:1 block:8
///     x, y, z: the block the face belongs to (chunk-local 0..31; cells for distant terrain)
///     face: as `faces` (0..5), or one of a plant's diagonals (`plant_faces`)
///     rotate: the corners start at the second, so the quad's diagonal runs the other way
///     back: the corners run backwards (a plant's back side)
///     solid: fill the texture's gaps instead of cutting them out
///     block: picks the color and texture layer, `materials[block][face]` (face 0 for plants)
///   words[1]: per corner (in `corner_uv` order) 8 bits: sky light:4 (the high bits) and
///     block light:4, as light.zig packs them
///   words[2]: per corner ao:2 (0 = enclosed, 3 = open); then size u:6 v:6, the face's size
///     along its `u` and `v` (1 for a block's face; more for distant terrain's runs and
///     cliffs); flat:1, the block's color with no texture (distant terrain); thin:1, pulled
///     in to `stalk_width` around the block's middle, but for its height
pub const Quad = extern struct {
    words: [3]u32,

    pub const Fields = struct {
        pos: [3]u32,
        face: u32,
        rotate: bool = false,
        back: bool = false,
        solid: bool = false,
        block: BlockId,
        /// per corner, as light.zig packs it
        light: [4]u8 = .{ 0, 0, 0, 0 },
        ao: [4]u2 = .{ 3, 3, 3, 3 },
        size: [2]u32 = .{ 1, 1 },
        flat: bool = false,
        thin: bool = false,
    };

    pub fn init(f: Fields) Quad {
        var light: u32 = 0;
        var ao_bits: u32 = 0;
        for (f.light, f.ao, 0..) |l, a, ci| {
            light |= @as(u32, l) << @intCast(8 * ci);
            ao_bits |= @as(u32, a) << @intCast(2 * ci);
        }
        return .{ .words = .{
            f.pos[0] | f.pos[1] << 6 | f.pos[2] << 12 | f.face << face_shift |
                @as(u32, @intFromBool(f.rotate)) << rotate_shift |
                @as(u32, @intFromBool(f.back)) << back_shift |
                @as(u32, @intFromBool(f.solid)) << solid_shift |
                @as(u32, @backingInt(f.block)) << block_shift,
            light,
            ao_bits | (f.size[0] & 63) << size_shift | (f.size[1] & 63) << size_shift + 6 |
                @as(u32, @intFromBool(f.flat)) << flat_shift |
                @as(u32, @intFromBool(f.thin)) << thin_shift,
        } };
    }

    pub fn pos(self: Quad) [3]u32 {
        const w = self.words[0];
        return .{ w & 63, (w >> 6) & 63, (w >> 12) & 63 };
    }

    pub fn face(self: Quad) u3 {
        return @truncate(self.words[0] >> face_shift);
    }

    pub fn rotated(self: Quad) bool {
        return self.words[0] >> rotate_shift & 1 != 0;
    }

    pub fn back(self: Quad) bool {
        return self.words[0] >> back_shift & 1 != 0;
    }

    pub fn solid(self: Quad) bool {
        return self.words[0] >> solid_shift & 1 != 0;
    }

    pub fn block(self: Quad) BlockId {
        return @fromBackingInt(@as(u8, @truncate(self.words[0] >> block_shift)));
    }

    pub fn flat(self: Quad) bool {
        return self.words[2] >> flat_shift & 1 != 0;
    }

    pub fn thin(self: Quad) bool {
        return self.words[2] >> thin_shift & 1 != 0;
    }

    pub fn size(self: Quad) [2]u32 {
        return .{ (self.words[2] >> size_shift) & 63, (self.words[2] >> size_shift + 6) & 63 };
    }

    /// AO of corner `ci` (in `corner_uv` order, as are the light's)
    pub fn ao(self: Quad, ci: u2) u2 {
        return @truncate(self.words[2] >> @as(u5, ci) * 2);
    }

    pub fn skyLight(self: Quad, ci: u2) u4 {
        return @truncate(self.words[1] >> @as(u5, ci) * 8 + 4);
    }

    pub fn blockLight(self: Quad, ci: u2) u4 {
        return @truncate(self.words[1] >> @as(u5, ci) * 8);
    }

    /// The corner that vertex `i` (0..3) of the quad is, as voxel.vert picks it.
    pub fn cornerIndex(self: Quad, i: u2) u2 {
        return if (self.back()) 3 - i else i +% @intFromBool(self.rotated());
    }

    /// Where vertex `i` is, in mesh units, as voxel.vert puts it before pulling in a
    /// `thin` one.
    pub fn corner(self: Quad, i: u2) [3]u32 {
        const f = self.face();
        const ci = self.cornerIndex(i);
        const uv = corner_uv[ci];
        const sz = self.size();
        var p = self.pos();
        for (&p, corner_offsets[f][ci], quad_axes[f][0], quad_axes[f][1]) |*c, offset, u, v| {
            // wrapping like the shader's uint math: a size of 0 flattens the face
            c.* +%= offset +% u *% @as(u32, @intCast(uv[0])) *% (sz[0] -% 1) +%
                v *% @as(u32, @intCast(uv[1])) *% (sz[1] -% 1);
        }
        return p;
    }

    /// The color word voxel.vert reads for it: RGB8 sRGB in the low 24 bits, the texture
    /// layer in the top 8 (`untextured` for a flat color).
    pub fn color(self: Quad) u32 {
        const f = self.face();
        const m = materials[@backingInt(self.block())][if (f < 6) f else 0];
        return if (self.flat()) m & 0xffffff | untextured << 24 else m;
    }
};

const face_shift = 18;
const rotate_shift = 21;
const back_shift = 22;
const solid_shift = 23;
const block_shift = 24;
const size_shift = 8;
const flat_shift = 20;
const thin_shift = 21;
/// `words[2]` size bits of a block's face: 1 by 1
const unit_size: u32 = 1 << size_shift | 1 << size_shift + 6;
/// `words[1]` of full sky light in every corner, for geometry without light data (distant
/// terrain)
pub const full_sky: [4]u8 = .{ 0xf0, 0xf0, 0xf0, 0xf0 };

/// Face order matches the normal table in voxel.vert: +X, -X, +Y, -Y, +Z, -Z.
/// `u` and `v` span the face with cross(u, v) = normal, so corners
/// base, base+u, base+u+v, base+v are counter-clockwise seen from outside.
pub const Face = struct {
    normal: [3]i32,
    u: [3]i32,
    v: [3]i32,
};

pub const faces = [6]Face{
    .{
        .normal = .{ 1, 0, 0 },
        .u = .{ 0, 1, 0 },
        .v = .{ 0, 0, 1 },
    },
    .{
        .normal = .{ -1, 0, 0 },
        .u = .{ 0, 0, 1 },
        .v = .{ 0, 1, 0 },
    },
    .{
        .normal = .{ 0, 1, 0 },
        .u = .{ 0, 0, 1 },
        .v = .{ 1, 0, 0 },
    },
    .{
        .normal = .{ 0, -1, 0 },
        .u = .{ 1, 0, 0 },
        .v = .{ 0, 0, 1 },
    },
    .{
        .normal = .{ 0, 0, 1 },
        .u = .{ 1, 0, 0 },
        .v = .{ 0, 1, 0 },
    },
    .{
        .normal = .{ 0, 0, -1 },
        .u = .{ 0, 1, 0 },
        .v = .{ 1, 0, 0 },
    },
};

/// Texture layer of a vertex drawn with its flat color (`BlockId.color` has alpha 0xff).
pub const untextured = 0xff;

/// The color word of each block's faces (see `Quad.color`), indexed by block id and face;
/// voxel.vert reads a copy (VoxelPipeline uploads it).
pub const materials = blk: {
    @setEvalBranchQuota(10_000);
    var table: [256][6]u32 = undefined;
    for (&table, 0..) |*block_faces, id| {
        const block: BlockId = @fromBackingInt(@intCast(id));
        const rgb = block.color() & 0xffffff;
        for (block_faces, 0..) |*m, face| {
            const layer: u32 = if (block.faceTiles()) |tiles| @backingInt(tiles[face]) else untextured;
            m.* = rgb | layer << 24;
        }
    }
    break :blk table;
};

/// `BlockId.isOpaque` by block id, so the inner loop is a load instead of a switch;
/// with fast leaves, leaves count as opaque too.
const OpaqueTable = [256]bool;
const opaque_blocks = opaqueTable(false);
const opaque_blocks_fast_leaves = opaqueTable(true);

fn opaqueTable(fast_leaves: bool) OpaqueTable {
    @setEvalBranchQuota(10_000);
    var table: OpaqueTable = undefined;
    for (&table, 0..) |*o, id| {
        const block: BlockId = @fromBackingInt(@intCast(id));
        o.* = block.isOpaque() or (fast_leaves and block.layer() == .cutout);
    }
    return table;
}

/// The color word for `face` of `block`.
pub fn material(block: BlockId, face: usize) u32 {
    return materials[@backingInt(block)][face];
}

pub const corner_uv = [4][2]i32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 1 } };

/// Per face (the six of `faces`, then `plant_faces`) and corner: where the corner of a
/// 1×1 quad is from its block. voxel.vert has the same table (`corner_offsets`).
pub const corner_offsets = blk: {
    var table: [8][4][3]u32 = undefined;
    for (faces, table[0..6]) |f, *corners| {
        for (corners, corner_uv) |*c, uv| {
            // the face plane sits at the far side of the block for positive normals
            for (c, f.normal, f.u, f.v) |*axis, n, u, v| axis.* = @intCast(@max(n, 0) + u * uv[0] + v * uv[1]);
        }
    }
    table[6..8].* = plant_corners;
    break :blk table;
};

/// Per face: its `u` and `v`, along which a quad larger than 1×1 grows (none for plants).
/// voxel.vert has the same table (`quad_axes`).
pub const quad_axes = blk: {
    var table: [8][2][3]u32 = @splat(@splat(@splat(0)));
    for (faces, table[0..6]) |f, *axes| {
        for (&axes[0], &axes[1], f.u, f.v) |*u, *v, fu, fv| {
            u.* = @intCast(fu);
            v.* = @intCast(fv);
        }
    }
    break :blk table;
};

/// Per-face lookups for the mesher, precomputed so the inner loop is just
/// index arithmetic. All offsets are relative to the padded index of the
/// block's (-1, -1, -1) neighbor, which keeps them non-negative.
const FaceTable = struct {
    /// the block the face looks into
    front: usize,
    /// per corner: side1, side2 and corner blocks for AO
    ao: [4][3]usize,
};

const face_tables = blk: {
    var tables: [6]FaceTable = undefined;
    for (faces, &tables) |face, *t| {
        const front = face.normal;
        t.front = paddedOffset(front);
        for (corner_uv, 0..) |uv, ci| {
            const du = scale(face.u, uv[0] * 2 - 1);
            const dv = scale(face.v, uv[1] * 2 - 1);
            t.ao[ci] = .{ paddedOffset(add(
                front,
                du,
            )), paddedOffset(add(
                front,
                dv,
            )), paddedOffset(add(
                add(front, du),
                dv,
            )) };
        }
    }
    break :blk tables;
};

/// Padded-index offset of `d` (each component -1..1) from the block's (-1, -1, -1) neighbor.
fn paddedOffset(d: [3]i32) usize {
    return paddedIndex(d[0] + 1, d[1] + 1, d[2] + 1);
}

/// The two meshes of a chunk.
pub const Output = struct {
    /// opaque and cutout blocks
    solid: std.ArrayList(Quad) = .empty,
    /// blended blocks (water, glass)
    translucent: std.ArrayList(Quad) = .empty,

    pub fn clear(self: *Output) void {
        self.solid.clearRetainingCapacity();
        self.translucent.clearRetainingCapacity();
    }

    pub fn deinit(self: *Output, allocator: Allocator) void {
        self.solid.deinit(allocator);
        self.translucent.deinit(allocator);
    }
};

/// Appends the meshes of the padded volume's inner chunk to `out`.
pub fn meshChunk(
    allocator: Allocator,
    padded: *const Padded,
    light: *const PaddedLight,
    options: Options,
    out: *Output,
) !void {
    const opaque_table = if (options.fast_leaves) &opaque_blocks_fast_leaves else &opaque_blocks;
    for (1..Chunk.size + 1) |y| {
        for (1..Chunk.size + 1) |z| {
            for (1..Chunk.size + 1) |x| {
                const block = padded[paddedIndex(x, y, z)];
                const list = switch (block.layer()) {
                    .none => continue,
                    .opaque_cube, .cutout => &out.solid,
                    .translucent => &out.translucent,
                    .plant => {
                        try meshPlant(
                            allocator,
                            block,
                            x - 1,
                            y - 1,
                            z - 1,
                            light[paddedIndex(x, y, z)],
                            &out.solid,
                        );
                        continue;
                    },
                    .stalk => {
                        try meshStalk(allocator, padded, light, .{ x, y, z }, &out.solid);
                        continue;
                    },
                };
                const translucent = block.layer() == .translucent;
                const solid_flag: u32 = @intFromBool(options.fast_leaves and block.layer() == .cutout);
                const origin = paddedIndex(x - 1, y - 1, z - 1);
                // words[0] of the block's quads, but the face
                const base: u32 = @as(u32, @intCast(x - 1)) |
                    @as(u32, @intCast(y - 1)) << 6 |
                    @as(u32, @intCast(z - 1)) << 12 |
                    solid_flag << solid_shift |
                    @as(u32, @backingInt(block)) << block_shift;
                try list.ensureUnusedCapacity(allocator, 6);

                inline for (face_tables, 0..) |t, face_index| {
                    // `BlockId.faceVisible`, unrolled
                    const front = padded[origin + t.front];
                    if (!opaque_table[@backingInt(front)] and (front != block or !translucent)) {
                        var ao: [4]u32 = undefined;
                        var ao_bits: u32 = 0;
                        var light_bits: u32 = 0;
                        inline for (&ao, t.ao, 0..) |*corner_ao, n, ci| {
                            const side1 = opaque_table[@backingInt(padded[origin + n[0]])];
                            const side2 = opaque_table[@backingInt(padded[origin + n[1]])];
                            const corner = opaque_table[@backingInt(padded[origin + n[2]])];
                            corner_ao.* = vertexAo(side1, side2, corner);
                            ao_bits |= corner_ao.* << 2 * ci;
                            light_bits |= vertexLight(
                                light,
                                origin + t.front,
                                origin + n[0],
                                origin + n[1],
                                origin + n[2],
                                side1,
                                side2,
                                corner,
                            ) << 8 * ci;
                        }

                        // flip the quad diagonal to avoid anisotropic AO interpolation
                        const rotate: u32 = @intFromBool(ao[0] + ao[2] > ao[1] + ao[3]);
                        list.appendAssumeCapacity(.{ .words = .{
                            base | @as(u32, face_index) << face_shift | rotate << rotate_shift,
                            light_bits,
                            ao_bits | unit_size,
                        } });
                    }
                }
            }
        }
    }
}

/// Face indices of a plant's two diagonal quads (after the six cube faces); voxel.vert
/// lights both like a top face.
pub const plant_faces = [2]u32{ 6, 7 };

/// Corners of a plant's two diagonal quads, counter-clockwise from one side: the
/// (0,0,0)-(1,1,1) diagonal and the (1,0,0)-(0,1,1) one.
const plant_corners = [2][4][3]u32{
    .{ .{ 0, 0, 0 }, .{ 1, 0, 1 }, .{ 1, 1, 1 }, .{ 0, 1, 0 } },
    .{ .{ 1, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 1, 1 }, .{ 1, 1, 0 } },
};

/// Appends a plant at chunk-local (x, y, z) to `list`: two crossed quads, each wound
/// both ways (`back`) so the culled solid pass shows both sides. Every corner gets the
/// light of the plant's own block and no ambient occlusion.
fn meshPlant(
    allocator: Allocator,
    block: BlockId,
    x: usize,
    y: usize,
    z: usize,
    light: u8,
    list: *std.ArrayList(Quad),
) !void {
    try list.ensureUnusedCapacity(allocator, 4);
    for (plant_faces) |face| {
        for ([2]bool{ false, true }) |back| {
            list.appendAssumeCapacity(.init(.{
                .pos = .{ @intCast(x), @intCast(y), @intCast(z) },
                .face = face,
                .back = back,
                .block = block,
                .light = @splat(light),
            }));
        }
    }
}

/// Appends the stalk at `at` (padded coordinates) to `list`: its four sides, and its ends
/// unless it goes on there or something opaque covers them. As for a plant, every corner
/// gets the light of its own block and no ambient occlusion.
fn meshStalk(
    allocator: Allocator,
    padded: *const Padded,
    light: *const PaddedLight,
    at: [3]usize,
    list: *std.ArrayList(Quad),
) !void {
    const block = padded[paddedIndex(at[0], at[1], at[2])];
    try list.ensureUnusedCapacity(allocator, 6);
    for (faces, 0..) |face, face_index| {
        if (face.normal[1] != 0) {
            const next_y = if (face.normal[1] > 0) at[1] + 1 else at[1] - 1;
            const next = padded[paddedIndex(at[0], next_y, at[2])];
            if (next == block or next.isOpaque()) continue;
        }
        list.appendAssumeCapacity(.init(.{
            .pos = .{ @intCast(at[0] - 1), @intCast(at[1] - 1), @intCast(at[2] - 1) },
            .face = @intCast(face_index),
            .block = block,
            .light = @splat(light[paddedIndex(at[0], at[1], at[2])]),
            .thin = true,
        }));
    }
}

/// Light of a face corner, packed as light.zig packs it: the average of the block in front of
/// the face and those of the corner's three other blocks that light can be in (the
/// corner block only when it isn't walled off by both sides).
inline fn vertexLight(
    light: *const PaddedLight,
    front: usize,
    s1: usize,
    s2: usize,
    c: usize,
    side1: bool,
    side2: bool,
    corner: bool,
) u32 {
    // sky and block light summed side by side: sky in bits 4..9, block in bits 0..5
    var sum: u32 = spreadNibbles(light[front]);
    var count: u32 = 1;
    if (!side1) {
        sum += spreadNibbles(light[s1]);
        count += 1;
    }
    if (!side2) {
        sum += spreadNibbles(light[s2]);
        count += 1;
    }
    if (!corner and !(side1 and side2)) {
        sum += spreadNibbles(light[c]);
        count += 1;
    }
    // rounded averages
    const sky = ((sum >> 8) * 2 + count) / (count * 2);
    const block = ((sum & 0xff) * 2 + count) / (count * 2);
    return sky << 4 | block;
}

/// A packed light byte with the sky level moved up to bit 8, so sums of up to 4 can't
/// carry into it.
inline fn spreadNibbles(light: u8) u32 {
    return @as(u32, light >> 4) << 8 | (light & 0xf);
}

/// 0 = fully occluded, 3 = open.
fn vertexAo(side1: bool, side2: bool, corner: bool) u32 {
    if (side1 and side2) return 0;
    return 3 - @as(u32, @intFromBool(side1)) - @intFromBool(side2) - @intFromBool(corner);
}

fn add(a: [3]i32, b: [3]i32) [3]i32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn scale(a: [3]i32, s: i32) [3]i32 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}

const testing = std.testing;

fn emptyVolume() !*Padded {
    const padded = try testing.allocator.create(Padded);
    @memset(padded, .air);
    return padded;
}

/// Meshes with no light and default options.
fn meshDark(padded: *const Padded, out: *Output) !void {
    const light = try testing.allocator.create(PaddedLight);
    defer testing.allocator.destroy(light);
    @memset(light, 0);
    try meshChunk(testing.allocator, padded, light, .{}, out);
}

/// Sets a block by chunk-local coordinates (-1..32).
fn set(padded: *Padded, x: i32, y: i32, z: i32, block: BlockId) void {
    padded[paddedIndex(@intCast(x + 1), @intCast(y + 1), @intCast(z + 1))] = block;
}

test "lone block has six open faces" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    set(padded, 5, 5, 5, .stone);

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshDark(padded, &out);
    try testing.expectEqual(@as(usize, 6), out.solid.items.len);
    for (out.solid.items) |q| for (0..4) |ci| try testing.expectEqual(@as(u2, 3), q.ao(@intCast(ci)));
}

test "adjacent blocks hide the shared faces" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    set(padded, 5, 5, 5, .stone);
    set(padded, 6, 5, 5, .stone);

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshDark(padded, &out);
    try testing.expectEqual(@as(usize, 10), out.solid.items.len);
}

test "neighbor border hides edge faces" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    set(padded, 0, 0, 0, .stone);
    set(padded, -1, 0, 0, .stone); // in the -X neighbor
    set(padded, 0, -1, 0, .stone); // in the -Y neighbor

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshDark(padded, &out);
    // only the inner block is meshed, minus the two covered faces
    try testing.expectEqual(@as(usize, 4), out.solid.items.len);
}

test "ambient occlusion next to a wall" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    // floor block with a block sitting diagonally above and to the +X side of it
    set(padded, 5, 5, 5, .stone);
    set(padded, 6, 6, 5, .stone);

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshDark(padded, &out);

    // the +Y face of the floor block
    var found = false;
    for (out.solid.items) |q| {
        if (q.face() != 2 or !std.mem.eql(u32, &q.pos(), &.{ 5, 5, 5 })) continue;
        found = true;
        for (0..4) |i| {
            // corners on the wall side are darkened by one side neighbor
            const expected: u2 = if (q.corner(@intCast(i))[0] == 6) 2 else 3;
            try testing.expectEqual(expected, q.ao(q.cornerIndex(@intCast(i))));
        }
    }
    try testing.expect(found);
}

/// The original straightforward mesher, kept to check the table-driven one against.
fn meshChunkReference(allocator: Allocator, padded: *const Padded, out: *Output) !void {
    const Ref = struct {
        fn solid(v: *const Padded, p: [3]i32) bool {
            return v[paddedIndex(@intCast(p[0]), @intCast(p[1]), @intCast(p[2]))].isOpaque();
        }
    };
    for (1..Chunk.size + 1) |y| {
        for (1..Chunk.size + 1) |z| {
            for (1..Chunk.size + 1) |x| {
                const block = padded[paddedIndex(x, y, z)];
                if (block.layer() == .none) continue;
                const list = if (block.layer() == .translucent) &out.translucent else &out.solid;
                const p = [3]i32{ @intCast(x), @intCast(y), @intCast(z) };
                for (faces, 0..) |face, face_index| {
                    const front = add(p, face.normal);
                    if (!block.faceVisible(padded[
                        paddedIndex(
                            @intCast(front[0]),
                            @intCast(front[1]),
                            @intCast(front[2]),
                        )
                    ])) continue;
                    var ao: [4]u2 = undefined;
                    for (corner_uv, &ao) |uv, *corner_ao| {
                        const du = scale(face.u, uv[0] * 2 - 1);
                        const dv = scale(face.v, uv[1] * 2 - 1);
                        corner_ao.* = @intCast(vertexAo(
                            Ref.solid(padded, add(front, du)),
                            Ref.solid(padded, add(front, dv)),
                            Ref.solid(padded, add(add(front, du), dv)),
                        ));
                    }
                    try list.append(allocator, .init(.{
                        .pos = .{ @intCast(p[0] - 1), @intCast(p[1] - 1), @intCast(p[2] - 1) },
                        .face = @intCast(face_index),
                        .rotate = @as(u32, ao[0]) + ao[2] > @as(u32, ao[1]) + ao[3],
                        .block = block,
                        .ao = ao,
                    }));
                }
            }
        }
    }
}

test "table-driven mesher matches the reference on a random volume" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    var prng: std.Random.DefaultPrng = .init(42);
    const random = prng.random();
    const palette = [_]BlockId{ .stone, .stone, .grass, .leaves, .water, .glass, .air, .air, .air };
    for (padded) |*b| b.* = palette[random.uintLessThan(usize, palette.len)];

    var expected: Output = .{};
    defer expected.deinit(testing.allocator);
    try meshChunkReference(testing.allocator, padded, &expected);
    var actual: Output = .{};
    defer actual.deinit(testing.allocator);
    try meshDark(padded, &actual);

    try testing.expect(expected.solid.items.len > 250);
    try testing.expect(expected.translucent.items.len > 250);
    try testing.expectEqualSlices(Quad, expected.solid.items, actual.solid.items);
    try testing.expectEqualSlices(Quad, expected.translucent.items, actual.translucent.items);
}

test "faces get their block's texture layers" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    set(padded, 5, 5, 5, .grass);

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshDark(padded, &out);
    for (out.solid.items) |q| {
        const expected: Tile = switch (q.face()) {
            2 => .grass_top,
            3 => .dirt,
            else => .grass_side,
        };
        try testing.expectEqual(@as(u32, @backingInt(expected)), q.color() >> 24);
        try testing.expectEqual(BlockId.grass.color() & 0xffffff, q.color() & 0xffffff);
    }
}

test "water and glass hide their inner faces but not what they cover" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    // a 2×1×1 pool of water on a stone floor, with a glass pane next to it
    set(padded, 5, 5, 5, .water);
    set(padded, 6, 5, 5, .water);
    set(padded, 5, 4, 5, .stone);
    set(padded, 7, 5, 5, .glass);

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshDark(padded, &out);
    // stone: all six faces (water doesn't hide them)
    try testing.expectEqual(@as(usize, 6), out.solid.items.len);
    // water: 10 outer faces of the pair minus the bottom of the block on stone;
    // glass: all six, including the one against the water
    try testing.expectEqual(@as(usize, 9 + 6), out.translucent.items.len);
}

test "plants are two double-sided crossed quads that hide nothing" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    const light = try testing.allocator.create(PaddedLight);
    defer testing.allocator.destroy(light);
    @memset(light, 0);
    set(padded, 5, 5, 5, .poppy);
    set(padded, 5, 4, 5, .stone);
    light[paddedIndex(6, 6, 6)] = 0xc3; // sky 12, block 3, in the poppy's cell

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshChunk(testing.allocator, padded, light, .{}, &out);
    // poppy: 4 quads; stone: all six faces, its top included
    try testing.expectEqual(@as(usize, 4 + 6), out.solid.items.len);
    try testing.expectEqual(@as(usize, 0), out.translucent.items.len);
    var plant_quads: usize = 0;
    var backs: usize = 0;
    for (out.solid.items) |q| {
        if (q.face() < 6) continue;
        plant_quads += 1;
        if (q.back()) backs += 1;
        try testing.expectEqual(@as(u32, @backingInt(Tile.poppy)), q.color() >> 24);
        for (0..4) |ci| {
            try testing.expectEqual(@as(u2, 3), q.ao(@intCast(ci)));
            try testing.expectEqual(@as(u4, 12), q.skyLight(@intCast(ci)));
            try testing.expectEqual(@as(u4, 3), q.blockLight(@intCast(ci)));
        }
    }
    try testing.expectEqual(@as(usize, 4), plant_quads);
    try testing.expectEqual(@as(usize, 2), backs);
}

test "stalks are thin, join up and hide nothing" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    const light = try testing.allocator.create(PaddedLight);
    defer testing.allocator.destroy(light);
    @memset(light, 0);
    set(padded, 5, 4, 5, .stone);
    set(padded, 5, 5, 5, .bamboo);
    set(padded, 5, 6, 5, .bamboo);
    // side by side they stay apart
    set(padded, 6, 6, 5, .bamboo);
    light[paddedIndex(6, 6, 6)] = 0xc3;

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshChunk(testing.allocator, padded, light, .{ .fast_leaves = true }, &out);
    var counts: [2][6]usize = @splat(@splat(0));
    for (out.solid.items) |q| {
        const is_stalk = q.block() == .bamboo;
        try testing.expectEqual(is_stalk, q.thin());
        try testing.expect(!q.solid());
        counts[@intFromBool(is_stalk)][q.face()] += 1;
        if (!is_stalk or !std.mem.eql(u32, &q.pos(), &.{ 5, 5, 5 })) continue;
        for (0..4) |ci| {
            try testing.expectEqual(3, q.ao(@intCast(ci)));
            try testing.expectEqual(12, q.skyLight(@intCast(ci)));
            try testing.expectEqual(3, q.blockLight(@intCast(ci)));
        }
    }
    try testing.expectEqual([6]usize{ 1, 1, 1, 1, 1, 1 }, counts[0]);
    // two tops, and one bottom in the air
    try testing.expectEqual([6]usize{ 3, 3, 2, 1, 3, 3 }, counts[1]);
}

test "leaves keep the faces between them" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    set(padded, 5, 5, 5, .leaves);
    set(padded, 6, 5, 5, .leaves);

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshDark(padded, &out);
    try testing.expectEqual(@as(usize, 12), out.solid.items.len);
    try testing.expectEqual(@as(usize, 0), out.translucent.items.len);
}

test "corners average the light of the open blocks around them" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    const light = try testing.allocator.create(PaddedLight);
    defer testing.allocator.destroy(light);
    // full sky everywhere, except one block touching the top face's -X, -Z corner
    @memset(light, 0xf0);
    set(padded, 5, 5, 5, .stone);
    light[paddedIndex(5, 7, 5)] = 0x3f; // sky 3, block 15, at (4, 6, 4)

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshChunk(testing.allocator, padded, light, .{}, &out);
    var checked: usize = 0;
    for (out.solid.items) |q| {
        if (q.face() != 2) continue;
        for (0..4) |i| {
            const c = q.corner(@intCast(i));
            const ci = q.cornerIndex(@intCast(i));
            if (c[0] == 5 and c[2] == 5) {
                // (15 * 3 + 3) / 4 and 15 / 4, rounded
                try testing.expectEqual(@as(u4, 12), q.skyLight(ci));
                try testing.expectEqual(@as(u4, 4), q.blockLight(ci));
            } else {
                try testing.expectEqual(@as(u4, 15), q.skyLight(ci));
                try testing.expectEqual(@as(u4, 0), q.blockLight(ci));
            }
            checked += 1;
        }
    }
    try testing.expectEqual(@as(usize, 4), checked);
}

test "fast leaves hide the faces between leaves and draw their gaps" {
    const padded = try emptyVolume();
    defer testing.allocator.destroy(padded);
    const light = try testing.allocator.create(PaddedLight);
    defer testing.allocator.destroy(light);
    @memset(light, 0);
    set(padded, 5, 5, 5, .leaves);
    set(padded, 6, 5, 5, .leaves);
    set(padded, 5, 4, 5, .stone);

    var out: Output = .{};
    defer out.deinit(testing.allocator);
    try meshChunk(testing.allocator, padded, light, .{ .fast_leaves = true }, &out);
    // leaves: 10 outer faces but the one on the stone; stone: 5 (its top is covered by leaves)
    try testing.expectEqual(@as(usize, 9 + 5), out.solid.items.len);
    for (out.solid.items) |q| {
        try testing.expectEqual(q.block() == .leaves, q.solid());
    }
}

test "a quad's corners are its face's, counter-clockwise from outside, from any corner" {
    for (faces, 0..) |f, face| {
        for ([2]bool{ false, true }) |rotate| {
            const q: Quad = .init(.{
                .pos = .{ 3, 4, 5 },
                .face = @intCast(face),
                .rotate = rotate,
                .block = .stone,
            });
            for (0..4) |i| {
                // as the mesher put each vertex before quads
                const uv = corner_uv[(i + @intFromBool(rotate)) % 4];
                var expected: [3]u32 = undefined;
                for (&expected, [3]i32{ 3, 4, 5 }, f.normal, f.u, f.v) |*e, b, n, u, v| {
                    e.* = @intCast(b + @max(n, 0) + u * uv[0] + v * uv[1]);
                }
                try testing.expectEqual(expected, q.corner(@intCast(i)));
            }
        }
    }
    for (plant_faces, plant_corners) |face, corners| {
        for ([2]bool{ false, true }) |back| {
            const q: Quad = .init(.{ .pos = .{ 3, 4, 5 }, .face = face, .back = back, .block = .poppy });
            for (0..4) |i| {
                const c = corners[if (back) 3 - i else i];
                try testing.expectEqual([3]u32{ 3 + c[0], 4 + c[1], 5 + c[2] }, q.corner(@intCast(i)));
            }
        }
    }
    // larger quads grow along the face's u and v
    const top: Quad = .init(.{ .pos = .{ 2, 6, 1 }, .face = 2, .block = .grass, .size = .{ 4, 9 } });
    try testing.expectEqual([3]u32{ 2, 7, 1 }, top.corner(0));
    try testing.expectEqual([3]u32{ 2, 7, 5 }, top.corner(1));
    try testing.expectEqual([3]u32{ 11, 7, 5 }, top.corner(2));
    try testing.expectEqual([3]u32{ 11, 7, 1 }, top.corner(3));
}

test "a quad keeps each corner's light and AO, and the rest" {
    const q: Quad = .init(.{
        .pos = .{ 31, 0, 17 },
        .face = 7,
        .rotate = true,
        .back = true,
        .solid = true,
        .block = .leaves,
        .light = .{ 0x12, 0xf0, 0x0f, 0xab },
        .ao = .{ 0, 1, 2, 3 },
        .size = .{ 63, 32 },
        .flat = true,
    });
    try testing.expectEqual([3]u32{ 31, 0, 17 }, q.pos());
    try testing.expectEqual(@as(u3, 7), q.face());
    try testing.expect(q.rotated() and q.back() and q.solid() and q.flat());
    try testing.expectEqual(BlockId.leaves, q.block());
    try testing.expectEqual([2]u32{ 63, 32 }, q.size());
    for ([4]u4{ 1, 15, 0, 10 }, [4]u4{ 2, 0, 15, 11 }, 0..) |sky, lit, ci| {
        try testing.expectEqual(sky, q.skyLight(@intCast(ci)));
        try testing.expectEqual(lit, q.blockLight(@intCast(ci)));
        try testing.expectEqual(@as(u2, @intCast(ci)), q.ao(@intCast(ci)));
    }
    try testing.expectEqual(BlockId.leaves.color() & 0xffffff | untextured << 24, q.color());
}

test "voxel.vert has the mesher's corner tables" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try w.writeAll("const uvec3 corner_offsets[32] = uvec3[](\n");
    for (corner_offsets, 0..) |corners, face| {
        try w.writeAll("    ");
        for (corners, 0..) |c, ci| {
            const last = face == 7 and ci == 3;
            try w.print("uvec3({d}, {d}, {d}){s}", .{ c[0], c[1], c[2], if (last) "" else if (ci == 3) "," else ", " });
        }
        try w.writeAll("\n");
    }
    try w.writeAll(");\nconst uvec3 quad_axes[16] = uvec3[](\n");
    for (quad_axes, 0..) |axes, face| {
        try w.writeAll("    ");
        for (axes, 0..) |a, k| {
            const last = face == 7 and k == 1;
            try w.print("uvec3({d}, {d}, {d}){s}", .{ a[0], a[1], a[2], if (last) "" else if (k == 1) "," else ", " });
        }
        try w.writeAll("\n");
    }
    try w.writeAll(");\n");
    const shader = try @import("../gfx/shader_source.zig").read("voxel.vert");
    defer testing.allocator.free(shader);
    if (std.mem.indexOf(u8, shader, w.buffered()) == null) {
        std.debug.print("voxel.vert should have, word for word:\n{s}", .{w.buffered()});
        return error.TestUnexpectedResult;
    }
    const width = std.fmt.comptimePrint("const float stalk_width = {d};\n", .{stalk_width});
    try testing.expect(std.mem.indexOf(u8, shader, width) != null);
    const water = std.fmt.comptimePrint("const uint water = {d}u;\n", .{@backingInt(BlockId.water)});
    try testing.expect(std.mem.indexOf(u8, shader, water) != null);
}
