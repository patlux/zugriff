//! The emoji picker between header and footer: the category bar over the
//! grid, the permission question, or the note that nothing matches.
//!
//! Two views: `EmojiGrid` with what stays in place, `Cells` with the grid
//! that scrolls; both draw into the picture `EmojiGrid` has. Where every
//! line, cell and skin tone lies is `emoji_view.zig`'s, which also decides
//! what a click means. AppKit draws the emoji in colour by itself; only the
//! lines in view are drawn.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("../../mac/objc.zig");
const core = @import("../../core.zig");
const theme = @import("../theme.zig");
const texts = @import("../texts.zig");
const emoji_view = @import("../emoji_view.zig");
const a11y = @import("a11y.zig");
const body_view = @import("body_view.zig");
const draw_mod = @import("draw.zig");
const PaletteView = @import("palette_view.zig").PaletteView;
const Canvas = draw_mod.Canvas;
const Point = draw_mod.Point;
const Rect = draw_mod.Rect;
const rect = draw_mod.rect;
const Object = objc.Object;
const Tone = core.emoji.Tone;

const width = body_view.width;
const height = body_view.height;
const padding = draw_mod.row_padding;
const radius = 8;

/// The category bar's tabs, and its line below.
const bar_height = emoji_view.category_bar_height;
const bar_padding = 12;
const bar_gap = 4;
const tab_width = 30;
const tab_height = 28;

/// The permission question: a card, then its two answers as rows.
const card_x = 10;
const card_top = 10;
const card_bottom_gap = 6;
const card_padding_x = 18;
const card_padding_y = 16;
const card_title_height = 20;
const card_gap = 8;

/// What stays in place and takes clicks.
const Target = union(enum) { category: usize, answer: emoji_view.PromptRow };

pub const EmojiGrid = struct {
    owner: *PaletteView,
    view: Object,
    cells: Cells,
    picture: ?u64 = null,
    pointer: draw_mod.Pointer(Target) = .{},
    accessible: a11y.Kept = .{},

    /// In place: the views point at `g`.
    pub fn init(g: *EmojiGrid, owner: *PaletteView) void {
        const cls = draw_mod.viewClass(EmojiGrid, "ZugriffEmojiPickerView", &.{});
        g.* = .{
            .owner = owner,
            .view = draw_mod.newView(cls, rect(0, theme.header_height + 1, width, height), g),
            .cells = undefined,
        };
        draw_mod.setHidden(g.view, true);
        draw_mod.trackPointer(g.view);
        g.cells.init(owner);
        draw_mod.addSubview(g.view, g.cells.scroller.view);
        a11y.describeList(g.view, "Emoji");
    }

    pub fn deinit(g: *EmojiGrid) void {
        g.cells.deinit();
        g.accessible.drop();
        objc.setZig(g.view, null);
        objc.msg(void, g.view, "removeFromSuperview", .{});
        objc.release(g.view);
        g.* = undefined;
    }

    pub fn sync(g: *EmojiGrid) void {
        const k = &g.owner.p.emoji;
        const shows_grid = k.prompt == null and k.cells.items.len > 0;
        draw_mod.setHidden(g.cells.scroller.view, !shows_grid);
        if (shows_grid) {
            const top: f64 = if (k.sections.items.len > 0) bar_height + 1 else 0;
            g.cells.sync(rect(0, top, width, height - top));
        }
        g.accessible.drop();
        g.redraw();
    }

    pub fn findPointer(g: *EmojiGrid) void {
        g.hover(draw_mod.pointerIn(g.view));
        const k = &g.owner.p.emoji;
        if (k.prompt == null and k.cells.items.len > 0) g.cells.hover(draw_mod.pointerIn(g.cells.view));
    }

    fn redraw(g: *EmojiGrid) void {
        draw_mod.redraw(g.view);
    }

    /// The palette was closed: no press goes on, and the next show starts
    /// without the pointer.
    pub fn closed(g: *EmojiGrid) void {
        g.pointer = .{};
        g.cells.pointer = .{};
        g.cells.scroller.hideBar();
        g.cells.cancelPress();
    }

    // The mouse and assistive apps.

    pub fn hover(g: *EmojiGrid, at: ?Point) void {
        if (g.pointer.move(if (at) |point| g.targetAt(point) else null)) g.redraw();
    }

    pub fn press(g: *EmojiGrid, event: draw_mod.Press) void {
        g.pointer.press(if (event.secondary) null else g.targetAt(event.at));
    }

    pub fn drag(_: *EmojiGrid, _: draw_mod.Press) void {}

    pub fn release(g: *EmojiGrid, event: draw_mod.Press) void {
        if (g.pointer.release(g.targetAt(event.at))) |target| g.click(target);
    }

    pub fn pressAt(g: *EmojiGrid, at: Point) void {
        if (g.targetAt(at)) |target| g.click(target);
    }

    fn click(g: *EmojiGrid, target: Target) void {
        switch (target) {
            .category => |i| emoji_view.clickCategory(g.owner.p, i),
            .answer => |row| emoji_view.clickPromptRow(g.owner.p, row),
        }
        g.owner.sync();
    }

    fn targetAt(g: *EmojiGrid, at: Point) ?Target {
        const k = &g.owner.p.emoji;
        if (k.prompt != null) return for (std.enums.values(emoji_view.PromptRow)) |row| {
            if (draw_mod.contains(g.answerPlace(row), at)) break .{ .answer = row };
        } else null;
        return for (0..k.sections.items.len) |i| {
            if (draw_mod.contains(tabPlace(i), at)) break .{ .category = i };
        } else null;
    }

    fn tabPlace(i: usize) Rect {
        const x = bar_padding + @as(f64, @floatFromInt(i)) * (tab_width + bar_gap);
        return rect(x, (bar_height - tab_height) / 2, tab_width, tab_height);
    }

    fn cardPlace(g: *EmojiGrid) Rect {
        const text = texts.of(g.owner.p.lang).prompt_body;
        const inner_width = width - 2 * (card_x + card_padding_x);
        const lines = draw_mod.wrappedHeight(&g.owner.style, text, inner_width, .regular_12);
        const h = 2 * card_padding_y + card_title_height + card_gap + lines;
        return rect(card_x, card_top, width - 2 * card_x, h);
    }

    /// Where the card's title and its text are.
    fn cardTexts(g: *EmojiGrid) struct { Rect, Rect } {
        const inner = draw_mod.inset(g.cardPlace(), card_padding_x, card_padding_y);
        var title = inner;
        title.size.height = card_title_height;
        var body = inner;
        body.origin.y += card_title_height + card_gap;
        body.size.height -= card_title_height + card_gap;
        return .{ title, body };
    }

    /// The note that nothing matches.
    fn emptyLines(g: *const EmojiGrid) body_view.CenteredLines {
        return .of(&g.owner.style, .regular_15, 6);
    }

    fn answerPlace(g: *EmojiGrid, row: emoji_view.PromptRow) Rect {
        const card = g.cardPlace();
        const i: f64 = @floatFromInt(@backingInt(row));
        const top = card.origin.y + card.size.height + card_bottom_gap;
        return rect(0, top + i * theme.row_height, width, theme.row_height);
    }

    pub fn accessibleChildren(g: *EmojiGrid) Object {
        if (g.accessible.list) |list| return list;
        const p = g.owner.p;
        const k = &p.emoji;
        const a = g.owner.scratch();
        const elements: a11y.Elements = .init(g.view);
        if (emoji_view.promptRows(p, a)) |rows| {
            const t = texts.of(p.lang);
            const title, const body = g.cardTexts();
            elements.addText(t.prompt_title, title);
            elements.addText(t.prompt_body, body);
            for (rows) |m| elements.add(promptLabel(a, m), g.answerPlace(m.row), m.selected);
            return g.accessible.keep(elements);
        }
        if (k.cells.items.len == 0) g.emptyLines().addTo(elements, emoji_view.emptyStateModel(p, a));
        const current = k.sectionOf(k.selected);
        for (k.sections.items, 0..) |s, i| elements.add(s.section.title(p.lang), tabPlace(i), current == i);
        if (k.cells.items.len > 0) elements.addView(g.cells.scroller.view);
        return g.accessible.keep(elements);
    }

    /// The selected emoji, skin tone or answer in words; without one, that
    /// nothing matches. The first answer comes with the question.
    pub fn selectedLabel(g: *EmojiGrid, a: Allocator) ?[]const u8 {
        const p = g.owner.p;
        if (emoji_view.promptRows(p, a)) |rows| {
            if (rows[0].selected)
                return body_view.joined(a, &.{ texts.of(p.lang).prompt_title, promptLabel(a, rows[0]) });
            return promptLabel(a, rows[1]);
        }
        const cell = p.emoji.selectedCell() orelse {
            const m = emoji_view.emptyStateModel(p, a);
            return body_view.joined(a, &.{ m.title, m.detail });
        };
        const entry = core.emoji.get(cell.emoji);
        // Assistive apps read an emoji with its skin tone.
        return if (p.emoji.tones) |tone| entry.withTone(tone) else entry.nameIn(p.lang);
    }

    /// The view that hands out what `selectedLabel` names.
    pub fn selectionHolder(g: *const EmojiGrid) Object {
        const k = &g.owner.p.emoji;
        return if (k.prompt == null and k.cells.items.len > 0) g.cells.view else g.view;
    }

    // Drawing.

    pub fn draw(g: *EmojiGrid, c: Canvas, _: Rect) void {
        const p = g.owner.p;
        const a = g.owner.scratch();
        if (emoji_view.promptRows(p, a)) |rows| return g.drawPrompt(c, &rows);
        if (p.emoji.cells.items.len == 0) return g.emptyLines().draw(c, emoji_view.emptyStateModel(p, a));
        if (p.emoji.sections.items.len > 0) g.drawBar(c);
        c.scrolled(g.cells.scroller, &g.cells);
    }

    fn drawBar(g: *EmojiGrid, c: Canvas) void {
        const p = g.owner.p;
        const k = &p.emoji;
        const current = k.sectionOf(k.selected);
        for (k.sections.items, 0..) |s, i| {
            const tab = tabPlace(i);
            const hovered = std.meta.eql(g.pointer.over, .{ .category = i });
            if (current == i) c.fillRounded(tab, 6, .selection) else if (hovered) c.fillRounded(tab, 6, .surface);
            c.emoji(s.section.icon(), tab, .emoji_18);
        }
        var right = rect(bar_padding, 0, width - 2 * bar_padding, bar_height);
        const keys = "⌥←→";
        c.text(keys, right, .{ .font = .regular_11, .paint = .muted, .alignment = .right });
        right.size.width -= c.style.textWidth(keys, .regular_11) + bar_gap;
        const title = if (current) |i| k.sections.items[i].section.title(p.lang) else "";
        c.text(title, right, .{ .font = .regular_11, .paint = .placeholder, .alignment = .right });
        c.fill(rect(0, bar_height, width, 1), .border);
    }

    fn drawPrompt(g: *EmojiGrid, c: Canvas, rows: []const emoji_view.PromptRowModel) void {
        const t = texts.of(g.owner.p.lang);
        const card = g.cardPlace();
        c.fillRounded(card, 10, .selection);
        c.strokeRounded(card, 10, .emoji_border);
        const title, const body = g.cardTexts();
        c.text(t.prompt_title, title, .{ .font = .regular_15 });
        c.wrapped(t.prompt_body, body, .regular_12, .muted);
        for (rows) |m| {
            const hovered = std.meta.eql(g.pointer.over, .{ .answer = m.row });
            c.row(g.answerPlace(m.row), .{
                .tile = .{ .emoji = m.icon },
                .title = m.title,
                .subtitle = m.detail,
                .trailing = m.key,
                .state = if (m.selected) .selected else if (hovered) .hovered else .plain,
            });
        }
    }
};

fn promptLabel(a: Allocator, m: emoji_view.PromptRowModel) []const u8 {
    return a.print("{s}, {s}", .{ m.title, m.detail }) catch m.title;
}

/// The grid that scrolls: titles, rows of twelve cells, the skin tones.
pub const Cells = struct {
    owner: *PaletteView,
    view: Object,
    scroller: draw_mod.Scroller,
    pointer: draw_mod.Pointer(emoji_view.GridHit) = .{},
    accessible: a11y.Kept = .{},
    /// The `NSTimer` that opens the skin tones of the cell held down.
    timer: ?Object = null,

    fn init(g: *Cells, owner: *PaletteView) void {
        const methods = comptime draw_mod.documentMethods(Cells) ++ [_]objc.MethodSpec{
            .{ .name = "zugriffHeld:", .imp = &heldLongEnough, .types = "v@:@" },
        };
        const cls = draw_mod.viewClass(Cells, "ZugriffEmojiGridView", methods);
        const view = draw_mod.newView(cls, .{}, g);
        // The scroll view keeps it.
        defer objc.release(view);
        draw_mod.trackPointer(view);
        g.* = .{ .owner = owner, .view = view, .scroller = .init(view) };
        a11y.describeList(view, "Emoji");
    }

    fn deinit(g: *Cells) void {
        g.stopTimer();
        g.accessible.drop();
        objc.setZig(g.view, null);
        g.scroller.deinit();
        g.* = undefined;
    }

    fn sync(g: *Cells, frame: Rect) void {
        const k = &g.owner.p.emoji;
        const tops = emoji_view.lineOffsets(k, g.owner.scratch()) catch return;
        const view_h: f32 = @floatCast(frame.size.height);
        const offset = emoji_view.takeScroll(k, tops, g.scroller.offset(), view_h);
        g.scroller.place(frame, emoji_view.totalHeight(k), offset);
        g.accessible.drop();
    }

    /// Other lines are in view and under the pointer. The cell held down is
    /// elsewhere now: that press is neither a click nor a long press.
    pub fn scrolled(g: *Cells, pointer: ?Point) void {
        g.cancelPress();
        g.accessible.drop();
        g.scroller.showBar();
        g.owner.emoji.redraw();
        if (pointer) |at| g.hover(at);
    }

    fn hitAt(g: *const Cells, at: Point) ?emoji_view.GridHit {
        return emoji_view.hitTestGrid(&g.owner.p.emoji, @floatCast(at.x), @floatCast(at.y));
    }

    // The mouse.

    pub fn hover(g: *Cells, at: ?Point) void {
        if (g.pointer.move(if (at) |point| g.hitAt(point) else null)) g.owner.emoji.redraw();
    }

    pub fn press(g: *Cells, event: draw_mod.Press) void {
        const p = g.owner.p;
        g.cancelPress();
        switch (g.hitAt(event.at) orelse return) {
            .tone => |tone| if (event.secondary) return else emoji_view.clickTone(p, tone),
            .cell => |i| if (event.secondary) emoji_view.rightClickCell(p, i) else {
                // The timer is the clock: it starts at 0.
                emoji_view.holdStart(p, i, 0);
                return g.startTimer();
            },
        }
        g.owner.sync();
    }

    /// The pointer left the cell: neither a click nor a long press.
    pub fn drag(g: *Cells, event: draw_mod.Press) void {
        const held = g.owner.p.emoji.hold orelse return;
        if (!std.meta.eql(g.hitAt(event.at), .{ .cell = held.cell })) g.cancelPress();
    }

    pub fn release(g: *Cells, _: draw_mod.Press) void {
        g.stopTimer();
        const held = g.owner.p.emoji.hold orelse return;
        _ = emoji_view.releaseCell(g.owner.p, held.cell);
        g.owner.sync();
    }

    fn cancelPress(g: *Cells) void {
        g.stopTimer();
        emoji_view.holdCancel(g.owner.p);
    }

    fn startTimer(g: *Cells) void {
        const timer = objc.msg(
            Object,
            objc.class("NSTimer"),
            "timerWithTimeInterval:target:selector:userInfo:repeats:",
            .{
                @as(f64, emoji_view.long_press_delay),
                g.view,
                objc.sel("zugriffHeld:"),
                @as(?Object, null),
                objc.NO,
            },
        );
        objc.retain(timer);
        g.timer = timer;
        const loop = objc.msg(Object, objc.class("NSRunLoop"), "mainRunLoop", .{});
        objc.msg(void, loop, "addTimer:forMode:", .{ timer, common_modes.* });
    }

    fn stopTimer(g: *Cells) void {
        const timer = g.timer orelse return;
        g.timer = null;
        objc.msg(void, timer, "invalidate", .{});
        objc.release(timer);
    }

    fn openHeldTones(g: *Cells, timer: Object) void {
        // One that was stopped and still came has nothing to say.
        if (g.timer != timer) return;
        g.stopTimer();
        const held = g.owner.p.emoji.hold orelse return;
        if (emoji_view.holdTick(g.owner.p, held.cell, emoji_view.long_press_delay, true)) g.owner.sync();
    }

    // Assistive apps.

    pub fn pressAt(g: *Cells, at: Point) void {
        switch (g.hitAt(at) orelse return) {
            .cell => |i| emoji_view.clickCell(g.owner.p, i),
            .tone => |tone| emoji_view.clickTone(g.owner.p, tone),
        }
        g.owner.sync();
    }

    /// The emoji in view: the whole grid has 1900.
    pub fn accessibleChildren(g: *Cells) Object {
        if (g.accessible.list) |list| return list;
        const p = g.owner.p;
        const k = &p.emoji;
        const elements: a11y.Elements = .init(g.view);
        const tops = emoji_view.lineOffsets(k, g.owner.scratch()) catch return elements.list;
        const first, const end = linesIn(k, tops, objc.msg(Rect, g.view, "visibleRect", .{}));
        for (k.lines.items[first..end]) |l| switch (l) {
            .section => {},
            .cells => |r| for (r.start..r.end) |i| {
                const name = core.emoji.get(k.cells.items[i].emoji).nameIn(p.lang);
                // With its skin tones open, one of those is selected instead.
                const selected = i == k.selected and k.tones == null;
                if (emoji_view.cellRect(k, i)) |at| elements.add(name, wide(at), selected);
            },
            .tones => if (k.selectedCell()) |cell| for (0..Tone.count) |i| {
                const tone = Tone.fromIndex(i).?;
                const glyph = core.emoji.get(cell.emoji).withTone(tone);
                if (emoji_view.toneRect(k, tone)) |at| elements.add(glyph, wide(at), tone == k.tones);
            },
        };
        return g.accessible.keep(elements);
    }

    // Drawing.

    /// The lines in `area`, see `Canvas.scrolled`.
    pub fn draw(g: *Cells, c: Canvas, area: Rect) void {
        const p = g.owner.p;
        const k = &p.emoji;
        const tops = emoji_view.lineOffsets(k, g.owner.scratch()) catch return;
        const first, const end = linesIn(k, tops, area);
        for (k.lines.items[first..end], tops[first..end]) |l, top| switch (l) {
            .section => |s| {
                const line = rect(padding, top + 10, width - 2 * padding, 15);
                var title = line;
                if (s.detail) |detail| {
                    c.text(detail, line, .{ .font = .regular_11, .paint = .placeholder, .alignment = .right });
                    title.size.width -= c.style.textWidth(detail, .regular_11);
                }
                c.text(s.title, title, .{ .font = .regular_11, .paint = .placeholder });
            },
            .cells => |r| for (r.start..r.end) |i| g.drawCell(c, i),
            .tones => g.drawTones(c, top, l.height()),
        };
    }

    fn drawCell(g: *Cells, c: Canvas, i: usize) void {
        const k = &g.owner.p.emoji;
        const at = wide(emoji_view.cellRect(k, i) orelse return);
        const cell = k.cells.items[i];
        const hovered = std.meta.eql(g.pointer.over, .{ .cell = i });
        drawFrame(c, at, i == k.selected, hovered);
        c.emoji(cell.glyph, at, .emoji_32);
        if (!core.emoji.get(cell.emoji).hasTones()) return;
        const dot = 5.0;
        const from_edge = 9;
        const x = at.origin.x + at.size.width - from_edge;
        const y = at.origin.y + at.size.height - from_edge;
        c.fillRounded(rect(x, y, dot, dot), dot / 2.0, .placeholder);
    }

    fn drawTones(g: *Cells, c: Canvas, top: f64, line_height: f64) void {
        const p = g.owner.p;
        const k = &p.emoji;
        const entry = core.emoji.get((k.selectedCell() orelse return).emoji);
        const below = 4;
        const panel = rect(10, top, width - 20, line_height - below);
        c.fillRounded(panel, 10, .surface);
        c.strokeRounded(panel, 10, .border);
        for (0..Tone.count) |i| {
            const tone = Tone.fromIndex(i).?;
            const at = wide(emoji_view.toneRect(k, tone) orelse continue);
            const hovered = std.meta.eql(g.pointer.over, .{ .tone = tone });
            drawFrame(c, at, tone == k.tones, hovered);
            c.emoji(entry.withTone(tone), at, .emoji_32);
        }
        const hint = draw_mod.inset(panel, 12, 0);
        c.text(texts.of(p.lang).tones_hint, hint, .{ .font = .regular_11, .paint = .muted, .alignment = .right });
    }
};

fn drawFrame(c: Canvas, at: Rect, selected: bool, hovered: bool) void {
    if (selected) {
        c.fillRounded(at, radius, .selection_overlay);
        c.strokeRounded(at, radius, .emoji_border);
    } else if (hovered) c.fillRounded(at, radius, .surface);
}

fn heldLongEnough(self: Object, _: objc.SEL, timer: Object) callconv(.c) void {
    if (objc.getZig(Cells, self)) |g| g.openHeldTones(timer);
}

const common_modes = @extern(*const Object, .{ .name = "kCFRunLoopCommonModes" });

fn wide(r: emoji_view.Rect) Rect {
    return rect(r.x, r.y, r.w, r.h);
}

/// The first line in `area` and the one after the last.
fn linesIn(k: *const emoji_view.Picker, tops: []const f32, area: Rect) struct { usize, usize } {
    const lines = k.lines.items;
    var first: usize = 0;
    while (first < lines.len and tops[first] + lines[first].height() <= area.origin.y) first += 1;
    var end = first;
    while (end < lines.len and tops[end] < area.origin.y + area.size.height) end += 1;
    return .{ first, end };
}

test "only the lines in the drawn area are drawn" {
    var k: emoji_view.Picker = .{};
    defer k.deinit(std.testing.allocator);
    try k.lines.appendSlice(std.testing.allocator, &.{
        .{ .section = .{ .title = "A", .detail = null } },
        .{ .cells = .{ .start = 0, .end = 1 } },
        .{ .cells = .{ .start = 1, .end = 2 } },
    });
    const tops = try emoji_view.lineOffsets(&k, std.testing.allocator);
    defer std.testing.allocator.free(tops);
    try std.testing.expectEqual(.{ @as(usize, 0), @as(usize, 3) }, linesIn(&k, tops, rect(0, 0, 640, 320)));
    try std.testing.expectEqual(.{ @as(usize, 1), @as(usize, 2) }, linesIn(&k, tops, rect(0, tops[1], 640, 10)));
    try std.testing.expectEqual(.{ @as(usize, 3), @as(usize, 3) }, linesIn(&k, tops, rect(0, 1000, 640, 10)));
}
