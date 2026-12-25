//! The AppKit palette offscreen, for the tests and the pictures of its
//! states: `Picture` renders a view that is in no window, `Offscreen`
//! drives one with keys and the mouse.
//!
//! Nothing comes on screen, and no key or click goes through the system:
//! the events are made here and handed to the panel's own methods.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("../../mac/objc.zig");
const App = @import("../../mac/app.zig").App;
const Panel = @import("../../mac/panel.zig").Panel;
const palette = @import("../palette.zig");
const a11y = @import("a11y.zig");
const draw = @import("draw.zig");
const style = @import("style.zig");
const palette_view = @import("palette_view.zig");
const PaletteView = palette_view.PaletteView;
const Object = objc.Object;
const Key = palette.Key;
const Mods = palette.Mods;

/// Pixels per point, as on a Retina screen.
pub const scale = 2;
pub const pixels_wide = palette_view.width * scale;
pub const pixels_high = palette_view.height * scale;

/// What the palette's transparent surfaces lie on: the theme's background,
/// opaque, in place of the blurred screen behind the panel.
const ground: [4]u8 = .{ 0x10, 0x11, 0x16, 0xff };

/// A rendered palette, sRGB, `scale` pixels per point.
pub const Picture = struct {
    /// `NSBitmapImageRep`.
    bitmap: Object,

    /// Draws the palette as `view` shows it now. Main thread.
    pub fn of(view: *PaletteView) error{NoBitmap}!Picture {
        const pool = objc.Pool.push();
        defer pool.pop();
        const bitmap_init = "initWithBitmapDataPlanes:pixelsWide:pixelsHigh:bitsPerSample:samplesPerPixel:" ++
            "hasAlpha:isPlanar:colorSpaceName:bytesPerRow:bitsPerPixel:";
        const untagged = objc.msg(?Object, objc.alloc("NSBitmapImageRep"), bitmap_init, .{
            @as(?*anyopaque, null), // planes: allocated by the bitmap
            @as(objc.NSInteger, pixels_wide),
            @as(objc.NSInteger, pixels_high),
            @as(objc.NSInteger, 8), // bits per sample
            @as(objc.NSInteger, 4), // samples per pixel
            objc.YES, // alpha
            objc.NO, // planar
            objc.nsString("NSCalibratedRGBColorSpace"),
            @as(objc.NSInteger, pixels_wide * 4), // bytes per row
            @as(objc.NSInteger, 32), // bits per pixel
        }) orelse return error.NoBitmap;
        defer objc.release(untagged);
        const srgb = objc.msg(Object, objc.class("NSColorSpace"), "sRGBColorSpace", .{});
        const bitmap = objc.msg(?Object, untagged, "bitmapImageRepByRetaggingWithColorSpace:", .{srgb}) orelse
            return error.NoBitmap;
        const size: objc.CGSize = .{ .width = palette_view.width, .height = palette_view.height };
        objc.msg(void, bitmap, "setSize:", .{size});
        const picture: Picture = .{ .bitmap = bitmap };
        const bytes = picture.data() orelse return error.NoBitmap;
        @memset(std.mem.bytesAsSlice([4]u8, bytes), ground);
        const all = draw.rect(0, 0, size.width, size.height);
        objc.msg(void, view.root, "cacheDisplayInRect:toBitmapImageRep:", .{ all, bitmap });
        objc.retain(bitmap);
        return picture;
    }

    pub fn deinit(p: *Picture) void {
        objc.release(p.bitmap);
        p.* = undefined;
    }

    /// Every pixel, red, green, blue and alpha, from the top left.
    pub fn data(p: Picture) ?[]u8 {
        const bytes = objc.msg(?[*]u8, p.bitmap, "bitmapData", .{}) orelse return null;
        return bytes[0 .. pixels_wide * pixels_high * 4];
    }

    /// The picture as a PNG file's bytes, in `gpa`.
    pub fn png(p: Picture, gpa: Allocator) ![]u8 {
        const pool = objc.Pool.push();
        defer pool.pop();
        const file_type: objc.NSUInteger = 4; // NSBitmapImageFileTypePNG
        const none = objc.msg(Object, objc.class("NSDictionary"), "dictionary", .{});
        const encoded = objc.msg(?Object, p.bitmap, "representationUsingType:properties:", .{ file_type, none }) orelse
            return error.NotEncoded;
        const bytes = objc.msg(?[*]const u8, encoded, "bytes", .{}) orelse return error.NotEncoded;
        const copy = try gpa.dupe(u8, bytes[0..objc.msg(objc.NSUInteger, encoded, "length", .{})]);
        return copy;
    }

    pub fn write(p: Picture, gpa: Allocator, io: std.Io, path: []const u8) !void {
        const bytes = try p.png(gpa);
        defer gpa.free(bytes);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = bytes });
    }
};

/// A palette in a panel that is never ordered front: its field has the
/// keyboard of that panel, so typing, the caret, the selection and input
/// methods work as on screen.
pub const Offscreen = struct {
    gpa: Allocator,
    app: *App,
    panel: *Panel,
    view: *PaletteView,
    /// What the last frame drew (`frame`).
    log: style.TextLog,
    /// Whether the panel reported a changed keyboard or a close: never,
    /// without a screen.
    reported: bool = false,

    /// In place: the panel and the view point at `o`. `p` has to outlive it.
    pub fn init(o: *Offscreen, gpa: Allocator, p: *palette.Palette) !void {
        const app: *App = try .create(gpa, .prohibited);
        errdefer app.destroy();
        const panel: *Panel = try .create(gpa, p, .{ .ctx = o, .on_key = keyChanged, .on_close = closed });
        o.* = .{ .gpa = gpa, .app = app, .panel = panel, .view = panel.view, .log = .init(gpa) };
        o.view.style.log = &o.log;
        p.query.focus();
        o.view.sync();
    }

    pub fn deinit(o: *Offscreen) void {
        o.panel.close();
        o.app.destroy();
        o.log.deinit();
        o.* = undefined;
    }

    fn keyChanged(ctx: *anyopaque, _: bool) void {
        const o: *Offscreen = @ptrCast(@alignCast(ctx));
        o.reported = true;
    }

    fn closed(ctx: *anyopaque) void {
        const o: *Offscreen = @ptrCast(@alignCast(ctx));
        o.reported = true;
    }

    /// Brings the view to the palette's state and draws it.
    pub fn frame(o: *Offscreen) !Picture {
        o.view.sync();
        return o.redraw();
    }

    /// Draws the view again as it is, as AppKit does when the pointer moves
    /// over a row; also the parts that look as before.
    pub fn redraw(o: *Offscreen) !Picture {
        o.forget();
        const picture: Picture = try .of(o.view);
        return picture;
    }

    /// Every part draws again when it is asked next, and notes its texts.
    pub fn forget(o: *Offscreen) void {
        o.log.clear();
        o.view.header.picture = null;
        o.view.body.picture = null;
        o.view.emoji.picture = null;
        o.view.footer.picture = null;
    }

    // What is on screen.

    /// Where the next frame draws exactly `str`, in points from the panel's
    /// top left; null when it does not. The query itself is AppKit's to
    /// draw: ask the palette for it.
    pub fn findText(o: *Offscreen, str: []const u8) !?draw.Rect {
        var picture = try o.frame();
        picture.deinit();
        return for (o.log.entries.items) |e| {
            if (std.mem.eql(u8, e.str, str))
                break objc.msg(draw.Rect, e.view, "convertRect:toView:", .{ e.rect, o.view.root });
        } else null;
    }

    pub fn hasText(o: *Offscreen, str: []const u8) !bool {
        return try o.findText(str) != null;
    }

    /// Whether some text of the next frame has `part` in it.
    pub fn containsText(o: *Offscreen, part: []const u8) !bool {
        var picture = try o.frame();
        picture.deinit();
        return for (o.log.entries.items) |e| {
            if (std.mem.find(u8, e.str, part) != null) break true;
        } else false;
    }

    /// What the field on screen holds.
    pub fn fieldText(o: *const Offscreen) []const u8 {
        return objc.fromNSString(objc.msg(?Object, o.view.header.editor, "string", .{}));
    }

    // Assistive apps.

    /// A row or a text an assistive app finds.
    pub const Found = struct {
        kind: enum { row, text },
        /// The label of a row, the value of a text.
        str: []const u8,
        selected: bool,
        /// In points from the panel's top left.
        place: draw.Rect,
    };

    /// The rows and texts in the panel, as an assistive app comes to them
    /// from the window down. The list and its strings are in `a`.
    pub fn accessible(o: *Offscreen, a: Allocator) ![]const Found {
        const pool = objc.Pool.push();
        defer pool.pop();
        var found: std.ArrayList(Found) = .empty;
        try o.collect(a, &found, o.panel.window);
        return found.items;
    }

    fn collect(o: *Offscreen, a: Allocator, found: *std.ArrayList(Found), parent: Object) !void {
        const children = objc.msg(?Object, parent, "accessibilityChildren", .{}) orelse return;
        for (0..objc.msg(objc.NSUInteger, children, "count", .{})) |i| {
            const child = objc.msg(Object, children, "objectAtIndex:", .{i});
            const role = objc.fromNSString(objc.msg(?Object, child, "accessibilityRole", .{}));
            const is_row = std.mem.eql(u8, role, "AXButton");
            if (!is_row and !std.mem.eql(u8, role, "AXStaticText")) {
                try o.collect(a, found, child);
                continue;
            }
            const str = if (is_row)
                objc.msg(?Object, child, "accessibilityLabel", .{})
            else
                objc.msg(?Object, child, "accessibilityValue", .{});
            const on_screen = objc.msg(draw.Rect, child, "accessibilityFrame", .{});
            const in_window = objc.msg(draw.Rect, o.panel.window, "convertRectFromScreen:", .{on_screen});
            const nowhere: ?Object = null;
            try found.append(a, .{
                .kind = if (is_row) .row else .text,
                .str = try a.dupe(u8, objc.fromNSString(str)),
                .selected = objc.msg(objc.BOOL, child, "isAccessibilitySelected", .{}),
                .place = objc.msg(draw.Rect, o.view.root, "convertRect:fromView:", .{ in_window, nowhere }),
            });
        }
    }

    // Keys.

    /// Types `str`, a character at a time.
    pub fn typeText(o: *Offscreen, str: []const u8) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        var i: usize = 0;
        while (i < str.len) {
            const n = std.unicode.utf8ByteSequenceLength(str[i]) catch 1;
            o.view.header.insert(str[i..][0..n]);
            i += n;
        }
    }

    pub fn key(o: *Offscreen, k: Key, m: Mods) void {
        const code: c_ushort, const chars = switch (k) {
            .enter => .{ 36, "\r" },
            .escape => .{ 53, "\x1b" },
            .tab => .{ 48, if (m.shift) "\x19" else "\t" },
            .backspace => .{ 51, "\x7f" },
            .delete => .{ 117, "\u{f728}" },
            .up => .{ 126, "\u{f700}" },
            .down => .{ 125, "\u{f701}" },
            .left => .{ 123, "\u{f702}" },
            .right => .{ 124, "\u{f703}" },
        };
        o.press(code, chars, chars, m);
    }

    /// A letter or digit with modifiers, `ch` as on its key.
    pub fn chord(o: *Offscreen, ch: u8, m: Mods) void {
        // With ⌃, `characters` is the control character: ⌃P is 0x10.
        const char = if (m.ctrl) ch & 0x1f else ch;
        o.press(0, &.{char}, &.{ch}, m);
    }

    /// As AppKit does it: first the panel is asked, then the field editor.
    fn press(o: *Offscreen, code: c_ushort, chars: []const u8, plain: []const u8, m: Mods) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        const make_event = "keyEventWithType:location:modifierFlags:timestamp:windowNumber:context:" ++
            "characters:charactersIgnoringModifiers:isARepeat:keyCode:";
        const event = objc.msg(Object, objc.class("NSEvent"), make_event, .{
            @as(objc.NSUInteger, 10), // NSEventTypeKeyDown
            objc.CGPoint{},
            flagsOf(m),
            @as(f64, 0), // timestamp
            objc.msg(objc.NSInteger, o.panel.window, "windowNumber", .{}),
            @as(?Object, null), // context
            objc.nsString(chars),
            objc.nsString(plain),
            objc.NO,
            code,
        });
        if (objc.msg(objc.BOOL, o.panel.window, "performKeyEquivalent:", .{event})) return;
        objc.msg(void, o.view.header.editor, "keyDown:", .{event});
    }

    // The mouse. Points from the panel's top left.

    pub fn click(o: *Offscreen, x: f64, y: f64) void {
        o.mouse(.down, x, y, .{});
        o.mouse(.up, x, y, .{});
    }

    /// Clicks the middle of a text.
    pub fn clickText(o: *Offscreen, str: []const u8) !void {
        const at = try o.findText(str) orelse return error.NoSuchText;
        o.click(at.origin.x + at.size.width / 2, at.origin.y + at.size.height / 2);
    }

    /// What the mouse does, as an `NSEventType`.
    pub const Mouse = enum(objc.NSUInteger) { down = 1, up = 2, right_down = 3, moved = 5, dragged = 6 };

    pub fn mouse(o: *Offscreen, kind: Mouse, x: f64, y: f64, m: Mods) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        const make_event = "mouseEventWithType:location:modifierFlags:timestamp:windowNumber:context:" ++
            "eventNumber:clickCount:pressure:";
        const event = objc.msg(Object, objc.class("NSEvent"), make_event, .{
            @backingInt(kind),
            objc.CGPoint{ .x = x, .y = palette_view.height - y },
            flagsOf(m),
            @as(f64, 0), // timestamp
            objc.msg(objc.NSInteger, o.panel.window, "windowNumber", .{}),
            @as(?Object, null), // context
            @as(objc.NSInteger, 0), // event number
            @as(objc.NSInteger, 1), // click count
            @as(f32, 1), // pressure
        });
        // In the coordinates of the root's parent, which is not flipped.
        const in_parent: objc.CGPoint = .{ .x = x, .y = palette_view.height - y };
        const target = objc.msg(?Object, o.view.root, "hitTest:", .{in_parent}) orelse return;
        switch (kind) {
            .down => objc.msg(void, target, "mouseDown:", .{event}),
            .up => objc.msg(void, target, "mouseUp:", .{event}),
            .right_down => objc.msg(void, target, "rightMouseDown:", .{event}),
            .moved => objc.msg(void, target, "mouseMoved:", .{event}),
            .dragged => objc.msg(void, target, "mouseDragged:", .{event}),
        }
    }

    /// Lets the time pass that a cell has to be held down.
    pub fn holdLongEnough(o: *Offscreen) void {
        if (o.view.emoji.cells.timer) |timer| objc.msg(void, timer, "fire", .{});
    }
};

/// What assistive apps are told of an `Offscreen`. Its panel can be shown
/// and hidden meanwhile: the window says it is on screen and never gets
/// there. Nothing is spoken; it all ends here.
pub const Listener = struct {
    pub const Said = struct {
        str: []const u8,
        /// `NSAccessibilityPriorityLevel`.
        priority: objc.NSInteger,
        /// The labels of the selected rows in the view the change was told of.
        selected: []const []const u8,
    };

    o: *Offscreen,
    arena: std.heap.ArenaAllocator,
    said: std.ArrayList(Said) = .empty,
    selected: []const []const u8 = &.{},
    failed: bool = false,
    on_screen: bool = false,

    var listening: ?*Listener = null;

    /// In place, until `stop`; one at a time.
    pub fn start(l: *Listener, o: *Offscreen) void {
        l.* = .{ .o = o, .arena = .init(o.gpa) };
        const cls = objc.defineClass(.{ .name = "ZugriffPanelAsIfOnScreen", .superclass = "ZugriffPanel", .methods = &.{
            .{ .name = "isVisible", .imp = &isVisible, .types = "B@:" },
            .{ .name = "makeKeyAndOrderFront:", .imp = &orderFront, .types = "v@:@" },
            .{ .name = "orderOut:", .imp = &orderOut, .types = "v@:@" },
        } });
        _ = object_setClass(o.panel.window, cls);
        listening = l;
        a11y.post = &told;
    }

    pub fn stop(l: *Listener) void {
        a11y.post = &objc.postAccessibilityNotification;
        listening = null;
        _ = object_setClass(l.o.panel.window, objc.class("ZugriffPanel"));
        l.arena.deinit();
        l.* = undefined;
    }

    /// What was said since the last call.
    pub fn take(l: *Listener) ![]const Said {
        if (l.failed) return error.NotUnderstood;
        return l.said.toOwnedSlice(l.arena.allocator());
    }

    fn isVisible(_: Object, _: objc.SEL) callconv(.c) objc.BOOL {
        return if (listening) |l| l.on_screen else false;
    }

    fn orderFront(_: Object, _: objc.SEL, _: ?Object) callconv(.c) void {
        if (listening) |l| l.on_screen = true;
    }

    fn orderOut(_: Object, _: objc.SEL, _: ?Object) callconv(.c) void {
        if (listening) |l| l.on_screen = false;
    }

    fn told(element: Object, notification: Object, info: ?Object) void {
        const l = listening orelse return;
        l.hear(element, objc.fromNSString(notification), info) catch {
            l.failed = true;
        };
    }

    fn hear(l: *Listener, element: Object, notification: []const u8, info: ?Object) !void {
        const a = l.arena.allocator();
        if (std.mem.eql(u8, notification, "AXSelectedChildrenChanged")) {
            // An app may look at everything at once.
            _ = try l.o.accessible(a);
            const rows = objc.msg(?Object, element, "accessibilitySelectedChildren", .{}) orelse return error.NoRows;
            const labels = try a.alloc([]const u8, objc.msg(objc.NSUInteger, rows, "count", .{}));
            for (labels, 0..) |*label, i| {
                const row = objc.msg(Object, rows, "objectAtIndex:", .{i});
                label.* = try a.dupe(u8, objc.fromNSString(objc.msg(?Object, row, "accessibilityLabel", .{})));
            }
            l.selected = labels;
            return;
        }
        const words = objc.msg(?Object, info.?, "objectForKey:", .{objc.nsString("AXAnnouncementKey")});
        const priority = objc.msg(?Object, info.?, "objectForKey:", .{objc.nsString("AXPriorityKey")}) orelse
            return error.NoPriority;
        try l.said.append(a, .{
            .str = try a.dupe(u8, objc.fromNSString(words)),
            .priority = objc.msg(objc.NSInteger, priority, "integerValue", .{}),
            .selected = l.selected,
        });
    }
};

extern "c" fn object_setClass(obj: Object, cls: objc.Class) ?objc.Class;

fn flagsOf(m: Mods) objc.NSUInteger {
    const bits = [_]struct { bool, objc.NSUInteger }{
        .{ m.shift, 1 << 17 },
        .{ m.ctrl, 1 << 18 },
        .{ m.alt, 1 << 19 },
        .{ m.cmd, 1 << 20 },
    };
    var flags: objc.NSUInteger = 0;
    for (bits) |bit| if (bit[0]) {
        flags |= bit[1];
    };
    return flags;
}

const testing = std.testing;
const theme = @import("../theme.zig");
const help_view = @import("../help_view.zig");
const emoji_view = @import("../emoji_view.zig");
const TestPalette = palette.TestPalette;

/// A palette and its view in no window, for one test.
const Still = struct {
    t: TestPalette,
    app: *App,
    view: *PaletteView,

    fn init(s: *Still) !void {
        s.app = try .create(testing.allocator, .prohibited);
        errdefer s.app.destroy();
        try s.t.init(&.{
            .{ .title = "Bär", .subtitle = "/Applications", .action = .{ .launch_application = "/a" } },
            .{
                .title = "Zed",
                .icon = .{ .path = "/zed.png", .png = &style.tiny_png },
                .action = .{ .launch_application = "/z" },
            },
        });
        errdefer s.t.deinit();
        s.view = try .create(testing.allocator, &s.t.palette);
    }

    fn deinit(s: *Still) void {
        s.view.destroy();
        s.t.deinit();
        s.app.destroy();
        s.* = undefined;
    }

    fn picture(s: *Still) !Picture {
        s.view.sync();
        const drawn: Picture = try .of(s.view);
        return drawn;
    }
};

/// The pixels of `area`, in points.
const Pixels = struct {
    data: []const [4]u8,
    area: draw.Rect,
    i: usize = 0,

    fn of(p: Picture, area: draw.Rect) Pixels {
        return .{ .data = std.mem.bytesAsSlice([4]u8, p.data().?), .area = area };
    }

    fn next(it: *Pixels) ?[4]u8 {
        const wide: usize = @trunc(it.area.size.width * scale);
        const high: usize = @trunc(it.area.size.height * scale);
        if (it.i == wide * high) return null;
        defer it.i += 1;
        const x = @as(usize, @trunc(it.area.origin.x * scale)) + it.i % wide;
        const y = @as(usize, @trunc(it.area.origin.y * scale)) + it.i / wide;
        return it.data[y * pixels_wide + x];
    }

    /// Whether some pixel is much redder than it is blue, as every yellow
    /// face and no surface or text of the theme is.
    fn hasYellow(it: Pixels) bool {
        var pixels = it;
        while (pixels.next()) |px| if (px[0] > 200 and px[0] -| px[2] > 120) return true;
        return false;
    }

    /// Whether some pixel is as light as text.
    fn hasText(it: Pixels) bool {
        var pixels = it;
        while (pixels.next()) |px| if (px[0] > 200 and px[1] > 200 and px[2] > 200) return true;
        return false;
    }
};

test "every screen draws without a window and leaves nothing behind" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    var s: Still = undefined;
    try s.init();
    defer s.deinit();
    const p = &s.t.palette;
    const body = draw.rect(20, 70, 600, 300);
    const queries = [_][]const u8{
        "",  "b", "xylofon", "12 * 3", "1 / 0",
        "100 € in $",
        "=", "?", ":",       ":qqqq",  "/tmp",
    };
    for (queries) |query| {
        try p.reset();
        try p.setQuery(query);
        var drawn = try s.picture();
        defer drawn.deinit();
        try testing.expect(Pixels.of(drawn, body).hasText() or std.mem.startsWith(u8, query, ":"));
        try testing.expect(objc.msg(?Object, s.view.root, "window", .{}) == null);
        // Opaque: the ground lies below everything.
        try testing.expectEqual(@as(u8, 255), drawn.data().?[3]);
    }
    try p.reset();
    try testing.expect(try p.preparePaste("Hotel 3 * 129\nTaxi 38\nTrinkgeld") == .block_set);
    var sheet = try s.picture();
    defer sheet.deinit();
    try testing.expect(Pixels.of(sheet, draw.rect(20, 335, 100, 40)).hasText());
    var buf: [64]u8 = undefined;
    const file = try std.mem.print(&buf, "/tmp/zugriff-offscreen-{d}.png", .{std.c.getpid()});
    try sheet.write(testing.allocator, testing.io, file);
    defer std.Io.Dir.cwd().deleteFile(testing.io, file) catch {};
    const png = try std.Io.Dir.cwd().readFileAlloc(testing.io, file, testing.allocator, .limited(1 << 24));
    defer testing.allocator.free(png);
    try testing.expect(std.mem.startsWith(u8, png, "\x89PNG"));
}

test "emoji are drawn in colour" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    var s: Still = undefined;
    try s.init();
    defer s.deinit();
    const p = &s.t.palette;
    const k = &p.emoji;
    const grid_top = theme.header_height + 1 + emoji_view.category_bar_height + 1;
    try p.showEmoji();
    var grid = try s.picture();
    defer grid.deinit();
    // 😃, the second cell: the first one is selected and has a yellow frame.
    const at = emoji_view.cellRect(k, 1).?;
    try testing.expect(Pixels.of(grid, draw.rect(at.x, grid_top + at.y, at.w, at.h)).hasYellow());
    try testing.expect(!Pixels.of(grid, draw.rect(at.x + at.w, grid_top + at.y, 3, at.h)).hasYellow());
    // The first tab, and the preview in the footer.
    try testing.expect(Pixels.of(grid, draw.rect(12, theme.header_height + 5, 30, 28)).hasYellow());
    try testing.expect(Pixels.of(grid, draw.rect(16, 390, 16, 24)).hasYellow());
    // The tile of the emoji topic of the help, below six others.
    try p.setQuery("");
    try p.reset();
    try p.setQuery("?");
    var help = try s.picture();
    defer help.deinit();
    const tile = theme.header_height + 1 + 5 * theme.row_height + 9;
    try testing.expect(Pixels.of(help, draw.rect(16, tile, 26, 26)).hasYellow());
    try testing.expect(!Pixels.of(help, draw.rect(16, tile - theme.row_height, 26, 26)).hasYellow());
}

test "the calculator and all topics fit above the footer, which keeps its place" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    var o: Offscreen = undefined;
    try o.init(testing.allocator, p);
    defer o.deinit();
    const footer_top = palette_view.height - theme.footer_height;
    const count = (try o.findText("0 Apps")).?;
    try testing.expect(count.origin.y > footer_top);

    o.typeText("(1.299 + 89,90) × 3");
    for ([_][]const u8{ "4.166,70", "Ergebnis", "4166.70", "mit Aufgabe" }) |text| {
        const at = (try o.findText(text)) orelse return error.NoText;
        try testing.expect(at.origin.y > theme.header_height);
        try testing.expect(at.origin.y + at.size.height < footer_top);
    }
    try testing.expectEqual(count.origin.y, (try o.findText("Rechner")).?.origin.y);
    try testing.expect(try o.containsText("× 3 = 4.166") and !try o.containsText("0 Apps"));

    try p.setQuery("?");
    for (help_view.topics(.de, .de)) |topic| for ([_][]const u8{ topic.title, topic.subtitle }) |text| {
        const at = (try o.findText(text)) orelse return error.NoText;
        try testing.expect(at.origin.y > theme.header_height);
        try testing.expect(at.origin.y + at.size.height < footer_top);
    };
    const label = (try o.findText(help_view.footerLabel(.de))).?;
    try testing.expectEqual(count.origin.y, label.origin.y);
    try testing.expectEqual(count.size.height, label.size.height);
    try testing.expect(!o.reported);
}
