//! Loads what the start of the palette waits for on a thread of its own,
//! while the main thread makes the app:
//!
//! - the system font, and for the arrows and keys of the footer (`↵`, `⌘`)
//!   the fonts the system falls back to, which the first text waits for,
//! - the GPUs, which AppKit asks for when it makes the first window.
//!
//! The system keeps both for the whole process. Without the thread, the
//! first frame of a new process comes about 9 ms later (M2 Max, macOS 27.2).
//! CoreText may be used from any thread, and so may the list of the GPUs.
const std = @import("std");
const objc = @import("objc.zig");
const priority = @import("priority.zig");
const Object = objc.Object;

const log = std.log.scoped(.zugriff);

extern "c" fn CTFontCreateUIFontForLanguage(kind: u32, size: objc.CGFloat, language: ?Object) ?Object;
extern "c" fn CTFontCreateWithName(name: Object, size: objc.CGFloat, matrix: ?*const anyopaque) Object;
extern "c" fn CTLineCreateWithAttributedString(text: Object) Object;
extern "c" fn MTLCopyAllDevices() ?Object;
const font_attribute = @extern(*const Object, .{ .name = "kCTFontAttributeName" });

/// `kCTFontUIFontSystem`.
const system_font = 2;
const size = 11;
/// What the hints name keys with, and the calculator its operators.
const signs = "aä09 ↵↑↓←→⌘⌥⇧⇥⎋ ·…×−÷≈€";

/// Starts the thread; it ends by itself.
pub fn load() void {
    const thread = std.Thread.spawn(.{}, run, .{}) catch |e|
        return log.warn("Schriften nicht vorab geladen: {t}", .{e});
    thread.detach();
}

fn run() void {
    priority.interactive("Schriften");
    const pool = objc.Pool.push();
    defer pool.pop();
    if (CTFontCreateUIFontForLanguage(system_font, size, null)) |font| layOut(signs, font);
    layOut("😀", CTFontCreateWithName(objc.nsString("Apple Color Emoji"), size, null));
    if (MTLCopyAllDevices()) |gpus| objc.release(gpus);
}

/// Finds the glyphs of `str`, and the fonts for those `font` does not have.
fn layOut(str: []const u8, font: Object) void {
    defer objc.release(font);
    const attributes = objc.msg(Object, objc.class("NSDictionary"), "dictionaryWithObject:forKey:", .{
        font, font_attribute.*,
    });
    const text = objc.msg(Object, objc.alloc("NSAttributedString"), "initWithString:attributes:", .{
        objc.nsString(str), attributes,
    });
    defer objc.release(text);
    objc.release(CTLineCreateWithAttributedString(text));
}

test "another thread loads it, also twice" {
    for (0..2) |_| {
        const t = try std.Thread.spawn(.{}, run, .{});
        t.join();
    }
}
