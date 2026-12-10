//! The few keys of a bundle's `Info.plist` the app list reads, from an XML
//! or a binary property list.
//!
//! Foundation reads any property list, but it builds every value of it as
//! an object: for about 170 apps that is most of a scan's time. This reader
//! walks the file once and keeps six values. It reads only what it is sure
//! of: an XML list in UTF-8 as `plutil` writes it, or a `bplist00`. For
//! anything else (another encoding, CDATA, an unknown tag or entity) it
//! answers `error.Unsupported`, and the caller asks Foundation, so no app is
//! read differently than before.
const std = @import("std");

pub const Error = error{ Unsupported, OutOfMemory };

/// What the app list needs of an `Info.plist`. The strings point into the
/// file's bytes, or into the arena where they had to be decoded.
pub const Info = struct {
    /// `LSBackgroundOnly`, as Foundation's `boolValue` reads the value.
    background_only: bool = false,
    package_type: ?[]const u8 = null,
    display_name: ?[]const u8 = null,
    name: ?[]const u8 = null,
    identifier: ?[]const u8 = null,
    executable: ?[]const u8 = null,
};

const Field = enum { background_only, package_type, display_name, name, identifier, executable };

const fields: std.StaticStringMap(Field) = .initComptime(.{
    .{ "LSBackgroundOnly", .background_only },
    .{ "CFBundlePackageType", .package_type },
    .{ "CFBundleDisplayName", .display_name },
    .{ "CFBundleName", .name },
    .{ "CFBundleIdentifier", .identifier },
    .{ "CFBundleExecutable", .executable },
});

/// A value of the top dictionary, as far as the six keys care.
const Value = union(enum) {
    string: []const u8,
    /// `true`, `false`, or an integer: whether it is not zero.
    truth: bool,
    /// A dictionary, an array, a date, data or a real number.
    other,
};

fn set(info: *Info, field: Field, v: Value) Error!void {
    // A control character in a value (a NUL ends the string for some
    // readers): how it comes out is Foundation's to say.
    switch (v) {
        .string => |s| for (s) |byte| if (byte < 0x20 and byte != '\t' and byte != '\n') return error.Unsupported,
        .truth, .other => {},
    }
    switch (field) {
        .background_only => info.background_only = switch (v) {
            .truth => |b| b,
            .string => |s| blk: {
                // Which characters count as space beyond ASCII is Foundation's to say.
                for (s) |byte| if (byte >= 0x80) return error.Unsupported;
                break :blk stringTruth(s);
            },
            .other => false,
        },
        inline else => |f| @field(info, @tagName(f)) = switch (v) {
            .string => |s| s,
            // Not a string: Foundation's reader finds no name here either.
            .truth, .other => null,
        },
    }
}

/// `-[NSString boolValue]`: after leading space, `Y`, `y`, `T`, `t` or a
/// number that is not zero.
fn stringTruth(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len and isSpace(s[i])) i += 1;
    if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
    while (i < s.len and s[i] == '0') i += 1;
    if (i >= s.len) return false;
    return switch (s[i]) {
        'Y', 'y', 'T', 't', '1'...'9' => true,
        else => false,
    };
}

fn isSpace(b: u8) bool {
    return b == ' ' or b == '\t' or b == '\n' or b == '\r';
}

/// Reads the six keys from the bytes of an `Info.plist`. Strings that had
/// to be decoded (entities, UTF-16) are allocated in `arena`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8) Error!Info {
    if (std.mem.startsWith(u8, bytes, "bplist")) return parseBinary(arena, bytes);
    return parseXml(arena, bytes);
}

// XML.

const Tag = struct {
    name: []const u8,
    kind: enum { open, close, empty },
};

const Xml = struct {
    s: []const u8,
    i: usize = 0,

    fn skipSpace(x: *Xml) void {
        while (x.i < x.s.len and isSpace(x.s[x.i])) x.i += 1;
    }

    fn startsWith(x: *const Xml, prefix: []const u8) bool {
        return std.mem.startsWith(u8, x.s[x.i..], prefix);
    }

    /// Past the next `needle`.
    fn skipPast(x: *Xml, needle: []const u8) Error!void {
        const at = std.mem.findPos(u8, x.s, x.i, needle) orelse return error.Unsupported;
        x.i = at + needle.len;
    }

    /// Space and comments between elements.
    fn skipFill(x: *Xml) Error!void {
        while (true) {
            x.skipSpace();
            if (!x.startsWith("<!--")) return;
            x.i += 4;
            try x.skipPast("-->");
        }
    }

    /// The tag at the cursor, after space and comments; null at the end.
    fn tag(x: *Xml) Error!?Tag {
        try x.skipFill();
        if (x.i >= x.s.len) return null;
        if (x.s[x.i] != '<') return error.Unsupported;
        x.i += 1;
        const closing = x.i < x.s.len and x.s[x.i] == '/';
        if (closing) x.i += 1;
        const start = x.i;
        while (x.i < x.s.len and std.ascii.isAlphabetic(x.s[x.i])) x.i += 1;
        const name = x.s[start..x.i];
        if (name.len == 0) return error.Unsupported;
        // `<plist version="1.0">` is the one tag with attributes.
        if (!closing and std.mem.eql(u8, name, "plist")) {
            const end = std.mem.findScalarPos(u8, x.s, x.i, '>') orelse return error.Unsupported;
            if (end > x.i and x.s[end - 1] == '/') return error.Unsupported;
            x.i = end + 1;
            return .{ .name = name, .kind = .open };
        }
        x.skipSpace();
        if (!closing and x.startsWith("/>")) {
            x.i += 2;
            return .{ .name = name, .kind = .empty };
        }
        if (x.i >= x.s.len or x.s[x.i] != '>') return error.Unsupported;
        x.i += 1;
        return .{ .name = name, .kind = if (closing) .close else .open };
    }

    fn expect(x: *Xml, kind: @FieldType(Tag, "kind"), name: []const u8) Error!void {
        const t = try x.tag() orelse return error.Unsupported;
        if (t.kind != kind or !std.mem.eql(u8, t.name, name)) return error.Unsupported;
    }

    /// The text of a `<key>` or `<string>` up to its closing tag, which
    /// must follow at once: no comment and no CDATA inside.
    fn text(x: *Xml, arena: std.mem.Allocator, name: []const u8) Error![]const u8 {
        const start = x.i;
        const end = std.mem.findScalarPos(u8, x.s, start, '<') orelse return error.Unsupported;
        x.i = end;
        if (!x.startsWith("</")) return error.Unsupported;
        try x.expect(.close, name);
        const raw = x.s[start..end];
        var escaped = false;
        for (raw) |byte| {
            // A carriage return (XML makes it a line feed) and other control
            // characters: how they come out is Foundation's to say.
            if (byte < 0x20 and byte != '\t' and byte != '\n') return error.Unsupported;
            if (byte == '&') escaped = true;
        }
        return if (escaped) unescape(arena, raw) else raw;
    }

    /// Past a value the six keys do not care about; `first` is its opening
    /// tag. Its shape is checked (keys and values in a dictionary, closing
    /// tags that match), the text of its numbers, dates and data is not.
    fn skipValue(x: *Xml, first: Tag, depth: u8) Error!void {
        const kind = kinds.get(first.name) orelse return error.Unsupported;
        if (first.kind == .close or kind == .key) return error.Unsupported;
        if (kind == .flag) return if (first.kind == .empty) {} else error.Unsupported;
        if (first.kind == .empty) return;
        if (depth == 0) return error.Unsupported;
        switch (kind) {
            .dict => while (true) {
                const t = try x.tag() orelse return error.Unsupported;
                if (t.kind == .close) return if (std.mem.eql(u8, t.name, "dict")) {} else error.Unsupported;
                if (t.kind != .open or !std.mem.eql(u8, t.name, "key")) return error.Unsupported;
                try x.leafEnd("key");
                try x.skipValue(try x.tag() orelse return error.Unsupported, depth - 1);
            },
            .array => while (true) {
                const t = try x.tag() orelse return error.Unsupported;
                if (t.kind == .close) return if (std.mem.eql(u8, t.name, "array")) {} else error.Unsupported;
                try x.skipValue(t, depth - 1);
            },
            .leaf => try x.leafEnd(first.name),
            .key, .flag => unreachable,
        }
    }

    /// Past the text of a leaf and its closing tag.
    fn leafEnd(x: *Xml, name: []const u8) Error!void {
        x.i = std.mem.findScalarPos(u8, x.s, x.i, '<') orelse return error.Unsupported;
        if (!x.startsWith("</")) return error.Unsupported;
        try x.expect(.close, name);
    }
};

/// How deep values may nest before the reader hands the file to Foundation.
const max_depth = 32;

const Kind = enum { dict, array, key, leaf, flag };

const kinds: std.StaticStringMap(Kind) = .initComptime(.{
    .{ "dict", .dict },    .{ "array", .array }, .{ "key", .key },   .{ "string", .leaf },
    .{ "integer", .leaf }, .{ "real", .leaf },   .{ "date", .leaf }, .{ "data", .leaf },
    .{ "true", .flag },    .{ "false", .flag },
});

fn unescape(arena: std.mem.Allocator, raw: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, raw.len);
    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] != '&') {
            out.appendAssumeCapacity(raw[i]);
            i += 1;
            continue;
        }
        const end = std.mem.findScalarPos(u8, raw, i, ';') orelse return error.Unsupported;
        const entity = raw[i + 1 .. end];
        i = end + 1;
        const named = [_]struct { []const u8, u8 }{
            .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' },
        };
        const plain: ?u8 = for (named) |n| {
            if (std.mem.eql(u8, n[0], entity)) break n[1];
        } else null;
        if (plain) |b| {
            out.appendAssumeCapacity(b);
            continue;
        }
        if (entity.len < 2 or entity[0] != '#') return error.Unsupported;
        const hex = entity[1] == 'x';
        const digits = entity[if (hex) 2 else 1..];
        const cp = std.fmt.parseInt(u21, digits, if (hex) 16 else 10) catch return error.Unsupported;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return error.Unsupported;
        // An entity is at least four bytes and its character at most four.
        out.appendSliceAssumeCapacity(buf[0..n]);
    }
    return out.items;
}

fn parseXml(arena: std.mem.Allocator, bytes: []const u8) Error!Info {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.Unsupported;
    var x: Xml = .{ .s = bytes };
    if (x.startsWith("\xef\xbb\xbf")) x.i = 3;
    x.skipSpace();
    if (x.startsWith("<?xml")) {
        const start = x.i;
        try x.skipPast("?>");
        if (!utf8Declared(x.s[start..x.i])) return error.Unsupported;
    }
    try x.skipFill();
    if (x.startsWith("<!DOCTYPE")) {
        const start = x.i;
        try x.skipPast(">");
        // An internal subset could declare entities.
        if (std.mem.findScalar(u8, x.s[start..x.i], '[') != null) return error.Unsupported;
    }
    try x.expect(.open, "plist");
    try x.expect(.open, "dict");

    var info: Info = .{};
    while (true) {
        const t = try x.tag() orelse return error.Unsupported;
        if (t.kind == .close and std.mem.eql(u8, t.name, "dict")) break;
        if (t.kind != .open or !std.mem.eql(u8, t.name, "key")) return error.Unsupported;
        const key = try x.text(arena, "key");
        const v = try x.tag() orelse return error.Unsupported;
        const field = fields.get(key) orelse {
            try x.skipValue(v, max_depth);
            continue;
        };
        try set(&info, field, try xmlValue(&x, arena, v, field));
    }
    try x.expect(.close, "plist");
    try x.skipFill();
    if (x.i != x.s.len) return error.Unsupported;
    return info;
}

/// The value after one of the six keys; `v` is its first tag.
fn xmlValue(x: *Xml, arena: std.mem.Allocator, v: Tag, field: Field) Error!Value {
    const is = struct {
        fn name(t: Tag, n: []const u8) bool {
            return std.mem.eql(u8, t.name, n);
        }
    }.name;
    if (v.kind == .close) return error.Unsupported;
    if (is(v, "string")) return .{ .string = if (v.kind == .empty) "" else try x.text(arena, "string") };
    if (is(v, "true") or is(v, "false")) {
        // `<true></true>` is not what any writer makes.
        if (v.kind != .empty) return error.Unsupported;
        return .{ .truth = is(v, "true") };
    }
    // A number as the flag: only a plain integer is read here. A dictionary,
    // an array, a date or data is no flag for Foundation either.
    if (field == .background_only and is(v, "real")) return error.Unsupported;
    if (field == .background_only and is(v, "integer")) {
        if (v.kind == .empty) return error.Unsupported;
        const digits = try x.text(arena, "integer");
        if (digits.len == 0 or digits.len > 18) return error.Unsupported;
        for (digits) |d| if (!std.ascii.isDigit(d)) return error.Unsupported;
        const n = std.fmt.parseInt(u64, digits, 10) catch return error.Unsupported;
        return .{ .truth = n != 0 };
    }
    try x.skipValue(v, max_depth);
    return .other;
}

/// Whether the XML declaration names UTF-8, or no encoding at all.
fn utf8Declared(decl: []const u8) bool {
    const at = std.mem.find(u8, decl, "encoding") orelse return true;
    var rest = std.mem.trimStart(u8, decl[at + "encoding".len ..], " \t\r\n");
    if (rest.len == 0 or rest[0] != '=') return false;
    rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
    if (rest.len < 2 or (rest[0] != '"' and rest[0] != '\'')) return false;
    const end = std.mem.findScalarPos(u8, rest, 1, rest[0]) orelse return false;
    return std.ascii.eqlIgnoreCase(rest[1..end], "utf-8");
}

// Binary (`bplist00`).

const Binary = struct {
    s: []const u8,
    offset_size: u8,
    ref_size: u8,
    objects: u64,
    table: u64,

    fn int(b: *const Binary, at: u64, size: u8) Error!u64 {
        if (size == 0 or size > 8 or at > b.s.len or b.s.len - at < size) return error.Unsupported;
        var v: u64 = 0;
        for (b.s[@intCast(at)..][0..size]) |byte| v = (v << 8) | byte;
        return v;
    }

    /// Where object `ref` starts.
    fn offset(b: *const Binary, ref: u64) Error!u64 {
        if (ref >= b.objects) return error.Unsupported;
        const at = try b.int(b.table + ref * b.offset_size, b.offset_size);
        if (at >= b.table) return error.Unsupported;
        return at;
    }

    const Head = struct { kind: u4, info: u4, count: u64, body: u64 };

    /// The marker of the object at `at`, and for strings, data, arrays and
    /// dictionaries their length and where their content starts.
    fn head(b: *const Binary, at: u64) Error!Head {
        if (at >= b.s.len) return error.Unsupported;
        const marker = b.s[@intCast(at)];
        const kind: u4 = @intCast(marker >> 4);
        const info: u4 = @intCast(marker & 0x0f);
        var h: Head = .{ .kind = kind, .info = info, .count = info, .body = at + 1 };
        const counted = switch (kind) {
            0x4, 0x5, 0x6, 0xA, 0xD => true,
            else => false,
        };
        if (counted and info == 0x0f) {
            // The length follows as an integer object.
            const len_head = try b.head(at + 1);
            if (len_head.kind != 0x1 or len_head.info > 3) return error.Unsupported;
            const size: u8 = @as(u8, 1) << @intCast(len_head.info);
            h.count = try b.int(at + 2, size);
            h.body = at + 2 + size;
        }
        return h;
    }

    fn slice(b: *const Binary, at: u64, len: u64) Error![]const u8 {
        if (at > b.s.len or len > b.s.len - at) return error.Unsupported;
        return b.s[@intCast(at)..][0..@intCast(len)];
    }

    /// The string object at `at`, or null when it is no string.
    fn string(b: *const Binary, arena: std.mem.Allocator, at: u64) Error!?[]const u8 {
        const h = try b.head(at);
        switch (h.kind) {
            0x5 => {
                const s = try b.slice(h.body, h.count);
                for (s) |byte| if (byte >= 0x80) return error.Unsupported;
                return s;
            },
            0x6 => {
                const s = try b.slice(h.body, std.math.mul(u64, h.count, 2) catch return error.Unsupported);
                const utf8 = try utf16BeToUtf8(arena, s);
                return utf8;
            },
            else => return null,
        }
    }

    fn value(b: *const Binary, arena: std.mem.Allocator, at: u64, field: Field) Error!Value {
        const h = try b.head(at);
        switch (h.kind) {
            0x0 => switch (h.info) {
                0x8 => return .{ .truth = false },
                0x9 => return .{ .truth = true },
                else => return .other,
            },
            0x1 => {
                if (h.info > 3) return error.Unsupported;
                const size: u8 = @as(u8, 1) << @intCast(h.info);
                return .{ .truth = try b.int(at + 1, size) != 0 };
            },
            // A real number as the flag: Foundation decides.
            0x2 => return if (field == .background_only) error.Unsupported else .other,
            0x5, 0x6 => return .{ .string = (try b.string(arena, at)).? },
            else => return .other,
        }
    }
};

fn utf16BeToUtf8(arena: std.mem.Allocator, be: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, be.len * 2);
    var i: usize = 0;
    while (i + 1 < be.len) : (i += 2) {
        const unit = std.mem.readInt(u16, be[i..][0..2], .big);
        var cp: u21 = unit;
        if (std.unicode.utf16IsHighSurrogate(unit)) {
            if (i + 3 >= be.len) return error.Unsupported;
            const low = std.mem.readInt(u16, be[i + 2 ..][0..2], .big);
            cp = std.unicode.utf16DecodeSurrogatePair(&.{ unit, low }) catch return error.Unsupported;
            i += 2;
        } else if (std.unicode.utf16IsLowSurrogate(unit)) return error.Unsupported;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch return error.Unsupported;
        // Two bytes of UTF-16 make at most three of UTF-8, four make four.
        out.appendSliceAssumeCapacity(buf[0..n]);
    }
    return out.items;
}

fn parseBinary(arena: std.mem.Allocator, bytes: []const u8) Error!Info {
    const trailer_len = 32;
    if (bytes.len < 8 + trailer_len or !std.mem.startsWith(u8, bytes, "bplist00")) return error.Unsupported;
    const trailer = bytes[bytes.len - trailer_len ..];
    var b: Binary = .{
        .s = bytes[0 .. bytes.len - trailer_len],
        .offset_size = trailer[6],
        .ref_size = trailer[7],
        .objects = std.mem.readInt(u64, trailer[8..16], .big),
        .table = std.mem.readInt(u64, trailer[24..32], .big),
    };
    const top_ref = std.mem.readInt(u64, trailer[16..24], .big);
    if (b.offset_size == 0 or b.offset_size > 8 or b.ref_size == 0 or b.ref_size > 8) return error.Unsupported;
    const table_len = std.math.mul(u64, b.objects, b.offset_size) catch return error.Unsupported;
    if (b.table > b.s.len or table_len > b.s.len - b.table) return error.Unsupported;

    const top = try b.head(try b.offset(top_ref));
    if (top.kind != 0xD) return error.Unsupported;
    const refs_len = std.math.mul(u64, top.count, @as(u64, b.ref_size) * 2) catch return error.Unsupported;
    _ = try b.slice(top.body, refs_len);

    var info: Info = .{};
    var seen: std.EnumSet(Field) = .empty;
    var i: u64 = 0;
    while (i < top.count) : (i += 1) {
        const key_ref = try b.int(top.body + i * b.ref_size, b.ref_size);
        const key = try b.string(arena, try b.offset(key_ref)) orelse return error.Unsupported;
        const field = fields.get(key) orelse continue;
        // A key twice: which one counts is Foundation's to say.
        if (seen.contains(field)) return error.Unsupported;
        seen.insert(field);
        const value_ref = try b.int(top.body + (top.count + i) * b.ref_size, b.ref_size);
        try set(&info, field, try b.value(arena, try b.offset(value_ref), field));
    }
    return info;
}

const testing = std.testing;

fn expectString(want: ?[]const u8, got: ?[]const u8) !void {
    if (want == null or got == null) return testing.expect(want == null and got == null);
    try testing.expectEqualStrings(want.?, got.?);
}

const safari =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    \\<plist version="1.0">
    \\<dict>
    \\  <key>BuildMachineOSBuild</key>
    \\  <string>23A344014</string>
    \\  <key>CFBundleDocumentTypes</key>
    \\  <array>
    \\    <dict>
    \\      <key>CFBundleName</key>
    \\      <string>Not the app</string>
    \\      <key>LSItemContentTypes</key>
    \\      <array>
    \\        <string>public.html</string>
    \\      </array>
    \\    </dict>
    \\  </array>
    \\  <key>CFBundleExecutable</key>
    \\  <string>Safari</string>
    \\  <key>CFBundleIdentifier</key>
    \\  <string>com.apple.Safari</string>
    \\  <key>CFBundleName</key>
    \\  <string>Safari</string>
    \\  <key>CFBundlePackageType</key>
    \\  <string>APPL</string>
    \\  <key>LSMinimumSystemVersion</key>
    \\  <string>27.0</string>
    \\  <key>NSSupportsAutomaticTermination</key>
    \\  <true/>
    \\  <key>Stamp</key>
    \\  <date>2026-01-01T00:00:00Z</date>
    \\  <key>Blob</key>
    \\  <data>
    \\  AAEC
    \\  </data>
    \\  <key>Empty</key>
    \\  <dict/>
    \\</dict>
    \\</plist>
    \\
;

test "an XML list gives the six keys of the top dictionary only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const info = try parse(arena.allocator(), safari);
    try expectString("Safari", info.name);
    try expectString(null, info.display_name);
    try expectString("com.apple.Safari", info.identifier);
    try expectString("Safari", info.executable);
    try expectString("APPL", info.package_type);
    try testing.expect(!info.background_only);
}

fn xmlDict(comptime body: []const u8) []const u8 {
    return "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<plist version=\"1.0\">\n<dict>" ++ body ++
        "</dict>\n</plist>\n";
}

test "entities, comments, a byte order mark and the last of two equal keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const info = try parse(a, "\xef\xbb\xbf" ++ comptime xmlDict(
        \\<!-- a comment --><key>CFBundleName</key><string>First</string>
        \\<key>CFBundleName</key><string>Tom &amp; Jerry &lt;3 &#228;&#x1F600;&quot;&apos;&gt;</string>
        \\<key>CFBundleDisplayName</key><string/>
        \\<key>CFBundleIdentifier</key><string>  spaced  </string>
    ));
    try expectString("Tom & Jerry <3 ä😀\"'>", info.name);
    try expectString("", info.display_name);
    try expectString("  spaced  ", info.identifier);
    // A name that is no string counts as none, as with Foundation.
    const number = try parse(a, comptime xmlDict("<key>CFBundleName</key><integer>7</integer>"));
    try expectString(null, number.name);
    const later = try parse(a, comptime xmlDict(
        "<key>CFBundleName</key><string>A</string><key>CFBundleName</key><array><string>B</string></array>",
    ));
    try expectString(null, later.name);
}

test "the background flag is read as Foundation's boolValue" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const on = [_][]const u8{
        comptime xmlDict("<key>LSBackgroundOnly</key><true/>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><string>1</string>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><string> YES</string>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><string>true</string>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><integer>1</integer>"),
    };
    for (on) |s| try testing.expect((try parse(a, s)).background_only);
    const off = [_][]const u8{
        comptime xmlDict("<key>LSBackgroundOnly</key><false/>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><string>0</string>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><string>NO</string>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><string></string>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><integer>0</integer>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><dict/>"),
        comptime xmlDict("<key>Other</key><true/>"),
    };
    for (off) |s| try testing.expect(!(try parse(a, s)).background_only);
}

test "what the reader is not sure of goes to Foundation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const unsure = [_][]const u8{
        "",
        "not a property list",
        "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><plist><dict></dict></plist>",
        "\xff\xfe<\x00?\x00x\x00m\x00l\x00",
        comptime xmlDict("<key>CFBundleName</key><string><![CDATA[Name]]></string>"),
        comptime xmlDict("<key>CFBundleName</key><string>a &nbsp; b</string>"),
        comptime xmlDict("<key>CFBundleName</key><string>a<!-- c -->b</string>"),
        comptime xmlDict("<key>CFBundleName</key><string>bad \xe9 byte</string>"),
        comptime xmlDict("<key>CFBundleName</key><string>cut"),
        comptime xmlDict("<key>CFBundleName</key>"),
        comptime xmlDict("<key>CFBundleName</key><string>A</string>stray"),
        comptime xmlDict("<key>Other</key><widget>1</widget>"),
        comptime xmlDict("<key>Other</key><array><string>x</dict></array>"),
        comptime xmlDict("<key>Other</key><dict><string>no key</string></dict>"),
        comptime xmlDict("<key>Other</key><dict><key>K</key></dict>"),
        comptime xmlDict("<key>Other</key><true></true>"),
        comptime xmlDict("<key>Other</key><string>a<![CDATA[b]]></string>"),
        comptime xmlDict("<key>Other</key><key>K</key>"),
        comptime xmlDict("<key>CFBundleName</key><string>tab\x01</string>"),
        comptime xmlDict("<key>CFBundleName</key><string>a\rb</string>"),
        comptime xmlDict("<key>CFBundleName</key><string>a&#0;b</string>"),
        comptime xmlDict("<key>CFBundleName</key><string>a&#13;b</string>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><string>\xc2\xa0YES</string>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><integer>-1</integer>"),
        comptime xmlDict("<key>LSBackgroundOnly</key><real>1.0</real>"),
        "<plist version=\"1.0\"><array><string>no dictionary</string></array></plist>",
        "<dict><key>CFBundleName</key><string>No plist element</string></dict>",
        comptime xmlDict("<key>CFBundleName</key><string>A</string>") ++ "<dict/>",
        "<!DOCTYPE plist [<!ENTITY n \"Name\">]><plist><dict></dict></plist>",
    };
    for (unsure) |s| try testing.expectError(error.Unsupported, parse(a, s));
}

/// A `bplist00` with one dictionary of strings, booleans and integers, as
/// Foundation writes it: objects, the offset table, the trailer.
fn binaryDict(a: std.mem.Allocator, entries: []const struct { []const u8, BinaryValue }) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var offsets: std.ArrayList(u64) = .empty;
    try out.appendSlice(a, "bplist00");
    // Object 0 is the dictionary; keys are 1…n, values n+1…2n.
    try offsets.append(a, out.items.len);
    try out.append(a, 0xD0 | @as(u8, @intCast(entries.len)));
    for (0..entries.len * 2) |i| try out.append(a, @intCast(i + 1));
    for (entries) |e| {
        try offsets.append(a, out.items.len);
        try appendString(a, &out, .{ .ascii = e[0] });
    }
    for (entries) |e| {
        try offsets.append(a, out.items.len);
        switch (e[1]) {
            .ascii, .utf16 => try appendString(a, &out, e[1]),
            .boolean => |v| try out.append(a, if (v) 0x09 else 0x08),
            .integer => |v| try out.appendSlice(a, &.{ 0x10, v }),
            .real => try out.appendSlice(a, &.{ 0x22, 0x3f, 0x80, 0, 0 }),
            .array => try out.append(a, 0xA0),
        }
    }
    const table = out.items.len;
    for (offsets.items) |o| try out.append(a, @intCast(o));
    var trailer: [32]u8 = @splat(0);
    trailer[6] = 1;
    trailer[7] = 1;
    std.mem.writeInt(u64, trailer[8..16], offsets.items.len, .big);
    std.mem.writeInt(u64, trailer[24..32], table, .big);
    try out.appendSlice(a, &trailer);
    return out.items;
}

const BinaryValue = union(enum) {
    ascii: []const u8,
    /// UTF-8 here, written as UTF-16.
    utf16: []const u8,
    boolean: bool,
    integer: u8,
    real,
    array,
};

fn appendString(a: std.mem.Allocator, out: *std.ArrayList(u8), v: BinaryValue) !void {
    switch (v) {
        .ascii => |s| {
            if (s.len < 15) {
                try out.append(a, 0x50 | @as(u8, @intCast(s.len)));
            } else try out.appendSlice(a, &.{ 0x5F, 0x10, @intCast(s.len) });
            try out.appendSlice(a, s);
        },
        .utf16 => |s| {
            var units: [64]u16 = undefined;
            const n = try std.unicode.utf8ToUtf16Le(&units, s);
            try out.append(a, 0x60 | @as(u8, @intCast(n)));
            for (units[0..n]) |u| try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u16, u)));
        },
        else => unreachable,
    }
}

test "a binary list gives the same six keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const info = try parse(a, try binaryDict(a, &.{
        .{ "CFBundleName", .{ .utf16 = "Übersicht 😀" } },
        .{ "CFBundleIdentifier", .{ .ascii = "tracesof.Uebersicht" } },
        .{ "CFBundleExecutable", .{ .ascii = "A name longer than fourteen bytes" } },
        .{ "CFBundlePackageType", .{ .ascii = "APPL" } },
        .{ "CFBundleDisplayName", .array },
        .{ "LSBackgroundOnly", .{ .boolean = true } },
        .{ "LSUIElement", .{ .boolean = true } },
    }));
    try expectString("Übersicht 😀", info.name);
    try expectString("tracesof.Uebersicht", info.identifier);
    try expectString("A name longer than fourteen bytes", info.executable);
    try expectString("APPL", info.package_type);
    try expectString(null, info.display_name);
    try testing.expect(info.background_only);
    const number = try parse(a, try binaryDict(a, &.{.{ "LSBackgroundOnly", .{ .integer = 0 } }}));
    try testing.expect(!number.background_only);
    const one = try parse(a, try binaryDict(a, &.{.{ "LSBackgroundOnly", .{ .integer = 1 } }}));
    try testing.expect(one.background_only);
}

test "a damaged or unusual binary list goes to Foundation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try binaryDict(a, &.{.{ "CFBundleName", .{ .ascii = "Name" } }});
    _ = try parse(a, good);
    try testing.expectError(error.Unsupported, parse(a, "bplist00"));
    try testing.expectError(error.Unsupported, parse(a, good[0 .. good.len - 1]));
    const newer = try a.dupe(u8, good);
    newer[7] = '1';
    try testing.expectError(error.Unsupported, parse(a, newer));
    // Every cut-off length is refused, none read past the end.
    for (8..good.len) |len| {
        const cut = try std.mem.concat(a, u8, &.{ good[0..len], good[good.len - 32 ..] });
        _ = parse(a, cut) catch |e| try testing.expectEqual(error.Unsupported, e);
    }
    try testing.expectError(error.Unsupported, parse(a, try binaryDict(a, &.{
        .{ "CFBundleName", .{ .ascii = "A" } },
        .{ "CFBundleName", .{ .ascii = "B" } },
    })));
    try testing.expectError(
        error.Unsupported,
        parse(a, try binaryDict(a, &.{.{ "LSBackgroundOnly", .real }})),
    );
    try testing.expectError(
        error.Unsupported,
        parse(a, try binaryDict(a, &.{.{ "CFBundleName", .{ .ascii = "a\x00b" } }})),
    );
}
