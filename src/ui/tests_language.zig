//! The palette in English: the same states as the German tests, with the
//! English texts and none of the German ones. Drawn offscreen
//! (`appkit/offscreen.zig`).
const std = @import("std");
const testing = std.testing;
const build_options = @import("build_options");
const objc = @import("../mac/objc.zig");
const help_view = @import("help_view.zig");
const tests_palette = @import("tests_palette.zig");
const Harness = tests_palette.Harness;
const Apps = tests_palette.Apps;

/// Words of the German interface that no English frame may show.
const german_words = [_][]const u8{
    "Schließen",
    "Öffnen",
    "öffnen",
    "Treffer",
    "suchen",
    "Suchen",
    "Rechner",
    "Ergebnis",
    "Hilfe",
    "Kopieren",
    "Einfügen",
    "Zeile",
    "Summe",
    "Aufgabe",
    "Lesart",
    "Verlauf",
    "Tipp",
    "Navigieren",
    "gerundet",
    "Rechnung",
    "Wörter",
    "Themen",
};

/// Fails when a text on screen contains a German word: what the views draw,
/// what assistive apps find there, and what the search field shows, asks for
/// and is called.
fn expectNoGerman(h: *Harness) !void {
    try h.frame();
    try testing.expect(h.o.log.entries.items.len > 0);
    for (h.o.log.entries.items) |e| try expectEnglish(e.str);
    const found = try h.o.accessible(h.fake.arena.allocator());
    try testing.expect(found.len > 0);
    for (found) |e| try expectEnglish(e.str);
    try expectEnglish(h.o.fieldText());
    const field = h.o.view.header.field;
    const styled = objc.msg(?objc.Object, field, "placeholderAttributedString", .{}) orelse return error.NoPlaceholder;
    const placeholder = objc.fromNSString(objc.msg(?objc.Object, styled, "string", .{}));
    try testing.expectEqualStrings(h.palette.placeholder, placeholder);
    try expectEnglish(placeholder);
    try expectEnglish(objc.fromNSString(objc.msg(?objc.Object, field, "accessibilityLabel", .{})));
}

fn expectEnglish(str: []const u8) !void {
    for (german_words) |w| if (std.mem.find(u8, str, w) != null) {
        std.debug.print("German text in the English palette: {s}\n", .{str});
        return error.GermanText;
    };
}

test "the empty search and its footer speak English" {
    const apps = Apps.init(&.{ "Safari", "Zed" });
    defer apps.deinit();
    var h: Harness = undefined;
    try h.initIn(apps.items, .en);
    defer h.deinit();
    try testing.expect(try h.o.hasText("2 apps"));
    try testing.expect(try h.o.hasText("↑↓ Navigate"));
    try testing.expect(try h.o.hasText("↵ Open"));
    try testing.expect(try h.o.hasText("esc Close"));
    try testing.expect(try h.o.hasText("Help"));
    try expectNoGerman(&h);

    h.palette.setHelpSeen(false);
    try testing.expect(try h.o.hasText("Tip: ? shows what Zugriff can do"));

    h.typeText("zzz");
    try testing.expect(try h.o.hasText("No results"));
    try testing.expect(try h.o.hasText("Nothing found for “zzz”"));
    try expectNoGerman(&h);
}

test "help and hilfe bring up the English help row" {
    const apps = Apps.init(&.{"Zed"});
    defer apps.deinit();
    var h: Harness = undefined;
    try h.initIn(apps.items, .en);
    defer h.deinit();
    for ([_][]const u8{ "help", "hilfe" }) |word| {
        h.clear();
        h.typeText(word);
        try testing.expect(try h.o.hasText("What Zugriff can do · also with ? or help"));
        try testing.expect(try h.o.hasText("↵ Open help"));
        try expectNoGerman(&h);
    }
}

test "the help lists English topics and tries their examples" {
    const apps = Apps.init(&.{"Zed"});
    defer apps.deinit();
    var h: Harness = undefined;
    try h.initIn(apps.items, .en);
    defer h.deinit();
    h.typeText("?");
    for (help_view.topics(.en, .en)) |t| try testing.expect(try h.o.hasText(t.title));
    try testing.expect(try h.o.hasText("Help · 7 topics · version " ++ build_options.version));
    try testing.expect(try h.o.hasText("↵ Try it"));
    try expectNoGerman(&h);

    // The calculator topic is the fourth.
    for (0..3) |_| h.down();
    h.enter();
    try h.expectQuery("$1,299 + 19%");
    try testing.expect(try h.o.containsText("from the help"));
}

test "the calculator's frame speaks English" {
    var h: Harness = undefined;
    try h.initIn(&.{}, .en);
    defer h.deinit();
    h.typeText("12 * 3");
    try testing.expect(try h.o.hasText("Calculator"));
    try testing.expect(try h.o.hasText("Task"));
    try testing.expect(try h.o.hasText("Result"));
    try testing.expect(try h.o.hasText("Copy as"));
    try testing.expect(try h.o.hasText("⌥↵ Number only"));
    try expectNoGerman(&h);

    try h.reopenAfter(10);
    try testing.expect(try h.o.containsText("Last calculation · 10 s ago"));
    h.clear();
    h.typeText("=");
    try testing.expect(try h.o.hasText("History"));
    try testing.expect(try h.o.hasText("1 calculation"));
    try testing.expect(try h.o.hasText("Recently calculated"));
    try expectNoGerman(&h);

    h.clear();
    h.typeText("1 / 0");
    try testing.expect(try h.o.hasText("undefined"));
    try testing.expect(try h.o.hasText("division by zero"));
}

test "a pasted sheet speaks English" {
    var h: Harness = undefined;
    try h.initIn(&.{}, .en);
    defer h.deinit();
    h.paste("Hotel 3 * 129\nTaxi 38\nTip");
    try testing.expect(try h.o.hasText("3 lines"));
    try testing.expect(try h.o.hasText("Total"));
    try testing.expect(try h.o.hasText("no number"));
    try testing.expect(try h.o.containsText("3 lines, total"));
    try testing.expect(try h.o.containsText("1 without a number"));
    try expectNoGerman(&h);
}

test "the English calculator writes English numbers and units" {
    var h: Harness = undefined;
    try h.initIn(&.{}, .en);
    defer h.deinit();
    h.typeText("1,299.50 * 2");
    try testing.expect(try h.o.hasText("1,299.50 × 2"));
    try testing.expect(try h.o.hasText("2,599.00"));
    h.enter();
    try testing.expectEqualStrings("2,599.00", h.fake.nextCopy().?);

    h.clear();
    h.typeText("2 weeks in days");
    try testing.expect(try h.o.hasText("14 days"));
    try testing.expect(try h.o.hasText("Units"));
    try expectNoGerman(&h);
}

test "a number that reads two ways names both readings in English" {
    var h: Harness = undefined;
    try h.initIn(&.{}, .en);
    defer h.deinit();
    h.typeText("1,250 × 4");
    try testing.expect(try h.o.hasText("5,000"));
    try testing.expect(try h.o.hasText("comma separates thousands, English"));
    try testing.expect(try h.o.hasText("Other reading"));
    try testing.expect(try h.o.hasText("read as 1.250 × 4 · comma as decimal point, German"));
    try testing.expect(try h.o.hasText("2 readings"));
    try expectNoGerman(&h);
}

test "English texts with German numbers, as on a Mac in English with a German region" {
    var h: Harness = undefined;
    try h.initLocale(&.{}, .{ .language = .en, .numbers = .de });
    defer h.deinit();
    h.typeText("?");
    try testing.expect(try h.o.hasText("1.299 € + 19 %"));
    h.clear();
    h.typeText("1.250 × 4");
    try testing.expect(try h.o.hasText("5.000"));
    try testing.expect(try h.o.hasText("dot separates thousands, German"));
    try testing.expect(try h.o.hasText("read as 1,250 × 4 · dot as decimal point, English"));
}

test "the emoji picker names groups and emoji in English" {
    var h: Harness = undefined;
    try h.initIn(&.{}, .en);
    defer h.deinit();
    try h.palette.showEmoji();
    h.sync();
    try testing.expect(try h.o.hasText("Smileys & Emotion"));
    try testing.expect(try h.o.hasText("grinning face"));
    try testing.expect(try h.o.hasText("↵ Insert"));
    try expectNoGerman(&h);

    h.typeText("heart");
    try testing.expect(try h.o.hasText("Results for “heart”"));
    try testing.expectEqualStrings("❤️", h.palette.emoji.cells.items[0].glyph);
    try testing.expect(try h.o.hasText("red heart"));

    h.clear();
    h.typeText("qqqq");
    try testing.expect(try h.o.hasText("No emoji for “qqqq”"));
    try expectNoGerman(&h);
}
