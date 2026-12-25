//! A small picture to draw with AppKit away from every window: a bitmap of
//! CoreGraphics' own, which needs neither a screen nor a view.
const std = @import("std");
const objc = @import("objc.zig");
const Object = objc.Object;

const Context = *opaque {};
const ColorSpace = *opaque {};
const Image = *opaque {};

extern "c" fn CGBitmapContextCreate(
    data: ?*anyopaque,
    width: usize,
    height: usize,
    bits_per_component: usize,
    bytes_per_row: usize,
    space: ?ColorSpace,
    info: u32,
) ?Context;
extern "c" fn CGBitmapContextCreateImage(context: Context) ?Image;
extern "c" fn CGColorSpaceCreateWithName(name: Object) ?ColorSpace;
extern "c" fn CGColorSpaceRelease(space: ?ColorSpace) void;
extern "c" fn CGContextRelease(context: Context) void;
extern "c" fn CGContextScaleCTM(context: Context, x: objc.CGFloat, y: objc.CGFloat) void;
extern "c" fn CGContextTranslateCTM(context: Context, x: objc.CGFloat, y: objc.CGFloat) void;
extern "c" fn CGImageRelease(image: Image) void;

const srgb = @extern(*const Object, .{ .name = "kCGColorSpaceSRGB" });
/// `kCGImageAlphaPremultipliedLast`, with 8 bits each for red, green, blue
/// and alpha.
const rgba: u32 = 1;

pub const Bitmap = struct {
    context: Context,
    size: objc.CGSize,

    /// `size` points of `scale` pixels, transparent. Null without memory.
    pub fn init(size: objc.CGSize, scale: objc.CGFloat) ?Bitmap {
        const wide: usize = @ceil(size.width * scale);
        const high: usize = @ceil(size.height * scale);
        const space = CGColorSpaceCreateWithName(srgb.*);
        defer CGColorSpaceRelease(space);
        const context = CGBitmapContextCreate(null, wide, high, 8, 0, space, rgba) orelse return null;
        // As a flipped view: from the top left, y grows downwards.
        CGContextTranslateCTM(context, 0, @floatFromInt(high));
        CGContextScaleCTM(context, scale, -scale);
        return .{ .context = context, .size = size };
    }

    pub fn deinit(b: *Bitmap) void {
        CGContextRelease(b.context);
        b.* = undefined;
    }

    /// AppKit draws into the bitmap until `end`. Not without an `objc.Pool`:
    /// it keeps the bitmap until that goes.
    pub fn begin(b: *const Bitmap) void {
        const cls = objc.class("NSGraphicsContext");
        objc.msg(void, cls, "saveGraphicsState", .{});
        const drawing = objc.msg(Object, cls, "graphicsContextWithCGContext:flipped:", .{ b.context, objc.YES });
        objc.msg(void, cls, "setCurrentContext:", .{drawing});
    }

    /// AppKit draws again where it did before `begin`.
    pub fn end(_: *const Bitmap) void {
        objc.msg(void, objc.class("NSGraphicsContext"), "restoreGraphicsState", .{});
    }

    /// What was drawn, as a new `NSBitmapImageRep` of the bitmap's size in
    /// points: an `NSImage` with one per scale has the right pixels for
    /// every screen.
    pub fn picture(b: *const Bitmap) ?Object {
        const copy = CGBitmapContextCreateImage(b.context) orelse return null;
        defer CGImageRelease(copy);
        const rep = objc.msg(?Object, objc.alloc("NSBitmapImageRep"), "initWithCGImage:", .{copy}) orelse return null;
        objc.msg(void, rep, "setSize:", .{b.size});
        return rep;
    }
};

const testing = std.testing;

/// How opaque a pixel of an `NSBitmapImageRep` is, for tests.
pub fn alphaAt(rep: Object, x: objc.NSInteger, y: objc.NSInteger) objc.CGFloat {
    return objc.msg(objc.CGFloat, objc.msg(Object, rep, "colorAtX:y:", .{ x, y }), "alphaComponent", .{});
}

test "what is drawn becomes a picture, and the context before comes back" {
    const pool = objc.Pool.push();
    defer pool.pop();
    const current = struct {
        fn context() ?Object {
            return objc.msg(?Object, objc.class("NSGraphicsContext"), "currentContext", .{});
        }
    }.context;
    const before = current();
    var bitmap = Bitmap.init(.{ .width = 4, .height = 2 }, 2) orelse return error.NoBitmap;
    defer bitmap.deinit();
    bitmap.begin();
    try testing.expect(current() != null and current() != before);
    // The upper left point.
    objc.msg(void, objc.msg(Object, objc.class("NSColor"), "blackColor", .{}), "set", .{});
    const corner: objc.CGRect = .{ .size = .{ .width = 1, .height = 1 } };
    objc.msg(void, objc.class("NSBezierPath"), "fillRect:", .{corner});
    bitmap.end();
    try testing.expectEqual(before, current());

    const rep = bitmap.picture() orelse return error.NoPicture;
    defer objc.release(rep);
    try testing.expectEqual(objc.CGSize{ .width = 4, .height = 2 }, objc.msg(objc.CGSize, rep, "size", .{}));
    try testing.expectEqual(@as(objc.NSInteger, 8), objc.msg(objc.NSInteger, rep, "pixelsWide", .{}));
    try testing.expectEqual(@as(objc.NSInteger, 4), objc.msg(objc.NSInteger, rep, "pixelsHigh", .{}));
    for ([_][2]objc.NSInteger{ .{ 0, 0 }, .{ 1, 1 }, .{ 2, 0 }, .{ 0, 2 } }, [_]f64{ 1, 1, 0, 0 }) |at, alpha|
        try testing.expectEqual(alpha, alphaAt(rep, at[0], at[1]));
}
