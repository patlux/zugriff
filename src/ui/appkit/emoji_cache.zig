//! The emoji as small pictures in the pixels of the screen, each drawn once.
//!
//! The font holds an emoji as PNG files in a few sizes. CoreGraphics keeps
//! what it read of them, but scales it and converts its colours anew each
//! time one is drawn, which is most of what drawing a grid of them takes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("../../mac/objc.zig");
const bitmap_mod = @import("../../mac/bitmap.zig");
const style = @import("style.zig");
const Image = bitmap_mod.Image;

/// Around an emoji, in points: some reach a little out of their line.
const margin = 1;

pub const Tile = struct {
    image: Image,
    /// In points.
    size: objc.CGSize,
    /// From the top of the tile to the emoji's baseline.
    baseline: f64,
};

pub const EmojiCache = struct {
    /// At most `max` stay, trimmed to `kept`: more than the grid shows at
    /// once, and a few screens of scrolling.
    pub const max = 256;
    pub const kept = 160;

    const Entry = struct { tile: Tile, used: u64 };

    const NewestFirst = struct {
        entries: []const Entry,

        pub fn lessThan(order: NewestFirst, a: usize, b: usize) bool {
            return order.entries[a].used > order.entries[b].used;
        }
    };

    gpa: Allocator,
    /// By a hash of the emoji, its font and the pixels of a point.
    map: std.array_hash_map.Auto(u64, Entry) = .empty,
    clock: u64 = 0,

    pub fn init(gpa: Allocator) EmojiCache {
        return .{ .gpa = gpa };
    }

    pub fn deinit(c: *EmojiCache) void {
        c.trim(0);
        c.map.deinit(c.gpa);
        c.* = undefined;
    }

    pub fn count(c: *const EmojiCache) usize {
        return c.map.count();
    }

    /// The picture of `glyph` for `scale` pixels per point. It is valid until
    /// the next call; null without memory.
    pub fn get(c: *EmojiCache, s: *style.StyleCache, glyph: []const u8, font: style.Font, scale: f64) ?Tile {
        var hash: std.hash.Wyhash = .init(@backingInt(font));
        hash.update(std.mem.asBytes(&scale));
        hash.update(glyph);
        const key = hash.final();
        c.clock += 1;
        if (c.map.getPtr(key)) |known| {
            known.used = c.clock;
            return known.tile;
        }
        if (c.map.count() >= max) c.trim(kept);
        c.map.ensureUnusedCapacity(c.gpa, 1) catch return null;
        const tile = draw(s, glyph, font, scale) orelse return null;
        c.map.putAssumeCapacityNoClobber(key, .{ .tile = tile, .used = c.clock });
        return tile;
    }

    /// Keeps the `keep` most recently drawn ones.
    pub fn trim(c: *EmojiCache, keep: usize) void {
        if (c.map.count() <= keep) return;
        c.map.sort(NewestFirst{ .entries = c.map.values() });
        while (c.map.count() > keep) bitmap_mod.releaseImage(c.map.pop().?.value.tile.image);
    }

    fn draw(s: *style.StyleCache, glyph: []const u8, font: style.Font, scale: f64) ?Tile {
        const pool = objc.Pool.push();
        defer pool.pop();
        const face = s.face(font);
        const size: objc.CGSize = .{
            .width = s.textWidth(glyph, font) + 2 * margin,
            .height = @ceil(face.ascent + face.descent) + 2 * margin,
        };
        const baseline = margin + @ceil(face.ascent * scale) / scale;
        var bitmap = bitmap_mod.Bitmap.init(size, scale) orelse return null;
        defer bitmap.deinit();
        bitmap.begin();
        const at: objc.CGRect = .{
            .origin = .{ .x = margin, .y = baseline },
            .size = .{ .width = size.width - 2 * margin, .height = 0 },
        };
        s.drawLine(glyph, at, font, .text, .center);
        bitmap.end();
        const image = bitmap.image() orelse return null;
        return .{ .image = image, .size = size, .baseline = baseline };
    }
};

const testing = std.testing;

test "an emoji is drawn once for each size and scale" {
    var s: style.StyleCache = .init();
    defer s.deinit();
    var c: EmojiCache = .init(testing.allocator);
    defer c.deinit();
    const first = c.get(&s, "😀", .emoji_32, 2).?;
    try testing.expectEqual(first.image, c.get(&s, "😀", .emoji_32, 2).?.image);
    try testing.expect(first.size.width > 25 and first.baseline < first.size.height);
    try testing.expect(c.get(&s, "😀", .emoji_32, 1).?.image != first.image);
    try testing.expect(c.get(&s, "😀", .emoji_18, 2).?.image != first.image);
    try testing.expect(c.get(&s, "🤖", .emoji_32, 2).?.image != first.image);
    try testing.expectEqual(@as(usize, 4), c.count());
}

test "a full cache keeps the emoji drawn last" {
    var s: style.StyleCache = .init();
    defer s.deinit();
    var c: EmojiCache = .init(testing.allocator);
    defer c.deinit();
    var buf: [8]u8 = undefined;
    for (0..EmojiCache.max + 1) |i|
        _ = c.get(&s, try std.mem.print(&buf, "{d}", .{i}), .emoji_16, 1).?;
    try testing.expectEqual(@as(usize, EmojiCache.kept + 1), c.count());
    const clock = c.clock;
    // The one before the last is still there: asking for it draws nothing new.
    _ = c.get(&s, try std.mem.print(&buf, "{d}", .{EmojiCache.max - 1}), .emoji_16, 1).?;
    try testing.expectEqual(clock + 1, c.clock);
    try testing.expectEqual(@as(usize, EmojiCache.kept + 1), c.count());
}
