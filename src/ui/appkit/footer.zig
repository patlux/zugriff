//! The footer: a text or the selected emoji on the left, the keys on the
//! right, below a line of one point.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("../../mac/objc.zig");
const theme = @import("../theme.zig");
const palette = @import("../palette.zig");
const a11y = @import("a11y.zig");
const draw_mod = @import("draw.zig");
const PaletteView = @import("palette_view.zig").PaletteView;
const Canvas = draw_mod.Canvas;
const Rect = draw_mod.Rect;
const rect = draw_mod.rect;

const width = 640;
const line_height = 1;
/// The line and the bar.
pub const height = line_height + theme.footer_height;
const padding = 16;
const gap = 12;
const hint_gap = 14;
const emoji_side = 16;
const emoji_gap = 6;

const bar = rect(0, line_height, width, theme.footer_height);
const inner = draw_mod.inset(bar, padding, 0);

/// One of the texts and the room it has.
const Part = struct { str: []const u8, room: Rect, look: draw_mod.TextOptions };

pub const Footer = struct {
    owner: *PaletteView,
    view: objc.Object,
    accessible: a11y.Kept = .{},

    /// In place: the view points at `f`.
    pub fn init(f: *Footer, owner: *PaletteView, y: f64) void {
        const cls = draw_mod.viewClass(Footer, "ZugriffFooterView", &.{});
        f.* = .{ .owner = owner, .view = draw_mod.newView(cls, rect(0, y, width, height), f) };
        a11y.describeGroup(f.view);
    }

    pub fn deinit(f: *Footer) void {
        f.accessible.drop();
        objc.setZig(f.view, null);
        objc.msg(void, f.view, "removeFromSuperview", .{});
        objc.release(f.view);
        f.* = undefined;
    }

    pub fn sync(f: *Footer) void {
        f.accessible.drop();
        draw_mod.redraw(f.view);
    }

    /// The texts from left to right.
    fn parts(f: *Footer, a: Allocator, m: palette.FooterModel) []const Part {
        const most_label_parts = 2;
        const all = a.alloc(Part, most_label_parts + m.hints.len) catch return &.{};
        const cache = &f.owner.style;
        var right = inner;
        var i = m.hints.len;
        while (i > 0) {
            i -= 1;
            all[most_label_parts + i] = .{
                .str = m.hints[i],
                .room = right,
                .look = .{ .font = .regular_11, .paint = .muted, .alignment = .right },
            };
            right.size.width -= cache.textWidth(m.hints[i], .regular_11);
            // Before the first hint comes the gap to the label.
            right.size.width -= if (i > 0) hint_gap else gap;
        }
        switch (m.label) {
            .text => |t| {
                all[1] = .{ .str = t.str, .room = right, .look = .{ .font = .regular_11, .paint = .of(t.color) } };
                return all[1..];
            },
            .emoji => |e| {
                const name = after(right, emoji_side + emoji_gap);
                all[0] = .{ .str = e.name, .room = name, .look = .{ .font = .regular_11 } };
                all[1] = .{
                    .str = e.shortcodes,
                    .room = after(name, cache.textWidth(e.name, .regular_11) + emoji_gap),
                    .look = .{ .font = .regular_11, .paint = .placeholder },
                };
                return all;
            },
        }
    }

    pub fn accessibleChildren(f: *Footer) objc.Object {
        if (f.accessible.list) |list| return list;
        const a = f.owner.scratch();
        const elements: a11y.Elements = .init(f.view);
        for (f.parts(a, f.owner.p.footerModel(a))) |part| {
            // Only as much of the room as the text takes up.
            const w = @min(part.room.size.width, f.owner.style.textWidth(part.str, part.look.font));
            if (w <= 0) continue;
            var place = part.room;
            if (part.look.alignment == .right) place.origin.x += place.size.width - w;
            place.size.width = w;
            elements.addText(part.str, place);
        }
        return f.accessible.keep(elements);
    }

    pub fn draw(f: *Footer, dirty: Rect) void {
        const a = f.owner.scratch();
        const m = f.owner.p.footerModel(a);
        const c: Canvas = .begin(&f.owner.style, f.view);
        c.fill(dirty, .background);
        c.fill(rect(0, 0, width, line_height), .border);
        c.fill(bar, .surface);
        for (f.parts(a, m)) |part| c.text(part.str, part.room, part.look);
        switch (m.label) {
            .text => {},
            .emoji => |e| {
                const glyph = rect(inner.origin.x, inner.origin.y, emoji_side, inner.size.height);
                c.emoji(e.glyph, draw_mod.inset(glyph, -emoji_gap / 2, 0), .emoji_16);
            },
        }
    }
};

/// `r` without its first `w` points.
fn after(r: Rect, w: f64) Rect {
    return rect(r.origin.x + w, r.origin.y, r.size.width - w, r.size.height);
}
