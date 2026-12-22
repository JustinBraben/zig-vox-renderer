//! A scheduler in the style of EnTT's `basic_scheduler`: it ticks its processes (see
//! process.zig) each update, and destroys each one once it has ended. A process can
//! have others chained after it with `then`. When it succeeds, the next one in its
//! chain takes its place, starting in the following update. When it fails or is
//! aborted, the rest of its chain is dropped without running.
//!
//! Processes may attach new ones from their updates and hooks. Those are first
//! ticked in the following update. A process must not clear or deinit the scheduler
//! that runs it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const process = @import("process.zig");
const Control = process.Control;

pub fn Scheduler(comptime Context: type) type {
    return struct {
        const Self = @This();
        pub const Process = process.Process(Context);

        /// A process and the chain after it. On the heap, so it stays put while a
        /// process's update attaches others and `nodes` grows.
        const Node = struct {
            process: Process,
            next: ?*Node = null,
        };

        allocator: Allocator,
        /// the first process of each chain
        nodes: std.ArrayList(*Node) = .empty,

        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }

        /// Destroys every process, without running their hooks.
        pub fn deinit(self: *Self) void {
            self.clear();
            self.nodes.deinit(self.allocator);
        }

        /// Destroys every process, without running their hooks.
        pub fn clear(self: *Self) void {
            for (self.nodes.items) |node| self.destroyChain(node);
            self.nodes.clearRetainingCapacity();
        }

        /// How many chains there are.
        pub fn len(self: *const Self) usize {
            return self.nodes.items.len;
        }

        pub fn empty(self: *const Self) bool {
            return self.nodes.items.len == 0;
        }

        fn createNode(self: *Self, value: anytype) Allocator.Error!*Node {
            const node = try self.allocator.create(Node);
            errdefer self.allocator.destroy(node);
            node.* = .{ .process = try .create(self.allocator, value) };
            return node;
        }

        fn destroyChain(self: *Self, first: ?*Node) void {
            var it = first;
            while (it) |node| {
                it = node.next;
                node.process.destroy(self.allocator);
                self.allocator.destroy(node);
            }
        }

        /// Starts a new chain with a process that runs `value`: a struct with an
        /// `update`, or a `Process.UpdateFn`.
        pub fn attach(self: *Self, value: anytype) Allocator.Error!void {
            try self.nodes.ensureUnusedCapacity(self.allocator, 1);
            self.nodes.appendAssumeCapacity(try self.createNode(value));
        }

        /// Adds a process that runs `value` to the end of the chain attached last,
        /// to run once all the others in it have succeeded.
        pub fn then(self: *Self, value: anytype) Allocator.Error!void {
            assert(self.nodes.items.len > 0);
            var last = self.nodes.items[self.nodes.items.len - 1];
            while (last.next) |next| last = next;
            last.next = try self.createNode(value);
        }

        /// Ticks every process once, `delta_ns` after the last update.
        pub fn update(self: *Self, delta_ns: u64, ctx: Context) void {
            var i = self.nodes.items.len;
            while (i > 0) {
                i -= 1;
                const node = self.nodes.items[i];
                node.process.tick(delta_ns, ctx);
                if (node.process.rejected()) {
                    self.destroyChain(node.next);
                    node.next = null;
                }
                if (!node.process.finished() and !node.process.rejected()) continue;
                // the list may have grown in the tick, so look it up again
                if (node.next) |next| {
                    self.nodes.items[i] = next;
                } else {
                    // what moves in is one already ticked, or one attached in this
                    // update, which waits for the next
                    _ = self.nodes.swapRemove(i);
                }
                node.process.destroy(self.allocator);
                self.allocator.destroy(node);
            }
        }

        /// Aborts the first process of every chain, so they end in the next update.
        pub fn abort(self: *Self) void {
            for (self.nodes.items) |node| node.process.abort();
        }

        /// Aborts the first process of every chain and runs their `aborted` hooks
        /// now. They are destroyed in the next update.
        pub fn abortNow(self: *Self, ctx: Context) void {
            for (self.nodes.items) |node| node.process.abortNow(ctx);
        }
    };
}

const testing = std.testing;

/// What the test processes did, in order.
const Log = struct {
    events: std.ArrayList(u8) = .empty,

    fn add(self: *Log, event: u8) void {
        self.events.append(testing.allocator, event) catch @panic("out of memory");
    }
};

/// Logs `name` on each update, and ends on its `end_on`'th.
const Step = struct {
    name: u8,
    end_on: u32 = 1,
    fails: bool = false,
    updates: u32 = 0,

    pub fn update(self: *Step, _: u64, log: *Log, control: *Control) void {
        log.add(self.name);
        self.updates += 1;
        if (self.updates < self.end_on) return;
        if (self.fails) control.fail() else control.succeed();
    }

    pub fn aborted(_: *Step, log: *Log) void {
        log.add('!');
    }
};

const TestScheduler = Scheduler(*Log);

test "a chain runs one after the other, each in its own update" {
    var log: Log = .{};
    defer log.events.deinit(testing.allocator);
    var s: TestScheduler = .init(testing.allocator);
    defer s.deinit();

    try s.attach(Step{ .name = 'a', .end_on = 2 });
    try s.then(Step{ .name = 'b' });
    try s.then(Step{ .name = 'c' });
    try s.attach(Step{ .name = 'x' });
    try testing.expectEqual(2, s.len());

    for (0..5) |_| s.update(1, &log);
    // walked from the back: x first, then a
    try testing.expectEqualStrings("xaabc", log.events.items);
    try testing.expect(s.empty());
}

test "a failure drops the rest of its chain" {
    var log: Log = .{};
    defer log.events.deinit(testing.allocator);
    var s: TestScheduler = .init(testing.allocator);
    defer s.deinit();

    try s.attach(Step{ .name = 'a', .fails = true });
    try s.then(Step{ .name = 'b' });
    s.update(1, &log);
    s.update(1, &log);
    try testing.expectEqualStrings("a", log.events.items);
    try testing.expect(s.empty());
}

/// Attaches a `Step` from its update, then succeeds.
const Spawner = struct {
    scheduler: *TestScheduler,

    pub fn update(self: *Spawner, _: u64, log: *Log, control: *Control) void {
        log.add('s');
        // enough to make the list grow while it is being walked
        for (0..8) |_| self.scheduler.attach(Step{ .name = 'n' }) catch @panic("out of memory");
        control.succeed();
    }
};

test "processes attached in an update first run in the next" {
    var log: Log = .{};
    defer log.events.deinit(testing.allocator);
    var s: TestScheduler = .init(testing.allocator);
    defer s.deinit();

    try s.attach(Step{ .name = 'a', .end_on = 2 });
    try s.attach(Spawner{ .scheduler = &s });
    s.update(1, &log);
    try testing.expectEqualStrings("sa", log.events.items);
    try testing.expectEqual(9, s.len());
    s.update(1, &log);
    try testing.expectEqualStrings("sa" ++ "nnnnnnnn" ++ "a", log.events.items);
    try testing.expect(s.empty());
}

test "abort ends every chain, now or in the next update" {
    var log: Log = .{};
    defer log.events.deinit(testing.allocator);
    var s: TestScheduler = .init(testing.allocator);
    defer s.deinit();

    try s.attach(Step{ .name = 'a', .end_on = 10 });
    try s.then(Step{ .name = 'b' });
    try s.attach(Step{ .name = 'c', .end_on = 10 });
    s.update(1, &log);
    s.abort();
    s.update(1, &log);
    try testing.expectEqualStrings("ca!!", log.events.items);
    try testing.expect(s.empty());

    log.events.clearRetainingCapacity();
    try s.attach(Step{ .name = 'd' });
    s.abortNow(&log);
    try testing.expectEqualStrings("!", log.events.items);
    s.update(1, &log);
    try testing.expectEqualStrings("!", log.events.items);
    try testing.expect(s.empty());
}

test "clear and deinit free every process, chained or not, without hooks" {
    var log: Log = .{};
    defer log.events.deinit(testing.allocator);
    var s: TestScheduler = .init(testing.allocator);
    try s.attach(Step{ .name = 'a' });
    try s.then(Step{ .name = 'b' });
    s.clear();
    try testing.expect(s.empty());
    try s.attach(Step{ .name = 'c' });
    try s.then(Step{ .name = 'd' });
    s.deinit();
    // testing.allocator fails the test if any of them leaked
    try testing.expectEqual(0, log.events.items.len);
}

/// Shaped like the leaf decay to come: waits out its time, then takes the leaf away.
const LeafDecay = struct {
    leaf: u32,
    remaining_ns: u64,

    pub fn update(self: *LeafDecay, delta_ns: u64, _: *std.ArrayList(u32), control: *Control) void {
        self.remaining_ns -|= delta_ns;
        if (self.remaining_ns == 0) control.succeed();
    }

    pub fn succeeded(self: *LeafDecay, decayed: *std.ArrayList(u32)) void {
        decayed.append(testing.allocator, self.leaf) catch @panic("out of memory");
    }
};

test "processes count down with delta_ns" {
    var decayed: std.ArrayList(u32) = .empty;
    defer decayed.deinit(testing.allocator);
    var s: Scheduler(*std.ArrayList(u32)) = .init(testing.allocator);
    defer s.deinit();

    const ms = std.time.ns_per_ms;
    try s.attach(LeafDecay{ .leaf = 1, .remaining_ns = 30 * ms });
    try s.attach(LeafDecay{ .leaf = 2, .remaining_ns = 10 * ms });
    s.update(16 * ms, &decayed);
    try testing.expectEqualSlices(u32, &.{2}, decayed.items);
    s.update(16 * ms, &decayed);
    try testing.expectEqualSlices(u32, &.{ 2, 1 }, decayed.items);
    try testing.expect(s.empty());
}
