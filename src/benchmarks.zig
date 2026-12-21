//! Benchmarks, run from the command line (see `--bench` in the README). Each scenario
//! lives in `benchmarks/`; add new ones there.

pub const Bench = @import("benchmarks/Bench.zig");
/// `zig build bench-cpu`, run from `src/bench_cpu.zig`
pub const cpu = @import("benchmarks/cpu.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
