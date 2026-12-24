//! The query of the search field: its text, what of it is selected and
//! whether the field has the keyboard.
//!
//! This is the truth; the text field on screen follows it. The field
//! remembers the `generation` it showed last. When that differs, the palette
//! changed the query by itself, and the field takes over the text, selects
//! `selection` (none: the caret goes to the end) and, when `focused`, takes
//! the keyboard. What the user types comes the other way, through `take`,
//! and leaves the generation alone: the field shows it already.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// A part of the text: UTF-8 byte offsets, `end` exclusive.
pub const Range = struct { start: usize, end: usize };

pub const QueryBuffer = struct {
    buf: std.ArrayList(u8) = .empty,
    /// What the field selects when it takes over this generation.
    selection: ?Range = null,
    /// Whether the field shall have the keyboard.
    focused: bool = false,
    /// Counts the changes the palette made, not the user's typing.
    generation: u64 = 0,

    pub fn deinit(q: *QueryBuffer, gpa: Allocator) void {
        q.buf.deinit(gpa);
        q.* = undefined;
    }

    pub fn text(q: *const QueryBuffer) []const u8 {
        return q.buf.items;
    }

    /// Replaces the text; the caret goes to its end. `s` may be a part of
    /// the text itself. Without memory the query stays as it was.
    pub fn set(q: *QueryBuffer, gpa: Allocator, s: []const u8) Allocator.Error!void {
        try q.replace(gpa, s);
        q.selection = null;
        q.generation += 1;
    }

    /// Takes the text the user made of it in the field, which shows it
    /// already: the generation stays.
    pub fn take(q: *QueryBuffer, gpa: Allocator, s: []const u8) Allocator.Error!void {
        try q.replace(gpa, s);
        q.selection = null;
    }

    pub fn clear(q: *QueryBuffer) void {
        q.buf.clearRetainingCapacity();
        q.selection = null;
        q.generation += 1;
    }

    /// Gives the field the keyboard, also when it lost it in between (the
    /// panel was hidden).
    pub fn focus(q: *QueryBuffer) void {
        q.focused = true;
        q.generation += 1;
    }

    /// Selects the whole text: typing replaces it, an arrow key keeps it.
    pub fn selectAll(q: *QueryBuffer) void {
        q.selection = .{ .start = 0, .end = q.buf.items.len };
        q.generation += 1;
    }

    /// Puts the caret at the end instead of a selection.
    pub fn clearSelection(q: *QueryBuffer) void {
        if (q.selection == null) return;
        q.selection = null;
        q.generation += 1;
    }

    fn replace(q: *QueryBuffer, gpa: Allocator, s: []const u8) Allocator.Error!void {
        const own = q.buf.items;
        if (s.len > 0 and @intFromPtr(s.ptr) -% @intFromPtr(own.ptr) < own.len) {
            // A part of its own text: moved to the front, in place.
            @memmove(own[0..s.len], s);
            q.buf.shrinkRetainingCapacity(s.len);
            return;
        }
        try q.buf.ensureTotalCapacity(gpa, s.len);
        q.buf.clearRetainingCapacity();
        q.buf.appendSliceAssumeCapacity(s);
    }
};

const testing = std.testing;

test "the palette's changes count, the user's typing does not" {
    var q: QueryBuffer = .{};
    defer q.deinit(testing.allocator);
    try testing.expectEqualStrings("", q.text());
    try q.set(testing.allocator, "über 1 €");
    try testing.expectEqualStrings("über 1 €", q.text());
    try testing.expectEqual(@as(u64, 1), q.generation);
    try q.take(testing.allocator, "über 12 €");
    try testing.expectEqualStrings("über 12 €", q.text());
    try testing.expectEqual(@as(u64, 1), q.generation);
    q.clear();
    try testing.expectEqualStrings("", q.text());
    try testing.expectEqual(@as(u64, 2), q.generation);
}

test "the selection spans the text's bytes and goes with the next change" {
    var q: QueryBuffer = .{};
    defer q.deinit(testing.allocator);
    try q.set(testing.allocator, "2 €");
    q.selectAll();
    try testing.expectEqual(Range{ .start = 0, .end = 5 }, q.selection.?);
    try testing.expectEqual(@as(u64, 2), q.generation);
    q.clearSelection();
    try testing.expect(q.selection == null);
    try testing.expectEqual(@as(u64, 3), q.generation);
    // Nothing selected, nothing to tell the field.
    q.clearSelection();
    try testing.expectEqual(@as(u64, 3), q.generation);
    for (0..3) |i| {
        q.selectAll();
        switch (i) {
            0 => try q.set(testing.allocator, "3"),
            1 => try q.take(testing.allocator, "34"),
            else => q.clear(),
        }
        try testing.expect(q.selection == null);
    }
}

test "asking for the keyboard again tells the field again" {
    var q: QueryBuffer = .{};
    defer q.deinit(testing.allocator);
    try testing.expect(!q.focused);
    q.focus();
    q.focus();
    try testing.expect(q.focused);
    try testing.expectEqual(@as(u64, 2), q.generation);
}

test "a part of its own text replaces the text" {
    var q: QueryBuffer = .{};
    defer q.deinit(testing.allocator);
    try q.set(testing.allocator, ":herz");
    try q.set(testing.allocator, q.text()[1..]);
    try testing.expectEqualStrings("herz", q.text());
    try q.set(testing.allocator, q.text());
    try testing.expectEqualStrings("herz", q.text());
    try q.set(testing.allocator, q.text()[4..]);
    try testing.expectEqualStrings("", q.text());
}

test "without memory the query stays as it was" {
    var failing: testing.FailingAllocator = .init(testing.allocator, .{});
    var q: QueryBuffer = .{};
    defer q.deinit(failing.allocator());
    try q.set(failing.allocator(), "zed");
    q.selectAll();
    const generation = q.generation;
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    const long: [4096]u8 = @splat('z');
    try testing.expectError(error.OutOfMemory, q.set(failing.allocator(), &long));
    try testing.expectError(error.OutOfMemory, q.take(failing.allocator(), &long));
    try testing.expectEqualStrings("zed", q.text());
    try testing.expectEqual(generation, q.generation);
    try testing.expect(q.selection != null);
}
