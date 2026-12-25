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
const bitmap_mod = @import("../../mac/bitmap.zig");
const surface_mod = @import("../../mac/surface.zig");
const Surface = surface_mod.Surface;
const Object = objc.Object;
const EmojiCache = @import("emoji_cache.zig").EmojiCache;
const PaletteView = @import("palette_view.zig").PaletteView;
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

/// `NSCompositingOperation`: in place of what is there, and over it.
const copy: objc.NSUInteger = 1;
const source_over: objc.NSUInteger = 2;
extern "c" fn NSRectFillUsingOperation(r: Rect, operation: objc.NSUInteger) void;
extern "c" fn NSIntersectionRect(a: Rect, b: Rect) Rect;
extern "c" fn CGContextConvertSizeToDeviceSpace(context: Object, size: objc.CGSize) objc.CGSize;
extern "c" fn CGContextSaveGState(context: Object) void;
extern "c" fn CGContextRestoreGState(context: Object) void;
extern "c" fn CGContextClipToRect(context: Object, r: Rect) void;
extern "c" fn CGContextTranslateCTM(context: Object, x: objc.CGFloat, y: objc.CGFloat) void;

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
    icon: Icon,
};

/// An `NSImage`, and the file it comes from.
pub const Icon = struct { image: Object, path: []const u8 };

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

/// Everything a view draws, as a number.
pub const Digest = std.hash.Wyhash;

/// Where a view draws and what with: AppKit's current graphics context, or
/// nothing but a digest of it, which says whether it is another picture than
/// the last one.
pub const Canvas = struct {
    style: *StyleCache,
    emoji_tiles: *EmojiCache,
    /// Whose points the rectangles are in.
    view: Object,
    /// Pixels per point.
    scale: f64,
    /// Nothing was drawn yet and the pixels are transparent (`base`).
    is_clear: bool = false,
    digest: ?*Digest = null,

    /// In the current graphics context.
    pub fn begin(v: *PaletteView, view: Object) Canvas {
        const unit = CGContextConvertSizeToDeviceSpace(currentContext(), .{ .width = 1, .height = 1 });
        return of(v, view, @max(1, @abs(unit.height)));
    }

    fn of(v: *PaletteView, view: Object, scale: f64) Canvas {
        return .{ .style = &v.style, .emoji_tiles = &v.emoji_tiles, .view = view, .scale = scale };
    }

    fn currentContext() Object {
        const current = objc.msg(?Object, objc.class("NSGraphicsContext"), "currentContext", .{});
        return objc.msg(Object, current.?, "CGContext", .{});
    }

    const Step = enum { base, fill, round, stroke, line, lines, emoji, search, image, scrolled };

    /// Takes note of a step and all it depends on. False when it has to be
    /// drawn instead.
    fn notes(c: Canvas, step: Step, args: anytype) bool {
        const digest = c.digest orelse return false;
        digest.update(&.{@backingInt(step)});
        inline for (args) |arg| switch (@TypeOf(arg)) {
            []const u8 => {
                digest.update(std.mem.asBytes(&arg.len));
                digest.update(arg);
            },
            f64, Rect => digest.update(std.mem.asBytes(&arg)),
            else => digest.update(&.{@backingInt(arg)}),
        };
        return true;
    }

    /// The first colour in `r`, below everything else there.
    pub fn base(c: Canvas, r: Rect, paint: Paint) void {
        if (c.notes(.base, .{ r, paint })) return;
        c.set(paint);
        // Over nothing both are the same, and only one has to look.
        NSRectFillUsingOperation(r, if (c.is_clear) copy else source_over);
    }

    /// Draws what of `list` the scroller shows, `list.draw(canvas, area)` in
    /// the points of its document. `c` is the canvas of the scroller's parent.
    pub fn scrolled(c: Canvas, s: Scroller, list: anytype) void {
        const frame = objc.msg(Rect, s.view, "frame", .{});
        const top = c.snap(s.offset());
        const area = rect(0, top, frame.size.width, frame.size.height);
        var inner = c;
        inner.view = s.document;
        if (c.notes(.scrolled, .{ frame, top })) return list.draw(inner, area);
        const context = currentContext();
        CGContextSaveGState(context);
        defer CGContextRestoreGState(context);
        CGContextClipToRect(context, frame);
        CGContextTranslateCTM(context, frame.origin.x, frame.origin.y - top);
        list.draw(inner, area);
    }

    pub fn fill(c: Canvas, r: Rect, paint: Paint) void {
        if (c.notes(.fill, .{ r, paint })) return;
        c.set(paint);
        NSRectFillUsingOperation(r, source_over);
    }

    pub fn fillRounded(c: Canvas, r: Rect, radius: f64, paint: Paint) void {
        if (c.notes(.round, .{ r, radius, paint })) return;
        c.set(paint);
        objc.msg(void, roundedPath(r, radius), "fill", .{});
    }

    /// A line of one point along the inside of `r`.
    pub fn strokeRounded(c: Canvas, r: Rect, radius: f64, paint: Paint) void {
        if (c.notes(.stroke, .{ r, radius, paint })) return;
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
        if (c.notes(.line, .{ str, r, o.font, o.paint, o.alignment })) return;
        const face = c.style.face(o.font);
        const top = r.origin.y + (r.size.height - face.lineHeight()) / 2;
        const baseline = c.snap(top + face.leading / 2 + face.ascent);
        c.style.drawLine(str, rect(r.origin.x, baseline, r.size.width, 0), o.font, o.paint, o.alignment);
        if (c.style.log) |log| log.add(str, c.view, rect(r.origin.x, top, r.size.width, face.lineHeight()));
    }

    /// Text in as many lines as it needs; `wrappedHeight` says how many.
    pub fn wrapped(c: Canvas, str: []const u8, r: Rect, font: Font, paint: Paint) void {
        if (c.notes(.lines, .{ str, r, font, paint })) return;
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
        if (c.notes(.emoji, .{ glyph, r, font })) return;
        const face = c.style.face(font);
        // The small ones hang a point lower in their line than the large one.
        const lift: f64 = if (font == .emoji_32) 0 else 1;
        const baseline = c.snap(r.origin.y + (r.size.height + face.ascent - face.descent) / 2 - lift);
        const tile = c.emoji_tiles.get(c.style, glyph, font, c.scale) orelse return;
        const x = c.snap(r.origin.x + (r.size.width - tile.size.width) / 2);
        const at = rect(x, baseline - tile.baseline, tile.size.width, tile.size.height);
        bitmap_mod.drawImage(currentContext(), tile.image, at);
    }

    /// The magnifying glass, `side` points square: a ring and a handle,
    /// drawn on 16 units.
    pub fn searchIcon(c: Canvas, x: f64, y: f64, side: f64, paint: Paint) void {
        if (c.notes(.search, .{ x, y, side, paint })) return;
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

    pub fn icon(c: Canvas, picture: Icon, r: Rect) void {
        // Not the image itself: a later one may have its address.
        if (c.notes(.image, .{ picture.path, r })) return;
        objc.msg(void, picture.image, "drawInRect:", .{r});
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
        c.drawTile(tileRect(r), m.tile);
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

    fn drawTile(c: Canvas, r: Rect, t: Tile) void {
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
            .icon => |picture| c.icon(picture, r),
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
/// - for a view with a picture of its own, `draw(t, canvas, area)`, and
///   `picture`, the digest of the one its layer has, null at first,
/// - for the mouse `hover(t, at)`, null when the pointer left, and
///   `press`, `drag` and `release(t, press)`,
/// - for assistive apps `accessibleChildren(t)`, an `NSArray`, and
///   `pressAt(t, at)`, a click without a mouse, where something can be
///   clicked.
///
/// What it does not declare stays as AppKit has it. `more` are further methods.
pub fn viewClass(comptime T: type, comptime name: [:0]const u8, comptime more: []const objc.MethodSpec) objc.Class {
    const Imp = struct {
        /// Only where there is no layer: a picture for the tests.
        fn draw(self: Object, _: objc.SEL, dirty: Rect) callconv(.c) void {
            const t = objc.getZig(T, self) orelse return;
            const pool = objc.Pool.push();
            defer pool.pop();
            // AppKit hands out more than the view: it does not clip views.
            const bounds = objc.msg(Rect, self, "bounds", .{});
            const inside = NSIntersectionRect(dirty, bounds);
            if (inside.size.width > 0) t.draw(.begin(t.owner, self), inside);
        }

        /// Gives the layer a new picture if the view would draw another one.
        fn update(self: Object, _: objc.SEL) callconv(.c) void {
            const t = objc.getZig(T, self) orelse return;
            const pool = objc.Pool.push();
            defer pool.pop();
            // AppKit asks hidden views too; what shows one has it draw again.
            if (objc.msg(objc.BOOL, self, "isHidden", .{})) return;
            const layer = objc.msg(?Object, self, "layer", .{}) orelse return;
            const bounds = objc.msg(Rect, self, "bounds", .{});
            const scale = objc.msg(objc.CGFloat, layer, "contentsScale", .{});
            var digest: Digest = .init(0);
            digest.update(std.mem.asBytes(&bounds.size));
            digest.update(std.mem.asBytes(&scale));
            var canvas: Canvas = .of(t.owner, self, scale);
            canvas.digest = &digest;
            t.draw(canvas, bounds);
            const picture = digest.final();
            if (t.picture == picture and isThere(self, layer)) return;
            // A new one each time: the window server may still read the last.
            var surface = Surface.init(bounds.size, scale) orelse return;
            defer surface.deinit();
            surface.begin();
            canvas.digest = null;
            canvas.is_clear = true;
            t.draw(canvas, bounds);
            surface.end();
            objc.msg(void, layer, "setContents:", .{surface.memory});
            t.picture = picture;
        }

        /// Whether the layer still has its picture. It stays from now on if
        /// it comes on screen; AppKit also asks for hidden panels.
        fn isThere(self: Object, layer: Object) bool {
            const memory = objc.msg(?Object, layer, "contents", .{}) orelse return false;
            const window = objc.msg(?Object, self, "window", .{}) orelse return false;
            const on_screen = objc.msg(objc.BOOL, window, "isVisible", .{});
            return surface_mod.mark(memory, if (on_screen) .needed else .unchanged) != .gone;
        }

        /// On a screen with other pixels.
        fn rescaled(self: Object, _: objc.SEL) callconv(.c) void {
            objc.msgSuper(void, self, objc.class("NSView"), "viewDidChangeBackingProperties", .{});
            redraw(self);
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
    };
    const drawn = if (@hasField(T, "picture")) [_]objc.MethodSpec{
        .{ .name = "drawRect:", .imp = &Imp.draw, .types = "v@:{CGRect={CGPoint=dd}{CGSize=dd}}" },
        .{ .name = "wantsUpdateLayer", .imp = &yes, .types = "B@:" },
        .{ .name = "updateLayer", .imp = &Imp.update, .types = "v@:" },
        .{ .name = "viewDidChangeBackingProperties", .imp = &Imp.rescaled, .types = "v@:" },
    } else [_]objc.MethodSpec{};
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
        .methods = &(base ++ drawn ++ mouse ++ accessible ++ pressable ++ more[0..more.len].*),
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
pub fn pointerIn(view: Object) ?Point {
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

/// Has `view` look with the next frame whether it draws something else now.
pub fn redraw(view: Object) void {
    objc.msg(void, view, "setNeedsDisplay:", .{objc.YES});
}

/// Says what may become of the picture of a view nobody sees. If it goes,
/// the view draws it again when it is asked next.
pub fn markPicture(view: Object, state: surface_mod.State) void {
    const layer = objc.msg(?Object, view, "layer", .{}) orelse return;
    if (objc.msg(?Object, layer, "contents", .{})) |memory| _ = surface_mod.mark(memory, state);
}

pub fn setHidden(view: Object, hidden: bool) void {
    if (objc.msg(objc.BOOL, view, "isHidden", .{}) != hidden) objc.msg(void, view, "setHidden:", .{hidden});
}

pub fn setFrame(view: Object, frame: Rect) void {
    if (!std.meta.eql(objc.msg(Rect, view, "frame", .{}), frame)) objc.msg(void, view, "setFrame:", .{frame});
}

/// A view that scrolls `document` up and down, with a bar that lies over the
/// content and shows while it moves. Before the first move there is none
/// (`showBar`). The caller owns it; it owns `document`.
pub const Scroller = struct {
    view: Object,
    clip: Object,
    document: Object,

    pub fn init(document: Object) Scroller {
        const view = objc.msg(Object, objc.alloc("NSScrollView"), "initWithFrame:", .{Rect{}});
        objc.msg(void, view, "setDrawsBackground:", .{objc.NO});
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

    /// Something scrolled. AppKit would show the bar with every show of the
    /// panel and fade it out again: 30 frames of work for each.
    pub fn showBar(s: Scroller) void {
        if (objc.msg(objc.BOOL, s.view, "hasVerticalScroller", .{})) return;
        const window = objc.msg(?Object, s.view, "window", .{}) orelse return;
        if (!objc.msg(objc.BOOL, window, "isVisible", .{})) return;
        objc.msg(void, s.view, "setHasVerticalScroller:", .{objc.YES});
        objc.msg(void, s.view, "flashScrollers", .{});
    }

    pub fn hideBar(s: Scroller) void {
        if (objc.msg(objc.BOOL, s.view, "hasVerticalScroller", .{}))
            objc.msg(void, s.view, "setHasVerticalScroller:", .{objc.NO});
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
/// `scrolled(t, pointer)`, told where the pointer is over the view. The
/// document takes clicks and says how far to scroll; what is seen of it, the
/// view below the scroller draws (`Canvas.scrolled`).
pub fn documentMethods(comptime T: type) []const objc.MethodSpec {
    const Imp = struct {
        fn scrolled(self: Object, _: objc.SEL, _: Object) callconv(.c) void {
            if (objc.getZig(T, self)) |t| t.scrolled(pointerIn(self));
        }
    };
    return &.{
        .{ .name = "zugriffScrolled:", .imp = &Imp.scrolled, .types = "v@:@" },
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
