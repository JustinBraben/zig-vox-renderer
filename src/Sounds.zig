//! Plays the synthesized sound effects (synth.zig) through a few audio streams bound
//! to the default playback device, so they can overlap. When there is no audio device
//! everything here does nothing.

const std = @import("std");
const c = @import("sdl3-c");
const synth = @import("synth.zig");

const log = std.log.scoped(.sounds);

const Sounds = @This();

/// sounds that can play at once
const voices = 6;
const effect_count = @typeInfo(synth.Effect).@"enum".fields.len;

allocator: std.mem.Allocator,
device: c.SDL_AudioDeviceID = 0,
streams: [voices]?*c.SDL_AudioStream = @splat(null),
next: usize = 0,
clips: [effect_count][]f32 = @splat(&.{}),

/// Renders the effects and opens the default playback device at `gain`; logs and stays
/// silent when that fails.
pub fn init(allocator: std.mem.Allocator, gain: f32) Sounds {
    var self: Sounds = .{ .allocator = allocator };
    for (std.enums.values(synth.Effect), &self.clips) |effect, *clip| {
        clip.* = synth.render(allocator, effect) catch |err| {
            log.err("rendering sound {t} failed: {t}", .{ effect, err });
            continue;
        };
    }
    self.device = c.SDL_OpenAudioDevice(c.SDL_AUDIO_DEVICE_DEFAULT_PLAYBACK, null);
    if (self.device == 0) {
        log.err("opening the audio device failed: {s}; no sound effects", .{c.SDL_GetError()});
        return self;
    }
    const spec: c.SDL_AudioSpec = .{ .format = c.SDL_AUDIO_F32, .channels = 1, .freq = synth.sample_rate };
    for (&self.streams) |*stream| {
        const s = c.SDL_CreateAudioStream(&spec, &spec) orelse {
            log.err("creating an audio stream failed: {s}", .{c.SDL_GetError()});
            continue;
        };
        if (!c.SDL_BindAudioStream(self.device, s)) {
            log.err("binding an audio stream failed: {s}", .{c.SDL_GetError()});
            c.SDL_DestroyAudioStream(s);
            continue;
        }
        stream.* = s;
    }
    self.setGain(gain);
    return self;
}

pub fn deinit(self: *Sounds) void {
    for (self.streams) |stream| if (stream) |s| c.SDL_DestroyAudioStream(s);
    if (self.device != 0) c.SDL_CloseAudioDevice(self.device);
    for (self.clips) |clip| self.allocator.free(clip);
}

pub fn setGain(self: *Sounds, gain: f32) void {
    if (self.device != 0) _ = c.SDL_SetAudioDeviceGain(self.device, gain);
}

/// Starts `effect` on a free voice, or cuts off the oldest one.
pub fn play(self: *Sounds, effect: synth.Effect) void {
    const clip = self.clips[@intFromEnum(effect)];
    if (self.device == 0 or clip.len == 0) return;
    const voice = for (self.streams, 0..) |stream, i| {
        const s = stream orelse continue;
        if (c.SDL_GetAudioStreamQueued(s) == 0) break i;
    } else blk: {
        const i = self.next;
        self.next = (self.next + 1) % voices;
        break :blk i;
    };
    const s = self.streams[voice] orelse return;
    _ = c.SDL_ClearAudioStream(s);
    _ = c.SDL_PutAudioStreamData(s, clip.ptr, @intCast(clip.len * @sizeOf(f32)));
}
