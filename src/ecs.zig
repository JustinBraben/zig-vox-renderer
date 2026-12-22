//! A small entity component system in the style of EnTT (see ecs/registry.zig), and a
//! scheduler for processes that run over many frames (see ecs/process.zig and
//! ecs/scheduler.zig).

const registry = @import("ecs/registry.zig");
const process = @import("ecs/process.zig");
const scheduler = @import("ecs/scheduler.zig");

pub const Entity = registry.Entity;
pub const SparseSet = registry.SparseSet;
pub const Registry = registry.Registry;

pub const State = process.State;
pub const Control = process.Control;
pub const Process = process.Process;
pub const Scheduler = scheduler.Scheduler;

test {
    _ = registry;
    _ = process;
    _ = scheduler;
}
