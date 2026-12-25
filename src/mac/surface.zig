//! What a layer shows: memory that CoreGraphics draws into on the CPU and
//! the window server reads as it is.
//!
//! A view that draws with `drawRect:` leaves that to Core Animation. On a
//! screen with a wide gamut it takes 16 bits for each channel, twice the
//! memory the palette's sRGB colours need, and sooner or later it draws on
//! the GPU: the main thread then waits for that, 15 ms and more for a grid of
//! emoji. A palette is a small picture; drawn here it takes a millisecond
//! or two, every time.
const std = @import("std");
const objc = @import("objc.zig");
const bitmap_mod = @import("bitmap.zig");
const Bitmap = bitmap_mod.Bitmap;
const Object = objc.Object;

/// `IOSurfaceRef`, an object that `CALayer.contents` takes.
const Memory = Object;
extern "c" fn IOSurfaceCreate(properties: Object) ?Memory;
extern "c" fn IOSurfaceLock(memory: Memory, options: u32, seed: ?*u32) c_int;
extern "c" fn IOSurfaceUnlock(memory: Memory, options: u32, seed: ?*u32) c_int;
extern "c" fn IOSurfaceGetBaseAddress(memory: Memory) *anyopaque;
extern "c" fn IOSurfaceGetBytesPerRow(memory: Memory) usize;
extern "c" fn IOSurfaceSetPurgeable(memory: Memory, state: State, old: ?*State) c_int;
extern "c" fn IOSurfaceSetValue(memory: Memory, key: Object, value: Object) void;

const key_width = @extern(*const Object, .{ .name = "kIOSurfaceWidth" });
const key_height = @extern(*const Object, .{ .name = "kIOSurfaceHeight" });
const key_bytes_per_element = @extern(*const Object, .{ .name = "kIOSurfaceBytesPerElement" });
const key_pixel_format = @extern(*const Object, .{ .name = "kIOSurfacePixelFormat" });
const key_color_space = @extern(*const Object, .{ .name = "kIOSurfaceColorSpace" });

/// `kCVPixelFormatType_32BGRA`: 8 bits for each channel.
const pixel_format: u32 = std.mem.readInt(u32, "BGRA", .big);
const bytes_per_pixel: usize = 4;

/// What may become of a picture's memory: `IOSurfacePurgeabilityState`.
pub const State = enum(u32) {
    needed = 0,
    /// The system may take it, and does not count it as the process's.
    spare = 1,
    /// Taken. What was drawn is lost.
    gone = 2,
    /// To ask only: it stays as it is.
    unchanged = 3,
};

/// Says what may become of the memory a layer has as its `contents`, and
/// returns what it was before.
pub fn mark(memory: Object, state: State) State {
    var old: State = .gone;
    if (IOSurfaceSetPurgeable(memory, state, &old) != 0) return .gone;
    return old;
}

pub const Surface = struct {
    /// The layer's `contents`.
    memory: Memory,
    bitmap: Bitmap,

    /// `size` points of `scale` pixels, transparent. Null without memory.
    pub fn init(size: objc.CGSize, scale: objc.CGFloat) ?Surface {
        const pool = objc.Pool.push();
        defer pool.pop();
        const pixels = bitmap_mod.pixelsOf(size, scale);
        const keys = [_]Object{ key_width.*, key_height.*, key_bytes_per_element.*, key_pixel_format.* };
        const values = [_]Object{
            number(pixels.wide), number(pixels.high), number(bytes_per_pixel), number(pixel_format),
        };
        const memory = IOSurfaceCreate(objc.msg(
            Object,
            objc.class("NSDictionary"),
            "dictionaryWithObjects:forKeys:count:",
            .{ @as([*]const Object, &values), @as([*]const Object, &keys), @as(objc.NSUInteger, keys.len) },
        )) orelse return null;
        const bitmap = Bitmap.over(.{
            .bytes = IOSurfaceGetBaseAddress(memory),
            .bytes_per_row = IOSurfaceGetBytesPerRow(memory),
        }, size, scale) orelse {
            objc.release(memory);
            return null;
        };
        if (bitmap_mod.srgbPropertyList()) |srgb| {
            defer objc.release(srgb);
            IOSurfaceSetValue(memory, key_color_space.*, srgb);
        }
        return .{ .memory = memory, .bitmap = bitmap };
    }

    /// The layer that shows it keeps the memory.
    pub fn deinit(s: *Surface) void {
        s.bitmap.deinit();
        objc.release(s.memory);
        s.* = undefined;
    }

    /// As `Bitmap.begin`.
    pub fn begin(s: *const Surface) void {
        _ = IOSurfaceLock(s.memory, 0, null);
        s.bitmap.begin();
    }

    pub fn end(s: *const Surface) void {
        s.bitmap.end();
        _ = IOSurfaceUnlock(s.memory, 0, null);
    }
};

fn number(n: usize) Object {
    return objc.msg(Object, objc.class("NSNumber"), "numberWithUnsignedInteger:", .{@as(objc.NSUInteger, n)});
}

const testing = std.testing;

test "what is drawn is in the memory, in sRGB" {
    const pool = objc.Pool.push();
    defer pool.pop();
    var surface = Surface.init(.{ .width = 4, .height = 2 }, 2) orelse return error.NoSurface;
    defer surface.deinit();
    surface.begin();
    const orange = objc.msg(Object, objc.class("NSColor"), "colorWithSRGBRed:green:blue:alpha:", .{
        @as(objc.CGFloat, 1), @as(objc.CGFloat, 0.6), @as(objc.CGFloat, 0.2), @as(objc.CGFloat, 1),
    });
    objc.msg(void, orange, "set", .{});
    // The upper left point.
    const corner: objc.CGRect = .{ .size = .{ .width = 1, .height = 1 } };
    objc.msg(void, objc.class("NSBezierPath"), "fillRect:", .{corner});
    surface.end();
    const bytes: [*]const [4]u8 = @ptrCast(IOSurfaceGetBaseAddress(surface.memory));
    const row = IOSurfaceGetBytesPerRow(surface.memory) / bytes_per_pixel;
    // Blue, green, red, alpha.
    const drawn: [4]u8 = .{ 51, 153, 255, 255 };
    for ([_]usize{ 0, 1, row, row + 1 }) |at| try testing.expectEqual(drawn, bytes[at]);
    for ([_]usize{ 2, 2 * row, 3 * row + 7 }) |at| try testing.expectEqual(@as([4]u8, @splat(0)), bytes[at]);
}

test "a picture nobody sees can go, and says so" {
    var surface = Surface.init(.{ .width = 64, .height = 64 }, 2) orelse return error.NoSurface;
    defer surface.deinit();
    try testing.expectEqual(State.needed, mark(surface.memory, .spare));
    try testing.expectEqual(State.spare, mark(surface.memory, .needed));
    try testing.expectEqual(State.needed, mark(surface.memory, .gone));
    try testing.expectEqual(State.gone, mark(surface.memory, .needed));
}
