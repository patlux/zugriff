//! What the first show and the first emoji picker would otherwise wait for,
//! done before: the hidden panel draws itself, for which the system loads its
//! readers of pictures, and the emoji the picker opens with are read and
//! scaled.
//!
//! The first show finds the pictures of the panel, unless the system took
//! their memory (`PaletteView.sparePictures`), and the first picker its emoji
//! (`EmojiCache`). A panel made after an unload is spared what the system
//! keeps for the whole process.
const std = @import("std");
const objc = @import("../../mac/objc.zig");
const emoji_view = @import("../emoji_view.zig");
const PaletteView = @import("palette_view.zig").PaletteView;

/// Emoji per step.
const batch = emoji_view.columns;

/// Does the piece `step` of the work, from 0 on, each of a few milliseconds.
/// False after the last one. Main thread, while the palette is hidden.
pub fn warmUp(v: *PaletteView, step: usize) bool {
    const pool = objc.Pool.push();
    defer pool.pop();
    if (step > 0) return readyEmoji(v, step - 1);
    v.sync();
    objc.msg(void, objc.class("CATransaction"), "flush", .{});
    v.sparePictures();
    return true;
}

/// Gets the emoji of row `row` ready, after the last one those around the
/// grid. False then.
fn readyEmoji(v: *PaletteView, row: usize) bool {
    // They are kept by their size: it takes the pixels of the screen.
    const window = objc.msg(?objc.Object, v.root, "window", .{}) orelse return false;
    const scale = objc.msg(objc.CGFloat, window, "backingScaleFactor", .{});
    const tiles = &v.emoji_tiles;
    var buf: [emoji_view.opening_max][]const u8 = undefined;
    const glyphs = emoji_view.openingGlyphs(&v.p.emoji.prefs, &buf);
    const start = row * batch;
    if (start < glyphs.cells.len) {
        const end = @min(start + batch, glyphs.cells.len);
        for (glyphs.cells[start..end]) |glyph| _ = tiles.get(&v.style, glyph, .emoji_32, scale);
        return true;
    }
    for (glyphs.icons) |glyph| _ = tiles.get(&v.style, glyph, .emoji_18, scale);
    // The footer names the first one.
    _ = tiles.get(&v.style, glyphs.cells[0], .emoji_16, scale);
    return false;
}

const testing = std.testing;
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

    o.forget();
    var steps: usize = 1;
    while (warmUp(o.view, steps - 1)) steps += 1;
    // What the first show draws, the emoji of 60 cells and the icons of nine groups.
    try testing.expectEqual(@as(usize, 1 + 5 + 1), steps);
    try testing.expect(!warmUp(o.view, steps));
    // The footer, whose keys come from other fonts, and all rows.
    for ([_][]const u8{ "↵ Öffnen", "Arc", "Zed" }) |want| {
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

test "the first emoji picker draws no emoji anew" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    var o: Offscreen = undefined;
    try o.init(testing.allocator, &t.palette);
    defer o.deinit();
    var step: usize = 0;
    while (warmUp(o.view, step)) step += 1;
    const ready = o.view.emoji_tiles.count();
    try t.palette.showEmoji();
    o.view.sync();
    objc.msg(void, objc.class("CATransaction"), "flush", .{});
    try testing.expect(o.view.emoji.picture != null);
    try testing.expectEqual(ready, o.view.emoji_tiles.count());
}
