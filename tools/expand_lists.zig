//! Adds a trailing comma to long single-line struct literals, calls and function
//! signatures so that `zig fmt` puts one element per line.
//! Usage: expand_lists <file.zig>...   (prints the number of commas added per file)

const std = @import("std");
const Ast = std.zig.Ast;

/// struct literal with named fields: at least this many fields...
const struct_min_fields = 3;
/// ...and at least this long (from `.{` to `}`)
const struct_min_len = 45;
/// any list (2+ elements) on a line longer than this is expanded
const max_line = 100;

const Candidate = struct { open: Ast.TokenIndex, close: Ast.TokenIndex };

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cwd = std.Io.Dir.cwd();

    var total: usize = 0;
    for (args[1..]) |path| {
        const source = try cwd.readFileAllocOptions(io, path, gpa, .limited(64 << 20), .of(u8), 0);
        defer gpa.free(source);

        var tree = try Ast.parse(gpa, source, .{});
        defer tree.deinit(gpa);
        if (tree.errors.len != 0) {
            std.debug.print("skipping {s}: parse errors\n", .{path});
            continue;
        }

        var candidates: std.ArrayList(Candidate) = .empty;
        defer candidates.deinit(gpa);
        try collect(gpa, &tree, &candidates);
        if (candidates.items.len == 0) continue;

        // outermost first: earliest open, then the widest
        std.mem.sort(Candidate, candidates.items, {}, struct {
            fn lessThan(_: void, a: Candidate, b: Candidate) bool {
                return if (a.open != b.open) a.open < b.open else a.close > b.close;
            }
        }.lessThan);

        var inserts: std.ArrayList(usize) = .empty;
        defer inserts.deinit(gpa);
        var covered_until: ?Ast.TokenIndex = null;
        for (candidates.items) |cand| {
            if (covered_until) |end| if (cand.open < end) continue;
            covered_until = cand.close;
            const before = cand.close - 1;
            try inserts.append(gpa, tree.tokenStart(before) + tree.tokenSlice(before).len);
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var last: usize = 0;
        for (inserts.items) |at| {
            try out.appendSlice(gpa, source[last..at]);
            try out.append(gpa, ',');
            last = at;
        }
        try out.appendSlice(gpa, source[last..]);
        try cwd.writeFile(io, .{ .sub_path = path, .data = out.items });

        std.debug.print("{s}: {d}\n", .{ path, inserts.items.len });
        total += inserts.items.len;
    }
    std.debug.print("total: {d}\n", .{total});
}

fn collect(gpa: std.mem.Allocator, tree: *const Ast, out: *std.ArrayList(Candidate)) !void {
    for (1..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        var buf2: [2]Ast.Node.Index = undefined;
        var buf1: [1]Ast.Node.Index = undefined;

        if (tree.fullStructInit(&buf2, node)) |si| {
            const n = si.ast.fields.len;
            if (n < 2) continue;
            const open = si.ast.lbrace;
            const close = matching(tree, open) orelse continue;
            if (!eligible(tree, open, close)) continue;
            const len = tree.tokenStart(close) + 1 - tree.tokenStart(open);
            if ((n >= struct_min_fields and len >= struct_min_len) or lineLen(
                tree,
                open,
            ) > max_line)
                try out.append(gpa, .{ .open = open, .close = close });
        } else if (tree.fullCall(&buf1, node)) |call| {
            if (call.ast.params.len < 2) continue;
            try addIfLong(gpa, tree, out, call.ast.lparen);
        } else if (tree.fullFnProto(&buf1, node)) |proto| {
            // count params by commas at depth 1 (anytype params have no node)
            const open = proto.lparen;
            const close = matching(tree, open) orelse continue;
            if (close - open < 4) continue; // fewer than two params
            try addIfLong(gpa, tree, out, open);
        }
    }
}

fn addIfLong(
    gpa: std.mem.Allocator,
    tree: *const Ast,
    out: *std.ArrayList(Candidate),
    open: Ast.TokenIndex,
) !void {
    const close = matching(tree, open) orelse return;
    if (!eligible(tree, open, close)) return;
    if (lineLen(tree, open) <= max_line) return;
    if (!hasTopLevelComma(tree, open, close)) return;
    try out.append(gpa, .{ .open = open, .close = close });
}

/// On one line, not empty, no trailing comma yet.
fn eligible(tree: *const Ast, open: Ast.TokenIndex, close: Ast.TokenIndex) bool {
    if (close == open + 1) return false;
    if (tree.tokenTag(close - 1) == .comma) return false;
    const between = tree.source[tree.tokenStart(open)..tree.tokenStart(close)];
    return std.mem.indexOfScalar(u8, between, '\n') == null;
}

fn hasTopLevelComma(tree: *const Ast, open: Ast.TokenIndex, close: Ast.TokenIndex) bool {
    var depth: usize = 0;
    var t = open + 1;
    while (t < close) : (t += 1) switch (tree.tokenTag(t)) {
        .l_paren, .l_brace, .l_bracket => depth += 1,
        .r_paren, .r_brace, .r_bracket => depth -= 1,
        .comma => if (depth == 0) return true,
        else => {},
    };
    return false;
}

fn matching(tree: *const Ast, open: Ast.TokenIndex) ?Ast.TokenIndex {
    var depth: usize = 0;
    var t = open;
    while (t < tree.tokens.len) : (t += 1) switch (tree.tokenTag(t)) {
        .l_paren, .l_brace, .l_bracket => depth += 1,
        .r_paren, .r_brace, .r_bracket => {
            depth -= 1;
            if (depth == 0) return t;
        },
        .eof => return null,
        else => {},
    };
    return null;
}

fn lineLen(tree: *const Ast, token: Ast.TokenIndex) usize {
    const at = tree.tokenStart(token);
    const start = if (std.mem.lastIndexOfScalar(u8, tree.source[0..at], '\n')) |nl| nl + 1 else 0;
    const end = std.mem.indexOfScalarPos(u8, tree.source, at, '\n') orelse tree.source.len;
    var len = end - start;
    if (len > 0 and tree.source[start + len - 1] == '\r') len -= 1;
    return len;
}
