//! Queries that name exactly one thing instead of describing a search.
//!
//! A typed absolute path or a web address is not a search term: the palette
//! can open it directly. Detection lives here so the UI never has to guess
//! which rows a query means.
const std = @import("std");
const text = @import("text.zig");

pub const DirectTarget = union(enum) {
    /// A path that exists, with a leading `~` already expanded and any
    /// shell quoting or `file://` encoding removed.
    path: []const u8,
    /// A web address with an explicit `http` or `https` scheme, as typed.
    url: []const u8,

    /// Classifies a raw query; null keeps it a search. The result lives in
    /// `arena`.
    ///
    /// Only absolute paths count, because a relative one would resolve
    /// against the agent's working directory rather than the place the user
    /// means. URLs need their scheme so that `example.com` still searches.
    ///
    /// Paths come as tools copy them, too: escaped for a shell
    /// (`Application\ Support`), in quotes, or as a `file://` URL.
    pub fn detect(arena: std.mem.Allocator, io: std.Io, home: ?[]const u8, raw: []const u8) !?DirectTarget {
        const trimmed = text.trim(raw);
        if (webAddress(trimmed)) |url| return .{ .url = try arena.dupe(u8, url) };
        if (try existingPath(arena, io, home, trimmed)) |p| return .{ .path = p };
        return null;
    }
};

fn webAddress(raw: []const u8) ?[]const u8 {
    const scheme_len: usize = for ([_][]const u8{ "https://", "http://" }) |scheme| {
        if (raw.len >= scheme.len and std.ascii.eqlIgnoreCase(raw[0..scheme.len], scheme)) break scheme.len;
    } else return null;
    const rest = raw[scheme_len..];
    // A URL without a host or with whitespace is a typo, not a link.
    if (rest.len == 0) return null;
    var it = text.iterate(rest);
    while (it.next()) |cp| if (text.isWhitespace(cp)) return null;
    return raw;
}

/// The first reading of `raw` that names an existing path. The text as typed
/// comes first, because a file name may hold a backslash or a quote itself;
/// then the `file://` URL, the shell word, and a URL in quotes.
fn existingPath(arena: std.mem.Allocator, io: std.Io, home: ?[]const u8, raw: []const u8) !?[]const u8 {
    if (try existingLiteral(arena, io, home, raw)) |p| return p;
    if (try fileUrlPath(arena, raw)) |decoded| {
        if (try existingLiteral(arena, io, home, decoded)) |p| return p;
    }
    const word = try shellWord(arena, raw) orelse return null;
    if (try existingLiteral(arena, io, home, word)) |p| return p;
    if (try fileUrlPath(arena, word)) |decoded| {
        if (try existingLiteral(arena, io, home, decoded)) |p| return p;
    }
    return null;
}

/// `raw` itself as an absolute path or below `~`, if it exists.
fn existingLiteral(arena: std.mem.Allocator, io: std.Io, home: ?[]const u8, raw: []const u8) !?[]const u8 {
    const path: []const u8 = if (std.mem.startsWith(u8, raw, "~/")) blk: {
        const h = home orelse return null;
        if (h.len == 0) return null;
        const rest = raw[2..];
        if (rest.len == 0) break :blk try arena.dupe(u8, h);
        break :blk try arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, h, "/"), rest });
    } else if (std.mem.eql(u8, raw, "~")) blk: {
        const h = home orelse return null;
        if (h.len == 0) return null;
        break :blk try arena.dupe(u8, h);
    } else if (std.mem.startsWith(u8, raw, "/")) try arena.dupe(u8, raw) else return null;

    // Every stat error counts as missing: a path the agent cannot see is
    // not a path it should offer.
    std.Io.Dir.accessAbsolute(io, path, .{}) catch return null;
    return path;
}

/// The path of a `file:///…` or `file://localhost/…` URL, percent-decoded.
/// Null for any other text and for URLs that name another host.
fn fileUrlPath(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    const scheme = "file://";
    if (raw.len < scheme.len or !std.ascii.eqlIgnoreCase(raw[0..scheme.len], scheme)) return null;
    var rest = raw[scheme.len..];
    const local = "localhost";
    if (rest.len >= local.len and std.ascii.eqlIgnoreCase(rest[0..local.len], local)) rest = rest[local.len..];
    if (!std.mem.startsWith(u8, rest, "/")) return null;
    const decoded = std.Uri.percentDecodeInPlace(try arena.dupe(u8, rest));
    // `%00` would end the path early for the system.
    if (std.mem.findScalar(u8, decoded, 0) != null) return null;
    return decoded;
}

/// `raw` read as one shell word, as Terminal's drag and drop and many tools
/// copy a path: a backslash keeps the next character, single quotes keep
/// everything up to the next one, double quotes keep everything but `\`
/// before `$`, `` ` ``, `"`, `\`. Null when the text has no quoting, more
/// than one word or an open quote.
fn shellWord(arena: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    if (std.mem.findAny(u8, raw, "\\'\"") == null) return null;
    var out: std.ArrayList(u8) = try .initCapacity(arena, raw.len);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        switch (raw[i]) {
            '\\' => {
                i += 1;
                if (i == raw.len) return null;
                out.appendAssumeCapacity(raw[i]);
            },
            '\'' => {
                const end = std.mem.findScalarPos(u8, raw, i + 1, '\'') orelse return null;
                out.appendSliceAssumeCapacity(raw[i + 1 .. end]);
                i = end;
            },
            '"' => {
                i += 1;
                while (true) : (i += 1) {
                    if (i == raw.len) return null;
                    switch (raw[i]) {
                        '"' => break,
                        '\\' => if (i + 1 < raw.len and std.mem.findScalar(u8, "$`\"\\", raw[i + 1]) != null) {
                            i += 1;
                            out.appendAssumeCapacity(raw[i]);
                        } else out.appendAssumeCapacity('\\'),
                        else => |b| out.appendAssumeCapacity(b),
                    }
                }
            },
            // An unquoted blank separates words: not one path.
            ' ', '\t' => return null,
            else => |b| out.appendAssumeCapacity(b),
        }
    }
    return out.items;
}

const testing = std.testing;

fn homeDir() ?[]const u8 {
    const h = std.c.getenv("HOME") orelse return null;
    return std.mem.span(h);
}

fn detect(raw: []const u8) !?DirectTarget {
    const found = try detectIn(homeDir(), raw);
    return found;
}

fn detectIn(home: ?[]const u8, raw: []const u8) !?DirectTarget {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = try DirectTarget.detect(arena.allocator(), testing.io, home, raw) orelse return null;
    // Copied out of the arena for the caller's comparison.
    return switch (found) {
        .path => |p| .{ .path = try testing.allocator.dupe(u8, p) },
        .url => |u| .{ .url = try testing.allocator.dupe(u8, u) },
    };
}

fn free(t: ?DirectTarget) void {
    if (t) |v| switch (v) {
        inline else => |s| testing.allocator.free(s),
    };
}

test "detects existing absolute paths and trims whitespace" {
    const tmp = "/tmp";
    const a = try detect("  /tmp  ");
    defer free(a);
    try testing.expectEqualStrings(tmp, a.?.path);
    try testing.expect(try detect("/zugriff/does/not/exist") == null);
}

test "expands the home shortcut" {
    const home = homeDir() orelse return error.SkipZigTest;
    const a = try detect("~");
    defer free(a);
    try testing.expectEqualStrings(home, a.?.path);
    const b = try detect("~/");
    defer free(b);
    try testing.expectEqualStrings(home, b.?.path);
    try testing.expect(try detect("~/zugriff-does-not-exist") == null);
}

/// A fresh test folder with empty files; `/tmp` is a link to `/private/tmp`.
fn makeFiles(comptime dir: []const u8, names: []const []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(testing.io, "/private" ++ dir);
    for (names) |name| {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const file = try std.mem.print(&buf, "{s}/{s}", .{ dir, name });
        try cwd.createDirPath(testing.io, std.Io.Dir.path.dirname(file).?);
        try cwd.writeFile(testing.io, .{ .sub_path = file, .data = "" });
    }
}

fn expectPath(expected: []const u8, found: ?DirectTarget) !void {
    defer free(found);
    const t = found orelse return error.TestExpectedPath;
    try testing.expectEqualStrings(expected, t.path);
}

test "reads paths as tools copy them: escaped, quoted, as file URL" {
    const dir = "/tmp/zugriff-direct-copied";
    try makeFiles(dir, &.{"Application Support/a (1) & it's.png"});
    defer std.Io.Dir.cwd().deleteTree(testing.io, "/private" ++ dir) catch {};
    const file = dir ++ "/Application Support/a (1) & it's.png";
    for ([_][]const u8{
        dir ++ "/Application\\ Support/a\\ \\(1\\)\\ \\&\\ it\\'s.png",
        "'" ++ dir ++ "/Application Support/a (1) & it'\\''s.png'",
        "\"" ++ dir ++ "/Application Support/a (1) & it's.png\"",
        // Pasted with a trailing line break, only the blanks escaped.
        "  " ++ dir ++ "/Application\\ Support/a\\ (1)\\ &\\ it\\'s.png\n",
        "file://" ++ dir ++ "/Application%20Support/a%20(1)%20%26%20it's.png",
        "file://localhost" ++ dir ++ "/Application%20Support/a%20%281%29%20&%20it%27s.png",
        "FILE://" ++ dir ++ "/Application Support/a (1) & it's.png",
        "'file://" ++ dir ++ "/Application%20Support/a%20(1)%20&%20it%27s.png'",
    }) |spec| {
        try expectPath(file, try detect(spec));
    }
}

test "reads escaped and quoted paths below home" {
    const dir = "/tmp/zugriff-direct-home";
    try makeFiles(dir, &.{"Library/Application Support/notiz.txt"});
    defer std.Io.Dir.cwd().deleteTree(testing.io, "/private" ++ dir) catch {};
    const file = dir ++ "/Library/Application Support/notiz.txt";
    for ([_][]const u8{
        "~/Library/Application\\ Support/notiz.txt",
        "'~/Library/Application Support/notiz.txt'",
        "\"~/Library/Application Support/notiz.txt\"",
    }) |spec| {
        try expectPath(file, try detectIn(dir, spec));
    }
}

test "the text as typed wins over its shell reading" {
    const both = "/tmp/zugriff-direct-literal";
    try makeFiles(both, &.{ "a\\ b", "a b" });
    defer std.Io.Dir.cwd().deleteTree(testing.io, "/private" ++ both) catch {};
    try expectPath(both ++ "/a\\ b", try detect(both ++ "/a\\ b"));
    const only = "/tmp/zugriff-direct-unescaped";
    try makeFiles(only, &.{"a b"});
    defer std.Io.Dir.cwd().deleteTree(testing.io, "/private" ++ only) catch {};
    try expectPath(only ++ "/a b", try detect(only ++ "/a\\ b"));
}

test "quoting does not make other text a path" {
    const dir = "/tmp/zugriff-direct-not";
    try makeFiles(dir, &.{"Application Support/x"});
    defer std.Io.Dir.cwd().deleteTree(testing.io, "/private" ++ dir) catch {};
    for ([_][]const u8{
        // Relative, also when quoted or escaped.
        "Application\\ Support",
        "'Application Support/x'",
        "file:Application%20Support",
        // Another host, an encoded NUL, an open quote, a lone backslash.
        "file://example.com" ++ dir ++ "/Application%20Support/x",
        "file://" ++ dir ++ "%00/Application%20Support/x",
        "'" ++ dir ++ "/Application Support/x",
        "\"" ++ dir ++ "/Application Support/x",
        dir ++ "/Application\\",
        // Two words, and escaped paths that do not exist.
        dir ++ "/Application\\ Support/x " ++ dir,
        "/zugriff/does\\ not/exist",
        "file:///zugriff/does%20not/exist",
    }) |spec| {
        const found = try detect(spec);
        defer free(found);
        if (found) |t| std.debug.print("unexpected for {s}: {s}\n", .{ spec, t.path });
        try testing.expect(found == null);
    }
}

test "relative paths and bare words stay searches" {
    for ([_][]const u8{ "main.rs", "./relative", "../relative", "com.apple.Safari" }) |spec| {
        try testing.expect(try detect(spec) == null);
    }
}

test "web addresses need a scheme and a host" {
    for ([_][]const u8{ "https://example.com", "http://localhost:3000/path?query=1", "HTTPS://EXAMPLE.COM" }) |spec| {
        const t = try detect(spec);
        defer free(t);
        try testing.expectEqualStrings(spec, t.?.url);
    }
    for ([_][]const u8{
        "https://",
        "http://",
        "https://example.com with a space",
        "example.com",
        "www.example.com",
        "mailto:nobody@example.com",
        "/https://example.com",
    }) |spec| {
        try testing.expect(try detect(spec) == null);
    }
}
