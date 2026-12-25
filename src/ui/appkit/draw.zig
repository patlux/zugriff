//! Drawing for the AppKit views: rectangles, lines of text, colour emoji,
//! the search icon and the palette's two-line row; and the class the views
//! share, which hands drawing and the mouse to a Zig type.
//!
//! Points from the top left, y grows downwards (`isFlipped`), as the sizes
//! in `theme.zig` and the geometry in `emoji_view.zig` count them. Main
//! thread only.
const std = @import("std");
const objc = @import("../../mac/objc.zig");
const theme = @import("../theme.zig");
const a11y = @import("a11y.zig");
const style_mod = @import("style.zig");
const Object = objc.Object;
const StyleCache = style_mod.StyleCache;
const Font = style_mod.Font;
const Paint = style_mod.Paint;
const Align = style_mod.Align;

pub const Point = objc.CGPoint;
pub const Rect = objc.CGRect;

pub fn rect(x: f64, y: f64, w: f64, h: f64) Rect {
    return .{ .origin = .{ .x = x, .y = y }, .size = .{ .width = w, .height = h } };
}

pub fn contains(r: Rect, p: Point) bool {
    return p.x >= r.origin.x and p.x < r.origin.x + r.size.width and
        p.y >= r.origin.y and p.y < r.origin.y + r.size.height;
}

/// `r` without `dx` at its left and right and `dy` at its top and bottom.
pub fn inset(r: Rect, dx: f64, dy: f64) Rect {
    return rect(r.origin.x + dx, r.origin.y + dy, r.size.width - 2 * dx, r.size.height - 2 * dy);
}

/// `NSCompositingOperationSourceOver`.
const source_over: objc.NSUInteger = 2;
extern "c" fn NSRectFillUsingOperation(r: Rect, operation: objc.NSUInteger) void;
extern "c" fn NSIntersectionRect(a: Rect, b: Rect) Rect;
extern "c" fn CGContextConvertSizeToDeviceSpace(context: Object, size: objc.CGSize) objc.CGSize;

/// The space around a row's content, and between its parts.
pub const row_padding = 16;
pub const row_gap = 12;
/// Where a row's texts start: after the tile.
pub const row_text_x = row_padding + theme.row_icon_size + row_gap;
/// The bar at the left of a selected row, centred in it.
const bar_width = 2;
const bar_height = 22;

/// How a row, a tab or a cell looks.
pub const State = enum { plain, hovered, selected };

/// What stands at the start of a row, `theme.row_icon_size` square.
pub const Tile = union(enum) {
    symbol: struct { glyph: []const u8, font: Font, paint: Paint, fill: Paint = .surface },
    emoji: []const u8,
    /// An `NSImage`.
    icon: Object,
};

/// A row with a tile and two lines of text.
pub const Row = struct {
    tile: Tile,
    title: []const u8,
    subtitle: []const u8,
    /// At the right end.
    trailing: []const u8 = "",
    trailing_font: Font = .regular_11,
    state: State = .plain,
};

pub const TextOptions = struct {
    font: Font,
    paint: Paint = .text,
    alignment: Align = .left,
};

/// The graphics context AppKit set up for `view`, and what to draw with.
pub const Canvas = struct {
    style: *StyleCache,
    view: Object,
    /// Pixels per point.
    scale: f64,

    /// Only while `view` draws.
    pub fn begin(style: *StyleCache, view: Object) Canvas {
        const current = objc.msg(?Object, objc.class("NSGraphicsContext"), "currentContext", .{});
        const context = objc.msg(Object, current.?, "CGContext", .{});
        const unit = CGContextConvertSizeToDeviceSpace(context, .{ .width = 1, .height = 1 });
        return .{ .style = style, .view = view, .scale = @max(1, @abs(unit.height)) };
    }

    pub fn fill(c: Canvas, r: Rect, paint: Paint) void {
        c.set(paint);
        NSRectFillUsingOperation(r, source_over);
    }

    pub fn fillRounded(c: Canvas, r: Rect, radius: f64, paint: Paint) void {
        c.set(paint);
        objc.msg(void, roundedPath(r, radius), "fill", .{});
    }

    /// A line of one point along the inside of `r`.
    pub fn strokeRounded(c: Canvas, r: Rect, radius: f64, paint: Paint) void {
        c.set(paint);
        const path = roundedPath(inset(r, 0.5, 0.5), radius - 0.5);
        objc.msg(void, path, "setLineWidth:", .{@as(objc.CGFloat, 1)});
        objc.msg(void, path, "stroke", .{});
    }

    fn set(c: Canvas, paint: Paint) void {
        objc.msg(void, c.style.color(paint), "set", .{});
    }

    /// One line of text, centred from top to bottom in `r` and cut to its
    /// width.
    pub fn text(c: Canvas, str: []const u8, r: Rect, o: TextOptions) void {
        if (str.len == 0 or r.size.width <= 0) return;
        const face = c.style.face(o.font);
        const top = r.origin.y + (r.size.height - face.lineHeight()) / 2;
        const baseline = c.snap(top + face.leading / 2 + face.ascent);
        c.line(str, rect(r.origin.x, baseline, r.size.width, 0), o);
        if (c.style.log) |log| log.add(str, c.view, rect(r.origin.x, top, r.size.width, face.lineHeight()));
    }

    /// Without options, AppKit takes the origin for the start of the baseline.
    fn line(c: Canvas, str: []const u8, r: Rect, o: TextOptions) void {
        objc.msg(void, objc.nsString(str), "drawWithRect:options:attributes:context:", .{
            r,
            @as(objc.NSInteger, 0),
            c.style.attributesOf(o.font, o.paint, o.alignment),
            @as(?Object, null),
        });
    }

    /// Text in as many lines as it needs; `wrappedHeight` says how many.
    pub fn wrapped(c: Canvas, str: []const u8, r: Rect, font: Font, paint: Paint) void {
        // AppKit puts what a line is higher than its font above the text;
        // half of it belongs below.
        const face = c.style.face(font);
        const lift = (style_mod.wrapped_line_height - face.ascent - face.descent) / 2;
        const at = rect(r.origin.x, c.snap(r.origin.y - lift), r.size.width, r.size.height + lift);
        objc.msg(void, objc.nsString(str), "drawWithRect:options:attributes:context:", .{
            at, line_fragment_origin, c.style.attributesOf(font, paint, .wrap), @as(?Object, null),
        });
        if (c.style.log) |log| log.add(str, c.view, r);
    }

    /// A colour emoji in the middle of `r`. `font` is one of the emoji ones.
    pub fn emoji(c: Canvas, glyph: []const u8, r: Rect, font: Font) void {
        const face = c.style.face(font);
        // The small ones hang a point lower in their line than the large one.
        const lift: f64 = if (font == .emoji_32) 0 else 1;
        const baseline = c.snap(r.origin.y + (r.size.height + face.ascent - face.descent) / 2 - lift);
        c.line(glyph, rect(r.origin.x, baseline, r.size.width, 0), .{ .font = font, .alignment = .center });
    }

    /// The magnifying glass, `side` points square: a ring and a handle,
    /// drawn on 16 units.
    pub fn searchIcon(c: Canvas, x: f64, y: f64, side: f64, paint: Paint) void {
        c.set(paint);
        const unit = side / 16;
        const path = objc.msg(Object, objc.class("NSBezierPath"), "bezierPath", .{});
        const ring = rect(x + 2.5 * unit, y + 2.5 * unit, 8.5 * unit, 8.5 * unit);
        objc.msg(void, path, "appendBezierPathWithOvalInRect:", .{ring});
        objc.msg(void, path, "moveToPoint:", .{Point{ .x = x + 10 * unit, .y = y + 10 * unit }});
        objc.msg(void, path, "lineToPoint:", .{Point{ .x = x + 13.5 * unit, .y = y + 13.5 * unit }});
        objc.msg(void, path, "setLineWidth:", .{1.5 * unit});
        objc.msg(void, path, "setLineCapStyle:", .{@as(objc.NSUInteger, 1)}); // round
        objc.msg(void, path, "stroke", .{});
    }

    pub fn image(_: Canvas, picture: Object, r: Rect) void {
        objc.msg(void, picture, "drawInRect:", .{r});
    }

    /// The background of a row, with the bar of a selected one.
    pub fn rowBackground(c: Canvas, r: Rect, state: State) void {
        switch (state) {
            .plain => return,
            .hovered => return c.fill(r, .surface),
            .selected => c.fill(r, .selection),
        }
        const bar = rect(r.origin.x, r.origin.y + (r.size.height - bar_height) / 2, bar_width, bar_height);
        c.fillRounded(bar, bar_width / 2.0, .accent);
    }

    /// A row of `theme.row_height`.
    pub fn row(c: Canvas, r: Rect, m: Row) void {
        c.rowBackground(r, m.state);
        c.tile(tileRect(r), m.tile);
        const right = r.origin.x + r.size.width - row_padding;
        var end = right;
        if (m.trailing.len > 0) {
            const w = c.style.textWidth(m.trailing, m.trailing_font);
            const at = rect(right - w, r.origin.y, w, r.size.height);
            c.text(m.trailing, at, .{ .font = m.trailing_font, .paint = .muted });
            end = right - w - row_gap;
        }
        const x = r.origin.x + row_text_x;
        c.twoLines(rect(x, r.origin.y, end - x, r.size.height), m.title, .regular_14_5, m.subtitle);
    }

    /// A title over a smaller line, together in the middle of `r`.
    pub fn twoLines(c: Canvas, r: Rect, title: []const u8, title_font: Font, detail: []const u8) void {
        const title_height = 18;
        const detail_height = 14;
        const top = r.origin.y + (r.size.height - title_height - 1 - detail_height) / 2;
        c.text(title, rect(r.origin.x, top, r.size.width, title_height), .{ .font = title_font });
        const below = rect(r.origin.x, top + title_height + 1, r.size.width, detail_height);
        c.text(detail, below, .{ .font = .regular_11, .paint = .muted });
    }

    fn tile(c: Canvas, r: Rect, t: Tile) void {
        const radius = 7;
        switch (t) {
            .symbol => |s| {
                c.fillRounded(r, radius, s.fill);
                c.text(s.glyph, r, .{ .font = s.font, .paint = s.paint, .alignment = .center });
            },
            .emoji => |glyph| {
                c.fillRounded(r, radius, .surface);
                c.emoji(glyph, r, .emoji_18);
            },
            .icon => |picture| c.image(picture, r),
        }
    }

    /// `v` on the next pixel's edge: a baseline between two is blurred.
    fn snap(c: Canvas, v: f64) f64 {
        return @round(v * c.scale) / c.scale;
    }
};

fn tileRect(row_rect: Rect) Rect {
    const side = theme.row_icon_size;
    return rect(row_rect.origin.x + row_padding, row_rect.origin.y + (row_rect.size.height - side) / 2, side, side);
}

fn roundedPath(r: Rect, radius: f64) Object {
    const name = "bezierPathWithRoundedRect:xRadius:yRadius:";
    return objc.msg(Object, objc.class("NSBezierPath"), name, .{ r, radius, radius });
}

/// `NSStringDrawingUsesLineFragmentOrigin`: the rectangle holds lines.
const line_fragment_origin: objc.NSInteger = 1;

/// The number of points `str` takes up in lines of `width`.
pub fn wrappedHeight(style: *StyleCache, str: []const u8, width: f64, font: Font) f64 {
    const pool = objc.Pool.push();
    defer pool.pop();
    const room: objc.CGSize = .{ .width = width, .height = 10_000 };
    const bounds = objc.msg(Rect, objc.nsString(str), "boundingRectWithSize:options:attributes:context:", .{
        room, line_fragment_origin, style.attributesOf(font, .text, .wrap), @as(?Object, null),
    });
    return @ceil(bounds.size.height);
}

// Views.

/// What a mouse button did.
pub const Press = struct {
    at: Point,
    /// With Control held a left click counts as a right one.
    secondary: bool = false,
};

/// The class `name`: a flipped view whose object works on a `T`
/// (`objc.setZig`), or on nothing once that was taken away. `T` has
///
/// - `draw(t, dirty)`,
/// - for the mouse `hover(t, at)`, null when the pointer left, and
///   `press`, `drag` and `release(t, press)`,
/// - for assistive apps `accessibleChildren(t)`, an `NSArray`, and
///   `pressAt(t, at)`, a click without a mouse, where something can be
///   clicked.
///
/// What it does not declare stays as AppKit has it. `more` are further methods.
pub fn viewClass(comptime T: type, comptime name: [:0]const u8, comptime more: []const objc.MethodSpec) objc.Class {
    const Imp = struct {
        fn draw(self: Object, _: objc.SEL, dirty: Rect) callconv(.c) void {
            const t = objc.getZig(T, self) orelse return;
            const pool = objc.Pool.push();
            defer pool.pop();
            // AppKit hands out more than the view: it does not clip views.
            const bounds = objc.msg(Rect, self, "bounds", .{});
            const inside = NSIntersectionRect(dirty, bounds);
            if (inside.size.width > 0) t.draw(inside);
        }

        fn moved(self: Object, _: objc.SEL, event: Object) callconv(.c) void {
            if (objc.getZig(T, self)) |t| t.hover(pointOf(self, event));
        }

        fn exited(self: Object, _: objc.SEL, _: Object) callconv(.c) void {
            if (objc.getZig(T, self)) |t| t.hover(null);
        }

        fn down(self: Object, _: objc.SEL, event: Object) callconv(.c) void {
            const control: objc.NSUInteger = 1 << 18;
            const flags = objc.msg(objc.NSUInteger, event, "modifierFlags", .{});
            const secondary = flags & control != 0;
            if (objc.getZig(T, self)) |t| t.press(.{ .at = pointOf(self, event), .secondary = secondary });
        }

        fn rightDown(self: Object, _: objc.SEL, event: Object) callconv(.c) void {
            if (objc.getZig(T, self)) |t| t.press(.{ .at = pointOf(self, event), .secondary = true });
        }

        fn dragged(self: Object, _: objc.SEL, event: Object) callconv(.c) void {
            if (objc.getZig(T, self)) |t| t.drag(.{ .at = pointOf(self, event) });
        }

        fn up(self: Object, _: objc.SEL, event: Object) callconv(.c) void {
            if (objc.getZig(T, self)) |t| t.release(.{ .at = pointOf(self, event) });
        }

        fn children(self: Object, _: objc.SEL) callconv(.c) ?Object {
            const t = objc.getZig(T, self) orelse return null;
            return t.accessibleChildren();
        }

        fn selectedChildren(self: Object, _: objc.SEL) callconv(.c) ?Object {
            const t = objc.getZig(T, self) orelse return null;
            return a11y.selectedOf(t.accessibleChildren());
        }

        fn pressAt(self: Object, _: objc.SEL, at: Point) callconv(.c) void {
            if (objc.getZig(T, self)) |t| t.pressAt(at);
        }
    };
    const base = [_]objc.MethodSpec{
        .{ .name = "isFlipped", .imp = &yes, .types = "B@:" },
        .{ .name = "drawRect:", .imp = &Imp.draw, .types = "v@:{CGRect={CGPoint=dd}{CGSize=dd}}" },
    };
    const mouse = if (@hasDecl(T, "press")) [_]objc.MethodSpec{
        .{ .name = "acceptsFirstMouse:", .imp = &yesFor, .types = "B@:@" },
        .{ .name = "mouseEntered:", .imp = &Imp.moved, .types = "v@:@" },
        .{ .name = "mouseMoved:", .imp = &Imp.moved, .types = "v@:@" },
        .{ .name = "mouseExited:", .imp = &Imp.exited, .types = "v@:@" },
        .{ .name = "mouseDown:", .imp = &Imp.down, .types = "v@:@" },
        .{ .name = "rightMouseDown:", .imp = &Imp.rightDown, .types = "v@:@" },
        .{ .name = "mouseDragged:", .imp = &Imp.dragged, .types = "v@:@" },
        .{ .name = "mouseUp:", .imp = &Imp.up, .types = "v@:@" },
    } else [_]objc.MethodSpec{};
    const accessible = if (@hasDecl(T, "accessibleChildren")) [_]objc.MethodSpec{
        .{ .name = "isAccessibilityElement", .imp = &yes, .types = "B@:" },
        .{ .name = "accessibilityChildren", .imp = &Imp.children, .types = "@@:" },
        .{ .name = "accessibilitySelectedChildren", .imp = &Imp.selectedChildren, .types = "@@:" },
    } else [_]objc.MethodSpec{};
    const pressable = if (@hasDecl(T, "pressAt")) [_]objc.MethodSpec{
        .{ .name = press_at, .imp = &Imp.pressAt, .types = "v@:{CGPoint=dd}" },
    } else [_]objc.MethodSpec{};
    return objc.defineClass(.{
        .name = name,
        .superclass = "NSView",
        .methods = &(base ++ mouse ++ accessible ++ pressable ++ more[0..more.len].*),
    });
}

/// The selector of a click without a mouse, see `viewClass`.
pub const press_at = "zugriffPressAt:";

pub fn yes(_: Object, _: objc.SEL) callconv(.c) objc.BOOL {
    return true;
}

fn yesFor(_: Object, _: objc.SEL, _: ?Object) callconv(.c) objc.BOOL {
    return true;
}

/// Where the event is in `view`.
fn pointOf(view: Object, event: Object) Point {
    const in_window = objc.msg(Point, event, "locationInWindow", .{});
    return objc.msg(Point, view, "convertPoint:fromView:", .{ in_window, @as(?Object, null) });
}

/// Where the pointer is in `view` now, null outside of what is visible of it.
fn pointerIn(view: Object) ?Point {
    const window = objc.msg(?Object, view, "window", .{}) orelse return null;
    if (!objc.msg(objc.BOOL, window, "isVisible", .{})) return null;
    const in_window = objc.msg(Point, window, "mouseLocationOutsideOfEventStream", .{});
    const at = objc.msg(Point, view, "convertPoint:fromView:", .{ in_window, @as(?Object, null) });
    return if (contains(objc.msg(Rect, view, "visibleRect", .{}), at)) at else null;
}

/// A new view of a class from `viewClass`, `frame` in its parent.
pub fn newView(cls: objc.Class, frame: Rect, zig: *anyopaque) Object {
    const view = objc.msg(Object, objc.msg(Object, cls, "alloc", .{}), "initWithFrame:", .{frame});
    objc.setZig(view, zig);
    return view;
}

/// Tells `view` where the pointer is while it is over the visible part of it,
/// also in a panel of an app that is not active.
pub fn trackPointer(view: Object) void {
    // MouseEnteredAndExited | MouseMoved | ActiveAlways | InVisibleRect
    const options: objc.NSUInteger = 0x01 | 0x02 | 0x80 | 0x200;
    const none: ?Object = null;
    const area = objc.msg(Object, objc.alloc("NSTrackingArea"), "initWithRect:options:owner:userInfo:", .{
        Rect{}, options, view, none,
    });
    defer objc.release(area);
    objc.msg(void, view, "addTrackingArea:", .{area});
}

/// What the pointer is over, and what the button went down on.
pub fn Pointer(comptime Target: type) type {
    return struct {
        const Self = @This();

        over: ?Target = null,
        down: ?Target = null,

        /// Whether the pointer is over something else now.
        pub fn move(p: *Self, to: ?Target) bool {
            if (std.meta.eql(p.over, to)) return false;
            p.over = to;
            return true;
        }

        pub fn press(p: *Self, on: ?Target) void {
            p.down = on;
        }

        /// What was clicked: the button came up where it went down.
        pub fn release(p: *Self, on: ?Target) ?Target {
            defer p.down = null;
            return if (std.meta.eql(p.down, on)) on else null;
        }
    };
}

pub fn addSubview(parent: Object, child: Object) void {
    objc.msg(void, parent, "addSubview:", .{child});
}

/// Draws all of `view` again with the next frame.
pub fn redraw(view: Object) void {
    objc.msg(void, view, "setNeedsDisplay:", .{objc.YES});
}

pub fn setHidden(view: Object, hidden: bool) void {
    if (objc.msg(objc.BOOL, view, "isHidden", .{}) != hidden) objc.msg(void, view, "setHidden:", .{hidden});
}

pub fn setFrame(view: Object, frame: Rect) void {
    if (!std.meta.eql(objc.msg(Rect, view, "frame", .{}), frame)) objc.msg(void, view, "setFrame:", .{frame});
}

/// A view that scrolls `document` up and down, with a bar that lies over the
/// content and shows while it moves. The caller owns it; it owns `document`.
pub const Scroller = struct {
    view: Object,
    clip: Object,
    document: Object,

    pub fn init(document: Object) Scroller {
        const view = objc.msg(Object, objc.alloc("NSScrollView"), "initWithFrame:", .{Rect{}});
        objc.msg(void, view, "setDrawsBackground:", .{objc.NO});
        objc.msg(void, view, "setHasVerticalScroller:", .{objc.YES});
        objc.msg(void, view, "setAutohidesScrollers:", .{objc.YES});
        objc.msg(void, view, "setDocumentView:", .{document});
        const clip = objc.msg(Object, view, "contentView", .{});
        // Tells `document` that other rows are under the pointer now.
        objc.msg(void, clip, "setPostsBoundsChangedNotifications:", .{objc.YES});
        const center = objc.msg(Object, objc.class("NSNotificationCenter"), "defaultCenter", .{});
        objc.msg(void, center, "addObserver:selector:name:object:", .{
            document, objc.sel("zugriffScrolled:"), bounds_changed.*, clip,
        });
        return .{ .view = view, .clip = clip, .document = document };
    }

    pub fn deinit(s: *Scroller) void {
        const center = objc.msg(Object, objc.class("NSNotificationCenter"), "defaultCenter", .{});
        objc.msg(void, center, "removeObserver:", .{s.document});
        objc.msg(void, s.view, "removeFromSuperview", .{});
        objc.release(s.view);
        s.* = undefined;
    }

    pub fn offset(s: Scroller) f32 {
        return @floatCast(objc.msg(Rect, s.clip, "bounds", .{}).origin.y);
    }

    /// Lays the view out in `frame` with `content` points of rows, scrolled
    /// to `y` as far as there is content.
    pub fn place(s: Scroller, frame: Rect, content: f64, y: f64) void {
        // A mouse that has no scroll surface makes AppKit take a bar beside
        // the content.
        const overlay: objc.NSInteger = 1;
        if (objc.msg(objc.NSInteger, s.view, "scrollerStyle", .{}) != overlay)
            objc.msg(void, s.view, "setScrollerStyle:", .{overlay});
        setFrame(s.view, frame);
        const height = @max(content, frame.size.height);
        setFrame(s.document, rect(0, 0, frame.size.width, height));
        const to = std.math.clamp(y, 0, height - frame.size.height);
        if (to == objc.msg(Rect, s.clip, "bounds", .{}).origin.y) return;
        objc.msg(void, s.clip, "scrollToPoint:", .{Point{ .x = 0, .y = to }});
        objc.msg(void, s.view, "reflectScrolledClipView:", .{s.clip});
    }
};

const bounds_changed = @extern(*const Object, .{ .name = "NSViewBoundsDidChangeNotification" });

/// Methods for the class of a `Scroller`'s document. `T` has
/// `scrolled(t, pointer)`, told where the pointer is over the view.
///
/// AppKit would draw a few screens of rows ahead when it has time; drawing a
/// row is quick enough to wait until it comes into view, and an emoji's
/// first picture is not free.
pub fn documentMethods(comptime T: type) []const objc.MethodSpec {
    const Imp = struct {
        fn scrolled(self: Object, _: objc.SEL, _: Object) callconv(.c) void {
            if (objc.getZig(T, self)) |t| t.scrolled(pointerIn(self));
        }

        fn prepare(self: Object, _: objc.SEL, _: Rect) callconv(.c) void {
            const visible = objc.msg(Rect, self, "visibleRect", .{});
            objc.msgSuper(void, self, objc.class("NSView"), "prepareContentInRect:", .{visible});
        }
    };
    return &.{
        .{ .name = "zugriffScrolled:", .imp = &Imp.scrolled, .types = "v@:@" },
        .{ .name = "prepareContentInRect:", .imp = &Imp.prepare, .types = "v@:{CGRect={CGPoint=dd}{CGSize=dd}}" },
    };
}

const testing = std.testing;

test "a rectangle has its left and top edge, not the others" {
    const r = rect(10, 20, 30, 40);
    try testing.expect(contains(r, .{ .x = 10, .y = 20 }));
    try testing.expect(contains(r, .{ .x = 39.5, .y = 59.5 }));
    try testing.expect(!contains(r, .{ .x = 40, .y = 30 }));
    try testing.expect(!contains(r, .{ .x = 20, .y = 60 }));
    try testing.expectEqual(rect(11, 22, 28, 36), inset(r, 1, 2));
}

test "a click goes down and comes up on the same thing" {
    var p: Pointer(usize) = .{};
    try testing.expect(p.move(2) and !p.move(2) and p.move(null));
    p.press(1);
    try testing.expectEqual(@as(?usize, 1), p.release(1));
    try testing.expectEqual(@as(?usize, null), p.release(1));
    p.press(1);
    try testing.expectEqual(@as(?usize, null), p.release(2));
    p.press(null);
    try testing.expectEqual(@as(?usize, null), p.release(null));
}

test "wrapped text is as high as its lines" {
    var style: StyleCache = .init();
    defer style.deinit();
    try testing.expectEqual(@as(f64, 18), wrappedHeight(&style, "kurz", 600, .regular_12));
    const long = "Ein Satz, der in einer schmalen Spalte ganz sicher mehr als eine Zeile braucht.";
    const height = wrappedHeight(&style, long, 200, .regular_12);
    try testing.expect(height > 18);
    try testing.expectEqual(@as(f64, 0), @mod(height, style_mod.wrapped_line_height));
}
