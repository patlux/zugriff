//! What the AppKit views draw with: the theme's colours as `NSColor`, the
//! fonts, the text attributes made of them, and the app icons as pictures.
//!
//! Everything is made once and kept (`retain`) until `deinit`, so a frame
//! makes no colour, no font and no dictionary. Main thread only.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const objc = @import("../../mac/objc.zig");
const theme = @import("../theme.zig");
const emoji_view = @import("../emoji_view.zig");
const Object = objc.Object;

/// A colour of the palette.
pub const Paint = enum {
    background,
    surface,
    border,
    text,
    muted,
    placeholder,
    accent,
    selection,
    warning,
    selection_overlay,
    accent_border,
    /// Around the selected emoji and the permission question.
    emoji_border,
    tint_0,
    tint_1,
    tint_2,
    tint_3,
    tint_4,
    tint_5,
    tint_6,
    tint_7,

    pub fn color(p: Paint) theme.Color {
        return switch (p) {
            .background => theme.background,
            .surface => theme.surface,
            .border => theme.border,
            .text => theme.text,
            .muted => theme.muted,
            .placeholder => theme.placeholder,
            .accent => theme.accent,
            .selection => theme.selection,
            .warning => theme.warning,
            .selection_overlay => theme.selection_overlay,
            .accent_border => theme.accent_border,
            .emoji_border => emoji_view.accent_border,
            else => theme.monogram_tints[@backingInt(p) - @backingInt(Paint.tint_0)],
        };
    }

    /// The paint of a colour a model names. A colour that is none of the
    /// theme's shows as text.
    pub fn of(c: theme.Color) Paint {
        return for (std.enums.values(Paint)) |p| {
            if (std.meta.eql(p.color(), c)) break p;
        } else .text;
    }
};

/// A font of the palette: the system's by weight and size, and the colour
/// emoji by the side of the square they fill.
pub const Font = enum {
    regular_11,
    medium_11,
    regular_12,
    regular_13,
    medium_13,
    semibold_13,
    regular_14,
    bold_14,
    regular_14_5,
    semibold_14_5,
    regular_15,
    medium_15,
    semibold_15,
    regular_18,
    medium_19,
    medium_22,
    semibold_22,
    semibold_24,
    semibold_30,
    emoji_16,
    emoji_18,
    emoji_32,

    // `NSFontWeight`.
    const regular = 0;
    const medium = 0.23;
    const semibold = 0.3;
    const bold = 0.4;

    const Spec = union(enum) {
        system: struct { size: f64, weight: f64 },
        /// The size of Apple's emoji font. An emoji takes up four fifths of
        /// its square, so wide ones keep to it.
        emoji: f64,
    };

    fn spec(f: Font) Spec {
        return switch (f) {
            .regular_11 => .{ .system = .{ .size = 11, .weight = regular } },
            .medium_11 => .{ .system = .{ .size = 11, .weight = medium } },
            .regular_12 => .{ .system = .{ .size = 12, .weight = regular } },
            .regular_13 => .{ .system = .{ .size = 13, .weight = regular } },
            .medium_13 => .{ .system = .{ .size = 13, .weight = medium } },
            .semibold_13 => .{ .system = .{ .size = 13, .weight = semibold } },
            .regular_14 => .{ .system = .{ .size = 14, .weight = regular } },
            .bold_14 => .{ .system = .{ .size = 14, .weight = bold } },
            .regular_14_5 => .{ .system = .{ .size = 14.5, .weight = regular } },
            .semibold_14_5 => .{ .system = .{ .size = 14.5, .weight = semibold } },
            .regular_15 => .{ .system = .{ .size = 15, .weight = regular } },
            .medium_15 => .{ .system = .{ .size = 15, .weight = medium } },
            .semibold_15 => .{ .system = .{ .size = 15, .weight = semibold } },
            .regular_18 => .{ .system = .{ .size = 18, .weight = regular } },
            .medium_19 => .{ .system = .{ .size = 19, .weight = medium } },
            .medium_22 => .{ .system = .{ .size = 22, .weight = medium } },
            .semibold_22 => .{ .system = .{ .size = 22, .weight = semibold } },
            .semibold_24 => .{ .system = .{ .size = 24, .weight = semibold } },
            .semibold_30 => .{ .system = .{ .size = 30, .weight = semibold } },
            // Up to 16 points the font draws an emoji a quarter larger.
            .emoji_16 => .{ .emoji = 16 * 0.8 / 1.25 },
            .emoji_18 => .{ .emoji = 18 * 0.8 / 1.25 },
            .emoji_32 => .{ .emoji = emoji_view.glyph_size * 0.8 },
        };
    }

    /// A new reference to the font.
    fn make(f: Font) Object {
        const ns_font = objc.class("NSFont");
        const font = switch (f.spec()) {
            .system => |s| objc.msg(Object, ns_font, "systemFontOfSize:weight:", .{ s.size, s.weight }),
            .emoji => |size| objc.msg(
                ?Object,
                ns_font,
                "fontWithName:size:",
                .{ objc.nsString("Apple Color Emoji"), size },
            ) orelse objc.msg(Object, ns_font, "systemFontOfSize:", .{size}),
        };
        objc.retain(font);
        return font;
    }
};

/// How a text lies in its rectangle. All but `wrap` are one line that ends
/// in "…" when it is too long.
pub const Align = enum {
    left,
    right,
    center,
    /// As many lines as it needs, `wrapped_line_height` each.
    wrap,

    /// A new `NSParagraphStyle`.
    fn make(a: Align) Object {
        const style = objc.new("NSMutableParagraphStyle");
        const alignment: objc.NSInteger = switch (a) {
            .left, .wrap => 0,
            .center => align_center,
            .right => align_right,
        };
        objc.msg(void, style, "setAlignment:", .{alignment});
        // `NSLineBreakMode`: by truncating the tail, by wrapping words.
        const line_break: objc.NSUInteger = if (a == .wrap) 0 else 4;
        objc.msg(void, style, "setLineBreakMode:", .{line_break});
        if (a == .wrap) {
            objc.msg(void, style, "setMinimumLineHeight:", .{wrapped_line_height});
            objc.msg(void, style, "setMaximumLineHeight:", .{wrapped_line_height});
        }
        return style;
    }
};

/// `NSTextAlignment`: arm64 has the numbers of iOS, x86_64 has the two the
/// other way round (`NSText.h`).
const align_center: objc.NSInteger = if (builtin.cpu.arch == .aarch64) 1 else 2;
const align_right: objc.NSInteger = if (builtin.cpu.arch == .aarch64) 2 else 1;

pub const wrapped_line_height: objc.CGFloat = 18;

/// A font and what placing its text needs, in points.
pub const Face = struct {
    font: Object,
    ascent: f64,
    descent: f64,
    leading: f64,

    fn init(f: Font) Face {
        const font = f.make();
        return .{
            .font = font,
            .ascent = objc.msg(objc.CGFloat, font, "ascender", .{}),
            .descent = -objc.msg(objc.CGFloat, font, "descender", .{}),
            .leading = objc.msg(objc.CGFloat, font, "leading", .{}),
        };
    }

    pub fn lineHeight(f: Face) f64 {
        return @ceil(f.ascent + f.descent + f.leading);
    }
};

const attribute_font = @extern(*const Object, .{ .name = "NSFontAttributeName" });
const attribute_color = @extern(*const Object, .{ .name = "NSForegroundColorAttributeName" });
const attribute_paragraph = @extern(*const Object, .{ .name = "NSParagraphStyleAttributeName" });

const width_places = 256;
const Width = struct { key: u64 = 0, width: f64 = 0 };

/// Colours, fonts, paragraph styles and the dictionaries made of them.
pub const StyleCache = struct {
    colors: std.EnumArray(Paint, Object),
    faces: std.EnumArray(Font, Face),
    paragraphs: std.EnumArray(Align, Object),
    /// Made with the first text that looks so.
    attributes: std.EnumArray(Font, std.EnumArray(Paint, std.EnumArray(Align, ?Object))),
    /// Texts measured before. Each has one place, which another may take.
    widths: [width_places]Width = @splat(.{}),
    /// Where the texts drawn are noted down, for tests; see `offscreen.zig`.
    log: ?*TextLog = null,

    pub fn init() StyleCache {
        const pool = objc.Pool.push();
        defer pool.pop();
        var s: StyleCache = .{
            .colors = undefined,
            .faces = undefined,
            .paragraphs = undefined,
            .attributes = .initFill(.initFill(.initFill(null))),
        };
        for (std.enums.values(Paint)) |p| {
            const c = p.color();
            const made = objc.msg(Object, objc.class("NSColor"), "colorWithSRGBRed:green:blue:alpha:", .{
                @as(objc.CGFloat, c.r), @as(objc.CGFloat, c.g), @as(objc.CGFloat, c.b), @as(objc.CGFloat, c.a),
            });
            objc.retain(made);
            s.colors.set(p, made);
        }
        for (std.enums.values(Font)) |f| s.faces.set(f, .init(f));
        for (std.enums.values(Align)) |a| s.paragraphs.set(a, a.make());
        return s;
    }

    pub fn deinit(s: *StyleCache) void {
        for (&s.attributes.values) |*by_paint| for (&by_paint.values) |*by_align| for (by_align.values) |made| {
            if (made) |dictionary| objc.release(dictionary);
        };
        for (s.paragraphs.values) |paragraph| objc.release(paragraph);
        for (s.faces.values) |f| objc.release(f.font);
        for (s.colors.values) |c| objc.release(c);
        s.* = undefined;
    }

    pub fn color(s: *const StyleCache, p: Paint) Object {
        return s.colors.get(p);
    }

    pub fn face(s: *const StyleCache, f: Font) Face {
        return s.faces.get(f);
    }

    /// The `NSDictionary` to draw a string with. The cache owns it.
    pub fn attributesOf(s: *StyleCache, f: Font, p: Paint, a: Align) Object {
        const slot = s.attributes.getPtr(f).getPtr(p).getPtr(a);
        if (slot.*) |made| return made;
        const keys = [_]Object{ attribute_font.*, attribute_color.*, attribute_paragraph.* };
        const values = [_]Object{ s.faces.get(f).font, s.colors.get(p), s.paragraphs.get(a) };
        const made = objc.msg(Object, objc.alloc("NSDictionary"), "initWithObjects:forKeys:count:", .{
            @as([*]const Object, &values),
            @as([*]const Object, &keys),
            @as(objc.NSUInteger, keys.len),
        });
        slot.* = made;
        return made;
    }

    /// Draws one line of `str` into AppKit's current context, its baseline
    /// at the top of `r` and cut to its width.
    pub fn drawLine(s: *StyleCache, str: []const u8, r: objc.CGRect, f: Font, p: Paint, a: Align) void {
        // Without options, AppKit takes the origin for the start of the baseline.
        objc.msg(void, objc.nsString(str), "drawWithRect:options:attributes:context:", .{
            r, @as(objc.NSInteger, 0), s.attributesOf(f, p, a), @as(?Object, null),
        });
    }

    /// The width of one line of `str`, rounded up to whole points.
    pub fn textWidth(s: *StyleCache, str: []const u8, f: Font) f64 {
        if (str.len == 0) return 0;
        const key = std.hash.Wyhash.hash(@backingInt(f), str);
        const place = &s.widths[key % width_places];
        if (place.key == key) return place.width;
        const pool = objc.Pool.push();
        defer pool.pop();
        const attributes = s.attributesOf(f, .text, .left);
        const width = @ceil(objc.msg(objc.CGSize, objc.nsString(str), "sizeWithAttributes:", .{attributes}).width);
        place.* = .{ .key = key, .width = width };
        return width;
    }
};

/// The texts a frame drew and where, in the coordinates of the view that
/// drew them.
pub const TextLog = struct {
    pub const Entry = struct { str: []const u8, view: Object, rect: objc.CGRect };

    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(Entry) = .empty,

    pub fn init(gpa: Allocator) TextLog {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(l: *TextLog) void {
        l.arena.deinit();
        l.* = undefined;
    }

    pub fn clear(l: *TextLog) void {
        l.entries = .empty;
        _ = l.arena.reset(.retain_capacity);
    }

    /// Without memory the text is missing, and the test that looks for it fails.
    pub fn add(l: *TextLog, str: []const u8, view: Object, rect: objc.CGRect) void {
        const a = l.arena.allocator();
        const copy = a.dupe(u8, str) catch return;
        l.entries.append(a, .{ .str = copy, .view = view, .rect = rect }) catch return;
    }
};

/// The app icons as `NSImage`, by the path of their file. The most recently
/// shown ones stay (`trim`).
pub const IconCache = struct {
    /// While the palette is open: at most `open_max`, trimmed to `open_kept`.
    pub const open_max = 64;
    pub const open_kept = 48;
    /// While it is closed: the rows the next show starts with.
    pub const closed_kept = 16;

    pub const Picture = union(enum) {
        image: Object,
        /// The bytes were no picture: the row shows its monogram.
        unreadable,
    };

    const Entry = struct { picture: Picture, used: u64 };

    const NewestFirst = struct {
        entries: []const Entry,

        pub fn lessThan(order: NewestFirst, a: usize, b: usize) bool {
            return order.entries[a].used > order.entries[b].used;
        }
    };

    gpa: Allocator,
    map: std.array_hash_map.String(Entry) = .empty,
    /// Counts the questions: the newest entry has the highest `used`.
    clock: u64 = 0,

    pub fn init(gpa: Allocator) IconCache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *IconCache) void {
        c.trim(0);
        c.map.deinit(c.gpa);
        c.* = undefined;
    }

    pub fn count(c: *const IconCache) usize {
        return c.map.count();
    }

    /// The picture kept for `path`; null until `add` made one.
    pub fn find(c: *IconCache, path: []const u8) ?Picture {
        const e = c.map.getPtr(path) orelse return null;
        c.clock += 1;
        e.used = c.clock;
        return e.picture;
    }

    /// Makes the picture for `path` from its file's bytes, which are copied.
    /// It stays valid until the next `trim` that drops it.
    pub fn add(c: *IconCache, path: []const u8, png: []const u8) Allocator.Error!Picture {
        if (c.find(path)) |known| return known;
        const key = try c.gpa.dupe(u8, path);
        errdefer c.gpa.free(key);
        try c.map.ensureUnusedCapacity(c.gpa, 1);
        const picture: Picture = if (decode(png)) |image| .{ .image = image } else .unreadable;
        c.clock += 1;
        c.map.putAssumeCapacityNoClobber(key, .{ .picture = picture, .used = c.clock });
        if (c.map.count() > open_max) c.trim(open_kept);
        return picture;
    }

    /// Keeps the `keep` most recently shown pictures and releases the rest.
    pub fn trim(c: *IconCache, keep: usize) void {
        if (c.map.count() <= keep) return;
        c.map.sort(NewestFirst{ .entries = c.map.values() });
        while (c.map.count() > keep) {
            const last = c.map.pop().?;
            switch (last.value.picture) {
                .image => |image| objc.release(image),
                .unreadable => {},
            }
            c.gpa.free(last.key);
        }
    }

    /// A new `NSImage`; null when the bytes are none.
    fn decode(png: []const u8) ?Object {
        const pool = objc.Pool.push();
        defer pool.pop();
        const data = objc.msg(Object, objc.class("NSData"), "dataWithBytes:length:", .{
            @as(?*const anyopaque, png.ptr), @as(objc.NSUInteger, png.len),
        });
        return objc.msg(?Object, objc.alloc("NSImage"), "initWithData:", .{data});
    }
};

const testing = std.testing;

/// A picture of one white pixel, as a PNG file's bytes.
pub const tiny_png = blk: {
    const hex = "89504e470d0a1a0a0000000d4948445200000001000000010806000000" ++
        "1f15c4890000000b4944415478da63f80f040009fb03fd68fa1ccc0000000049454e44ae426082";
    var bytes: [hex.len / 2]u8 = undefined;
    @setEvalBranchQuota(10_000);
    _ = std.fmt.hexToBytes(&bytes, hex) catch unreachable;
    break :blk bytes;
};

fn retainCount(obj: Object) objc.NSUInteger {
    return objc.msg(objc.NSUInteger, obj, "retainCount", .{});
}

test "a colour finds its paint again" {
    for (std.enums.values(Paint)) |p| try testing.expectEqual(p, Paint.of(p.color()));
    try testing.expectEqual(Paint.text, Paint.of(.hex(0x123456)));
}

test "attributes are made once and released with the cache" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var s: StyleCache = .init();
    const first = s.attributesOf(.regular_11, .muted, .left);
    try testing.expectEqual(first, s.attributesOf(.regular_11, .muted, .left));
    try testing.expect(first != s.attributesOf(.regular_11, .text, .left));
    try testing.expect(first != s.attributesOf(.regular_11, .muted, .right));
    const font = objc.msg(Object, first, "objectForKey:", .{attribute_font.*});
    try testing.expectEqual(s.face(.regular_11).font, font);
    const paragraph = s.paragraphs.get(.wrap);
    objc.retain(first);
    objc.retain(paragraph);
    s.deinit();
    try testing.expectEqual(@as(objc.NSUInteger, 1), retainCount(first));
    try testing.expectEqual(@as(objc.NSUInteger, 1), retainCount(paragraph));
    objc.release(first);
    objc.release(paragraph);
}

test "AppKit reads each alignment as it is meant" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var s: StyleCache = .init();
    defer s.deinit();
    const none = objc.msg(Object, objc.class("NSDictionary"), "dictionary", .{});
    // RTF names an alignment instead of numbering it.
    for ([_]Align{ .center, .right }, [_][]const u8{ "\\qc", "\\qr" }) |a, name| {
        const text = objc.msg(Object, objc.alloc("NSAttributedString"), "initWithString:attributes:", .{
            objc.nsString("x"), s.attributesOf(.regular_11, .text, a),
        });
        defer objc.release(text);
        const all: objc.NSRange = .{ .length = 1 };
        const rtf = objc.msg(?Object, text, "RTFFromRange:documentAttributes:", .{ all, none }) orelse
            return error.NoRtf;
        const bytes = objc.msg([*]const u8, rtf, "bytes", .{})[0..objc.msg(objc.NSUInteger, rtf, "length", .{})];
        try testing.expect(std.mem.find(u8, bytes, name) != null);
    }
}

test "a text is as wide the second time, and in each font its own" {
    var s: StyleCache = .init();
    defer s.deinit();
    const first = s.textWidth("Öffnen", .regular_11);
    try testing.expect(first > 0 and s.textWidth("Öffnen", .regular_18) > first);
    try testing.expect(s.textWidth("Öffnen!", .regular_11) > first);
    try testing.expectEqual(first, s.textWidth("Öffnen", .regular_11));
}

test "a line is as high as its font says" {
    var s: StyleCache = .init();
    defer s.deinit();
    for (std.enums.values(Font)) |f| {
        const made = s.face(f);
        try testing.expect(made.ascent > 0 and made.descent > 0);
        try testing.expect(made.lineHeight() >= made.ascent + made.descent);
    }
    try testing.expectEqual(@as(f64, 13), s.face(.regular_11).lineHeight());
}

test "icons are decoded once, bytes that are none give no picture" {
    var c: IconCache = .init(testing.allocator);
    defer c.deinit();
    try testing.expect(c.find("/a.png") == null);
    const image = (try c.add("/a.png", &tiny_png)).image;
    try testing.expectEqual(image, c.find("/a.png").?.image);
    try testing.expectEqual(image, (try c.add("/a.png", "other bytes")).image);
    for ([_][]const u8{ "", "no png" }, [_][]const u8{ "/b.png", "/c.png" }) |bytes, path| {
        try testing.expect(try c.add(path, bytes) == .unreadable);
        try testing.expect(c.find(path).? == .unreadable);
    }
    try testing.expectEqual(@as(usize, 3), c.count());
}

test "trimming releases all but the most recently shown icons" {
    var c: IconCache = .init(testing.allocator);
    defer c.deinit();
    const paths = [_][]const u8{ "/0", "/1", "/2", "/3" };
    var images: [paths.len]Object = undefined;
    for (paths, &images) |path, *image| {
        image.* = (try c.add(path, &tiny_png)).image;
        objc.retain(image.*);
    }
    defer for (images) |image| objc.release(image);
    _ = c.find("/0");
    c.trim(2);
    try testing.expectEqual(@as(usize, 2), c.count());
    try testing.expect(c.find("/0") != null and c.find("/3") != null);
    // Only the test still holds the dropped ones.
    for (images, [_]objc.NSUInteger{ 2, 1, 1, 2 }) |image, want| try testing.expectEqual(want, retainCount(image));
    c.trim(0);
    try testing.expectEqual(@as(usize, 0), c.count());
    for (images) |image| try testing.expectEqual(@as(objc.NSUInteger, 1), retainCount(image));
}

test "an open palette keeps a bounded number of icons" {
    var c: IconCache = .init(testing.allocator);
    defer c.deinit();
    var buf: [16]u8 = undefined;
    for (0..IconCache.open_max + 1) |i| _ = try c.add(try std.mem.print(&buf, "/{d}", .{i}), &tiny_png);
    try testing.expectEqual(@as(usize, IconCache.open_kept), c.count());
    // The newest one is among them: the row being drawn shows it.
    try testing.expect(c.find(try std.mem.print(&buf, "/{d}", .{IconCache.open_max})) != null);
}

test "an icon that finds no memory leaves the cache as it was" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var c: IconCache = .init(failing.allocator());
    defer c.deinit();
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, c.add("/a", &tiny_png));
    failing.fail_index = failing.alloc_index + 1;
    try testing.expectError(error.OutOfMemory, c.add("/a", &tiny_png));
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectEqual(@as(usize, 0), c.count());
    try testing.expect(try c.add("/a", &tiny_png) == .image);
}
