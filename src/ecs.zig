//! A small entity component system in the style of EnTT: entities are versioned
//! handles, each component type lives in its own sparse set, and views walk the
//! entities that have all of some components.
//!
//! Unlike EnTT, the component types are fixed when the registry type is made
//! (`Registry(.{ Position, Velocity })`), so each storage is typed and found at
//! compile time instead of by a type id at run time. Asking for a type that isn't in
//! the list is a compile error.
//!
//! Pointers from `emplace`, `get`, `tryGet` and views stay good until a component of
//! that type is next added (its storage may move as it grows) or removed (removal swaps
//! the last one into the hole).
//!
//! Views walk their entities from the back, so the entity a view is on may be destroyed
//! or have components removed without upsetting the walk. Adding the walked components
//! to other entities is fine too (they're not visited). Removing them from *other*
//! entities in the middle of a walk can make it visit one twice or skip one.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// A handle to an entity. The version changes each time its index is reused, so a
/// handle to a destroyed entity stays invalid (until the version wraps around, after
/// 4096 reuses of the same index).
pub const Entity = packed struct(u32) {
    index: Index,
    version: Version,

    pub const Index = u20;
    pub const Version = u12;

    pub fn eql(a: Entity, b: Entity) bool {
        return @as(u32, @bitCast(a)) == @as(u32, @bitCast(b));
    }
};

/// The components of type `T`, packed together: `entities[i]` has `values[i]`.
/// `sparse` finds an entity's place in them by its index.
pub fn SparseSet(comptime T: type) type {
    return struct {
        const Self = @This();
        const none = std.math.maxInt(u32);

        /// place in `entities` and `values` for each entity index, or `none`
        sparse: std.ArrayList(u32) = .empty,
        entities: std.ArrayList(Entity) = .empty,
        values: std.ArrayList(T) = .empty,

        pub fn deinit(self: *Self, allocator: Allocator) void {
            self.sparse.deinit(allocator);
            self.entities.deinit(allocator);
            self.values.deinit(allocator);
        }

        pub fn len(self: *const Self) usize {
            return self.entities.items.len;
        }

        fn find(self: *const Self, e: Entity) ?u32 {
            if (e.index >= self.sparse.items.len) return null;
            const i = self.sparse.items[e.index];
            if (i == none or !self.entities.items[i].eql(e)) return null;
            return i;
        }

        pub fn contains(self: *const Self, e: Entity) bool {
            return self.find(e) != null;
        }

        pub fn get(self: *Self, e: Entity) ?*T {
            return &self.values.items[self.find(e) orelse return null];
        }

        pub fn getConst(self: *const Self, e: Entity) ?*const T {
            return &self.values.items[self.find(e) orelse return null];
        }

        /// Gives `e` a `T`; it mustn't have one already.
        pub fn add(self: *Self, allocator: Allocator, e: Entity, value: T) !*T {
            assert(!self.contains(e));
            if (e.index >= self.sparse.items.len) {
                const old = self.sparse.items.len;
                try self.sparse.resize(allocator, @as(usize, e.index) + 1);
                @memset(self.sparse.items[old..], none);
            }
            try self.entities.ensureUnusedCapacity(allocator, 1);
            try self.values.ensureUnusedCapacity(allocator, 1);
            self.sparse.items[e.index] = @intCast(self.entities.items.len);
            self.entities.appendAssumeCapacity(e);
            self.values.appendAssumeCapacity(value);
            return &self.values.items[self.values.items.len - 1];
        }

        /// Takes away `e`'s `T`, moving the last one into its place. Returns whether it
        /// had one.
        pub fn remove(self: *Self, e: Entity) bool {
            const i = self.find(e) orelse return false;
            const last = self.entities.items[self.entities.items.len - 1];
            _ = self.entities.swapRemove(i);
            _ = self.values.swapRemove(i);
            // when `e` was the last one this is undone just below
            self.sparse.items[last.index] = i;
            self.sparse.items[e.index] = none;
            return true;
        }

        pub fn clear(self: *Self) void {
            @memset(self.sparse.items, none);
            self.entities.clearRetainingCapacity();
            self.values.clearRetainingCapacity();
        }
    };
}

/// A registry of entities with components of the types in `components` (a tuple of
/// distinct types, e.g. `.{ Position, Velocity }`). Zero-sized types work as tags.
pub fn Registry(comptime components: anytype) type {
    comptime {
        for (0..components.len) |i| {
            for (i + 1..components.len) |j| {
                if (components[i] == components[j]) @compileError("component " ++ @typeName(components[i]) ++ " is listed twice");
            }
        }
    }

    const Storages = blk: {
        var types: [components.len]type = undefined;
        for (&types, 0..) |*t, i| t.* = SparseSet(components[i]);
        const final = types;
        break :blk @Tuple(&final);
    };

    return struct {
        const Self = @This();

        const Slot = struct {
            version: Entity.Version = 0,
            alive: bool = false,
        };

        allocator: Allocator,
        /// every entity index handed out so far
        slots: std.ArrayList(Slot) = .empty,
        /// indices of destroyed entities, to reuse; has room for every slot
        free: std.ArrayList(Entity.Index) = .empty,
        storages: Storages,

        pub fn init(allocator: Allocator) Self {
            var storages: Storages = undefined;
            inline for (0..components.len) |i| storages[i] = .{};
            return .{ .allocator = allocator, .storages = storages };
        }

        pub fn deinit(self: *Self) void {
            inline for (0..components.len) |i| self.storages[i].deinit(self.allocator);
            self.slots.deinit(self.allocator);
            self.free.deinit(self.allocator);
        }

        fn indexOf(comptime T: type) usize {
            return comptime blk: {
                for (0..components.len) |i| {
                    if (components[i] == T) break :blk i;
                }
                @compileError(@typeName(T) ++ " is not a component of this registry");
            };
        }

        /// The packed storage of `T`, for walking all of them at once.
        pub fn storage(self: *Self, comptime T: type) *SparseSet(T) {
            return &self.storages[comptime indexOf(T)];
        }

        pub fn storageConst(self: *const Self, comptime T: type) *const SparseSet(T) {
            return &self.storages[comptime indexOf(T)];
        }

        /// A new entity without components.
        pub fn create(self: *Self) !Entity {
            if (self.free.pop()) |index| {
                const slot = &self.slots.items[index];
                slot.alive = true;
                return .{ .index = index, .version = slot.version };
            }
            if (self.slots.items.len > std.math.maxInt(Entity.Index)) return error.TooManyEntities;
            const index: Entity.Index = @intCast(self.slots.items.len);
            // so `destroy` can't fail
            try self.free.ensureTotalCapacity(self.allocator, @as(usize, index) + 1);
            try self.slots.append(self.allocator, .{ .alive = true });
            return .{ .index = index, .version = 0 };
        }

        /// Whether `e` is alive: created and not destroyed since.
        pub fn valid(self: *const Self, e: Entity) bool {
            if (e.index >= self.slots.items.len) return false;
            const slot = self.slots.items[e.index];
            return slot.alive and slot.version == e.version;
        }

        /// Takes away `e` and all its components; `e` must be alive.
        pub fn destroy(self: *Self, e: Entity) void {
            assert(self.valid(e));
            inline for (0..components.len) |i| _ = self.storages[i].remove(e);
            const slot = &self.slots.items[e.index];
            slot.alive = false;
            slot.version +%= 1;
            self.free.appendAssumeCapacity(e.index);
        }

        /// Destroys every entity; their handles all become invalid.
        pub fn clear(self: *Self) void {
            inline for (0..components.len) |i| self.storages[i].clear();
            for (self.slots.items, 0..) |*slot, index| {
                if (!slot.alive) continue;
                slot.alive = false;
                slot.version +%= 1;
                self.free.appendAssumeCapacity(@intCast(index));
            }
        }

        /// How many entities are alive.
        pub fn alive(self: *const Self) usize {
            return self.slots.items.len - self.free.items.len;
        }

        /// Gives `e` (alive, without a `T` yet) the component `value`.
        pub fn emplace(self: *Self, comptime T: type, e: Entity, value: T) !*T {
            assert(self.valid(e));
            return self.storage(T).add(self.allocator, e, value);
        }

        /// Takes away `e`'s `T`; returns whether it had one.
        pub fn remove(self: *Self, comptime T: type, e: Entity) bool {
            return self.storage(T).remove(e);
        }

        pub fn has(self: *const Self, comptime T: type, e: Entity) bool {
            return self.storageConst(T).contains(e);
        }

        /// Whether `e` has every component in the tuple `types`.
        pub fn hasAll(self: *const Self, comptime types: anytype, e: Entity) bool {
            inline for (types) |T| {
                if (!self.has(T, e)) return false;
            }
            return true;
        }

        /// `e`'s `T`, which it must have.
        pub fn get(self: *Self, comptime T: type, e: Entity) *T {
            return self.storage(T).get(e).?;
        }

        pub fn tryGet(self: *Self, comptime T: type, e: Entity) ?*T {
            return self.storage(T).get(e);
        }

        /// How many entities have a `T`.
        pub fn len(self: *const Self, comptime T: type) usize {
            return self.storageConst(T).len();
        }

        /// The entities with every component in the tuple `includes`:
        /// `var it = registry.view(.{ A, B }); while (it.next()) |e| it.get(A, e)...`
        pub fn view(self: *Self, comptime includes: anytype) View(*Self, includes) {
            const driver = self.smallest(includes);
            return .{
                .registry = self,
                .driver = driver,
                .index = driver.items.len,
            };
        }

        /// `view`, giving out const pointers.
        pub fn viewConst(
            self: *const Self,
            comptime includes: anytype,
        ) View(
            *const Self,
            includes,
        ) {
            const driver = self.smallest(includes);
            return .{
                .registry = self,
                .driver = driver,
                .index = driver.items.len,
            };
        }

        /// The entities of the smallest storage among `includes`, to walk.
        fn smallest(self: *const Self, comptime includes: anytype) *const std.ArrayList(Entity) {
            var driver: *const std.ArrayList(Entity) = &self.storageConst(includes[0]).entities;
            inline for (includes) |T| {
                const entities = &self.storageConst(T).entities;
                if (entities.items.len < driver.items.len) driver = entities;
            }
            return driver;
        }

        fn View(comptime Ptr: type, comptime includes: anytype) type {
            comptime {
                if (includes.len == 0) @compileError("a view needs at least one component");
                for (0..includes.len) |i| _ = indexOf(includes[i]);
            }
            const mutable = !@typeInfo(Ptr).pointer.attrs.@"const";
            return struct {
                const ViewSelf = @This();

                registry: Ptr,
                driver: *const std.ArrayList(Entity),
                /// one past the next place in `driver` to look at
                index: usize,

                pub fn next(self: *ViewSelf) ?Entity {
                    self.index = @min(self.index, self.driver.items.len);
                    while (self.index > 0) {
                        self.index -= 1;
                        const e = self.driver.items[self.index];
                        if (self.registry.hasAll(includes, e)) return e;
                    }
                    return null;
                }

                /// `e`'s `T`, for `T` among the view's components.
                pub fn get(
                    self: ViewSelf,
                    comptime T: type,
                    e: Entity,
                ) if (mutable) *T else *const T {
                    comptime {
                        for (0..includes.len) |i| {
                            if (includes[i] == T) break;
                        } else @compileError(@typeName(T) ++ " is not in this view");
                    }
                    return if (mutable) self.registry.storage(T).get(e).? else self.registry.storageConst(T).getConst(e).?;
                }
            };
        }
    };
}

const testing = std.testing;

const Position = struct { x: f32, y: f32 };
const Velocity = struct { x: f32, y: f32 };
const Frozen = struct {};
const TestRegistry = Registry(.{ Position, Velocity, Frozen });

test "destroyed handles stay invalid when their index is reused" {
    var reg: TestRegistry = .init(testing.allocator);
    defer reg.deinit();
    const a = try reg.create();
    const b = try reg.create();
    try testing.expect(reg.valid(a) and reg.valid(b));
    try testing.expectEqual(2, reg.alive());

    reg.destroy(a);
    try testing.expect(!reg.valid(a));
    const c = try reg.create();
    try testing.expectEqual(a.index, c.index);
    try testing.expect(!c.eql(a));
    try testing.expect(reg.valid(c) and !reg.valid(a));
    try testing.expect(!reg.valid(.{ .index = 99, .version = 0 }));
}

test "components are added, read, removed, and go with their entity" {
    var reg: TestRegistry = .init(testing.allocator);
    defer reg.deinit();
    const a = try reg.create();
    const b = try reg.create();
    _ = try reg.emplace(Position, a, .{ .x = 1, .y = 2 });
    _ = try reg.emplace(Position, b, .{ .x = 3, .y = 4 });
    _ = try reg.emplace(Velocity, b, .{ .x = 5, .y = 6 });

    try testing.expect(reg.has(Position, a) and !reg.has(Velocity, a));
    try testing.expect(reg.hasAll(.{ Position, Velocity }, b));
    try testing.expectEqual(null, reg.tryGet(Velocity, a));
    reg.get(Position, a).x = 10;
    try testing.expectEqual(10, reg.get(Position, a).x);

    // removing the first moves the last into its place
    try testing.expect(reg.remove(Position, a));
    try testing.expect(!reg.remove(Position, a));
    try testing.expectEqual(1, reg.len(Position));
    try testing.expectEqual(3, reg.get(Position, b).x);

    reg.destroy(b);
    try testing.expectEqual(0, reg.len(Position));
    try testing.expectEqual(0, reg.len(Velocity));
    // a new entity in b's place has none of b's components
    const c = try reg.create();
    try testing.expect(!reg.has(Position, c));
}

test "a view walks the entities with all its components, and may destroy them" {
    var reg: TestRegistry = .init(testing.allocator);
    defer reg.deinit();
    var moving: [5]Entity = undefined;
    for (0..10) |i| {
        const e = try reg.create();
        const f: f32 = @floatFromInt(i);
        _ = try reg.emplace(Position, e, .{ .x = f, .y = 0 });
        if (i % 2 == 0) {
            _ = try reg.emplace(Velocity, e, .{ .x = 1, .y = 1 });
            moving[i / 2] = e;
        }
    }

    var it = reg.view(.{ Position, Velocity });
    var seen: usize = 0;
    while (it.next()) |e| : (seen += 1) {
        const p = it.get(Position, e);
        p.x += it.get(Velocity, e).x;
    }
    try testing.expectEqual(5, seen);
    for (moving, 0..) |e, i| try testing.expectEqual(
        @as(f32, @floatFromInt(2 * i + 1)),
        reg.get(Position, e).x,
    );

    // destroying the one it's on visits every other once
    var walk = reg.view(.{Position});
    seen = 0;
    while (walk.next()) |e| : (seen += 1) {
        if (reg.has(Velocity, e)) reg.destroy(e);
    }
    try testing.expectEqual(10, seen);
    try testing.expectEqual(5, reg.len(Position));
    try testing.expectEqual(0, reg.len(Velocity));

    var none = reg.viewConst(.{ Position, Velocity });
    try testing.expectEqual(null, none.next());
}

test "tags take no room, and clear invalidates everything" {
    var reg: TestRegistry = .init(testing.allocator);
    defer reg.deinit();
    const a = try reg.create();
    const b = try reg.create();
    _ = try reg.emplace(Frozen, a, .{});
    _ = try reg.emplace(Position, b, .{ .x = 0, .y = 0 });
    try testing.expect(reg.has(Frozen, a) and !reg.has(Frozen, b));

    reg.clear();
    try testing.expectEqual(0, reg.alive());
    try testing.expect(!reg.valid(a) and !reg.valid(b));
    try testing.expectEqual(0, reg.len(Position));
    const c = try reg.create();
    try testing.expect(!reg.has(Frozen, c) and !reg.has(Position, c));
}
