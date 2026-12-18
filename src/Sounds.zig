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
const effect_count = @typeInfo(synth.Effect).@"enum".field_names.len;

allocator: std.mem.Allocator,
device: c.SDL_AudioDeviceID = 0,
streams: [voices]?*c.SDL_AudioStream = @splat(null),
next: usize = 0,
clips: [effect_count][]f32 = @splat(&.{}),
/// the recorded dig sound, owned by SDL; empty when it failed to load
dig_wav: []u8 = &.{},
dig_stream: ?*c.SDL_AudioStream = null,

const dig_wav_path = "./assets/audio/MouthPop_AP1.1188.wav";

/// Renders the effects, loads the recorded ones and opens the default playback device
/// at `gain`; logs and stays silent when that fails.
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
    const spec: c.SDL_AudioSpec = .{
        .format = c.SDL_AUDIO_F32,
        .channels = 1,
        .freq = synth.sample_rate,
    };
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
    self.loadDigWav();
    self.setGain(gain);
    return self;
}

fn loadDigWav(self: *Sounds) void {
    var spec: c.SDL_AudioSpec = .{};
    var buf: ?[*]u8 = null;
    var len: u32 = 0;
    if (!c.SDL_LoadWAV(dig_wav_path, &spec, &buf, &len)) {
        log.err("loading {s} failed: {s}", .{ dig_wav_path, c.SDL_GetError() });
        return;
    }
    const s = c.SDL_CreateAudioStream(&spec, null) orelse {
        log.err("creating an audio stream failed: {s}", .{c.SDL_GetError()});
        c.SDL_free(buf);
        return;
    };
    if (!c.SDL_BindAudioStream(self.device, s)) {
        log.err("binding an audio stream failed: {s}", .{c.SDL_GetError()});
        c.SDL_DestroyAudioStream(s);
        c.SDL_free(buf);
        return;
    }
    self.dig_wav = buf.?[0..len];
    self.dig_stream = s;
}

pub fn deinit(self: *Sounds) void {
    if (self.dig_stream) |s| c.SDL_DestroyAudioStream(s);
    if (self.dig_wav.len != 0) c.SDL_free(self.dig_wav.ptr);
    for (self.streams) |stream| if (stream) |s| c.SDL_DestroyAudioStream(s);
    if (self.device != 0) c.SDL_CloseAudioDevice(self.device);
    for (self.clips) |clip| self.allocator.free(clip);
}

pub fn setGain(self: *Sounds, gain: f32) void {
    if (self.device != 0) _ = c.SDL_SetAudioDeviceGain(self.device, gain);
}

/// Starts `effect` on a free voice, or cuts off the oldest one.
pub fn play(self: *Sounds, effect: synth.Effect) void {
    const clip = self.clips[@backingInt(effect)];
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

/// Queues the recorded dig sound after any that is still playing.
pub fn playDig(self: *Sounds) void {
    const s = self.dig_stream orelse return;
    _ = c.SDL_PutAudioStreamData(s, self.dig_wav.ptr, @intCast(self.dig_wav.len));
}
