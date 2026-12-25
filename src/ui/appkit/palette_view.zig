//! The palette as an AppKit view: header, body or emoji grid, and footer,
//! 640 by 420 points.
//!
//! The view keeps nothing of the palette's state. Whoever changes the
//! palette calls `sync`, which brings the text field, the lists and what is
//! drawn to it; the parts do so themselves after a key or a click.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("../../mac/objc.zig");
const theme = @import("../theme.zig");
const palette = @import("../palette.zig");
const a11y = @import("a11y.zig");
const draw = @import("draw.zig");
const style_mod = @import("style.zig");
const Header = @import("header.zig").Header;
const Body = @import("body_view.zig").Body;
const EmojiGrid = @import("emoji_grid_view.zig").EmojiGrid;
const footer_mod = @import("footer.zig");
const Palette = palette.Palette;

const log = std.log.scoped(.zugriff);

pub const width = 640;
pub const height = 420;
/// What a frame's strings may keep for the next one.
const scratch_kept_bytes = 64 * 1024;

pub const PaletteView = struct {
    gpa: Allocator,
    p: *Palette,
    /// The view that holds the parts. It draws nothing itself, so it costs
    /// no memory of its own.
    root: objc.Object,
    style: style_mod.StyleCache,
    icons: style_mod.IconCache,
    header: Header,
    body: Body,
    emoji: EmojiGrid,
    footer: footer_mod.Footer,
    /// For the strings of one frame's models, see `scratch`.
    arena: std.heap.ArenaAllocator,
    /// Which selection was spoken last, as a hash of its words.
    spoken: u64 = 0,

    /// Shows `p`, which has to outlive the view.
    pub fn create(gpa: Allocator, p: *Palette) Allocator.Error!*PaletteView {
        const v = try gpa.create(PaletteView);
        const pool = objc.Pool.push();
        defer pool.pop();
        const root = objc.msg(objc.Object, objc.msg(objc.Object, rootClass(), "alloc", .{}), "initWithFrame:", .{
            draw.rect(0, 0, width, height),
        });
        v.* = .{
            .gpa = gpa,
            .p = p,
            .root = root,
            .style = .init(),
            .icons = .init(gpa),
            .header = undefined,
            .body = undefined,
            .emoji = undefined,
            .footer = undefined,
            .arena = .init(gpa),
        };
        v.header.init(v);
        v.body.init(v);
        v.emoji.init(v);
        v.footer.init(v, height - footer_mod.height);
        for ([_]objc.Object{ v.header.view, v.body.view, v.emoji.view, v.footer.view }) |part|
            draw.addSubview(root, part);
        v.sync();
        return v;
    }

    pub fn destroy(v: *PaletteView) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        v.header.deinit();
        v.body.deinit();
        v.emoji.deinit();
        v.footer.deinit();
        objc.msg(void, v.root, "removeFromSuperview", .{});
        objc.release(v.root);
        v.icons.deinit();
        v.style.deinit();
        v.arena.deinit();
        const gpa = v.gpa;
        v.* = undefined;
        gpa.destroy(v);
    }

    /// Brings everything on screen to the palette's state.
    pub fn sync(v: *PaletteView) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        // Text typed before the panel had the keyboard is not searched yet.
        _ = v.p.refreshIfStale() catch |e| log.err("Palette: {t}", .{e});
        v.header.sync();
        const picking = v.p.screen() == .emoji;
        draw.setHidden(v.emoji.view, !picking);
        draw.setHidden(v.body.view, picking);
        if (picking) v.emoji.sync() else v.body.sync();
        v.footer.sync();
        v.speakSelection();
    }

    /// Has VoiceOver say the selected row when it is another one.
    fn speakSelection(v: *PaletteView) void {
        const picking = v.p.screen() == .emoji;
        const a = v.scratch();
        const label = (if (picking) v.emoji.selectedLabel(a) else v.body.selectedLabel(a)) orelse "";
        const hash = std.hash.Wyhash.hash(@intFromBool(picking), label);
        if (hash == v.spoken) return;
        v.spoken = hash;
        if (label.len > 0) a11y.announceSelection(if (picking) v.emoji.view else v.body.view, label);
    }

    /// A key equivalent of the panel (`Header.keyEquivalent`).
    pub fn keyEquivalent(v: *PaletteView, event: objc.Object) bool {
        return v.header.keyEquivalent(event);
    }

    /// The panel was hidden: timers end, and only the icons the next show
    /// starts with stay.
    pub fn onClosed(v: *PaletteView) void {
        v.body.closed();
        v.emoji.closed();
        v.header.closed();
        v.icons.trim(style_mod.IconCache.closed_kept);
        v.spoken = 0;
    }

    /// The palette gives back what it can (`Palette.unloaded`).
    pub fn onUnloaded(v: *PaletteView) void {
        v.onClosed();
        v.icons.trim(0);
    }

    /// Memory for the strings of one frame or one answer: the next call
    /// frees them.
    pub fn scratch(v: *PaletteView) Allocator {
        _ = v.arena.reset(.{ .retain_with_limit = scratch_kept_bytes });
        return v.arena.allocator();
    }
};

fn rootClass() objc.Class {
    return objc.defineClass(.{
        .name = "ZugriffPaletteView",
        .superclass = "NSView",
        .methods = &.{.{ .name = "isFlipped", .imp = &draw.yes, .types = "B@:" }},
    });
}

comptime {
    // The parts lie next to each other without a gap.
    const body_view = @import("body_view.zig");
    const used = theme.header_height + 1 + body_view.height + footer_mod.height;
    if (used != height or body_view.width != width) @compileError("the palette's parts do not fill it");
}

const testing = std.testing;
const core = @import("../../core.zig");
const calc_view = @import("../calc_view.zig");
const emoji_view = @import("../emoji_view.zig");
const Offscreen = @import("offscreen.zig").Offscreen;
const TestPalette = palette.TestPalette;

const grid_top = theme.header_height + 1;

/// A palette driven as the panel drives it, for one test.
const Fixture = struct {
    t: TestPalette,
    o: Offscreen,

    fn init(f: *Fixture, titles: []const []const u8) !void {
        if (!objc.isMainThread()) return error.SkipZigTest;
        var items: [24]core.Item = undefined;
        for (titles, items[0..titles.len]) |title, *it|
            it.* = .{ .title = title, .action = .{ .launch_application = title } };
        try f.t.init(items[0..titles.len]);
        errdefer f.t.deinit();
        try f.o.init(testing.allocator, &f.t.palette);
    }

    fn deinit(f: *Fixture) void {
        f.o.deinit();
        f.t.deinit();
        f.* = undefined;
    }

    /// The query is `want`, and the field on screen says so too.
    fn expectQuery(f: *Fixture, want: []const u8) !void {
        try testing.expectEqualStrings(want, f.t.palette.text());
        try testing.expectEqualStrings(want, f.o.fieldText());
    }

    fn expectLaunched(f: *Fixture, want: []const u8) !void {
        const action = f.t.fake.nextActivation() orelse return error.NoActivation;
        try testing.expectEqualStrings(want, action.launch_application);
    }

    fn selection(f: *Fixture) objc.NSRange {
        return objc.msg(objc.NSRange, f.o.view.header.editor, "selectedRange", .{});
    }

    /// The middle of the cell `i` of the grid without a category bar.
    fn cellAt(f: *Fixture, i: usize) draw.Point {
        const r = emoji_view.cellRect(&f.t.palette.emoji, i).?;
        return .{ .x = r.x + r.w / 2, .y = grid_top + r.y + r.h / 2 };
    }
};

test "typing searches, the arrows choose and ↵ opens" {
    var f: Fixture = undefined;
    try f.init(&.{ "Zed", "Zoom", "Zotero" });
    defer f.deinit();
    const o = &f.o;
    o.typeText("zo");
    try f.expectQuery("zo");
    try testing.expectEqual(@as(usize, 2), f.t.palette.resultCount());
    o.key(.down, .{});
    o.key(.enter, .{});
    try f.expectLaunched("Zotero");
    o.chord('p', .{ .ctrl = true });
    o.key(.enter, .{});
    try f.expectLaunched("Zoom");
    // ← and ⌫ are the field's: the caret moves and deletes.
    o.key(.left, .{});
    o.key(.backspace, .{});
    try f.expectQuery("o");
    // ⇥ goes nowhere, the field keeps the keyboard.
    o.key(.tab, .{});
    o.key(.tab, .{ .shift = true });
    try testing.expect(o.view.header.isEditing());
    try testing.expectEqual(@as(usize, 0), f.t.fake.take().len);
}

test "escape closes with every modifier, ⌘Q quits" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    for ([_]palette.Mods{ .{}, .{ .shift = true }, .{ .alt = true }, .{ .cmd = true, .ctrl = true } }) |m| {
        f.o.key(.escape, m);
        const events = f.t.fake.take();
        try testing.expectEqual(@as(usize, 1), events.len);
        try testing.expect(events[0] == .dismiss);
    }
    f.o.chord('q', .{ .cmd = true });
    try testing.expect(f.t.fake.take()[0] == .quit);
}

test "↵ copies a result in the format of its modifier" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    f.o.typeText("(1.299 + 89,90) × 3");
    for ([_]struct { palette.Mods, []const u8 }{
        .{ .{}, "4.166,70" },
        .{ .{ .alt = true }, "4166.70" },
        .{ .{ .shift = true }, "(1.299 + 89,90) × 3 = 4.166,70" },
    }) |case| {
        f.o.key(.enter, case[0]);
        try testing.expectEqualStrings(case[1], f.t.fake.nextCopy().?);
    }
    try f.expectQuery("(1.299 + 89,90) × 3");
    f.o.click(500, 130);
    try testing.expectEqualStrings("4.166,70", f.t.fake.nextCopy().?);
}

test "a colon opens the emoji picker and leaves the field" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    o.typeText(":herz");
    try testing.expect(p.showingEmoji());
    try f.expectQuery("herz");
    // ← and → are the grid's here.
    o.key(.right, .{});
    try testing.expectEqual(@as(usize, 1), p.emoji.selected);
    o.key(.left, .{});
    try testing.expectEqual(@as(usize, 0), p.emoji.selected);
    for (0..4) |_| o.key(.backspace, .{});
    try f.expectQuery("");
    try testing.expect(p.showingEmoji());
    o.key(.right, .{ .alt = true });
    try testing.expect(p.emoji.selected > 1);
    o.key(.backspace, .{});
    try testing.expect(!p.showingEmoji());
    try testing.expect(try o.hasText("Hilfe"));
}

test "a pasted block goes with the first edit of its preview" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    const editor = o.view.header.editor;
    f.t.fake.clipboard = "Hotel 3\r\nTaxi 4\n";
    const nobody: ?objc.Object = null;
    const at_caret: objc.NSRange = .{ .location = std.math.maxInt(objc.NSInteger) };
    for (0..5) |edit| {
        o.chord('v', .{ .cmd = true });
        try f.expectQuery("Hotel 3 ⏎ Taxi 4");
        try testing.expect(p.block != null and p.calc.sheet != null);
        try testing.expect(try o.hasText("2 Zeilen"));
        // An arrow key only moves the caret in the preview.
        o.key(.left, .{});
        try testing.expect(p.block != null);
        const want = switch (edit) {
            0 => typed: {
                o.typeText("7");
                break :typed "7";
            },
            1 => backspace: {
                o.key(.backspace, .{});
                break :backspace "";
            },
            2 => word: {
                objc.msg(void, editor, "deleteWordBackward:", .{nobody});
                break :word "";
            },
            // An input method starts to compose, then finishes.
            3 => composed: {
                const caret: objc.NSRange = .{ .location = 1 };
                const name = "setMarkedText:selectedRange:replacementRange:";
                objc.msg(void, editor, name, .{ objc.nsString("´"), caret, at_caret });
                try testing.expect(p.block == null);
                o.typeText("é");
                break :composed "é";
            },
            // One line at the place of the block.
            else => line: {
                f.t.fake.clipboard = " 5 + 5 \n";
                o.chord('v', .{ .cmd = true });
                break :line "5 + 5";
            },
        };
        try f.expectQuery(want);
        try testing.expect(p.block == null and p.calc.sheet == null);
    }
    try testing.expectEqualStrings("10", calc_view.cardModel(p, f.t.arena.allocator()).?.result);
}

test "one pasted line goes in at the caret" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    f.o.typeText("12");
    f.o.key(.left, .{});
    f.t.fake.clipboard = " * 3 +\n";
    f.o.chord('v', .{ .cmd = true });
    try f.expectQuery("1* 3 +2");
    try testing.expectEqual(objc.NSRange{ .location = 6 }, f.selection());
}

test "a calculation that comes back is selected, typing replaces it" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    // The € is one unit of the field's and three bytes of the query's.
    f.o.typeText("2 € * 3");
    try p.closed(0);
    f.o.view.onClosed();
    try p.prepareShow(1000);
    f.o.view.sync();
    try testing.expectEqual(objc.NSRange{ .length = 7 }, f.selection());
    f.o.typeText("5");
    try f.expectQuery("5");
    f.o.chord('a', .{ .cmd = true });
    try testing.expectEqual(objc.NSRange{ .length = 1 }, f.selection());
}

test "⌘Z takes back what was typed, not what the palette put there" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    f.o.typeText("zed");
    f.o.chord('z', .{ .cmd = true });
    try f.expectQuery("");
    f.o.chord('z', .{ .cmd = true, .shift = true });
    try f.expectQuery("zed");
    try f.t.palette.setQuery("?");
    f.o.view.sync();
    f.o.chord('z', .{ .cmd = true });
    try f.expectQuery("?");
}

test "keys belong to an input method while it composes" {
    var f: Fixture = undefined;
    try f.init(&.{ "Zed", "Zoom" });
    defer f.deinit();
    const header = &f.o.view.header;
    const none: objc.NSRange = .{ .location = std.math.maxInt(objc.NSInteger) };
    const name = "setMarkedText:selectedRange:replacementRange:";
    objc.msg(void, header.editor, name, .{ objc.nsString("ni"), objc.NSRange{ .location = 2 }, none });
    for ([_]objc.SEL{ objc.sel("insertNewline:"), objc.sel("cancelOperation:"), objc.sel("moveDown:") }) |command|
        try testing.expect(!header.command(command));
    try testing.expectEqual(@as(usize, 0), f.t.palette.selected);
    try testing.expectEqual(@as(usize, 0), f.t.fake.take().len);
    f.o.typeText("你");
    try f.expectQuery("你");
    try testing.expect(header.command(objc.sel("cancelOperation:")));
    try testing.expect(f.t.fake.take()[0] == .dismiss);
}

test "a click opens a row, and only where it began" {
    var f: Fixture = undefined;
    try f.init(&.{ "Zed", "Zoom", "Zotero" });
    defer f.deinit();
    const o = &f.o;
    const second = grid_top + 1.5 * theme.row_height;
    o.mouse(.moved, 300, second, .{});
    try testing.expectEqual(@as(?usize, 1), o.view.body.rows.pointer.over);
    o.click(300, second);
    try f.expectLaunched("Zoom");
    o.mouse(.down, 300, second, .{});
    o.mouse(.up, 300, second + theme.row_height, .{});
    o.click(300, second + 2 * theme.row_height);
    try testing.expect(f.t.fake.nextActivation() == null);
    // The hint at the right of the header, then a topic.
    try o.clickText("Hilfe");
    try f.expectQuery("?");
    try o.clickText("Rechnen");
    try f.expectQuery("1.299 € + 19 %");
    // The other reading below the card.
    try o.clickText("246,81 €");
    try testing.expectEqualStrings("246,81 €", f.t.fake.nextCopy().?);
}

test "history and sheet rows copy with a click" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    try p.setQuery("12 * 3");
    try p.closed(0);
    try p.reset();
    o.typeText("=");
    try o.clickText("36");
    try testing.expectEqualStrings("36", f.t.fake.nextCopy().?);
    f.t.fake.clipboard = "Hotel 30\nTaxi 10";
    o.chord('v', .{ .cmd = true });
    try o.clickText("Taxi 10");
    try testing.expectEqualStrings("10", f.t.fake.nextCopy().?);
    try o.clickText("Summe");
    try testing.expectEqualStrings("40", f.t.fake.nextCopy().?);
}

test "the mouse inserts emoji and opens skin tones" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    try p.showEmoji();
    o.typeText("daumen hoch");
    const glyph = p.emoji.cells.items[0].glyph;
    const cell = f.cellAt(0);
    o.click(cell.x, cell.y);
    try testing.expectEqualStrings(glyph, f.t.fake.output()[0].insert);
    // A right-click, or a click with ⌃, opens the tones and closes them.
    o.mouse(.right_down, cell.x, cell.y, .{});
    try testing.expect(p.emoji.tones != null);
    o.mouse(.down, cell.x, cell.y, .{ .ctrl = true });
    try testing.expect(p.emoji.tones == null);
    // So does a long press, whose release is no click.
    o.mouse(.down, cell.x, cell.y, .{});
    o.holdLongEnough();
    try testing.expect(p.emoji.tones != null);
    o.mouse(.up, cell.x, cell.y, .{});
    try testing.expect(p.emoji.tones != null and o.view.emoji.cells.timer == null);
    try testing.expectEqual(@as(usize, 0), f.t.fake.output().len);
    const tone = core.emoji.Tone.fromIndex(3).?;
    const at = emoji_view.toneRect(&p.emoji, tone).?;
    o.click(at.x + 5, grid_top + at.y + 5);
    const toned = core.emoji.get(p.emoji.cells.items[0].emoji).withTone(tone);
    try testing.expectEqualStrings(toned, f.t.fake.output()[0].insert);
}

test "a press that leaves its cell is neither a click nor a long press" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    try p.showEmoji();
    o.typeText("daumen");
    const cell = f.cellAt(0);
    const next = f.cellAt(1);
    o.mouse(.down, cell.x, cell.y, .{});
    o.mouse(.dragged, cell.x + 5, cell.y, .{});
    try testing.expect(o.view.emoji.cells.timer != null);
    o.mouse(.dragged, next.x, next.y, .{});
    try testing.expect(o.view.emoji.cells.timer == null);
    o.mouse(.up, next.x, next.y, .{});
    // Closing in the middle of a press ends it as well.
    o.mouse(.down, cell.x, cell.y, .{});
    o.view.onClosed();
    try testing.expect(o.view.emoji.cells.timer == null and p.emoji.hold == null);
    try testing.expectEqual(@as(usize, 0), f.t.fake.output().len);
    try testing.expect(p.emoji.tones == null);
}

test "categories and the permission question take clicks" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    p.setInsertSupport(.needs_permission);
    try p.showEmoji();
    o.view.sync();
    o.click(12 + 34 + 15, grid_top + 18);
    try testing.expectEqual(p.emoji.sections.items[1].start, p.emoji.selected);
    // The section came to the top of the grid, with its title.
    const title = (try o.findText("Menschen & Körper")).?;
    try testing.expect(title.origin.y < 120);
    o.key(.enter, .{});
    try testing.expect(p.emoji.prompt != null);
    try o.clickText("Nur kopieren");
    try testing.expect(p.emoji.prompt == null);
    try testing.expect(f.t.fake.output()[0] == .copy);
}

test "the lists follow the selection" {
    var titles: [20][]const u8 = undefined;
    for (&titles, 'a'..) |*title, ch| title.* = &[_]u8{@intCast(ch)};
    var f: Fixture = undefined;
    try f.init(&titles);
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    const rows = &o.view.body.rows;
    for (0..12) |_| o.key(.down, .{});
    const view_h = 320;
    try testing.expectEqual(@as(f32, 13 * theme.row_height - view_h), rows.scroller.offset());
    o.key(.up, .{});
    try testing.expectEqual(@as(f32, 13 * theme.row_height - view_h), rows.scroller.offset());
    // A new search starts at the top.
    o.typeText("t");
    try testing.expectEqual(@as(f32, 0), rows.scroller.offset());
    // The history has a title that comes along with its first row.
    try p.reset();
    for (0..10) |i| {
        var buf: [8]u8 = undefined;
        try p.setQuery(try std.mem.print(&buf, "{d} * 3", .{i + 11}));
        try p.closed(0);
    }
    try p.setQuery("=");
    for (0..9) |_| o.key(.down, .{});
    try testing.expectEqual(@as(f32, 23 + 10 * theme.row_height - view_h), rows.scroller.offset());
    for (0..9) |_| o.key(.up, .{});
    try testing.expectEqual(@as(f32, 0), rows.scroller.offset());
}

test "a closed palette keeps a few icons, an unloaded one none" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const v = f.o.view;
    var buf: [8]u8 = undefined;
    for (0..30) |i| _ = try v.icons.add(try std.mem.print(&buf, "/{d}", .{i}), &style_mod.tiny_png);
    v.onClosed();
    try testing.expectEqual(@as(usize, style_mod.IconCache.closed_kept), v.icons.count());
    v.onUnloaded();
    try testing.expectEqual(@as(usize, 0), v.icons.count());
}

test "an icon is decoded once and its file's bytes are dropped" {
    var f: Fixture = undefined;
    try f.init(&.{ "Arc", "Zed" });
    defer f.deinit();
    const p = &f.t.palette;
    const io = testing.io;
    var buf: [64]u8 = undefined;
    const file = try std.mem.print(&buf, "/tmp/zugriff-appkit-icon-{d}.png", .{std.c.getpid()});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = &style_mod.tiny_png });
    defer std.Io.Dir.cwd().deleteFile(io, file) catch {};
    try testing.expect(try f.o.hasText("A") and try f.o.hasText("Z"));
    try testing.expect(try p.setIcon("Zed", .{ .path = file }));
    try testing.expect(!try f.o.hasText("Z"));
    try testing.expectEqual(@as(usize, 1), f.o.view.icons.count());
    try testing.expectEqual(@as(usize, 0), p.icon_files.count());
    // The file may go: the picture stays, and nobody asks for a new one.
    try std.Io.Dir.cwd().deleteFile(io, file);
    try testing.expect(!try f.o.hasText("Z"));
    try testing.expectEqual(@as(usize, 0), f.t.fake.take().len);
}

/// The labels of what assistive apps find in `view`, and the selected one.
fn expectAccessible(view: objc.Object, want: []const []const u8, selected: ?usize) !void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const children = objc.msg(objc.Object, view, "accessibilityChildren", .{});
    try testing.expectEqual(want.len, objc.msg(objc.NSUInteger, children, "count", .{}));
    for (want, 0..) |label, i| {
        const child = objc.msg(objc.Object, children, "objectAtIndex:", .{i});
        try testing.expectEqualStrings(
            label,
            objc.fromNSString(objc.msg(?objc.Object, child, "accessibilityLabel", .{})),
        );
        try testing.expectEqual(selected == i, objc.msg(objc.BOOL, child, "isAccessibilitySelected", .{}));
    }
}

test "assistive apps find the rows, the cells and what is selected" {
    var f: Fixture = undefined;
    try f.init(&.{ "Zed", "Zoom" });
    defer f.deinit();
    const p = &f.t.palette;
    const v = f.o.view;
    const a = f.t.arena.allocator();
    f.o.key(.down, .{});
    try expectAccessible(v.body.rows.view, &.{ "Zed", "Zoom" }, 1);
    try testing.expectEqualStrings("Zoom", v.body.selectedLabel(a).?);
    f.o.typeText("12 * 3");
    try expectAccessible(v.body.view, &.{"12 × 3, 36, Ergebnis"}, 0);
    try testing.expectEqualStrings("12 × 3, 36, Ergebnis", v.body.selectedLabel(a).?);
    try p.showEmoji();
    f.o.view.sync();
    f.o.typeText("daumen hoch");
    try expectAccessible(v.emoji.cells.view, &.{"Daumen hoch"}, 0);
    f.o.key(.tab, .{});
    try testing.expectEqualStrings("👍", v.emoji.selectedLabel(a).?);
    // The field is called what it asks for.
    const label = objc.msg(?objc.Object, v.header.field, "accessibilityLabel", .{});
    try testing.expectEqualStrings(p.placeholder, objc.fromNSString(label));
}
