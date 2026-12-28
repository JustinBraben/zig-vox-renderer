//! `zig build skin -- <skin page URL | PNG URL | PNG file> [name]`: puts a Minecraft
//! skin in assets/skins/<name>.png, where the game lists it (the Skin row of the pause
//! menu and the Join screen). assets/skins is git-ignored: skins are other people's
//! work, so they stay on this machine.
//!
//! A Planet Minecraft skin page (https://www.planetminecraft.com/skin/<slug>/) is
//! read for its Download button's link, and that file fetched. The site may turn
//! scripts away (its downloads answer them with 403); then press the page's Download
//! button and give this the downloaded file instead.
//!
//! The name defaults to the page's slug without its number ("neku-sakuraba"), or the
//! file's name. End it in `-slim` or `-classic` to choose the arm width; otherwise the
//! game tells it from the pixels.
//!
//! `fetch_skin --collect <dir>` (run by every build) copies the PNGs in assets/skins,
//! if there's such a folder, into `<dir>` for installing next to the game.

const std = @import("std");
const file_system = @import("file_system");
const skin = @import("skin");

const usage =
    \\usage: zig build skin -- <skin page URL | PNG URL | PNG file> [name]
    \\  e.g. zig build skin -- https://www.planetminecraft.com/skin/neku-sakuraba-3926760/
    \\       zig build skin -- ~/Downloads/neku-sakuraba.png neku-sakuraba
    \\
;

/// largest page or image read
const max_download = 4 * 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--collect")) return collect(io, args[2]);
    // args[1] is the skins folder, from build.zig; then what was passed after `--`
    if (args.len < 3 or args.len > 4) {
        std.debug.print(usage, .{});
        return error.InvalidArgs;
    }
    const out_dir = args[1];
    const source = args[2];
    const remote = std.mem.startsWith(
        u8,
        source,
        "http://",
    ) or std.mem.startsWith(
        u8,
        source,
        "https://",
    );

    const png = if (remote) try download(arena, io, source) else file_system.readFile(
        io,
        arena,
        file_system.cwd(),
        source,
        max_download,
    ) catch |err| {
        std.debug.print("can't read {s}: {t}\n", .{ source, err });
        return err;
    };
    if (!skin.looksLikeSkin(png)) {
        std.debug.print(
            "{s} isn't a Minecraft skin: that's a 64x64 (or old 64x32) PNG\n",
            .{source},
        );
        return error.NotASkin;
    }

    const name = if (args.len == 4) args[3] else try defaultName(arena, source, remote);
    if (name.len == 0 or std.mem.indexOfAny(u8, name, "/\\:") != null) {
        std.debug.print(
            "pick a name without slashes, e.g. `zig build skin -- {s} my-skin`\n",
            .{source},
        );
        return error.BadName;
    }
    const file_name = try std.fmt.allocPrint(arena, "{s}.png", .{name});

    const dir = try file_system.openOrCreateDir(io, file_system.cwd(), out_dir);
    defer dir.close(io);
    try file_system.writeFile(io, dir, file_name, png);
    std.debug.print(
        \\saved assets/skins/{s} ({d} bytes)
        \\run `zig build run` (or `zig build game -Dhot` for a running game) and pick
        \\"{s}" in the Skin row of the pause menu
        \\
    , .{ file_name, png.len, name });
}

/// Copies assets/skins/*.png (from the working directory, the project's) into `out`.
fn collect(io: std.Io, out: []const u8) !void {
    try file_system.createDirPath(io, file_system.cwd(), out);
    const dst = try file_system.openDirToList(io, file_system.cwd(), out);
    defer dst.close(io);
    // what an earlier build left there: a skin since deleted is to go
    var old = dst.iterate();
    while (try old.next(io)) |entry| {
        if (entry.kind == .file) try dst.deleteFile(io, entry.name);
    }
    const src = file_system.openDirToList(
        io,
        file_system.cwd(),
        "assets/skins",
    ) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer src.close(io);
    var it = src.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".png")) continue;
        try src.copyFile(entry.name, dst, entry.name, io, .{});
    }
}

/// The skin's PNG at `url`: the URL itself if it's an image, or the file behind a
/// Planet Minecraft skin page's Download button (`/skin/<slug>/download/file/<id>/`).
/// No other image on a page is taken: favicons and avatars are 64×64 PNGs too.
fn download(arena: std.mem.Allocator, io: std.Io, url: []const u8) ![]const u8 {
    var client: std.http.Client = .{ .allocator = arena, .io = io };
    defer client.deinit();

    const body = get(&client, arena, url) catch |err| {
        refused(url, err);
        return err;
    };
    if (skin.looksLikeSkin(body)) return body;

    const page = planetMinecraftPage(url) orelse {
        std.debug.print("{s} is neither a skin's PNG nor a Planet Minecraft skin page\n", .{url});
        return error.NotASkin;
    };
    var links = DownloadLinks{
        .html = body,
        .prefix = page[std.mem.indexOf(u8, page, "/skin/").?..],
    };
    while (links.next()) |link| {
        const absolute = try resolve(arena, url, link);
        const file = get(&client, arena, absolute) catch |err| {
            refused(absolute, err);
            return err;
        };
        if (skin.looksLikeSkin(file)) return file;
    }
    std.debug.print(
        \\no skin download on {s}.
        \\Press the page's Download button and give the downloaded file instead:
        \\  zig build skin -- ~/Downloads/<file>.png <name>
        \\
    , .{url});
    return error.NoSkinFound;
}

/// GETs `url` and returns its body; fails on anything but 200.
fn get(client: *std.http.Client, arena: std.mem.Allocator, url: []const u8) ![]const u8 {
    var body: std.Io.Writer.Allocating = .init(arena);
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .response_writer = &body.writer,
        .headers = .{ .user_agent = .{ .override = "Mozilla/5.0 (compatible; zig-vox-renderer skin fetcher)" } },
        .extra_headers = &.{.{ .name = "accept", .value = "text/html,image/png,*/*" }},
    });
    if (result.status != .ok) return switch (result.status) {
        .forbidden => error.Forbidden,
        .not_found => error.NotFound,
        else => error.BadStatus,
    };
    if (body.written().len > max_download) return error.TooBig;
    return body.written();
}

fn refused(url: []const u8, err: anyerror) void {
    std.debug.print(
        \\fetching {s} failed: {t}.
        \\The site may turn away scripts. Open the page in a browser, press Download,
        \\and give the downloaded file instead:
        \\  zig build skin -- ~/Downloads/<file>.png <name>
        \\
    , .{ url, err });
}

/// `https://www.planetminecraft.com/skin/<slug>/` (with the slash) for a URL of a
/// Planet Minecraft skin page, else null.
fn planetMinecraftPage(url: []const u8) ?[]const u8 {
    const marker = "planetminecraft.com/skin/";
    const at = std.mem.indexOf(u8, url, marker) orelse return null;
    const slug_start = at + marker.len;
    const slug_end = std.mem.indexOfScalarPos(u8, url, slug_start, '/') orelse url.len;
    if (slug_end == slug_start) return null;
    if (slug_end == url.len) return null;
    return url[0 .. slug_end + 1];
}

/// The skin's name from where it came from: a page's slug without its trailing
/// number, or a file's name without `.png`.
fn defaultName(arena: std.mem.Allocator, source: []const u8, remote: bool) ![]const u8 {
    var path = source;
    if (remote) {
        if (std.mem.indexOfAny(u8, path, "?#")) |end| path = path[0..end];
    }
    path = std.mem.trimEnd(u8, path, "/");
    var base = std.fs.path.basename(path);
    if (std.mem.endsWith(u8, base, ".png")) base = base[0 .. base.len - 4];
    if (remote) if (std.mem.lastIndexOfScalar(u8, base, '-')) |dash| {
        const tail = base[dash + 1 ..];
        const digits = tail.len > 0 and for (tail) |ch| {
            if (!std.ascii.isDigit(ch)) break false;
        } else true;
        if (digits and dash > 0) base = base[0..dash];
    };
    return arena.dupe(u8, base);
}

/// `link` (from a page at `page`) as an absolute URL.
fn resolve(arena: std.mem.Allocator, page: []const u8, link: []const u8) ![]const u8 {
    if (std.mem.startsWith(
        u8,
        link,
        "http://",
    ) or std.mem.startsWith(
        u8,
        link,
        "https://",
    )) return link;
    const scheme_end = (std.mem.indexOf(u8, page, "://") orelse return error.BadUrl) + 3;
    if (std.mem.startsWith(
        u8,
        link,
        "//",
    )) return std.fmt.allocPrint(
        arena,
        "{s}{s}",
        .{ page[0 .. scheme_end - 2], link },
    );
    const host_end = std.mem.indexOfScalarPos(u8, page, scheme_end, '/') orelse page.len;
    if (std.mem.startsWith(
        u8,
        link,
        "/",
    )) return std.fmt.allocPrint(
        arena,
        "{s}{s}",
        .{ page[0..host_end], link },
    );
    const dir_end = (std.mem.lastIndexOfScalar(u8, page, '/') orelse host_end) + 1;
    return std.fmt.allocPrint(arena, "{s}{s}", .{ page[0..@max(dir_end, host_end)], link });
}

/// The links to a skin page's files: `<prefix>download/file/<id>/`, in order.
const DownloadLinks = struct {
    html: []const u8,
    /// the page's path, `/skin/<slug>/`
    prefix: []const u8,
    pos: usize = 0,

    fn next(self: *DownloadLinks) ?[]const u8 {
        while (std.mem.indexOfPos(u8, self.html, self.pos, self.prefix)) |at| {
            self.pos = at + self.prefix.len;
            const rest = self.html[self.pos..];
            if (!std.mem.startsWith(u8, rest, "download/file/")) continue;
            const end = std.mem.indexOfAny(u8, rest, "\"' <>") orelse continue;
            return self.html[at .. self.pos + end];
        }
        return null;
    }
};

const testing = std.testing;

test "names come from the page's slug or the file" {
    const a = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    try testing.expectEqualStrings("neku-sakuraba", try defaultName(
        ar,
        "https://www.planetminecraft.com/skin/neku-sakuraba-3926760/",
        true,
    ));
    try testing.expectEqualStrings(
        "steve-slim",
        try defaultName(ar, "/tmp/x/steve-slim.png", false),
    );
    try testing.expectEqualStrings(
        "https://www.planetminecraft.com/skin/neku-sakuraba-3926760/",
        planetMinecraftPage("https://www.planetminecraft.com/skin/neku-sakuraba-3926760/").?,
    );
    try testing.expectEqual(null, planetMinecraftPage("https://example.com/skin.png"));
}

test "a skin page's download links, made absolute" {
    var links = DownloadLinks{
        .html = "<a href=\"/skin/neku-3/download/remote/1/\"> <a href=\"/skin/neku-3/download/file/10935619/\">",
        .prefix = "/skin/neku-3/",
    };
    try testing.expectEqualStrings("/skin/neku-3/download/file/10935619/", links.next().?);
    try testing.expectEqual(null, links.next());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "https://site.com/files/a.png",
        try resolve(arena.allocator(), "https://site.com/skin/x/", "/files/a.png"),
    );
    try testing.expectEqualStrings(
        "https://cdn.site.com/a.png",
        try resolve(arena.allocator(), "https://site.com/skin/x/", "//cdn.site.com/a.png"),
    );
}
