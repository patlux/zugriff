//! Fuzzy scoring of items against queries.
//!
//! Titles match as a fuzzy subsequence with bonuses for word starts,
//! consecutive characters and prefixes. Keywords (bundle-id components, the
//! executable) match only from their start and always score below a title
//! match.
const std = @import("std");
const text = @import("text.zig");
const Item = @import("item.zig").Item;
const Query = @import("query.zig").Query;

const score_match: i32 = 16;
const score_start: i32 = 24;
const score_boundary: i32 = 18;
const score_consecutive: i32 = 14;
const score_prefix: i32 = 32;
const score_exact: i32 = 48;
const gap_open: i32 = 4;
const gap_step: i32 = 2;
const max_leading_gap: usize = 6;
/// Added for every token that matches the visible title. It keeps any title
/// match above a keyword-only match, no matter how good the alias is.
const title_priority: i32 = 1_000_000;

/// Which characters a text holds, case folded: one bit for each letter and
/// digit of ASCII, the other characters share the rest. A token can only
/// match a text that holds every character of it, so two masks rule most
/// rows out without looking at their text.
pub const Mask = u64;

pub fn maskOf(s: []const u8) Mask {
    var mask: Mask = 0;
    var it = text.iterate(s);
    while (it.next()) |cp| mask |= maskBit(cp);
    return mask;
}

fn maskBit(cp: u21) Mask {
    const l = text.lower(cp);
    const slot: u6 = switch (l) {
        'a'...'z' => @intCast(l - 'a'),
        '0'...'9' => @intCast(26 + (l - '0')),
        else => @intCast(36 + l % 28),
    };
    return @as(Mask, 1) << slot;
}

/// What a row can match at all: its title's characters and its keywords'.
pub const Masks = struct {
    title: Mask,
    keywords: Mask,

    pub fn of(item: Item) Masks {
        var keywords: Mask = 0;
        for (item.keywords) |k| keywords |= maskOf(k);
        return .{ .title = maskOf(item.title), .keywords = keywords };
    }
};

/// A query token, decoded once for all rows.
const Needle = struct {
    token: []const u8,
    /// Its code points, in the matcher's buffer.
    points: []const u21,
    mask: Mask,
};

/// Scores items against queries: one matcher lives for one search pass and
/// stays where it is meanwhile. Its own buffers hold the decoded query and
/// one decoded text; only a very long query or text reaches the heap.
pub const Matcher = struct {
    gpa: std.mem.Allocator,
    /// The tokens of the query `begin` got.
    needles: []const Needle = &.{},
    needle_buf: [8]Needle = undefined,
    points_buf: [64]u21 = undefined,
    haystack_buf: [128]u21 = undefined,
    needle_heap: std.ArrayList(Needle) = .empty,
    points_heap: std.ArrayList(u21) = .empty,
    haystack_heap: std.ArrayList(u21) = .empty,

    pub fn init(gpa: std.mem.Allocator) Matcher {
        return .{ .gpa = gpa };
    }

    pub fn deinit(m: *Matcher) void {
        m.needle_heap.deinit(m.gpa);
        m.points_heap.deinit(m.gpa);
        m.haystack_heap.deinit(m.gpa);
        m.* = undefined;
    }

    /// Room for `n` items: `buf` while it is large enough, else `heap`.
    fn room(m: *Matcher, comptime T: type, buf: []T, heap: *std.ArrayList(T), n: usize) ![]T {
        if (n <= buf.len) return buf[0..n];
        heap.clearRetainingCapacity();
        return heap.addManyAsSlice(m.gpa, n);
    }

    /// Decodes the query's tokens for the `scoreNext` calls that follow.
    pub fn begin(m: *Matcher, query: Query) !void {
        // A token has at most as many code points as bytes.
        var bytes: usize = 0;
        for (query.tokens) |token| bytes += token.len;
        const needles = try m.room(Needle, &m.needle_buf, &m.needle_heap, query.tokens.len);
        const points = try m.room(u21, &m.points_buf, &m.points_heap, bytes);
        var count: usize = 0;
        var used: usize = 0;
        for (query.tokens) |token| {
            const start = used;
            var it = text.iterate(token);
            while (it.next()) |cp| {
                points[used] = cp;
                used += 1;
            }
            if (used == start) continue;
            needles[count] = .{ .token = token, .points = points[start..used], .mask = maskOf(token) };
            count += 1;
        }
        m.needles = needles[0..count];
    }

    /// How well `query` matches `item`; null when it does not.
    ///
    /// Every query token must match the title or one of the keywords.
    pub fn score(m: *Matcher, item: Item, query: Query) !?i32 {
        try m.begin(query);
        const points = try m.scoreNext(item, .of(item));
        return points;
    }

    /// `score` for the query of the last `begin`; `masks` are `item`'s.
    pub fn scoreNext(m: *Matcher, item: Item, masks: Masks) !?i32 {
        var total: i32 = 0;
        for (m.needles) |needle| {
            var best: ?i32 = null;
            if (needle.mask & ~masks.title == 0) {
                if (try m.scoreText(needle.points, item.title)) |s| best = s + title_priority;
            }
            // Only a prefix match counts for an alias, otherwise every app
            // with a `com.apple.*` bundle would match almost any query.
            if (needle.mask & ~masks.keywords == 0) for (item.keywords) |keyword| {
                if (!text.startsWithFold(keyword, needle.token)) continue;
                if (try m.scoreText(needle.points, keyword)) |s| best = if (best) |b| @max(b, s) else s;
            };
            total += best orelse return null;
        }
        return total;
    }

    fn scoreText(m: *Matcher, needle: []const u21, s: []const u8) !?i32 {
        // Nearly every app name and bundle identifier is ASCII: its bytes
        // are its code points.
        if (isAscii(s)) return matchText(u8, needle, s);
        const haystack = try m.room(u21, &m.haystack_buf, &m.haystack_heap, s.len);
        var count: usize = 0;
        var it = text.iterate(s);
        while (it.next()) |cp| {
            haystack[count] = cp;
            count += 1;
        }
        return matchText(u21, needle, haystack[0..count]);
    }
};

fn isAscii(s: []const u8) bool {
    for (s) |b| if (b >= 0x80) return false;
    return true;
}

/// Scores one token against one string: case-insensitive and greedy, the
/// leftmost occurrence of each character wins. `haystack` holds code
/// points, or the bytes of an ASCII string.
fn matchText(comptime T: type, needle: []const u21, haystack: []const T) ?i32 {
    if (haystack.len == 0) return null;
    var position = findFrom(T, haystack, 0, needle[0]) orelse return null;

    var s: i32 = score_match - leadingGapPenalty(position);
    if (position == 0) {
        s += score_start;
    } else if (isWordBoundary(T, haystack, position)) {
        s += score_boundary;
    }

    const first_position = position;
    for (needle[1..]) |nc| {
        const next = findFrom(T, haystack, position + 1, nc) orelse return null;
        s += score_match;
        if (next == position + 1) {
            s += score_consecutive;
        } else {
            const gap = next - position - 1;
            s -= gap_open + gap_step * @as(i32, @intCast(gap -| 1));
        }
        if (isWordBoundary(T, haystack, next)) s += score_boundary;
        position = next;
    }

    if (first_position == 0) {
        s += score_prefix;
        if (needle.len == haystack.len) s += score_exact;
    }
    return s;
}

fn findFrom(comptime T: type, haystack: []const T, start: usize, cp: u21) ?usize {
    if (start > haystack.len) return null;
    for (haystack[start..], start..) |c, i| if (text.eqlFold(c, cp)) return i;
    return null;
}

fn leadingGapPenalty(position: usize) i32 {
    return gap_step * @as(i32, @intCast(@min(position, max_leading_gap)));
}

fn isWordBoundary(comptime T: type, chars: []const T, position: usize) bool {
    if (position == 0) return false;
    const previous: u21 = chars[position - 1];
    const current: u21 = chars[position];
    return !text.isAlphanumeric(previous) or (text.isLower(previous) and text.isUpper(current));
}

const testing = std.testing;

fn testItem(title: []const u8) Item {
    return .{ .title = title, .action = .{ .launch_application = "/Applications/Test.app" } };
}

fn scoreTitle(title: []const u8, q: []const u8) !i32 {
    var m: Matcher = .init(testing.allocator);
    defer m.deinit();
    const query = try Query.init(testing.allocator, q);
    defer query.deinit(testing.allocator);
    return (try m.score(testItem(title), query)).?;
}

fn matches(it: Item, q: []const u8) !bool {
    var m: Matcher = .init(testing.allocator);
    defer m.deinit();
    const query = try Query.init(testing.allocator, q);
    defer query.deinit(testing.allocator);
    return (try m.score(it, query)) != null;
}

test "exact title beats merely prefixed title" {
    try testing.expect(try scoreTitle("Safari", "safari") > try scoreTitle("Safari Technology Preview", "safari"));
}

test "prefix beats infix" {
    try testing.expect(try scoreTitle("Safari", "saf") > try scoreTitle("Xcode Safari Helper", "saf"));
}

test "consecutive characters beat scattered characters" {
    try testing.expect(try scoreTitle("Terminal", "term") > try scoreTitle("Terminal", "trml"));
}

test "word boundaries beat matches inside a word" {
    try testing.expect(try scoreTitle("System Settings", "st") > try scoreTitle("LastPass", "st"));
}

test "matching is case-insensitive, also beyond ASCII" {
    try testing.expectEqual(try scoreTitle("Safari", "safari"), try scoreTitle("Safari", "SAFARI"));
    try testing.expectEqual(try scoreTitle("Safari", "safari"), try scoreTitle("Safari", "SaFaRi"));
    try testing.expect(try matches(testItem("Über"), "über"));
    try testing.expect(try matches(testItem("Über"), "ÜBER"));
}

test "every token has to match" {
    const it = testItem("Google Chrome");
    try testing.expect(try matches(it, "google"));
    try testing.expect(try matches(it, "google chrome"));
    try testing.expect(!try matches(it, "google safari"));
    try testing.expect(!try matches(testItem("Safari"), "safari zzz"));
}

test "keywords match from the start and score below the title" {
    var keyword_item = testItem("Google");
    keyword_item.keywords = &.{"Chrome"};
    try testing.expect(try scoreTitle("Google Chrome", "chrome") > blk: {
        var m: Matcher = .init(testing.allocator);
        defer m.deinit();
        const q = try Query.init(testing.allocator, "chrome");
        defer q.deinit(testing.allocator);
        break :blk (try m.score(keyword_item, q)).?;
    });

    var chess = testItem("Chess");
    chess.keywords = &.{ "Chess", "com" };
    try testing.expect(try matches(chess, "che"));
    try testing.expect(!try matches(chess, "calc"));
}

/// The scoring as it was first written: every text decoded for every
/// token, no masks, no shortcut for ASCII. The tests hold `Matcher` to it.
fn referenceScore(gpa: std.mem.Allocator, item: Item, query: Query) !?i32 {
    if (query.isEmpty()) return 0;
    var needle: std.ArrayList(u21) = .empty;
    defer needle.deinit(gpa);
    var haystack: std.ArrayList(u21) = .empty;
    defer haystack.deinit(gpa);
    var total: i32 = 0;
    for (query.tokens) |token| {
        needle.clearRetainingCapacity();
        try text.decodeInto(gpa, token, &needle);
        if (needle.items.len == 0) continue;
        haystack.clearRetainingCapacity();
        try text.decodeInto(gpa, item.title, &haystack);
        var best: ?i32 = if (matchText(u21, needle.items, haystack.items)) |s| s + title_priority else null;
        for (item.keywords) |keyword| {
            if (!text.startsWithFold(keyword, token)) continue;
            haystack.clearRetainingCapacity();
            try text.decodeInto(gpa, keyword, &haystack);
            if (matchText(u21, needle.items, haystack.items)) |s| best = if (best) |b| @max(b, s) else s;
        }
        total += best orelse return null;
    }
    return total;
}

/// `s`, `n` times; the caller frees it.
fn repeated(s: []const u8, n: usize) ![]u8 {
    const out = try testing.allocator.alloc(u8, s.len * n);
    for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
    return out;
}

test "the masks and the ASCII shortcut score as decoding every text does" {
    const gpa = testing.allocator;
    const long = try repeated("Ein sehr langer Name mit Ümläuten ", 6);
    defer gpa.free(long);
    const rows = [_]Item{
        testItem("Safari"),
        testItem("Safari Technology Preview"),
        testItem("System Settings"),
        testItem("Visual Studio Code"),
        testItem("Über"),
        testItem("ÜBERSICHT"),
        testItem("Çalışma Alanı"),
        testItem("Αθήνα Maps"),
        testItem("Москва Metro"),
        testItem("日本語入力"),
        testItem("1Password 7"),
        testItem("a-b_c.d e"),
        testItem("iTerm"),
        testItem("LastPass"),
        testItem(""),
        testItem(long),
        .{ .title = "Google", .keywords = &.{ "Chrome", "chrome", "com" }, .action = .open_help },
        .{ .title = "Chess", .keywords = &.{ "Chess", "ÜberSchach", "schach" }, .action = .open_help },
        .{ .title = "Rechner", .keywords = &.{ "calculator", "Calculator", "" }, .action = .open_help },
        .{ .title = "Büro", .keywords = &.{ "office", "Öffice", long }, .action = .open_help },
    };
    const queries = [_][]const u8{
        "s",      "sa",        "saf",  "safari", "SAFARI", "sys set", "set sys", "code", "vsc",
        "über",
        "ÜBER",
        "uber",
        "ü",
        "çal",
        "ı",
        "αθ",
        "ΑΘΉΝΑ",
        "мос",
        "МОСКВА",
        "日本",
        "1p",     "7",         "a b",  "abc",    "a-b",    "it",      "st",      "zzz",  "chrome",
        "ch",     "che",       "calc", "com",    "schach",
        "übersch",
        "öff",
        "office", "ein mit",
        "ümläuten",
        "x",      " ",         "",     "e",      "g c",    "goo chr", "\xff",
        "sä",
        "long",   "name name", "r",
    };
    var m: Matcher = .init(gpa);
    defer m.deinit();
    var compared: usize = 0;
    for (queries) |q| {
        // As the palette gives it, and with its capitals kept.
        const lowered = try Query.init(gpa, q);
        defer lowered.deinit(gpa);
        var raw_tokens: [4][]const u8 = undefined;
        var count: usize = 0;
        var words = text.words(q);
        while (words.next()) |w| : (count += 1) raw_tokens[count] = w;
        const raw: Query = .{ .raw = q, .tokens = raw_tokens[0..count] };
        for ([_]Query{ lowered, raw }) |query| {
            try m.begin(query);
            for (rows) |row| {
                const want = try referenceScore(gpa, row, query);
                errdefer std.debug.print("\"{s}\" for \"{s}\": reference {?d}\n", .{ q, row.title, want });
                try testing.expectEqual(want, try m.scoreNext(row, .of(row)));
                // A row whose masks rule the token out has no score.
                if (want != null and !query.isEmpty()) for (query.tokens) |token| {
                    const masks: Masks = .of(row);
                    try testing.expect(maskOf(token) & ~(masks.title | masks.keywords) == 0);
                };
                compared += 1;
            }
        }
        try testing.expectEqual(try referenceScore(gpa, rows[4], lowered), try m.score(rows[4], lowered));
    }
    try testing.expect(compared == queries.len * rows.len * 2);
}

test "a long query and a long name leave the matcher's own buffers" {
    const gpa = testing.allocator;
    const title = try repeated("Ünïcödé ", 40);
    defer gpa.free(title);
    const q = try repeated("ünï cöd ", 12);
    defer gpa.free(q);
    const query = try Query.init(gpa, q);
    defer query.deinit(gpa);
    try testing.expect(query.tokens.len > 8);
    var m: Matcher = .init(gpa);
    defer m.deinit();
    const row = testItem(title);
    try testing.expectEqual(try referenceScore(gpa, row, query), try m.score(row, query));
    try testing.expect((try m.score(row, query)) != null);
    // And back to a short one in the same matcher.
    try testing.expect(try matches(testItem("Über"), "über"));
    const short = try Query.init(gpa, "ünï");
    defer short.deinit(gpa);
    try testing.expectEqual(try referenceScore(gpa, row, short), try m.score(row, short));
}

test "empty queries match everything" {
    try testing.expect(try matches(testItem("Safari"), "   "));
    try testing.expect(try matches(testItem("Safari"), ""));
}
