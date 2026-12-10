//! Emoji for the picker: the compiled-in table, the search over German and
//! English names, keywords and shortcodes (the palette's language ranks
//! first), and the remembered preferences.
//!
//! The table comes from `scripts/emoji_data.py` and is static data in the
//! binary: the texts once in `emoji_strings.txt`, the table only where they
//! lie. Nothing is read, parsed or downloaded at run time, so the picker has
//! its emoji the moment the palette opens.
const std = @import("std");
const builtin = @import("builtin");
const text = @import("text.zig");
const Language = @import("language.zig").Language;
const data = @import("emoji_data.zig");

/// Recently used emoji the preferences keep; two rows of the grid.
pub const recent_limit = 24;

/// The Unicode emoji groups, in the order the grid shows them.
pub const Group = enum {
    smileys,
    people,
    animals,
    food,
    travel,
    activities,
    objects,
    symbols,
    flags,

    pub const all = [_]Group{ .smileys, .people, .animals, .food, .travel, .activities, .objects, .symbols, .flags };

    pub fn title(g: Group) []const u8 {
        return switch (g) {
            .smileys => "Smileys & Gefühle",
            .people => "Menschen & Körper",
            .animals => "Tiere & Natur",
            .food => "Essen & Trinken",
            .travel => "Reisen & Orte",
            .activities => "Aktivitäten",
            .objects => "Objekte",
            .symbols => "Symbole",
            .flags => "Flaggen",
        };
    }

    /// The emoji that stands for the group in the category bar.
    pub fn icon(g: Group) []const u8 {
        return switch (g) {
            .smileys => "😀",
            .people => "👋",
            .animals => "🐻",
            .food => "🍔",
            .travel => "🚗",
            .activities => "⚽",
            .objects => "💡",
            .symbols => "❤️",
            .flags => "🏳️",
        };
    }
};

/// A skin tone: the default yellow or one of the five Fitzpatrick modifiers.
pub const Tone = enum(u8) {
    default,
    light,
    medium_light,
    medium,
    medium_dark,
    dark,

    pub const count = 6;

    pub fn index(t: Tone) usize {
        return @backingInt(t);
    }

    pub fn fromIndex(i: usize) ?Tone {
        if (i >= count) return null;
        return @fromBackingInt(@intCast(i));
    }
};

/// One emoji of the table.
pub const Emoji = struct {
    /// The fully-qualified sequence that gets inserted.
    glyph: []const u8,
    group: Group,
    /// German CLDR name, for example `Gesicht mit Freudentränen`.
    name: []const u8,
    /// The name lowercased and without umlauts, for searching.
    folded: []const u8,
    /// German keywords, folded like `folded`, separated by `|`.
    keywords: []const u8,
    /// English name, then English keywords, folded, separated by `|`.
    english: []const u8,
    /// gemoji shortcodes without colons, separated by `|`.
    codes: []const u8,
    /// English CLDR name as written, for example `face with tears of joy`.
    english_name: []const u8,
    /// The five skin-toned variants, light to dark.
    tones: ?[5][]const u8,

    /// The name shown in `language`.
    pub fn nameIn(e: Emoji, language: Language) []const u8 {
        return if (language == .de) e.name else e.english_name;
    }

    /// Shortcodes such as `joy` for `:joy:`.
    pub fn shortcodes(e: Emoji) std.mem.TokenIterator(u8, .scalar) {
        return std.mem.tokenizeScalar(u8, e.codes, '|');
    }

    pub fn hasTones(e: Emoji) bool {
        return e.tones != null;
    }

    /// The glyph in `tone`; emoji without skin tones ignore it.
    pub fn withTone(e: Emoji, tone: Tone) []const u8 {
        if (e.tones) |t| if (tone != .default) return t[tone.index() - 1];
        return e.glyph;
    }
};

/// Where one emoji lies in the generated `emoji_strings.txt`: its fields
/// follow each other from `start`, each ended by a tab or, the last one,
/// by the newline.
pub const Record = struct {
    start: u32,
    group: Group,
    /// Byte lengths of glyph, name, folded, keywords, english, codes and
    /// english_name, then of the five skin-toned glyphs (zero without skin
    /// tones).
    lens: [text_fields + 5]u16,

    const text_fields = 7;
};

/// The number of emoji in the table.
pub const table_len = data.table.len;

/// The group of emoji `i`, without building the whole entry.
pub fn groupOf(i: usize) Group {
    return data.table[i].group;
}

/// Emoji `i` of the table, in Unicode order (grouped like `Group.all`).
/// Its texts point into the static strings and are never freed.
pub fn get(i: usize) Emoji {
    const r = data.table[i];
    var fields: [r.lens.len][]const u8 = undefined;
    const used: usize = if (r.lens[Record.text_fields] == 0) Record.text_fields else r.lens.len;
    var at: usize = r.start;
    for (fields[0..used], r.lens[0..used]) |*f, len| {
        f.* = data.strings[at..][0..len];
        at += len + 1;
    }
    return .{
        .glyph = fields[0],
        .group = r.group,
        .name = fields[1],
        .folded = fields[2],
        .keywords = fields[3],
        .english = fields[4],
        .codes = fields[5],
        .english_name = fields[6],
        .tones = if (used == Record.text_fields) null else fields[Record.text_fields..].*,
    };
}

/// The table entry for `glyph` and the tone it carries. Recently used emoji
/// are stored as the glyph that was inserted, so a skin-toned variant maps
/// back to its base emoji here.
pub fn find(glyph: []const u8) ?struct { index: usize, tone: Tone } {
    for (0..table_len) |i| {
        const e = get(i);
        if (std.mem.eql(u8, e.glyph, glyph)) return .{ .index = i, .tone = .default };
        if (e.tones) |tones| for (tones, 0..) |variant, t| {
            if (std.mem.eql(u8, variant, glyph)) return .{ .index = i, .tone = Tone.fromIndex(t + 1).? };
        };
    }
    return null;
}

// Scores of one query token against one emoji; the best field wins.
const name_exact: u32 = 1000;
/// A typed shortcode is deliberate: `:joy:` means 😂, not the joystick.
const code_exact: u32 = 900;
/// The name starts with the token as a whole word: `herz` in `Herz mit Pfeil`.
const name_first_word: u32 = 850;
/// Another word of the name is the token: `herz` in `rotes Herz`.
const name_word_exact: u32 = 800;
/// Whole words beat word starts: `lachen` is a keyword of 😂 and only the
/// start of `lachendes` in 🥲's name.
const keyword_exact: u32 = 700;
const name_prefix: u32 = 650;
const name_word: u32 = 550;
const keyword_prefix: u32 = 500;
const code_prefix: u32 = 450;
const keyword_word: u32 = 400;
const english_exact: u32 = 350;
const english_prefix: u32 = 300;
const english_word: u32 = 250;
const name_infix: u32 = 100;
/// Shorter tokens find too much inside words.
const infix_min_chars = 3;

const word_separators = " -_:,";

/// Searches the table; indices for `get`, best first. The caller frees.
///
/// Every whitespace-separated token has to match a German name or keyword,
/// a shortcode, or an English name or keyword; names and keywords in
/// `language` rank above those of the other one. Colons around the query
/// (`:joy:`) are ignored. Ties go to the more recently used emoji (`recent`,
/// glyphs most recent first), then to Unicode order. An empty query returns
/// nothing: the grid shows the groups instead.
pub fn search(gpa: std.mem.Allocator, query: []const u8, recent: []const []const u8, language: Language) ![]usize {
    // The folded words of a query live on the stack; only a very long
    // query reaches the heap.
    var stack: [512]u8 = undefined;
    var stack_first: std.heap.BufferFirstAllocator = .init(&stack, gpa);
    const scratch = stack_first.allocator();
    var tokens: std.ArrayList([]u8) = .empty;
    defer {
        for (tokens.items) |t| scratch.free(t);
        tokens.deinit(scratch);
    }
    var words = text.words(query);
    while (words.next()) |word| {
        const folded = try text.foldAlloc(scratch, std.mem.trim(u8, word, ":"));
        if (folded.len == 0) {
            scratch.free(folded);
            continue;
        }
        try tokens.append(scratch, folded);
    }
    if (tokens.items.len == 0) return gpa.alloc(usize, 0);

    // One pass over the table's text per token gives every emoji's score
    // for it; an emoji stays while every token so far has matched it.
    var totals: [table_len]u32 = undefined;
    var best: [table_len]u16 = undefined;
    for (tokens.items, 0..) |t, n| {
        @memset(&best, 0);
        scoreAll(t, language, &best);
        if (n == 0) {
            for (&totals, best) |*total, b| total.* = b;
        } else for (&totals, best) |*total, b| {
            total.* = if (b == 0 or total.* == 0) 0 else total.* + b;
        }
    }

    var ranks: [table_len]u16 = undefined;
    if (recent.len > 0) recencyRanks(recent, &ranks);
    var hits: [table_len]Hit = undefined;
    var count: usize = 0;
    for (totals, 0..) |total, i| {
        if (total == 0) continue;
        hits[count] = .{ .index = @intCast(i), .score = total, .recency = if (recent.len > 0) ranks[i] else no_rank };
        count += 1;
    }
    // The index breaks every tie, so the order is total and the unstable
    // sort gives the same result as a stable one, with less code.
    std.mem.sortUnstable(Hit, hits[0..count], {}, Hit.lessThan);
    const out = try gpa.alloc(usize, count);
    for (hits[0..count], out) |h, *o| o.* = h.index;
    return out;
}

const Hit = struct {
    index: u16,
    /// Its place among the recently used emoji; `no_rank` for none.
    recency: u16,
    score: u32,

    fn lessThan(_: void, a: Hit, b: Hit) bool {
        if (a.score != b.score) return a.score > b.score;
        if (a.recency != b.recency) return a.recency < b.recency;
        return a.index < b.index;
    }
};

const no_rank = std.math.maxInt(u16);

comptime {
    // A hit names its emoji in sixteen bits.
    std.debug.assert(table_len <= std.math.maxInt(u16));
}

/// For every emoji, the place of its glyph (in any skin tone) among
/// `recent`, most recent first; `no_rank` for the others. The picker keeps
/// `recent_limit` of them; places from `no_rank` on do not count.
fn recencyRanks(recent: []const []const u8, ranks: *[table_len]u16) void {
    @memset(ranks, no_rank);
    for (recent[0..@min(recent.len, no_rank)], 0..) |glyph, place| {
        const index = indexOfStatic(glyph) orelse (find(glyph) orelse continue).index;
        ranks[index] = @min(ranks[index], @as(u16, @intCast(place)));
    }
}

/// The emoji a glyph of the table itself belongs to (the preferences keep
/// such glyphs), found by where it lies in the strings instead of by
/// comparing it with every emoji; null for a glyph from elsewhere.
fn indexOfStatic(glyph: []const u8) ?usize {
    const base = @intFromPtr(data.strings.ptr);
    const at = std.math.sub(usize, @intFromPtr(glyph.ptr), base) catch return null;
    if (at >= data.strings.len) return null;
    // The last record that starts at or before `at`.
    var low: usize = 0;
    var high: usize = table_len;
    while (high - low > 1) {
        const mid = low + (high - low) / 2;
        if (data.table[mid].start <= at) low = mid else high = mid;
    }
    const e = get(low);
    if (std.mem.eql(u8, e.glyph, glyph)) return low;
    if (e.tones) |tones| for (tones) |variant| if (std.mem.eql(u8, variant, glyph)) return low;
    return null;
}

/// Where the searched fields of one emoji lie in the strings.
const Fields = struct {
    folded: usize,
    keywords: usize,
    english: usize,
    codes: usize,
    /// The end of the shortcodes: nothing is searched from here on.
    end: usize,

    fn of(r: Record) Fields {
        const folded = r.start + r.lens[0] + 1 + r.lens[1] + 1;
        const keywords = folded + r.lens[2] + 1;
        const english = keywords + r.lens[3] + 1;
        const codes = english + r.lens[4] + 1;
        return .{
            .folded = folded,
            .keywords = keywords,
            .english = english,
            .codes = codes,
            .end = codes + r.lens[5],
        };
    }
};

/// What a token is, found once per search.
const Token = struct {
    bytes: []const u8,
    /// A word separator in it: it can match no single word.
    has_separator: bool,
    /// A `|` in it: it can match no entry of a list.
    has_bar: bool,
    /// Long enough to count inside a word of the name.
    infix: bool,

    fn init(bytes: []const u8) Token {
        return .{
            .bytes = bytes,
            .has_separator = std.mem.findAny(u8, bytes, word_separators) != null,
            .has_bar = std.mem.findScalar(u8, bytes, '|') != null,
            .infix = text.countCodepoints(bytes) >= infix_min_chars,
        };
    }
};

/// The best score of `token` for every emoji it matches, in one pass over
/// the strings: each place the token occurs in a searched field is scored
/// by what stands before and after it. `best` starts at zero.
fn scoreAll(token_bytes: []const u8, language: Language, best: *[table_len]u16) void {
    const s = data.strings;
    const token: Token = .init(token_bytes);
    var i: usize = 0;
    var f: Fields = .of(data.table[0]);
    var from: usize = f.folded;
    while (findFrom(s, from, token.bytes)) |at| {
        while (at >= f.end and i + 1 < table_len) {
            // Past this emoji's searched text: on to the one `at` lies in.
            i += 1;
            f = .of(data.table[i]);
        }
        if (at >= f.end) break;
        if (at < f.folded) {
            // In the glyph or the written name, which are not searched.
            from = f.folded;
            continue;
        }
        const points = occurrence(s, f, at, token, language);
        if (points > best[i]) best[i] = points;
        from = at + 1;
    }
}

/// The score of the token's occurrence at `at`, which lies in one of the
/// searched fields `f`; zero when it counts for nothing there.
fn occurrence(s: []const u8, f: Fields, at: usize, token: Token, language: Language) u16 {
    if (at >= f.codes) return listPoints(s, f.codes, f.end, at, token, .{ code_exact, code_prefix, code_prefix });
    if (at >= f.english) {
        const end = f.codes - 1;
        switch (language) {
            .de => return listPoints(s, f.english, end, at, token, .{ english_exact, english_prefix, english_word }),
            .en => {
                // The first entry is the name, the others are keywords;
                // neither holds a `|`.
                if (token.has_bar) return 0;
                var name_start = f.english;
                while (name_start < end and s[name_start] == '|') name_start += 1;
                const name_end = std.mem.findScalarPos(u8, s[0..end], name_start, '|') orelse end;
                if (at < name_end) return namePoints(s, name_start, name_end, at, token);
                var rest = name_end;
                while (rest < end and s[rest] == '|') rest += 1;
                return listPoints(s, rest, end, at, token, .{ keyword_exact, keyword_prefix, keyword_word });
            },
        }
    }
    if (at >= f.keywords) return switch (language) {
        .de => listPoints(s, f.keywords, f.english - 1, at, token, .{ keyword_exact, keyword_prefix, keyword_word }),
        // A whole German word is meant as such: `herz` is a heart, not
        // the start of Herzegovina. Many who read English type German.
        .en => listPoints(s, f.keywords, f.english - 1, at, token, german_in_english),
    };
    return switch (language) {
        .de => namePoints(s, f.folded, f.keywords - 1, at, token),
        .en => listPoints(s, f.folded, f.keywords - 1, at, token, german_in_english),
    };
}

/// What a German name or keyword scores while the palette speaks English.
const german_in_english = [3]u16{ keyword_exact, english_prefix, english_word };

fn isSeparator(b: u8) bool {
    return std.mem.findScalar(u8, word_separators, b) != null;
}

/// The token at `at` in the name `s[start..end]`: the whole name, its first
/// word, another word, a prefix, a word start, then inside a word.
fn namePoints(s: []const u8, start: usize, end: usize, at: usize, token: Token) u16 {
    const after = at + token.bytes.len;
    if (after > end) return 0;
    const at_start = at == start;
    if (at_start and after == end) return name_exact;
    const word_start = at_start or isSeparator(s[at - 1]);
    const word_end = after == end or isSeparator(s[after]);
    if (!token.has_separator and word_start) {
        if (word_end) return if (at_start) name_first_word else name_word_exact;
        return if (at_start) name_prefix else name_word;
    }
    if (at_start) return name_prefix;
    return if (token.infix) name_infix else 0;
}

/// The token at `at` in the list `s[start..end]`, whose entries `|`
/// separates: a whole entry, the start of one, or the start of a later word
/// of one, with `points` for each.
fn listPoints(s: []const u8, start: usize, end: usize, at: usize, token: Token, comptime points: [3]u16) u16 {
    // An entry that starts with the token counts as that, whatever its later
    // words do; that is the best of the three only while they descend.
    comptime std.debug.assert(points[0] >= points[1] and points[1] >= points[2] and points[2] > 0);
    const after = at + token.bytes.len;
    if (after > end or token.has_bar) return 0;
    if (at == start or s[at - 1] == '|') return if (after == end or s[after] == '|') points[0] else points[1];
    return if (!token.has_separator and isSeparator(s[at - 1])) points[2] else 0;
}

/// Where `needle` next occurs in `s` at or after `from`.
///
/// The table's text is some 300 KB, and a short needle is the usual one:
/// sixteen places at a time are checked for its first and its last byte
/// together, and only where both fit is the rest compared.
fn findFrom(s: []const u8, from: usize, needle: []const u8) ?usize {
    const n = needle.len;
    if (n == 1) return std.mem.findScalarPos(u8, s, from, needle[0]);
    const Block = @Vector(16, u8);
    const first: Block = @splat(needle[0]);
    const last: Block = @splat(needle[n - 1]);
    var i = from;
    while (i + n - 1 + 16 <= s.len) : (i += 16) {
        const a: Block = s[i..][0..16].*;
        const b: Block = s[i + n - 1 ..][0..16].*;
        var fits = @as(u16, @bitCast(a == first)) & @as(u16, @bitCast(b == last));
        while (fits != 0) : (fits &= fits - 1) {
            const at = i + @ctz(fits);
            if (std.mem.eql(u8, s[at + 1 ..][0 .. n - 2], needle[1 .. n - 1])) return at;
        }
    }
    return std.mem.findPos(u8, s, @min(i, s.len), needle);
}

/// What the picker remembers between runs: the skin tone and the recently
/// used emoji. Nothing else, in particular no text from other apps.
pub const Prefs = struct {
    tone: Tone = .default,
    /// Inserted or copied glyphs, most recent first. They point into the
    /// static table, so a `Prefs` owns no memory.
    recent: [recent_limit][]const u8 = undefined,
    recent_len: usize = 0,

    pub fn recentSlice(p: *const Prefs) []const []const u8 {
        return p.recent[0..p.recent_len];
    }

    /// Reads the text form written by `write`. Unknown lines and glyphs
    /// that are not in the table are skipped, so an older or damaged file
    /// never fails the picker.
    pub fn parse(s: []const u8) Prefs {
        var p: Prefs = .{};
        var lines = std.mem.splitScalar(u8, s, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, line, "tone=")) {
                const n = std.fmt.parseInt(usize, line[5..], 10) catch 0;
                p.tone = Tone.fromIndex(n) orelse .default;
            } else if (std.mem.startsWith(u8, line, "recent=")) {
                const glyph = staticGlyph(line[7..]) orelse continue;
                if (p.contains(glyph) or p.recent_len >= recent_limit) continue;
                p.recent[p.recent_len] = glyph;
                p.recent_len += 1;
            }
        }
        return p;
    }

    pub fn write(p: *const Prefs, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("tone={d}\n", .{p.tone.index()});
        for (p.recentSlice()) |glyph| try w.print("recent={s}\n", .{glyph});
    }

    fn contains(p: *const Prefs, glyph: []const u8) bool {
        for (p.recentSlice()) |g| if (std.mem.eql(u8, g, glyph)) return true;
        return false;
    }

    /// Moves `glyph` to the front of the recently used emoji. Glyphs that
    /// are not in the table are ignored.
    pub fn record(p: *Prefs, glyph_in: []const u8) void {
        const glyph = staticGlyph(glyph_in) orelse return;
        var kept: usize = 0;
        for (p.recentSlice()) |g| {
            if (std.mem.eql(u8, g, glyph)) continue;
            p.recent[kept] = g;
            kept += 1;
        }
        const len = @min(kept, recent_limit - 1);
        @memmove(p.recent[1 .. len + 1], p.recent[0..len]);
        p.recent[0] = glyph;
        p.recent_len = len + 1;
    }

    pub fn eql(a: *const Prefs, b: *const Prefs) bool {
        if (a.tone != b.tone or a.recent_len != b.recent_len) return false;
        for (a.recentSlice(), b.recentSlice()) |x, y| if (!std.mem.eql(u8, x, y)) return false;
        return true;
    }
};

/// The table's own copy of `glyph`, so it outlives the text it came from.
fn staticGlyph(glyph: []const u8) ?[]const u8 {
    const f = find(glyph) orelse return null;
    return get(f.index).withTone(f.tone);
}

const testing = std.testing;

/// The search as it was first written: every emoji scored on its own, field
/// by field. Slower, and easy to read against the rules; the tests hold the
/// search to it.
const Reference = struct {
    fn search(gpa: std.mem.Allocator, query: []const u8, recent: []const []const u8, language: Language) ![]usize {
        var tokens: std.ArrayList([]u8) = .empty;
        defer {
            for (tokens.items) |t| gpa.free(t);
            tokens.deinit(gpa);
        }
        var words = text.words(query);
        while (words.next()) |word| {
            const folded = try text.foldAlloc(gpa, std.mem.trim(u8, word, ":"));
            if (folded.len == 0) {
                gpa.free(folded);
                continue;
            }
            try tokens.append(gpa, folded);
        }
        if (tokens.items.len == 0) return gpa.alloc(usize, 0);

        const Scored = struct { index: usize, score: u32, recency: usize };
        var hits: std.ArrayList(Scored) = .empty;
        defer hits.deinit(gpa);
        for (0..table_len) |i| {
            const e = get(i);
            var total: u32 = 0;
            const matched = for (tokens.items) |t| {
                total += score(e, t, language) orelse break false;
            } else true;
            if (matched) try hits.append(gpa, .{ .index = i, .score = total, .recency = recency(e, recent) });
        }
        std.mem.sort(Scored, hits.items, {}, struct {
            fn lt(_: void, a: Scored, b: Scored) bool {
                if (a.score != b.score) return a.score > b.score;
                if (a.recency != b.recency) return a.recency < b.recency;
                return a.index < b.index;
            }
        }.lt);
        const out = try gpa.alloc(usize, hits.items.len);
        for (hits.items, out) |h, *o| o.* = h.index;
        return out;
    }

    fn recency(e: Emoji, recent: []const []const u8) usize {
        for (recent, 0..) |glyph, i| {
            if (std.mem.eql(u8, glyph, e.glyph)) return i;
            if (e.tones) |tones| for (tones) |v| if (std.mem.eql(u8, v, glyph)) return i;
        }
        return std.math.maxInt(usize);
    }

    fn score(e: Emoji, token: []const u8, language: Language) ?u32 {
        var best: ?u32 = null;
        var english = std.mem.tokenizeScalar(u8, e.english, '|');
        const english_name = english.next() orelse "";
        switch (language) {
            .de => {
                nameScore(&best, e.folded, token);
                listScore(&best, e.keywords, token, .{ keyword_exact, keyword_prefix, keyword_word });
                listScore(&best, e.english, token, .{ english_exact, english_prefix, english_word });
            },
            .en => {
                nameScore(&best, english_name, token);
                listScore(&best, english.rest(), token, .{ keyword_exact, keyword_prefix, keyword_word });
                listScore(&best, e.folded, token, .{ keyword_exact, english_prefix, english_word });
                listScore(&best, e.keywords, token, .{ keyword_exact, english_prefix, english_word });
            },
        }
        var codes = e.shortcodes();
        while (codes.next()) |code| {
            if (std.mem.eql(u8, code, token)) {
                offer(&best, code_exact);
            } else if (std.mem.startsWith(u8, code, token) or wordStartsWith(code, token)) {
                offer(&best, code_prefix);
            }
        }
        return best;
    }

    fn offer(best: *?u32, s: u32) void {
        best.* = if (best.*) |x| @max(x, s) else s;
    }

    fn nameScore(best: *?u32, folded: []const u8, token: []const u8) void {
        var name_words = std.mem.splitAny(u8, folded, word_separators);
        const first = name_words.first();
        if (std.mem.eql(u8, folded, token)) {
            offer(best, name_exact);
        } else if (std.mem.eql(u8, first, token)) {
            offer(best, name_first_word);
        } else if (anyWord(folded, token, .exact)) {
            offer(best, name_word_exact);
        } else if (std.mem.startsWith(u8, folded, token)) {
            offer(best, name_prefix);
        } else if (anyWord(folded, token, .prefix)) {
            offer(best, name_word);
        } else if (text.countCodepoints(token) >= infix_min_chars and std.mem.find(u8, folded, token) != null) {
            offer(best, name_infix);
        }
    }

    fn listScore(best: *?u32, list: []const u8, token: []const u8, scores: [3]u32) void {
        var entries = std.mem.tokenizeScalar(u8, list, '|');
        while (entries.next()) |entry| {
            if (std.mem.eql(u8, entry, token)) {
                offer(best, scores[0]);
            } else if (std.mem.startsWith(u8, entry, token)) {
                offer(best, scores[1]);
            } else if (wordStartsWith(entry, token)) {
                offer(best, scores[2]);
            }
        }
    }

    fn anyWord(s: []const u8, token: []const u8, how: enum { exact, prefix }) bool {
        var it = std.mem.splitAny(u8, s, word_separators);
        while (it.next()) |w| switch (how) {
            .exact => if (std.mem.eql(u8, w, token)) return true,
            .prefix => if (std.mem.startsWith(u8, w, token)) return true,
        };
        return false;
    }

    fn wordStartsWith(s: []const u8, token: []const u8) bool {
        var it = std.mem.splitAny(u8, s, word_separators);
        _ = it.first();
        while (it.next()) |w| if (std.mem.startsWith(u8, w, token)) return true;
        return false;
    }
};

/// The reference is slow without optimization: a Debug run compares a
/// sample, an optimized one everything.
const thorough = builtin.mode != .debug;

/// The search and the reference give the same emoji in the same order.
fn expectSame(query: []const u8, recent: []const []const u8, language: Language) !void {
    const want = try Reference.search(testing.allocator, query, recent, language);
    defer testing.allocator.free(want);
    const got = try search(testing.allocator, query, recent, language);
    defer testing.allocator.free(got);
    errdefer std.debug.print(
        "query \"{s}\" ({s}): {d} hits, reference {d}\n",
        .{ query, language.code(), got.len, want.len },
    );
    try testing.expectEqualSlices(usize, want, got);
}

test "the search gives what scoring every emoji on its own gives" {
    const recent = [_][]const u8{ "👎🏽", get(40).glyph, "🎉", "kein emoji", get(900).glyph, "❤️" };
    const queries = [_][]const u8{
        "h",                 "he",         "her",      "herz",      "herze",     "lachen",
        "daumen hoch",       "daumen",     ":joy:",    ":thumbsup", "thumbs",    "party",
        "flag",              "rotes herz",
        "Freudentränen",
        "freudentranen",     "z",          "a",        "e",         "s",         "face with",
        "face",              "with",       "katze",    "cat",       "fla",       "de",
        "deutschland",       "fire",       "feuer",    "ra",        "xylofon",   "t-shirt",
        "t-",                "-shirt",     "e-mail",   "smile_cat", "_cat",      "+1",
        "-1",                "100",        "1",        "a b",       "a a",       "aa",
        "ss",
        "straße",
        "strasse",
        "ÄRGER",
        "o:",                ":o",         "::",       "a|b",       "|",         "gesicht|froh",
        "grinning face",     "grinning",   "grin",     "rin",       "inni",      "flag: germany",
        "flag:",             "germany",    "keycap",   "keycap:",   "#",         "*",
        "u.s.",              "st.",
        "é",
        "日本",
        "ok",                "o",          "k",        "new",       "neu",       "uhr",
        "zwölf",
        "12",                "halb",       "man",      "mann",      "frau",      "woman",
        "person",            "hand",
        "hände",
        "haende",            "hande",      "x",        "q",         "y",         "j",
        "zz",                "zzz",        "en",       "er",        "ch",        "sch",
        "ei",                "st",         "the",      "of",        "and",       "mit",
        "und",               "herz herz",  "herz rot", "rot herz",  "red heart", "heart red",
        "smiling face with",
    };
    for ([_]Language{ .de, .en }, 0..) |language, l| {
        for (queries, 0..) |q, n| {
            if (!thorough and (n + l) % 8 != 0) continue;
            try expectSame(q, &.{}, language);
            try expectSame(q, &recent, language);
        }
    }
}

test "every word of the table, cut at every length, finds the same" {
    // Each field of every seventh emoji gives its words; each word is
    // searched whole and as a start, a middle and an end of itself.
    const step: usize = if (thorough) 7 else 7 * 31;
    var checked: usize = 0;
    var i: usize = 0;
    while (i < table_len) : (i += step) {
        const e = get(i);
        for ([_][]const u8{ e.folded, e.keywords, e.english, e.codes }, 0..) |field, n| {
            var words = std.mem.tokenizeAny(u8, field, "| ");
            var nth: usize = 0;
            while (words.next()) |word| : (nth += 1) {
                // Not every word of every emoji: the test would take minutes.
                if ((i / 7 + n + nth) % 11 != 0) continue;
                const language: Language = if ((i / 7 + nth) % 2 == 0) .de else .en;
                try expectSame(word, &.{}, language);
                var view = std.unicode.Utf8View.initUnchecked(word).iterator();
                _ = view.nextCodepointSlice();
                const second = view.i;
                if (second < word.len) {
                    try expectSame(word[0..second], &.{}, language);
                    try expectSame(word[second..], &.{}, language);
                }
                if (word.len >= 4 and word[word.len / 2] < 0x80 and word[word.len / 2 - 1] < 0x80) {
                    try expectSame(word[0 .. word.len / 2], &.{}, language);
                    try expectSame(word[word.len / 2 ..], &.{}, language);
                }
                checked += 1;
            }
        }
    }
    try testing.expect(checked > if (thorough) 300 else 8);
}

test "no two emoji share a glyph, so a recently used one ranks one emoji" {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(testing.allocator);
    for (0..table_len) |i| {
        const e = get(i);
        try testing.expect(!(try seen.getOrPut(testing.allocator, e.glyph)).found_existing);
        if (e.tones) |tones| for (tones) |variant| {
            try testing.expect(!(try seen.getOrPut(testing.allocator, variant)).found_existing);
        };
        // The table's own glyphs are found by where they lie.
        try testing.expectEqual(@as(?usize, i), indexOfStatic(e.glyph));
        if (e.tones) |tones| try testing.expectEqual(@as(?usize, i), indexOfStatic(tones[4]));
        try testing.expectEqual(@as(?usize, null), indexOfStatic(e.name));
    }
    try testing.expectEqual(@as(?usize, null), indexOfStatic("👍"));
}

test "a text is found wherever it stands, also across the blocks of sixteen" {
    var buf: [200]u8 = undefined;
    for ([_][]const u8{ "x", "xy", "xyz", "wxyz", "a much longer needle" }) |needle| {
        for (0..buf.len - needle.len + 1) |at| {
            @memset(&buf, 'a');
            @memcpy(buf[at..][0..needle.len], needle);
            try testing.expectEqual(@as(?usize, at), findFrom(&buf, 0, needle));
            try testing.expectEqual(@as(?usize, at), findFrom(&buf, at, needle));
            try testing.expectEqual(@as(?usize, null), findFrom(&buf, at + 1, needle));
        }
    }
    try testing.expectEqual(@as(?usize, 1), findFrom("aaa", 1, "aa"));
    try testing.expectEqual(@as(?usize, null), findFrom("aaa", 2, "aa"));
    try testing.expectEqual(@as(?usize, null), findFrom("ab", 0, "abc"));
}

fn glyphs(query: []const u8) ![]const []const u8 {
    const hits = try search(testing.allocator, query, &.{}, .de);
    defer testing.allocator.free(hits);
    const out = try testing.allocator.alloc([]const u8, hits.len);
    for (hits, out) |h, *o| o.* = get(h).glyph;
    return out;
}

fn position(list: []const []const u8, glyph: []const u8) ?usize {
    for (list, 0..) |g, i| if (std.mem.eql(u8, g, glyph)) return i;
    return null;
}

test "the table is complete and grouped in order" {
    try testing.expect(table_len > 1800);
    var last: usize = 0;
    for (0..table_len) |i| {
        const e = get(i);
        const p = @backingInt(e.group);
        try testing.expect(p >= last);
        last = p;
        try testing.expect(e.name.len > 0);
    }
    for (Group.all) |g| {
        const found = for (0..table_len) |i| {
            if (get(i).group == g) break true;
        } else false;
        try testing.expect(found);
    }
}

test "German names and keywords find emoji" {
    const a = try glyphs("daumen hoch");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("👍", a[0]);
    const b = try glyphs("lachen");
    defer testing.allocator.free(b);
    try testing.expect(position(b, "😂") != null);
    const c = try glyphs("rotes herz");
    defer testing.allocator.free(c);
    try testing.expectEqualStrings("❤️", c[0]);
    const d = try glyphs("konfetti");
    defer testing.allocator.free(d);
    try testing.expect(position(d, "🎉") != null);
}

test "umlauts are optional" {
    const a = try glyphs("freudentranen");
    defer testing.allocator.free(a);
    const b = try glyphs("Freudentränen");
    defer testing.allocator.free(b);
    try testing.expect(position(a, "😂") != null);
    try testing.expectEqual(a.len, b.len);
    for (a, b) |x, y| try testing.expectEqualStrings(x, y);
}

test "shortcodes and English names work too" {
    const a = try glyphs(":joy:");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("😂", a[0]);
    const b = try glyphs(":thumbsup");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("👍", b[0]);
    const c = try glyphs("thumbs");
    defer testing.allocator.free(c);
    try testing.expectEqualStrings("👍", c[0]);
    try testing.expectEqualStrings("👎", c[1]);
    const d = try glyphs("party");
    defer testing.allocator.free(d);
    try testing.expect(position(d, "🎉") != null);
}

test "English names rank first in English and German ones still find" {
    const hits = try search(testing.allocator, "heart", &.{}, .en);
    defer testing.allocator.free(hits);
    try testing.expectEqualStrings("❤️", get(hits[0]).glyph);
    const german = try search(testing.allocator, "herz", &.{}, .en);
    defer testing.allocator.free(german);
    const first = get(german[0]);
    const in_german = std.mem.find(u8, first.folded, "herz") != null or
        std.mem.find(u8, first.keywords, "herz") != null;
    try testing.expect(in_german);
    const joy = get((find("😂") orelse return error.NoEmoji).index);
    try testing.expectEqualStrings("face with tears of joy", joy.nameIn(.en));
    try testing.expectEqualStrings("Gesicht mit Freudentränen", joy.nameIn(.de));
    const flag = get((find("🇩🇪") orelse return error.NoEmoji).index);
    try testing.expectEqualStrings("flag: Germany", flag.nameIn(.en));
}

test "names beat keywords and whole words beat word starts" {
    const hearts = try glyphs("herz");
    defer testing.allocator.free(hearts);
    try testing.expect(position(hearts, "❤️").? < position(hearts, "😍").?);
    try testing.expectEqualStrings("♥️", hearts[0]);
    try testing.expect(position(hearts[0..12], "❤️") != null);
    const laughing = try glyphs("lachen");
    defer testing.allocator.free(laughing);
    try testing.expect(position(laughing, "😂").? < position(laughing, "🥲").?);
}

test "every token has to match; short tokens stay out of words" {
    const a = try glyphs("daumen runter");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("👎", a[0]);
    for ([_][]const u8{ "daumen xylofon", "xylofon", "   " }) |q| {
        const none = try glyphs(q);
        defer testing.allocator.free(none);
        try testing.expectEqual(@as(usize, 0), none.len);
    }
    const ra = try glyphs("ra");
    defer testing.allocator.free(ra);
    try testing.expect(position(ra, "😂") == null);
}

test "recently used emoji win ties" {
    const plain = try glyphs("daumen");
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("👍", plain[0]);
    try testing.expectEqualStrings("👎", plain[1]);
    const recent = try search(testing.allocator, "daumen", &.{"👎🏽"}, .de);
    defer testing.allocator.free(recent);
    try testing.expectEqualStrings("👎", get(recent[0]).glyph);
}

test "skin tones map both ways" {
    const f = find("👍🏽").?;
    try testing.expectEqualStrings("👍", get(f.index).glyph);
    try testing.expectEqual(Tone.medium, f.tone);
    try testing.expectEqualStrings("👍🏽", get(f.index).withTone(.medium));
    try testing.expectEqualStrings("👍", get(f.index).withTone(.default));
    const heart = find("❤️").?;
    try testing.expect(!get(heart.index).hasTones());
    try testing.expectEqualStrings("❤️", get(heart.index).withTone(.dark));
}

test "prefs round-trip and skip garbage" {
    var p: Prefs = .{ .tone = .medium_dark };
    p.record("👍");
    p.record("😂");
    p.record("👍");
    try testing.expectEqual(@as(usize, 2), p.recent_len);
    try testing.expectEqualStrings("👍", p.recent[0]);
    try testing.expectEqualStrings("😂", p.recent[1]);
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try p.write(&w);
    const back = Prefs.parse(w.buffered());
    try testing.expect(back.eql(&p));

    const damaged = Prefs.parse("tone=9\nrecent=kein emoji\nrecent=🎉\nunbekannt\n");
    try testing.expectEqual(Tone.default, damaged.tone);
    try testing.expectEqual(@as(usize, 1), damaged.recent_len);
    try testing.expectEqualStrings("🎉", damaged.recent[0]);
}

test "the recent list is bounded" {
    var p: Prefs = .{};
    for (0..recent_limit + 5) |i| p.record(get(i).glyph);
    try testing.expectEqual(@as(usize, recent_limit), p.recent_len);
    try testing.expectEqualStrings(get(recent_limit + 4).glyph, p.recent[0]);
}

test "every record lines up with its line of the strings" {
    var line_start: usize = 0;
    for (data.table, 0..) |r, i| {
        try testing.expectEqual(line_start, r.start);
        const e = get(i);
        try testing.expect(e.glyph.len > 0 and e.name.len > 0 and e.folded.len > 0);
        const last = if (e.tones) |t| t[4] else e.english_name;
        const end = @intFromPtr(last.ptr) - @intFromPtr(data.strings.ptr) + last.len;
        try testing.expectEqual(@as(u8, '\n'), data.strings[end]);
        const line = data.strings[r.start..end];
        try testing.expect(std.mem.findScalar(u8, line, '\n') == null);
        const tabs = std.mem.countScalar(u8, line, '\t');
        try testing.expectEqual(@as(usize, if (e.tones == null) 6 else 11), tabs);
        if (e.tones) |t| for (t) |tone| try testing.expect(tone.len > 0);
        line_start = end + 1;
    }
    try testing.expectEqual(data.strings.len, line_start);
}
