//! The launcher view: a search field, the ranked results and the selection,
//! with the calculator (`calc_view.zig`), the emoji picker
//! (`emoji_view.zig`) and the help (`help_view.zig`) in the same panel.
//!
//! The palette owns the query, the rows and what is selected. It never
//! launches, copies or hides anything itself: it emits an `Event`, and the
//! agent (or a test) decides.
//!
//! It knows no toolkit: the views hand it keys (`handleKey`,
//! `handleCharShortcut`), the field's text (`setUserQuery`, `preparePaste`)
//! and clicks, and draw what the models (`headerLabel`, `footerModel`, …)
//! say. Models put their strings into the arena they are given. nanoui's
//! view at the end of the file does the same until AppKit's replace it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../core.zig");
const theme = @import("theme.zig");
const calc_view = @import("calc_view.zig");
const emoji_view = @import("emoji_view.zig");
const help_view = @import("help_view.zig");
const texts = @import("texts.zig");
const Glyphs = @import("glyphs.zig").Glyphs;
const IconFiles = @import("icon_files.zig").IconFiles;
const QueryBuffer = @import("query_buffer.zig").QueryBuffer;

/// Emoji pictures cached while the palette is open (16 KB each): at most
/// `glyphs_max`, trimmed to `glyphs_kept`; `glyphs_kept_closed` stay while
/// it is closed. A dropped one costs about 0,15 ms to draw again.
const glyphs_max = 256;
const glyphs_kept = 192;
const glyphs_kept_closed = 96;
/// The app list holds the PNG bytes of its first rows itself, so the rows a
/// show lists draw without reading a file: eight fit the panel, and nanoui
/// builds up to fifteen (a new window's first frame takes the panel's whole
/// height for the list's, plus four rows of overscan). Whoever makes the
/// list reads them (`mac/icons.zig`, `preload`).
pub const icons_in_memory = 16;
/// Icon files read for the rows further down (a few KB each): at most
/// `icon_files_max`, trimmed to `icon_files_kept`; `icon_files_kept_closed`
/// stay while the palette is closed, for a calculation that comes back
/// with the rows it had.
const icon_files_max = 64;
const icon_files_kept = 48;
const icon_files_kept_closed = 16;
const Action = core.Action;
const Item = core.Item;
const Catalog = core.Catalog;
const SearchHit = core.SearchHit;

/// The keys that do something in the palette (`Palette.handleKey`).
pub const Key = enum { enter, escape, tab, up, down, left, right, backspace, delete };
/// The keys of `Palette.pressAhead`.
pub const Pressed = Key;

/// The modifier keys held with a key.
pub const Mods = struct {
    cmd: bool = false,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,

    /// Whether exactly the modifiers of `want` are held.
    fn are(m: Mods, want: Mods) bool {
        return std.meta.eql(m, want);
    }
};

/// What a paste comes to (`Palette.preparePaste`).
pub const PasteAction = union(enum) {
    /// The clipboard holds no text.
    none,
    /// Several lines became the block; the query is its preview.
    block_set,
    /// One line for the field to insert at the caret, owned by the caller:
    /// free it with the palette's `gpa`.
    insert_line: []u8,
};

/// What the space between header and footer shows.
pub const Screen = enum { emoji, help, calculator, hits, empty };

/// The footer: a text or the selected emoji on the left, the keys on the right.
pub const FooterModel = struct {
    label: Label,
    hints: []const []const u8,

    pub const Label = union(enum) {
        text: struct { str: []const u8, color: theme.Color },
        emoji: struct { glyph: []const u8, name: []const u8, shortcodes: []const u8 },
    };

    pub fn text(str: []const u8, color: theme.Color, hints: []const []const u8) FooterModel {
        return .{ .label = .{ .text = .{ .str = str, .color = color } }, .hints = hints };
    }
};

/// The two centred lines of a body without rows.
pub const EmptyStateModel = struct { title: []const u8, detail: []const u8 };

/// The glyph on the tile of the "Emoji" row.
pub const emoji_command_glyph = "😀";
/// Shown between the lines of a pasted block.
const block_separator = " ⏎ ";

pub const InsertSupport = emoji_view.InsertSupport;

pub const Event = union(enum) {
    dismiss,
    activate: Action,
    /// Put this text on the clipboard and close: a result or an emoji.
    copy: []const u8,
    /// Close and insert this text into the app in front: an emoji.
    insert: []const u8,
    /// Ask macOS for the Accessibility permission that inserting needs.
    request_insert_permission,
    /// The emoji preferences changed; persist them.
    emoji_prefs: core.emoji.Prefs,
    /// The help was opened for the first time; the footer tip is done.
    help_seen,
    /// An app's icon file is gone from the cache; the app is among the
    /// `pendingIcons` again.
    icons_lost,
    quit,
};

/// What the palette asks of whoever shows it: the agent, or a test.
pub const Host = struct {
    ctx: *anyopaque,
    /// Strings in the event are valid during the call.
    emit: *const fn (ctx: *anyopaque, e: Event) void,
    /// The clipboard's text for ⌘V, owned by the caller; null for none.
    clipboard: *const fn (ctx: *anyopaque, gpa: Allocator) ?[]u8,
    /// A monotonic clock in milliseconds.
    now_ms: *const fn (ctx: *anyopaque) i64,
    beep: *const fn (ctx: *anyopaque) void,
};

/// Where the next frame scrolls the list.
const Reveal = enum { none, top, selected };

pub const Palette = struct {
    gpa: Allocator,
    io: std.Io,
    home: ?[]const u8,
    /// The language of every text and of the emoji names.
    lang: core.Language,
    /// How the calculator reads and writes numbers.
    numbers: core.Language,
    host: Host,
    /// The query; the text field on screen follows it.
    query: QueryBuffer = .{},
    /// The text the rows were computed for.
    seen: std.ArrayList(u8) = .empty,
    placeholder: []const u8,
    /// Lines pasted as one block; the field then only previews them.
    block: ?[][]u8 = null,
    /// Whether a paste with several lines becomes a block (the calculator
    /// adds them up) or one line (the emoji search).
    accepts_blocks: bool = true,
    /// The installed apps, with the icons rendered so far, and the commands.
    catalog: Catalog,
    /// The row a typed path or web address stands for; it replaces the
    /// search results while the query names exactly one target.
    direct: ?Catalog = null,
    results: []SearchHit = &.{},
    selected: usize = 0,
    reveal: Reveal = .none,
    loading: bool = true,
    calc: calc_view.Calculator,
    emoji: emoji_view.Picker = .{},
    help: help_view.State = .{},
    /// Colour emoji, drawn once each.
    glyphs: Glyphs,
    /// The icon files of the rows on screen.
    icon_files: IconFiles,
    /// For the strings of one frame's direct target detection.
    scratch: std.heap.ArenaAllocator,
    /// What nanoui's text field edits, and the query's generation it shows.
    nanoui_query: ui.TextBuffer = .{},
    nanoui_generation: u64 = 0,

    pub const view = nanouiView;

    pub fn init(gpa: Allocator, io: std.Io, home: ?[]const u8, locale: core.Locale, host: Host) Palette {
        var p: Palette = .{
            .gpa = gpa,
            .io = io,
            .home = home,
            .lang = locale.language,
            .numbers = locale.numbers,
            .host = host,
            .placeholder = texts.of(locale.language).search_placeholder,
            .catalog = .empty(gpa),
            .calc = .init(gpa, locale),
            .glyphs = .init(gpa),
            .icon_files = .init(gpa, io),
            .scratch = .init(gpa),
        };
        p.query.focus();
        return p;
    }

    pub fn deinit(p: *Palette) void {
        p.nanoui_query.deinit();
        p.query.deinit(p.gpa);
        p.seen.deinit(p.gpa);
        p.freeBlock();
        p.catalog.deinit();
        if (p.direct) |*d| d.deinit();
        p.gpa.free(p.results);
        p.calc.deinit();
        p.emoji.deinit(p.gpa);
        p.glyphs.deinit();
        p.icon_files.deinit();
        p.scratch.deinit();
        p.* = undefined;
    }

    pub fn emit(p: *Palette, e: Event) void {
        p.host.emit(p.host.ctx, e);
    }

    pub fn beep(p: *Palette) void {
        p.host.beep(p.host.ctx);
    }

    pub fn now(p: *Palette) i64 {
        return p.host.now_ms(p.host.ctx);
    }

    pub fn text(p: *const Palette) []const u8 {
        return p.query.text();
    }

    // The agent's side.

    /// Takes the app list from a background scan; it is copied.
    ///
    /// The first list ends the loading state and applies the query typed so
    /// far. Later lists come from the rescan on every show; they replace the
    /// rows only when apps came, went or changed, and then keep the query,
    /// the calculator and the selected app. Returns whether anything changed.
    pub fn setCatalog(p: *Palette, apps: []const Item) !bool {
        // Compared before anything is copied: most lists are the one on screen.
        if (!p.loading and p.sameApps(apps)) return false;
        var next = try withCommands(p.gpa, apps, p.lang);
        errdefer next.deinit();
        if (p.loading) {
            p.loading = false;
            p.catalog.deinit();
            p.catalog = next;
            try p.refresh();
            return true;
        }
        try p.replaceAppRows(next);
        return true;
    }

    /// Whether `apps` are the catalog's rows before its own commands.
    fn sameApps(p: *const Palette, apps: []const Item) bool {
        const rows = p.catalog.items;
        var n: usize = 0;
        for (apps) |it| {
            if (it.action.isCommand()) continue;
            if (n >= rows.len or !rows[n].eql(it)) return false;
            n += 1;
        }
        for (rows[n..]) |row| if (!row.action.isCommand()) return false;
        return true;
    }

    /// Searches a newer app list with the query on screen. Unlike typing,
    /// this leaves the calculator, a typed target and the selected app
    /// alone: the list may arrive while the user is about to press Enter.
    fn replaceAppRows(p: *Palette, next: Catalog) !void {
        const kept: ?Action = if (p.selectedItem()) |it| it.action else null;
        var old = p.catalog;
        p.catalog = next;
        defer old.deinit();
        // A typed target, the history, a sheet, the emoji picker and the help list no apps.
        if (p.direct != null or !p.calc.listsApps() or p.emoji.active() or p.help.showing) return;

        const query = try core.Query.init(p.gpa, p.text());
        defer query.deinit(p.gpa);
        p.setResults(try p.search(query, p.text()));
        // A selected calculator row stays where it is.
        const offset = p.hitOffset();
        if (p.selected >= offset) {
            p.selected = offset;
            if (kept) |action| for (p.results, 0..) |hit, i| {
                if (p.catalog.items[hit.index].action.eql(action)) {
                    p.selected = offset + i;
                    break;
                }
            };
        }
        p.reveal = .selected;
    }

    /// Attaches a rendered icon to its app, by bundle path, unless the app
    /// has one already. The icons go into the app list itself, so the next
    /// show keeps them; its bytes only for the first rows (`icons_in_memory`).
    /// Returns whether a row changed.
    pub fn setIcon(p: *Palette, app: []const u8, icon: core.Icon) !bool {
        for (p.catalog.items, 0..) |it, i| {
            if (it.icon != null) continue;
            switch (it.action) {
                .launch_application => |path| if (std.mem.eql(u8, path, app)) {
                    const kept: core.Icon = if (i < icons_in_memory) icon else .{ .path = icon.path };
                    try p.catalog.setIcon(i, kept);
                    return true;
                },
                else => {},
            }
        }
        return false;
    }

    /// App bundles that still use their monogram tile, in catalog order;
    /// the slice is the caller's, the paths stay the catalog's.
    pub fn pendingIcons(p: *const Palette, gpa: Allocator) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (p.catalog.items) |it| if (it.icon == null) switch (it.action) {
            .launch_application => |path| try out.append(gpa, path),
            else => {},
        };
        return out.toOwnedSlice(gpa);
    }

    pub fn resultCount(p: *const Palette) usize {
        return p.results.len;
    }

    /// Clears the query, resets the selection, and scrolls back to the top.
    pub fn reset(p: *Palette) !void {
        emoji_view.leave(p);
        p.calc.clearView();
        p.freeBlock();
        p.help.example = null;
        p.query.clear();
        try p.refresh();
        p.selected = 0;
        p.reveal = .top;
    }

    /// Keys typed before the panel had the keyboard (a UI process that was
    /// still starting), added to the query; the next frame searches.
    pub fn typeAhead(p: *Palette, typed: []const u8) !void {
        const joined = try std.mem.concat(p.gpa, u8, &.{ p.text(), typed });
        defer p.gpa.free(joined);
        try p.query.set(p.gpa, joined);
    }

    /// A key pressed before the panel had the keyboard, after the text typed
    /// before it: the query is searched first, then the key does what it
    /// does in the panel. Only ↵ has more than one meaning; with the others
    /// a modifier is still held from the hot key.
    pub fn pressAhead(p: *Palette, k: Pressed, m: Mods) !void {
        _ = try p.refreshIfStale();
        _ = try p.handleKey(k, if (k == .enter) m else .{});
    }

    /// The panel was closed to free memory; its window and caches go.
    pub fn unloaded(p: *Palette) void {
        p.glyphs.trim(0);
        p.icon_files.trim(0);
    }

    /// The panel is closing. A result on screen goes into the history.
    pub fn closed(p: *Palette, now_ms: i64) !void {
        // The emoji the next open shows first are among the recent ones.
        p.glyphs.trim(glyphs_kept_closed);
        p.icon_files.trim(icon_files_kept_closed);
        try p.calc.closed(now_ms);
    }

    /// Gets the palette ready to show: a fresh search, or the last
    /// calculation if it closed a moment ago. Neither calculates anything.
    pub fn prepareShow(p: *Palette, now_ms: i64) !void {
        p.query.focus();
        if (!p.calc.restore(now_ms)) return p.reset();
        p.selected = 0;
        // Typing replaces the task, an arrow key keeps it to calculate on.
        p.query.selectAll();
    }

    pub const showEmoji = emoji_view.showFromHotkey;
    pub const showingEmoji = emoji_view.showing;

    /// Whether the next frame is the emoji grid with none of its pictures
    /// made yet: the first time, and after an unload. Rendering a screen of
    /// them takes about 15 ms.
    pub fn emojiPicturesMissing(p: *const Palette) bool {
        return p.showingEmoji() and p.glyphs.count() == 0;
    }
    pub const setEmojiPrefs = emoji_view.setPrefs;
    pub const setInsertSupport = emoji_view.setSupport;
    /// Whether the help was ever opened, read by the agent in the background.
    pub const setHelpSeen = help_view.setSeen;

    // State.

    /// Replaces the query and puts the caret at its end, as a completion
    /// does; the rows follow.
    pub fn setQuery(p: *Palette, s: []const u8) !void {
        try p.query.set(p.gpa, s);
        p.freeBlock();
        try p.refresh();
    }

    /// The user changed the field's text to `new_text`: it is the query now,
    /// and a pasted block is gone. The field shows it already, so the query's
    /// generation stays, unless the search changes the text itself (`:`
    /// opens the emoji picker and is not part of its search).
    ///
    /// Typing into a block replaces it: before the field inserts into the
    /// block's preview, its view calls `dissolveBlock` and takes over the
    /// empty query.
    pub fn setUserQuery(p: *Palette, new_text: []const u8) !void {
        if (std.mem.eql(u8, new_text, p.text())) {
            _ = try p.refreshIfStale();
            return;
        }
        try p.query.take(p.gpa, new_text);
        p.freeBlock();
        try p.refresh();
    }

    /// Drops the pasted block with its preview, so nobody edits the preview.
    /// False when there is none. The rows follow with the text typed next,
    /// or with `refresh`.
    pub fn dissolveBlock(p: *Palette) bool {
        if (p.block == null) return false;
        p.freeBlock();
        p.query.clear();
        return true;
    }

    /// ⌘V with `raw` on the clipboard: several lines become a block, unless
    /// the emoji picker is open. One line, or the picker's lines as one, is
    /// for the field to insert: at the caret, or instead of a block, which
    /// is dissolved then as if the line was typed.
    pub fn preparePaste(p: *Palette, raw: []const u8) !PasteAction {
        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(p.gpa);
        var it = std.mem.splitAny(u8, raw, "\r\n");
        while (it.next()) |line| {
            const t = core.text.trim(line);
            if (t.len > 0) try lines.append(p.gpa, t);
        }
        if (lines.items.len == 0) return .none;
        if (p.accepts_blocks and lines.items.len > 1) {
            try p.setBlock(lines.items);
            return .block_set;
        }
        const line = try std.mem.join(p.gpa, " ", lines.items);
        _ = p.dissolveBlock();
        return .{ .insert_line = line };
    }

    fn setBlock(p: *Palette, lines: []const []const u8) !void {
        const preview = try std.mem.join(p.gpa, block_separator, lines);
        defer p.gpa.free(preview);
        {
            const block = try dupeLines(p.gpa, lines);
            errdefer freeLines(p.gpa, block);
            try p.query.set(p.gpa, preview);
            p.freeBlock();
            p.block = block;
        }
        try p.refresh();
    }

    fn freeBlock(p: *Palette) void {
        freeLines(p.gpa, p.block orelse return);
        p.block = null;
    }

    pub fn setResults(p: *Palette, hits: []SearchHit) void {
        p.gpa.free(p.results);
        p.results = hits;
    }

    /// Searches when the query changed since the rows were computed. Returns
    /// whether it did.
    pub fn refreshIfStale(p: *Palette) !bool {
        if (std.mem.eql(u8, p.seen.items, p.text())) return false;
        try p.refresh();
        return true;
    }

    /// Recomputes the rows for the query in the field.
    pub fn refresh(p: *Palette) !void {
        p.seen.clearRetainingCapacity();
        try p.seen.appendSlice(p.gpa, p.text());
        const raw = p.seen.items;
        p.calc.clearView();
        help_view.forgetExample(p, raw);
        p.help.showing = false;

        // The emoji picker, open or opened by a leading `:`.
        if (try emoji_view.refresh(p, raw)) return;

        // Several pasted lines are a sheet: each line on its own, then the sum.
        if (p.block) |lines| {
            p.clearDirect();
            p.setResults(&.{});
            try p.calc.showSheet(lines);
            p.selected = p.calc.rowCount() -| 1;
            p.reveal = .selected;
            return;
        }

        // A path or link names one row; searching the apps for it would only
        // add noise.
        // `?` alone lists what the palette understands.
        if (help_view.opens(raw)) {
            p.clearDirect();
            p.setResults(&.{});
            help_view.show(p);
            p.reveal = .top;
            return;
        }

        _ = p.scratch.reset(.retain_capacity);
        if (try core.DirectTarget.detect(p.scratch.allocator(), p.io, p.home, raw)) |target| {
            try p.showDirect(target);
            return;
        }
        p.clearDirect();

        // `=` alone lists the last calculations instead of searching.
        if (try p.calc.refresh(raw)) {
            p.setResults(&.{});
        } else {
            const query = try core.Query.init(p.gpa, raw);
            defer query.deinit(p.gpa);
            p.setResults(try p.search(query, raw));
        }
        p.selected = 0;
        p.reveal = .top;
    }

    fn clearDirect(p: *Palette) void {
        if (p.direct) |*d| d.deinit();
        p.direct = null;
    }

    fn showDirect(p: *Palette, target: core.DirectTarget) !void {
        const it: Item = switch (target) {
            .path => |path| .{
                .title = std.Io.Dir.path.basename(path),
                .subtitle = path,
                .action = .{ .open_path = path },
            },
            .url => |url| .{
                .title = url,
                .subtitle = texts.of(p.lang).open_in_browser,
                .action = .{ .open_url = url },
            },
        };
        p.clearDirect();
        p.direct = try Catalog.init(p.gpa, &.{it});
        const hits = try p.gpa.alloc(SearchHit, 1);
        hits[0] = .{ .index = 0, .score = 0 };
        p.setResults(hits);
        p.selected = 0;
        p.reveal = .top;
    }

    /// Searches the apps and commands. Commands only answer a query: the
    /// empty search lists the apps alone. The "Hilfe" row answers only
    /// `help` and `hilfe` (`raw`), and then comes first.
    fn search(p: *Palette, query: core.Query, raw: []const u8) ![]SearchHit {
        const hits = try p.catalog.search(p.gpa, query);
        var n: usize = 0;
        for (hits) |h| {
            const action = p.catalog.items[h.index].action;
            if (action == .open_help or (query.isEmpty() and action.isCommand())) continue;
            hits[n] = h;
            n += 1;
        }
        const help = if (help_view.isHelpWord(raw)) p.catalog.find(.open_help) else null;
        const i = help orelse return p.gpa.realloc(hits, n);
        const out = try p.gpa.realloc(hits, n + 1);
        @memmove(out[1..], out[0..n]);
        out[0] = .{ .index = i, .score = 0 };
        return out;
    }

    /// The rows the selection points into: the direct target while one is
    /// typed, otherwise the app list.
    pub fn visibleCatalog(p: *const Palette) *const Catalog {
        return if (p.direct) |*d| d else &p.catalog;
    }

    /// Rows before the first app hit: the calculator's.
    pub fn hitOffset(p: *const Palette) usize {
        return p.calc.rowCount();
    }

    fn rowCount(p: *const Palette) usize {
        if (p.help.showing) return help_view.rowCount();
        return p.hitOffset() + p.results.len;
    }

    fn selectedItem(p: *const Palette) ?Item {
        const i = std.math.sub(usize, p.selected, p.hitOffset()) catch return null;
        if (i >= p.results.len) return null;
        return p.visibleCatalog().items[p.results[i].index];
    }

    // Keys.

    fn moveUp(p: *Palette) void {
        if (p.emoji.active()) return emoji_view.vertical(p, false);
        if (p.selected == 0) return;
        p.selected -= 1;
        p.reveal = .selected;
    }

    fn moveDown(p: *Palette) void {
        if (p.emoji.active()) return emoji_view.vertical(p, true);
        if (p.selected + 1 >= p.rowCount()) return;
        p.selected += 1;
        p.reveal = .selected;
    }

    fn confirm(p: *Palette, with_task: bool) !void {
        if (p.emoji.active()) return emoji_view.confirm(p);
        if (p.help.showing) return if (with_task) p.beep() else help_view.confirm(p);
        if (with_task) {
            if (!try calc_view.copySelected(p, .with_task)) p.beep();
            return;
        }
        if (!try calc_view.confirm(p)) p.activateSelected();
    }

    fn revealSelected(p: *Palette) !void {
        if (p.emoji.active()) return emoji_view.copy(p);
        if (try calc_view.editHistoryEntry(p)) return;
        const it = p.selectedItem() orelse return;
        // A web address and a command have nothing to reveal in Finder.
        const path = it.action.path() orelse return;
        p.emit(.{ .activate = .{ .reveal_path = path } });
    }

    fn escape(p: *Palette) void {
        if (!emoji_view.escape(p)) p.emit(.dismiss);
    }

    fn backspaceOnEmpty(p: *Palette) !void {
        if (p.emoji.active()) return emoji_view.backspace(p);
        p.beep();
    }

    fn activateSelected(p: *Palette) void {
        const it = p.selectedItem() orelse return;
        switch (it.action) {
            .open_emoji_picker => return emoji_view.openFromSearch(p) catch p.beep(),
            .open_help => return help_view.open(p) catch p.beep(),
            else => p.emit(.{ .activate = it.action }),
        }
    }

    /// A click on the hit `index`, counted without the calculator's rows.
    pub fn activateHit(p: *Palette, index: usize) void {
        if (index >= p.results.len) return;
        p.selected = index + p.hitOffset();
        p.activateSelected();
    }

    /// A key pressed in the panel. False when it is the text field's: ← and
    /// → outside the emoji grid, ⌫ with something to delete, and every
    /// combination the palette has no meaning for.
    pub fn handleKey(p: *Palette, k: Key, m: Mods) !bool {
        switch (k) {
            // Closes whatever modifiers are still held from the hot key.
            .escape => p.escape(),
            .enter => if (m.are(.{ .cmd = true })) {
                try p.revealSelected();
            } else if (m.are(.{ .alt = true })) {
                if (!try calc_view.copySelected(p, .number)) p.beep();
            } else if (!m.cmd and !m.alt) {
                try p.confirm(m.shift);
            } else return false,
            .up => if (m.are(.{})) p.moveUp() else return false,
            .down => if (m.are(.{})) p.moveDown() else return false,
            .tab => {
                if (!m.are(.{})) return false;
                // Elsewhere there is nothing to go to: the field keeps the keyboard.
                if (p.emoji.active()) emoji_view.toggleTones(p);
            },
            .left, .right => {
                if (!p.emoji.active()) return false;
                if (m.are(.{ .alt = true })) {
                    emoji_view.jumpSection(p, k == .right);
                } else if (m.are(.{})) {
                    emoji_view.step(p, k == .right);
                } else return false;
            },
            .backspace, .delete => {
                // A pasted block goes as a whole.
                if (p.dissolveBlock()) {
                    try p.refresh();
                    return true;
                }
                if (k == .delete or p.text().len > 0 or m.cmd or m.ctrl or m.alt) return false;
                try p.backspaceOnEmpty();
            },
        }
        return true;
    }

    /// A character pressed with modifiers, lowercase: ⌘Q, ⌘1–⌘9, and ⌃P and
    /// ⌃N for ↑ and ↓. False when it is not the palette's.
    pub fn handleCharShortcut(p: *Palette, ch: u21, m: Mods) !bool {
        if (m.are(.{ .cmd = true })) switch (ch) {
            'q' => {
                p.emit(.quit);
                return true;
            },
            '1'...'9' => return emoji_view.quickKey(p, ch - '0'),
            else => return false,
        };
        if (!m.ctrl or m.cmd or m.alt) return false;
        switch (ch) {
            'p' => p.moveUp(),
            'n' => p.moveDown(),
            else => return false,
        }
        return true;
    }

    // What the views show.

    pub fn screen(p: *const Palette) Screen {
        if (p.emoji.active()) return .emoji;
        if (p.help.showing) return .help;
        if (p.calc.hasBody()) return .calculator;
        return if (p.results.len == 0) .empty else .hits;
    }

    /// The chip before the query: the emoji picker, a sheet or the history.
    pub fn headerLabel(p: *const Palette, a: Allocator) ?[]const u8 {
        if (p.emoji.active()) return texts.of(p.lang).emoji_row_title;
        return calc_view.headerLabel(p, a);
    }

    pub fn footerModel(p: *const Palette, a: Allocator) FooterModel {
        if (p.emoji.active()) return emoji_view.footerModel(p, a);
        if (p.help.showing) return help_view.footerModel(p);
        if (calc_view.footerModel(p, a)) |m| return m;
        if (help_view.tip(p)) |tip| return .text(tip, theme.accent, p.searchHints(a));
        const label = p.countLabel(a);
        const shown = if (help_view.origin(p)) |o| a.print("{s} · {s}", .{ label, o }) catch label else label;
        return .text(shown, theme.muted, p.searchHints(a));
    }

    /// The `.empty` screen: loading, no apps at all or no hits.
    pub fn emptyStateModel(p: *const Palette, a: Allocator) EmptyStateModel {
        const t = texts.of(p.lang);
        if (p.loading) return .{ .title = t.loading_title, .detail = t.loading_detail };
        if (core.text.trim(p.text()).len == 0) return .{ .title = t.no_apps_title, .detail = t.no_apps_detail };
        return .{ .title = t.no_hits_title, .detail = texts.print("no_hits_detail", a, p.lang, .{p.text()}) };
    }

    /// Where a key or a new search scrolls the hit list, which shows
    /// `view_h` points from `offset` on: the new offset, or null to stay.
    /// Answers once.
    pub fn takeReveal(p: *Palette, offset: f32, view_h: f32) ?f32 {
        defer p.reveal = .none;
        switch (p.reveal) {
            .none => return null,
            .top => return 0,
            .selected => {
                const i = std.math.sub(usize, p.selected, p.hitOffset()) catch return null;
                const top = @as(f32, @floatFromInt(i)) * theme.row_height;
                return scrollToShow(top, top + theme.row_height, offset, view_h);
            },
        }
    }

    /// The PNG of the icon of the item at `at` in the visible catalog; null
    /// while it has none and shows its monogram. The bytes stay valid until
    /// the icon files are trimmed.
    pub fn iconPng(p: *Palette, at: usize) ?[]const u8 {
        const icon = p.visibleCatalog().items[at].icon orelse return null;
        if (p.icon_files.bytes(icon)) |png| return png;
        // The file left the cache (cleared by hand, say): the app shows its
        // monogram and asks for a new icon.
        if (p.direct == null) {
            p.catalog.items[at].icon = null;
            p.emit(.icons_lost);
        }
        return null;
    }

    fn countLabel(p: *const Palette, a: Allocator) []const u8 {
        const n = p.results.len;
        if (p.direct != null) return texts.count("hits_one", "hits", a, p.lang, n);
        if (p.loading) return texts.of(p.lang).loading_title;
        if (core.text.trim(p.text()).len == 0) return texts.count("apps_one", "apps", a, p.lang, n);
        return texts.count("hits_one", "hits", a, p.lang, n);
    }

    fn searchHints(p: *const Palette, a: Allocator) []const []const u8 {
        const t = texts.of(p.lang);
        const it = p.selectedItem();
        const open = if (it != null and it.?.action == .open_help) t.hint_open_help else t.hint_open;
        // A direct row replaces the app list, so the footer may only
        // advertise what the selection can actually do.
        const reveals = p.direct != null and it != null and it.?.action.path() != null;
        return if (reveals)
            hintList(a, &.{ t.hint_navigate, open, t.hint_finder, t.hint_close })
        else
            hintList(a, &.{ t.hint_navigate, open, t.hint_close });
    }
};

/// `list` in `a`: a footer's hints outlive the call that chose them.
pub fn hintList(a: Allocator, list: []const []const u8) []const []const u8 {
    return a.dupe([]const u8, list) catch &.{};
}

/// The offset that brings `top`–`bottom` into a view of `view_h` points
/// scrolled to `offset`; null when it is in view already.
pub fn scrollToShow(top: f32, bottom: f32, offset: f32, view_h: f32) ?f32 {
    if (top < offset) return top;
    return if (bottom > offset + view_h) bottom - view_h else null;
}

fn dupeLines(gpa: Allocator, lines: []const []const u8) ![][]u8 {
    const out = try gpa.alloc([]u8, lines.len);
    var n: usize = 0;
    errdefer {
        for (out[0..n]) |l| gpa.free(l);
        gpa.free(out);
    }
    while (n < lines.len) : (n += 1) out[n] = try gpa.dupe(u8, lines[n]);
    return out;
}

fn freeLines(gpa: Allocator, lines: [][]u8) void {
    for (lines) |l| gpa.free(l);
    gpa.free(lines);
}

/// The app list plus the palette's own commands, found by typing their name.
fn withCommands(gpa: Allocator, apps: []const Item, lang: core.Language) !Catalog {
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(gpa);
    for (apps) |it| if (!it.action.isCommand()) try items.append(gpa, it);
    const t = texts.of(lang);
    try items.append(gpa, .{
        .title = t.emoji_row_title,
        .subtitle = t.emoji_row_subtitle,
        .keywords = &.{ "emoji", "emojis", "smiley", "smileys", "emoticon", "symbole", "symbols" },
        .action = .open_emoji_picker,
    });
    try items.append(gpa, help_view.command(lang));
    return Catalog.init(gpa, items.items);
}

/// The letter on the tile of an app without an icon.
pub fn monogramLetter(title: []const u8) []const u8 {
    var it = core.text.iterate(title);
    _ = it.next();
    return title[0..it.offset()];
}

pub fn monogramTint(title: []const u8) theme.Color {
    var hash: u32 = 2_166_136_261;
    for (title) |b| {
        hash ^= b;
        hash *%= 16_777_619;
    }
    return theme.monogram_tints[hash % theme.monogram_tints.len];
}

const testing = std.testing;
const tests_palette = @import("tests_palette.zig");

/// A palette without any view, for the tests of what the views call.
pub const TestPalette = struct {
    fake: tests_palette.Fake,
    palette: Palette,
    /// For the models.
    arena: std.heap.ArenaAllocator,

    pub fn init(t: *TestPalette, apps: []const Item) !void {
        t.fake = .{ .arena = .init(testing.allocator) };
        t.arena = .init(testing.allocator);
        t.palette = .init(testing.allocator, testing.io, null, .both(.de), t.fake.host());
        t.palette.calc.budget_ns = tests_palette.test_budget_ns;
        _ = try t.palette.setCatalog(apps);
    }

    pub fn deinit(t: *TestPalette) void {
        t.palette.deinit();
        t.arena.deinit();
        t.fake.arena.deinit();
        t.* = undefined;
    }

    pub fn expectHints(t: *TestPalette, want: []const []const u8) !void {
        const got = t.palette.footerModel(t.arena.allocator()).hints;
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| try testing.expectEqualStrings(w, g);
    }

    pub fn expectLabel(t: *TestPalette, want: []const u8, color: theme.Color) !void {
        const got = t.palette.footerModel(t.arena.allocator()).label.text;
        try testing.expectEqualStrings(want, got.str);
        try testing.expectEqual(color, got.color);
    }
};

test "the field's text is searched and comes back only when the palette changes it" {
    const apps = tests_palette.Apps.init(&.{ "Zed", "Zoom", "Zotero" });
    defer apps.deinit();
    var t: TestPalette = undefined;
    try t.init(apps.items);
    defer t.deinit();
    const p = &t.palette;
    const shown = p.query.generation;
    try p.setUserQuery("zo");
    try testing.expectEqual(@as(usize, 2), p.resultCount());
    try testing.expectEqual(shown, p.query.generation);
    // The same text again is no new search: the selection stays.
    try testing.expect(try p.handleKey(.down, .{}));
    try p.setUserQuery("zo");
    try testing.expectEqual(@as(usize, 1), p.selected);
    // The colon opens the emoji picker and leaves the field.
    try p.setUserQuery(":herz");
    try testing.expectEqual(Screen.emoji, p.screen());
    try testing.expectEqualStrings("herz", p.text());
    try testing.expect(p.query.generation != shown);
}

test "several pasted lines become a block, one line is the field's" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const a = t.arena.allocator();
    try testing.expect(try p.preparePaste("") == .none);
    try testing.expect(try p.preparePaste(" \n\r\n") == .none);
    try testing.expect(try p.preparePaste("Hotel 3\r\n\n Taxi 4\n") == .block_set);
    try testing.expectEqualStrings("Hotel 3 ⏎ Taxi 4", p.text());
    try testing.expectEqualStrings("2 Zeilen", p.headerLabel(a).?);
    // The field shows the preview: no edit.
    try p.setUserQuery(p.text());
    try testing.expect(p.block != null);
    // Another block replaces it.
    try testing.expect(try p.preparePaste("1\n2\n3") == .block_set);
    try testing.expectEqualStrings("3 Zeilen", p.headerLabel(a).?);
    // One line replaces it as well, once the field inserted it.
    const paste_action = try p.preparePaste("  5 + 5 \n");
    defer testing.allocator.free(paste_action.insert_line);
    try testing.expectEqualStrings("5 + 5", paste_action.insert_line);
    try testing.expect(p.block == null);
    try testing.expectEqualStrings("", p.text());
    try p.setUserQuery(paste_action.insert_line);
    try testing.expectEqualStrings("10", calc_view.cardModel(p, a).?.result);
    // The emoji search has one line.
    try p.showEmoji();
    const search = try p.preparePaste("rotes\nherz\n");
    defer testing.allocator.free(search.insert_line);
    try testing.expectEqualStrings("rotes herz", search.insert_line);
}

test "typing and ⌫ dissolve a block" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    try testing.expect(!p.dissolveBlock());
    for ([_]Key{ .backspace, .delete }) |k| {
        try testing.expect(try p.preparePaste("1\n2") == .block_set);
        try testing.expect(try p.handleKey(k, .{}));
        try testing.expectEqualStrings("", p.text());
        try testing.expect(p.block == null and p.calc.sheet == null);
    }
    try testing.expect(try p.preparePaste("1\n2") == .block_set);
    const shown = p.query.generation;
    try testing.expect(p.dissolveBlock());
    try testing.expect(p.query.generation != shown);
    try p.setUserQuery("7");
    try testing.expectEqualStrings("7", p.text());
    try testing.expect(p.calc.sheet == null);
    // Also when the view changed the preview itself (⌘X).
    try testing.expect(try p.preparePaste("1\n2") == .block_set);
    try p.setUserQuery("");
    try testing.expect(p.block == null and p.calc.sheet == null);
}

test "keys act with their own modifiers and leave the others to the field" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    try p.setUserQuery("12 * 3");
    try testing.expect(try p.handleKey(.enter, .{}));
    try testing.expectEqualStrings("36", t.fake.nextCopy().?);
    try testing.expect(try p.handleKey(.enter, .{ .shift = true }));
    try testing.expectEqualStrings("12 × 3 = 36", t.fake.nextCopy().?);
    try testing.expect(try p.handleKey(.enter, .{ .alt = true }));
    try testing.expectEqualStrings("36", t.fake.nextCopy().?);
    try testing.expect(!try p.handleKey(.enter, .{ .cmd = true, .shift = true }));
    for ([_]Mods{ .{ .cmd = true }, .{ .alt = true }, .{ .shift = true }, .{ .ctrl = true } }) |m| {
        try testing.expect(!try p.handleKey(.up, m));
        try testing.expect(!try p.handleKey(.down, m));
        try testing.expect(!try p.handleKey(.tab, m));
    }
    for ([_]Key{ .left, .right, .backspace, .delete }) |k| try testing.expect(!try p.handleKey(k, .{}));
    try testing.expect(try p.handleKey(.tab, .{}));
    try testing.expectEqual(@as(usize, 0), t.fake.take().len);
    for ([_]Mods{ .{}, .{ .cmd = true, .ctrl = true, .alt = true, .shift = true } }) |m| {
        try testing.expect(try p.handleKey(.escape, m));
        try testing.expect(t.fake.take()[0] == .dismiss);
    }
    // Nothing to delete and nothing to go back to.
    try p.setUserQuery("");
    try testing.expect(try p.handleKey(.backspace, .{}));
    try testing.expectEqual(@as(usize, 1), t.fake.beeps);
}

test "in the emoji grid the arrows move the cell, ⇥ opens the tones and ⌫ leaves it" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    try p.setUserQuery(":daumen");
    try testing.expect(try p.handleKey(.right, .{}));
    try testing.expectEqual(@as(usize, 1), p.emoji.selected);
    try testing.expect(try p.handleKey(.left, .{}));
    try testing.expect(!try p.handleKey(.left, .{ .shift = true }));
    try testing.expect(try p.handleKey(.tab, .{}));
    try testing.expect(p.emoji.tones != null);
    // ⎋ closes the tones first, then the palette.
    try testing.expect(try p.handleKey(.escape, .{}));
    try testing.expect(p.emoji.tones == null);
    try testing.expectEqual(@as(usize, 0), t.fake.take().len);
    try testing.expect(!try p.handleKey(.backspace, .{}));
    try p.setUserQuery("");
    const first = p.emoji.selected;
    try testing.expect(try p.handleKey(.right, .{ .alt = true }));
    try testing.expect(p.emoji.selected > first);
    try testing.expect(try p.handleKey(.backspace, .{}));
    try testing.expect(!p.showingEmoji());
}

test "characters with modifiers quit, move and insert recent emoji" {
    const apps = tests_palette.Apps.init(&.{ "Zoom", "Zotero" });
    defer apps.deinit();
    var t: TestPalette = undefined;
    try t.init(apps.items);
    defer t.deinit();
    const p = &t.palette;
    try testing.expect(try p.handleCharShortcut('n', .{ .ctrl = true }));
    try testing.expectEqual(@as(usize, 1), p.selected);
    try testing.expect(try p.handleCharShortcut('p', .{ .ctrl = true }));
    try testing.expectEqual(@as(usize, 0), p.selected);
    try testing.expect(try p.handleCharShortcut('q', .{ .cmd = true }));
    try testing.expect(t.fake.take()[0] == .quit);
    for ([_]u21{ 'q', 'n', 'p', '1' }) |ch| try testing.expect(!try p.handleCharShortcut(ch, .{}));
    try testing.expect(!try p.handleCharShortcut('v', .{ .cmd = true }));
    // ⌘1 is the picker's, once there is a recent emoji.
    try testing.expect(!try p.handleCharShortcut('1', .{ .cmd = true }));
    try p.showEmoji();
    try testing.expect(!try p.handleCharShortcut('1', .{ .cmd = true }));
    try testing.expect(try p.handleKey(.enter, .{}));
    const inserted = t.fake.output()[0].insert;
    try testing.expect(try p.handleCharShortcut('1', .{ .cmd = true }));
    try testing.expectEqualStrings(inserted, t.fake.output()[0].insert);
}

test "a modifier still held from the hot key does not stop the keys pressed ahead" {
    const apps = tests_palette.Apps.init(&.{ "Zoom", "Zotero" });
    defer apps.deinit();
    var t: TestPalette = undefined;
    try t.init(apps.items);
    defer t.deinit();
    try t.palette.typeAhead("zo");
    try t.palette.pressAhead(.down, .{ .cmd = true });
    try testing.expectEqual(@as(usize, 1), t.palette.selected);
}

test "a click opens its hit" {
    const apps = tests_palette.Apps.init(&.{ "Zoom", "Zotero" });
    defer apps.deinit();
    var t: TestPalette = undefined;
    try t.init(apps.items);
    defer t.deinit();
    t.palette.activateHit(1);
    try testing.expectEqualStrings(
        "/Applications/Zotero.app",
        t.fake.nextActivation().?.launch_application,
    );
    t.palette.activateHit(2);
    try testing.expect(t.fake.nextActivation() == null);
}

test "the footer and the empty states say what is there" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    const a = t.arena.allocator();
    const de = texts.de;
    try testing.expectEqual(Screen.empty, p.screen());
    try testing.expectEqualStrings(de.no_apps_title, p.emptyStateModel(a).title);
    p.loading = true;
    try testing.expectEqualStrings(de.loading_title, p.emptyStateModel(a).title);
    try t.expectLabel(de.loading_title, theme.muted);
    p.loading = false;
    try t.expectLabel("0 Apps", theme.muted);
    p.setHelpSeen(false);
    try t.expectLabel(de.help_tip, theme.accent);
    try t.expectHints(&.{ de.hint_navigate, de.hint_open, de.hint_close });
    try testing.expect(p.headerLabel(a) == null);
    try p.setUserQuery("xylofon");
    try testing.expectEqualStrings("Nichts gefunden für „xylofon“", p.emptyStateModel(a).detail);
    try t.expectLabel("0 Treffer", theme.muted);
    try p.setUserQuery("hilfe");
    try testing.expectEqual(Screen.hits, p.screen());
    try t.expectHints(&.{ de.hint_navigate, de.hint_open_help, de.hint_close });
    // Only a path can be shown in Finder.
    try p.setUserQuery("https://example.com");
    try t.expectHints(&.{ de.hint_navigate, de.hint_open, de.hint_close });
    try p.setUserQuery("/tmp");
    try t.expectHints(&.{ de.hint_navigate, de.hint_open, de.hint_finder, de.hint_close });
}

test "a show selects the calculation it brings back" {
    var t: TestPalette = undefined;
    try t.init(&.{});
    defer t.deinit();
    const p = &t.palette;
    try p.setUserQuery("12 * 3");
    try p.closed(0);
    const shown = p.query.generation;
    try p.prepareShow(10 * std.time.ms_per_s);
    try testing.expect(p.query.generation != shown and p.query.focused);
    try testing.expectEqual(@as(usize, 6), p.query.selection.?.end);
    try t.expectLabel("Letzte Rechnung · vor 10 s", theme.muted);
    try p.closed(10 * std.time.ms_per_s);
    try p.prepareShow(200 * std.time.ms_per_s);
    try testing.expectEqualStrings("", p.text());
    try testing.expect(p.query.selection == null);
}

test "the list scrolls once, and only as far as the selected row needs" {
    const apps = tests_palette.Apps.init(&.{ "A", "B", "C", "D", "E" });
    defer apps.deinit();
    var t: TestPalette = undefined;
    try t.init(apps.items);
    defer t.deinit();
    const p = &t.palette;
    const view_h = 2 * theme.row_height;
    try testing.expectEqual(@as(?f32, 0), p.takeReveal(100, view_h));
    try testing.expectEqual(@as(?f32, null), p.takeReveal(100, view_h));
    _ = try p.handleKey(.down, .{});
    try testing.expectEqual(@as(?f32, null), p.takeReveal(0, view_h));
    _ = try p.handleKey(.down, .{});
    try testing.expectEqual(@as(?f32, theme.row_height), p.takeReveal(0, view_h));
    _ = try p.handleKey(.up, .{});
    try testing.expectEqual(@as(?f32, theme.row_height), p.takeReveal(2 * theme.row_height, view_h));
}

// nanoui: the view and the input until AppKit's views replace them. From
// here to the end, with `Palette.view` and the fields `nanoui_…`,
// everything goes with it.

const nanoui = @import("nanoui");
const ui = nanoui.ui;
const objc = nanoui.objc;
const S = ui.Shortcut;
const colors = theme.nanoui_colors;

const search_icon = @embedFile("assets/search.svg");

/// The picture atlas starts at 512² (1 MB) instead of nanoui's 2048²
/// (16 MB); nanoui doubles it when one frame needs more, as the emoji grid
/// does. Set before the window's first picture is packed, also in a window
/// made again after an unload. Decoded copies beyond 4 MB are dropped; they
/// come back on demand.
fn limitPictures(c: *ui.Context) void {
    const im = &c.text.images;
    if (im.generation != 0) return;
    im.side = 512;
    im.limits.decoded_bytes = 4 * 1024 * 1024;
}

/// The glyph atlas's side. nanoui starts it at 2048² (an R8 texture of
/// 4 MB) so that no app ever grows it at its start; the palette's text fills
/// a sixth of 1024² (the app list) or less (the emoji grid). nanoui doubles
/// it when a frame needs more.
const glyph_atlas_side: u32 = 1024;

/// Makes the glyph atlas `glyph_atlas_side` large while it holds no glyph:
/// at a window's first frame, also in a window made again after an unload.
/// The glyphs' coordinates are fractions of the side at the time they are
/// drawn into it, so the atlas must be empty.
fn limitGlyphAtlas(c: *ui.Context) void {
    const a = &c.text.atlas;
    if (a.size <= glyph_atlas_side or a.sprites.count() > 0 or a.symbols.count() > 0) return;
    const side: objc.NSUInteger = glyph_atlas_side;
    const desc = objc.msg(
        objc.Object,
        objc.class("MTLTextureDescriptor"),
        "texture2DDescriptorWithPixelFormat:width:height:mipmapped:",
        .{ @as(objc.NSUInteger, 10), side, side, objc.NO }, // R8Unorm, as nanoui's
    );
    const texture = objc.msg(?objc.Object, a.device, "newTextureWithDescriptor:", .{desc}) orelse return;
    objc.release(a.texture);
    a.texture = texture;
    a.size = glyph_atlas_side;
    a.reset();
}

fn nanouiView(p: *Palette, c: *ui.Context) void {
    build(p, c) catch |e| std.log.err("Palette: {t}", .{e});
}

fn build(p: *Palette, c: *ui.Context) !void {
    // Between frames: nanoui painted the last one, this one draws nothing yet.
    if (p.glyphs.count() > glyphs_max) p.glyphs.trim(glyphs_kept);
    if (p.icon_files.count() > icon_files_max) p.icon_files.trim(icon_files_kept);
    limitPictures(c);
    limitGlyphAtlas(c);
    try keys(p, c);
    const root = ui.div(c).column().sizeFull().bg(colors.background);
    defer root.end();
    try header(p, c);
    try body(p, c);
    footer(p, c);
}

/// Offered key combinations and plain keys, before the field sees them.
fn keys(p: *Palette, c: *ui.Context) !void {
    if (c.input.shortcut) |s| {
        if (try shortcut(p, c, s)) {
            _ = c.shortcut(s);
            return;
        }
    }
    // Keys as tests and other hosts without an input method send them.
    if (c.input.key) |plain| if (std.meta.stringToEnum(Key, @tagName(plain))) |k| {
        if (try p.handleKey(k, modsOf(c.input))) {
            c.input.key = null;
            c.changed = true;
        }
    };
    try ops(p, c);
    // Typing dissolves a pasted block instead of editing its preview.
    if (p.block != null and types(c)) _ = p.dissolveBlock();
}

/// The modifiers of nanoui's input or of one of its shortcuts.
fn modsOf(from: anytype) Mods {
    return .{ .cmd = from.cmd, .ctrl = from.ctrl, .alt = from.alt, .shift = from.shift };
}

fn shortcut(p: *Palette, c: *ui.Context, s: S) !bool {
    const m = modsOf(s);
    const k: Key = switch (s.key) {
        S.escape => .escape,
        S.enter => .enter,
        S.tab => .tab,
        S.up => .up,
        S.down => .down,
        S.left => .left,
        S.right => .right,
        else => {
            if (s.key != 'v' or !m.are(.{ .cmd = true })) return p.handleCharShortcut(s.key, m);
            try paste(p, c);
            return true;
        },
    };
    return p.handleKey(k, m);
}

/// The input method's commands that are the palette's keys.
fn ops(p: *Palette, c: *ui.Context) !void {
    if (c.input.ops.len == 0) return;
    var kept: std.ArrayList(ui.TextOp) = .empty;
    var changed = false;
    for (c.input.ops) |op| {
        const taken = switch (op) {
            .command => |cmd| switch (cmd) {
                .insert_newline, .insert_line_break => try p.handleKey(.enter, .{ .shift = c.input.shift }),
                .move_left => try p.handleKey(.left, .{}),
                .move_right => try p.handleKey(.right, .{}),
                .delete_backward => try p.handleKey(.backspace, .{}),
                .delete_forward,
                .delete_word_backward,
                .delete_word_forward,
                .delete_to_line_start,
                .delete_to_line_end,
                => try p.handleKey(.delete, .{}),
                else => false,
            },
            else => false,
        };
        if (taken) changed = true else try kept.append(c.alloc(), op);
    }
    if (changed) {
        c.input.ops = kept.items;
        c.changed = true;
    }
}

fn types(c: *ui.Context) bool {
    if (c.input.chars.len > 0) return true;
    for (c.input.ops) |op| if (op == .insert or op == .set_marked) return true;
    return false;
}

/// ⌘V: one line goes into the field at the caret, as if it was typed.
fn paste(p: *Palette, c: *ui.Context) !void {
    const raw = p.host.clipboard(p.host.ctx, p.gpa) orelse return;
    defer p.gpa.free(raw);
    switch (try p.preparePaste(raw)) {
        .none, .block_set => {},
        .insert_line => |line| {
            defer p.gpa.free(line);
            const op = try c.alloc().alloc(ui.TextOp, 1);
            op[0] = .{ .insert = try c.alloc().dupe(u8, line) };
            c.input.ops = op;
        },
    }
}

fn header(p: *Palette, c: *ui.Context) !void {
    const bar = ui.div(c).row().wFull().h(theme.header_height).px(16).gap(12).itemsCenter().bg(colors.surface);
    {
        defer bar.end();
        _ = ui.svg(c, .{ .key = "zugriff.search", .bytes = search_icon, .size = 18, .color = colors.muted });
        if (p.headerLabel(c.alloc())) |label| {
            const chip = ui.div(c).px(8).py(3).rounded(6).bg(colors.selection_overlay);
            defer chip.end();
            ui.text(c, label, .{ .size = 13, .color = colors.accent });
        }
        showQuery(p, c);
        ui.key(c, "zugriff.query");
        _ = ui.textField(c, &p.nanoui_query, .{
            .placeholder = p.placeholder,
            .placeholder_color = colors.placeholder,
            .color = colors.text,
            .caret_color = colors.accent,
            .size = 18,
            .width = .fill,
            .bare = true,
        });
        // The user's edit, or a query nobody searched yet (`typeAhead`).
        const shown = p.nanoui_query.text();
        if (!std.mem.eql(u8, shown, p.text()) or !std.mem.eql(u8, shown, p.seen.items)) {
            try p.setUserQuery(shown);
            c.changed = true;
        }
        if (help_view.showsHint(p)) help_view.hint(p, c);
    }
    ui.div(c).wFull().h(1).bg(colors.border).end();
}

/// Brings nanoui's field to the query after the palette changed it.
fn showQuery(p: *Palette, c: *ui.Context) void {
    const q = &p.query;
    if (q.generation == p.nanoui_generation) return;
    p.nanoui_generation = q.generation;
    const field = &p.nanoui_query;
    field.set(q.text());
    if (q.selection) |r| field.want_selection = .{ r.start, r.end };
    // Asking for the keyboard costs nanoui a second pass over the view.
    if (q.focused and (c.focus == 0 or c.focus != field.last_id)) field.focus();
}

fn body(p: *Palette, c: *ui.Context) !void {
    const box = ui.div(c).column().wFull().grow().clip();
    defer box.end();
    switch (p.screen()) {
        .emoji => emoji_view.body(p, c),
        .help => help_view.body(p, c),
        .calculator => try calc_view.body(p, c),
        .hits => hitList(p, c),
        .empty => emptyState(c, p.emptyStateModel(c.alloc())),
    }
}

/// The app hits, virtualized: only the rows in view are built.
pub fn hitList(p: *Palette, c: *ui.Context) void {
    const list_id = c.peekId(null);
    const offset = c.scroll.get(list_id) orelse 0;
    const view_h = if (c.rects.get(list_id)) |r| r.h else 4 * theme.row_height;
    var rows = ui.list(c, .{
        .count = p.results.len,
        .row_height = theme.row_height,
        .scroll_to = p.takeReveal(offset, view_h),
    });
    while (rows.next()) |i| hitRow(p, c, i);
    rows.end();
}

fn hitRow(p: *Palette, c: *ui.Context, index: usize) void {
    const at = p.results[index].index;
    const it = p.visibleCatalog().items[at];
    const selected = p.selected == index + p.hitOffset();
    const row = ui.div(c).row().wFull().h(theme.row_height).px(16).gap(12).itemsCenter().control();
    defer row.end();
    if (selected) _ = row.bg(colors.selection) else _ = row.hover(colors.surface);
    if (row.clicked()) p.activateHit(index);
    switch (it.action) {
        .open_help => help_view.symbolTile(c, help_view.query, true),
        .open_emoji_picker => commandTile(p, c, emoji_command_glyph),
        else => iconTile(p, c, at, it),
    }
    {
        const col = ui.div(c).column().grow().minW(0).gap(1);
        defer col.end();
        ui.text(c, it.title, .{ .size = 14.5, .line_height = 18, .color = colors.text, .truncate = .ellipsis });
        ui.text(c, it.subtitle, .{ .size = 11, .line_height = 14, .color = colors.muted, .truncate = .ellipsis });
    }
    if (selected) selectionBar(c, 16, 11);
}

/// The app's icon, or its monogram while it has none. `at` is the
/// item's place in the catalog on screen.
fn iconTile(p: *Palette, c: *ui.Context, at: usize, it: Item) void {
    const png = p.iconPng(at) orelse return monogram(c, it.title);
    const box = ui.div(c).size(theme.row_icon_size, theme.row_icon_size).center();
    defer box.end();
    // An unreadable PNG falls back to the monogram.
    if (ui.image(
        c,
        .{
            .key = it.icon.?.path,
            .bytes = png,
            .box = .{ .w = theme.row_icon_size, .h = theme.row_icon_size },
            .radius = 0,
        },
    )) return;
    monogramText(c, it.title);
}

pub fn emptyState(c: *ui.Context, m: EmptyStateModel) void {
    const box = ui.div(c).column().sizeFull().center().gap(4);
    defer box.end();
    ui.text(c, m.title, .{ .size = 14, .color = colors.text });
    ui.text(c, m.detail, .{ .size = 12, .color = colors.muted });
}

fn footer(p: *Palette, c: *ui.Context) void {
    ui.div(c).wFull().h(1).bg(colors.border).end();
    const bar = ui.div(c).row().wFull().h(theme.footer_height).px(16).gap(12)
        .itemsCenter().justifyBetween().bg(colors.surface);
    defer bar.end();
    const m = p.footerModel(c.alloc());
    switch (m.label) {
        .text => |l| ui.text(
            c,
            l.str,
            .{ .size = 11, .color = theme.nanouiColor(l.color), .truncate = .ellipsis },
        ),
        .emoji => |e| {
            const preview = ui.div(c).row().gap(6).itemsCenter().minW(0).grow().clip();
            defer preview.end();
            p.glyphs.draw(c, e.glyph, 16);
            ui.text(c, e.name, .{ .size = 11, .color = colors.text });
            ui.text(c, e.shortcodes, .{ .size = 11, .color = colors.placeholder, .truncate = .ellipsis });
        },
    }
    const row = ui.div(c).row().gap(14).itemsCenter();
    defer row.end();
    for (m.hints) |h| ui.text(c, h, .{ .size = 11, .color = colors.muted });
}

/// The 2-point accent bar at the left edge of a selected row; `pad_x` is
/// the row's own padding, which an absolute child starts after.
pub fn selectionBar(c: *ui.Context, pad_x: f32, inset: f32) void {
    ui.div(c).absolute().offset(-pad_x, inset).w(2).h(theme.row_height - 2 * inset).rounded(1).bg(colors.accent).end();
}

pub fn commandTile(p: *Palette, c: *ui.Context, glyph: []const u8) void {
    const tile = ui.div(c).size(theme.row_icon_size, theme.row_icon_size).rounded(7).bg(colors.surface).center();
    defer tile.end();
    p.glyphs.draw(c, glyph, 18);
}

fn monogram(c: *ui.Context, title: []const u8) void {
    const tile = ui.div(c).size(theme.row_icon_size, theme.row_icon_size).rounded(7)
        .bg(theme.nanouiColor(monogramTint(title))).center();
    defer tile.end();
    monogramText(c, title);
}

fn monogramText(c: *ui.Context, title: []const u8) void {
    ui.text(c, monogramLetter(title), .{ .size = 13, .weight = .semibold, .color = colors.text });
}

test "nanoui's field follows the query and the query its edits" {
    var h: tests_palette.Harness = undefined;
    try h.init(&.{});
    defer h.deinit();
    const blocks = "Hotel 3\nTaxi 4";
    h.paste(blocks);
    try testing.expectEqualStrings("Hotel 3 ⏎ Taxi 4", h.palette.nanoui_query.text());
    // One line replaces the block instead of joining its preview.
    h.paste("5 + 5");
    try testing.expectEqualStrings("5 + 5", h.query());
    try testing.expectEqualStrings("5 + 5", h.palette.nanoui_query.text());
    try testing.expect(h.t.hasText("10"));
    for ([_][]const ui.TextOp{
        &.{.{ .command = .delete_word_backward }},
        &.{ .{ .command = .select_all }, .{ .command = .cut } },
        &.{.{ .command = .delete_backward }},
    }) |edit| {
        h.paste(blocks);
        try testing.expect(h.palette.calc.sheet != null);
        h.t.textOps(edit);
        try testing.expectEqualStrings("", h.query());
        try testing.expectEqualStrings("", h.palette.nanoui_query.text());
        try testing.expect(h.palette.calc.sheet == null);
    }
    // Emptied in the frame that shows the text typed ahead.
    try h.palette.typeAhead("zed");
    h.t.textOps(&.{ .{ .command = .select_all }, .{ .command = .delete_backward } });
    try testing.expectEqualStrings(h.query(), h.palette.nanoui_query.text());
}
