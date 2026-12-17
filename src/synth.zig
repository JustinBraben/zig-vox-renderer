//! Sound effects synthesized at startup, so the repository only contains original
//! sounds: short mono clips of decaying tones and filtered noise.

const std = @import("std");

pub const sample_rate = 44100;

pub const Effect = enum {
    /// a block put down: a low thump
    place,
    /// items picked up: two rising blips
    pickup,
    /// the player hitting a shade: a dull smack
    hit,
    /// the player hurt: a falling buzz
    hurt,
    /// eating: three crunches
    eat,
};

/// Samples of `effect`, -1..1, at `sample_rate`. Free with `allocator`.
pub fn render(allocator: std.mem.Allocator, effect: Effect) ![]f32 {
    const seconds: f32 = switch (effect) {
        .place => 0.12,
        .pickup => 0.14,
        .hit => 0.16,
        .hurt => 0.22,
        .eat => 0.3,
    };
    const n: usize = @intFromFloat(seconds * sample_rate);
    const out = try allocator.alloc(f32, n);
    var noise: Noise = .{};
    var phase: f32 = 0;
    for (out, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate;
        s.* = switch (effect) {
            .place => blk: {
                const f = std.math.lerp(150, 80, t / seconds);
                phase += f / sample_rate;
                break :blk (0.8 * sine(phase) + 0.3 * noise.low(0.2)) * @exp(-t * 35);
            },
            .pickup => blk: {
                const second = t >= 0.06;
                const local = if (second) t - 0.06 else t;
                phase += @as(f32, if (second) 1320 else 880) / sample_rate;
                break :blk 0.35 * sine(phase) * @exp(-local * 40);
            },
            .hit => blk: {
                phase += std.math.lerp(220, 120, t / seconds) / sample_rate;
                break :blk (0.6 * noise.low(0.3) + 0.5 * sine(phase)) * @exp(-t * 28);
            },
            .hurt => blk: {
                phase += std.math.lerp(420, 200, t / seconds) / sample_rate;
                // a soft square: the sine pushed into clipping
                break :blk 0.3 * std.math.clamp(3 * sine(phase), -1, 1) * @exp(-t * 10);
            },
            .eat => blk: {
                // a burst of noise every 0.1 s
                const local = @mod(t, 0.1);
                break :blk 0.5 * noise.low(0.6) * @exp(-local * 60);
            },
        };
    }
    // fade the last few milliseconds so nothing clicks at the end
    const fade = @min(n, sample_rate / 200);
    for (out[n - fade ..], 0..) |*s, i| s.* *= 1 - @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(fade - 1));
    return out;
}

fn sine(phase: f32) f32 {
    return @sin(2 * std.math.pi * phase);
}

/// White noise through a one-pole low-pass filter.
const Noise = struct {
    state: u32 = 0x1234_5678,
    last: f32 = 0,

    /// The next sample; `brightness` 0..1 lets more high frequencies through.
    fn low(self: *Noise, brightness: f32) f32 {
        self.state ^= self.state << 13;
        self.state ^= self.state >> 17;
        self.state ^= self.state << 5;
        const white = @as(f32, @floatFromInt(self.state >> 8)) / (1 << 23) - 1;
        self.last += (white - self.last) * brightness;
        return self.last;
    }
};

test "every effect is short, in range and ends silent" {
    for (std.enums.values(Effect)) |effect| {
        const samples = try render(std.testing.allocator, effect);
        defer std.testing.allocator.free(samples);
        try std.testing.expect(samples.len > sample_rate / 20 and samples.len < sample_rate / 2);
        var peak: f32 = 0;
        for (samples) |s| peak = @max(peak, @abs(s));
        try std.testing.expect(peak > 0.05 and peak <= 1);
        try std.testing.expectEqual(0, samples[samples.len - 1]);
    }
}
