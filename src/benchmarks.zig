//! Benchmarks, run from the command line (see `--bench` in the README). Each scenario
//! lives in `benchmarks/`; add new ones there.

pub const Bench = @import("benchmarks/Bench.zig");

test {
    @import("std").testing.refAllDecls(@This());
}
