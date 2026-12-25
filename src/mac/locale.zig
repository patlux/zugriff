//! The user's language and number notation, from macOS: the first of the
//! preferred languages and the decimal separator of the region (System
//! Settings › General › Language & Region). Reading them takes 8 ms in a new
//! process, so its start has a thread do it (`Reading`).
const std = @import("std");
const objc = @import("objc.zig");
const core = @import("../core.zig");
const priority = @import("priority.zig");

/// The language of the texts and the notation of the numbers.
pub fn current() core.Locale {
    const pool = objc.Pool.push();
    defer pool.pop();
    return .{ .language = preferredLanguage(), .numbers = regionNotation() };
}

/// `current`, read while the caller does something else.
pub const Reading = struct {
    thread: ?std.Thread = null,
    found: core.Locale = undefined,

    /// In place, until `wait`: the thread writes into `r`.
    pub fn start(r: *Reading) void {
        r.thread = std.Thread.spawn(.{}, read, .{r}) catch null;
    }

    fn read(r: *Reading) void {
        priority.interactive("Sprache");
        r.found = current();
    }

    /// What was read. The caller reads it when no thread does.
    pub fn wait(r: *Reading) core.Locale {
        if (r.thread == null) return current();
        r.finish();
        return r.found;
    }

    /// Without `wait`: the thread is done with `r`.
    pub fn finish(r: *Reading) void {
        const thread = r.thread orelse return;
        r.thread = null;
        thread.join();
    }
};

/// German when the first preferred language is German, English otherwise.
fn preferredLanguage() core.Language {
    const languages = objc.msg(?objc.Object, objc.class("NSLocale"), "preferredLanguages", .{}) orelse return .en;
    const first = objc.msg(?objc.Object, languages, "firstObject", .{}) orelse return .en;
    return core.Language.fromTag(objc.fromNSString(first));
}

/// German when the region writes a decimal comma, English otherwise.
fn regionNotation() core.Language {
    const locale = objc.msg(?objc.Object, objc.class("NSLocale"), "currentLocale", .{}) orelse return .en;
    const separator = objc.msg(?objc.Object, locale, "decimalSeparator", .{}) orelse return .en;
    return core.Language.fromDecimalSeparator(objc.fromNSString(separator));
}

test "another thread reads the same" {
    var reading: Reading = .{};
    reading.start();
    const here = current();
    try std.testing.expectEqual(here, reading.wait());
    try std.testing.expectEqual(here, reading.wait());
}
