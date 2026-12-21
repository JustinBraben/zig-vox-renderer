//! People: players drawn from their skins (gfx/skin.zig), in Minecraft's proportions.
//! The base layer is six textured boxes; the outer layer (hat, jacket, sleeves,
//! trousers) is the skin's `Shell` of small cubes standing off them. The head turns
//! and nods, and arms and legs swing while walking.
//!
//! Drawn in the world (other players, and yourself in third person) or on the
//! inventory screen, through a `Frame`.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const sprites = @import("../gfx/sprites.zig");
const skin = @import("../gfx/skin.zig");
const Player = @import("../Player.zig");
const Pose = @import("protocol.zig").Pose;

/// Size of one skin pixel, in blocks: the figure is as tall as the player's box.
pub const px: f32 = Player.height / @as(f32, skin.height_px);

/// Where a figure goes: its feet, and where its right, up and forward point, each one
/// block long, in the batch's space.
pub const Frame = struct {
    origin: Vec3,
    right: Vec3,
    up: Vec3,
    forward: Vec3,

    /// Standing at `origin` (camera-relative), facing `yaw` degrees like the camera.
    pub fn world(origin: Vec3, yaw: f32) Frame {
        const rad = std.math.degreesToRadians(yaw);
        return .{
            .origin = origin,
            .right = .{ @cos(rad), 0, @sin(rad) },
            .up = .{ 0, 1, 0 },
            .forward = .{ @sin(rad), 0, -@cos(rad) },
        };
    }

    /// On the screen with its feet at (x, y) pixels (y down), `scale` pixels per block,
    /// facing out of the screen turned `yaw` degrees towards its right. Depth (z) is
    /// 0.5 at the feet and grows towards the viewer, as reverse-Z depth does.
    pub fn screen(x: f32, y: f32, scale: f32, yaw: f32) Frame {
        const rad = std.math.degreesToRadians(yaw);
        const depth = 0.2;
        return .{
            .origin = .{ x, y, 0.5 },
            .right = .{ -@cos(rad) * scale, 0, @sin(rad) * depth },
            .up = .{ 0, -scale, 0 },
            .forward = .{ @sin(rad) * scale, 0, @cos(rad) * depth },
        };
    }
};

/// Walking, for the swing of arms and legs.
pub const Walk = struct {
    /// blocks walked
    stride: f32 = 0,
    /// 0 standing to 1 walking, eased so the limbs settle when stopping
    amount: f32 = 0,

    /// After moving `moved` blocks sideways in `dt` seconds.
    pub fn update(self: *Walk, moved: f32, dt: f32) void {
        if (dt <= 0) return;
        self.stride = @mod(self.stride + moved, 1000 * std.math.pi);
        const target = std.math.clamp(moved / dt / Player.walk_speed, 0, 1);
        self.amount += (target - self.amount) * (1 - @exp(-dt * 10));
    }

    /// Radians the legs turn from hanging straight down.
    fn swing(self: Walk) f32 {
        return @sin(self.stride * 2.4) * 0.9 * self.amount;
    }
};

/// How a figure holds itself.
pub const Look = struct {
    /// degrees the head is turned from the body, towards the figure's right
    head_yaw: f32 = 0,
    /// degrees the head looks up (down when negative)
    pitch: f32 = 0,
    walk: Walk = .{},
};

/// Which skin: its slot in the skin textures, and its arm width and outer layer.
pub const Figure = struct {
    slot: u32,
    model: skin.Model,
    shell: *const skin.Shell,
};

/// Adds a figure to `batch`, lit by `brightness`.
pub fn draw(
    batch: *sprites.Batch,
    frame: Frame,
    look: Look,
    figure: Figure,
    brightness: f32,
) void {
    const swing = look.walk.swing();
    const head = mul(
        rotY(std.math.degreesToRadians(look.head_yaw)),
        rotX(-std.math.degreesToRadians(std.math.clamp(look.pitch, -90, 90))),
    );
    for (std.enums.values(skin.Part)) |part| {
        const turn: Mat3 = switch (part) {
            .head => head,
            .body => identity,
            .right_arm, .left_leg => rotX(-swing),
            .left_arm, .right_leg => rotX(swing),
        };
        const b = skin.box(part, figure.model);
        const place = Affine.of(frame, turn, b.pivot);
        const min: Vec3 = .{ @floatFromInt(b.min[0]), @floatFromInt(b.min[1]), @floatFromInt(b.min[2]) };
        const dims: Vec3 = .{ @floatFromInt(b.dims[0]), @floatFromInt(b.dims[1]), @floatFromInt(b.dims[2]) };
        const layer = sprites.skinLayer(figure.slot);
        for (std.enums.values(skin.Face)) |face| {
            const f = @backingInt(face);
            const r = b.rect(b.base, face);
            const uv: sprites.UvRect = .{
                @as(f32, @floatFromInt(r.x)) / skin.size,
                @as(f32, @floatFromInt(r.y)) / skin.size,
                @as(f32, @floatFromInt(@as(u32, r.x) + r.w)) / skin.size,
                @as(f32, @floatFromInt(@as(u32, r.y) + r.h)) / skin.size,
            };
            const color = sprites.shade(sprites.white, sprites.face_shade[f] * brightness);
            batch.quadUv(faceCorners(place, min, dims, face), uv, layer, color);
        }
        for (figure.shell.part(part)) |voxel| {
            const at = min + Vec3{
                @floatFromInt(voxel.cell[0]),
                @floatFromInt(voxel.cell[1]),
                @floatFromInt(voxel.cell[2]),
            };
            for (std.enums.values(skin.Face)) |face| {
                const f = @backingInt(face);
                if (voxel.faces & (@as(u8, 1) << f) == 0) continue;
                const color = sprites.shade(voxel.color, sprites.face_shade[f] * brightness);
                batch.quad(
                    faceCorners(place, at, @splat(1), face),
                    sprites.no_texture,
                    color,
                );
            }
        }
    }
}

/// A remote player at `pose` (its feet), camera-relative to `camera`.
pub fn drawPlayer(
    batch: *sprites.Batch,
    camera: @Vector(3, f64),
    pose: Pose,
    walk: Walk,
    figure: Figure,
    light: anytype,
) void {
    const p: @Vector(3, f64) = pose.pos;
    const brightness = light.at(p + @Vector(3, f64){ 0, 1, 0 });
    draw(
        batch,
        .world(@floatCast(p - camera), pose.yaw),
        .{ .pitch = pose.pitch, .walk = walk },
        figure,
        brightness,
    );
}

/// Columns: where the local x, y and z axes go.
const Mat3 = [3]Vec3;

const identity: Mat3 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };

/// About +Y: the front (+Z) turns towards +X.
fn rotY(a: f32) Mat3 {
    return .{ .{ @cos(a), 0, -@sin(a) }, .{ 0, 1, 0 }, .{ @sin(a), 0, @cos(a) } };
}

/// About +X: the front (+Z) turns down for positive `a`.
fn rotX(a: f32) Mat3 {
    return .{ .{ 1, 0, 0 }, .{ 0, @cos(a), @sin(a) }, .{ 0, -@sin(a), @cos(a) } };
}

fn apply(m: Mat3, v: Vec3) Vec3 {
    return math.scale(m[0], v[0]) + math.scale(m[1], v[1]) + math.scale(m[2], v[2]);
}

fn mul(a: Mat3, b: Mat3) Mat3 {
    return .{ apply(a, b[0]), apply(a, b[1]), apply(a, b[2]) };
}

/// From figure-local skin pixels to the batch's space.
const Affine = struct {
    m: Mat3,
    t: Vec3,

    /// `turn` about `pivot`, then into `frame`.
    fn of(frame: Frame, turn: Mat3, pivot: [3]f32) Affine {
        const to_frame: Mat3 = .{
            math.scale(frame.right, px),
            math.scale(frame.up, px),
            math.scale(frame.forward, px),
        };
        const p: Vec3 = pivot;
        return .{
            .m = mul(to_frame, turn),
            .t = frame.origin + apply(to_frame, p - apply(turn, p)),
        };
    }

    fn at(self: Affine, p: Vec3) [3]f32 {
        const v = self.t + apply(self.m, p);
        return .{ v[0], v[1], v[2] };
    }
};

/// Per face: its top-left corner in the unit box and the directions its texture's u
/// and v run, seen from outside (matching `skin.Box.shellCell`).
const face_axes = [6][3]Vec3{
    .{ .{ 1, 1, 0 }, .{ 0, 0, 1 }, .{ 0, -1, 0 } },
    .{ .{ 0, 1, 1 }, .{ 0, 0, -1 }, .{ 0, -1, 0 } },
    .{ .{ 1, 1, 0 }, .{ -1, 0, 0 }, .{ 0, 0, 1 } },
    .{ .{ 1, 0, 1 }, .{ -1, 0, 0 }, .{ 0, 0, -1 } },
    .{ .{ 1, 1, 1 }, .{ -1, 0, 0 }, .{ 0, -1, 0 } },
    .{ .{ 0, 1, 0 }, .{ 1, 0, 0 }, .{ 0, -1, 0 } },
};

/// The corners of `face` of the box at `min` of size `dims` (skin pixels), top-left
/// first, placed by `place`.
fn faceCorners(place: Affine, min: Vec3, dims: Vec3, face: skin.Face) [4][3]f32 {
    const axes = face_axes[@backingInt(face)];
    const tl = axes[0];
    const u = axes[1];
    const v = axes[2];
    const units = [4]Vec3{ tl, tl + u, tl + u + v, tl + v };
    var out: [4][3]f32 = undefined;
    for (units, &out) |unit, *corner| corner.* = place.at(min + dims * unit);
    return out;
}

const testing = std.testing;

test "a figure's faces point outwards, wound like the cubes" {
    const shell = try testing.allocator.create(skin.Shell);
    defer testing.allocator.destroy(shell);
    const default = skin.default();
    shell.build(&default);
    var storage: [36]sprites.Vertex = undefined;
    var batch: sprites.Batch = .{ .vertices = &storage };
    // turned to face +X: the figure's right is +Z
    const frame: Frame = .world(.{ 0, 0, 0 }, 90);
    try testing.expectApproxEqAbs(1, frame.forward[0], 1e-6);
    draw(&batch, frame, .{}, .{
        .slot = 0,
        .model = .classic,
        .shell = shell,
    }, 1);
    // the first box (the head) fills the batch: 6 faces
    try testing.expectEqual(36, batch.len);
    const center: Vec3 = .{ 0, 28 * px, 0 };
    for (0..6) |f| {
        const v = storage[f * 6 ..][0..3];
        const a: Vec3 = v[0].pos;
        const b: Vec3 = v[1].pos;
        const c: Vec3 = v[2].pos;
        const mid = (a + c) * @as(Vec3, @splat(0.5));
        const out = mid - center;
        // texture u runs right and v down, so (u, v) is clockwise seen from outside
        try testing.expect(math.dot(math.cross(b - a, c - a), out) < 0);
    }
    // the front is the face at +X, its texture's left edge on the figure's right (+Z)
    const front = storage[4 * 6 ..][0..6];
    try testing.expectApproxEqAbs(4 * px, front[0].pos[0], 1e-5);
    try testing.expect(front[0].pos[2] > 0);
    try testing.expectEqual(sprites.skinLayer(0), front[0].layer);
}

test "the walk swings the limbs only while moving" {
    var walk: Walk = .{};
    try testing.expectEqual(0, walk.swing());
    for (0..60) |_| walk.update(Player.walk_speed / 60.0, 1.0 / 60.0);
    try testing.expect(walk.amount > 0.9);
    for (0..120) |_| walk.update(0, 1.0 / 60.0);
    try testing.expect(@abs(walk.swing()) < 0.01);
}
