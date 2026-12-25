//! What is between header and footer outside of the emoji picker: the app
//! hits, the calculator with its card, history and sheet, the help and the
//! empty states.
//!
//! Two views: `Body` with what stays in place, `Rows` with the list that
//! scrolls. Both draw what the palette's models say, into the picture `Body`
//! has, and hand clicks to `calc_view`, `help_view` or the palette.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("../../mac/objc.zig");
const theme = @import("../theme.zig");
const texts = @import("../texts.zig");
const palette = @import("../palette.zig");
const calc_view = @import("../calc_view.zig");
const help_view = @import("../help_view.zig");
const a11y = @import("a11y.zig");
const draw_mod = @import("draw.zig");
const style = @import("style.zig");
const PaletteView = @import("palette_view.zig").PaletteView;
const Palette = palette.Palette;
const Canvas = draw_mod.Canvas;
const Point = draw_mod.Point;
const Rect = draw_mod.Rect;
const rect = draw_mod.rect;
const Object = objc.Object;

pub const width = 640;
pub const height = 320;
const row_height = theme.row_height;
/// A title above rows: 8 points, the line, 2 points.
const section_height = 23;
const padding = draw_mod.row_padding;

const card_rect = rect(10, 10, width - 20, calc_view.card_height);
/// Below the card and the space after it.
const card_bottom = 10 + calc_view.card_height + 6;
/// The space around the note why nothing converts currencies.
const note_x = 20;
const note_top = 8;

/// The sheet's own spacing.
const sheet_padding_x = 18;
const sheet_padding_y = calc_view.sheet_padding_y;
const sheet_number_width = 16;
const sheet_gap = 14;
const total_rect = rect(0, height - calc_view.sheet_total_height, width, calc_view.sheet_total_height);

/// What stays in place and takes clicks.
const Target = union(enum) {
    card,
    alternative: usize,
    topic: usize,
    total,

    /// More than any screen has: the topics, or the card and other readings.
    const max = help_view.topic_count + 1;
};

pub const Body = struct {
    owner: *PaletteView,
    view: Object,
    rows: Rows,
    picture: ?u64 = null,
    pointer: draw_mod.Pointer(Target) = .{},
    accessible: a11y.Kept = .{},

    /// In place: the views point at `b`.
    pub fn init(b: *Body, owner: *PaletteView) void {
        const cls = draw_mod.viewClass(Body, "ZugriffBodyView", &.{});
        b.* = .{
            .owner = owner,
            .view = draw_mod.newView(cls, rect(0, theme.header_height + 1, width, height), b),
            .rows = undefined,
        };
        draw_mod.trackPointer(b.view);
        b.rows.init(owner);
        draw_mod.addSubview(b.view, b.rows.scroller.view);
        a11y.describeList(b.view, "Zugriff");
    }

    pub fn deinit(b: *Body) void {
        b.rows.deinit();
        b.accessible.drop();
        objc.setZig(b.view, null);
        objc.msg(void, b.view, "removeFromSuperview", .{});
        objc.release(b.view);
        b.* = undefined;
    }

    /// Follows the palette: which list scrolls where, and everything drawn.
    pub fn sync(b: *Body) void {
        const list = b.listPlace();
        draw_mod.setHidden(b.rows.scroller.view, list == null);
        if (list) |l| b.rows.sync(l.kind, l.frame);
        b.accessible.drop();
        b.redraw();
    }

    pub fn findPointer(b: *Body) void {
        b.hover(draw_mod.pointerIn(b.view));
        if (b.listPlace() != null) b.rows.hover(draw_mod.pointerIn(b.rows.view));
    }

    fn redraw(b: *Body) void {
        draw_mod.redraw(b.view);
    }

    /// The palette was closed: the next show starts without the pointer.
    pub fn closed(b: *Body) void {
        b.pointer = .{};
        b.rows.pointer = .{};
        b.rows.scroller.hideBar();
    }

    /// The list that scrolls and its place; null while everything fits.
    fn listPlace(b: *Body) ?struct { kind: Rows.Kind, frame: Rect } {
        const p = b.owner.p;
        const all = rect(0, 0, width, height);
        switch (p.screen()) {
            .hits => return .{ .kind = .hits, .frame = all },
            .emoji, .help, .empty => return null,
            .calculator => {},
        }
        if (p.calc.showing_history)
            return if (p.calc.history.items.len > 0) .{ .kind = .history, .frame = all } else null;
        if (p.calc.sheet) |s| {
            const taken: f64 = if (s.total != null) calc_view.sheet_total_height + 1 else 0;
            return .{ .kind = .lines, .frame = rect(0, 0, width, height - taken) };
        }
        if (p.results.len == 0) return null;
        const top = b.appsTop() + section_height;
        return .{ .kind = .hits, .frame = rect(0, top, width, @max(0, height - top)) };
    }

    /// Where the title of the app hits below the calculation starts.
    fn appsTop(b: *Body) f64 {
        return card_bottom + switch (calc_view.belowCard(b.owner.p)) {
            .nothing => 0,
            .alternatives => |alts| section_height + row_height * @as(f64, @floatFromInt(alts.len)),
            .formats => section_height + 3 * calc_view.format_row_height,
            .no_rates => note_top + b.noteHeight(),
        };
    }

    fn noteHeight(b: *Body) f64 {
        const note = texts.of(b.owner.p.lang).no_rates_note;
        return draw_mod.wrappedHeight(&b.owner.style, note, width - 2 * note_x, .regular_12);
    }

    fn notePlace(b: *Body) Rect {
        return rect(note_x, card_bottom + note_top, width - 2 * note_x, b.noteHeight());
    }

    /// What stands in the middle when there is not a single row to show.
    fn emptyState(b: *const Body, a: Allocator) ?palette.EmptyStateModel {
        const p = b.owner.p;
        if (p.screen() == .empty) return p.emptyStateModel(a);
        if (!p.calc.showing_history or p.calc.history.items.len > 0) return null;
        const t = texts.of(p.lang);
        return .{ .title = t.history_empty, .detail = t.history_empty_detail };
    }

    fn emptyLines(b: *const Body) CenteredLines {
        return .of(&b.owner.style, .regular_14, 4);
    }

    // The mouse and assistive apps.

    pub fn hover(b: *Body, at: ?Point) void {
        if (b.pointer.move(if (at) |point| b.targetAt(point) else null)) b.redraw();
    }

    pub fn press(b: *Body, event: draw_mod.Press) void {
        b.pointer.press(if (event.secondary) null else b.targetAt(event.at));
    }

    pub fn drag(_: *Body, _: draw_mod.Press) void {}

    pub fn release(b: *Body, event: draw_mod.Press) void {
        if (b.pointer.release(b.targetAt(event.at))) |target| b.click(target);
    }

    pub fn pressAt(b: *Body, at: Point) void {
        if (b.targetAt(at)) |target| b.click(target);
    }

    fn click(b: *Body, target: Target) void {
        const p = b.owner.p;
        switch (target) {
            .card => calc_view.clickCard(p),
            .alternative => |i| calc_view.clickAlternative(p, i),
            .topic => |i| help_view.clickTopic(p, i),
            .total => calc_view.clickSheetTotal(p),
        }
        b.owner.sync();
    }

    fn targetAt(b: *const Body, at: Point) ?Target {
        var buf: [Target.max]Target = undefined;
        return for (b.targets(&buf)) |target| {
            if (draw_mod.contains(place(target), at)) break target;
        } else null;
    }

    /// What takes clicks now, from top to bottom.
    fn targets(b: *const Body, buf: *[Target.max]Target) []const Target {
        const p = b.owner.p;
        var list: std.ArrayList(Target) = .initBuffer(buf);
        switch (p.screen()) {
            .help => for (0..help_view.topic_count) |i| list.appendAssumeCapacity(.{ .topic = i }),
            .calculator => if (p.calc.sheet) |s| {
                if (s.total != null) list.appendAssumeCapacity(.total);
            } else if (p.calc.current != null) {
                list.appendAssumeCapacity(.card);
                for (0..p.calc.alternatives().len) |i| list.appendAssumeCapacity(.{ .alternative = i });
            },
            .hits, .empty, .emoji => {},
        }
        return list.items;
    }

    fn place(target: Target) Rect {
        const top, const i = switch (target) {
            .card => return card_rect,
            .total => return total_rect,
            .alternative => |i| .{ card_bottom + section_height, i },
            .topic => |i| .{ 0, i },
        };
        return rect(0, top + row_height * @as(f64, @floatFromInt(i)), width, row_height);
    }

    pub fn accessibleChildren(b: *Body) Object {
        if (b.accessible.list) |list| return list;
        const a = b.owner.scratch();
        const p = b.owner.p;
        const elements: a11y.Elements = .init(b.view);
        var buf: [Target.max]Target = undefined;
        for (b.targets(&buf)) |target| elements.add(b.label(a, target), place(target), switch (target) {
            // Without a result it is no row: the first one is an app hit.
            .card => p.selected == 0 and p.calc.row(0) != null,
            .alternative => |i| p.selected == i + 1,
            .topic => |i| p.selected == i,
            .total => if (p.calc.sheet) |s| p.selected == s.lines.len else false,
        });
        if (b.emptyState(a)) |m| b.emptyLines().addTo(elements, m);
        if (calc_view.belowCard(p) == .no_rates) elements.addText(texts.of(p.lang).no_rates_note, b.notePlace());
        if (b.listPlace() != null) elements.addView(b.rows.scroller.view);
        return b.accessible.keep(elements);
    }

    fn label(b: *const Body, a: Allocator, target: Target) []const u8 {
        const p = b.owner.p;
        switch (target) {
            .card => {
                const m = calc_view.cardModel(p, a) orelse return "";
                return joined(a, &.{ m.task, m.result, m.result_caption });
            },
            .alternative => |i| return rowLabel(a, b.alternativeRow(a, i)),
            .topic => |i| {
                const t = help_view.topic(p.lang, p.numbers, i);
                return joined(a, &.{ t.title, t.subtitle, t.example });
            },
            .total => {
                const s = p.calc.sheet orelse return "";
                const total = s.total orelse return "";
                return joined(a, &.{ texts.of(p.lang).total, total.text, calc_view.sheetStats(a, p.lang, s) });
            },
        }
    }

    /// The selected row in words. Without one: why there is no result, or
    /// no row at all.
    pub fn selectedLabel(b: *Body, a: Allocator) ?[]const u8 {
        const p = b.owner.p;
        if (p.help.showing) return b.label(a, .{ .topic = p.selected });
        if (p.calc.row(p.selected)) |r| return switch (r) {
            .card => b.label(a, .card),
            .alternative => |i| b.label(a, .{ .alternative = i }),
            .history => |i| b.rows.label(a, .history, i),
            .line => |i| b.rows.label(a, .lines, i),
            .total => b.label(a, .total),
        };
        if (b.selectedHit()) |i| return b.rows.label(a, .hits, i);
        if (b.emptyState(a)) |m| return joined(a, &.{ m.title, m.detail });
        return if (p.calc.current != null) b.label(a, .card) else null;
    }

    fn selectedHit(b: *const Body) ?usize {
        const p = b.owner.p;
        const i = std.math.sub(usize, p.selected, p.hitOffset()) catch return null;
        return if (i < p.results.len) i else null;
    }

    /// The view that hands out what `selectedLabel` names.
    pub fn selectionHolder(b: *const Body) Object {
        const p = b.owner.p;
        if (p.help.showing) return b.view;
        if (p.calc.row(p.selected)) |r| return switch (r) {
            .card, .alternative, .total => b.view,
            .history, .line => b.rows.view,
        };
        return if (b.selectedHit() != null) b.rows.view else b.view;
    }

    // Drawing.

    pub fn draw(b: *Body, c: Canvas, _: Rect) void {
        const p = b.owner.p;
        const a = b.owner.scratch();
        if (b.emptyState(a)) |m| return b.emptyLines().draw(c, m);
        switch (p.screen()) {
            .emoji, .hits, .empty => {},
            .help => for (0..help_view.topic_count) |i| b.drawTopic(c, i),
            .calculator => b.drawCalculator(c, a),
        }
        if (b.listPlace() != null) c.scrolled(b.rows.scroller, &b.rows);
    }

    fn state(b: *const Body, target: Target, selected: bool) draw_mod.State {
        if (selected) return .selected;
        return if (std.meta.eql(b.pointer.over, target)) .hovered else .plain;
    }

    fn drawTopic(b: *Body, c: Canvas, i: usize) void {
        const p = b.owner.p;
        const t = help_view.topic(p.lang, p.numbers, i);
        c.row(place(.{ .topic = i }), .{
            .tile = if (t.isEmoji())
                .{ .emoji = t.glyph }
            else
                .{ .symbol = .{ .glyph = t.glyph, .font = .semibold_13, .paint = .text } },
            .title = t.title,
            .subtitle = t.subtitle,
            .trailing = t.example,
            .trailing_font = .regular_12,
            .state = b.state(.{ .topic = i }, p.selected == i),
        });
    }

    fn drawCalculator(b: *Body, c: Canvas, a: Allocator) void {
        const p = b.owner.p;
        const t = texts.of(p.lang);
        if (p.calc.sheet) |s| return b.drawTotal(c, a, s);
        const calculation = p.calc.current orelse return;
        if (calc_view.cardModel(p, a)) |m| drawCard(c, m);
        switch (calc_view.belowCard(p)) {
            .nothing => {},
            .alternatives => |alts| {
                drawSection(c, card_bottom, calc_view.alternativesTitle(p.lang, alts));
                for (0..alts.len) |i| c.row(place(.{ .alternative = i }), b.alternativeRow(a, i));
            },
            .formats => |ans| {
                drawSection(c, card_bottom, t.copy_as);
                var top: f64 = card_bottom + section_height;
                for (calc_view.formatRows(a, calculation, ans, p.lang)) |m| {
                    drawFormat(c, rect(0, top, width, calc_view.format_row_height), m);
                    top += calc_view.format_row_height;
                }
            },
            .no_rates => c.wrapped(t.no_rates_note, b.notePlace(), .regular_12, .muted),
        }
        if (p.results.len > 0) drawSection(c, b.appsTop(), t.apps_section);
    }

    fn alternativeRow(b: *const Body, a: Allocator, i: usize) draw_mod.Row {
        const p = b.owner.p;
        const alt = p.calc.alternatives()[i];
        const selected = p.selected == i + 1;
        return .{
            .tile = calculatorTile(calc_view.alternativeSymbol(alt), selected),
            .title = alt.answer.shown(a) catch alt.answer.text,
            .subtitle = calc_view.alternativeSubtitle(a, p.lang, p.numbers, alt),
            .state = b.state(.{ .alternative = i }, selected),
        };
    }

    fn drawTotal(b: *Body, c: Canvas, a: Allocator, s: anytype) void {
        const p = b.owner.p;
        const total = s.total orelse return;
        c.fill(rect(0, total_rect.origin.y - 1, width, 1), .border);
        c.rowBackground(total_rect, if (p.selected == s.lines.len) .selected else .plain);
        const sum = total.shown(a) catch total.text;
        const inner = draw_mod.inset(total_rect, sheet_padding_x, 0);
        const w = c.style.textWidth(sum, .semibold_22);
        c.text(sum, inner, .{ .font = .semibold_22, .alignment = .right });
        var left = inner;
        left.size.width -= w + draw_mod.row_gap;
        c.twoLines(left, texts.of(p.lang).total, .semibold_14_5, calc_view.sheetStats(a, p.lang, s));
    }
};

/// The rows of the list that scrolls.
pub const Rows = struct {
    pub const Kind = enum {
        /// The app hits, or the one path or address the query names.
        hits,
        /// The last calculations.
        history,
        /// The lines of a sheet.
        lines,
    };

    owner: *PaletteView,
    view: Object,
    scroller: draw_mod.Scroller,
    kind: Kind = .hits,
    pointer: draw_mod.Pointer(usize) = .{},
    accessible: a11y.Kept = .{},

    fn init(r: *Rows, owner: *PaletteView) void {
        const cls = draw_mod.viewClass(Rows, "ZugriffRowsView", draw_mod.documentMethods(Rows));
        const view = draw_mod.newView(cls, .{}, r);
        // The scroll view keeps it.
        defer objc.release(view);
        draw_mod.trackPointer(view);
        r.* = .{ .owner = owner, .view = view, .scroller = .init(view) };
        a11y.describeList(view, "Zugriff");
    }

    fn deinit(r: *Rows) void {
        r.accessible.drop();
        objc.setZig(r.view, null);
        r.scroller.deinit();
        r.* = undefined;
    }

    /// Shows the rows of `kind` in `frame`, scrolled to what a key selected.
    fn sync(r: *Rows, kind: Kind, frame: Rect) void {
        const p = r.owner.p;
        const offset: f32 = if (kind == r.kind) r.scroller.offset() else 0;
        r.kind = kind;
        const view_h: f32 = @floatCast(frame.size.height);
        const to = switch (kind) {
            .hits => p.takeReveal(offset, view_h),
            .history => r.historyScroll(offset, view_h),
            .lines => calc_view.sheetScroll(p, offset, view_h),
        };
        r.scroller.place(frame, r.contentHeight(), to orelse offset);
        r.accessible.drop();
    }

    /// Other rows are in view and under the pointer.
    pub fn scrolled(r: *Rows, pointer: ?Point) void {
        r.accessible.drop();
        r.scroller.showBar();
        r.owner.body.redraw();
        if (pointer) |at| r.hover(at);
    }

    /// As `Palette.takeReveal`, which knows only the app hits.
    fn historyScroll(r: *Rows, offset: f32, view_h: f32) ?f32 {
        const p = r.owner.p;
        const reveal = p.reveal;
        p.reveal = .none;
        switch (reveal) {
            .none => return null,
            .top => return 0,
            .selected => {
                const row = r.place(p.selected);
                // The first row brings the title along.
                const from = if (p.selected == 0) 0 else row.origin.y;
                const to = row.origin.y + row.size.height;
                return palette.scrollToShow(@floatCast(from), @floatCast(to), offset, view_h);
            },
        }
    }

    fn count(r: *const Rows) usize {
        const p = r.owner.p;
        return switch (r.kind) {
            .hits => p.results.len,
            .history => p.calc.history.items.len,
            .lines => if (p.calc.sheet) |s| s.lines.len else 0,
        };
    }

    /// What is above the first row.
    fn firstTop(kind: Kind) f64 {
        return switch (kind) {
            .hits => 0,
            .history => section_height,
            .lines => sheet_padding_y,
        };
    }

    fn rowHeight(kind: Kind) f64 {
        return if (kind == .lines) calc_view.sheet_row_height else row_height;
    }

    fn contentHeight(r: *const Rows) f64 {
        const below: f64 = if (r.kind == .lines) sheet_padding_y else 0;
        return firstTop(r.kind) + @as(f64, @floatFromInt(r.count())) * rowHeight(r.kind) + below;
    }

    fn place(r: *const Rows, i: usize) Rect {
        const h = rowHeight(r.kind);
        return rect(0, firstTop(r.kind) + @as(f64, @floatFromInt(i)) * h, width, h);
    }

    fn rowAt(r: *const Rows, at: Point) ?usize {
        const y = at.y - firstTop(r.kind);
        if (y < 0) return null;
        const i: usize = @trunc(y / rowHeight(r.kind));
        return if (i < r.count()) i else null;
    }

    /// The first row in `area` and the one after the last.
    fn rowsIn(r: *const Rows, area: Rect) struct { usize, usize } {
        const h = rowHeight(r.kind);
        const from = @max(0, area.origin.y - firstTop(r.kind)) / h;
        const to = @max(0, area.origin.y + area.size.height - firstTop(r.kind)) / h;
        const end = @min(r.count(), @as(usize, @ceil(to)));
        return .{ @min(end, @as(usize, @floor(from))), end };
    }

    // The mouse and assistive apps.

    pub fn hover(r: *Rows, at: ?Point) void {
        if (r.pointer.move(if (at) |point| r.rowAt(point) else null)) r.owner.body.redraw();
    }

    pub fn press(r: *Rows, event: draw_mod.Press) void {
        r.pointer.press(if (event.secondary) null else r.rowAt(event.at));
    }

    pub fn drag(_: *Rows, _: draw_mod.Press) void {}

    pub fn release(r: *Rows, event: draw_mod.Press) void {
        if (r.pointer.release(r.rowAt(event.at))) |i| r.click(i);
    }

    pub fn pressAt(r: *Rows, at: Point) void {
        if (r.rowAt(at)) |i| r.click(i);
    }

    fn click(r: *Rows, i: usize) void {
        const p = r.owner.p;
        switch (r.kind) {
            .hits => p.activateHit(i),
            .history => calc_view.clickHistory(p, i),
            .lines => calc_view.clickSheetLine(p, i),
        }
        r.owner.sync();
    }

    /// The rows in view: the whole list can be long.
    pub fn accessibleChildren(r: *Rows) Object {
        if (r.accessible.list) |list| return list;
        const a = r.owner.scratch();
        const elements: a11y.Elements = .init(r.view);
        const first, const end = r.rowsIn(objc.msg(Rect, r.view, "visibleRect", .{}));
        for (first..end) |i| elements.add(r.label(a, r.kind, i), r.place(i), r.isSelected(i));
        return r.accessible.keep(elements);
    }

    fn isSelected(r: *const Rows, i: usize) bool {
        const p = r.owner.p;
        return p.selected == if (r.kind == .hits) i + p.hitOffset() else i;
    }

    fn label(r: *Rows, a: Allocator, kind: Kind, i: usize) []const u8 {
        const p = r.owner.p;
        switch (kind) {
            .hits => {
                const it = p.visibleCatalog().items[p.results[i].index];
                return joined(a, &.{ it.title, it.subtitle });
            },
            .history => return rowLabel(a, r.historyRow(a, i)),
            .lines => {
                const line = p.calc.sheet.?.lines[i];
                return joined(a, &.{ line.text, if (line.answer) |ans| ans.text else texts.of(p.lang).no_number });
            },
        }
    }

    // Drawing.

    /// The rows in `area`, see `Canvas.scrolled`.
    pub fn draw(r: *Rows, c: Canvas, area: Rect) void {
        const a = r.owner.scratch();
        const first, const end = r.rowsIn(area);
        if (r.kind == .history and area.origin.y < section_height)
            drawSection(c, 0, texts.of(r.owner.p.lang).history_title);
        for (first..end) |i| switch (r.kind) {
            .hits => c.row(r.place(i), r.hitRow(i)),
            .history => c.row(r.place(i), r.historyRow(a, i)),
            .lines => r.drawLine(c, a, i),
        };
    }

    fn state(r: *const Rows, i: usize) draw_mod.State {
        if (r.isSelected(i)) return .selected;
        return if (r.pointer.over == i) .hovered else .plain;
    }

    fn hitRow(r: *Rows, i: usize) draw_mod.Row {
        const p = r.owner.p;
        const at = p.results[i].index;
        const it = p.visibleCatalog().items[at];
        return .{
            .tile = switch (it.action) {
                .open_help => .{ .symbol = .{
                    .glyph = help_view.query,
                    .font = .bold_14,
                    .paint = .accent,
                    .fill = .selection_overlay,
                } },
                .open_emoji_picker => .{ .emoji = palette.emoji_command_glyph },
                else => if (r.icon(at)) |picture| .{ .icon = picture } else .{ .symbol = .{
                    .glyph = palette.monogramLetter(it.title),
                    .font = .semibold_13,
                    .paint = .text,
                    .fill = .of(palette.monogramTint(it.title)),
                } },
            },
            .title = it.title,
            .subtitle = it.subtitle,
            .state = r.state(i),
        };
    }

    /// The picture of the item at `at` in the visible catalog; null while it
    /// has none or its file holds none.
    fn icon(r: *Rows, at: usize) ?draw_mod.Icon {
        const p = r.owner.p;
        const path = (p.visibleCatalog().items[at].icon orelse return null).path;
        const icons = &r.owner.icons;
        const picture = icons.find(path) orelse made: {
            const png = p.iconPng(at) orelse return null;
            // The picture has a copy of the file's bytes.
            defer p.icon_files.trim(0);
            break :made icons.add(path, png) catch return null;
        };
        return switch (picture) {
            .image => |image| .{ .image = image, .path = path },
            .unreadable => null,
        };
    }

    fn historyRow(r: *const Rows, a: Allocator, i: usize) draw_mod.Row {
        const p = r.owner.p;
        const entry = p.calc.history.items[i];
        return .{
            .tile = calculatorTile("=", p.selected == i),
            .title = entry.answer.shown(a) catch entry.answer.text,
            .subtitle = calc_view.historySubtitle(a, p.lang, entry, p.now()),
            .state = r.state(i),
        };
    }

    fn drawLine(r: *Rows, c: Canvas, a: Allocator, i: usize) void {
        const p = r.owner.p;
        const line = p.calc.sheet.?.lines[i];
        const row = r.place(i);
        c.rowBackground(row, r.state(i));
        const inner = draw_mod.inset(row, sheet_padding_x, 0);
        var number = inner;
        number.size.width = sheet_number_width;
        const n = a.print("{d}", .{i + 1}) catch "";
        c.text(n, number, .{ .font = .regular_11, .paint = .placeholder, .alignment = .right });
        const result = if (line.answer) |ans| ans.shown(a) catch ans.text else texts.of(p.lang).no_number;
        c.text(result, inner, .{
            .font = .medium_13,
            .paint = if (line.answer != null) .text else .placeholder,
            .alignment = .right,
        });
        var left = inner;
        left.origin.x += sheet_number_width + sheet_gap;
        left.size.width -= sheet_number_width + 2 * sheet_gap + c.style.textWidth(result, .medium_13);
        c.text(line.text, left, .{ .font = .regular_13 });
    }
};

/// The tile of a calculator row.
fn calculatorTile(symbol: []const u8, selected: bool) draw_mod.Tile {
    return .{ .symbol = .{
        .glyph = symbol,
        .font = .semibold_15,
        .paint = if (selected) .accent else .muted,
        .fill = if (selected) .selection_overlay else .surface,
    } };
}

fn rowLabel(a: Allocator, m: draw_mod.Row) []const u8 {
    return joined(a, &.{ m.title, m.subtitle });
}

/// The parts that are not empty, as one sentence to read out.
pub fn joined(a: Allocator, parts: []const []const u8) []const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (parts) |part| {
        if (part.len == 0) continue;
        if (out.items.len > 0) out.appendSlice(a, ", ") catch return parts[0];
        out.appendSlice(a, part) catch return parts[0];
    }
    return out.items;
}

fn drawSection(c: Canvas, y: f64, title: []const u8) void {
    const line = rect(padding, y + 8, width - 2 * padding, section_height - 10);
    c.text(title, line, .{ .font = .regular_11, .paint = .placeholder });
}

/// The two lines in the middle of a body without rows.
pub const CenteredLines = struct {
    title: Rect,
    title_font: style.Font,
    detail: Rect,

    const detail_font: style.Font = .regular_12;

    /// `gap` points apart.
    pub fn of(cache: *const style.StyleCache, title_font: style.Font, gap: f64) CenteredLines {
        const title_height = cache.face(title_font).lineHeight();
        const detail_height = cache.face(detail_font).lineHeight();
        const top = (height - title_height - gap - detail_height) / 2;
        const w = width - 2 * padding;
        return .{
            .title = rect(padding, top, w, title_height),
            .title_font = title_font,
            .detail = rect(padding, top + title_height + gap, w, detail_height),
        };
    }

    pub fn draw(l: CenteredLines, c: Canvas, m: palette.EmptyStateModel) void {
        c.text(m.title, l.title, .{ .font = l.title_font, .alignment = .center });
        c.text(m.detail, l.detail, .{ .font = detail_font, .paint = .muted, .alignment = .center });
    }

    /// The same for assistive apps.
    pub fn addTo(l: CenteredLines, elements: a11y.Elements, m: palette.EmptyStateModel) void {
        elements.addText(m.title, l.title);
        elements.addText(m.detail, l.detail);
    }
};

fn drawFormat(c: Canvas, r: Rect, m: calc_view.FormatRow) void {
    const key_width = 22;
    const inner = draw_mod.inset(r, padding, 0);
    c.text(m.key, inner, .{ .font = .medium_11, .paint = .muted, .alignment = .right });
    var left = inner;
    left.size.width -= key_width + draw_mod.row_gap;
    c.text(m.label, left, .{ .font = .regular_11, .paint = .placeholder, .alignment = .right });
    left.size.width -= c.style.textWidth(m.label, .regular_11) + draw_mod.row_gap;
    c.text(m.value, left, .{ .font = .regular_13 });
}

const caption_height = 14;

fn drawCard(c: Canvas, m: calc_view.CardModel) void {
    const radius = 10;
    c.fillRounded(card_rect, radius, if (m.selected) .selection else .surface);
    c.strokeRounded(card_rect, radius, if (m.selected) .accent_border else .border);
    const inner = draw_mod.inset(card_rect, 20, 0);
    const result: Lines = .{
        .str = m.result,
        .font = resultFont(m),
        .paint = .of(m.result_color),
        .height = m.result_size * 1.3,
        .gap = 4,
        .caption = m.result_caption,
        .caption_paint = if (m.selected) .muted else .placeholder,
    };
    if (m.stacked) {
        const task: Lines = .{
            .str = m.task,
            .font = .medium_15,
            .paint = .muted,
            .height = 20,
            .gap = 4,
            .caption = m.task_caption,
        };
        // Four points around a space of six.
        const between = 14;
        const top = inner.origin.y + (inner.size.height - task.total() - between - result.total()) / 2;
        task.draw(c, inner.origin.x, top, inner.size.width);
        result.draw(c, inner.origin.x, top + task.total() + between, inner.size.width);
        return;
    }
    const task: Lines = .{
        .str = m.task,
        .font = .medium_19,
        .paint = .text,
        .height = 26,
        .gap = 6,
        .caption = m.task_caption,
    };
    const arrow_side = 30;
    const gap = 12;
    const middle = inner.origin.y + inner.size.height / 2;
    const left, const right = halves(task.width(c), result.width(c), inner.size.width - arrow_side - 2 * gap);
    task.draw(c, inner.origin.x, middle - task.total() / 2, left);
    const arrow = rect(inner.origin.x + left + gap, middle - arrow_side / 2, arrow_side, arrow_side);
    c.fillRounded(arrow, arrow_side / 2, .surface);
    c.text("→", arrow, .{ .font = .regular_14, .paint = .muted, .alignment = .center });
    const right_x = arrow.origin.x + arrow_side + gap;
    result.draw(c, right_x, middle - result.total() / 2, right);
}

/// Shares `room` between two texts: what is left over in equal parts, what
/// is missing in proportion.
fn halves(left: f64, right: f64, room: f64) struct { f64, f64 } {
    const free = room - left - right;
    if (free >= 0) return .{ left + free / 2, right + free / 2 };
    const scale = room / (left + right);
    return .{ left * scale, right * scale };
}

fn resultFont(m: calc_view.CardModel) style.Font {
    if (!m.has_answer) return .medium_22;
    if (m.result_size >= 30) return .semibold_30;
    return if (m.result_size >= 24) .semibold_24 else .semibold_22;
}

/// A text over its caption, both centred.
const Lines = struct {
    str: []const u8,
    font: style.Font,
    paint: style.Paint,
    height: f64,
    gap: f64,
    caption: []const u8,
    caption_paint: style.Paint = .placeholder,

    fn total(l: Lines) f64 {
        return l.height + l.gap + caption_height;
    }

    fn width(l: Lines, c: Canvas) f64 {
        return @max(c.style.textWidth(l.str, l.font), c.style.textWidth(l.caption, .regular_11));
    }

    fn draw(l: Lines, c: Canvas, x: f64, y: f64, w: f64) void {
        c.text(l.str, rect(x, y, w, l.height), .{ .font = l.font, .paint = l.paint, .alignment = .center });
        const below = rect(x, y + l.height + l.gap, w, caption_height);
        c.text(l.caption, below, .{ .font = .regular_11, .paint = l.caption_paint, .alignment = .center });
    }
};

const testing = std.testing;

test "two texts share the room of the card" {
    const wide_left, const wide_right = halves(160, 120, 520);
    try testing.expectEqual(@as(f64, 280), wide_left);
    try testing.expectEqual(@as(f64, 240), wide_right);
    const tight_left, const tight_right = halves(600, 200, 400);
    try testing.expectEqual(@as(f64, 300), tight_left);
    try testing.expectEqual(@as(f64, 100), tight_right);
}

test "a label leaves out what is empty" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("Zed, /Applications", joined(arena.allocator(), &.{ "Zed", "", "/Applications" }));
    try testing.expectEqualStrings("Zed", joined(testing.failing_allocator, &.{"Zed"}));
}
