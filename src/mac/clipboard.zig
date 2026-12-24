//! Text on the system's clipboard (`NSPasteboard.generalPasteboard`). For
//! text that is only borrowed for one paste, see `mac/insert.zig`. Main
//! thread only.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("objc.zig");

/// `NSPasteboardTypeString`.
const type_text = "public.utf8-plain-text";

/// The clipboard's text, in `gpa`; null when it holds none.
pub fn readText(gpa: Allocator) !?[]u8 {
    const pool = objc.Pool.push();
    defer pool.pop();
    const text = try read(gpa, general());
    return text;
}

/// Replaces what is on the clipboard with `text`.
pub fn writeText(text: []const u8) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    write(general(), text);
}

fn general() objc.Object {
    return objc.msg(objc.Object, objc.class("NSPasteboard"), "generalPasteboard", .{});
}

fn read(gpa: Allocator, pb: objc.Object) !?[]u8 {
    const text = objc.msg(?objc.Object, pb, "stringForType:", .{objc.nsString(type_text)}) orelse return null;
    const copy = try gpa.dupe(u8, objc.fromNSString(text));
    return copy;
}

fn write(pb: objc.Object, text: []const u8) void {
    _ = objc.msg(objc.NSInteger, pb, "clearContents", .{});
    if (!objc.msg(objc.BOOL, pb, "setString:forType:", .{ objc.nsString(text), objc.nsString(type_text) }))
        std.log.warn("Zwischenablage hat den Text nicht übernommen", .{});
}

const testing = std.testing;

test "text comes back from a pasteboard of its own" {
    const pool = objc.Pool.push();
    defer pool.pop();
    // Never the general one: the tests leave the user's clipboard alone.
    const pb = objc.msg(objc.Object, objc.class("NSPasteboard"), "pasteboardWithUniqueName", .{});
    defer objc.msg(void, pb, "releaseGlobally", .{});
    try testing.expect(try read(testing.allocator, pb) == null);
    for ([_][]const u8{ "Größe 😀\n2", "" }) |text| {
        write(pb, text);
        const back = (try read(testing.allocator, pb)).?;
        defer testing.allocator.free(back);
        try testing.expectEqualStrings(text, back);
    }
}

test "what touches the user's clipboard is only compiled" {
    _ = &readText;
    _ = &writeText;
}
