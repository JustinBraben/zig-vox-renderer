//! The third-person camera: it looks at a focus point from further away, and the mouse
//! is free to point at the world. The wheel zooms, and moving the mouse with the middle
//! button held turns it.
//!
//! Locked, the focus is the player's eye, and W A S D walk relative to the view.
//! Unlocked, the focus stays where it is and W A S D move it instead, at the height it
//! has, which the keys for flying up and down change.
//!
//! What is in the way of the focus is cut away (`Cutaway`), so the camera needn't come
//! closer for a wall or a roof, only for the ground under it.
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
const Cutaway = @import("Cutaway.zig");

const Orbit = @This();

pub const min_distance = 4.0;
pub const max_distance = 48.0;
/// how far (blocks, level) an unlocked camera may go from the player; the terrain loads
/// around it
pub const max_pan = 1024.0;
/// how far up it may go over the player
const max_rise = 64.0;
/// how far up and down the ground and a ceiling are looked for, in blocks
const search = 64;
/// what an unlocked focus in a cave goes up over, in blocks; higher walls stop it
const cave_step = 3;
/// how far from the camera the mouse can point at something
pub const pick_reach = 192.0;
const min_pitch = -85.0;
const max_pitch = 10.0;
/// how much closer (or further) one notch of the wheel goes
const zoom_step = 0.88;
/// how quickly the camera moves out to its distance, and an unlocked focus over what is
/// higher than it and back (1/s)
const ease_rate = 10.0;
/// how long the cutaway stays open after the last block in the way, in seconds, so it
/// doesn't flicker behind the trees of a forest
const hold_seconds = 0.4;
/// kept between the camera and the block behind it, and an unlocked focus and a ceiling
const clearance = 0.25;

pub const Mode = enum {
    /// breaks, and hits shades
    normal,
    /// places, eats and opens, as the right button in first person
    build,
    /// plans blocks for the player to place later (game/Blueprint.zig)
    blueprint,
    /// shows a settlement, and picks what its villagers do (game/Settlements.zig)
    settlement,
};

/// what the camera looks at
focus: Pos = .{ 0, 0, 0 },
/// where an unlocked focus goes back to after passing over something higher
height: f64 = 0,
/// an unlocked focus ran into a hill (or a tree) and is on its way up to its top, past
/// any caves in it
climbing: bool = false,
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
/// how far open the cutaway is, 0 to 1
open: f32 = 0,
/// how long it stays open with nothing in the way, in seconds
hold: f32 = 0,
/// the camera is inside rock, or a wall
buried: bool = false,
/// the middle button is held: the mouse turns the camera
rotating: bool = false,

/// Behind the player's `eye`, locked to them and in the normal mode, at the distance it
/// had before.
pub fn enter(self: *Orbit, eye: Camera) void {
    self.* = .{
        .focus = eye.position,
        .height = eye.position[1],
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
/// unlocked, it moves along `pan`: a `heading`, with 1 up or -1 down. It keeps its
/// height over caves and cliffs, and goes over what is higher.
pub fn update(self: *Orbit, world: anytype, eye: Pos, pan: Vec3, dt: f32) void {
    const ease = 1 - @exp(-ease_rate * dt);
    if (self.locked) {
        self.focus = eye;
        self.height = eye[1];
        self.climbing = false;
    } else {
        // about a screen a second, however far out
        const speed = 6 + self.distance;
        const from = self.focus;
        const was_free = !solidAt(world, from);
        const in_open = was_free and
            ceilingAbove(world, from) == std.math.inf(f64);
        self.focus[0] += pan[0] * speed * dt;
        self.focus[2] += pan[2] * speed * dt;
        const off = self.focus - eye;
        const away = @sqrt(off[0] * off[0] + off[2] * off[2]);
        if (away > max_pan) {
            self.focus[0] = eye[0] + off[0] * max_pan / away;
            self.focus[2] = eye[2] + off[2] * max_pan / away;
        }
        // it waits for the terrain to load, or it could end up inside a hill
        if (columnLoaded(world, from) and !columnLoaded(world, self.focus)) {
            self.focus[0] = from[0];
            self.focus[2] = from[2];
        }
        const y = self.focus[1];
        // from the open it goes over a hill; in a cave, a wall stops it
        if (was_free and !self.climbing and solidAt(world, self.focus)) {
            if (in_open) {
                self.climbing = true;
            } else if (groundBelow(world, self.focus) - from[1] > cave_step) self.focus = from;
        }
        // over what is right below, so on the way down it doesn't go into a hill
        const lowest = Player.eye_height + if (self.climbing)
            surfaceAt(world, self.focus)
        else
            groundBelow(world, self.focus);
        // near enough: it only gets ever closer
        if (y > lowest - 0.05) self.climbing = false;
        if (pan[1] > 0) {
            const ceiling = if (self.climbing)
                std.math.inf(f64)
            else
                ceilingAbove(world, self.focus);
            const highest = @min(eye[1] + max_rise, ceiling - clearance);
            self.height = @max(y, @min(y + pan[1] * speed * dt, highest));
            self.focus[1] = self.height;
        } else if (pan[1] < 0 and y > lowest) {
            self.height = @max(y + pan[1] * speed * dt, lowest);
            self.focus[1] = self.height;
        } else self.focus[1] += (@max(self.height, lowest) - y) * ease;
    }
    const room = self.roomBehind(world);
    // in at once, so no block is ever in between, but out smoothly
    self.shown = if (room < self.shown) room else self.shown + (room - self.shown) * ease;

    self.buried = inRock(world, self.camera().position);
    // an unlocked focus passing through a hill has nothing to be seen
    const hidden = !solidAt(world, self.focus) and self.blocked(world);
    self.hold = if (hidden) hold_seconds else @max(self.hold - dt, 0);
    if (hidden and self.buried) {
        // there's nothing else to see
        self.open = 1;
    } else self.open += (@as(f32, if (self.hold > 0) 1 else 0) - self.open) * ease;
    if (self.open < 0.01 and self.hold == 0) self.open = 0;
}

/// The layer of blocks at the feet of a player with their eye at the focus.
fn floorLayer(self: *const Orbit) i32 {
    // a little up, so standing on a block isn't standing in it
    return @intFromFloat(@floor(self.focus[1] - Player.eye_height + 0.01));
}

/// What isn't drawn, so that the focus is seen.
pub fn cutaway(self: *const Orbit) Cutaway {
    const view = self.camera();
    return .{
        .from = view.position,
        .axis = view.forward(),
        .distance = self.shown,
        .slope = self.open * Cutaway.full_slope,
        .floor = self.floorLayer(),
        .buried = self.buried,
    };
}

/// Whether something that can be cut away is between the camera and a player with their
/// eye at the focus: their head, their body, or either side of them.
fn blocked(self: *const Orbit, world: anytype) bool {
    const solid: SolidOnly(@TypeOf(world)) = .{ .inner = world, .lowest = self.floorLayer() };
    const from = self.camera().position;
    const side = math.fromDirection(self.yaw + 90, 0);
    const spots = [_]Vec3{
        .{ 0, 0, 0 },
        .{ 0, -1, 0 },
        math.scale(side, 0.3),
        math.scale(side, -0.3),
    };
    for (spots) |spot| {
        const target = self.focus + @as(Pos, @floatCast(spot));
        if (solidAt(world, target)) continue;
        const d: Vec3 = @floatCast(from - target);
        const far = math.length(d);
        if (far < 1) continue;
        if (raycast.cast(solid, target, math.scale(d, 1 / far), far) != null) return true;
    }
    return false;
}

/// The camera to draw from.
pub fn camera(self: *const Orbit) Camera {
    var view: Camera = .{ .yaw = self.yaw, .pitch = self.pitch };
    view.position = self.focus - @as(Pos, @floatCast(math.scale(view.forward(), self.shown)));
    return view;
}

/// How far back from the focus the camera can go, up to `distance`: only the ground under
/// the player stops it, as the rest is cut away.
fn roomBehind(self: *const Orbit, world: anytype) f32 {
    const back = -math.fromDirection(self.yaw, self.pitch);
    const solid: SolidOnly(@TypeOf(world)) = .{ .inner = world, .below = self.floorLayer() };
    const hit = raycast.cast(solid, self.focus, back, self.distance) orelse return self.distance;
    // an unlocked focus passing through a hill: nothing to stay in front of
    if (hit.distance == 0) return self.distance;
    return @max(hit.distance - clearance, 0);
}

/// The blocks that hide the player or stop the camera: grass and flowers don't.
fn SolidOnly(comptime World: type) type {
    return struct {
        inner: World,
        /// only the layers from this one up, and under this one
        lowest: i32 = std.math.minInt(i32),
        below: i32 = std.math.maxInt(i32),

        pub fn getBlock(self: @This(), x: i32, y: i32, z: i32) ?BlockId {
            const id = self.inner.getBlock(x, y, z) orelse return null;
            return if (id.isSolid() and y >= self.lowest and y < self.below) id else .air;
        }
    };
}

/// The top of the ground at `p`: under it, or over it when `p` is inside a block.
fn groundBelow(world: anytype, p: Pos) f64 {
    const x: i32 = @intFromFloat(@floor(p[0]));
    const z: i32 = @intFromFloat(@floor(p[2]));
    var y: i32 = @intFromFloat(@floor(p[1]));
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

/// Whether the terrain at `p` is loaded, whatever its height.
fn columnLoaded(world: anytype, p: Pos) bool {
    return world.getBlock(
        @intFromFloat(@floor(p[0])),
        0,
        @intFromFloat(@floor(p[2])),
    ) != null;
}

fn solidAt(world: anytype, p: Pos) bool {
    return world.isSolid(
        @intFromFloat(@floor(p[0])),
        @intFromFloat(@floor(p[1])),
        @intFromFloat(@floor(p[2])),
    );
}

/// In a block that nothing can be seen from: not in a tree.
fn inRock(world: anytype, p: Pos) bool {
    const id = world.getBlock(
        @intFromFloat(@floor(p[0])),
        @intFromFloat(@floor(p[1])),
        @intFromFloat(@floor(p[2])),
    ) orelse return false;
    return id.isOpaque() and !id.isTree();
}

/// The top of the highest ground at `p`, whatever is under it.
fn surfaceAt(world: anytype, p: Pos) f64 {
    const x: i32 = @intFromFloat(@floor(p[0]));
    const z: i32 = @intFromFloat(@floor(p[2]));
    var y = @as(i32, @intFromFloat(@floor(p[1]))) + search;
    for (0..2 * search) |_| {
        if (world.isSolid(x, y - 1, z)) break;
        y -= 1;
    }
    return @floatFromInt(y);
}

/// The underside of the rock over `p`, as far as an unlocked camera can go. Trees don't
/// count, so it can go up out of them.
fn ceilingAbove(world: anytype, p: Pos) f64 {
    const x: i32 = @intFromFloat(@floor(p[0]));
    const z: i32 = @intFromFloat(@floor(p[2]));
    var y: i32 = @intFromFloat(@floor(p[1]));
    // on its way out of a hill, nothing holds it back
    if (world.isSolid(x, y, z)) return std.math.inf(f64);
    for (0..search) |_| {
        y += 1;
        const id = world.getBlock(x, y, z) orelse continue;
        if (id.isSolid() and !id.isTree()) return @floatFromInt(y);
    }
    return std.math.inf(f64);
}

/// What the left button does at once, if anything: breaks (or hits), or in build mode
/// what the right button does in first person.
pub fn leftClick(self: *const Orbit) ?Command {
    return switch (self.mode) {
        .normal => .break_start,
        .build => .place,
        .blueprint, .settlement => null,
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

/// Sets `input` to move along `wish` (in the world, at most 1 long) while the player
/// looks along `look`: walking and flying go by where they look. Walking, only the level
/// part of `wish` counts; flying, the rest adds to what `input` has for up and down.
pub fn apply(input: *Player.Input, wish: Vec3, look: Angles, flying: bool) void {
    input.forward = math.dot(wish, math.fromDirection(look.yaw, 0));
    input.right = math.dot(wish, math.fromDirection(look.yaw + 90, 0));
    if (flying) {
        // flying forward climbs or dives along the look: undo that
        const pitch = std.math.degreesToRadians(look.pitch);
        input.up += wish[1] - input.forward * @tan(pitch);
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

/// Flat ground, loaded up to x = 40 only.
const EdgeWorld = struct {
    pub fn getBlock(_: EdgeWorld, x: i32, y: i32, _: i32) ?BlockId {
        if (x >= 40) return null;
        return if (y < 0) .stone else .air;
    }

    pub fn isSolid(self: EdgeWorld, x: i32, y: i32, z: i32) bool {
        return (self.getBlock(x, y, z) orelse return false).isSolid();
    }
};

test "an unlocked camera waits where the terrain isn't loaded" {
    const eye: Pos = .{ 0.5, Player.eye_height, 0.5 };
    var orbit: Orbit = .{ .focus = eye, .height = eye[1], .locked = false };
    for (0..300) |_| orbit.update(EdgeWorld{}, eye, .{ 1, 0, 0 }, 0.02);
    try testing.expect(orbit.focus[0] > 38 and orbit.focus[0] < 40);
    // back again, or on when it isn't loaded where it is either
    orbit.update(EdgeWorld{}, eye, .{ -1, 0, 0 }, 0.1);
    try testing.expect(orbit.focus[0] < 38.5);
    orbit.focus[0] = 50;
    orbit.update(EdgeWorld{}, eye, .{ 1, 0, 0 }, 0.1);
    try testing.expect(orbit.focus[0] > 51);
}

/// Ground below y = 0, with a cave 30 deep that is open to the sky for x in 10..20, a
/// hill 12 high for x in 30..40 with a cave from y = 2 to 6 for x in 32..38, a tree 8 high at
/// x = 50, and a ceiling at y = 10 from x = 60 on.
const HillWorld = struct {
    pub fn getBlock(_: HillWorld, x: i32, y: i32, _: i32) ?BlockId {
        if (x >= 10 and x < 20 and y >= -30 and y < 0) return .air;
        if (y < 0) return .stone;
        if (x >= 30 and x < 40 and y < 12) {
            return if (x >= 32 and x < 38 and y >= 2 and y < 6) .air else .stone;
        }
        if (x == 50 and y < 8) return .leaves;
        if (x >= 60 and y == 10) return .stone;
        return .air;
    }

    pub fn isSolid(self: HillWorld, x: i32, y: i32, z: i32) bool {
        return self.getBlock(x, y, z).?.isSolid();
    }
};

/// Unlocked over (`x`, 0), `up` over the player's eye at x = 25.
fn unlockedAt(x: f64, up: f64) Orbit {
    const y = Player.eye_height + up;
    return .{ .focus = .{ x, y, 0.5 }, .height = y, .locked = false, .distance = 10 };
}

const hill_eye: Pos = .{ 25.5, Player.eye_height, 0.5 };

fn runFor(orbit: *Orbit, pan: Vec3, seconds: f32) void {
    const dt = 1.0 / 60.0;
    var t: f32 = 0;
    while (t < seconds) : (t += dt) orbit.update(HillWorld{}, hill_eye, pan, dt);
}

test "an unlocked camera keeps its height over a cave" {
    // unlocked where the player stands, and panned over the hole and beyond
    var orbit: Orbit = .{ .distance = 10 };
    orbit.update(HillWorld{}, hill_eye, .{ 0, 0, 0 }, 0.01);
    orbit.locked = false;
    while (orbit.focus[0] > 0) {
        orbit.update(HillWorld{}, hill_eye, .{ -1, 0, 0 }, 1.0 / 60.0);
        try testing.expectApproxEqAbs(Player.eye_height, orbit.focus[1], 1e-3);
    }
    // and waiting there
    orbit = unlockedAt(15.5, 5);
    runFor(&orbit, .{ 0, 0, 0 }, 3);
    try testing.expectApproxEqAbs(Player.eye_height + 5, orbit.focus[1], 1e-3);
}

test "an unlocked camera goes over a hill, not into it, and back to its height" {
    var orbit = unlockedAt(28.5, 0);
    var highest: f64 = 0;
    while (orbit.focus[0] < 44) {
        orbit.update(HillWorld{}, hill_eye, .{ 0.2, 0, 0 }, 1.0 / 60.0);
        highest = @max(highest, orbit.focus[1]);
    }
    try testing.expectApproxEqAbs(12 + Player.eye_height, highest, 0.1);
    runFor(&orbit, .{ 0, 0, 0 }, 2);
    try testing.expectApproxEqAbs(Player.eye_height, orbit.focus[1], 1e-2);

    // on top, the height it had is that of the cave inside: it stays out
    orbit = unlockedAt(35.5, 12);
    orbit.height = 4;
    runFor(&orbit, .{ 0, 0, 0 }, 3);
    try testing.expectApproxEqAbs(12 + Player.eye_height, orbit.focus[1], 1e-2);
}

test "an unlocked camera moves up and down, to the ground, a ceiling and its limit" {
    // it stays where it's let go
    var orbit = unlockedAt(25.5, 0);
    runFor(&orbit, .{ 0, 1, 0 }, 0.5);
    const there = orbit.focus[1];
    try testing.expectApproxEqAbs(Player.eye_height + 8, there, 0.5);
    runFor(&orbit, .{ 0, 0, 0 }, 2);
    try testing.expectApproxEqAbs(there, orbit.focus[1], 1e-6);
    runFor(&orbit, .{ 0, 1, 0 }, 20);
    try testing.expectApproxEqAbs(hill_eye[1] + max_rise, orbit.focus[1], 1e-3);
    runFor(&orbit, .{ 0, -1, 0 }, 20);
    try testing.expectApproxEqAbs(Player.eye_height, orbit.focus[1], 1e-3);
    // into the cave through its opening
    orbit = unlockedAt(15.5, 0);
    runFor(&orbit, .{ 0, -1, 0 }, 5);
    try testing.expectApproxEqAbs(-30 + Player.eye_height, orbit.focus[1], 1e-3);
    // under the ceiling
    orbit = unlockedAt(65.5, 0);
    runFor(&orbit, .{ 0, 1, 0 }, 5);
    try testing.expectApproxEqAbs(10 - clearance, orbit.focus[1], 1e-3);
    // in the hill's cave, its wall stops it instead of sending it out
    orbit = unlockedAt(35.5, 2);
    runFor(&orbit, .{ 1, 0, 0 }, 2);
    try testing.expect(orbit.focus[0] > 37 and orbit.focus[0] < 38);
    try testing.expectApproxEqAbs(2 + Player.eye_height, orbit.focus[1], 1e-2);
    // but up through a tree
    orbit = unlockedAt(50.5, 0);
    runFor(&orbit, .{ 0, 1, 0 }, 1);
    try testing.expect(orbit.focus[1] > 10);
}

test "a wall in the way is cut away, and grass isn't" {
    // level, looking down -Z, so the camera is towards the wall at z = 5
    var orbit: Orbit = .{ .pitch = 0 };
    const eye: Pos = .{ 0.5, Player.eye_height, 0.5 };
    orbit.update(TestWorld{}, eye, .{ 0, 0, 0 }, 0.01);
    try testing.expectEqual(16, orbit.shown);
    // in the wall, so all at once
    try testing.expect(orbit.buried);
    try testing.expect(orbit.cutaway().hides(.{ 0, 1, 8 }));
    try testing.expect(orbit.cutaway().hides(.{ 0, 0, 5 }));
    try testing.expect(!orbit.cutaway().hides(.{ 0, -1, 5 }));
    // turned around, only grass is in the way: it closes, but not at once
    orbit.yaw = 180;
    orbit.update(TestWorld{}, eye, .{ 0, 0, 0 }, 0.01);
    try testing.expect(orbit.open > 0.9);
    for (0..200) |_| orbit.update(TestWorld{}, eye, .{ 0, 0, 0 }, 0.01);
    try testing.expectEqual(0, orbit.open);
    try testing.expectEqual(0, orbit.cutaway().slope);
}

test "the ground brings the camera in, and it eases back out" {
    // from below, so the camera would go under the ground
    var orbit: Orbit = .{ .pitch = 10, .yaw = 180 };
    const eye: Pos = .{ 0.5, Player.eye_height, 0.5 };
    orbit.update(TestWorld{}, eye, .{ 0, 0, 0 }, 0.01);
    try testing.expect(orbit.camera().position[1] > 0);
    try testing.expect(orbit.shown < 12);
    orbit.pitch = 0;
    orbit.update(TestWorld{}, eye, .{ 0, 0, 0 }, 0.01);
    try testing.expect(orbit.shown < 16);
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
    pub fn solidWidth(_: EmptyWorld, _: i32, _: i32, _: i32) f32 {
        return 0;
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
