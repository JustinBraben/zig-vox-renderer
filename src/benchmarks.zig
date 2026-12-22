//! Benchmarks, run from the command line (see `--bench` in BUILD.md). Each scenario
//! lives in `benchmarks/`; add new ones there.

pub const Bench = @import("benchmarks/Bench.zig");
/// `--record`: the frames of the GIFs in the docs
pub const Record = @import("benchmarks/Record.zig");
/// `zig build bench-cpu`, run from `src/bench_cpu.zig`
pub const cpu = @import("benchmarks/cpu.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
