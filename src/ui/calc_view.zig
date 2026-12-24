//! The calculator inside the palette: the result card above the app hits,
//! other readings of the task, the history behind `=`, the last calculation
//! that is still there when the palette opens again shortly after, and the
//! sheet for several pasted lines.
//!
//! Calculating happens while typing, synchronously and within `budget_ns`;
//! opening the palette never calculates anything.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const calc = core.calc;
const theme = @import("theme.zig");
const palette = @import("palette.zig");
const help_view = @import("help_view.zig");
const texts = @import("texts.zig");
const Palette = palette.Palette;
const FooterModel = palette.FooterModel;
const Language = core.Language;

/// What one keystroke may spend on calculating, other readings included.
pub const budget_ns: u64 = 10 * std.time.ns_per_ms;
/// Opening the palette again within this time shows the last calculation.
pub const restore_window_ms: i64 = 90 * std.time.ms_per_s;
/// Calculations the history keeps; it lives in memory only.
const history_limit = 20;
/// Other readings shown below the card; more would push the app hits out.
const alternative_limit = 3;
/// What the arena of the calculation on screen keeps for the next one. A
/// large calculation's memory goes back when the view is cleared: kept, it
/// would stay with the agent for as long as it runs.
const arena_kept_bytes = 64 * 1024;

pub const card_height: f32 = 140;
pub const format_row_height: f32 = 32;
pub const sheet_row_height: f32 = 34;
pub const sheet_total_height: f32 = 52;

pub const Format = enum {
    /// As shown: `4.166,70`.
    shown,
    /// The number for programs: `4166.70`.
    number,
    /// Task and result: `(1.299 + 89,90) × 3 = 4.166,70`.
    with_task,
};

/// A selectable calculator row.
pub const Row = union(enum) {
    card,
    alternative: usize,
    history: usize,
    line: usize,
    total,
};

/// A calculation kept after the palette closed with it.
pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    query: []const u8,
    task: []const u8,
    answer: calc.Answer,
    at_ms: i64,
};

pub const Calculator = struct {
    gpa: Allocator,
    /// How tasks are read and results written, and the language of units.
    locale: core.Locale,
    /// What one keystroke may spend; tests give more, so a busy machine
    /// cannot turn a result into "too complex".
    budget_ns: u64 = budget_ns,
    /// Holds `current` and `sheet` until the next calculation.
    arena: std.heap.ArenaAllocator,
    /// The calculation the query stands for.
    current: ?calc.Calculation = null,
    /// The query `current` was calculated from.
    query: std.ArrayList(u8) = .empty,
    /// The query is `=` alone: the list shows the history.
    showing_history: bool = false,
    history: std.ArrayList(Entry) = .empty,
    /// When the palette last closed while it showed a result.
    closed_at: ?i64 = null,
    /// How long ago the restored calculation was closed, while it stands.
    restored_ms: ?i64 = null,
    /// Several pasted lines, calculated one by one.
    sheet: ?calc.Sheet = null,

    pub fn init(gpa: Allocator, locale: core.Locale) Calculator {
        return .{ .gpa = gpa, .locale = locale, .arena = .init(gpa) };
    }

    pub fn deinit(k: *Calculator) void {
        for (k.history.items) |*e| e.arena.deinit();
        k.history.deinit(k.gpa);
        k.query.deinit(k.gpa);
        k.arena.deinit();
        k.* = undefined;
    }

    pub fn clearView(k: *Calculator) void {
        k.current = null;
        k.sheet = null;
        k.query.clearRetainingCapacity();
        k.showing_history = false;
        k.restored_ms = null;
        _ = k.arena.reset(.{ .retain_with_limit = arena_kept_bytes });
    }

    /// The other readings on screen.
    pub fn alternatives(k: *const Calculator) []const calc.Alternative {
        const c = k.current orelse return &.{};
        return c.alternatives[0..@min(c.alternatives.len, alternative_limit)];
    }

    /// Selectable rows above the app hits.
    pub fn rowCount(k: *const Calculator) usize {
        if (k.showing_history) return k.history.items.len;
        if (k.sheet) |s| return s.lines.len + @intFromBool(s.total != null);
        const c = k.current orelse return 0;
        return if (c.answer() != null) 1 + k.alternatives().len else 0;
    }

    /// What the selection `selected` stands for; null below these rows.
    pub fn row(k: *const Calculator, selected: usize) ?Row {
        if (k.showing_history) return if (selected < k.history.items.len) .{ .history = selected } else null;
        if (k.sheet) |s| {
            if (selected < s.lines.len) return .{ .line = selected };
            if (selected == s.lines.len and s.total != null) return .total;
            return null;
        }
        if (selected >= k.rowCount()) return null;
        return if (selected == 0) .card else .{ .alternative = selected - 1 };
    }

    /// Whether app hits follow the calculator rows; the history and a sheet
    /// take their place.
    pub fn listsApps(k: *const Calculator) bool {
        return !k.showing_history and k.sheet == null;
    }

    /// Whether the body shows the calculator instead of the plain hit list.
    pub fn hasBody(k: *const Calculator) bool {
        return k.showing_history or k.current != null or k.sheet != null;
    }

    /// Calculates `raw`. True when the query is `=` alone and the list shows
    /// the history instead of a search.
    pub fn refresh(k: *Calculator, raw: []const u8) !bool {
        k.clearView();
        if (std.mem.eql(u8, core.text.trim(raw), "=")) {
            k.showing_history = true;
            return true;
        }
        k.current = try calc.calculate(k.arena.allocator(), raw, k.budget_ns, k.locale);
        if (k.current != null) try k.query.appendSlice(k.gpa, raw);
        return false;
    }

    /// Calculates every pasted line.
    pub fn showSheet(k: *Calculator, lines: []const []const u8) !void {
        k.sheet = try calc.sheet(k.arena.allocator(), lines, k.budget_ns, k.locale);
    }

    /// The palette is closing. A result on screen goes into the history and
    /// stays for `restore_window_ms`.
    pub fn closed(k: *Calculator, now_ms: i64) !void {
        const c = k.current orelse {
            k.closed_at = null;
            return;
        };
        const ans = c.answer() orelse {
            k.closed_at = null;
            return;
        };
        try k.record(c.task, ans, now_ms);
        k.closed_at = now_ms;
    }

    fn record(k: *Calculator, task: []const u8, ans: calc.Answer, now_ms: i64) !void {
        var entry: Entry = .{ .arena = .init(k.gpa), .query = "", .task = "", .answer = undefined, .at_ms = now_ms };
        errdefer entry.arena.deinit();
        const a = entry.arena.allocator();
        entry.query = try a.dupe(u8, k.query.items);
        entry.task = try a.dupe(u8, task);
        entry.answer = try ans.dupe(a);
        var i: usize = 0;
        while (i < k.history.items.len) {
            if (std.mem.eql(u8, k.history.items[i].task, entry.task)) {
                var old = k.history.orderedRemove(i);
                old.arena.deinit();
            } else i += 1;
        }
        try k.history.insert(k.gpa, 0, entry);
        while (k.history.items.len > history_limit) {
            var old = k.history.pop().?;
            old.arena.deinit();
        }
    }

    /// Whether the last calculation stays for this show: it closed less
    /// than `restore_window_ms` ago.
    pub fn restore(k: *Calculator, now_ms: i64) bool {
        const at = k.closed_at orelse return false;
        const since = now_ms - at;
        if (k.rowCount() == 0 or since > restore_window_ms) return false;
        k.restored_ms = since;
        return true;
    }
};

/// `↵` on a calculator row copies it. False when the selection is an app hit.
pub fn confirm(p: *Palette) !bool {
    if (p.calc.row(p.selected) != null) {
        _ = try copySelected(p, .shown);
        return true;
    }
    // An unfinished or failed task has nothing to copy.
    if (p.calc.current != null and p.results.len == 0) {
        p.beep();
        return true;
    }
    return false;
}

pub fn copySelected(p: *Palette, format: Format) !bool {
    const sel = selectedAnswer(p) orelse return false;
    const a = p.calc.arena.allocator();
    const text = switch (format) {
        .shown => sel.answer.text,
        .number => sel.answer.number,
        .with_task => if (p.calc.sheet) |s| try sheetTable(a, s, p.lang) else try a.print(
            "{s} {s} {s}",
            .{ sel.task, sel.answer.relation(), sel.answer.text },
        ),
    };
    p.emit(.{ .copy = text });
    return true;
}

fn selectedAnswer(p: *Palette) ?struct { task: []const u8, answer: calc.Answer } {
    const k = &p.calc;
    return switch (k.row(p.selected) orelse return null) {
        .card => .{ .task = k.current.?.task, .answer = k.current.?.answer() orelse return null },
        .alternative => |i| .{ .task = k.alternatives()[i].task, .answer = k.alternatives()[i].answer },
        .history => |i| .{ .task = k.history.items[i].task, .answer = k.history.items[i].answer },
        .line => |i| .{ .task = k.sheet.?.lines[i].text, .answer = k.sheet.?.lines[i].answer orelse return null },
        .total => .{ .task = texts.of(p.lang).total, .answer = k.sheet.?.total.? },
    };
}

/// `⌘↵` in the history puts the task back into the search field.
pub fn editHistoryEntry(p: *Palette) !bool {
    const r = p.calc.row(p.selected) orelse return false;
    if (r != .history) return false;
    try p.setQuery(p.calc.history.items[r.history].query);
    return true;
}

/// Every line as `task<TAB>result`, then the sum: pastes as two columns
/// into Numbers or Excel.
fn sheetTable(a: Allocator, s: calc.Sheet, lang: Language) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (s.lines, 0..) |line, i| {
        if (i > 0) try out.append(a, '\n');
        try out.print(a, "{s}\t{s}", .{ line.text, if (line.answer) |ans| ans.text else "" });
    }
    if (s.total) |total| try out.print(a, "\n{s}\t{s}", .{ texts.of(lang).total, total.text });
    return out.toOwnedSlice(a);
}

// Clicks: each selects its row and copies it as shown.

/// Without a result there is nothing to click on the card.
pub fn clickCard(p: *Palette) void {
    if (p.calc.row(0)) |r| if (r == .card) clickRow(p, 0);
}

pub fn clickAlternative(p: *Palette, i: usize) void {
    if (p.calc.row(1 + i)) |r| if (r == .alternative) clickRow(p, 1 + i);
}

pub fn clickHistory(p: *Palette, i: usize) void {
    if (p.calc.row(i)) |r| if (r == .history) clickRow(p, i);
}

/// A line without a number is only selected.
pub fn clickSheetLine(p: *Palette, i: usize) void {
    if (p.calc.row(i)) |r| if (r == .line) clickRow(p, i);
}

pub fn clickSheetTotal(p: *Palette) void {
    const s = p.calc.sheet orelse return;
    if (s.total != null) clickRow(p, s.lines.len);
}

fn clickRow(p: *Palette, index: usize) void {
    p.selected = index;
    if (copySelected(p, .shown)) |_| {} else |_| p.beep();
}

// What the views show. Strings are in the arena `a` or live as long as the
// calculation.

/// The result card.
pub const CardModel = struct {
    task: []const u8,
    task_caption: []const u8,
    /// The result, or what is missing or wrong.
    result: []const u8,
    result_caption: []const u8,
    result_color: theme.Color,
    result_size: f32,
    /// There is a result: a click copies it.
    has_answer: bool,
    /// Too long for two halves side by side: task above result.
    stacked: bool,
    selected: bool,
};

/// What follows below the card, above the app hits.
pub const BelowCard = union(enum) {
    nothing,
    /// The other readings, under `alternativesTitle`.
    alternatives: []const calc.Alternative,
    /// What the keys copy (`formatRows`).
    formats: calc.Answer,
    /// The note why nothing converts currencies.
    no_rates,
};

/// One line of "copy as".
pub const FormatRow = struct { value: []const u8, label: []const u8, key: []const u8 };

pub fn headerLabel(p: *const Palette, a: Allocator) ?[]const u8 {
    if (p.calc.sheet) |s| return texts.print("lines", a, p.lang, .{s.lines.len});
    if (p.calc.showing_history) return texts.of(p.lang).history;
    return null;
}

/// The footer; null while an app hit is selected.
pub fn footerModel(p: *const Palette, a: Allocator) ?FooterModel {
    const k = &p.calc;
    const t = texts.of(p.lang);
    if (k.showing_history) {
        const n = k.history.items.len;
        return .text(
            texts.count("calculations_one", "calculations", a, p.lang, n),
            theme.muted,
            if (n == 0)
                palette.hintList(a, &.{t.hint_close})
            else
                palette.hintList(a, &.{ t.hint_copy, t.hint_edit, t.hint_close }),
        );
    }
    if (k.sheet) |s| return .text(
        sheetLabel(a, p.lang, s),
        theme.muted,
        palette.hintList(a, &.{ t.hint_line, t.hint_copy, t.hint_table, t.hint_close }),
    );

    const calculation = k.current orelse return null;
    const on_calculation = k.row(p.selected) != null;
    if (!on_calculation and p.results.len > 0) return null;
    var label: []const u8 = if (k.restored_ms) |since|
        texts.print("last_calculation", a, p.lang, .{ago(a, p.lang, since)})
    else if (calculation.skipped.len > 0)
        texts.count("pasted_one", "pasted", a, p.lang, calculation.skipped.len)
    else if (calculation.ambiguous != null)
        t.two_readings
    else if (calculation.conversion != null)
        t.units
    else
        t.calculator;
    if (help_view.origin(p)) |o| label = a.print("{s} · {s}", .{ label, o }) catch label;
    if (!on_calculation) return .text(label, theme.muted, palette.hintList(a, &.{t.hint_close}));
    const alts = k.alternatives();
    const units = for (alts) |alt| {
        if (alt.kind != .binary) break false;
    } else true;
    const all = [_][]const u8{
        if (units) t.hint_unit else t.hint_reading,
        t.hint_copy,
        t.hint_number,
        t.hint_with_task,
        t.hint_close,
    };
    // Without other readings there is nothing to choose with ↑ and ↓.
    return .text(label, theme.muted, palette.hintList(a, if (alts.len > 0) &all else all[1..]));
}

fn sheetLabel(a: Allocator, lang: Language, s: calc.Sheet) []const u8 {
    const label = if (s.total) |total|
        texts.print("sheet_total", a, lang, .{ s.lines.len, total.shown(a) catch "" })
    else
        texts.print("sheet_no_total", a, lang, .{s.lines.len});
    const without = s.lines.len - s.counted;
    return if (without > 0) texts.print("sheet_without", a, lang, .{ label, without }) else label;
}

/// `vor 12 s`, `vor 3 Min.`, `vor 2 Std.`, `vor 1 Tag`; `12 s ago` in English.
pub fn ago(a: Allocator, lang: Language, since_ms: i64) []const u8 {
    const s = @divTrunc(@max(0, since_ms), std.time.ms_per_s);
    if (s < 5) return texts.of(lang).ago_now;
    if (s < 60) return texts.print("ago_seconds", a, lang, .{s});
    if (s < 3600) return texts.print("ago_minutes", a, lang, .{@divTrunc(s, 60)});
    if (s < 86400) return texts.print("ago_hours", a, lang, .{@divTrunc(s, 3600)});
    if (s < 172800) return texts.of(lang).ago_day;
    return texts.print("ago_days", a, lang, .{@divTrunc(s, 86400)});
}

/// The card of the calculation on screen; null for the history, a sheet and
/// a query that is no task.
pub fn cardModel(p: *const Palette, a: Allocator) ?CardModel {
    const calculation = p.calc.current orelse return null;
    var m: CardModel = .{
        .task = calculation.task,
        .task_caption = taskCaption(a, p.lang, calculation),
        .result = undefined,
        .result_caption = undefined,
        .result_color = theme.text,
        .result_size = undefined,
        .has_answer = calculation.outcome == .answer,
        .stacked = undefined,
        .selected = p.selected == 0 and p.calc.row(0) != null,
    };
    switch (calculation.outcome) {
        .answer => |ans| {
            m.result = ans.shown(a) catch ans.text;
            m.result_caption = resultCaption(p.lang, calculation, ans);
        },
        .problem => |problem| {
            const shown = problemText(a, p.lang, problem);
            m.result = shown.text;
            m.result_caption = shown.caption;
            m.result_color = if (shown.warns) theme.warning else theme.placeholder;
        },
    }
    const result_chars = core.text.countCodepoints(m.result);
    m.stacked = result_chars > 16 or core.text.countCodepoints(calculation.task) > 26;
    m.result_size = if (m.stacked) 22 else if (result_chars > 10) 24 else 30;
    return m;
}

pub fn belowCard(p: *const Palette) BelowCard {
    const calculation = p.calc.current orelse return .nothing;
    const alts = p.calc.alternatives();
    if (alts.len > 0) return .{ .alternatives = alts };
    // The formats are a hint; app hits need the room more.
    if (calculation.answer()) |ans| return if (p.results.len == 0) .{ .formats = ans } else .nothing;
    return if (calculation.outcome.problem == .no_rates) .no_rates else .nothing;
}

/// What `↵`, `⌥↵` and `⇧↵` copy.
pub fn formatRows(a: Allocator, calculation: calc.Calculation, ans: calc.Answer, lang: Language) [3]FormatRow {
    const t = texts.of(lang);
    const with_task = a.print("{s} {s} {s}", .{ calculation.task, ans.relation(), ans.text }) catch ans.text;
    return .{
        .{ .value = ans.text, .label = t.format_shown, .key = "↵" },
        .{ .value = ans.number, .label = t.format_number, .key = "⌥↵" },
        .{ .value = with_task, .label = t.format_with_task, .key = "⇧↵" },
    };
}

/// The task and how long ago it was calculated.
pub fn historySubtitle(a: Allocator, lang: Language, entry: Entry, now_ms: i64) []const u8 {
    return a.print("{s} · {s}", .{ entry.task, ago(a, lang, now_ms - entry.at_ms) }) catch entry.task;
}

/// Mean, largest and smallest of a sheet's numbers, below its total.
pub fn sheetStats(a: Allocator, lang: Language, sheet: calc.Sheet) []const u8 {
    const shownOf = struct {
        fn f(al: Allocator, ans: ?calc.Answer) []const u8 {
            const x = ans orelse return "";
            return x.shown(al) catch x.text;
        }
    }.f;
    return texts.print(
        "sheet_stats",
        a,
        lang,
        .{ shownOf(a, sheet.mean), shownOf(a, sheet.largest), shownOf(a, sheet.smallest) },
    );
}

/// Where the sheet's lines scroll to keep the selected one in view, as
/// `palette.scrollToShow`; null also for the total, which never scrolls.
pub fn sheetScroll(p: *const Palette, offset: f32, view_h: f32) ?f32 {
    const s = p.calc.sheet orelse return null;
    if (p.selected >= s.lines.len) return null;
    const top = @as(f32, @floatFromInt(p.selected)) * sheet_row_height;
    return palette.scrollToShow(top, top + sheet_row_height, offset, view_h);
}

fn taskCaption(a: Allocator, lang: Language, calculation: calc.Calculation) []const u8 {
    const t = texts.of(lang);
    const skipped = calculation.skipped;
    if (skipped.len > 0) {
        var list: std.ArrayList(u8) = .empty;
        for (skipped, 0..) |word, i| {
            const sep = if (i == 0) "" else if (i == skipped.len - 1) t.list_and else ", ";
            list.appendSlice(a, sep) catch return "";
            texts.append(&list, "quoted", a, lang, .{word}) catch return "";
        }
        return texts.print("read_as_skipped", a, lang, .{list.items});
    }
    if (calculation.ambiguous) |separator| return readingText(t, separator, calculation.reading);
    return t.task;
}

/// How a number that reads two ways was read.
fn readingText(t: *const texts.Texts, separator: calc.Separator, reading: calc.Reading) []const u8 {
    return switch (separator) {
        .dot => if (reading == .german) t.reading_dot_thousands else t.reading_dot_decimal,
        .comma => if (reading == .english) t.reading_comma_thousands else t.reading_comma_decimal,
    };
}

fn resultCaption(lang: Language, calculation: calc.Calculation, ans: calc.Answer) []const u8 {
    const t = texts.of(lang);
    if (ans.rounding) |r| return switch (r) {
        .significant => switch (lang) {
            inline else => |l| std.fmt.comptimePrint(
                texts.comptimeOf(l).rounded_significant,
                .{calc.significant_digits},
            ),
        },
        .cents => t.rounded_cents,
        .hundredths => t.rounded_hundredths,
    };
    if (calculation.conversion == .decimal_data) return t.decimal_data;
    return t.result;
}

/// Text, caption and whether the warning colour applies. Unfinished tasks
/// stay calm: nothing is wrong while typing.
fn problemText(
    a: Allocator,
    lang: Language,
    problem: calc.Problem,
) struct { text: []const u8, caption: []const u8, warns: bool } {
    const t = texts.of(lang);
    return switch (problem) {
        .incomplete => |gap| switch (gap) {
            .number => |after| .{
                .text = "…",
                .caption = if (after.len == 0) t.missing_number else texts.print(
                    "missing_number_after",
                    a,
                    lang,
                    .{if (std.mem.eql(u8, after, "von")) t.word_of else after},
                ),
                .warns = false,
            },
            .closing_parenthesis => .{ .text = "…", .caption = t.open_bracket, .warns = false },
            .unit => .{ .text = "…", .caption = t.missing_unit, .warns = false },
        },
        .division_by_zero => .{ .text = t.undefined_result, .caption = t.division_by_zero, .warns = true },
        .not_real => .{ .text = t.not_real, .caption = t.not_real_detail, .warns = true },
        .incompatible => .{ .text = t.incompatible, .caption = t.incompatible_detail, .warns = true },
        .no_rates => .{ .text = t.no_rate, .caption = t.no_rate_detail, .warns = false },
        .too_slow => .{ .text = t.too_complex, .caption = t.too_complex_detail, .warns = false },
        .unreadable => .{ .text = t.unreadable, .caption = t.unreadable_detail, .warns = false },
    };
}

/// The heading above the other readings.
pub fn alternativesTitle(lang: Language, alts: []const calc.Alternative) []const u8 {
    const t = texts.of(lang);
    var binary = true;
    var other_notation = true;
    for (alts) |alt| {
        binary = binary and alt.kind == .binary;
        other_notation = other_notation and alt.kind == .other_notation;
    }
    if (binary) return t.also_in;
    if (other_notation) return t.other_reading;
    return t.also_possible;
}

/// The sign on the tile of another reading.
pub fn alternativeSymbol(alt: calc.Alternative) []const u8 {
    return switch (alt.kind) {
        .share, .before => "%",
        .other_notation => "=",
        .binary => "≈",
    };
}

/// What another reading of the task means.
pub fn alternativeSubtitle(a: Allocator, lang: Language, numbers: Language, alt: calc.Alternative) []const u8 {
    const t = texts.of(lang);
    const meaning = switch (alt.kind) {
        .share => |surcharge| if (surcharge) t.surcharge_only else t.discount_only,
        .before => |surcharge| if (surcharge) t.surcharge_included else t.discount_included,
        .other_notation => |o| return texts.print(
            "other_notation",
            a,
            lang,
            .{ alt.task, readingText(t, o.separator, o.reading) },
        ),
        .binary => |unit| return texts.print("binary", a, lang, .{ unit, binaryBytes(numbers, unit) }),
    };
    return a.print("{s} · {s}", .{ alt.task, meaning }) catch meaning;
}

/// The bytes of one binary unit, thousands grouped in the notation of `numbers`.
fn binaryBytes(numbers: Language, unit: []const u8) []const u8 {
    const sizes = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "KiB", "1.024", "1,024" },
        .{ "MiB", "1.048.576", "1,048,576" },
        .{ "GiB", "1.073.741.824", "1,073,741,824" },
    };
    for (sizes) |size| if (std.mem.eql(u8, unit, size[0])) return if (numbers == .de) size[1] else size[2];
    return if (numbers == .de) "1.099.511.627.776" else "1,099,511,627,776";
}

const testing = std.testing;
const TestPalette = palette.TestPalette;

test "the card shows the task, the result and how it was read" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const a = t.arena.allocator();
    try testing.expect(cardModel(p, a) == null);
    try p.setUserQuery("(1.299 + 89,90) × 3");
    const m = cardModel(p, a).?;
    try testing.expectEqualStrings("(1.299 + 89,90) × 3", m.task);
    try testing.expectEqualStrings("4.166,70", m.result);
    try testing.expectEqualStrings("Aufgabe", m.task_caption);
    try testing.expectEqualStrings("Ergebnis", m.result_caption);
    try testing.expect(m.has_answer and m.selected and !m.stacked);
    try testing.expectEqual(@as(f32, 30), m.result_size);
    try testing.expectEqual(theme.text, m.result_color);
    const rows = formatRows(a, p.calc.current.?, belowCard(p).formats, .de);
    try testing.expectEqualStrings("4.166,70", rows[0].value);
    try testing.expectEqualStrings("4166.70", rows[1].value);
    try testing.expectEqualStrings("(1.299 + 89,90) × 3 = 4.166,70", rows[2].value);
    try t.expectLabel("Rechner", theme.muted);
    const de = texts.de;
    try t.expectHints(&.{ de.hint_copy, de.hint_number, de.hint_with_task, de.hint_close });
    clickCard(p);
    try testing.expectEqualStrings("4.166,70", t.fake.nextCopy().?);
}

test "a card without a result says why and copies nothing" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const a = t.arena.allocator();
    try p.setUserQuery("(1.299 + 89,90) ×");
    const open = cardModel(p, a).?;
    try testing.expectEqualStrings("…", open.result);
    try testing.expectEqualStrings("es fehlt eine Zahl nach ×", open.result_caption);
    try testing.expectEqual(theme.placeholder, open.result_color);
    try testing.expect(!open.has_answer and !open.selected);
    try testing.expect(belowCard(p) == .nothing);
    clickCard(p);
    try testing.expectEqual(@as(usize, 0), t.fake.take().len);
    try p.setUserQuery("1 / 0");
    try testing.expectEqual(theme.warning, cardModel(p, a).?.result_color);
    try p.setUserQuery("100 € in $");
    try testing.expect(belowCard(p) == .no_rates);
}

test "a click copies another reading" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const a = t.arena.allocator();
    try p.setUserQuery("1.299,00 € + 19 %");
    const alts = belowCard(p).alternatives;
    try testing.expectEqualStrings("Auch möglich", alternativesTitle(.de, alts));
    try testing.expectEqualStrings("%", alternativeSymbol(alts[0]));
    try testing.expect(std.mem.endsWith(u8, alternativeSubtitle(a, .de, .de, alts[0]), " · nur der Aufschlag"));
    const de = texts.de;
    try t.expectHints(&.{ de.hint_reading, de.hint_copy, de.hint_number, de.hint_with_task, de.hint_close });
    clickAlternative(p, 0);
    try testing.expectEqualStrings("246,81 €", t.fake.nextCopy().?);
    try testing.expectEqual(@as(usize, 1), p.selected);
    clickAlternative(p, alts.len);
    try testing.expect(t.fake.nextCopy() == null);
}

test "the history names each task and its age, a click copies the result" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const a = t.arena.allocator();
    try p.setUserQuery("12 * 3");
    try p.closed(0);
    try p.setUserQuery("=");
    try testing.expectEqualStrings("Verlauf", headerLabel(p, a).?);
    try testing.expectEqualStrings(
        "12 × 3 · vor 2 Min.",
        historySubtitle(a, .de, p.calc.history.items[0], 2 * std.time.ms_per_min),
    );
    try t.expectLabel("1 Rechnung", theme.muted);
    // No card and no sheet here.
    clickCard(p);
    clickSheetLine(p, 0);
    clickSheetTotal(p);
    clickHistory(p, 1);
    try testing.expectEqual(@as(usize, 0), t.fake.take().len);
    clickHistory(p, 0);
    try testing.expectEqualStrings("36", t.fake.nextCopy().?);
}

test "a sheet's lines and its total copy with a click" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const a = t.arena.allocator();
    try testing.expect(try p.preparePaste("Hotel 30\nTaxi 10\nTrinkgeld") == .block_set);
    try t.expectLabel("3 Zeilen, Summe 40 · 1 ohne Zahl", theme.muted);
    try testing.expectEqualStrings("Mittel 20 · größte 30 · kleinste 10", sheetStats(a, .de, p.calc.sheet.?));
    clickSheetLine(p, 1);
    try testing.expectEqualStrings("10", t.fake.nextCopy().?);
    clickSheetLine(p, 2);
    try testing.expectEqual(@as(usize, 2), p.selected);
    try testing.expect(t.fake.nextCopy() == null);
    try testing.expectEqual(@as(?f32, 2 * sheet_row_height), sheetScroll(p, 0, sheet_row_height));
    try testing.expectEqual(@as(?f32, null), sheetScroll(p, 0, 3 * sheet_row_height));
    // The total is no line, and a line no total.
    clickSheetLine(p, 3);
    try testing.expect(t.fake.nextCopy() == null);
    clickSheetTotal(p);
    try testing.expectEqualStrings("40", t.fake.nextCopy().?);
    try testing.expectEqual(@as(?f32, null), sheetScroll(p, 0, sheet_row_height));
}

test "an age is rounded down to its largest unit" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const s = std.time.ms_per_s;
    for ([_]struct { i64, []const u8, []const u8 }{
        .{ -5, "gerade eben", "just now" },
        .{ 4 * s, "gerade eben", "just now" },
        .{ 59 * s, "vor 59 s", "59 s ago" },
        .{ 60 * s, "vor 1 Min.", "1 min ago" },
        .{ 7199 * s, "vor 1 Std.", "1 h ago" },
        .{ 86400 * s, "vor 1 Tag", "1 day ago" },
        .{ 3 * 86400 * s, "vor 3 Tagen", "3 days ago" },
    }) |case| {
        try testing.expectEqualStrings(case[1], ago(arena.allocator(), .de, case[0]));
        try testing.expectEqualStrings(case[2], ago(arena.allocator(), .en, case[0]));
    }
}

// nanoui: the view until AppKit's replaces it. From here to the end
// everything goes with it.

const ui = @import("nanoui").ui;
const colors = theme.nanoui_colors;
const log = std.log.scoped(.calc_view);

/// The card, the other readings or the copy formats, and the app hits below.
pub fn body(p: *Palette, c: *ui.Context) !void {
    const a = c.alloc();
    if (p.calc.showing_history) return historyBody(p, c);
    if (p.calc.sheet) |s| return sheetBody(p, c, s);
    const calculation = p.calc.current orelse return palette.hitList(p, c);
    const t = texts.of(p.lang);

    if (cardModel(p, a)) |m| {
        const pad = ui.div(c).wFull().px(10).pt(10).pb(6);
        defer pad.end();
        card(p, c, m);
    }

    switch (belowCard(p)) {
        .nothing => {},
        .alternatives => |alts| {
            section(c, alternativesTitle(p.lang, alts));
            for (alts, 0..) |alt, i| if (calculatorRow(
                c,
                p.selected == i + 1,
                alternativeSymbol(alt),
                try alt.answer.shown(a),
                alternativeSubtitle(a, p.lang, p.numbers, alt),
            )) clickAlternative(p, i);
        },
        .formats => |ans| {
            section(c, t.copy_as);
            for (formatRows(a, calculation, ans, p.lang)) |row| formatRow(c, row);
        },
        .no_rates => {
            const note = ui.div(c).wFull().px(20).pt(8);
            defer note.end();
            ui.text(c, t.no_rates_note, .{ .size = 12, .line_height = 18, .color = colors.muted, .wrap = true });
        },
    }

    if (p.results.len > 0) {
        section(c, t.apps_section);
        const hits = ui.div(c).column().wFull().grow().minW(0);
        defer hits.end();
        palette.hitList(p, c);
    }
}

fn card(p: *Palette, c: *ui.Context, m: CardModel) void {
    const box = ui.div(c).wFull().h(card_height).rounded(10).borderW(1).px(20).control();
    defer box.end();
    _ = if (m.selected)
        box.bg(colors.selection).border(colors.accent_border)
    else
        box.bg(colors.surface).border(colors.border);
    if (m.has_answer and box.clicked()) clickCard(p);
    const task_style: ui.TextStyle = .{
        .size = if (m.stacked) 15 else 19,
        .line_height = if (m.stacked) 20 else 26,
        .weight = .medium,
        .color = if (m.stacked) colors.muted else colors.text,
        .truncate = .ellipsis,
    };
    const result_style: ui.TextStyle = .{
        .size = if (m.has_answer) m.result_size else 22,
        .line_height = m.result_size * 1.3,
        .weight = if (m.has_answer) .semibold else .medium,
        .color = theme.nanouiColor(m.result_color),
        .truncate = .ellipsis,
    };
    const caption_style: ui.TextStyle = .{
        .size = 11,
        .line_height = 14,
        .color = colors.placeholder,
        .truncate = .ellipsis,
    };
    var result_caption_style = caption_style;
    if (m.selected) result_caption_style.color = colors.muted;

    if (m.stacked) {
        _ = box.column().center().gap(4);
        ui.text(c, m.task, task_style);
        ui.text(c, m.task_caption, caption_style);
        ui.div(c).h(6).end();
        ui.text(c, m.result, result_style);
        ui.text(c, m.result_caption, result_caption_style);
        return;
    }
    _ = box.row().itemsCenter().gap(12);
    {
        const half = ui.div(c).column().grow().minW(0).itemsCenter().gap(6);
        defer half.end();
        ui.text(c, m.task, task_style);
        ui.text(c, m.task_caption, caption_style);
    }
    {
        const arrow = ui.div(c).size(30, 30).rounded(15).bg(colors.surface).center();
        defer arrow.end();
        ui.text(c, "→", .{ .size = 14, .color = colors.muted });
    }
    {
        const half = ui.div(c).column().grow().minW(0).itemsCenter().gap(4);
        defer half.end();
        ui.text(c, m.result, result_style);
        ui.text(c, m.result_caption, result_caption_style);
    }
}

fn historyBody(p: *Palette, c: *ui.Context) !void {
    const k = &p.calc;
    const t = texts.of(p.lang);
    if (k.history.items.len == 0)
        return palette.emptyState(c, .{ .title = t.history_empty, .detail = t.history_empty_detail });
    const list = ui.div(c).column().wFull().grow().scrollY();
    defer list.end();
    section(c, t.history_title);
    const now = p.now();
    for (k.history.items, 0..) |entry, i| if (calculatorRow(
        c,
        p.selected == i,
        "=",
        try entry.answer.shown(c.alloc()),
        historySubtitle(c.alloc(), p.lang, entry, now),
    )) clickHistory(p, i);
}

fn sheetBody(p: *Palette, c: *ui.Context, s: calc.Sheet) !void {
    const a = c.alloc();
    {
        const lines_id = c.peekId(null);
        const offset = c.scroll.get(lines_id) orelse 0;
        const view_h = if (c.rects.get(lines_id)) |r| r.h else 4 * sheet_row_height;
        if (sheetScroll(p, offset, view_h)) |y| c.scroll.put(c.gpa, lines_id, y) catch |e|
            log.warn("Tabelle: Scrollposition verloren: {t}", .{e});
        const lines = ui.div(c).column().wFull().grow().py(6).scrollY();
        defer lines.end();
        for (s.lines, 0..) |line, i| {
            const row = ui.div(c).row().wFull().h(sheet_row_height).px(18).gap(14).itemsCenter().control();
            defer row.end();
            const selected = p.selected == i;
            if (selected) _ = row.bg(colors.selection) else _ = row.hover(colors.surface);
            if (row.clicked()) clickSheetLine(p, i);
            {
                const num = ui.div(c).w(16).row().justifyEnd();
                defer num.end();
                ui.text(c, c.print("{d}", .{i + 1}), .{ .size = 11, .color = colors.placeholder });
            }
            {
                const t = ui.div(c).grow().minW(0);
                defer t.end();
                ui.text(c, line.text, .{ .size = 13, .color = colors.text, .truncate = .ellipsis });
            }
            if (line.answer) |ans| {
                ui.text(c, try ans.shown(a), .{ .size = 13, .weight = .medium, .color = colors.text });
            } else {
                ui.text(c, texts.of(p.lang).no_number, .{ .size = 13, .weight = .medium, .color = colors.placeholder });
            }
            if (selected) palette.selectionBar(c, 18, 6);
        }
    }
    const total = s.total orelse return;
    ui.div(c).wFull().h(1).bg(colors.border).end();
    const row = ui.div(c).row().wFull().h(sheet_total_height).px(18).gap(12).itemsCenter().control();
    defer row.end();
    const selected = p.selected == s.lines.len;
    if (selected) _ = row.bg(colors.selection);
    if (row.clicked()) clickSheetTotal(p);
    {
        const col = ui.div(c).column().grow().minW(0).gap(1);
        defer col.end();
        ui.text(c, texts.of(p.lang).total, .{
            .size = 14.5,
            .line_height = 18,
            .weight = .semibold,
            .color = colors.text,
        });
        ui.text(
            c,
            sheetStats(a, p.lang, s),
            .{ .size = 11, .line_height = 14, .color = colors.muted, .truncate = .ellipsis },
        );
    }
    ui.text(c, try total.shown(a), .{ .size = 22, .line_height = 28, .weight = .semibold, .color = colors.text });
    if (selected) palette.selectionBar(c, 18, 15);
}

fn section(c: *ui.Context, title: []const u8) void {
    const box = ui.div(c).wFull().px(16).pt(8).pb(2);
    defer box.end();
    ui.text(c, title, .{ .size = 11, .color = colors.placeholder });
}

fn formatRow(c: *ui.Context, m: FormatRow) void {
    const row = ui.div(c).row().wFull().h(format_row_height).px(16).gap(12).itemsCenter();
    defer row.end();
    {
        const v = ui.div(c).grow().minW(0);
        defer v.end();
        ui.text(c, m.value, .{ .size = 13, .color = colors.text, .truncate = .ellipsis });
    }
    ui.text(c, m.label, .{ .size = 11, .color = colors.placeholder });
    const k = ui.div(c).w(22).row().justifyEnd();
    defer k.end();
    ui.text(c, m.key, .{ .size = 11, .weight = .medium, .color = colors.muted });
}

/// A 44 px row like an app hit, with a symbol tile instead of an icon.
/// True when it was clicked.
fn calculatorRow(c: *ui.Context, selected: bool, symbol: []const u8, title: []const u8, subtitle: []const u8) bool {
    const row = ui.div(c).row().wFull().h(theme.row_height).px(16).gap(12).itemsCenter().control();
    defer row.end();
    if (selected) _ = row.bg(colors.selection) else _ = row.hover(colors.surface);
    const clicked = row.clicked();
    {
        const tile = ui.div(c).size(theme.row_icon_size, theme.row_icon_size).rounded(7).center();
        defer tile.end();
        _ = tile.bg(if (selected) colors.selection_overlay else colors.surface);
        ui.text(
            c,
            symbol,
            .{ .size = 15, .weight = .semibold, .color = if (selected) colors.accent else colors.muted },
        );
    }
    {
        const col = ui.div(c).column().grow().minW(0).gap(1);
        defer col.end();
        ui.text(c, title, .{ .size = 14.5, .line_height = 18, .color = colors.text, .truncate = .ellipsis });
        ui.text(c, subtitle, .{ .size = 11, .line_height = 14, .color = colors.muted, .truncate = .ellipsis });
    }
    if (selected) palette.selectionBar(c, 16, 11);
    return clicked;
}
