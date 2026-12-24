//! Entry point of `zig build bench-cpu` (src/benchmarks/cpu.zig), at the top of `src/`
//! so it can reach the world and the graphics modules.

pub const main = @import("benchmarks/cpu.zig").main;

test {
    _ = @import("benchmarks/cpu.zig");
    _ = @import("benchmarks/storage.zig");
}
