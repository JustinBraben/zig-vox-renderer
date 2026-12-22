//! Processes in the style of EnTT's `basic_process`: work that runs a little each
//! tick, over many frames, until it succeeds, fails or is aborted.
//!
//! A process wraps a value of any type `T` with
//! `pub fn update(self: *T, delta_ns: u64, ctx: Context, control: *Control) void`,
//! which calls `control.succeed()`, `control.fail()` or `control.pause()` to change
//! its own state. `T` may also have any of these, and each runs at most once:
//!
//! * `pub fn succeeded(self: *T, ctx: Context) void`: right after the update that
//!   succeeded, in the same tick.
//! * `pub fn failed(self: *T, ctx: Context) void`: right after the update that failed,
//!   in the same tick.
//! * `pub fn aborted(self: *T, ctx: Context) void`: in the first tick after `abort`,
//!   or straight away with `abortNow`.
//! * `pub fn deinit(self: *T) void`: when the process is destroyed, however it ended.
//!
//! A plain function `fn (delta_ns: u64, ctx: Context, control: *Control) void` works
//! as a process too, like EnTT's lambda adaptor.
//!
//! `Context` takes the place of EnTT's `void *data`: whatever the updates need,
//! typed (e.g. `*Game`), or `void`. Time is in nanoseconds, like `now_ns`.
//!
//! Unlike EnTT, a process that hasn't run yet can be aborted too.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const State = enum(u8) {
    /// not ticked yet
    idle,
    running,
    paused,
    /// asked to end; its hook runs at the end of this tick
    succeeded,
    failed,
    aborted,
    /// ended with success, its hook has run
    finished,
    /// ended with a failure or an abort, its hook has run
    rejected,
};

/// A process's state, which its `update` changes through the methods below.
pub const Control = struct {
    state: State = .idle,

    /// Whether it is running or paused.
    pub fn alive(self: Control) bool {
        return self.state == .running or self.state == .paused;
    }

    /// Ends it with success, if it is alive.
    pub fn succeed(self: *Control) void {
        if (self.alive()) self.state = .succeeded;
    }

    /// Ends it with a failure, if it is alive.
    pub fn fail(self: *Control) void {
        if (self.alive()) self.state = .failed;
    }

    /// Stops its updates, if it is alive.
    pub fn pause(self: *Control) void {
        if (self.alive()) self.state = .paused;
    }

    /// Lets a paused one update again.
    pub fn unpause(self: *Control) void {
        if (self.state == .paused) self.state = .running;
    }

    /// Ends it with an abort, if it is alive or hasn't run yet.
    pub fn abort(self: *Control) void {
        if (self.alive() or self.state == .idle) self.state = .aborted;
    }
};

/// A process whose updates and hooks get a `Context`. It owns a copy of the value it
/// was made from, on the heap; `destroy` frees it.
pub fn Process(comptime Context: type) type {
    return struct {
        const Self = @This();

        /// A function that can be a process by itself.
        pub const UpdateFn = fn (delta_ns: u64, ctx: Context, control: *Control) void;

        control: Control = .{},
        ptr: *anyopaque,
        vtable: *const VTable,

        const VTable = struct {
            update: *const fn (*anyopaque, u64, Context, *Control) void,
            succeeded: *const fn (*anyopaque, Context) void,
            failed: *const fn (*anyopaque, Context) void,
            aborted: *const fn (*anyopaque, Context) void,
            destroy: *const fn (*anyopaque, Allocator) void,
        };

        /// Wraps an `UpdateFn`.
        const FnProcess = struct {
            func: *const UpdateFn,

            pub fn update(self: *FnProcess, delta_ns: u64, ctx: Context, control: *Control) void {
                self.func(delta_ns, ctx, control);
            }
        };

        fn Wrapped(comptime V: type) type {
            return switch (@typeInfo(V)) {
                .@"fn" => FnProcess,
                .pointer => |p| if (@typeInfo(p.child) == .@"fn") FnProcess else V,
                else => V,
            };
        }

        fn Impl(comptime T: type) type {
            if (!@hasDecl(T, "update")) {
                @compileError(@typeName(T) ++ " has no update(self, delta_ns, ctx, control) to be a process");
            }
            return struct {
                const vtable: VTable = .{
                    .update = updateFn,
                    .succeeded = succeededFn,
                    .failed = failedFn,
                    .aborted = abortedFn,
                    .destroy = destroyFn,
                };

                fn cast(ptr: *anyopaque) *T {
                    return @ptrCast(@alignCast(ptr));
                }

                fn updateFn(ptr: *anyopaque, delta_ns: u64, ctx: Context, control: *Control) void {
                    cast(ptr).update(delta_ns, ctx, control);
                }

                fn succeededFn(ptr: *anyopaque, ctx: Context) void {
                    if (@hasDecl(T, "succeeded")) cast(ptr).succeeded(ctx);
                }

                fn failedFn(ptr: *anyopaque, ctx: Context) void {
                    if (@hasDecl(T, "failed")) cast(ptr).failed(ctx);
                }

                fn abortedFn(ptr: *anyopaque, ctx: Context) void {
                    if (@hasDecl(T, "aborted")) cast(ptr).aborted(ctx);
                }

                fn destroyFn(ptr: *anyopaque, allocator: Allocator) void {
                    const self = cast(ptr);
                    if (@hasDecl(T, "deinit")) self.deinit();
                    allocator.destroy(self);
                }
            };
        }

        /// A process that runs `value`: a struct with an `update` (copied to the heap),
        /// or an `UpdateFn`.
        pub fn create(allocator: Allocator, value: anytype) Allocator.Error!Self {
            const T = Wrapped(@TypeOf(value));
            const p = try allocator.create(T);
            p.* = if (T == FnProcess) .{ .func = value } else value;
            return .{ .ptr = p, .vtable = &Impl(T).vtable };
        }

        /// Frees the value, after its `deinit` if it has one. No other hook runs.
        pub fn destroy(self: *Self, allocator: Allocator) void {
            self.vtable.destroy(self.ptr, allocator);
            self.* = undefined;
        }

        /// The value it was made from, which must be a `T`.
        pub fn inner(self: *Self, comptime T: type) *T {
            assert(self.vtable == &Impl(T).vtable);
            return @ptrCast(@alignCast(self.ptr));
        }

        /// Updates it if it is running (or hasn't run yet), then runs the hook for how it
        /// ended, if it ended in this tick.
        pub fn tick(self: *Self, delta_ns: u64, ctx: Context) void {
            switch (self.control.state) {
                .idle, .running => {
                    self.control.state = .running;
                    self.vtable.update(self.ptr, delta_ns, ctx, &self.control);
                },
                else => {},
            }
            switch (self.control.state) {
                .succeeded => {
                    self.vtable.succeeded(self.ptr, ctx);
                    self.control.state = .finished;
                },
                .failed => {
                    self.vtable.failed(self.ptr, ctx);
                    self.control.state = .rejected;
                },
                .aborted => {
                    self.vtable.aborted(self.ptr, ctx);
                    self.control.state = .rejected;
                },
                else => {},
            }
        }

        /// Ends it with an abort in its next tick.
        pub fn abort(self: *Self) void {
            self.control.abort();
        }

        /// Ends it with an abort and runs its `aborted` hook now.
        pub fn abortNow(self: *Self, ctx: Context) void {
            self.control.abort();
            if (self.control.state == .aborted) self.tick(0, ctx);
        }

        pub fn succeed(self: *Self) void {
            self.control.succeed();
        }

        pub fn fail(self: *Self) void {
            self.control.fail();
        }

        pub fn pause(self: *Self) void {
            self.control.pause();
        }

        pub fn unpause(self: *Self) void {
            self.control.unpause();
        }

        /// Whether it is running or paused.
        pub fn alive(self: *const Self) bool {
            return self.control.alive();
        }

        /// Whether it ended with success.
        pub fn finished(self: *const Self) bool {
            return self.control.state == .finished;
        }

        pub fn paused(self: *const Self) bool {
            return self.control.state == .paused;
        }

        /// Whether it ended with a failure or an abort.
        pub fn rejected(self: *const Self) bool {
            return self.control.state == .rejected;
        }
    };
}

const testing = std.testing;

/// Counts its updates and hooks into `Calls`.
const Calls = struct {
    updates: u32 = 0,
    delta_ns: u64 = 0,
    succeeded: u32 = 0,
    failed: u32 = 0,
    aborted: u32 = 0,
    deinit: u32 = 0,
};

const Counter = struct {
    calls: *Calls,
    /// what to do on this many'th update
    end_on: u32 = std.math.maxInt(u32),
    end_with: enum { succeed, fail } = .succeed,

    pub fn update(self: *Counter, delta_ns: u64, ctx: void, control: *Control) void {
        _ = ctx;
        self.calls.updates += 1;
        self.calls.delta_ns += delta_ns;
        if (self.calls.updates == self.end_on) switch (self.end_with) {
            .succeed => control.succeed(),
            .fail => control.fail(),
        };
    }

    pub fn succeeded(self: *Counter, _: void) void {
        self.calls.succeeded += 1;
    }

    pub fn failed(self: *Counter, _: void) void {
        self.calls.failed += 1;
    }

    pub fn aborted(self: *Counter, _: void) void {
        self.calls.aborted += 1;
    }

    pub fn deinit(self: *Counter) void {
        self.calls.deinit += 1;
    }
};

const TestProcess = Process(void);

test "a process runs until it succeeds, then its hook runs once" {
    var calls: Calls = .{};
    var p = try TestProcess.create(
        testing.allocator,
        Counter{ .calls = &calls, .end_on = 2 },
    );
    try testing.expectEqual(State.idle, p.control.state);
    try testing.expect(!p.alive());

    p.tick(10, {});
    try testing.expect(p.alive());
    p.tick(5, {});
    try testing.expect(p.finished() and !p.alive() and !p.rejected());
    p.tick(5, {});
    try testing.expectEqual(2, calls.updates);
    try testing.expectEqual(15, calls.delta_ns);
    try testing.expectEqual(1, calls.succeeded);
    try testing.expectEqual(0, calls.failed + calls.aborted);

    p.destroy(testing.allocator);
    try testing.expectEqual(1, calls.deinit);
}

test "a failed process is rejected" {
    var calls: Calls = .{};
    var p = try TestProcess.create(testing.allocator, Counter{
        .calls = &calls,
        .end_on = 1,
        .end_with = .fail,
    });
    defer p.destroy(testing.allocator);
    p.tick(1, {});
    try testing.expect(p.rejected() and !p.finished());
    try testing.expectEqual(1, calls.failed);
    try testing.expectEqual(0, calls.succeeded);
}

test "a paused process skips its updates until unpaused" {
    var calls: Calls = .{};
    var p = try TestProcess.create(testing.allocator, Counter{ .calls = &calls });
    defer p.destroy(testing.allocator);
    // pausing before the first tick does nothing, as in EnTT
    p.pause();
    try testing.expect(!p.paused());
    p.tick(1, {});
    p.pause();
    try testing.expect(p.paused() and p.alive());
    p.tick(1, {});
    p.tick(1, {});
    try testing.expectEqual(1, calls.updates);
    p.unpause();
    p.tick(1, {});
    try testing.expectEqual(2, calls.updates);
}

test "an abort ends a process in its next tick, or now" {
    var calls: Calls = .{};
    var later = try TestProcess.create(testing.allocator, Counter{ .calls = &calls });
    defer later.destroy(testing.allocator);
    later.tick(1, {});
    later.abort();
    try testing.expectEqual(0, calls.aborted);
    later.tick(1, {});
    try testing.expect(later.rejected());
    try testing.expectEqual(1, calls.updates);
    try testing.expectEqual(1, calls.aborted);
    // ended ones can't be aborted again
    later.abortNow({});
    try testing.expectEqual(1, calls.aborted);

    calls = .{};
    var now = try TestProcess.create(testing.allocator, Counter{ .calls = &calls });
    defer now.destroy(testing.allocator);
    // one that hasn't run yet can be aborted too, and never updates
    now.abortNow({});
    try testing.expect(now.rejected());
    try testing.expectEqual(1, calls.aborted);
    now.tick(1, {});
    try testing.expectEqual(0, calls.updates);
}

fn succeedAtOnce(delta_ns: u64, ctx: *u64, control: *Control) void {
    ctx.* += delta_ns;
    control.succeed();
}

test "a function is a process, and the context reaches it" {
    var total: u64 = 0;
    var p = try Process(*u64).create(testing.allocator, succeedAtOnce);
    defer p.destroy(testing.allocator);
    p.tick(7, &total);
    try testing.expect(p.finished());
    try testing.expectEqual(7, total);
}

test "inner gives back the process's own copy" {
    var calls: Calls = .{};
    var p = try TestProcess.create(
        testing.allocator,
        Counter{ .calls = &calls, .end_on = 3 },
    );
    defer p.destroy(testing.allocator);
    p.inner(Counter).end_on = 1;
    p.tick(1, {});
    try testing.expect(p.finished());
}
