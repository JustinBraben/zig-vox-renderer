//! The game's controls: every action the player can take, the key or mouse button that
//! does it, and the names the Controls screen shows. `defaults` is the table the game
//! ships with; `Bindings` is the player's copy, rebound in the Controls screen and kept
//! in controls.zon next to the saved worlds.
//!
//! Nothing here touches SDL, so the tests can run without it: `Key` values are USB HID
//! usage ids, which SDL uses for its scancodes (App checks the two agree), and
//! `MouseButton` values are SDL's button numbers.

const std = @import("std");

pub const Action = enum {
    move_forward,
    move_back,
    move_left,
    move_right,
    jump,
    descend,
    sprint,
    break_block,
    place_block,
    pick_block,
    throw_item,
    inventory,
    hotbar_slots,
    hotbar_scroll,
    toggle_fly,
    toggle_mode,
    toggle_peaceful,
    camera_view,
    camera_lock,
    build_mode,
    blueprint_mode,
    build_blueprint,
    blueprint_shape,
    blueprint_copy,
    blueprint_turn,
    blueprint_clear,
    blueprint_buildings,
    blueprint_help,
    settlement_mode,
    toggle_borderless,
    pause,
    debug_window,
    chat,
    command,

    pub const count = @typeInfo(Action).@"enum".field_names.len;

    pub fn info(self: Action) Info {
        return infos[@backingInt(self)];
    }

    /// Whether the Controls screen can rebind it; the rest show their fixed input.
    pub fn rebindable(self: Action) bool {
        return self.info().fixed == null;
    }
};

pub const Category = enum {
    movement,
    blocks,
    inventory,
    game,

    pub fn name(self: Category) []const u8 {
        return switch (self) {
            .movement => "Movement",
            .blocks => "Blocks",
            .inventory => "Inventory",
            .game => "Game",
        };
    }
};

pub const Info = struct {
    name: []const u8,
    category: Category,
    /// the default input of a rebindable action
    default: Input = .none,
    /// what a fixed action shows instead of an input, e.g. "1 - 9"
    fixed: ?[]const u8 = null,
};

/// In `Action` order, which is the order the Controls screen lists them in.
const infos = blk: {
    var table: [Action.count]Info = undefined;
    for (&table, 0..) |*entry, i| entry.* = switch (@as(Action, @fromBackingInt(@intCast(i)))) {
        .move_forward => .{ .name = "Move forward", .category = .movement, .default = .{ .key = .w } },
        .move_back => .{ .name = "Move back", .category = .movement, .default = .{ .key = .s } },
        .move_left => .{ .name = "Move left", .category = .movement, .default = .{ .key = .a } },
        .move_right => .{ .name = "Move right", .category = .movement, .default = .{ .key = .d } },
        .jump => .{ .name = "Jump / fly up", .category = .movement, .default = .{ .key = .space } },
        .descend => .{ .name = "Fly down", .category = .movement, .default = .{ .key = .left_ctrl } },
        .sprint => .{ .name = "Sprint", .category = .movement, .default = .{ .key = .left_shift } },
        .break_block => .{ .name = "Break block / attack", .category = .blocks, .default = .{ .mouse = .left } },
        .place_block => .{ .name = "Place block / use", .category = .blocks, .default = .{ .mouse = .right } },
        .pick_block => .{ .name = "Pick block (creative)", .category = .blocks, .default = .{ .mouse = .middle } },
        .throw_item => .{ .name = "Throw item", .category = .blocks, .default = .{ .key = .q } },
        .inventory => .{ .name = "Inventory", .category = .inventory, .default = .{ .key = .e } },
        .hotbar_slots => .{ .name = "Hotbar slot", .category = .inventory, .fixed = "1 - 9" },
        .hotbar_scroll => .{ .name = "Next / previous slot", .category = .inventory, .fixed = "Mouse wheel" },
        .toggle_fly => .{ .name = "Toggle flying (creative)", .category = .game, .default = .{ .key = .f } },
        .toggle_mode => .{ .name = "Survival / creative", .category = .game, .default = .{ .key = .g } },
        .toggle_peaceful => .{ .name = "Toggle peaceful", .category = .game, .default = .{ .key = .p } },
        .camera_view => .{ .name = "First / third person", .category = .game, .default = .{ .key = .f5 } },
        .camera_lock => .{ .name = "Lock / unlock camera (third person)", .category = .game, .default = .{ .key = .c } },
        .build_mode => .{ .name = "Build mode (third person)", .category = .game, .default = .{ .key = .b } },
        .blueprint_mode => .{ .name = "Blueprint mode (third person)", .category = .game, .default = .{ .key = .v } },
        .build_blueprint => .{ .name = "Build / pause blueprint (third person)", .category = .game, .default = .{ .key = .enter } },
        .blueprint_shape => .{ .name = "Shape, or building material (blueprint mode)", .category = .game, .default = .{ .key = .r } },
        .blueprint_copy => .{ .name = "Copy / paste (blueprint mode)", .category = .game, .default = .{ .key = .x } },
        .blueprint_turn => .{ .name = "Turn the copy or building (blueprint mode)", .category = .game, .default = .{ .key = .y } },
        .blueprint_clear => .{ .name = "Clear the ground (blueprint mode)", .category = .game, .default = .{ .key = .z } },
        .blueprint_buildings => .{ .name = "Buildings (blueprint mode)", .category = .game, .default = .{ .key = .n } },
        .blueprint_help => .{ .name = "Show / hide controls on screen", .category = .game, .default = .{ .key = .h } },
        .settlement_mode => .{ .name = "Settlement mode (third person)", .category = .game, .default = .{ .key = .m } },
        .toggle_borderless => .{ .name = "Windowed / borderless", .category = .game, .default = .{ .key = .f11 } },
        .pause => .{ .name = "Pause / close", .category = .game, .fixed = "Esc" },
        .debug_window => .{ .name = "Debug window", .category = .game, .default = .{ .key = .f3 } },
        .chat => .{ .name = "Chat (multiplayer)", .category = .game, .default = .{ .key = .t } },
        .command => .{ .name = "Command line (creative)", .category = .game, .default = .{ .key = .slash } },
    };
    break :blk table;
};

/// A keyboard key by its USB HID usage id, the same number as SDL's scancode. Named
/// keys are the ones the Controls screen can print and controls.zon can name; others
/// still work, shown as "Key 123".
pub const Key = enum(u16) {
    a = 4,
    b = 5,
    c = 6,
    d = 7,
    e = 8,
    f = 9,
    g = 10,
    h = 11,
    i = 12,
    j = 13,
    k = 14,
    l = 15,
    m = 16,
    n = 17,
    o = 18,
    p = 19,
    q = 20,
    r = 21,
    s = 22,
    t = 23,
    u = 24,
    v = 25,
    w = 26,
    x = 27,
    y = 28,
    z = 29,
    @"1" = 30,
    @"2" = 31,
    @"3" = 32,
    @"4" = 33,
    @"5" = 34,
    @"6" = 35,
    @"7" = 36,
    @"8" = 37,
    @"9" = 38,
    @"0" = 39,
    enter = 40,
    escape = 41,
    backspace = 42,
    tab = 43,
    space = 44,
    minus = 45,
    equals = 46,
    left_bracket = 47,
    right_bracket = 48,
    backslash = 49,
    semicolon = 51,
    apostrophe = 52,
    grave = 53,
    comma = 54,
    period = 55,
    slash = 56,
    caps_lock = 57,
    f1 = 58,
    f2 = 59,
    f3 = 60,
    f4 = 61,
    f5 = 62,
    f6 = 63,
    f7 = 64,
    f8 = 65,
    f9 = 66,
    f10 = 67,
    f11 = 68,
    f12 = 69,
    insert = 73,
    home = 74,
    page_up = 75,
    delete = 76,
    end = 77,
    page_down = 78,
    right = 79,
    left = 80,
    down = 81,
    up = 82,
    left_ctrl = 224,
    left_shift = 225,
    left_alt = 226,
    right_ctrl = 228,
    right_shift = 229,
    right_alt = 230,
    _,

    /// The name shown for it, e.g. "W", "Space", "Left Ctrl"; null for an unnamed key.
    pub fn name(self: Key) ?[]const u8 {
        inline for (@typeInfo(Key).@"enum".field_names) |tag| {
            if (self == @field(Key, tag)) return comptime displayName(tag);
        }
        return null;
    }

    fn displayName(comptime tag: []const u8) []const u8 {
        // letters, digits and F keys: their tag in capitals
        return special_key_names.get(tag) orelse upper(tag);
    }

    /// Keys the game keeps for itself: Esc pauses and 1-9 pick hotbar slots.
    pub fn reserved(self: Key) bool {
        const v = @backingInt(self);
        return self == .escape or (v >= @backingInt(Key.@"1") and v <= @backingInt(Key.@"9"));
    }

    /// F1 to F12, which never type anything into a text field.
    pub fn isFunction(self: Key) bool {
        const v = @backingInt(self);
        return v >= @backingInt(Key.f1) and v <= @backingInt(Key.f12);
    }
};

/// `Key.name` for the keys not named by their tag in capitals.
const special_key_names = blk: {
    @setEvalBranchQuota(10_000);
    break :blk std.StaticStringMap([]const u8).initComptime(.{
        .{ "enter", "Enter" },
        .{ "escape", "Esc" },
        .{ "backspace", "Backspace" },
        .{ "tab", "Tab" },
        .{ "space", "Space" },
        .{ "minus", "-" },
        .{ "equals", "=" },
        .{ "left_bracket", "[" },
        .{ "right_bracket", "]" },
        .{ "backslash", "\\" },
        .{ "semicolon", ";" },
        .{ "apostrophe", "'" },
        .{ "grave", "`" },
        .{ "comma", "," },
        .{ "period", "." },
        .{ "slash", "/" },
        .{ "caps_lock", "Caps Lock" },
        .{ "insert", "Insert" },
        .{ "home", "Home" },
        .{ "page_up", "Page Up" },
        .{ "delete", "Delete" },
        .{ "end", "End" },
        .{ "page_down", "Page Down" },
        .{ "right", "Right" },
        .{ "left", "Left" },
        .{ "down", "Down" },
        .{ "up", "Up" },
        .{ "left_ctrl", "Left Ctrl" },
        .{ "left_shift", "Left Shift" },
        .{ "left_alt", "Left Alt" },
        .{ "right_ctrl", "Right Ctrl" },
        .{ "right_shift", "Right Shift" },
        .{ "right_alt", "Right Alt" },
    });
};

fn upper(comptime s: []const u8) []const u8 {
    var buf: [s.len]u8 = undefined;
    for (s, &buf) |ch, *out| out.* = std.ascii.toUpper(ch);
    const final = buf;
    return &final;
}

/// A mouse button by SDL's number for it.
pub const MouseButton = enum(u8) {
    left = 1,
    middle = 2,
    right = 3,
    x1 = 4,
    x2 = 5,
    _,

    pub fn name(self: MouseButton) ?[]const u8 {
        return switch (self) {
            .left => "Mouse Left",
            .middle => "Mouse Middle",
            .right => "Mouse Right",
            .x1 => "Mouse 4",
            .x2 => "Mouse 5",
            _ => null,
        };
    }
};

/// What triggers an action.
pub const Input = union(enum) {
    none,
    key: Key,
    mouse: MouseButton,

    pub fn eql(a: Input, b: Input) bool {
        return switch (a) {
            .none => b == .none,
            .key => |k| b == .key and b.key == k,
            .mouse => |m| b == .mouse and b.mouse == m,
        };
    }

    /// Its name, e.g. "W" or "Mouse Left", written into `buf` when it has no fixed one.
    pub fn name(self: Input, buf: *[16]u8) []const u8 {
        return switch (self) {
            .none => "Unbound",
            .key => |k| k.name() orelse
                std.fmt.bufPrint(buf, "Key {d}", .{@backingInt(k)}) catch unreachable,
            .mouse => |m| m.name() orelse
                std.fmt.bufPrint(buf, "Mouse {d}", .{@backingInt(m)}) catch unreachable,
        };
    }

    /// The input `name` names (as `name` writes it, any case), or null.
    pub fn parse(text: []const u8) ?Input {
        if (std.ascii.eqlIgnoreCase(text, "Unbound")) return .none;
        inline for (@typeInfo(Key).@"enum".field_names) |tag| {
            const key = @field(Key, tag);
            if (std.ascii.eqlIgnoreCase(text, key.name().?)) return .{ .key = key };
        }
        inline for (@typeInfo(MouseButton).@"enum".field_names) |tag| {
            const button = @field(MouseButton, tag);
            if (std.ascii.eqlIgnoreCase(text, button.name().?)) return .{ .mouse = button };
        }
        if (prefixed(text, "Key ")) |n| {
            return .{ .key = @fromBackingInt(@intCast(std.fmt.parseInt(u16, n, 10) catch return null)) };
        }
        if (prefixed(text, "Mouse ")) |n| {
            return .{ .mouse = @fromBackingInt(@intCast(std.fmt.parseInt(u8, n, 10) catch return null)) };
        }
        return null;
    }
};

fn prefixed(text: []const u8, prefix: []const u8) ?[]const u8 {
    if (text.len <= prefix.len or !std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix)) return null;
    return text[prefix.len..];
}

/// The input of every action; fixed actions stay `.none`.
pub const Bindings = struct {
    inputs: [Action.count]Input,

    pub const defaults: Bindings = blk: {
        var b: Bindings = undefined;
        for (&b.inputs, infos) |*input, entry| input.* = entry.default;
        break :blk b;
    };

    pub fn get(self: *const Bindings, action: Action) Input {
        return self.inputs[@backingInt(action)];
    }

    pub fn set(self: *Bindings, action: Action, input: Input) void {
        std.debug.assert(action.rebindable());
        self.inputs[@backingInt(action)] = input;
    }

    pub fn isDefault(self: *const Bindings, action: Action) bool {
        return self.get(action).eql(action.info().default);
    }

    /// The action `input` triggers, if any.
    pub fn actionFor(self: *const Bindings, input: Input) ?Action {
        if (input == .none) return null;
        for (self.inputs, 0..) |bound, i| {
            if (bound.eql(input)) return @fromBackingInt(@intCast(i));
        }
        return null;
    }

    /// Binds `action` to `input`; the action that had `input` gets `action`'s old input,
    /// so nothing is left unbound. Returns that other action, if any.
    pub fn swap(self: *Bindings, action: Action, input: Input) ?Action {
        const other = self.actionFor(input);
        if (other) |o| if (o != action) self.set(o, self.get(action));
        self.set(action, input);
        return if (other == action) null else other;
    }

    /// Whether `action`'s input is held, given what's down (see `Held`).
    pub fn held(self: *const Bindings, action: Action, down: Held) bool {
        return switch (self.get(action)) {
            .none => false,
            .key => |k| down.key(k),
            .mouse => |m| down.mouse(m),
        };
    }

    /// The bindings that differ from the defaults, as controls.zon's text, into `out`.
    pub fn write(self: *const Bindings, out: *std.Io.Writer) std.Io.Writer.Error!void {
        try out.writeAll(".{\n");
        for (self.inputs, 0..) |input, i| {
            const action: Action = @fromBackingInt(@intCast(i));
            if (!action.rebindable() or self.isDefault(action)) continue;
            var buf: [16]u8 = undefined;
            try out.print("    .{{ .action = \"{t}\", .input = \"{f}\" }},\n", .{
                action,
                std.zig.fmtString(input.name(&buf)),
            });
        }
        try out.writeAll("}\n");
    }

    /// The defaults changed by controls.zon's text; entries naming an unknown action,
    /// a fixed one or an input that can't be read are skipped (and logged as warnings).
    /// error.ParseZon when the text isn't a list of entries at all.
    pub fn parse(gpa: std.mem.Allocator, text: [:0]const u8) error{ OutOfMemory, ParseZon }!Bindings {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const Entry = struct { action: []const u8, input: []const u8 };
        const entries = try std.zon.parse.fromSlice([]const Entry, .{
            .gpa = gpa,
            .arena = arena.allocator(),
            .source = text,
            .diagnostics = &diagnostics,
        });
        var b: Bindings = .defaults;
        for (entries) |entry| {
            const action = std.meta.stringToEnum(Action, entry.action) orelse {
                warn("no action named \"{s}\"", .{entry.action});
                continue;
            };
            const input = Input.parse(entry.input) orelse {
                warn("can't read \"{s}\" for {t}", .{ entry.input, action });
                continue;
            };
            if (!action.rebindable() or (input == .key and input.key.reserved())) {
                warn("{t} can't be bound to \"{s}\"", .{ action, entry.input });
                continue;
            }
            _ = b.swap(action, input);
        }
        return b;
    }
};

/// What's held down, for `Bindings.held`.
pub const Held = struct {
    /// SDL's keyboard state, indexed by scancode
    keys: []const bool,
    /// SDL's mouse button mask: bit n-1 for button n
    buttons: u32,

    fn key(self: Held, k: Key) bool {
        const i = @backingInt(k);
        return i < self.keys.len and self.keys[i];
    }

    fn mouse(self: Held, m: MouseButton) bool {
        const n = @backingInt(m);
        return n >= 1 and n <= 32 and self.buttons & (@as(u32, 1) << @intCast(n - 1)) != 0;
    }
};

const log = std.log.scoped(.controls);

/// A warning about controls.zon; quiet in tests, whose runner counts any output as a failure.
fn warn(comptime format: []const u8, args: anytype) void {
    if (!@import("builtin").is_test) log.warn("controls.zon: " ++ format, args);
}

/// Whether `action` should show for the search `query`: an empty query, or one found
/// (any case) in its name, its input's name or its category's name.
pub fn matches(action: Action, bindings: *const Bindings, query: []const u8) bool {
    const q = std.mem.trim(u8, query, " ");
    if (q.len == 0) return true;
    const info = action.info();
    var buf: [16]u8 = undefined;
    const input_name = info.fixed orelse bindings.get(action).name(&buf);
    return std.ascii.findIgnoreCase(info.name, q) != null or
        std.ascii.findIgnoreCase(input_name, q) != null or
        std.ascii.findIgnoreCase(info.category.name(), q) != null;
}

const testing = std.testing;

test "every rebindable action has a default and no two share one" {
    const d = Bindings.defaults;
    for (0..Action.count) |i| {
        const action: Action = @fromBackingInt(@intCast(i));
        if (!action.rebindable()) {
            try testing.expectEqual(Input.none, d.get(action));
            continue;
        }
        const input = d.get(action);
        try testing.expect(input != .none);
        try testing.expect(input != .key or !input.key.reserved());
        try testing.expectEqual(action, d.actionFor(input).?);
    }
}

test "categories list in order, so the screen's headings don't repeat" {
    var last: Category = .movement;
    for (infos) |entry| {
        try testing.expect(@backingInt(entry.category) >= @backingInt(last));
        last = entry.category;
    }
}

test "names read back as the same input" {
    inline for (@typeInfo(Key).@"enum".field_names) |tag| {
        const input: Input = .{ .key = @field(Key, tag) };
        var buf: [16]u8 = undefined;
        try testing.expect(input.eql(Input.parse(input.name(&buf)).?));
    }
    var buf: [16]u8 = undefined;
    const odd: Input = .{ .key = @fromBackingInt(@intCast(200)) };
    try testing.expectEqualStrings("Key 200", odd.name(&buf));
    try testing.expect(odd.eql(Input.parse("key 200").?));
    try testing.expect(Input.parse("mouse left").?.eql(.{ .mouse = .left }));
    try testing.expectEqual(@as(?Input, null), Input.parse("Banana"));
}

test "swapping gives the other action the old input" {
    var b: Bindings = .defaults;
    // Q throws; binding jump to it gives throw Space
    try testing.expectEqual(Action.throw_item, b.swap(.jump, .{ .key = .q }).?);
    try testing.expect(b.get(.jump).eql(.{ .key = .q }));
    try testing.expect(b.get(.throw_item).eql(.{ .key = .space }));
    // a free key takes no other action with it
    try testing.expectEqual(@as(?Action, null), b.swap(.jump, .{ .key = .j }));
    try testing.expect(b.get(.throw_item).eql(.{ .key = .space }));
    // binding an action to its own input changes nothing
    try testing.expectEqual(@as(?Action, null), b.swap(.jump, .{ .key = .j }));
    try testing.expect(b.get(.jump).eql(.{ .key = .j }));
}

test "held reads keys and mouse buttons" {
    var keys: [256]bool = @splat(false);
    keys[@backingInt(Key.w)] = true;
    const b: Bindings = .defaults;
    const down: Held = .{ .keys = &keys, .buttons = 1 << 2 }; // right button
    try testing.expect(b.held(.move_forward, down));
    try testing.expect(!b.held(.move_back, down));
    try testing.expect(b.held(.place_block, down));
    try testing.expect(!b.held(.break_block, down));
    try testing.expect(!b.held(.pause, down));
}

test "the search matches names, inputs and categories in any case" {
    const b: Bindings = .defaults;
    try testing.expect(matches(.jump, &b, "jump"));
    try testing.expect(matches(.jump, &b, "space"));
    try testing.expect(matches(.jump, &b, "SPACE"));
    try testing.expect(matches(.jump, &b, "movement"));
    try testing.expect(matches(.hotbar_slots, &b, "1 - 9"));
    try testing.expect(matches(.break_block, &b, "mouse"));
    try testing.expect(matches(.jump, &b, "  "));
    try testing.expect(!matches(.jump, &b, "zzz"));
}

test "controls.zon keeps only the changes and reads them back" {
    var b: Bindings = .defaults;
    _ = b.swap(.jump, .{ .key = .q });
    _ = b.swap(.inventory, .{ .mouse = .x1 });
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try b.write(&w);
    const text = w.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "move_forward") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\"Mouse 4\"") != null);

    var z: [1024:0]u8 = undefined;
    @memcpy(z[0..text.len], text);
    z[text.len] = 0;
    const back = try Bindings.parse(testing.allocator, z[0..text.len :0]);
    try testing.expectEqualDeep(b, back);
}

test "controls.zon entries that can't be used are skipped" {
    const text =
        \\.{
        \\    .{ .action = "nonsense", .input = "Z" },
        \\    .{ .action = "jump", .input = "Banana" },
        \\    .{ .action = "pause", .input = "Z" },
        \\    .{ .action = "sprint", .input = "1" },
        \\    .{ .action = "sprint", .input = "Right Shift" },
        \\}
    ;
    const b = try Bindings.parse(testing.allocator, text);
    try testing.expect(b.get(.jump).eql(.{ .key = .space }));
    try testing.expect(b.get(.sprint).eql(.{ .key = .right_shift }));
    try testing.expectError(error.ParseZon, Bindings.parse(testing.allocator, "not zon"));
}
