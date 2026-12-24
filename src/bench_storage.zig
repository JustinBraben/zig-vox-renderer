//! Entry point of `zig build bench-storage` (src/benchmarks/storage.zig), at the top of
//! `src/` so it can reach the world and the graphics modules.

pub const main = @import("benchmarks/storage.zig").main;
