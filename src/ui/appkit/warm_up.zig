//! Work the system does once per process when something is first drawn, done
//! before the first show needs it: the fonts behind the arrows and keys of
//! the footer, ImageIO's readers, and the pictures of the emoji the picker
//! opens with, which the font holds as PNG files.
//!
//! It draws into small bitmaps that are gone afterwards. What stays are the
//! system's own caches: they are for the whole process, so a panel made
//! after an unload finds them too, and the decoded emoji are memory the
//! system may take back.
const std = @import("std");
const objc = @import("../../mac/objc.zig");
const Bitmap = @import("../../mac/bitmap.zig").Bitmap;
const theme = @import("../theme.zig");
const emoji_view = @import("../emoji_view.zig");
const draw = @import("draw.zig");
const footer = @import("footer.zig");
const PaletteView = @import("palette_view.zig").PaletteView;

const width = 640;
const strip_height = theme.header_height + 1;
/// Emoji per step.
const batch = emoji_view.columns;

/// Does the piece `step` of the work, from 0 on, each of a few milliseconds.
/// False after the last one. Main thread, while the palette is hidden.
pub fn warmUp(v: *PaletteView, step: usize) bool {
    const pool = objc.Pool.push();
    defer pool.pop();
    if (step == 0) {
        drawParts(v);
        return true;
    }
    var bitmap = emojiBitmap() orelse return false;
    defer bitmap.deinit();
    var buf: [emoji_view.opening_max][]const u8 = undefined;
    const glyphs = emoji_view.openingGlyphs(&v.p.emoji.prefs, &buf);
    const start = @min((step - 1) * batch, glyphs.len);
    const end = @min(start + batch, glyphs.len);
    drawEmoji(v, &bitmap, glyphs[start..end]);
    return end < glyphs.len;
}

/// The header, the footer and the first rows as they are now, one over the
/// other, in the pixels of the screen: glyphs are kept by their size.
fn drawParts(v: *PaletteView) void {
    const window = objc.msg(?objc.Object, v.root, "window", .{});
    const scale = if (window) |w| objc.msg(objc.CGFloat, w, "backingScaleFactor", .{}) else 2;
    var strip = Bitmap.init(.{ .width = width, .height = strip_height }, scale) orelse return;
    defer strip.deinit();
    strip.begin();
    defer strip.end();
    const all = draw.rect(0, 0, width, strip_height);
    v.header.draw(all);
    v.footer.draw(draw.rect(0, 0, width, footer.height));
    if (v.p.screen() == .hits) v.body.rows.draw(all) else v.body.draw(all);
}

/// A few points wide: the decoder reads all of a picture for some pixels of
/// it. The font has each emoji in several sizes. A layer keeps what is drawn
/// into it as a list and takes the largest for that, whatever its own scale;
/// so does a bitmap this much finer than the grid.
fn emojiBitmap() ?Bitmap {
    const largest = 160.0;
    const side = 4;
    return .init(.{ .width = side, .height = side }, largest / emoji_view.glyph_size);
}

/// Draws each of `glyphs` with its middle in `bitmap`.
fn drawEmoji(v: *PaletteView, bitmap: *const Bitmap, glyphs: []const []const u8) void {
    bitmap.begin();
    defer bitmap.end();
    const c: draw.Canvas = .begin(&v.style, v.root);
    const side = emoji_view.glyph_size;
    const at = draw.rect((bitmap.size.width - side) / 2, (bitmap.size.height - side) / 2, side, side);
    for (glyphs) |glyph| c.emoji(glyph, at, .emoji_32);
}

const testing = std.testing;
const alphaAt = @import("../../mac/bitmap.zig").alphaAt;
const Offscreen = @import("offscreen.zig").Offscreen;
const TestPalette = @import("../palette.zig").TestPalette;

test "warming up ends and leaves the palette as it was" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    var t: TestPalette = undefined;
    try t.init(&.{
        .{ .title = "Arc", .action = .{ .launch_application = "/a" } },
        .{ .title = "Zed", .action = .{ .launch_application = "/z" } },
    });
    defer t.deinit();
    var o: Offscreen = undefined;
    try o.init(testing.allocator, &t.palette);
    defer o.deinit();
    var before = try o.frame();
    defer before.deinit();
    const pool = objc.Pool.push();
    defer pool.pop();
    const context = objc.msg(?objc.Object, objc.class("NSGraphicsContext"), "currentContext", .{});

    o.log.clear();
    var steps: usize = 1;
    while (warmUp(o.view, steps - 1)) steps += 1;
    // The parts, then the emoji: 60 cells and the icons of nine groups.
    try testing.expectEqual(@as(usize, 1 + 6), steps);
    try testing.expect(!warmUp(o.view, steps));
    // The footer, whose keys come from other fonts, and the first row.
    for ([_][]const u8{ "↵ Öffnen", "Arc" }) |want| {
        for (o.log.entries.items) |e| {
            if (std.mem.eql(u8, e.str, want)) break;
        } else return error.NotDrawn;
    }
    try testing.expectEqual(
        context,
        objc.msg(?objc.Object, objc.class("NSGraphicsContext"), "currentContext", .{}),
    );
    try testing.expect(!t.palette.showingEmoji() and !o.reported);
    var after = try o.redraw();
    defer after.deinit();
    try testing.expectEqualSlices(u8, before.data().?, after.data().?);
}

test "an emoji to get ready is drawn, not clipped away" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    var o: Offscreen = undefined;
    try o.init(testing.allocator, &t.palette);
    defer o.deinit();
    const pool = objc.Pool.push();
    defer pool.pop();
    var bitmap = emojiBitmap() orelse return error.NoBitmap;
    defer bitmap.deinit();
    drawEmoji(o.view, &bitmap, &.{"😀"});
    const picture = bitmap.picture() orelse return error.NoPicture;
    defer objc.release(picture);
    const last = objc.msg(objc.NSInteger, picture, "pixelsWide", .{}) - 1;
    for ([_]objc.NSInteger{ 0, last }) |at| try testing.expectEqual(@as(f64, 1), alphaAt(picture, at, at));
}
