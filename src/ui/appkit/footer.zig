//! The footer: a text or the selected emoji on the left, the keys on the
//! right, below a line of one point.
const objc = @import("../../mac/objc.zig");
const theme = @import("../theme.zig");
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

pub const Footer = struct {
    owner: *PaletteView,
    view: objc.Object,

    /// In place: the view points at `f`.
    pub fn init(f: *Footer, owner: *PaletteView, y: f64) void {
        const cls = draw_mod.viewClass(Footer, "ZugriffFooterView", &.{});
        f.* = .{ .owner = owner, .view = draw_mod.newView(cls, rect(0, y, width, height), f) };
    }

    pub fn deinit(f: *Footer) void {
        objc.setZig(f.view, null);
        objc.msg(void, f.view, "removeFromSuperview", .{});
        objc.release(f.view);
        f.* = undefined;
    }

    pub fn sync(f: *Footer) void {
        draw_mod.redraw(f.view);
    }

    pub fn draw(f: *Footer, dirty: Rect) void {
        const m = f.owner.p.footerModel(f.owner.scratch());
        const c: Canvas = .begin(&f.owner.style, f.view);
        const bar = rect(0, line_height, width, theme.footer_height);
        c.fill(dirty, .background);
        c.fill(rect(0, 0, width, line_height), .border);
        c.fill(bar, .surface);

        const inner = draw_mod.inset(bar, padding, 0);
        var right = inner;
        var i = m.hints.len;
        while (i > 0) {
            i -= 1;
            c.text(m.hints[i], right, .{ .font = .regular_11, .paint = .muted, .alignment = .right });
            right.size.width -= c.style.textWidth(m.hints[i], .regular_11);
            // Before the first hint comes the gap to the label.
            right.size.width -= if (i > 0) hint_gap else gap;
        }
        switch (m.label) {
            .text => |t| c.text(t.str, right, .{ .font = .regular_11, .paint = .of(t.color) }),
            .emoji => |e| {
                const glyph = rect(inner.origin.x, inner.origin.y, emoji_side, inner.size.height);
                c.emoji(e.glyph, draw_mod.inset(glyph, -emoji_gap / 2, 0), .emoji_16);
                const name = after(right, emoji_side + emoji_gap);
                c.text(e.name, name, .{ .font = .regular_11 });
                const codes = after(name, c.style.textWidth(e.name, .regular_11) + emoji_gap);
                c.text(e.shortcodes, codes, .{ .font = .regular_11, .paint = .placeholder });
            },
        }
    }
};

/// `r` without its first `w` points.
fn after(r: Rect, w: f64) Rect {
    return rect(r.origin.x + w, r.origin.y, r.size.width - w, r.size.height);
}
