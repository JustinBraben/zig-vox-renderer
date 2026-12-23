//! The third-person camera: it looks at a focus point from further away, and the mouse
//! is free to point at the world. The wheel zooms, and moving the mouse with the middle
//! button held turns it.
//!
//! Locked, the focus is the player's eye, and W A S D walk relative to the view.
//! Unlocked, the focus stays where it is and W A S D move it instead.
//!
//! The game knows nothing of it: App turns what is clicked into where the player looks
//! (`angles`), and the way to walk into their `Player.Input` (`apply`).

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Pos = @Vector(3, f64);
const raycast = @import("../world/raycast.zig");
const BlockId = @import("../world/block.zig").BlockId;
const Player = @import("../Player.zig");
const Command = @import("../game/input.zig").Command;
const Camera = @import("Camera.zig");

const Orbit = @This();

pub const min_distance = 4.0;
pub const max_distance = 48.0;
/// how far (blocks, level) an unlocked camera may go from the player, as the terrain
/// loads around them
pub const max_pan = 64.0;
/// how far from the camera the mouse can point at something
pub const pick_reach = 192.0;
const min_pitch = -85.0;
const max_pitch = 10.0;
/// how much closer (or further) one notch of the wheel goes
const zoom_step = 0.88;
/// how quickly the camera moves out to its distance, and an unlocked focus up and down
/// with the ground (1/s)
const ease_rate = 10.0;
/// kept between the camera and the block behind it
const clearance = 0.25;

pub const Mode = enum {
    /// breaks, and hits shades
    normal,
    /// places, eats and opens, as the right button in first person
    build,
    /// plans blocks for the player to place later (game/Blueprint.zig)
    blueprint,
};

/// what the camera looks at
focus: Pos = .{ 0, 0, 0 },
/// degrees, as `Camera`
yaw: f32 = 0,
pitch: f32 = -45,
/// from the focus, as the wheel set it
distance: f32 = 16,
/// how far the camera really is: closer when a block is in the way, and on its way out
shown: f32 = 16,
/// whether the focus follows the player
locked: bool = true,
/// what the left button does
mode: Mode = .normal,
/// the middle button is held: the mouse turns the camera
rotating: bool = false,

/// Behind the player's `eye`, locked to them and in the normal mode, at the distance it
/// had before.
pub fn enter(self: *Orbit, eye: Camera) void {
    self.* = .{
        .focus = eye.position,
        .yaw = eye.yaw,
        .distance = self.distance,
        .shown = min_distance,
    };
}

/// Turns by a mouse delta (in pixels).
pub fn rotate(self: *Orbit, dx: f32, dy: f32, sensitivity: f32) void {
    self.yaw = @mod(self.yaw + dx * sensitivity, 360);
    self.pitch = std.math.clamp(self.pitch - dy * sensitivity, min_pitch, max_pitch);
}

/// Closer for `notches` of the wheel away from the player's hand, further for negative ones.
pub fn zoom(self: *Orbit, notches: f32) void {
    self.distance = std.math.clamp(
        self.distance * std.math.pow(f32, zoom_step, notches),
        min_distance,
        max_distance,
    );
}

/// The level direction in the world of `forward` and `right` as seen, at most 1 long.
pub fn heading(self: *const Orbit, forward: f32, right: f32) Vec3 {
    const ahead = math.fromDirection(self.yaw, 0);
    const side = math.fromDirection(self.yaw + 90, 0);
    const wish = math.scale(ahead, forward) + math.scale(side, right);
    return if (math.length(wish) > 1) math.normalize(wish) else wish;
}

/// Moves on by a frame of `dt` seconds. Locked, the focus is the player's `eye`;
/// unlocked, it moves along `pan` (a `heading`), over the ground.
pub fn update(self: *Orbit, world: anytype, eye: Pos, pan: Vec3, dt: f32) void {
    const ease = 1 - @exp(-ease_rate * dt);
    if (self.locked) {
        self.focus = eye;
    } else {
        // about a screen a second, however far out
        const speed = 6 + self.distance;
        self.focus += @floatCast(math.scale(pan, speed * dt));
        const off = self.focus - eye;
        const away = @sqrt(off[0] * off[0] + off[2] * off[2]);
        if (away > max_pan) {
            self.focus[0] = eye[0] + off[0] * max_pan / away;
            self.focus[2] = eye[2] + off[2] * max_pan / away;
        }
        const height = groundBelow(world, self.focus) + Player.eye_height;
        self.focus[1] += (height - self.focus[1]) * ease;
    }
    const room = self.roomBehind(world);
    // in at once, so no block is ever in between, but out smoothly
    self.shown = if (room < self.shown) room else self.shown + (room - self.shown) * ease;
}

/// The camera to draw from.
pub fn camera(self: *const Orbit) Camera {
    var view: Camera = .{ .yaw = self.yaw, .pitch = self.pitch };
    view.position = self.focus - @as(Pos, @floatCast(math.scale(view.forward(), self.shown)));
    return view;
}

/// How far back from the focus the camera can go, up to `distance`.
fn roomBehind(self: *const Orbit, world: anytype) f32 {
    const back = -math.fromDirection(self.yaw, self.pitch);
    const solid: SolidOnly(@TypeOf(world)) = .{ .inner = world };
    const hit = raycast.cast(solid, self.focus, back, self.distance) orelse return self.distance;
    // an unlocked focus passing through a hill: nothing to stay in front of
    if (hit.distance == 0) return self.distance;
    return @max(hit.distance - clearance, 0);
}

/// The blocks that stop the camera: grass and flowers don't.
fn SolidOnly(comptime World: type) type {
    return struct {
        inner: World,

        pub fn getBlock(self: @This(), x: i32, y: i32, z: i32) ?BlockId {
            const id = self.inner.getBlock(x, y, z) orelse return null;
            return if (id.isSolid()) id else .air;
        }
    };
}

/// The top of the ground at `p`: under it, or over it when `p` is inside a block.
fn groundBelow(world: anytype, p: Pos) f64 {
    const x: i32 = @intFromFloat(@floor(p[0]));
    const z: i32 = @intFromFloat(@floor(p[2]));
    var y: i32 = @intFromFloat(@floor(p[1]));
    const search = 64;
    if (world.isSolid(x, y, z)) {
        for (0..search) |_| {
            y += 1;
            if (!world.isSolid(x, y, z)) break;
        }
    } else for (0..search) |_| {
        if (world.isSolid(x, y - 1, z)) break;
        y -= 1;
    }
    return @floatFromInt(y);
}

/// What the left button does at once, if anything: breaks (or hits), or in build mode
/// what the right button does in first person.
pub fn leftClick(self: *const Orbit) ?Command {
    return switch (self.mode) {
        .normal => .break_start,
        .build => .place,
        .blueprint => null,
    };
}

/// Into `mode`, or back to the normal one from it.
pub fn toggleMode(self: *Orbit, mode: Mode) void {
    self.mode = if (self.mode == mode) .normal else mode;
}

pub const Angles = struct { yaw: f32, pitch: f32 };

/// The angles that look from `eye` at `point`, kept short of straight up and down.
pub fn angles(eye: Pos, point: Pos) Angles {
    const d = math.normalize(@as(Vec3, @floatCast(point - eye)));
    return .{
        .yaw = @mod(std.math.radiansToDegrees(std.math.atan2(d[0], -d[2])), 360),
        .pitch = std.math.clamp(
            std.math.radiansToDegrees(std.math.asin(std.math.clamp(d[1], -1, 1))),
            -89,
            89,
        ),
    };
}

/// Sets `input` to move level along `wish` (in the world, at most 1 long) while the
/// player looks along `look`: walking and flying go by where they look. What `input`
/// has for up and down stays.
pub fn apply(input: *Player.Input, wish: Vec3, look: Angles, flying: bool) void {
    input.forward = math.dot(wish, math.fromDirection(look.yaw, 0));
    input.right = math.dot(wish, math.fromDirection(look.yaw + 90, 0));
    if (flying) {
        // flying forward climbs or dives along the look: undo that
        const pitch = std.math.degreesToRadians(look.pitch);
        input.up -= input.forward * @tan(pitch);
        input.forward /= @cos(pitch);
    }
}

/// `yaw` turned towards `target` the short way, `share` (0..1) of the way.
pub fn turn(yaw: f32, target: f32, share: f32) f32 {
    const off = @mod(target - yaw + 540, 360) - 180;
    return @mod(yaw + off * share, 360);
}

const testing = std.testing;

/// Ground below y = 0, a wall from z = 5 on, and grass at (0, 0, 1).
const TestWorld = struct {
    pub fn getBlock(_: TestWorld, x: i32, y: i32, z: i32) ?BlockId {
        if (y < 0 or z >= 5) return .stone;
        if (x == 0 and y == 0 and z == 1) return .tall_grass;
        return .air;
    }

    pub fn isSolid(self: TestWorld, x: i32, y: i32, z: i32) bool {
        return self.getBlock(x, y, z).?.isSolid();
    }
};

test "the wheel and the mouse stay within their limits" {
    var orbit: Orbit = .{};
    orbit.zoom(1);
    try testing.expect(orbit.distance < 16);
    orbit.zoom(1000);
    try testing.expectEqual(min_distance, orbit.distance);
    orbit.zoom(-1000);
    try testing.expectEqual(max_distance, orbit.distance);
    orbit.rotate(0, 1e6, 0.1);
    try testing.expectEqual(min_pitch, orbit.pitch);
    orbit.rotate(0, -1e6, 0.1);
    try testing.expectEqual(max_pitch, orbit.pitch);
}

test "headings are relative to the view" {
    // yaw 90 faces +X, so its right is +Z
    const orbit: Orbit = .{ .yaw = 90 };
    const ahead = orbit.heading(1, 0);
    try testing.expectApproxEqAbs(1, ahead[0], 1e-5);
    try testing.expectApproxEqAbs(0, ahead[2], 1e-5);
    const right = orbit.heading(0, 1);
    try testing.expectApproxEqAbs(1, right[2], 1e-5);
    try testing.expectApproxEqAbs(1, math.length(orbit.heading(1, 1)), 1e-5);
}

test "keys move the camera only while it is unlocked" {
    const eye: Pos = .{ 0.5, Player.eye_height, 0.5 };
    var orbit: Orbit = .{};
    const pan = orbit.heading(1, 0);
    orbit.update(TestWorld{}, eye, pan, 0.1);
    try testing.expectEqual(eye, orbit.focus);

    orbit.locked = false;
    orbit.update(TestWorld{}, eye, pan, 0.1);
    try testing.expect(orbit.focus[2] < eye[2] - 1);
    // the player walking off doesn't take it along
    const before = orbit.focus;
    orbit.update(TestWorld{}, eye + Pos{ 3, 0, 0 }, .{ 0, 0, 0 }, 0.1);
    try testing.expectApproxEqAbs(before[0], orbit.focus[0], 1e-6);
    // but it can't be left too far behind
    for (0..1000) |_| orbit.update(TestWorld{}, eye, pan, 0.1);
    try testing.expectApproxEqAbs(max_pan, eye[2] - orbit.focus[2], 1e-3);

    orbit.locked = true;
    orbit.update(TestWorld{}, eye, pan, 0.1);
    try testing.expectEqual(eye, orbit.focus);
}

test "an unlocked camera follows the ground" {
    const eye: Pos = .{ 0.5, Player.eye_height, 0.5 };
    var orbit: Orbit = .{ .focus = .{ 0.5, 20, 0.5 }, .locked = false };
    for (0..200) |_| orbit.update(TestWorld{}, eye, .{ 0, 0, 0 }, 0.05);
    try testing.expectApproxEqAbs(Player.eye_height, orbit.focus[1], 1e-3);
}

test "a wall brings the camera in, grass doesn't, and it eases back out" {
    // level, looking down -Z, so the camera is towards the wall at z = 5
    var orbit: Orbit = .{ .pitch = 0 };
    const eye: Pos = .{ 0.5, 0.5, 0.5 };
    orbit.update(TestWorld{}, eye, .{ 0, 0, 0 }, 0.01);
    try testing.expectApproxEqAbs(4.5 - clearance, orbit.shown, 1e-4);
    try testing.expectApproxEqAbs(5 - clearance, orbit.camera().position[2], 1e-4);
    // turned around, nothing is in the way
    orbit.yaw = 180;
    orbit.update(TestWorld{}, eye, .{ 0, 0, 0 }, 0.01);
    try testing.expect(orbit.shown > 4.5 and orbit.shown < 16);
    for (0..500) |_| orbit.update(TestWorld{}, eye, .{ 0, 0, 0 }, 0.01);
    try testing.expectApproxEqAbs(16, orbit.shown, 1e-2);
}

test "the angles to a point look at it" {
    const eye: Pos = .{ 1e6, 70, -3 };
    for ([_]Pos{ .{ 4, -2, 1 }, .{ -3, 5, 0.5 }, .{ 0, 0, 2 }, .{ -1, -1, -1 } }) |off| {
        const a = angles(eye, eye + off);
        const dir = math.fromDirection(a.yaw, a.pitch);
        const want = math.normalize(@as(Vec3, @floatCast(off)));
        try testing.expectApproxEqAbs(1, math.dot(dir, want), 1e-5);
    }
    try testing.expectEqual(-89, angles(eye, eye - Pos{ 0, 2, 0 }).pitch);
}

test "the player moves the way asked wherever they look" {
    const dt = 1.0 / 60.0;
    const wish: Vec3 = .{ 0.6, 0, -0.8 };
    for ([_]bool{ false, true }) |flying| {
        for ([_]Angles{
            .{ .yaw = 0, .pitch = 0 },
            .{ .yaw = 200, .pitch = -60 },
            .{ .yaw = 75, .pitch = 40 },
        }) |look| {
            var p: Player = .init(.{ 0.5, 0, 0.5 });
            p.setFlying(flying);
            var input: Player.Input = .{};
            apply(&input, wish, look, flying);
            for (0..30) |_| p.step(EmptyWorld{}, input, look.yaw, look.pitch, dt);
            const v = p.motion.velocity;
            const speed = @sqrt(v[0] * v[0] + v[2] * v[2]);
            try testing.expect(speed > 1);
            try testing.expectApproxEqAbs(0.6, v[0] / speed, 1e-4);
            try testing.expectApproxEqAbs(-0.8, v[2] / speed, 1e-4);
            if (flying) try testing.expectApproxEqAbs(0, v[1], 1e-3);
        }
    }
}

const EmptyWorld = struct {
    pub fn isSolid(_: EmptyWorld, _: i32, _: i32, _: i32) bool {
        return false;
    }

    pub fn isWater(_: EmptyWorld, _: i32, _: i32, _: i32) bool {
        return false;
    }
};

test "turning takes the short way around" {
    try testing.expectApproxEqAbs(0, turn(350, 10, 0.5), 1e-3);
    try testing.expectApproxEqAbs(355, turn(10, 340, 0.5), 1e-3);
    try testing.expectApproxEqAbs(90, turn(10, 90, 1), 1e-3);
}

test "the left button breaks, and places in build mode" {
    var orbit: Orbit = .{};
    try testing.expectEqual(Command.break_start, orbit.leftClick().?);
    orbit.toggleMode(.build);
    try testing.expectEqual(Command.place, orbit.leftClick().?);
    // the modes replace each other
    orbit.toggleMode(.blueprint);
    try testing.expectEqual(null, orbit.leftClick());
    orbit.toggleMode(.blueprint);
    try testing.expectEqual(Mode.normal, orbit.mode);
    orbit.toggleMode(.build);
    // coming back to the view starts afresh, but for the zoom
    orbit.zoom(2);
    const distance = orbit.distance;
    orbit.enter(.{ .yaw = 120 });
    try testing.expectEqual(Command.break_start, orbit.leftClick().?);
    try testing.expectEqual(120, orbit.yaw);
    try testing.expectEqual(distance, orbit.distance);
}
