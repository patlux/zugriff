//! The emoji picker inside the palette (design `zugriff-emoji.figcraft` of
//! the Rust version, E1 with E6 and the states Z1–Z6).
//!
//! It opens with its own hot key or with `:` typed into the app search.
//! Without a query the grid shows the recently used emoji and then every
//! group; typing filters by German and English names, keywords and
//! shortcodes, those in the palette's language first, and the footer names
//! the emoji in that language. `↵` inserts into the app in front, `⌘↵`
//! copies, `⇥` opens the skin tones. With the mouse a click inserts, a
//! right-click or a long press opens the skin tones. The table is static data; entering the
//! picker builds the grid from it and never waits for anything.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const emoji = core.emoji;
const theme = @import("theme.zig");
const texts = @import("texts.zig");
const palette = @import("palette.zig");
const Palette = palette.Palette;
const FooterModel = palette.FooterModel;
const EmptyStateModel = palette.EmptyStateModel;
const Tone = emoji.Tone;
const Group = emoji.Group;
const Language = core.Language;

pub const columns = 12;
pub const cell_size: f32 = 48;
const cell_gap: f32 = 3;
/// The side of the picture in a cell.
pub const glyph_size: f32 = 32;
const section_height: f32 = 29;
const cells_height: f32 = cell_size + cell_gap;
/// The skin tones lie on a panel: its distance to the grid's sides and to
/// the next line, and its padding above and below the cells.
const tones_margin_x: f32 = 10;
const tones_margin_bottom: f32 = 4;
const tones_padding_y: f32 = 6;
const tones_height: f32 = cell_size + 2 * tones_padding_y + tones_margin_bottom;
/// The grid's distance to its left edge, and the tones' to their panel's.
const grid_padding: f32 = 12;
pub const category_bar_height: f32 = 37;
/// Recently used emoji `⌘1`–`⌘9` insert.
const quick_keys = 9;
/// Seconds a cell is held down before its skin tones open.
pub const long_press_delay: f32 = 0.5;
/// Around the selected cell and tone.
pub const accent_border = theme.accent.alpha(0.6);

/// Whether `↵` can insert into the app in front. The agent checks this
/// after every show; until it answers, the picker assumes it can, and the
/// agent falls back to copying if it cannot.
pub const InsertSupport = enum {
    ready,
    /// The Accessibility permission is missing: synthetic `⌘V` is refused.
    needs_permission,
    /// Secure event input is on (a password field): macOS drops synthetic keys.
    secure_input,
};

/// How the picker was opened. Only an entry from the app search is left
/// with `⌫`.
const Entry = enum { hotkey, from_search };

pub const Cell = struct {
    /// Index for `emoji.get`.
    emoji: usize,
    /// The glyph shown and inserted, with the remembered skin tone.
    glyph: []const u8,
};

pub const Line = union(enum) {
    section: struct { title: []const u8, detail: ?[]const u8 },
    cells: struct { start: usize, end: usize },
    /// The skin tones of the selected cell, below its row.
    tones,

    pub fn height(l: Line) f32 {
        return switch (l) {
            .section => section_height,
            .cells => cells_height,
            .tones => tones_height,
        };
    }
};

/// A section of the grid without a query: the recent emoji or a group.
pub const Section = union(enum) {
    recent,
    group: Group,

    pub fn icon(s: Section) []const u8 {
        return switch (s) {
            .recent => "🕘",
            .group => |g| g.icon(),
        };
    }

    pub fn title(s: Section, lang: Language) []const u8 {
        return switch (s) {
            .recent => texts.of(lang).emoji_recent,
            .group => |g| groupTitle(g, lang),
        };
    }
};

fn groupTitle(g: Group, lang: Language) []const u8 {
    return texts.of(lang).emoji_groups[@backingInt(g)];
}

pub const PromptRow = enum { open_settings, copy_only };

/// A cell held down with the left button.
const Hold = struct {
    cell: usize,
    /// When it was pressed, in seconds of the view's clock.
    since: f64,
    /// The skin tones opened: the release does not insert.
    fired: bool = false,
};

/// The permission question (Z4) for one emoji.
const Prompt = struct {
    glyph: []const u8,
    /// The emoji came from the skin tones: its tone becomes the default.
    remember_tone: bool,
    row: PromptRow,
};

pub const Picker = struct {
    entry: ?Entry = null,
    /// The search the cells were built for.
    query: std.ArrayList(u8) = .empty,
    /// "Treffer für „…“" and the count.
    title: std.ArrayList(u8) = .empty,
    detail: std.ArrayList(u8) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    lines: std.ArrayList(Line) = .empty,
    /// The line of every cell.
    cell_lines: std.ArrayList(usize) = .empty,
    /// Sections and their first cell; only without a query.
    sections: std.ArrayList(struct { section: Section, start: usize }) = .empty,
    selected: usize = 0,
    /// The selected skin tone while the tones are open.
    tones: ?Tone = null,
    /// The cell pressed last, for the long press.
    hold: ?Hold = null,
    /// The emoji waiting for the Accessibility answer (Z4).
    prompt: ?Prompt = null,
    prefs: emoji.Prefs = .{},
    support: InsertSupport = .ready,
    /// The permission question was answered once; it does not come again in
    /// this session, and the agent decides at each `↵`.
    asked: bool = false,
    /// Where the next frame scrolls the grid.
    scroll: union(enum) { none, line_top: usize, reveal: usize } = .none,

    pub fn deinit(k: *Picker, gpa: Allocator) void {
        k.query.deinit(gpa);
        k.title.deinit(gpa);
        k.detail.deinit(gpa);
        k.cells.deinit(gpa);
        k.lines.deinit(gpa);
        k.cell_lines.deinit(gpa);
        k.sections.deinit(gpa);
        k.* = undefined;
    }

    pub fn active(k: *const Picker) bool {
        return k.entry != null;
    }

    pub fn selectedCell(k: *const Picker) ?Cell {
        return if (k.selected < k.cells.items.len) k.cells.items[k.selected] else null;
    }

    /// Rebuilds cells and lines for `query`; the first cell is selected.
    fn rebuild(k: *Picker, gpa: Allocator, query: []const u8, lang: Language) !void {
        k.query.clearRetainingCapacity();
        try k.query.appendSlice(gpa, query);
        k.cells.clearRetainingCapacity();
        k.lines.clearRetainingCapacity();
        k.sections.clearRetainingCapacity();
        k.selected = 0;
        k.tones = null;
        k.hold = null;
        k.prompt = null;
        k.scroll = .{ .line_top = 0 };

        const search = searchOf(k.query.items);
        if (search.len == 0) {
            try k.buildBrowse(gpa, lang);
        } else {
            const hits = try emoji.search(gpa, search, k.prefs.recentSlice(), lang);
            defer gpa.free(hits);
            if (hits.len > 0) {
                k.title.clearRetainingCapacity();
                try texts.append(&k.title, "emoji_results", gpa, lang, .{search});
                k.detail.clearRetainingCapacity();
                try texts.append(&k.detail, "emoji_count", gpa, lang, .{hits.len});
                try k.lines.append(gpa, .{ .section = .{ .title = k.title.items, .detail = k.detail.items } });
                const start = k.cells.items.len;
                for (hits) |i| try k.cells.append(gpa, .{ .emoji = i, .glyph = emoji.get(i).withTone(k.prefs.tone) });
                try k.pushRows(gpa, start);
            }
        }
        try k.indexLines(gpa);
    }

    /// Without a query: the recent emoji, then every group.
    fn buildBrowse(k: *Picker, gpa: Allocator, lang: Language) !void {
        if (k.prefs.recent_len > 0) {
            try k.sections.append(gpa, .{ .section = .recent, .start = 0 });
            try k.lines.append(gpa, .{ .section = .{ .title = Section.title(.recent, lang), .detail = "⌘1–9" } });
            for (k.prefs.recentSlice()) |glyph| {
                const f = emoji.find(glyph) orelse continue;
                try k.cells.append(gpa, .{ .emoji = f.index, .glyph = emoji.get(f.index).withTone(f.tone) });
            }
            try k.pushRows(gpa, 0);
        }
        for (Group.all) |group| {
            const start = k.cells.items.len;
            try k.sections.append(gpa, .{ .section = .{ .group = group }, .start = start });
            try k.lines.append(gpa, .{ .section = .{ .title = groupTitle(group, lang), .detail = null } });
            for (0..emoji.table_len) |i| if (emoji.groupOf(i) == group) {
                try k.cells.append(gpa, .{ .emoji = i, .glyph = emoji.get(i).withTone(k.prefs.tone) });
            };
            try k.pushRows(gpa, start);
        }
    }

    fn pushRows(k: *Picker, gpa: Allocator, start: usize) !void {
        var row = start;
        const end = k.cells.items.len;
        while (row < end) {
            const row_end = @min(row + columns, end);
            try k.lines.append(gpa, .{ .cells = .{ .start = row, .end = row_end } });
            row = row_end;
        }
    }

    fn indexLines(k: *Picker, gpa: Allocator) !void {
        try k.cell_lines.resize(gpa, k.cells.items.len);
        k.renumber();
    }

    /// Points each cell at its line again after a line came or went.
    fn renumber(k: *Picker) void {
        for (k.lines.items, 0..) |l, i| switch (l) {
            .cells => |r| for (r.start..r.end) |cell| {
                k.cell_lines.items[cell] = i;
            },
            else => {},
        };
    }

    /// The line and column of the selected cell.
    fn position(k: *const Picker) ?struct { line: usize, column: usize } {
        if (k.selected >= k.cell_lines.items.len) return null;
        const line = k.cell_lines.items[k.selected];
        return .{ .line = line, .column = k.selected - k.lines.items[line].cells.start };
    }

    /// The same column in the next row above or below, clamped to a
    /// shorter row; rows of other sections count too.
    fn verticalTarget(k: *const Picker, down: bool) ?usize {
        const pos = k.position() orelse return null;
        if (down) {
            for (k.lines.items[pos.line + 1 ..]) |l| if (l == .cells) return l.cells.start + @min(
                pos.column,
                l.cells.end - l.cells.start - 1,
            );
        } else {
            var i = pos.line;
            while (i > 0) {
                i -= 1;
                const l = k.lines.items[i];
                if (l == .cells) return l.cells.start + @min(pos.column, l.cells.end - l.cells.start - 1);
            }
        }
        return null;
    }

    /// The place of `cell`'s section in `sections`; null while searching.
    pub fn sectionOf(k: *const Picker, cell: usize) ?usize {
        var found: ?usize = null;
        for (k.sections.items, 0..) |s, i| if (s.start <= cell) {
            found = i;
        };
        return found;
    }

    /// Scrolls so the section of the selected cell starts at the top.
    fn scrollSelectedSectionToTop(k: *Picker) void {
        const pos = k.position() orelse return;
        var top = pos.line;
        while (top > 0 and k.lines.items[top] != .section) top -= 1;
        k.scroll = .{ .line_top = top };
    }

    /// Keeps the selected row in view; the first row of a section brings
    /// its title along.
    fn revealSelected(k: *Picker) void {
        const pos = k.position() orelse return;
        const line = if (pos.line > 0 and k.lines.items[pos.line - 1] == .section) pos.line - 1 else pos.line;
        k.scroll = .{ .reveal = line };
    }

    fn openTones(k: *Picker, gpa: Allocator) !bool {
        const cell = k.selectedCell() orelse return false;
        if (!emoji.get(cell.emoji).hasTones()) return false;
        const pos = k.position() orelse return false;
        k.tones = if (emoji.find(cell.glyph)) |f| f.tone else k.prefs.tone;
        try k.lines.insert(gpa, pos.line + 1, .tones);
        k.renumber();
        k.scroll = .{ .reveal = pos.line + 1 };
        return true;
    }

    fn closeTones(k: *Picker) void {
        if (k.tones == null) return;
        k.tones = null;
        for (k.lines.items, 0..) |l, i| if (l == .tones) {
            _ = k.lines.orderedRemove(i);
            break;
        };
        k.renumber();
    }

    /// Remembers `glyph` as used, and its skin tone when `remember_tone`.
    fn record(k: *Picker, glyph: []const u8, remember_tone: bool) void {
        k.prefs.record(glyph);
        if (remember_tone) if (emoji.find(glyph)) |f| {
            k.prefs.tone = f.tone;
        };
    }
};

/// The search in a query: without the colons around it.
fn searchOf(query: []const u8) []const u8 {
    return std.mem.trim(u8, std.mem.trim(u8, core.text.trim(query), ":"), " ");
}

pub fn showing(p: *const Palette) bool {
    return p.emoji.active();
}

/// Opens the picker on its own (the emoji hot key): an empty query, the
/// recent emoji first. Builds the grid from static data only.
pub fn showFromHotkey(p: *Palette) !void {
    p.calc.clearView();
    p.query.clear();
    p.query.focus();
    enter(p, .hotkey);
    try p.emoji.rebuild(p.gpa, "", p.lang);
    p.seen.clearRetainingCapacity();
}

/// The remembered skin tone and recent emoji, read in the background.
pub fn setPrefs(p: *Palette, prefs: emoji.Prefs) !void {
    p.emoji.prefs = prefs;
    if (p.emoji.active() and searchOf(p.emoji.query.items).len == 0) try p.emoji.rebuild(p.gpa, "", p.lang);
}

/// Whether `↵` can insert into the app in front, checked after a show.
pub fn setSupport(p: *Palette, support: InsertSupport) void {
    p.emoji.support = support;
}

fn enter(p: *Palette, entry: Entry) void {
    p.emoji.entry = entry;
    if (p.direct) |*d| d.deinit();
    p.direct = null;
    p.setResults(&.{});
    p.placeholder = texts.of(p.lang).emoji_placeholder;
    p.accepts_blocks = false;
}

pub fn leave(p: *Palette) void {
    if (p.emoji.entry == null) return;
    p.emoji.entry = null;
    p.emoji.prompt = null;
    p.emoji.tones = null;
    p.emoji.hold = null;
    p.placeholder = texts.of(p.lang).search_placeholder;
    p.accepts_blocks = true;
}

/// Searches the picker while it is open, or opens it for a query that
/// starts with `:`. False when the app search should handle `raw`.
pub fn refresh(p: *Palette, raw: []const u8) !bool {
    if (!p.emoji.active()) {
        if (!std.mem.startsWith(u8, raw, ":")) return false;
        enter(p, .from_search);
        const rest = try p.gpa.dupe(u8, raw[1..]);
        defer p.gpa.free(rest);
        try p.emoji.rebuild(p.gpa, rest, p.lang);
        try p.query.set(p.gpa, rest);
        p.seen.clearRetainingCapacity();
        try p.seen.appendSlice(p.gpa, rest);
        return true;
    }
    try p.emoji.rebuild(p.gpa, raw, p.lang);
    return true;
}

/// `↵` on the "Emoji" row of the app search: the picker with an empty
/// query, left again with `⌫`.
pub fn openFromSearch(p: *Palette) !void {
    p.calc.clearView();
    enter(p, .from_search);
    try p.emoji.rebuild(p.gpa, "", p.lang);
    p.query.clear();
    p.seen.clearRetainingCapacity();
}

/// `⌫` in the empty field: back to the app search when the picker was
/// opened from it.
pub fn backspace(p: *Palette) !void {
    if (p.emoji.entry == .from_search) {
        leave(p);
        try p.refresh();
    } else p.beep();
}

/// `↑`/`↓`: the same column one row up or down, or the prompt rows.
pub fn vertical(p: *Palette, down: bool) void {
    const k = &p.emoji;
    if (k.prompt) |*prompt| {
        prompt.row = if (down) .copy_only else .open_settings;
        return;
    }
    k.closeTones();
    if (k.verticalTarget(down)) |target| {
        k.selected = target;
        k.revealSelected();
    }
}

/// `←`/`→`: the previous or next cell, or the previous or next tone.
pub fn step(p: *Palette, forward: bool) void {
    const k = &p.emoji;
    if (k.tones) |tone| {
        const i = tone.index();
        k.tones = Tone.fromIndex(if (forward) @min(i + 1, Tone.count - 1) else i -| 1);
        return;
    }
    if (forward) {
        if (k.selected + 1 < k.cells.items.len) k.selected += 1 else return;
    } else {
        if (k.selected == 0) return;
        k.selected -= 1;
    }
    k.revealSelected();
}

/// `⌥←`/`⌥→`: the first cell of the previous or next section.
pub fn jumpSection(p: *Palette, forward: bool) void {
    const k = &p.emoji;
    const current = k.sectionOf(k.selected) orelse return;
    const target = if (forward)
        current + 1
    else if (k.sections.items[current].start < k.selected)
        // Back to the start of the current section first.
        current
    else if (current == 0) return else current - 1;
    if (target >= k.sections.items.len) return;
    jumpToCell(p, k.sections.items[target].start);
}

/// Selects the first cell of a section (category bar, `⌥←`/`⌥→`).
fn jumpToCell(p: *Palette, cell: usize) void {
    const k = &p.emoji;
    k.closeTones();
    k.prompt = null;
    k.selected = cell;
    k.scrollSelectedSectionToTop();
}

fn selectCell(p: *Palette, cell: usize) void {
    const k = &p.emoji;
    k.closeTones();
    k.prompt = null;
    k.selected = cell;
    k.revealSelected();
}

pub fn toggleTones(p: *Palette) void {
    const k = &p.emoji;
    if (k.tones != null) return k.closeTones();
    if (!(k.openTones(p.gpa) catch false)) p.beep();
}

/// Escape closes the open tones or the prompt before it closes the palette.
pub fn escape(p: *Palette) bool {
    const k = &p.emoji;
    if (k.tones != null) {
        k.closeTones();
        return true;
    }
    if (k.prompt != null) {
        k.prompt = null;
        return true;
    }
    return false;
}

/// `⌘1`–`⌘9` insert the recent emoji. Returns whether it took the key.
pub fn quickKey(p: *Palette, number: u21) bool {
    const k = &p.emoji;
    if (!k.active() or number < 1 or number > quick_keys) return false;
    const recent = k.prefs.recentSlice();
    if (number > recent.len) return false;
    const f = emoji.find(recent[number - 1]) orelse return false;
    insert(p, emoji.get(f.index).withTone(f.tone), false);
    return true;
}

/// `↵`: insert the selected emoji, the chosen tone, or answer the prompt.
pub fn confirm(p: *Palette) void {
    const k = &p.emoji;
    if (k.prompt) |prompt| return answerPrompt(p, prompt, prompt.row);
    const cell = k.selectedCell() orelse return p.beep();
    if (k.tones) |tone| {
        insert(p, emoji.get(cell.emoji).withTone(tone), true);
    } else insert(p, cell.glyph, false);
}

/// `⌘↵`: copy instead of inserting.
pub fn copy(p: *Palette) void {
    const k = &p.emoji;
    if (k.prompt) |prompt| return answerPrompt(p, prompt, .copy_only);
    const cell = k.selectedCell() orelse return p.beep();
    const glyph = if (k.tones) |tone| emoji.get(cell.emoji).withTone(tone) else cell.glyph;
    k.record(glyph, k.tones != null);
    p.emit(.{ .emoji_prefs = k.prefs });
    p.emit(.{ .copy = glyph });
}

fn insert(p: *Palette, glyph: []const u8, remember_tone: bool) void {
    const k = &p.emoji;
    const inserts = switch (k.support) {
        .ready => true,
        .secure_input => false,
        .needs_permission => if (!k.asked) {
            k.closeTones();
            k.prompt = .{ .glyph = glyph, .remember_tone = remember_tone, .row = .open_settings };
            return;
        } else
        // Asked once already: the agent checks the permission again at this
        // moment and copies if it is still missing, so a permission granted
        // since the last opening takes effect at once.
        true,
    };
    k.record(glyph, remember_tone);
    p.emit(.{ .emoji_prefs = k.prefs });
    p.emit(if (inserts) .{ .insert = glyph } else .{ .copy = glyph });
}

fn answerPrompt(p: *Palette, prompt: Prompt, row: PromptRow) void {
    const k = &p.emoji;
    k.asked = true;
    k.prompt = null;
    k.record(prompt.glyph, prompt.remember_tone);
    p.emit(.{ .emoji_prefs = k.prefs });
    // Either way the emoji lands on the clipboard, so it is not lost while
    // the user looks at System Settings.
    p.emit(.{ .copy = prompt.glyph });
    if (row == .open_settings) p.emit(.request_insert_permission);
}

// The mouse.

/// A click in the category bar: the section `section_idx` comes to the top.
pub fn clickCategory(p: *Palette, section_idx: usize) void {
    const sections = p.emoji.sections.items;
    if (section_idx < sections.len) jumpToCell(p, sections[section_idx].start);
}

/// A click on a cell inserts its emoji, as `↵` does.
pub fn clickCell(p: *Palette, index: usize) void {
    if (index >= p.emoji.cells.items.len) return;
    selectCell(p, index);
    confirm(p);
}

/// A right-click (or Control-click) selects the cell and opens its skin
/// tones, or closes them when they are open for it.
pub fn rightClickCell(p: *Palette, index: usize) void {
    const k = &p.emoji;
    if (index >= k.cells.items.len) return;
    k.hold = null;
    if (index == k.selected and k.tones != null) return k.closeTones();
    selectCell(p, index);
    toggleTones(p);
}

/// The left button went down on cell `index`, at `now_s` seconds of any
/// clock that only `holdTick` shares. The view asks `holdTick` again after
/// `long_press_delay`, and `releaseCell` when the button comes up.
pub fn holdStart(p: *Palette, index: usize, now_s: f64) void {
    p.emoji.hold = .{ .cell = index, .since = now_s };
}

/// The button is still down on cell `index`: once `long_press_delay` is
/// over its skin tones open, while the pointer is on it (`armed`). True in
/// the moment they open; an emoji without skin tones never does.
pub fn holdTick(p: *Palette, index: usize, now_s: f64, armed: bool) bool {
    const k = &p.emoji;
    if (index >= k.cells.items.len or !emoji.get(k.cells.items[index].emoji).hasTones()) return false;
    if (!armed or (holdRemaining(p, index, now_s) orelse return false) > 0) return false;
    k.hold.?.fired = true;
    selectCell(p, index);
    if (!(k.openTones(p.gpa) catch false)) p.beep();
    return true;
}

/// Seconds until the long press on cell `index` fires; null when that cell
/// is not held or has fired.
fn holdRemaining(p: *const Palette, index: usize, now_s: f64) ?f32 {
    const h = p.emoji.hold orelse return null;
    if (h.cell != index or h.fired) return null;
    const waited: f32 = @floatCast(now_s - h.since);
    return if (waited + 1e-4 < long_press_delay) long_press_delay - waited else 0;
}

/// The press ends without a click: the button came up somewhere else.
pub fn holdCancel(p: *Palette) void {
    p.emoji.hold = null;
}

/// The button came up on the cell it went down on: a click, unless the long
/// press opened the skin tones. Returns whether it was one.
pub fn releaseCell(p: *Palette, index: usize) bool {
    const fired = if (p.emoji.hold) |h| h.cell == index and h.fired else false;
    p.emoji.hold = null;
    if (fired) return false;
    clickCell(p, index);
    return true;
}

/// A click on one of the open skin tones inserts the emoji in it.
pub fn clickTone(p: *Palette, tone: Tone) void {
    if (p.emoji.tones == null) return;
    p.emoji.tones = tone;
    confirm(p);
}

/// A click on an answer to the permission question.
pub fn clickPromptRow(p: *Palette, row: PromptRow) void {
    const prompt = p.emoji.prompt orelse return;
    answerPrompt(p, prompt, row);
}

// What the views show. Strings are in the arena `a` or live as long as the
// grid.

/// An answer to the permission question (Z4).
pub const PromptRowModel = struct {
    row: PromptRow,
    icon: []const u8,
    title: []const u8,
    detail: []const u8,
    key: []const u8,
    selected: bool,
};

/// The footer: the selected emoji with name and shortcode, and the keys.
pub fn footerModel(p: *const Palette, a: Allocator) FooterModel {
    const k = &p.emoji;
    const t = texts.of(p.lang);
    if (k.prompt != null) return .text(
        t.emoji_permission_needed,
        theme.muted,
        palette.hintList(a, &.{ t.hint_select, t.hint_confirm, t.hint_copy_cmd, t.hint_back }),
    );
    const cell = k.selectedCell() orelse
        return .text(t.emoji_none, theme.muted, palette.hintList(a, &.{t.hint_close}));
    const entry = emoji.get(cell.emoji);
    if (k.tones) |tone| return preview(
        p,
        a,
        entry,
        entry.withTone(tone),
        &.{ t.hint_tone, t.hint_insert_remember, t.hint_tab_back },
    );
    if (k.support == .secure_input)
        return .text(t.secure_input, theme.accent, palette.hintList(a, &.{ t.hint_copy, t.hint_close }));
    const all = [_][]const u8{ t.hint_tones, t.hint_insert, t.hint_copy_cmd, t.hint_close };
    return preview(p, a, entry, cell.glyph, if (entry.hasTones()) &all else all[1..]);
}

fn preview(
    p: *const Palette,
    a: Allocator,
    entry: emoji.Emoji,
    glyph: []const u8,
    hints: []const []const u8,
) FooterModel {
    var codes: std.ArrayList(u8) = .empty;
    var it = entry.shortcodes();
    // Shortcodes are a hint; a full arena just shortens the list.
    while (it.next()) |code| codes.print(
        a,
        "{s}:{s}:",
        .{ if (codes.items.len > 0) " " else "", code },
    ) catch break;
    return .{
        .label = .{ .emoji = .{ .glyph = glyph, .name = entry.nameIn(p.lang), .shortcodes = codes.items } },
        .hints = palette.hintList(a, hints),
    };
}

/// The body when no emoji matches the search.
pub fn emptyStateModel(p: *const Palette, a: Allocator) EmptyStateModel {
    return .{
        .title = texts.print("emoji_empty", a, p.lang, .{searchOf(p.emoji.query.items)}),
        .detail = texts.of(p.lang).emoji_empty_detail,
    };
}

/// The answers to the permission question, below its title and text; null
/// while it is not asked.
pub fn promptRows(p: *const Palette, a: Allocator) ?[2]PromptRowModel {
    const prompt = p.emoji.prompt orelse return null;
    const t = texts.of(p.lang);
    return .{
        .{
            .row = .open_settings,
            .icon = "⚙️",
            .title = t.prompt_settings,
            .detail = texts.print("prompt_settings_detail", a, p.lang, .{prompt.glyph}),
            .key = "↵",
            .selected = prompt.row == .open_settings,
        },
        .{
            .row = .copy_only,
            .icon = "📋",
            .title = t.prompt_copy_only,
            .detail = texts.print("prompt_copy_detail", a, p.lang, .{prompt.glyph}),
            .key = "⌘↵",
            .selected = prompt.row == .copy_only,
        },
    };
}

// The grid's geometry, in points from the top left of its content; y grows
// downwards.

pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn contains(r: Rect, x: f32, y: f32) bool {
        return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h;
    }
};

/// What a point of the grid is on.
pub const GridHit = union(enum) { cell: usize, tone: Tone };

/// The top of every line.
pub fn lineOffsets(k: *const Picker, a: Allocator) Allocator.Error![]f32 {
    const tops = try a.alloc(f32, k.lines.items.len);
    var y: f32 = 0;
    for (k.lines.items, tops) |l, *top| {
        top.* = y;
        y += l.height();
    }
    return tops;
}

pub fn totalHeight(k: *const Picker) f32 {
    return lineTop(k, k.lines.items.len);
}

fn lineTop(k: *const Picker, line: usize) f32 {
    var y: f32 = 0;
    for (k.lines.items[0..line]) |l| y += l.height();
    return y;
}

fn columnX(column: usize) f32 {
    return grid_padding + @as(f32, @floatFromInt(column)) * (cell_size + cell_gap);
}

/// The place of the cell `index`; null when there is no such cell.
pub fn cellRect(k: *const Picker, index: usize) ?Rect {
    if (index >= k.cell_lines.items.len) return null;
    const line = k.cell_lines.items[index];
    const x = columnX(index - k.lines.items[line].cells.start);
    return .{ .x = x, .y = lineTop(k, line), .w = cell_size, .h = cell_size };
}

/// The place of a skin tone; null while the tones are closed.
pub fn toneRect(k: *const Picker, tone: Tone) ?Rect {
    for (k.lines.items, 0..) |l, i| if (l == .tones) return .{
        .x = tones_margin_x + columnX(tone.index()),
        .y = lineTop(k, i) + tones_padding_y,
        .w = cell_size,
        .h = cell_size,
    };
    return null;
}

/// The cell or skin tone at a point; null in a gap, on a title and outside.
pub fn hitTestGrid(k: *const Picker, x: f32, y: f32) ?GridHit {
    var top: f32 = 0;
    for (k.lines.items) |l| {
        const bottom = top + l.height();
        if (y >= bottom) {
            top = bottom;
            continue;
        }
        switch (l) {
            .section => {},
            .cells => |r| for (r.start..r.end) |i| {
                const cell: Rect = .{ .x = columnX(i - r.start), .y = top, .w = cell_size, .h = cell_size };
                if (cell.contains(x, y)) return .{ .cell = i };
            },
            .tones => for (0..Tone.count) |i| {
                const tone = Tone.fromIndex(i).?;
                if (toneRect(k, tone)) |r| if (r.contains(x, y)) return .{ .tone = tone };
            },
        }
        return null;
    }
    return null;
}

/// Where the last key or click scrolls the grid, which shows `view_h` points
/// from `offset` on, always within its content. `tops` are the
/// `lineOffsets`. The request is done after this.
pub fn takeScroll(k: *Picker, tops: []const f32, offset: f32, view_h: f32) f32 {
    const lines = k.lines.items;
    var y = offset;
    switch (k.scroll) {
        .none => {},
        .line_top => |line| if (tops.len > 0) {
            y = tops[@min(line, tops.len - 1)];
        },
        .reveal => |line| if (line < tops.len) {
            // A title brings its first row along.
            const last = if (line + 1 < lines.len and lines[line] == .section) line + 1 else line;
            y = palette.scrollToShow(tops[line], tops[last] + lines[last].height(), offset, view_h) orelse offset;
        },
    }
    k.scroll = .none;
    return std.math.clamp(y, 0, @max(0, totalHeight(k) - view_h));
}

const testing = std.testing;
const TestPalette = palette.TestPalette;

test "the footer previews the selected emoji with its keys" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const de = texts.de;
    try p.setUserQuery(":daumen hoch");
    const label = footerModel(p, t.arena.allocator()).label.emoji;
    try testing.expectEqualStrings("👍", label.glyph);
    try testing.expectEqualStrings("Daumen hoch", label.name);
    try testing.expect(std.mem.startsWith(u8, label.shortcodes, ":"));
    try t.expectHints(&.{ de.hint_tones, de.hint_insert, de.hint_copy_cmd, de.hint_close });
    toggleTones(p);
    try t.expectHints(&.{ de.hint_tone, de.hint_insert_remember, de.hint_tab_back });
    p.emoji.closeTones();
    setSupport(p, .secure_input);
    try t.expectLabel(de.secure_input, theme.accent);
    try p.setUserQuery("qqqq");
    try t.expectLabel("0 Emoji", theme.muted);
    try testing.expectEqualStrings("Kein Emoji für „qqqq“", emptyStateModel(p, t.arena.allocator()).title);
}

test "a held cell opens its skin tones once and its release inserts nothing" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    try p.setUserQuery(":daumen hoch");
    holdStart(p, 0, 10);
    try testing.expect(!holdTick(p, 0, 10.3, true));
    // The pointer left the cell for a moment.
    try testing.expect(!holdTick(p, 0, 10.5, false));
    try testing.expect(!holdTick(p, 1, 10.5, true));
    try testing.expect(p.emoji.tones == null);
    try testing.expect(holdTick(p, 0, 10.5, true));
    try testing.expect(p.emoji.tones != null);
    try testing.expect(!holdTick(p, 0, 11, true));
    try testing.expect(!releaseCell(p, 0));
    try testing.expect(p.emoji.tones != null);
    try testing.expectEqual(@as(usize, 0), t.fake.output().len);
    // A short press is a click; a cancelled one is nothing, also for a late tick.
    holdStart(p, 0, 20);
    try testing.expect(releaseCell(p, 0));
    try testing.expectEqualStrings("👍", t.fake.output()[0].insert);
    holdStart(p, 0, 30);
    holdCancel(p);
    try testing.expect(!holdTick(p, 0, 31, true));
    try testing.expect(p.emoji.tones == null);
}

test "a held cell without skin tones stays a click" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    try p.setUserQuery(":herz");
    holdStart(p, 0, 0);
    try testing.expect(!holdTick(p, 0, 1, true));
    try testing.expectEqual(@as(usize, 0), t.fake.beeps);
    try testing.expect(releaseCell(p, 0));
    try testing.expectEqual(@as(usize, 1), t.fake.output().len);
}

test "clicks on tones, categories and cells that are not there do nothing" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    try showFromHotkey(p);
    clickCategory(p, 1);
    try testing.expectEqual(p.emoji.sections.items[1].start, p.emoji.selected);
    try testing.expectEqual(@as(?usize, 1), p.emoji.sectionOf(p.emoji.selected));
    clickCategory(p, p.emoji.sections.items.len);
    clickCell(p, p.emoji.cells.items.len);
    rightClickCell(p, p.emoji.cells.items.len);
    clickTone(p, .default);
    clickPromptRow(p, .copy_only);
    try testing.expectEqual(p.emoji.sections.items[1].start, p.emoji.selected);
    try testing.expectEqual(@as(usize, 0), t.fake.output().len);

    try p.setUserQuery("daumen hoch");
    rightClickCell(p, 0);
    const tone = Tone.fromIndex(3).?;
    clickTone(p, tone);
    const want = emoji.get(p.emoji.cells.items[0].emoji).withTone(tone);
    try testing.expectEqualStrings(want, t.fake.output()[0].insert);
    try testing.expectEqual(tone, p.emoji.prefs.tone);
}

test "the permission question has two answers" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const a = t.arena.allocator();
    setSupport(p, .needs_permission);
    try p.setUserQuery(":herz");
    try testing.expect(promptRows(p, a) == null);
    clickCell(p, 0);
    const rows = promptRows(p, a).?;
    try testing.expect(rows[0].selected and !rows[1].selected);
    try testing.expect(std.mem.find(u8, rows[1].detail, p.emoji.prompt.?.glyph) != null);
    try t.expectLabel(texts.de.emoji_permission_needed, theme.muted);
    vertical(p, true);
    try testing.expect(promptRows(p, a).?[1].selected);
    clickPromptRow(p, .open_settings);
    const out = t.fake.output();
    try testing.expect(out[0] == .copy and out[1] == .request_insert_permission);
    try testing.expect(promptRows(p, a) == null);
}

test "every cell and tone is hit in its place, gaps and titles are not" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const k = &p.emoji;
    const a = t.arena.allocator();
    try showFromHotkey(p);
    const tops = try lineOffsets(k, a);
    try testing.expectEqual(k.lines.items.len, tops.len);
    try testing.expectEqual(totalHeight(k), tops[tops.len - 1] + k.lines.items[tops.len - 1].height());
    for (0..k.cells.items.len) |i| {
        const r = cellRect(k, i).?;
        try testing.expectEqual(tops[k.cell_lines.items[i]], r.y);
        try testing.expectEqual(GridHit{ .cell = i }, hitTestGrid(k, r.x + r.w / 2, r.y + r.h / 2).?);
        try testing.expect(hitTestGrid(k, r.x + r.w + 1, r.y) == null);
        try testing.expect(hitTestGrid(k, r.x, r.y + r.h + 1) == null);
    }
    try testing.expect(cellRect(k, k.cells.items.len) == null);
    try testing.expect(hitTestGrid(k, 20, 5) == null);
    try testing.expect(hitTestGrid(k, 20, -5) == null);
    try testing.expect(hitTestGrid(k, 20, totalHeight(k) + 5) == null);

    try p.setUserQuery("daumen hoch");
    try testing.expect(toneRect(k, .default) == null);
    toggleTones(p);
    for (0..Tone.count) |i| {
        const tone = Tone.fromIndex(i).?;
        const r = toneRect(k, tone).?;
        try testing.expectEqual(GridHit{ .tone = tone }, hitTestGrid(k, r.x + 1, r.y + 1).?);
    }
}

test "the grid scrolls once to what a key selected, within its content" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const k = &p.emoji;
    try showFromHotkey(p);
    const tops = try lineOffsets(k, t.arena.allocator());
    const view_h: f32 = 260;
    try testing.expectEqual(@as(f32, 0), takeScroll(k, tops, 500, view_h));
    try testing.expectEqual(@as(f32, 500), takeScroll(k, tops, 500, view_h));
    // ← brings the first row back with its title.
    k.selected = 1;
    step(p, false);
    try testing.expectEqual(@as(f32, 0), takeScroll(k, tops, 500, view_h));
    clickCategory(p, 2);
    const section = k.cell_lines.items[k.selected] - 1;
    try testing.expectEqual(tops[section], takeScroll(k, tops, 0, view_h));
    clickCategory(p, k.sections.items.len - 1);
    k.selected = k.cells.items.len - 1;
    k.revealSelected();
    try testing.expectEqual(totalHeight(k) - view_h, takeScroll(k, tops, 0, view_h));
    try testing.expectEqual(totalHeight(k) - view_h, takeScroll(k, tops, 1e9, view_h));
}

// nanoui: the view until AppKit's replaces it. From here to the end
// everything goes with it.

const ui = @import("nanoui").ui;
const colors = theme.nanoui_colors;
const nanoui_accent_border = theme.nanouiColor(accent_border);
const log = std.log.scoped(.emoji_view);

/// The grid, or the permission prompt, or the empty state.
pub fn body(p: *Palette, c: *ui.Context) void {
    const k = &p.emoji;
    if (promptRows(p, c.alloc())) |rows| return promptBody(p, c, &rows);
    if (k.cells.items.len == 0) {
        const m = emptyStateModel(p, c.alloc());
        const box = ui.div(c).column().sizeFull().center().gap(6);
        defer box.end();
        ui.text(c, m.title, .{ .size = 15, .color = colors.text });
        ui.text(c, m.detail, .{ .size = 12, .color = colors.muted });
        return;
    }
    if (k.sections.items.len > 0) categoryBar(p, c);
    grid(p, c);
}

fn categoryBar(p: *Palette, c: *ui.Context) void {
    const k = &p.emoji;
    const current = k.sectionOf(k.selected);
    {
        const bar = ui.div(c).row().wFull().h(category_bar_height).px(12).gap(4).itemsCenter();
        defer bar.end();
        for (k.sections.items, 0..) |s, i| {
            const tab = ui.div(c).size(30, 28).rounded(6).center().control();
            defer tab.end();
            if (current == i) _ = tab.bg(colors.selection) else _ = tab.hover(colors.surface);
            if (tab.clicked()) clickCategory(p, i);
            p.glyphs.draw(c, s.section.icon(), 18);
        }
        ui.spacer(c);
        ui.text(
            c,
            if (current) |i| k.sections.items[i].section.title(p.lang) else "",
            .{ .size = 11, .color = colors.placeholder },
        );
        ui.text(c, "⌥←→", .{ .size = 11, .color = colors.muted });
    }
    ui.div(c).wFull().h(1).bg(colors.border).end();
}

/// The lines in view of a scrolling box, with room for those above and
/// below: the whole table is 170 rows of twelve.
fn grid(p: *Palette, c: *ui.Context) void {
    const k = &p.emoji;
    const id = c.peekId(null);
    const view_h = if (c.rects.get(id)) |r| r.h else 260;
    const tops = lineOffsets(k, c.alloc()) catch return;
    const total = totalHeight(k);
    const offset = takeScroll(k, tops, c.scroll.get(id) orelse 0, view_h);
    c.scroll.put(c.gpa, id, offset) catch |e| log.warn("Emoji-Raster: Scrollposition verloren: {t}", .{e});

    const box = ui.div(c).column().wFull().grow().scrollY();
    defer box.end();
    var first: usize = 0;
    while (first + 1 < tops.len and tops[first + 1] <= offset) first += 1;
    if (tops[first] > 0) ui.div(c).wFull().h(tops[first]).end();
    // A cell may open or close the skin tones while the lines are drawn (a
    // right-click, a long press): the lines then differ from `tops` until
    // the next pass, which the change asks for.
    const n = tops.len;
    var i = first;
    while (i < n and i < k.lines.items.len and tops[i] < offset + view_h) : (i += 1) {
        ui.keyInt(c, i);
        lineView(p, c, k.lines.items[i]);
    }
    if (i < n) ui.div(c).wFull().h(total - tops[i]).end();
}

fn lineView(p: *Palette, c: *ui.Context, l: Line) void {
    switch (l) {
        .section => |s| {
            const row = ui.div(c).row().wFull().h(section_height).px(16).pt(10).justifyBetween();
            defer row.end();
            ui.text(c, s.title, .{ .size = 11, .line_height = 15, .color = colors.placeholder, .truncate = .ellipsis });
            if (s.detail) |d| ui.text(c, d, .{ .size = 11, .line_height = 15, .color = colors.placeholder });
        },
        .cells => |r| {
            const row = ui.div(c).row().wFull().h(cells_height).px(grid_padding).gap(cell_gap);
            defer row.end();
            for (r.start..r.end) |i| cellView(p, c, i);
        },
        .tones => tonesView(p, c),
    }
}

fn cellView(p: *Palette, c: *ui.Context, index: usize) void {
    const k = &p.emoji;
    const cell = k.cells.items[index];
    const entry = emoji.get(cell.emoji);
    const selected = index == k.selected;
    const box = ui.div(c).size(cell_size, cell_size).rounded(8).center().control();
    defer box.end();
    if (selected)
        _ = box.bg(colors.selection_overlay).border(nanoui_accent_border)
    else
        _ = box.hover(colors.surface);
    const it = box.interaction();
    if (it.right_pressed) {
        c.changed = true;
        rightClickCell(p, index);
    }
    if (it.pressed) {
        if (c.input.pressed or k.hold == null or k.hold.?.cell != index) holdStart(p, index, c.time);
        const armed = it.hovered and entry.hasTones();
        if (holdTick(p, index, c.time, armed)) {
            c.changed = true;
        } else if (armed) if (holdRemaining(p, index, c.time)) |s| c.frameIn(s);
    }
    if (it.clicked) {
        c.changed = true;
        _ = releaseCell(p, index);
    }
    p.glyphs.draw(c, cell.glyph, glyph_size);
    if (entry.hasTones()) ui.div(c).absolute().offset(
        cell_size - 9,
        cell_size - 9,
    ).size(5, 5).rounded(3).bg(colors.placeholder).end();
}

fn tonesView(p: *Palette, c: *ui.Context) void {
    const k = &p.emoji;
    const cell = k.selectedCell() orelse return;
    const entry = emoji.get(cell.emoji);
    const chosen = k.tones orelse .default;
    const outer = ui.div(c).wFull().px(tones_margin_x).pb(tones_margin_bottom);
    defer outer.end();
    const row = ui.div(c).row().wFull().itemsCenter().gap(cell_gap).px(grid_padding).py(tones_padding_y).rounded(10)
        .bg(colors.surface).border(colors.border);
    defer row.end();
    for (0..Tone.count) |i| {
        const tone = Tone.fromIndex(i).?;
        const variant = ui.div(c).size(cell_size, cell_size).rounded(8).center().control();
        defer variant.end();
        if (tone == chosen) _ = variant.bg(colors.selection_overlay).border(nanoui_accent_border);
        if (variant.clicked()) clickTone(p, tone);
        p.glyphs.draw(c, entry.withTone(tone), glyph_size);
    }
    ui.spacer(c);
    ui.text(c, texts.of(p.lang).tones_hint, .{ .size = 11, .color = colors.muted });
}

fn promptBody(p: *Palette, c: *ui.Context, rows: []const PromptRowModel) void {
    const t = texts.of(p.lang);
    {
        const pad = ui.div(c).wFull().px(10).pt(10).pb(6);
        defer pad.end();
        const card = ui.div(c).column().wFull().gap(8).px(18).py(16).rounded(10)
            .bg(colors.selection).border(nanoui_accent_border);
        defer card.end();
        ui.text(c, t.prompt_title, .{ .size = 15, .line_height = 20, .color = colors.text });
        ui.text(c, t.prompt_body, .{ .size = 12, .line_height = 18, .color = colors.muted, .wrap = true });
    }
    for (rows) |r| {
        const row = ui.div(c).row().wFull().h(theme.row_height).px(16).gap(12).itemsCenter().control();
        defer row.end();
        if (r.selected) _ = row.bg(colors.selection) else _ = row.hover(colors.surface);
        if (row.clicked()) clickPromptRow(p, r.row);
        palette.commandTile(p, c, r.icon);
        {
            const col = ui.div(c).column().grow().minW(0).gap(1);
            defer col.end();
            ui.text(c, r.title, .{ .size = 14.5, .line_height = 18, .color = colors.text, .truncate = .ellipsis });
            ui.text(c, r.detail, .{ .size = 11, .line_height = 14, .color = colors.muted, .truncate = .ellipsis });
        }
        ui.text(c, r.key, .{ .size = 11, .color = colors.muted });
        if (r.selected) palette.selectionBar(c, 16, 11);
    }
}

test "nanoui lays the cells and tones out where the geometry says" {
    var h: tests_palette.Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    try h.palette.showEmoji();
    h.t.frame();
    h.typeText("hand");
    toggleTones(&h.palette);
    h.t.frame();
    const k = &h.palette.emoji;
    var found: std.ArrayList(Rect) = .empty;
    defer found.deinit(testing.allocator);
    const top = theme.header_height + 1;
    var it = h.t.ctx.rects.valueIterator();
    while (it.next()) |r| if (r.w == cell_size and r.h == cell_size)
        try found.append(testing.allocator, .{ .x = r.x, .y = r.y - top, .w = r.w, .h = r.h });
    // The row of the selected cell, the tones below it and the next rows.
    for (0..3 * columns) |i| try expectPlace(found.items, cellRect(k, i).?);
    for (0..Tone.count) |i| try expectPlace(found.items, toneRect(k, Tone.fromIndex(i).?).?);
}

fn expectPlace(found: []const Rect, want: Rect) !void {
    for (found) |r| if (std.meta.eql(r, want)) return;
    std.debug.print("no box at {any}\n", .{want});
    return error.NoBox;
}

const tests_palette = @import("tests_palette.zig");
