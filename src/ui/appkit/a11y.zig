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

/// Says what a view is: a list of rows, called `label`.
pub fn describeList(view: Object, label: []const u8) void {
    objc.msg(void, view, "setAccessibilityRole:", .{constant("NSAccessibilityListRole")});
    objc.msg(void, view, "setAccessibilityLabel:", .{objc.nsString(label)});
}

/// The rows a view hands out.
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
        objc.msg(void, element, "setAccessibilityParent:", .{e.view});
        objc.msg(void, element, "setAccessibilityFrame:", .{NSAccessibilityFrameInView(e.view, place)});
        objc.msg(void, element, "setAccessibilitySelected:", .{selected});
        e.addView(element);
    }

    /// Something that speaks for itself, such as a list inside of the view.
    pub fn addView(e: Elements, element: Object) void {
        objc.msg(void, e.list, "addObject:", .{element});
    }
};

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

/// Tells assistive apps that `view` has another row selected, and has it
/// spoken. Only for a view in a window that is on screen.
pub fn announceSelection(view: Object, label: []const u8) void {
    const window = objc.msg(?Object, view, "window", .{}) orelse return;
    if (!objc.msg(objc.BOOL, window, "isVisible", .{})) return;
    objc.postAccessibilityNotification(view, constant("NSAccessibilitySelectedChildrenChangedNotification"), null);
    // `NSAccessibilityPriorityHigh`: it replaces the row spoken before.
    const priority = objc.msg(Object, objc.class("NSNumber"), "numberWithInteger:", .{@as(objc.NSInteger, 90)});
    const keys = [_]Object{ constant("NSAccessibilityAnnouncementKey"), constant("NSAccessibilityPriorityKey") };
    const values = [_]Object{ objc.nsString(label), priority };
    const info = objc.msg(Object, objc.class("NSDictionary"), "dictionaryWithObjects:forKeys:count:", .{
        @as([*]const Object, &values), @as([*]const Object, &keys), @as(objc.NSUInteger, keys.len),
    });
    objc.postAccessibilityNotification(window, constant("NSAccessibilityAnnouncementRequestedNotification"), info);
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
    try testing.expectEqual(view, objc.msg(Object, first, "accessibilityParent", .{}));
    try testing.expectEqual(@as(f64, 44), objc.msg(Rect, first, "accessibilityFrame", .{}).size.height);
    // Without a window there is nothing to press and nobody to tell.
    try testing.expect(!objc.msg(objc.BOOL, first, "accessibilityPerformPress", .{}));
    announceSelection(view, "Mail");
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
