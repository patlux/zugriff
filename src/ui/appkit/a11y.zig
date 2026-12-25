//! What VoiceOver and other assistive apps read of the views that draw
//! their rows themselves.
//!
//! The keyboard stays in the search field, so the selected row never has
//! the focus: a changed selection is spoken as an announcement, as the
//! system's own search does. The rows are elements a list hands out when an
//! assistive app asks for them; nothing is made for them otherwise. The app
//! comes back to an element to ask for its label, so a view keeps the ones
//! it handed out (`Kept`) until it shows something else.
const std = @import("std");
const objc = @import("../../mac/objc.zig");
const draw = @import("draw.zig");
const Object = objc.Object;
const Rect = objc.CGRect;

fn constant(comptime name: [:0]const u8) Object {
    return @extern(*const Object, .{ .name = name }).*;
}

extern "c" fn NSAccessibilityFrameInView(view: Object, frame: Rect) Rect;

/// Tells assistive apps about an element; the tests listen here instead.
pub var post: *const fn (element: Object, notification: Object, user_info: ?Object) void =
    &objc.postAccessibilityNotification;

/// Says what a view is: a list of rows, called `label`.
pub fn describeList(view: Object, label: []const u8) void {
    objc.msg(void, view, "setAccessibilityRole:", .{constant("NSAccessibilityListRole")});
    objc.msg(void, view, "setAccessibilityLabel:", .{objc.nsString(label)});
}

/// Says what a view is: some texts that belong together.
pub fn describeGroup(view: Object) void {
    objc.msg(void, view, "setAccessibilityRole:", .{constant("NSAccessibilityGroupRole")});
}

/// The rows and texts a view hands out.
pub const Elements = struct {
    view: Object,
    /// An `NSMutableArray`, autoreleased.
    list: Object,

    pub fn init(view: Object) Elements {
        return .{ .view = view, .list = objc.msg(Object, objc.class("NSMutableArray"), "array", .{}) };
    }

    /// A row at `place` in the view. A press on it is a click in its middle
    /// (`draw.press_at`).
    pub fn add(e: Elements, label: []const u8, place: Rect, selected: bool) void {
        const element = objc.msg(Object, elementClass(), "new", .{});
        defer objc.release(element);
        objc.msg(void, element, "setAccessibilityRole:", .{constant("NSAccessibilityButtonRole")});
        objc.msg(void, element, "setAccessibilityLabel:", .{objc.nsString(label)});
        objc.msg(void, element, "setAccessibilitySelected:", .{selected});
        // Without it, assistive apps find no press to do.
        objc.msg(void, element, "setAccessibilityEnabled:", .{objc.YES});
        e.addAt(element, place);
    }

    /// A text at `place` that is only there to be read. Its words are its
    /// value, as those of AppKit's own labels are.
    pub fn addText(e: Elements, str: []const u8, place: Rect) void {
        if (str.len == 0) return;
        const element = objc.new("NSAccessibilityElement");
        defer objc.release(element);
        objc.msg(void, element, "setAccessibilityRole:", .{constant("NSAccessibilityStaticTextRole")});
        objc.msg(void, element, "setAccessibilityValue:", .{objc.nsString(str)});
        e.addAt(element, place);
    }

    fn addAt(e: Elements, element: Object, place: Rect) void {
        objc.msg(void, element, "setAccessibilityParent:", .{e.view});
        objc.msg(void, element, "setAccessibilityFrame:", .{NSAccessibilityFrameInView(e.view, place)});
        e.addView(element);
    }

    /// Something that speaks for itself, such as a list inside of the view.
    pub fn addView(e: Elements, element: Object) void {
        objc.msg(void, e.list, "addObject:", .{element});
    }
};

/// Those of `children`, an `NSArray`, that are selected, autoreleased.
pub fn selectedOf(children: Object) Object {
    const selected = objc.msg(Object, objc.class("NSMutableArray"), "array", .{});
    for (0..objc.msg(objc.NSUInteger, children, "count", .{})) |i| {
        const child = objc.msg(Object, children, "objectAtIndex:", .{i});
        if (objc.msg(objc.BOOL, child, "isAccessibilitySelected", .{}))
            objc.msg(void, selected, "addObject:", .{child});
    }
    return selected;
}

/// The elements a view handed out last.
pub const Kept = struct {
    list: ?Object = null,

    pub fn keep(k: *Kept, elements: Elements) Object {
        k.drop();
        objc.retain(elements.list);
        k.list = elements.list;
        return elements.list;
    }

    /// The view shows something else, or shows it elsewhere.
    pub fn drop(k: *Kept) void {
        const list = k.list orelse return;
        k.list = null;
        // An app may be asking for one of them right now.
        objc.autorelease(list);
    }
};

fn elementClass() objc.Class {
    return objc.defineClass(.{
        .name = "ZugriffAccessibleRow",
        .superclass = "NSAccessibilityElement",
        .methods = &.{.{ .name = "accessibilityPerformPress", .imp = &performPress, .types = "B@:" }},
    });
}

fn performPress(self: Object, _: objc.SEL) callconv(.c) objc.BOOL {
    const view = objc.msg(?Object, self, "accessibilityParent", .{}) orelse return false;
    const window = objc.msg(?Object, view, "window", .{}) orelse return false;
    const frame = objc.msg(Rect, self, "accessibilityFrame", .{});
    const middle: objc.CGPoint = .{
        .x = frame.origin.x + frame.size.width / 2,
        .y = frame.origin.y + frame.size.height / 2,
    };
    const in_window = objc.msg(objc.CGPoint, window, "convertPointFromScreen:", .{middle});
    const at = objc.msg(objc.CGPoint, view, "convertPoint:fromView:", .{ in_window, @as(?Object, null) });
    objc.msg(void, view, draw.press_at, .{at});
    return true;
}

/// `NSAccessibilityPriorityLevel` of an announcement.
pub const Priority = enum(objc.NSInteger) {
    /// Waits for what is being spoken.
    medium = 50,
    /// Replaces it.
    high = 90,
};

/// Tells assistive apps that `view`, which hands out the rows, has another
/// one selected, and has `label` spoken. Only for a view in a window that is
/// on screen: false when it is not, and nobody was told.
pub fn announceSelection(view: Object, label: []const u8, priority: Priority) bool {
    const window = objc.msg(?Object, view, "window", .{}) orelse return false;
    if (!objc.msg(objc.BOOL, window, "isVisible", .{})) return false;
    // Before anyone is told: they may ask for the rows at once, whose labels
    // take the memory `label` is in.
    const spoken = objc.nsString(label);
    post(view, constant("NSAccessibilitySelectedChildrenChangedNotification"), null);
    const level = objc.msg(Object, objc.class("NSNumber"), "numberWithInteger:", .{@backingInt(priority)});
    const keys = [_]Object{ constant("NSAccessibilityAnnouncementKey"), constant("NSAccessibilityPriorityKey") };
    const values = [_]Object{ spoken, level };
    const info = objc.msg(Object, objc.class("NSDictionary"), "dictionaryWithObjects:forKeys:count:", .{
        @as([*]const Object, &values), @as([*]const Object, &keys), @as(objc.NSUInteger, keys.len),
    });
    post(window, constant("NSAccessibilityAnnouncementRequestedNotification"), info);
    return true;
}

const testing = std.testing;

test "a row names itself, its place and whether it is selected" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const view = objc.msg(Object, objc.alloc("NSView"), "initWithFrame:", .{draw.rect(0, 0, 100, 100)});
    defer objc.release(view);
    const rows: Elements = .init(view);
    rows.add("Kalender, /Applications", draw.rect(0, 0, 100, 44), true);
    rows.add("Mail", draw.rect(0, 44, 100, 44), false);
    try testing.expectEqual(@as(objc.NSUInteger, 2), objc.msg(objc.NSUInteger, rows.list, "count", .{}));
    const first = objc.msg(Object, rows.list, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    try testing.expectEqualStrings(
        "Kalender, /Applications",
        objc.fromNSString(objc.msg(?Object, first, "accessibilityLabel", .{})),
    );
    try testing.expect(objc.msg(objc.BOOL, first, "isAccessibilitySelected", .{}));
    // Assistive apps offer a press only on what is enabled.
    for (0..2) |i| {
        const row = objc.msg(Object, rows.list, "objectAtIndex:", .{i});
        try testing.expect(objc.msg(objc.BOOL, row, "isAccessibilityEnabled", .{}));
    }
    try testing.expectEqual(view, objc.msg(Object, first, "accessibilityParent", .{}));
    try testing.expectEqual(@as(f64, 44), objc.msg(Rect, first, "accessibilityFrame", .{}).size.height);
    // Without a window there is nothing to press and nobody to tell.
    try testing.expect(!objc.msg(objc.BOOL, first, "accessibilityPerformPress", .{}));
    try testing.expect(!announceSelection(view, "Mail", .high));
    const selected = selectedOf(rows.list);
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, selected, "count", .{}));
    try testing.expectEqual(first, objc.msg(Object, selected, "objectAtIndex:", .{@as(objc.NSUInteger, 0)}));
}

test "a text is read, and is neither a row nor selected" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const view = objc.msg(Object, objc.alloc("NSView"), "initWithFrame:", .{draw.rect(0, 0, 100, 100)});
    defer objc.release(view);
    const texts: Elements = .init(view);
    texts.addText("Kein Treffer", draw.rect(0, 10, 100, 18));
    texts.addText("", draw.rect(0, 30, 100, 18));
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, texts.list, "count", .{}));
    const text = objc.msg(Object, texts.list, "objectAtIndex:", .{@as(objc.NSUInteger, 0)});
    const role = objc.fromNSString(objc.msg(?Object, text, "accessibilityRole", .{}));
    try testing.expectEqualStrings("AXStaticText", role);
    const value = objc.fromNSString(objc.msg(?Object, text, "accessibilityValue", .{}));
    try testing.expectEqualStrings("Kein Treffer", value);
    try testing.expectEqual(view, objc.msg(Object, text, "accessibilityParent", .{}));
    try testing.expectEqual(@as(f64, 18), objc.msg(Rect, text, "accessibilityFrame", .{}).size.height);
    try testing.expectEqual(@as(objc.NSUInteger, 0), objc.msg(objc.NSUInteger, selectedOf(texts.list), "count", .{}));
}

test "a view keeps the rows it handed out until it shows others" {
    const view = objc.new("NSView");
    defer objc.release(view);
    var kept: Kept = .{};
    var first: Object = undefined;
    {
        const pool = objc.Pool.push();
        defer pool.pop();
        const rows: Elements = .init(view);
        rows.add("Mail", .{}, false);
        first = kept.keep(rows);
    }
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, first, "retainCount", .{}));
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, first, "count", .{}));
    objc.retain(first);
    defer objc.release(first);
    {
        const pool = objc.Pool.push();
        defer pool.pop();
        kept.drop();
        kept.drop();
    }
    try testing.expect(kept.list == null);
    try testing.expectEqual(@as(objc.NSUInteger, 1), objc.msg(objc.NSUInteger, first, "retainCount", .{}));
}
