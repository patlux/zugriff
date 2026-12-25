//! The emoji grid with the mouse: a click inserts, a right-click or a long
//! press opens the skin tones. Driven offscreen (`appkit/offscreen.zig`).
const std = @import("std");
const testing = std.testing;
const core = @import("../core.zig");
const objc = @import("../mac/objc.zig");
const theme = @import("theme.zig");
const emoji_view = @import("emoji_view.zig");
const tests_palette = @import("tests_palette.zig");
const Harness = tests_palette.Harness;

/// The emoji picker searched for `query`.
fn openPicker(h: *Harness, query: []const u8) !void {
    try h.palette.showEmoji();
    h.sync();
    h.typeText(query);
}

/// The middle of the grid's first cell. Searched, the grid has no category
/// bar above it.
fn firstCell(h: *Harness) !objc.CGPoint {
    try testing.expectEqual(@as(usize, 0), h.palette.emoji.sections.items.len);
    const r = emoji_view.cellRect(&h.palette.emoji, 0) orelse return error.NoCell;
    return .{ .x = r.x + r.w / 2, .y = theme.header_height + 1 + r.y + r.h / 2 };
}

fn firstGlyph(h: *Harness) []const u8 {
    return h.palette.emoji.cells.items[0].glyph;
}

/// The clock of `NSTimer`.
fn secondsNow() f64 {
    return objc.msg(f64, objc.class("NSDate"), "timeIntervalSinceReferenceDate", .{});
}

fn expectInserted(h: *Harness, glyph: []const u8) !void {
    const out = h.fake.output();
    try testing.expectEqual(@as(usize, 1), out.len);
    try testing.expectEqualStrings(glyph, out[0].insert);
}

test "a click on a cell inserts the emoji" {
    var h: Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    try openPicker(&h, "daumen hoch");
    const at = try firstCell(&h);
    h.o.click(at.x, at.y);
    try expectInserted(&h, firstGlyph(&h));
    try testing.expect(h.palette.emoji.tones == null);
}

test "a right-click opens the skin tones and closes them again" {
    var h: Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    try openPicker(&h, "daumen hoch");
    try testing.expect(core.emoji.get(h.palette.emoji.cells.items[0].emoji).hasTones());
    const at = try firstCell(&h);
    h.o.mouse(.right_down, at.x, at.y, .{});
    try testing.expect(h.palette.emoji.tones != null);
    try testing.expectEqual(@as(usize, 0), h.palette.emoji.selected);
    try testing.expectEqual(@as(usize, 0), h.fake.output().len);
    h.o.mouse(.right_down, at.x, at.y, .{});
    try testing.expect(h.palette.emoji.tones == null);
    try testing.expectEqual(@as(usize, 0), h.fake.output().len);
}

test "a long press opens the skin tones without inserting" {
    var h: Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    try openPicker(&h, "daumen hoch");
    const at = try firstCell(&h);
    const pressed = secondsNow();
    h.o.mouse(.down, at.x, at.y, .{});
    try testing.expect(h.palette.emoji.tones == null);
    const timer = h.o.view.emoji.cells.timer orelse return error.NoTimer;
    const due = objc.msg(objc.Object, timer, "fireDate", .{});
    const due_s = objc.msg(f64, due, "timeIntervalSinceReferenceDate", .{});
    try testing.expect(due_s >= pressed + emoji_view.long_press_delay);
    h.o.holdLongEnough();
    try testing.expect(h.palette.emoji.tones != null);
    h.o.mouse(.up, at.x, at.y, .{});
    try testing.expect(h.palette.emoji.tones != null);
    try testing.expectEqual(@as(usize, 0), h.fake.output().len);
    // The next click is a click again.
    h.o.click(at.x, at.y);
    try expectInserted(&h, firstGlyph(&h));
}

test "a long press on an emoji without skin tones inserts on release" {
    var h: Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    try openPicker(&h, "herz");
    try testing.expect(!core.emoji.get(h.palette.emoji.cells.items[0].emoji).hasTones());
    const at = try firstCell(&h);
    h.o.mouse(.down, at.x, at.y, .{});
    h.o.holdLongEnough();
    try testing.expect(h.palette.emoji.tones == null);
    try testing.expectEqual(@as(usize, 0), h.fake.beeps);
    h.o.mouse(.up, at.x, at.y, .{});
    try expectInserted(&h, firstGlyph(&h));
}

test "a right-click on an emoji without skin tones only selects it" {
    var h: Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    try openPicker(&h, "herz");
    const at = try firstCell(&h);
    h.o.mouse(.right_down, at.x, at.y, .{});
    try testing.expect(h.palette.emoji.tones == null);
    try testing.expectEqual(@as(usize, 1), h.fake.beeps);
    try testing.expectEqual(@as(usize, 0), h.fake.output().len);
}

fn has(glyphs: []const []const u8, glyph: []const u8) bool {
    return for (glyphs) |g| {
        if (std.mem.eql(u8, g, glyph)) break true;
    } else false;
}

test "the glyphs to get ready are those the picker opens with" {
    var h: Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    var used: core.emoji.Prefs = .{ .tone = core.emoji.Tone.fromIndex(3).? };
    for ([_][]const u8{ "🚀", "❤️", "👋🏽" }) |glyph| used.record(glyph);
    for ([_]core.emoji.Prefs{ .{}, used }) |prefs| {
        try h.palette.setEmojiPrefs(prefs);
        try openPicker(&h, "");
        const k = &h.palette.emoji;
        var buf: [emoji_view.opening_max][]const u8 = undefined;
        const glyphs = emoji_view.openingGlyphs(&k.prefs, &buf);
        const in_view = objc.msg(objc.CGRect, h.o.view.emoji.cells.view, "visibleRect", .{});
        var seen: usize = 0;
        for (k.cells.items, 0..) |cell, i| {
            if (emoji_view.cellRect(k, i).?.y >= in_view.size.height) break;
            try testing.expect(has(glyphs.cells, cell.glyph));
            seen += 1;
        }
        try testing.expect(seen > 3 * emoji_view.columns);
        for (k.sections.items) |s| try testing.expect(has(glyphs.icons, s.section.icon()));
    }
}
