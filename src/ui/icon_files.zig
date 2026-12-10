//! The PNG bytes of app icons that are read from the icon cache.
//!
//! The app list names each icon by its file and holds the bytes only for
//! its first rows. A row further down gets them here when it comes on
//! screen: read once, kept for the most recently shown rows (`trim`). So
//! about 170 apps cost a few icons' bytes instead of all of them.
const std = @import("std");
const core = @import("../core.zig");

/// No icon file is larger: a 64 px PNG has a few kilobytes.
const max_bytes = 1 << 20;

/// An icon file's bytes and when a row last asked for them.
const Entry = struct {
    png: []u8,
    used: u64,
};

pub const IconFiles = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// The bytes by file path.
    map: std.array_hash_map.String(Entry) = .empty,
    /// Counts `bytes` calls: the newest entry has the highest `used`.
    clock: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) IconFiles {
        return .{ .gpa = gpa, .io = io };
    }

    pub fn deinit(f: *IconFiles) void {
        for (f.map.keys(), f.map.values()) |k, v| {
            f.gpa.free(k);
            f.gpa.free(v.png);
        }
        f.map.deinit(f.gpa);
        f.* = undefined;
    }

    /// The PNG of `icon`: the bytes it carries, or its file's, read on the
    /// first call and kept. Null when the file cannot be read. The bytes
    /// stay valid until the next `trim`.
    pub fn bytes(f: *IconFiles, icon: core.Icon) ?[]const u8 {
        if (icon.png) |png| return png;
        f.clock += 1;
        if (f.map.getPtr(icon.path)) |e| {
            e.used = f.clock;
            return e.png;
        }
        const png = std.Io.Dir.cwd().readFileAlloc(f.io, icon.path, f.gpa, .limited(max_bytes)) catch return null;
        const key = f.gpa.dupe(u8, icon.path) catch {
            f.gpa.free(png);
            return null;
        };
        f.map.put(f.gpa, key, .{ .png = png, .used = f.clock }) catch {
            f.gpa.free(key);
            f.gpa.free(png);
            return null;
        };
        return png;
    }

    /// Keeps the `keep` most recently asked-for files and frees the rest.
    /// nanoui reads a picture's bytes when it paints the frame, so call this
    /// between frames, never while one is being built.
    pub fn trim(f: *IconFiles, keep: usize) void {
        const n = f.map.count();
        if (n <= keep) return;
        // The `used` stamp of the oldest entry that stays.
        const stamps = f.gpa.alloc(u64, n) catch return;
        defer f.gpa.free(stamps);
        for (f.map.values(), stamps) |v, *st| st.* = v.used;
        std.mem.sort(u64, stamps, {}, std.sort.desc(u64));
        const oldest_kept = if (keep == 0) std.math.maxInt(u64) else stamps[keep - 1];
        var i = n;
        while (i > 0) {
            i -= 1;
            const v = f.map.values()[i];
            if (v.used >= oldest_kept) continue;
            f.gpa.free(f.map.keys()[i]);
            f.gpa.free(v.png);
            f.map.swapRemoveAt(i);
        }
    }

    pub fn count(f: *const IconFiles) usize {
        return f.map.count();
    }
};

const testing = std.testing;

test "icon files are read once, kept by recency and dropped by trim" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dir = try a.print("/tmp/zugriff-iconfiles-{d}", .{std.c.getpid()});
    try std.Io.Dir.cwd().createDirPath(io, dir);
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch {};
    var paths: [4][]const u8 = undefined;
    for (&paths, 0..) |*p, i| {
        p.* = try a.print("{s}/{d}.png", .{ dir, i });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p.*, .data = try a.print("icon {d}", .{i}) });
    }

    var f: IconFiles = .init(testing.allocator, io);
    defer f.deinit();
    // Bytes an icon carries are its own; nothing is read or kept.
    try testing.expectEqualStrings("held", f.bytes(.{ .path = paths[0], .png = "held" }).?);
    try testing.expectEqual(@as(usize, 0), f.count());

    for (paths, 0..) |p, i| try testing.expectEqualStrings(try a.print("icon {d}", .{i}), f.bytes(.{ .path = p }).?);
    try testing.expectEqual(@as(usize, 4), f.count());
    // Kept: the file may change or go, the row keeps its picture.
    try std.Io.Dir.cwd().deleteFile(io, paths[0]);
    try testing.expectEqualStrings("icon 0", f.bytes(.{ .path = paths[0] }).?);

    f.trim(2);
    try testing.expectEqual(@as(usize, 2), f.count());
    try testing.expect(f.map.contains(paths[0]) and f.map.contains(paths[3]));
    f.trim(0);
    try testing.expectEqual(@as(usize, 0), f.count());
    // Read again when asked again; a file that is gone has no bytes.
    try testing.expectEqualStrings("icon 1", f.bytes(.{ .path = paths[1] }).?);
    try testing.expect(f.bytes(.{ .path = paths[0] }) == null);
    try testing.expectEqual(@as(usize, 1), f.count());
}
