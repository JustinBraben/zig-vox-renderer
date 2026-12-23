//! Sound effects synthesized at startup, so the repository only contains original
//! sounds: short mono clips of decaying tones and filtered noise.

const std = @import("std");

pub const sample_rate = 44100;

pub const Effect = enum {
    /// a block put down: a soft plop
    place,
    /// items picked up: two rising blips
    pickup,
    /// the player hitting a shade: an airy swipe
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
        .hit => 0.18,
        .hurt => 0.22,
        .eat => 0.3,
    };
    const n: usize = @intFromFloat(seconds * sample_rate);
    const out = try allocator.alloc(f32, n);
    var noise: Noise = .{};
    var band: BandPass = .{};
    var phase: f32 = 0;
    for (out, 0..) |*s, i| {
        const t = @as(f32, @floatFromInt(i)) / sample_rate;
        s.* = switch (effect) {
            .place => blk: {
                // the pitch drops quickly at first, then settles
                phase += (160 + 260 * @exp(-t * 45)) / sample_rate;
                const fade_in = @min(t / 0.005, 1);
                break :blk 0.6 * sine(phase) * fade_in * @exp(-t * 30);
            },
            .pickup => blk: {
                const second = t >= 0.06;
                const local = if (second) t - 0.06 else t;
                phase += @as(f32, if (second) 1320 else 880) / sample_rate;
                break :blk 0.35 * sine(phase) * @exp(-local * 40);
            },
            .hit => blk: {
                // noise falling from 2500 to 700 Hz, loudest at 40 ms
                const center = 2500 * std.math.pow(f32, 700.0 / 2500.0, t / seconds);
                const x = t / 0.04;
                const swell = x * @exp(1 - x);
                break :blk 1.3 * band.next(noise.low(1), center) * swell * swell;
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

/// A band-pass filter (a state-variable filter) whose center can move every sample.
const BandPass = struct {
    /// how narrow the band is
    const q = 1.2;

    low: f32 = 0,
    band: f32 = 0,

    /// The next sample of `in`, keeping what is around `center` Hz.
    fn next(self: *BandPass, in: f32, center: f32) f32 {
        const g = @tan(std.math.pi * center / sample_rate);
        const k = 1.0 / q;
        const band = (self.band + g * (in - self.low)) / (1 + g * (g + k));
        const low = self.low + g * band;
        self.band = 2 * band - self.band;
        self.low = 2 * low - self.low;
        return k * band;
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

test "the plop and the swipe start softly" {
    for ([_]Effect{ .place, .hit }) |effect| {
        const samples = try render(std.testing.allocator, effect);
        defer std.testing.allocator.free(samples);
        var peak: f32 = 0;
        for (samples) |s| peak = @max(peak, @abs(s));
        // the first millisecond
        for (samples[0 .. sample_rate / 1000]) |s| try std.testing.expect(@abs(s) < 0.25 * peak);
    }
}
