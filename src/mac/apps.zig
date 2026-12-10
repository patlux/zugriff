//! Discovery of installed application bundles.
//!
//! Runs on the scan thread: it reads folders, `Info.plist` files and whether
//! an icon is cached, never AppKit. The plists are read by `plist.zig`;
//! Foundation reads the few it is not sure of.
//!
//! A scan remembers what it read (`Watcher`): the folders, each bundle and
//! its `Info.plist`, with their modification times. The next scan first
//! asks the file system for those alone and reads nothing when none has
//! changed, which is the case on almost every show.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;
const core = @import("../core.zig");
const icons = @import("icons.zig");
const plist = @import("plist.zig");
const Item = core.Item;

/// How deep to descend below a search root. One level covers vendor folders
/// such as `/Applications/Adobe Photoshop 2024/`.
const max_depth = 1;

/// Larger `Info.plist` files are left to Foundation.
const max_plist_bytes = 1 << 20;

/// A list of apps and the arena that holds them.
pub const List = struct {
    arena: std.heap.ArenaAllocator,
    items: []Item,

    pub fn deinit(l: *List) void {
        l.arena.deinit();
        l.* = undefined;
    }
};

/// Where apps are looked for: folders searched `max_depth` deep, and single
/// bundles outside them.
const Places = struct {
    folders: []const []const u8,
    bundles: []const []const u8 = &.{},

    fn default(a: std.mem.Allocator, home: ?[]const u8) !Places {
        var folders: std.ArrayList([]const u8) = .empty;
        try folders.append(a, "/Applications");
        if (home) |h| try folders.append(a, try a.print("{s}/Applications", .{h}));
        try folders.append(a, "/System/Applications");
        return .{
            .folders = folders.items,
            // Finder lives outside the application folders people normally browse.
            .bundles = &.{"/System/Library/CoreServices/Finder.app"},
        };
    }
};

/// Every launchable application, sorted by name. Unreadable bundles are
/// skipped: a broken third-party app must not keep the palette from working.
pub fn discover(gpa: std.mem.Allocator, io: std.Io, home: ?[]const u8) !List {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const places: Places = try .default(arena.allocator(), home);
    const items = try scan(&arena, gpa, io, home, places, null);
    return .{ .arena = arena, .items = items };
}

/// A file or folder a scan read, and what it looked like then.
const Seen = struct {
    path: []const u8,
    stamp: Stamp,
};

/// Enough of a file's state to tell that it was replaced or written to.
const Stamp = struct {
    exists: bool = false,
    inode: std.Io.File.INode = 0,
    size: u64 = 0,
    mtime_ns: i96 = 0,

    fn of(st: std.Io.File.Stat) Stamp {
        return .{ .exists = true, .inode = st.inode, .size = st.size, .mtime_ns = st.mtime.toNanoseconds() };
    }

    /// What `path` looks like now; symlinks are followed, as the scan does.
    fn now(io: std.Io, path: []const u8) Stamp {
        return .of(std.Io.Dir.cwd().statFile(io, path, .{}) catch return .{});
    }

    fn eql(a: Stamp, b: Stamp) bool {
        return a.exists == b.exists and a.inode == b.inode and a.size == b.size and a.mtime_ns == b.mtime_ns;
    }
};

/// Scans the installed apps, and again only when something the last scan
/// read has changed: a folder (an app came or went), a bundle (it was
/// updated in place) or its `Info.plist`. One thread uses it.
pub const Watcher = struct {
    gpa: std.mem.Allocator,
    /// What the last scan read, in `arena`; null before the first scan and
    /// after one that failed.
    seen: ?[]const Seen = null,
    arena: std.heap.ArenaAllocator,

    pub fn init(gpa: std.mem.Allocator) Watcher {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }

    pub fn deinit(w: *Watcher) void {
        w.arena.deinit();
        w.* = undefined;
    }

    /// A fresh list of the installed apps, or null when the last list this
    /// returned still holds. The check asks for the state of the files the
    /// last scan read and reads none of them.
    pub fn poll(w: *Watcher, io: std.Io, home: ?[]const u8) !?List {
        if (w.unchanged(io)) return null;
        var arena: std.heap.ArenaAllocator = .init(w.gpa);
        errdefer arena.deinit();
        const places: Places = try .default(arena.allocator(), home);
        const list = try w.scanPlaces(&arena, io, home, places);
        return list;
    }

    fn unchanged(w: *const Watcher, io: std.Io) bool {
        const seen = w.seen orelse return false;
        for (seen) |s| if (!s.stamp.eql(.now(io, s.path))) return false;
        return true;
    }

    fn scanPlaces(
        w: *Watcher,
        arena: *std.heap.ArenaAllocator,
        io: std.Io,
        home: ?[]const u8,
        places: Places,
    ) !List {
        w.seen = null;
        _ = w.arena.reset(.retain_capacity);
        var seen: std.ArrayList(Seen) = .empty;
        var recorder: Recorder = .{ .a = w.arena.allocator(), .seen = &seen };
        const items = try scan(arena, w.gpa, io, home, places, &recorder);
        w.seen = seen.items;
        return .{ .arena = arena.*, .items = items };
    }
};

/// Notes what a scan reads, for the `Watcher`. Each state is taken before
/// the file is read: a change during the scan then shows at the next check.
const Recorder = struct {
    a: std.mem.Allocator,
    seen: *std.ArrayList(Seen),

    fn note(r: *Recorder, path: []const u8, stamp: Stamp) !void {
        try r.seen.append(r.a, .{ .path = try r.a.dupe(u8, path), .stamp = stamp });
    }
};

/// One scan of `places` into `arena`.
fn scan(
    arena: *std.heap.ArenaAllocator,
    gpa: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    places: Places,
    recorder: ?*Recorder,
) ![]Item {
    const a = arena.allocator();
    // For what only the scan needs: the paths, the plist files' bytes.
    var scratch_arena: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_arena.deinit();
    const scratch = scratch_arena.allocator();

    var paths: std.ArrayList([]const u8) = .empty;
    for (places.folders) |folder| try collect(scratch, io, folder, max_depth, &paths, recorder);
    try paths.appendSlice(scratch, places.bundles);

    var seen_paths: std.StringHashMapUnmanaged(void) = .empty;
    var seen_ids: std.StringHashMapUnmanaged(void) = .empty;
    var found: std.ArrayList(Sorted) = .empty;
    // The bytes of one plist at a time.
    var file_arena: std.heap.ArenaAllocator = .init(gpa);
    defer file_arena.deinit();
    for (paths.items) |path| {
        if ((try seen_paths.getOrPut(scratch, path)).found_existing) continue;
        _ = file_arena.reset(.retain_capacity);
        const bundle = try load(a, file_arena.allocator(), io, home, path, recorder) orelse continue;
        if (bundle.id) |id| if ((try seen_ids.getOrPut(scratch, id)).found_existing) continue;
        const key = try core.text.lowerAlloc(scratch, bundle.item.title);
        try found.append(scratch, .{ .key = key, .item = bundle.item });
    }

    // Stable: apps of one name keep the order they were found in.
    std.mem.sort(Sorted, found.items, {}, Sorted.lessThan);
    const items = try a.alloc(Item, found.items.len);
    for (found.items, items) |f, *it| it.* = f.item;
    return items;
}

/// An app with its sort key: the lowercased title, made once.
const Sorted = struct {
    key: []const u8,
    item: Item,

    fn lessThan(_: void, x: Sorted, y: Sorted) bool {
        return switch (std.mem.order(u8, x.key, y.key)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, x.item.title, y.item.title),
        };
    }
};

fn collect(
    a: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    depth: u8,
    out: *std.ArrayList([]const u8),
    recorder: ?*Recorder,
) !void {
    // Also a folder that is not there: it may come later.
    if (recorder) |r| try r.note(dir_path, .now(io, dir_path));
    var dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return) |entry| {
        // `/Applications/Safari.app` is a symlink: follow it, as `is_dir` does.
        const is_dir = switch (entry.kind) {
            .directory => true,
            .sym_link => blk: {
                const st = dir.statFile(io, entry.name, .{}) catch break :blk false;
                break :blk st.kind == .directory;
            },
            else => false,
        };
        if (!is_dir) continue;
        const path = try a.print("{s}/{s}", .{ dir_path, entry.name });
        if (std.ascii.endsWithIgnoreCase(entry.name, ".app")) {
            try out.append(a, path);
        } else if (depth > 0 and !std.mem.startsWith(u8, entry.name, ".")) {
            try collect(a, io, path, depth - 1, out, recorder);
        }
    }
}

const Bundle = struct { id: ?[]const u8, item: Item };

/// The row for the bundle at `path`, in `a`; null when it is no app to
/// list. `scratch` holds its plist while it is read.
fn load(
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    path: []const u8,
    recorder: ?*Recorder,
) !?Bundle {
    const bundle_stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch null;
    if (recorder) |r| try r.note(path, if (bundle_stat) |st| .of(st) else .{});
    const info_path = try scratch.print("{s}/Contents/Info.plist", .{path});
    const info = try readInfo(scratch, io, info_path, recorder) orelse return null;

    if (info.background_only) return null;
    if (info.package_type) |kind| if (!std.mem.eql(u8, kind, "APPL")) return null;

    const name = info.display_name orelse info.name orelse return null;
    const title = core.text.trim(name);
    if (title.len == 0) return null;

    const id: ?[]const u8 = if (info.identifier) |i| try a.dupe(u8, i) else null;
    var keywords: std.ArrayList([]const u8) = .empty;
    if (id) |bundle_id| {
        // Components such as `Calculator` are useful search terms; the
        // reverse-DNS prefix and short components are not.
        var parts = std.mem.splitScalar(u8, bundle_id, '.');
        _ = parts.first();
        while (parts.next()) |part| if (part.len >= 3) try keywords.append(a, part);
    }
    if (info.executable) |exe| {
        const known = for (keywords.items) |k| {
            if (std.mem.eql(u8, k, exe)) break true;
        } else false;
        if (!known) try keywords.append(a, try a.dupe(u8, exe));
    }

    const own_path = try a.dupe(u8, path);
    const parent = std.Io.Dir.path.dirname(path) orelse "";
    return .{ .id = id, .item = .{
        .title = try a.dupe(u8, title),
        .subtitle = try displayPath(a, home, parent),
        .keywords = try keywords.toOwnedSlice(a),
        .icon = if (bundle_stat) |st| try icons.cachedAt(a, io, home, path, st.mtime) else null,
        .action = .{ .launch_application = own_path },
    } };
}

/// The keys of the plist at `info_path`, in `scratch`; null when there is
/// no readable property list with a dictionary.
fn readInfo(scratch: std.mem.Allocator, io: std.Io, info_path: []const u8, recorder: ?*Recorder) !?plist.Info {
    var file = std.Io.Dir.openFileAbsolute(io, info_path, .{}) catch {
        if (recorder) |r| try r.note(info_path, .{});
        return null;
    };
    defer file.close(io);
    const st = file.stat(io) catch {
        if (recorder) |r| try r.note(info_path, .{});
        return null;
    };
    if (recorder) |r| try r.note(info_path, .of(st));
    if (st.size <= max_plist_bytes) native: {
        const bytes = try scratch.alloc(u8, @intCast(st.size));
        var reader = file.reader(io, &.{});
        const n = reader.interface.readSliceShort(bytes) catch break :native;
        if (n != bytes.len) break :native;
        const info = plist.parse(scratch, bytes) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.Unsupported => break :native,
        };
        return info;
    }
    const info = try foundationInfo(scratch, info_path);
    return info;
}

/// The same keys through Foundation, which reads every property list there
/// is; the strings are copied into `a`.
fn foundationInfo(a: std.mem.Allocator, info_path: []const u8) !?plist.Info {
    const pool = objc.Pool.push();
    defer pool.pop();
    const url = objc.msg(objc.Object, objc.class("NSURL"), "fileURLWithPath:", .{objc.nsString(info_path)});
    const dict = objc.msg(
        ?objc.Object,
        objc.class("NSDictionary"),
        "dictionaryWithContentsOfURL:",
        .{url},
    ) orelse return null;
    return .{
        .background_only = boolValue(dict, "LSBackgroundOnly"),
        .package_type = try string(a, dict, "CFBundlePackageType"),
        .display_name = try string(a, dict, "CFBundleDisplayName"),
        .name = try string(a, dict, "CFBundleName"),
        .identifier = try string(a, dict, "CFBundleIdentifier"),
        .executable = try string(a, dict, "CFBundleExecutable"),
    };
}

/// A string value of the plist, copied into `a`.
fn string(a: std.mem.Allocator, dict: objc.Object, key: []const u8) !?[]const u8 {
    const v = objc.msg(?objc.Object, dict, "objectForKey:", .{objc.nsString(key)}) orelse return null;
    if (!objc.msg(objc.BOOL, v, "isKindOfClass:", .{objc.class("NSString")})) return null;
    const copy = try a.dupe(u8, objc.fromNSString(v));
    return copy;
}

fn boolValue(dict: objc.Object, key: []const u8) bool {
    const v = objc.msg(?objc.Object, dict, "objectForKey:", .{objc.nsString(key)}) orelse return false;
    if (!objc.msg(objc.BOOL, v, "respondsToSelector:", .{objc.sel("boolValue")})) return false;
    return objc.msg(objc.BOOL, v, "boolValue", .{});
}

/// `~/Applications` for the home folder's apps.
pub fn displayPath(a: std.mem.Allocator, home: ?[]const u8, path: []const u8) ![]const u8 {
    if (home) |h| if (h.len > 0 and std.mem.startsWith(u8, path, h)) {
        const rest = path[h.len..];
        if (rest.len == 0) return "~";
        if (rest[0] == '/') return a.print("~{s}", .{rest});
    };
    return a.dupe(u8, path);
}

const testing = std.testing;

test "the home folder is shown as ~" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "~/Applications",
        try displayPath(a, "/Users/zugriff", "/Users/zugriff/Applications"),
    );
    try testing.expectEqualStrings("/Applications", try displayPath(a, "/Users/zugriff", "/Applications"));
    try testing.expectEqualStrings("/Users/zugriffer", try displayPath(a, "/Users/zugriff", "/Users/zugriffer"));
}

/// A folder of app bundles made for one test, below `/tmp`.
const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    root: []const u8,

    fn init(name: []const u8) !Fixture {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer arena.deinit();
        const root = try arena.allocator().print("/tmp/zugriff-apps-{s}-{d}", .{ name, std.c.getpid() });
        try std.Io.Dir.cwd().deleteTree(testing.io, root);
        try std.Io.Dir.cwd().createDirPath(testing.io, root);
        return .{ .arena = arena, .root = root };
    }

    fn deinit(f: *Fixture) void {
        std.Io.Dir.cwd().deleteTree(testing.io, f.root) catch |e| std.debug.print("{s}: {t}\n", .{ f.root, e });
        f.arena.deinit();
        f.* = undefined;
    }

    fn path(f: *Fixture, sub: []const u8) ![]const u8 {
        return f.arena.allocator().print("{s}/{s}", .{ f.root, sub });
    }

    /// Writes `bundle` (below the root) with an `Info.plist` of `bytes`.
    fn write(f: *Fixture, bundle: []const u8, bytes: []const u8) !void {
        const contents = try f.arena.allocator().print("{s}/{s}/Contents", .{ f.root, bundle });
        try std.Io.Dir.cwd().createDirPath(testing.io, contents);
        const file = try f.arena.allocator().print("{s}/Info.plist", .{contents});
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = file, .data = bytes });
    }

    /// An app named `title` in `bundle`.
    fn app(f: *Fixture, bundle: []const u8, title: []const u8) !void {
        try f.write(bundle, try f.arena.allocator().print(
            \\<?xml version="1.0" encoding="UTF-8"?>
            \\<plist version="1.0">
            \\<dict>
            \\  <key>CFBundleName</key>
            \\  <string>{s}</string>
            \\  <key>CFBundleIdentifier</key>
            \\  <string>test.zugriff.{s}</string>
            \\  <key>CFBundlePackageType</key>
            \\  <string>APPL</string>
            \\</dict>
            \\</plist>
            \\
        , .{ title, title }));
    }

    fn places(f: *Fixture) Places {
        return .{ .folders = f.arena.allocator().dupe([]const u8, &.{f.root}) catch unreachable };
    }

    /// The titles a poll of `w` lists, joined with `,`; null when it found
    /// nothing changed.
    fn poll(f: *Fixture, w: *Watcher) !?[]const u8 {
        if (w.unchanged(testing.io)) return null;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        var list = w.scanPlaces(&arena, testing.io, f.root, f.places()) catch |e| {
            arena.deinit();
            return e;
        };
        defer list.deinit();
        var titles: std.ArrayList([]const u8) = .empty;
        for (list.items) |it| try titles.append(f.arena.allocator(), try f.arena.allocator().dupe(u8, it.title));
        const joined = try std.mem.join(f.arena.allocator(), ",", titles.items);
        return joined;
    }
};

fn expectList(want: ?[]const u8, got: ?[]const u8) !void {
    if (want == null or got == null) return testing.expect(want == null and got == null);
    try testing.expectEqualStrings(want.?, got.?);
}

test "apps are found one folder deep, sorted, each bundle identifier once" {
    var f: Fixture = try .init("scan");
    defer f.deinit();
    try f.app("beta.app", "beta");
    try f.app("Alpha.app", "Alpha");
    try f.app("Vendor/Gamma.app", "Gamma");
    try f.app("Vendor/Deeper/Hidden.app", "Hidden");
    try f.app(".Trash/Gone.app", "Gone");
    // The same identifier again, a helper without a window, and no app at all.
    try f.app("Vendor/Gamma copy.APP", "Gamma");
    try f.write("Helper.app", "<plist version=\"1.0\"><dict><key>CFBundleName</key><string>Helper</string>" ++
        "<key>LSBackgroundOnly</key><true/></dict></plist>");
    try f.write("Plugin.app", "<plist version=\"1.0\"><dict><key>CFBundleName</key><string>Plugin</string>" ++
        "<key>CFBundlePackageType</key><string>BNDL</string></dict></plist>");
    try f.write("Broken.app", "not a property list");
    try std.Io.Dir.cwd().createDirPath(testing.io, try f.path("Empty.app"));

    var w: Watcher = .init(testing.allocator);
    defer w.deinit();
    try expectList("Alpha,beta,Gamma", try f.poll(&w));
}

test "a plist the reader leaves to Foundation still lists its app" {
    var f: Fixture = try .init("foundation");
    defer f.deinit();
    // UTF-16, as some older tools write it.
    const xml = "<?xml version=\"1.0\" encoding=\"UTF-16\"?><plist version=\"1.0\"><dict>" ++
        "<key>CFBundleName</key><string>Sechzehn</string></dict></plist>";
    var utf16: [2 + xml.len * 2]u8 = undefined;
    utf16[0..2].* = .{ 0xff, 0xfe };
    for (xml, 0..) |ch, i| utf16[2 + i * 2 ..][0..2].* = .{ ch, 0 };
    try testing.expectError(error.Unsupported, plist.parse(testing.allocator, &utf16));
    try f.write("Old.app", &utf16);
    try f.write("Cdata.app", "<plist version=\"1.0\"><dict><key>CFBundleName</key>" ++
        "<string><![CDATA[Roh & <so>]]></string></dict></plist>");

    var w: Watcher = .init(testing.allocator);
    defer w.deinit();
    try expectList("Roh & <so>,Sechzehn", try f.poll(&w));
}

test "an unchanged folder is not scanned again; a new, removed, touched or renamed app is" {
    var f: Fixture = try .init("watch");
    defer f.deinit();
    const io = testing.io;
    try f.app("Alpha.app", "Alpha");
    try f.app("Vendor/Beta.app", "Beta");

    var w: Watcher = .init(testing.allocator);
    defer w.deinit();
    try expectList("Alpha,Beta", try f.poll(&w));
    try expectList(null, try f.poll(&w));
    try expectList(null, try f.poll(&w));

    // An app comes and goes, in the folder itself.
    try f.app("Gamma.app", "Gamma");
    try expectList("Alpha,Beta,Gamma", try f.poll(&w));
    try expectList(null, try f.poll(&w));
    try std.Io.Dir.cwd().deleteTree(io, try f.path("Gamma.app"));
    try expectList("Alpha,Beta", try f.poll(&w));
    try expectList(null, try f.poll(&w));

    // And one folder deep.
    try f.app("Vendor/Delta.app", "Delta");
    try expectList("Alpha,Beta,Delta", try f.poll(&w));
    try expectList(null, try f.poll(&w));
    try std.Io.Dir.cwd().deleteTree(io, try f.path("Vendor/Delta.app"));
    try expectList("Alpha,Beta", try f.poll(&w));

    // An update in place touches the bundle: its icon may be another now.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try f.path("Alpha.app/touched"), .data = "" });
    try expectList("Alpha,Beta", try f.poll(&w));
    try expectList(null, try f.poll(&w));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try f.path("Vendor/Beta.app/touched"), .data = "" });
    try expectList("Alpha,Beta", try f.poll(&w));
    try expectList(null, try f.poll(&w));

    // A plist written again, with another name.
    try f.app("Alpha.app", "Aleph");
    try expectList("Aleph,Beta", try f.poll(&w));
    try expectList(null, try f.poll(&w));

    // A bundle that had no plist gets one.
    try std.Io.Dir.cwd().createDirPath(io, try f.path("Late.app/Contents"));
    try expectList("Aleph,Beta", try f.poll(&w));
    try expectList(null, try f.poll(&w));
    try f.app("Late.app", "Late");
    try expectList("Aleph,Beta,Late", try f.poll(&w));

    // A whole vendor folder goes, and the search folder itself.
    try std.Io.Dir.cwd().deleteTree(io, try f.path("Vendor"));
    try expectList("Aleph,Late", try f.poll(&w));
    try expectList(null, try f.poll(&w));
    try std.Io.Dir.cwd().deleteTree(io, f.root);
    try expectList("", try f.poll(&w));
    try expectList(null, try f.poll(&w));
    try std.Io.Dir.cwd().createDirPath(io, f.root);
    try f.app("Back.app", "Back");
    try expectList("Back", try f.poll(&w));
}

test "the reader and Foundation agree on every app of this Mac" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const home: ?[]const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else null;
    const places: Places = try .default(a, home);
    var paths: std.ArrayList([]const u8) = .empty;
    for (places.folders) |folder| try collect(a, io, folder, max_depth, &paths, null);
    try paths.appendSlice(a, places.bundles);

    var file_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer file_arena.deinit();
    var read: usize = 0;
    var native: usize = 0;
    for (paths.items) |path| {
        _ = file_arena.reset(.retain_capacity);
        const fa = file_arena.allocator();
        const info_path = try fa.print("{s}/Contents/Info.plist", .{path});
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, info_path, fa, .limited(max_plist_bytes)) catch continue;
        read += 1;
        const mine = plist.parse(fa, bytes) catch continue;
        native += 1;
        const theirs = try foundationInfo(fa, info_path) orelse {
            std.debug.print("{s}: read here, refused by Foundation\n", .{info_path});
            return error.TestUnexpectedResult;
        };
        errdefer std.debug.print("{s}: the reader and Foundation differ\n", .{info_path});
        try testing.expectEqual(theirs.background_only, mine.background_only);
        inline for (.{ "package_type", "display_name", "name", "identifier", "executable" }) |field| {
            try expectList(@field(theirs, field), @field(mine, field));
        }
    }
    // Every Mac has the system's apps, and the reader reads nearly all there are.
    try testing.expect(read >= 20);
    try testing.expect(native * 10 >= read * 9);
}
