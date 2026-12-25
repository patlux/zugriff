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
const texts = @import("../texts.zig");
const a11y = @import("a11y.zig");
const draw = @import("draw.zig");
const style_mod = @import("style.zig");
const EmojiCache = @import("emoji_cache.zig").EmojiCache;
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
    /// The view that holds the parts. It gives them their background, as a
    /// colour of its layer: that takes no memory and no time to draw.
    root: objc.Object,
    style: style_mod.StyleCache,
    icons: style_mod.IconCache,
    emoji_tiles: EmojiCache,
    header: Header,
    body: Body,
    emoji: EmojiGrid,
    footer: footer_mod.Footer,
    /// For the strings of one frame's models, see `scratch`.
    arena: std.heap.ArenaAllocator,
    /// What was spoken last (`speakSelection`), as a hash of its words.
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
            .emoji_tiles = .init(gpa),
            .header = undefined,
            .body = undefined,
            .emoji = undefined,
            .footer = undefined,
            .arena = .init(gpa),
        };
        objc.setZig(root, v);
        v.header.init(v);
        v.body.init(v);
        v.emoji.init(v);
        v.footer.init(v, height - footer_mod.height);
        for (v.parts()) |part| draw.addSubview(root, part);
        v.sync();
        return v;
    }

    fn parts(v: *const PaletteView) [4]objc.Object {
        return .{ v.header.view, v.body.view, v.emoji.view, v.footer.view };
    }

    pub fn destroy(v: *PaletteView) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        // The window server may hold on to the pictures of a closed window.
        for (v.parts()) |part| draw.markPicture(part, .gone);
        v.header.deinit();
        v.body.deinit();
        v.emoji.deinit();
        v.footer.deinit();
        objc.setZig(v.root, null);
        objc.msg(void, v.root, "removeFromSuperview", .{});
        objc.release(v.root);
        v.icons.deinit();
        v.emoji_tiles.deinit();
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
        draw.markPicture(if (picking) v.body.view else v.emoji.view, .spare);
        if (picking) v.emoji.sync() else v.body.sync();
        v.footer.sync();
        v.speakSelection(false);
    }

    /// For a panel that just came to the front: what lies under the pointer
    /// has its look in the first picture already. AppKit says it later.
    pub fn findPointer(v: *PaletteView) void {
        if (v.p.screen() == .emoji) v.emoji.findPointer() else v.body.findPointer();
    }

    /// Has VoiceOver say the selected row, or what stands in place of the
    /// rows, when it is something else than the last time. A hidden panel
    /// says nothing, which counts as not spoken: the panel asks again once
    /// it is on screen. That `initial` one waits for the search field, which
    /// VoiceOver names when it gets the keyboard; later ones do not wait.
    pub fn speakSelection(v: *PaletteView, initial: bool) void {
        const picking = v.p.screen() == .emoji;
        const a = v.scratch();
        const label = (if (picking) v.emoji.selectedLabel(a) else v.body.selectedLabel(a)) orelse "";
        const hash = std.hash.Wyhash.hash(@intFromBool(picking), label);
        if (hash == v.spoken) return;
        const holder = if (picking) v.emoji.selectionHolder() else v.body.selectionHolder();
        if (label.len == 0 or a11y.announceSelection(holder, label, if (initial) .medium else .high))
            v.spoken = hash;
    }

    /// A key equivalent of the panel (`Header.keyEquivalent`).
    pub fn keyEquivalent(v: *PaletteView, event: objc.Object) bool {
        return v.header.keyEquivalent(event);
    }

    /// The panel was hidden: timers end, and only the icons the next show
    /// starts with stay.
    pub fn onClosed(v: *PaletteView) void {
        v.sparePictures();
        v.body.closed();
        v.emoji.closed();
        v.header.closed();
        v.icons.trim(style_mod.IconCache.closed_kept);
        v.emoji_tiles.trim(EmojiCache.kept);
        v.spoken = 0;
    }

    /// For a panel nobody sees: the system may take the memory of its
    /// pictures. What is gone is drawn again with the next show.
    pub fn sparePictures(v: *PaletteView) void {
        for (v.parts()) |part| draw.markPicture(part, .spare);
    }

    /// The palette gives back what it can (`Palette.unloaded`).
    pub fn onUnloaded(v: *PaletteView) void {
        v.onClosed();
        v.icons.trim(0);
        v.emoji_tiles.trim(0);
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
        .methods = &.{
            .{ .name = "isFlipped", .imp = &draw.yes, .types = "B@:" },
            .{ .name = "wantsUpdateLayer", .imp = &draw.yes, .types = "B@:" },
            .{ .name = "updateLayer", .imp = &setBackground, .types = "v@:" },
            .{ .name = "drawRect:", .imp = &drawBackground, .types = "v@:{CGRect={CGPoint=dd}{CGSize=dd}}" },
        },
    });
}

fn setBackground(self: objc.Object, _: objc.SEL) callconv(.c) void {
    const v = objc.getZig(PaletteView, self) orelse return;
    const layer = objc.msg(?objc.Object, self, "layer", .{}) orelse return;
    const color = objc.msg(objc.Object, v.style.color(.background), "CGColor", .{});
    objc.msg(void, layer, "setBackgroundColor:", .{color});
}

/// The same where there is no layer: in a picture for the tests.
fn drawBackground(self: objc.Object, _: objc.SEL, dirty: draw.Rect) callconv(.c) void {
    const v = objc.getZig(PaletteView, self) orelse return;
    draw.Canvas.begin(v, self).fill(dirty, .background);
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
const offscreen = @import("offscreen.zig");
const Offscreen = offscreen.Offscreen;
const Picture = offscreen.Picture;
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

    fn moveCaret(f: *Fixture, to: objc.NSUInteger) void {
        objc.msg(void, f.o.view.header.editor, "setSelectedRange:", .{objc.NSRange{ .location = to }});
    }

    /// What an input method has composed so far, in place of the selection.
    fn compose(f: *Fixture, str: []const u8) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        const caret: objc.NSRange = .{ .location = objc.utf16Len(str) };
        const nowhere: objc.NSRange = .{ .location = std.math.maxInt(objc.NSInteger) };
        const name = "setMarkedText:selectedRange:replacementRange:";
        objc.msg(void, f.o.view.header.editor, name, .{ objc.nsString(str), caret, nowhere });
    }

    fn isComposing(f: *Fixture) bool {
        return objc.msg(objc.BOOL, f.o.view.header.editor, "hasMarkedText", .{});
    }

    /// What VoiceOver says now.
    fn selectedLabel(f: *Fixture) []const u8 {
        const v = f.o.view;
        const a = f.t.arena.allocator();
        return (if (f.t.palette.screen() == .emoji) v.emoji.selectedLabel(a) else v.body.selectedLabel(a)) orelse "";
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

/// The header as the next frame draws it. The caller frees it.
fn headerPixels(f: *Fixture) ![]u8 {
    var picture = try f.o.frame();
    defer picture.deinit();
    const bytes = picture.data() orelse return error.NoBitmap;
    const rows = theme.header_height * offscreen.scale;
    const copy = try testing.allocator.dupe(u8, bytes[0 .. rows * offscreen.pixels_wide * 4]);
    return copy;
}

test "the field being edited asks for what its screen searches" {
    var f: Fixture = undefined;
    try f.init(&.{"Zed"});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    o.panel.prepare();
    // Nothing was typed yet.
    const asks_apps = try headerPixels(&f);
    defer testing.allocator.free(asks_apps);
    try p.showEmoji();
    const asks_emoji = try headerPixels(&f);
    defer testing.allocator.free(asks_emoji);
    try testing.expect(!std.mem.eql(u8, asks_apps, asks_emoji));

    const Way = enum { shown_over_text, colon, query_over_text };
    for (std.enums.values(Way)) |way| {
        try p.reset();
        o.view.sync();
        const back = try headerPixels(&f);
        defer testing.allocator.free(back);
        try testing.expectEqualSlices(u8, asks_apps, back);
        switch (way) {
            // The emoji hot key while the last search is still in the field.
            .shown_over_text => {
                o.typeText("zed");
                try p.showEmoji();
            },
            .colon => o.typeText(":"),
            // The text of the new screen hides its placeholder until it goes.
            .query_over_text => {
                try p.setQuery(":herz");
                o.view.sync();
                try f.expectQuery("herz");
                for (0..4) |_| o.key(.backspace, .{});
            },
        }
        o.view.sync();
        try f.expectQuery("");
        try testing.expect(p.showingEmoji() and o.view.header.isEditing());
        const now = try headerPixels(&f);
        defer testing.allocator.free(now);
        try testing.expectEqualSlices(u8, asks_emoji, now);
    }
    // What was deleted can still be taken back.
    o.chord('z', .{ .cmd = true });
    try f.expectQuery("herz");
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

test "an input method over a pasted block takes its sheet off the screen" {
    var f: Fixture = undefined;
    try f.init(&.{ "Arc", "Zed" });
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    f.t.fake.clipboard = "Hotel 3\nTaxi 4";
    o.chord('v', .{ .cmd = true });
    try testing.expect(try o.hasText("Hotel 3"));
    f.compose("´");
    try testing.expect(p.block == null and p.calc.sheet == null);
    try testing.expect(f.isComposing());
    try testing.expectEqualStrings("´", o.fieldText());
    // Drawn as it is: the lines were the block's memory, and the apps are
    // back in their place.
    var picture = try o.redraw();
    picture.deinit();
    var body = false;
    var footer = false;
    for (o.log.entries.items) |e| {
        body = body or std.mem.eql(u8, e.str, "Zed");
        footer = footer or std.mem.eql(u8, e.str, "2 Apps");
        try testing.expect(std.unicode.utf8ValidateSlice(e.str));
        for ([_][]const u8{ "Hotel 3", "Taxi 4", "2 Zeilen", "Summe" }) |gone|
            try testing.expect(!std.mem.eql(u8, e.str, gone));
    }
    try testing.expect(body and footer);
    // Composing nothing after all leaves nothing to copy.
    f.compose("");
    try f.expectQuery("");
    o.key(.enter, .{ .shift = true });
    try testing.expect(f.t.fake.nextCopy() == null);
}

test "⌦, ⌫ and ⌘⌫ drop a pasted block wherever the caret is" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    f.t.fake.clipboard = "Hotel 3\nTaxi 4";
    const preview = "Hotel 3 ⏎ Taxi 4";
    for ([_]struct { palette.Key, palette.Mods }{
        .{ .delete, .{} },
        .{ .backspace, .{} },
        .{ .backspace, .{ .cmd = true } },
    }) |pressed| for ([_]objc.NSUInteger{ 0, 5, objc.utf16Len(preview) }) |caret| {
        o.chord('v', .{ .cmd = true });
        try f.expectQuery(preview);
        f.moveCaret(caret);
        o.key(pressed[0], pressed[1]);
        try f.expectQuery("");
        try testing.expect(p.block == null and p.calc.sheet == null);
    };
    // Any other text is the field's to edit.
    o.typeText("zed");
    o.key(.delete, .{});
    try f.expectQuery("zed");
    f.moveCaret(0);
    o.key(.backspace, .{});
    try f.expectQuery("zed");
    o.key(.delete, .{});
    try f.expectQuery("ed");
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

test "a composition that is given up leaves field and search together" {
    var f: Fixture = undefined;
    try f.init(&.{ "Arc", "Zed" });
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    o.typeText("zed");
    o.chord('a', .{ .cmd = true });
    f.compose("´");
    try testing.expectEqualStrings("´", o.fieldText());
    const shown = p.query.generation;
    f.compose("");
    try testing.expect(!f.isComposing());
    try f.expectQuery("");
    // The user did that, not the palette: the field keeps what it has.
    try testing.expectEqual(shown, p.query.generation);
    try testing.expectEqual(@as(usize, 2), p.resultCount());
    o.key(.enter, .{});
    try f.expectLaunched("Arc");
    // A selected calculation is not what ↵ copies any more.
    o.typeText("12 * 3");
    o.chord('a', .{ .cmd = true });
    f.compose("´");
    f.compose("");
    o.key(.enter, .{});
    try testing.expect(f.t.fake.nextCopy() == null);
    // Text that stays when composing ends is the query.
    o.typeText("zed");
    o.chord('a', .{ .cmd = true });
    f.compose("´");
    objc.msg(void, o.view.header.editor, "unmarkText", .{});
    try f.expectQuery("´");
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

test "a held cell that is scrolled away is not inserted" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    try p.showEmoji();
    o.view.sync();
    const cells = &o.view.emoji.cells;
    const first = f.cellAt(0);
    const y = first.y + emoji_view.category_bar_height + 1;
    o.mouse(.down, first.x, y, .{});
    try testing.expect(cells.timer != null and p.emoji.hold != null);
    objc.msg(void, cells.scroller.clip, "scrollToPoint:", .{draw.Point{ .x = 0, .y = 88 }});
    try testing.expect(cells.timer == null and p.emoji.hold == null);
    o.mouse(.up, first.x, y, .{});
    try testing.expectEqual(@as(usize, 0), f.t.fake.output().len);
    // The next press is one again.
    o.click(first.x, y);
    try testing.expectEqual(@as(usize, 1), f.t.fake.output().len);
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
    // A sheet's lines lie between two spaces and above the total.
    const lines: [20][2]u8 = @splat("1\n".*);
    f.t.fake.clipboard = std.mem.sliceAsBytes(&lines);
    o.chord('v', .{ .cmd = true });
    const lines_h = view_h - calc_view.sheet_total_height - 1;
    const space = calc_view.sheet_padding_y;
    o.key(.up, .{});
    const end = 20 * calc_view.sheet_row_height + 2 * space;
    try testing.expectEqual(end - lines_h, rows.scroller.offset());
    for (0..19) |_| o.key(.up, .{});
    try testing.expectEqual(@as(f32, 0), rows.scroller.offset());
    for (0..10) |_| o.key(.down, .{});
    // The whole row is in view, not all but the space above the first.
    try testing.expectEqual(space + 11 * calc_view.sheet_row_height - lines_h, rows.scroller.offset());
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

/// The picture a part's layer has.
fn contentsOf(view: objc.Object) ?objc.Object {
    const layer = objc.msg(?objc.Object, view, "layer", .{}) orelse return null;
    return objc.msg(?objc.Object, layer, "contents", .{});
}

/// As AppKit does before the next frame.
fn display(f: *Fixture) void {
    f.o.view.sync();
    objc.msg(void, objc.class("CATransaction"), "flush", .{});
}

test "a part gets a new picture only when it looks different" {
    var f: Fixture = undefined;
    try f.init(&.{ "Arc", "Zed" });
    defer f.deinit();
    const pool = objc.Pool.push();
    defer pool.pop();
    const v = f.o.view;
    display(&f);
    const body = contentsOf(v.body.view) orelse return error.NoPicture;
    const footer = contentsOf(v.footer.view) orelse return error.NoPicture;
    display(&f);
    try testing.expectEqual(body, contentsOf(v.body.view).?);
    f.o.key(.down, .{});
    display(&f);
    const moved = contentsOf(v.body.view).?;
    try testing.expect(moved != body);
    try testing.expectEqual(footer, contentsOf(v.footer.view).?);
    // The list that scrolls and the root have none of their own.
    try testing.expect(contentsOf(v.body.rows.view) == null and contentsOf(v.root) == null);
    // The hidden picker is drawn when it comes, and the rows stay as they were.
    try testing.expect(contentsOf(v.emoji.view) == null);
    try f.t.palette.showEmoji();
    display(&f);
    try testing.expect(contentsOf(v.emoji.view) != null);
    try testing.expectEqual(moved, contentsOf(v.body.view).?);
}

test "a picture the system took is drawn again" {
    var f: Fixture = undefined;
    try f.init(&.{ "Arc", "Zed" });
    defer f.deinit();
    const pool = objc.Pool.push();
    defer pool.pop();
    const v = f.o.view;
    display(&f);
    const body = contentsOf(v.body.view).?;
    v.onClosed();
    display(&f);
    try testing.expectEqual(body, contentsOf(v.body.view).?);
    v.onClosed();
    draw.markPicture(v.body.view, .gone);
    display(&f);
    try testing.expect(contentsOf(v.body.view).? != body);
    var before = try f.o.frame();
    defer before.deinit();
    v.onClosed();
    for (v.parts()) |part| draw.markPicture(part, .gone);
    display(&f);
    var after = try Picture.of(v);
    defer after.deinit();
    try testing.expectEqualSlices(u8, before.data().?, after.data().?);
}

/// The pixels of the frame below the header.
fn belowHeader(p: Picture) []const u8 {
    return p.data().?[theme.header_height * offscreen.scale * offscreen.pixels_wide * 4 ..];
}

test "the layers show what the views draw without them, also scrolled" {
    var titles: [20][]const u8 = undefined;
    for (&titles, 'a'..) |*title, ch| title.* = &[_]u8{@intCast(ch)};
    var f: Fixture = undefined;
    try f.init(&titles);
    defer f.deinit();
    const p = &f.t.palette;
    for ([_][]const u8{ "", "=", "12 * 3", ":", ":herz" }, 0..) |query, i| {
        try p.reset();
        try p.setQuery(query);
        // The end of the list, cut off in the middle of a row.
        if (i == 0) for (0..12) |_| f.o.key(.down, .{});
        var layers = try f.o.frame();
        defer layers.deinit();
        const plain: *PaletteView = try .create(testing.allocator, p);
        defer plain.destroy();
        // A view that is made later starts at the top.
        if (i == 0) objc.msg(void, plain.body.rows.scroller.clip, "scrollToPoint:", .{
            draw.Point{ .x = 0, .y = f.o.view.body.rows.scroller.offset() },
        });
        var drawn: Picture = try .of(plain);
        defer drawn.deinit();
        for (belowHeader(layers), belowHeader(drawn)) |a, b| try testing.expect(@max(a, b) - @min(a, b) <= 2);
    }
}

test "what the field asks for goes with the first key of a composition" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const placeholder = f.t.palette.placeholder;
    try testing.expect(try f.o.hasText(placeholder));
    f.compose("´");
    try testing.expect(!try f.o.hasText(placeholder));
    f.compose("");
    try testing.expect(try f.o.hasText(placeholder));
    f.o.typeText("z");
    try testing.expect(!try f.o.hasText(placeholder));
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

/// What assistive apps find in the panel, from top to bottom: rows with "- "
/// before them, the selected one with "> ", and bare texts, each where it is
/// drawn.
fn expectFound(f: *Fixture, want: []const []const u8) !void {
    var picture = try f.o.frame();
    picture.deinit();
    const a = f.t.arena.allocator();
    const found = try f.o.accessible(a);
    for (found, 0..) |e, i| {
        if (i == want.len) break;
        const mark = if (e.kind == .text) "" else if (e.selected) "> " else "- ";
        try testing.expectEqualStrings(want[i], try a.print("{s}{s}", .{ mark, e.str }));
        if (e.kind == .row) continue;
        for (f.o.log.entries.items) |drawn| {
            if (!std.mem.eql(u8, drawn.str, e.str)) continue;
            const at = objc.msg(draw.Rect, drawn.view, "convertRect:toView:", .{ drawn.rect, f.o.view.root });
            if (liesIn(e.place, at)) break;
        } else {
            std.debug.print("not drawn there: {s}\n", .{e.str});
            return error.NotDrawn;
        }
    }
    try testing.expectEqual(want.len, found.len);
}

/// Whether `place` is as high as the text drawn in `room` and no wider.
fn liesIn(place: draw.Rect, room: draw.Rect) bool {
    const off = place.origin.y + place.size.height / 2 - room.origin.y - room.size.height / 2;
    return @abs(off) < 0.51 and place.size.width > 0 and place.origin.x >= room.origin.x - 0.01 and
        place.origin.x + place.size.width <= room.origin.x + room.size.width + 0.01;
}

test "an unfinished calculation is not selected beside the first app" {
    var f: Fixture = undefined;
    try f.init(&.{ "12 * 3 Zed", "Zoom" });
    defer f.deinit();
    const de = texts.de;
    const p = &f.t.palette;
    try p.setQuery("12 *");
    try testing.expectEqual(@as(usize, 1), p.resultCount());
    try expectFound(&f, &.{
        "- 12 *, …, es fehlt eine Zahl nach ×",
        "> 12 * 3 Zed",
        "1 Treffer",
        de.hint_navigate,
        de.hint_open,
        de.hint_close,
    });
    // With a result the card is the first row, and the app comes after it.
    try p.setQuery("12 * 3");
    try expectFound(&f, &.{
        "> 12 × 3, 36, Ergebnis",
        "- 12 * 3 Zed",
        "Rechner",
        de.hint_copy,
        de.hint_number,
        de.hint_with_task,
        de.hint_close,
    });
}

test "assistive apps find the texts that are no rows" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const de = texts.de;
    const p = &f.t.palette;
    const a = f.t.arena.allocator();
    const label = Fixture.selectedLabel;
    p.loading = true;
    const search = [_][]const u8{ de.hint_navigate, de.hint_open, de.hint_close };
    try expectFound(&f, &(.{ de.loading_title, de.loading_detail, de.loading_title } ++ search));
    try testing.expectEqualStrings(try a.print("{s}, {s}", .{ de.loading_title, de.loading_detail }), label(&f));
    p.loading = false;
    try p.setQuery("xylofon");
    try expectFound(&f, &(.{ "Keine Treffer", "Nichts gefunden für „xylofon“", "0 Treffer" } ++ search));
    try testing.expectEqualStrings("Keine Treffer, Nichts gefunden für „xylofon“", label(&f));
    try p.setQuery("=");
    try expectFound(&f, &.{ de.history_empty, de.history_empty_detail, "0 Rechnungen", de.hint_close });
    try testing.expectEqualStrings(try a.print("{s}, {s}", .{ de.history_empty, de.history_empty_detail }), label(&f));
    // A calculation without a result is no row to select, but what there is to say.
    try p.setQuery("1 / 0");
    const undefined_result = "1 / 0, nicht definiert, Division durch null";
    try expectFound(&f, &.{ "- " ++ undefined_result, "Rechner", de.hint_close });
    try testing.expectEqualStrings(undefined_result, label(&f));
    try p.setQuery("100 € in $");
    const no_rate = "100 € in $, " ++ de.no_rate ++ ", " ++ de.no_rate_detail;
    try expectFound(&f, &.{ "- " ++ no_rate, de.no_rates_note, "Rechner", de.hint_close });
    try testing.expectEqualStrings(no_rate, label(&f));
    try p.setQuery(":qqqq");
    try expectFound(&f, &.{ "Kein Emoji für „qqqq“", de.emoji_empty_detail, "0 Emoji", de.hint_close });
    try testing.expectEqualStrings("Kein Emoji für „qqqq“, " ++ de.emoji_empty_detail, label(&f));

    // The permission question comes with its first answer.
    p.setInsertSupport(.needs_permission);
    try p.setQuery("daumen hoch");
    f.o.key(.enter, .{});
    const rows = emoji_view.promptRows(p, a).?;
    const answers = [_][]const u8{
        try a.print("{s}, {s}", .{ rows[0].title, rows[0].detail }),
        try a.print("{s}, {s}", .{ rows[1].title, rows[1].detail }),
    };
    try expectFound(&f, &.{
        de.prompt_title,                     de.prompt_body,
        try a.print("> {s}", .{answers[0]}), try a.print("- {s}", .{answers[1]}),
        de.emoji_permission_needed,          de.hint_select,
        de.hint_confirm,                     de.hint_copy_cmd,
        de.hint_back,
    });
    try testing.expectEqualStrings(try a.print("{s}, {s}", .{ de.prompt_title, answers[0] }), label(&f));
    f.o.key(.down, .{});
    try testing.expectEqualStrings(answers[1], label(&f));
    f.o.key(.escape, .{});
    // The footer names the selected emoji.
    const found = try f.o.accessible(a);
    const codes = p.footerModel(a).label.emoji.shortcodes;
    try testing.expectEqualStrings("Daumen hoch", found[found.len - 6].str);
    try testing.expectEqualStrings(codes, found[found.len - 5].str);
}

/// Exactly `want` was said since the last time, of the row that is selected
/// in the view the change was told of; or of none.
fn expectSaid(l: *offscreen.Listener, want: []const u8, priority: objc.NSInteger, of_row: bool) !void {
    const said = try l.take();
    try testing.expectEqual(@as(usize, 1), said.len);
    try testing.expectEqualStrings(want, said[0].str);
    try testing.expectEqual(priority, said[0].priority);
    try testing.expectEqual(@as(usize, @intFromBool(of_row)), said[0].selected.len);
    if (of_row) try testing.expect(std.mem.endsWith(u8, want, said[0].selected[0]));
}

test "the row a show opens with is spoken after the field, later ones at once" {
    var f: Fixture = undefined;
    try f.init(&.{ "Arc", "Zed" });
    defer f.deinit();
    const o = &f.o;
    const v = o.view;
    // Nobody hears a hidden panel, so nothing counts as spoken.
    v.sync();
    try testing.expectEqual(@as(u64, 0), v.spoken);
    var l: offscreen.Listener = undefined;
    l.start(o);
    defer l.stop();
    const medium = 50;
    const high = 90;
    o.panel.show();
    try expectSaid(&l, "Arc", medium, true);
    v.sync();
    try testing.expectEqual(@as(usize, 0), (try l.take()).len);
    o.key(.down, .{});
    try expectSaid(&l, "Zed", high, true);
    // Hidden again, and the next show starts over with the same row.
    o.panel.hide();
    v.sync();
    try testing.expectEqual(@as(usize, 0), (try l.take()).len);
    o.panel.show();
    try expectSaid(&l, "Zed", medium, true);
}

test "a changed selection is told of the view that has the row" {
    var f: Fixture = undefined;
    try f.init(&.{});
    defer f.deinit();
    const p = &f.t.palette;
    const o = &f.o;
    try p.setQuery("7 * 6");
    try p.closed(0);
    try p.setQuery("");
    var l: offscreen.Listener = undefined;
    l.start(o);
    defer l.stop();
    const high = 90;
    o.panel.show();
    try expectSaid(&l, "Keine Apps gefunden, " ++ texts.de.no_apps_detail, 50, false);
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "1 / 0", "1 / 0, nicht definiert, Division durch null", false },
        .{ "12 * 3", "12 × 3, 36, Ergebnis", true },
        .{ "/tmp", "tmp, /tmp", true },
        .{ ":daumen hoch", "Daumen hoch", true },
    }) |case| {
        try p.reset();
        try p.setQuery(case[0]);
        o.view.sync();
        try expectSaid(&l, case[1], high, case[2]);
    }
    // The skin tones of that emoji, then the question before it is inserted.
    o.key(.tab, .{});
    try expectSaid(&l, "👍", high, true);
    p.setInsertSupport(.needs_permission);
    o.key(.enter, .{});
    const question = (try l.take())[0];
    try testing.expect(std.mem.startsWith(u8, question.str, texts.de.prompt_title));
    try testing.expectEqual(@as(usize, 1), question.selected.len);
    try testing.expect(std.mem.endsWith(u8, question.str, question.selected[0]));
    try p.reset();
    try p.setQuery("1.299,00 € + 19 %");
    o.view.sync();
    _ = try l.take();
    o.key(.down, .{});
    const alternative = (try l.take())[0];
    try testing.expect(std.mem.startsWith(u8, alternative.str, "246,81 €, "));
    try testing.expectEqualStrings(alternative.str, alternative.selected[0]);
    // The history, the help, and a sheet with its total and its lines.
    try p.setQuery("=");
    o.view.sync();
    const entry = (try l.take())[0];
    try testing.expect(std.mem.startsWith(u8, entry.str, "42, 7 × 6"));
    try testing.expectEqualStrings(entry.str, entry.selected[0]);
    try p.setQuery("?");
    o.view.sync();
    const topic = (try l.take())[0];
    try testing.expectEqualStrings(topic.str, topic.selected[0]);
    f.t.fake.clipboard = "Hotel 30\nTaxi 10";
    o.chord('v', .{ .cmd = true });
    try expectSaid(&l, "Summe, 40, Mittel 20 · größte 30 · kleinste 10", high, true);
    o.key(.up, .{});
    try expectSaid(&l, "Taxi 10, 10", high, true);
}
