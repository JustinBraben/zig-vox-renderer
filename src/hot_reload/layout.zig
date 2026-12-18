//! A fingerprint of a type's memory layout, for the hot-reload host: two builds can
//! share an `App` only when its fingerprint matches.
//!
//! It covers field names, offsets, sizes and alignments, integer and float widths, and
//! enum tags, recursing into fields held by value and following pointers a few levels
//! deep (so `World.pool: *Pool` counts). It doesn't use `@typeName`, since the names Zig
//! gives anonymous types can change between builds of the same source.

const std = @import("std");

/// How many pointers deep the fingerprint follows; beyond that only the pointer's own
/// size counts.
const pointer_depth = 3;

pub fn fingerprint(comptime T: type) u64 {
    return comptime blk: {
        @setEvalBranchQuota(100_000_000);
        break :blk hash(T, pointer_depth);
    };
}

fn hash(comptime T: type, comptime depth: u32) u64 {
    @setEvalBranchQuota(100_000_000);
    var h: std.hash.Fnv1a_64 = .init();
    const info = @typeInfo(T);
    h.update(@tagName(info));
    switch (info) {
        .@"struct" => |s| {
            mix(&h, @sizeOf(T));
            mix(&h, @alignOf(T));
            mix(&h, @backingInt(s.layout));
            for (s.field_names, s.field_types, s.field_attrs) |name, Field, attrs| {
                if (attrs.@"comptime") continue;
                h.update(name);
                if (s.layout != .@"packed") mix(&h, @offsetOf(T, name));
                mix(&h, hash(Field, depth));
            }
        },
        .@"union" => |u| {
            mix(&h, @sizeOf(T));
            mix(&h, @alignOf(T));
            mix(&h, @backingInt(u.layout));
            if (u.tag_type) |Tag| mix(&h, hash(Tag, depth));
            for (u.field_names, u.field_types) |name, Field| {
                h.update(name);
                mix(&h, hash(Field, depth));
            }
        },
        .@"enum" => |e| {
            mix(&h, hash(e.tag_type, depth));
            for (e.field_names, e.field_values) |name, value| {
                h.update(name);
                mix(&h, @as(u64, @truncate(@as(u128, @bitCast(@as(i128, value))))));
            }
        },
        .pointer => |p| {
            mix(&h, @backingInt(p.size));
            // an opaque or function pointee has no layout of its own here
            const followed = switch (@typeInfo(p.child)) {
                .@"opaque", .@"fn" => false,
                else => depth > 0,
            };
            if (followed) mix(&h, hash(p.child, depth - 1));
        },
        .array => |a| {
            mix(&h, a.len);
            mix(&h, hash(a.child, depth));
        },
        .vector => |v| {
            mix(&h, v.len);
            mix(&h, hash(v.child, depth));
        },
        .optional => |o| {
            mix(&h, @sizeOf(T));
            mix(&h, hash(o.child, depth));
        },
        .error_union => |e| {
            mix(&h, @sizeOf(T));
            mix(&h, hash(e.payload, depth));
        },
        .int => |i| {
            mix(&h, i.bits);
            mix(&h, @backingInt(i.signedness));
        },
        .float => |f| mix(&h, f.bits),
        // types with no runtime size (e.g. `?noreturn` in some std types) have only their tag
        .noreturn, .@"opaque", .@"fn", .type, .comptime_int, .comptime_float, .enum_literal, .undefined, .null => {},
        // the rest (bool, void, error sets, ...) is told apart by its tag and size
        else => if (@sizeOf(T) > 0) mix(&h, @sizeOf(T)),
    }
    return h.final();
}

fn mix(h: *std.hash.Fnv1a_64, value: u64) void {
    h.update(std.mem.asBytes(&value));
}

test "the fingerprint changes with the layout, not with names of types" {
    const A = struct { x: u32, y: f32 };
    const B = struct { x: u32, y: f32 };
    const Renamed = struct { x: u32, z: f32 };
    const Wider = struct { x: u64, y: f32 };
    try std.testing.expectEqual(fingerprint(A), fingerprint(B));
    try std.testing.expect(fingerprint(A) != fingerprint(Renamed));
    try std.testing.expect(fingerprint(A) != fingerprint(Wider));
}

test "the fingerprint looks behind pointers" {
    const Inner1 = struct { a: u32 };
    const Inner2 = struct { a: u32, b: u32 };
    const Outer1 = struct { p: *Inner1 };
    const Outer2 = struct { p: *Inner2 };
    try std.testing.expect(fingerprint(Outer1) != fingerprint(Outer2));
}

test "self-referencing types terminate" {
    const Node = struct { next: ?*@This(), value: u8 };
    _ = fingerprint(Node);
}
