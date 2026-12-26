//! The resident agent: the panel, the hot keys, the control socket, the
//! app scan, the icons and what the palette's events do.
//!
//! Opening contract (AGENTS.md): panel and hot keys first; content work
//! starts only after the palette can open. Do not move app discovery into
//! the start path. With `--unload-after` the panel is closed after that
//! long unused and made again by the next show; that is opt-in. With
//! `--unload-mode process` this agent is the UI process `daemon.zig`
//! starts: no hot keys, a private socket, and it ends instead.
const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const core = @import("core.zig");
const ui_palette = @import("ui/palette.zig");
const control = @import("control.zig");
const messages = @import("messages.zig");
const app_scan = @import("app_scan.zig");
const emoji_prefs = @import("emoji_prefs.zig");
const help_seen = @import("help_seen.zig");
const sync = @import("sync.zig");
const App = @import("mac/app.zig").App;
const ahead = @import("mac/ahead.zig");
const apps = @import("mac/apps.zig");
const clipboard = @import("mac/clipboard.zig");
const icons = @import("mac/icons.zig");
const locale = @import("mac/locale.zig");
const hotkey = @import("mac/hotkey.zig");
const insert = @import("mac/insert.zig");
const launch = @import("mac/launch.zig");
const Panel = @import("mac/panel.zig").Panel;
const catcher = @import("mac/catcher.zig");
const intelligence = @import("mac/intelligence.zig");
const priority = @import("mac/priority.zig");
const Palette = ui_palette.Palette;
const InsertSupport = ui_palette.InsertSupport;

const log = std.log.scoped(.zugriff);

pub const Settings = struct {
    /// The palette's texts and emoji names, and the calculator's notation,
    /// from `--language`; null: as macOS has them.
    locale: ?core.Locale = null,
    /// `--language`, which the daemon hands on to the UI process.
    chosen_language: ?core.Language = null,
    palette: []const u8 = "cmd+space",
    /// The macOS character viewer's shortcut; null: no emoji hot key.
    emoji: ?[]const u8 = "ctrl+cmd+space",
    /// Seconds the hidden panel stays before it is closed to free its
    /// memory; null: it stays (the next show is then a single frame).
    unload_after_s: ?u32 = null,
    /// What goes after `unload_after_s`: the window, or the whole UI
    /// process (a small daemon keeps the hot keys, `daemon.zig`).
    unload_mode: UnloadMode = .window,
    /// The UI process's own: its private socket instead of the public one,
    /// no hot keys (the daemon has them) and the command it was started for.
    socket: ?[]const u8 = null,
    hotkeys: bool = true,
    then: ?control.Command = null,
};

pub const UnloadMode = enum { window, process };

/// After the panel is ordered out, the app in front needs a moment to get
/// the keyboard back before `⌘V` arrives.
const paste_delay_ms = 50;
/// How long the inserted text stays on the pasteboard before the previous
/// content returns; slow apps read the pasteboard after the key event.
const restore_delay_ms = 600;
/// Icons rendered per main-thread turn: at about 2 ms per icon, six keep
/// the blocking work below one frame, so the palette keeps reacting.
const icons_per_batch = 6;
const icon_batch_pause_ms = 2;
/// Between two pieces of the warm-up, for keys and hot keys that came.
const warm_up_pause_ms = 2;
/// Icon cache files older than this that no installed app shows are removed
/// after the first scan.
const icon_max_age_s = 30 * 24 * 60 * 60;
/// A show within this long of the last scan request does not ask again.
const rescan_gap_ms = 2000;

const View = enum { apps, emoji };

/// Events the palette emitted during a key or a click, done after it.
const Deferred = union(enum) {
    dismiss,
    activate: core.Action,
    copy: []u8,
    insert: []u8,
    request_insert_permission,
    icons_lost,
    quit,
};

pub const Agent = struct {
    gpa: Allocator,
    io: std.Io,
    home: ?[]const u8,
    app: *App,
    settings: Settings = .{},
    /// The panel; null while unloaded (`--unload-after`).
    panel: ?*Panel = null,
    /// When the hidden panel may be closed (`nowMs`).
    unload_due_ms: i64 = 0,
    /// When the last show began (`nowUs`), until the panel has the keys.
    show_started_us: ?i64 = null,
    /// When the last app scan was asked for (`nowMs`).
    scan_asked_ms: ?i64 = null,
    /// A UI process the daemon started (`--unload-mode process`): the
    /// daemon's socket, where the keys typed during the start wait until
    /// the panel has the keyboard.
    daemon_socket: ?[]const u8 = null,
    /// Typed-ahead keys from the first ↵, ⎋, ⇥, ↑ or ↓ on, held until the
    /// first app list is in: ↵ before it would find no app.
    ahead: [catcher.max_bytes]u8 = undefined,
    ahead_len: usize = 0,
    palette: Palette = undefined,
    visible: bool = false,
    /// The first show wants the icons that are not cached yet.
    icons_wanted: bool = false,
    /// Apps whose icons are still to be rendered, owned.
    icon_queue: std.ArrayList([]u8) = .empty,
    icon_pass_running: bool = false,
    /// Icon cache files AppKit could not render, owned. The name holds the
    /// bundle and when it was modified, so an updated app is tried again.
    icon_failures: std.StringHashMapUnmanaged(void) = .empty,
    /// The next piece of `Panel.warmUp`; null when all are done, or when
    /// nothing is to be warmed up.
    warm_up_step: ?usize = null,
    /// Whether that piece is on its way.
    warming_up: bool = false,
    scanner: app_scan.Scanner(apps.List) = undefined,
    scanning: bool = false,
    /// The scan thread's: what the last scan read, to skip the next one
    /// while nothing changed, and whether the icon cache was tidied.
    watcher: apps.Watcher = undefined,
    icons_pruned: bool = false,
    /// The newest app list from the scan thread, for the main thread.
    inbox_mutex: sync.Mutex = .{},
    inbox: ?apps.List = null,
    first_list: bool = true,
    commands_mutex: sync.Mutex = .{},
    commands: std.ArrayList(control.Command) = .empty,
    deferred: std.ArrayList(Deferred) = .empty,
    deferred_scheduled: bool = false,
    prefs_writer: ?emoji_prefs.Writer = null,
    prefs_loaded: ?core.emoji.Prefs = null,
    /// The marker that the help was opened once, and what reading it found.
    help_seen_file: ?[]const u8 = null,
    help_seen_loaded: ?bool = null,
    server: ?control.Server = null,
    staged: ?insert.Staged = null,

    pub fn run(gpa: Allocator, io: std.Io, home: ?[]const u8, init: std.process.Init, settings: Settings) !void {
        const socket = settings.socket orelse try control.socketPath(init.arena.allocator(), home);
        if (control.isRunning(io, socket)) {
            _ = control.request(init.arena.allocator(), io, socket, "show") catch |e| log.warn("show: {t}", .{e});
            const lang = (settings.locale orelse locale.current()).language;
            std.debug.print("{s}", .{messages.of(lang).already_running});
            return;
        }

        // Both are done before the app is made.
        var reading: locale.Reading = .{};
        defer reading.finish();
        if (settings.locale == null) reading.start();
        ahead.load();
        // The other threads keep the default class.
        priority.interactive("Main Thread");
        intelligence.optOut();
        const app: *App = try .create(gpa, .accessory);
        defer app.destroy();
        log.info("App angelegt", .{});
        // The first show asks for the Accessibility permission; ask now, aside.
        insert.prefetchTrust();
        const agent = try gpa.create(Agent);
        defer gpa.destroy(agent);
        agent.* = .{ .gpa = gpa, .io = io, .home = home, .app = app, .settings = settings };
        agent.palette = .init(
            gpa,
            io,
            home,
            settings.locale orelse reading.wait(),
            .{ .ctx = agent, .emit = emitted, .clipboard = readClipboard, .now_ms = nowMs, .beep = beep },
        );
        defer agent.palette.deinit();
        defer agent.shutdown();

        // Panel and hot keys first.
        const made = try agent.openPanel();
        log.info("Fenster angelegt", .{});
        if (settings.hotkeys) registerHotkeys(settings, agent, togglePressed, emojiPressed);
        agent.server = try control.Server.bind(
            io,
            socket,
            .{ .ctx = agent, .command = commandFromSocket, .status = status },
        );
        try agent.server.?.spawn();
        // Reachable now: AppKit loads its text input here, so the first show
        // need not. A UI process shows at once, which does the same.
        if (settings.then == null) {
            made.prepare();
            // Begins once the first app list is in.
            agent.warm_up_step = 0;
        }
        // Content next, off the main thread.
        agent.watcher = .init(gpa);
        agent.scanner = .{ .ctx = agent, .scan = scan, .deliver = delivered };
        try agent.scanner.start();
        agent.scanning = true;
        agent.requestScan();
        // The command the daemon started this UI process for, at once: the
        // panel shows while the scan runs and the run loop starts.
        if (settings.then) |c| {
            if (settings.socket != null) agent.daemon_socket = try control.socketPath(init.arena.allocator(), home);
            agent.handle(c);
        } else agent.scheduleUnload();
        const prefs_file = try emoji_prefs.path(init.arena.allocator(), home);
        agent.help_seen_file = try help_seen.path(init.arena.allocator(), home);
        if (prefs_file) |file| {
            agent.prefs_writer = .{ .io = io, .file = file };
            try agent.prefs_writer.?.start();
        }
        if (prefs_file != null or agent.help_seen_file != null) {
            const t = try std.Thread.spawn(.{}, loadPrefs, .{ agent, prefs_file });
            t.detach();
        }
        app.run();
        log.info("Zugriff beendet", .{});
    }

    /// After the run loop: background work ends, the last preferences are
    /// written, the clipboard gets its old items back and the socket goes.
    fn shutdown(a: *Agent) void {
        // Before the palette it shows.
        if (a.panel) |p| p.close();
        a.panel = null;
        if (a.scanning) {
            a.scanner.stop();
            a.watcher.deinit();
        }
        if (a.prefs_writer) |*w| w.stop();
        if (a.server) |*s| s.unlink();
        if (a.staged) |s| _ = s.restore();
        if (a.inbox) |*list| list.deinit();
        for (a.icon_queue.items) |path| a.gpa.free(path);
        a.icon_queue.deinit(a.gpa);
        var failures = a.icon_failures.keyIterator();
        while (failures.next()) |file| a.gpa.free(file.*);
        a.icon_failures.deinit(a.gpa);
        a.commands.deinit(a.gpa);
        for (a.deferred.items) |d| switch (d) {
            .activate => |action| freeAction(a.gpa, action),
            .copy, .insert => |t| a.gpa.free(t),
            else => {},
        };
        a.deferred.deinit(a.gpa);
    }

    /// The panel, made if it was unloaded.
    fn openPanel(a: *Agent) !*Panel {
        if (a.panel) |p| return p;
        const p: *Panel = try .create(a.gpa, &a.palette, .{ .ctx = a, .on_key = keyChanged, .on_close = windowClosed });
        a.panel = p;
        return p;
    }

    /// Something other than `Panel.close` closed the window, which nothing
    /// here does. The next show makes a new panel; this one is freed once
    /// AppKit is done with it.
    fn windowClosed(ctx: *anyopaque) void {
        const a: *Agent = @ptrCast(@alignCast(ctx));
        const p = a.panel orelse return;
        a.panel = null;
        if (a.visible) a.wentAway("Fenster geschlossen");
        App.soon(p, freePanel);
    }

    fn freePanel(ctx: ?*anyopaque) callconv(.c) void {
        const p: *Panel = @ptrCast(@alignCast(ctx.?));
        p.close();
    }

    fn redraw(a: *Agent) void {
        if (a.panel) |p| p.redraw();
    }

    fn focused(a: *Agent) bool {
        const p = a.panel orelse return false;
        return a.visible and p.isFocused();
    }

    /// With `--unload-after`: closes the panel once it has stayed hidden
    /// that long. A show in between moves the moment on.
    fn scheduleUnload(a: *Agent) void {
        const s = a.settings.unload_after_s orelse return;
        const ms = @as(u64, s) * std.time.ms_per_s;
        a.unload_due_ms = nowMs(a) + @as(i64, @intCast(ms));
        switch (a.settings.unload_mode) {
            .window => log.info("Ruhezeit beginnt: Fenster wird in {d} s entladen", .{s}),
            .process => log.info("Ruhezeit beginnt: UI-Prozess endet in {d} s", .{s}),
        }
        App.after(ms, a, unloadIfIdle);
    }

    fn unloadIfIdle(ctx: ?*anyopaque) callconv(.c) void {
        const a: *Agent = @ptrCast(@alignCast(ctx.?));
        if (a.visible or nowMs(a) < a.unload_due_ms) return;
        if (a.settings.unload_mode == .process) {
            log.info("UI-Prozess beendet sich; der nächste Aufruf startet ihn neu", .{});
            return a.app.quit();
        }
        const p = a.panel orelse return;
        a.palette.unloaded();
        a.panel = null;
        p.close();
        log.info("Palette entladen; der nächste Aufruf legt sie neu an", .{});
    }

    /// Goes on with what the first show and the first emoji picker would
    /// wait for, a piece at a time and only while the palette is hidden.
    /// Once per process: a panel made after an unload finds it done.
    fn warmUpSoon(a: *Agent) void {
        if (a.warm_up_step == null or a.warming_up) return;
        a.warming_up = true;
        App.after(warm_up_pause_ms, a, warmUp);
    }

    fn warmUp(ctx: ?*anyopaque) callconv(.c) void {
        const a: *Agent = @ptrCast(@alignCast(ctx.?));
        a.warming_up = false;
        const step = a.warm_up_step orelse return;
        // The close goes on with it.
        if (a.visible) return;
        const p = a.panel orelse return;
        a.warm_up_step = if (p.warmUp(step)) step + 1 else null;
        if (a.warm_up_step == null) log.info("Zeichnen vorgewärmt", .{});
        a.warmUpSoon();
    }

    fn takeTypedAhead(a: *Agent, socket: []const u8) void {
        a.daemon_socket = null;
        var buf: [512]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const answer = control.request(fba.allocator(), a.io, socket, control.typed_request) catch |e|
            return log.warn("getippte Tasten nicht abgeholt: {t}", .{e});
        if (answer.len < 2 or answer[0] != '[' or answer[answer.len - 1] != ']')
            return log.warn("getippte Tasten unlesbar", .{});
        const typed = answer[1 .. answer.len - 1];
        if (typed.len == 0) return;
        log.info("vor dem Start getippt: {d} Bytes", .{typed.len});
        a.playTyped(typed);
        a.redraw();
    }

    /// Types the text into the query and presses the keys, in order; from
    /// the first key on it waits for the first app list (`ahead`).
    fn playTyped(a: *Agent, typed: []const u8) void {
        var it = catcher.tokens(typed);
        while (true) {
            const rest = it.rest;
            const token = it.next() orelse break;
            switch (token) {
                .text => |t| a.palette.typeAhead(t) catch |e|
                    return log.warn("getippte Tasten nicht übernommen: {t}", .{e}),
                .key => |k| {
                    if (a.first_list) {
                        @memcpy(a.ahead[0..rest.len], rest);
                        a.ahead_len = rest.len;
                        return log.info("getippte Tasten warten auf die App-Liste", .{});
                    }
                    const key: ui_palette.Pressed = switch (k.special) {
                        .enter => .enter,
                        .escape => .escape,
                        .tab => .tab,
                        .up => .up,
                        .down => .down,
                    };
                    const mods: ui_palette.Mods = .{
                        .shift = k.mods.shift,
                        .alt = k.mods.option,
                        .cmd = k.mods.command,
                    };
                    a.palette.pressAhead(key, mods) catch |e| return log.warn("getippte Taste {t}: {t}", .{ key, e });
                    log.info("getippte Taste abgespielt: {t}", .{key});
                },
            }
        }
    }

    /// Asks the scan thread for a fresh app list, unless one was asked for
    /// a moment ago (a UI process that starts and shows at once).
    fn requestScan(a: *Agent) void {
        const now = nowMs(a);
        if (a.scan_asked_ms) |t| if (now - t < rescan_gap_ms) return;
        a.scan_asked_ms = now;
        a.scanner.rescan();
    }

    fn togglePressed(ctx: *anyopaque) void {
        const a: *Agent = @ptrCast(@alignCast(ctx));
        log.info("Hotkey: Palette", .{});
        a.handle(.toggle);
    }

    fn emojiPressed(ctx: *anyopaque) void {
        const a: *Agent = @ptrCast(@alignCast(ctx));
        log.info("Hotkey: Emoji", .{});
        a.handle(.emoji);
    }

    /// From the socket's thread: queued for the main thread.
    fn commandFromSocket(ctx: *anyopaque, c: control.Command) void {
        const a: *Agent = @ptrCast(@alignCast(ctx));
        a.commands_mutex.lock();
        a.commands.append(a.gpa, c) catch |e| log.warn("Befehl {t} verworfen: {t}", .{ c, e });
        a.commands_mutex.unlock();
        App.onMain(a, drainCommands);
    }

    fn drainCommands(ctx: ?*anyopaque) callconv(.c) void {
        const a: *Agent = @ptrCast(@alignCast(ctx.?));
        while (true) {
            a.commands_mutex.lock();
            const next = if (a.commands.items.len > 0) a.commands.orderedRemove(0) else null;
            a.commands_mutex.unlock();
            const c = next orelse return;
            log.info("Befehl über Socket: {t}", .{c});
            a.handle(c);
        }
    }

    fn status(ctx: *anyopaque, buf: []u8) []const u8 {
        const a: *Agent = @ptrCast(@alignCast(ctx));
        const lang = a.palette.lang;
        const m = messages.of(lang);
        return messages.bufPrint(buf, lang, "status", .{
            build_options.version,
            std.c.getpid(),
            if (insert.isTrusted()) m.permission_granted else m.permission_missing,
            if (insert.secureInputActive()) m.on else m.off,
        }) catch "Zugriff";
    }

    fn handle(a: *Agent, c: control.Command) void {
        switch (c) {
            .show => a.show(.apps),
            .hide => a.hide("Befehl"),
            .toggle => if (a.focused()) a.hide("Umschalten") else a.show(.apps),
            .emoji => if (a.focused() and a.palette.showingEmoji()) a.hide("Umschalten") else a.show(.emoji),
            .quit => {
                log.info("beendet sich auf Befehl", .{});
                a.app.quit();
            },
        }
    }

    // Never activate the app here: the panel is non-activating, so it becomes
    // the key window while the app in front stays active.
    fn show(a: *Agent, view: View) void {
        // A fresh search, the calculation closed a moment ago, or the emoji
        // grid from static data; none waits for anything.
        const ready = switch (view) {
            .apps => a.palette.prepareShow(nowMs(a)),
            .emoji => a.palette.showEmoji(),
        };
        ready catch |e| log.err("Palette nicht bereit: {t}", .{e});
        // `:` opens the emoji picker from the app search too, so every show asks.
        // Before the panel draws: it comes up with the right note.
        const support: InsertSupport = if (!insert.isTrusted())
            .needs_permission
        else if (insert.secureInputActive())
            .secure_input
        else
            .ready;
        a.palette.setInsertSupport(support);
        const made = a.panel == null;
        const start_us = nowUs();
        const p = a.openPanel() catch |e| return log.err("Palette lässt sich nicht anlegen: {t}", .{e});
        if (made) {
            log.info("zeigt {t}: Fenster neu angelegt in {d} µs", .{ view, nowUs() - start_us });
        } else log.info("zeigt {t}", .{view});
        a.show_started_us = start_us;
        // Load text input while the daemon's key catcher still holds the
        // keyboard, then take the typed keys and end the catcher right before
        // this panel takes the keyboard.
        if (a.daemon_socket) |socket| {
            p.prepareInput();
            a.takeTypedAhead(socket);
        }
        // Before the show, which may lose the keyboard again (`keyChanged`).
        a.visible = true;
        p.show();
        // The icons the palette shows are wanted now; later shows have them.
        if (!a.icons_wanted) {
            a.icons_wanted = true;
            a.queuePendingIcons();
        }
        // The list on screen stays until the scan answers; typing never waits.
        a.requestScan();
    }

    fn hide(a: *Agent, why: []const u8) void {
        // Only a real close counts; `zugriff hide` on a hidden palette must
        // not keep the last calculation alive.
        if (!a.visible) return a.scheduleUnload();
        if (a.panel) |p| p.hide();
        a.wentAway(why);
    }

    /// The panel is off the screen: a result goes into the history, and the
    /// idle time begins.
    fn wentAway(a: *Agent, why: []const u8) void {
        log.info("versteckt ({s})", .{why});
        a.visible = false;
        a.palette.closed(nowMs(a)) catch |e| log.warn("Schließen: {t}", .{e});
        a.scheduleUnload();
        a.warmUpSoon();
    }

    /// The panel has the keyboard, or lost it (a click elsewhere) and has
    /// hidden itself: that is a close.
    fn keyChanged(ctx: *anyopaque, has_keyboard: bool) void {
        const a: *Agent = @ptrCast(@alignCast(ctx));
        if (has_keyboard) {
            // The first time after a show: the panel is on screen and typing goes to it.
            if (a.show_started_us) |t|
                log.info("Palette vorne mit Tastatur nach {d} ms", .{@divTrunc(nowUs() - t, 1000)});
            a.show_started_us = null;
            return;
        }
        if (a.visible) a.wentAway("Fokus verloren");
    }

    // The palette's events, done after the key or click that emitted them.

    fn emitted(ctx: *anyopaque, e: ui_palette.Event) void {
        const a: *Agent = @ptrCast(@alignCast(ctx));
        const d: Deferred = switch (e) {
            .emoji_prefs => |p| {
                if (a.prefs_writer) |*w| w.put(p);
                return;
            },
            .help_seen => {
                if (a.help_seen_file) |file| help_seen.markInBackground(a.io, file);
                return;
            },
            .icons_lost => .icons_lost,
            .dismiss => .dismiss,
            .activate => |action| .{ .activate = dupeAction(a.gpa, action) catch return },
            .copy => |t| .{ .copy = a.gpa.dupe(u8, t) catch return },
            .insert => |t| .{ .insert = a.gpa.dupe(u8, t) catch return },
            .request_insert_permission => .request_insert_permission,
            .quit => .quit,
        };
        a.deferred.append(a.gpa, d) catch return;
        if (!a.deferred_scheduled) {
            a.deferred_scheduled = true;
            App.soon(a, runDeferred);
        }
    }

    fn runDeferred(ctx: ?*anyopaque) callconv(.c) void {
        const a: *Agent = @ptrCast(@alignCast(ctx.?));
        a.deferred_scheduled = false;
        const items = a.deferred.toOwnedSlice(a.gpa) catch return;
        defer a.gpa.free(items);
        for (items) |d| switch (d) {
            .dismiss => a.hide("Escape"),
            .activate => |action| {
                a.hide("Aktion");
                logAction(action);
                launch.perform(action);
                freeAction(a.gpa, action);
            },
            .copy => |t| {
                defer a.gpa.free(t);
                clipboard.writeText(t);
                log.info("kopiert: {d} Bytes", .{t.len});
                a.hide("kopiert");
            },
            .insert => |t| {
                defer a.gpa.free(t);
                a.hide("Einfügen");
                a.insertText(t);
            },
            .request_insert_permission => {
                a.hide("Erlaubnis");
                log.info("Bedienungshilfen-Erlaubnis angefragt", .{});
                insert.requestTrust();
            },
            .icons_lost => {
                log.info("App-Icons fehlen im Cache und werden neu gezeichnet", .{});
                a.queuePendingIcons();
            },
            .quit => a.app.quit(),
        };
    }

    /// Inserts `text` into the app in front, or copies it when macOS would
    /// drop the synthetic `⌘V`.
    fn insertText(a: *Agent, text: []const u8) void {
        if (!insert.isTrusted()) {
            log.info("Einfügen ohne Bedienungshilfen-Erlaubnis: Emoji nur kopiert", .{});
            return clipboard.writeText(text);
        }
        if (insert.secureInputActive()) {
            log.info("Eingabeschutz aktiv: Emoji nur kopiert", .{});
            return clipboard.writeText(text);
        }
        if (a.staged) |old| {
            _ = old.restore();
            a.staged = null;
        }
        a.staged = insert.stage(text);
        App.after(paste_delay_ms, a, paste);
    }

    fn paste(ctx: ?*anyopaque) callconv(.c) void {
        const a: *Agent = @ptrCast(@alignCast(ctx.?));
        insert.postPaste() catch |e| {
            // The text stays on the pasteboard: copied instead of inserted.
            log.err("Emoji nicht eingefügt, es liegt in der Zwischenablage: {t}", .{e});
            if (a.staged) |s| s.discard();
            a.staged = null;
            return;
        };
        log.info("Emoji eingefügt: ⌘V gesendet", .{});
        App.after(restore_delay_ms, a, restorePasteboard);
    }

    fn restorePasteboard(ctx: ?*anyopaque) callconv(.c) void {
        const a: *Agent = @ptrCast(@alignCast(ctx.?));
        const s = a.staged orelse return;
        a.staged = null;
        log.info("Zwischenablage nach dem Einfügen wiederhergestellt: {}", .{s.restore()});
    }

    // The app list.

    /// On the scan thread. Null, and nothing for the main thread to do,
    /// while the installed apps are the ones of the last list.
    fn scan(ctx: *anyopaque) ?apps.List {
        const a: *Agent = @ptrCast(@alignCast(ctx));
        const started = nowUs();
        var list = (a.watcher.poll(a.io, a.home) catch |e| {
            log.err("App-Suche fehlgeschlagen: {t}", .{e});
            return null;
        }) orelse {
            log.debug("App-Suche: nichts geändert ({d} µs)", .{nowUs() - started});
            return null;
        };
        // The rows a show lists first bring their icons' bytes along.
        const first = list.items[0..@min(list.items.len, ui_palette.icons_in_memory)];
        icons.preload(list.arena.allocator(), a.io, first);
        log.info("App-Suche: {d} Apps in {d} µs", .{ list.items.len, nowUs() - started });
        // Once, with the first list: it says which icon files are in use.
        if (!a.icons_pruned) {
            a.icons_pruned = true;
            a.pruneIcons(list.items);
        }
        return list;
    }

    /// On the scan thread: the newest list waits for the main thread.
    fn delivered(ctx: *anyopaque, list: apps.List) void {
        const a: *Agent = @ptrCast(@alignCast(ctx));
        a.inbox_mutex.lock();
        if (a.inbox) |*old| old.deinit();
        a.inbox = list;
        a.inbox_mutex.unlock();
        App.onMain(a, takeList);
    }

    fn takeList(ctx: ?*anyopaque) callconv(.c) void {
        const a: *Agent = @ptrCast(@alignCast(ctx.?));
        a.inbox_mutex.lock();
        var list = a.inbox orelse {
            a.inbox_mutex.unlock();
            return;
        };
        a.inbox = null;
        a.inbox_mutex.unlock();
        defer list.deinit();
        a.withCachedIcons(&list);
        const changed = a.palette.setCatalog(list.items) catch |e| {
            log.err("App-Liste nicht übernommen: {t}", .{e});
            return;
        };
        const missing = a.palette.pendingIcons(a.gpa) catch &.{};
        defer a.gpa.free(missing);
        if (a.first_list) {
            a.first_list = false;
            if (a.ahead_len > 0) {
                var held: [catcher.max_bytes]u8 = undefined;
                const n = a.ahead_len;
                @memcpy(held[0..n], a.ahead[0..n]);
                a.ahead_len = 0;
                a.playTyped(held[0..n]);
            }
            log.info("installierte Apps geladen: {d}, ohne Icon {d}", .{ list.items.len, missing.len });
            a.warmUpSoon();
        } else if (changed) {
            log.info("App-Liste aktualisiert: {d}, ohne Icon {d}", .{ list.items.len, missing.len });
        } else return;
        // A resident agent that never opens the palette does not pay for the
        // icons; once it opened, new apps get theirs at once.
        if (a.icons_wanted) a.queuePendingIcons();
        a.redraw();
    }

    /// Looks again for icons the scan reported missing: they may have been
    /// rendered while it ran. File system only.
    fn withCachedIcons(a: *Agent, list: *apps.List) void {
        const al = list.arena.allocator();
        for (list.items) |*it| if (it.icon == null) switch (it.action) {
            .launch_application => |path| it.icon = icons.cached(al, a.io, a.home, path) catch null,
            else => {},
        };
    }

    /// On the scan thread: removes the icon files of app versions that are
    /// gone. The icons `items` show stay.
    fn pruneIcons(a: *Agent, items: []const core.Item) void {
        var arena: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena.deinit();
        var in_use: icons.InUse = .empty;
        for (items) |it| if (it.icon) |icon| {
            in_use.put(arena.allocator(), std.Io.Dir.path.basename(icon.path), {}) catch return;
        };
        const removed = icons.pruneCache(arena.allocator(), a.io, a.home, icon_max_age_s, &in_use) catch 0;
        if (removed > 0) log.info("Icon-Cache aufgeräumt: {d} alte Dateien", .{removed});
    }

    fn queuePendingIcons(a: *Agent) void {
        const pending = a.palette.pendingIcons(a.gpa) catch return;
        defer a.gpa.free(pending);
        for (pending) |path| {
            const known = for (a.icon_queue.items) |q| {
                if (std.mem.eql(u8, q, path)) break true;
            } else false;
            if (known) continue;
            const owned = a.gpa.dupe(u8, path) catch continue;
            a.icon_queue.append(a.gpa, owned) catch a.gpa.free(owned);
        }
        if (a.icon_queue.items.len > 0 and !a.icon_pass_running) {
            a.icon_pass_running = true;
            App.after(0, a, iconBatch);
        }
    }

    /// Renders a few icons on the main thread (AppKit), then yields so the
    /// palette keeps drawing and reacting while the rest follow.
    fn iconBatch(ctx: ?*anyopaque) callconv(.c) void {
        const a: *Agent = @ptrCast(@alignCast(ctx.?));
        var arena: std.heap.ArenaAllocator = .init(a.gpa);
        defer arena.deinit();
        var n: usize = 0;
        var any = false;
        while (n < icons_per_batch and a.icon_queue.items.len > 0) : (n += 1) {
            const path = a.icon_queue.orderedRemove(0);
            defer a.gpa.free(path);
            // A bundle AppKit could not draw is not drawn again as it is.
            const file = icons.cachePath(arena.allocator(), a.io, a.home, path) catch null;
            if (file) |f| if (a.icon_failures.contains(f)) continue;
            const icon = icons.render(arena.allocator(), a.io, a.home, path) catch |e| {
                log.info("kein App-Icon für {s}: {t}", .{ path, e });
                if (file) |f| a.rememberIconFailure(f);
                continue;
            };
            any = (a.palette.setIcon(path, icon) catch false) or any;
        }
        if (any) a.redraw();
        if (a.icon_queue.items.len > 0) {
            App.after(icon_batch_pause_ms, a, iconBatch);
        } else {
            a.icon_pass_running = false;
            log.info("App-Icons geladen", .{});
        }
    }

    fn rememberIconFailure(a: *Agent, file: []const u8) void {
        const owned = a.gpa.dupe(u8, file) catch return;
        a.icon_failures.put(a.gpa, owned, {}) catch a.gpa.free(owned);
    }

    // The emoji preferences and the help marker.

    fn loadPrefs(a: *Agent, file: ?[]const u8) void {
        if (file) |f| a.prefs_loaded = emoji_prefs.load(a.io, f);
        if (a.help_seen_file) |f| a.help_seen_loaded = help_seen.load(a.io, f);
        App.onMain(a, takePrefs);
    }

    fn takePrefs(ctx: ?*anyopaque) callconv(.c) void {
        const a: *Agent = @ptrCast(@alignCast(ctx.?));
        if (a.prefs_loaded) |prefs| a.palette.setEmojiPrefs(prefs) catch |e| log.warn("Emoji-Einstellungen: {t}", .{e});
        if (a.help_seen_loaded) |seen| a.palette.setHelpSeen(seen);
        a.redraw();
    }

    // The palette's host.

    fn readClipboard(_: *anyopaque, gpa: Allocator) ?[]u8 {
        return clipboard.readText(gpa) catch null;
    }

    fn beep(_: *anyopaque) void {
        App.beep();
    }
};

/// What an activated row does, for the log.
fn logAction(action: core.Action) void {
    switch (action) {
        .open_url => |u| log.info("öffnet Adresse {s}", .{u}),
        else => if (action.path()) |p| log.info("{t}: {s}", .{ action, p }) else log.info("{t}", .{action}),
    }
}

/// The palette and emoji hot keys of `keys`, calling `on_palette` and
/// `on_emoji` with `ctx`; the agent's and the daemon's.
pub fn registerHotkeys(
    keys: Settings,
    ctx: *anyopaque,
    on_palette: *const fn (*anyopaque) void,
    on_emoji: *const fn (*anyopaque) void,
) void {
    const bindings = [_]struct { ?[]const u8, *const fn (*anyopaque) void }{
        .{ keys.palette, on_palette },
        .{ keys.emoji, on_emoji },
    };
    for (bindings) |b| {
        const spec_text = b[0] orelse continue;
        const spec = hotkey.parse(spec_text) catch {
            log.err("ungültiger Hotkey {s}", .{spec_text});
            continue;
        };
        hotkey.register(spec, .{ .ctx = ctx, .func = b[1] }) catch |e| {
            log.err("globaler Hotkey {s} konnte nicht registriert werden: {t}", .{ spec_text, e });
            continue;
        };
        log.info("global hotkey registered: {s}", .{spec_text});
    }
}

pub fn nowMs(_: *anyopaque) i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

fn dupeAction(gpa: Allocator, action: core.Action) !core.Action {
    return switch (action) {
        .launch_application => |p| .{ .launch_application = try gpa.dupe(u8, p) },
        .open_path => |p| .{ .open_path = try gpa.dupe(u8, p) },
        .open_url => |u| .{ .open_url = try gpa.dupe(u8, u) },
        .reveal_path => |p| .{ .reveal_path = try gpa.dupe(u8, p) },
        .open_emoji_picker => .open_emoji_picker,
        .open_help => .open_help,
    };
}

fn freeAction(gpa: Allocator, action: core.Action) void {
    switch (action) {
        .launch_application, .open_path, .open_url, .reveal_path => |s| gpa.free(s),
        .open_emoji_picker, .open_help => {},
    }
}

/// Microseconds of the monotonic clock, for timing.
pub fn nowUs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * std.time.us_per_s + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_us);
}

const testing = std.testing;
const objc = @import("mac/objc.zig");

/// An agent whose panel never comes on screen: no hot key, no socket, no
/// scan and no file.
const Fixture = struct {
    app: *App,
    agent: Agent,

    fn init(f: *Fixture) !void {
        if (!objc.isMainThread()) return error.SkipZigTest;
        f.app = try .create(testing.allocator, .prohibited);
        const a = &f.agent;
        a.* = .{ .gpa = testing.allocator, .io = testing.io, .home = null, .app = f.app };
        a.palette = .init(testing.allocator, testing.io, null, .both(.de), .{
            .ctx = a,
            .emit = Agent.emitted,
            .clipboard = noClipboard,
            .now_ms = nowMs,
            .beep = noBeep,
        });
        // As in the palette's tests: a loaded machine drops no result.
        a.palette.calc.budget_ns = 5 * std.time.ns_per_s;
    }

    fn deinit(f: *Fixture) void {
        f.agent.shutdown();
        f.agent.palette.deinit();
        f.app.destroy();
        f.* = undefined;
    }

    fn noClipboard(_: *anyopaque, _: Allocator) ?[]u8 {
        return null;
    }

    fn noBeep(_: *anyopaque) void {}

    /// Runs what waits for the current event to be done.
    fn turn(f: *Fixture) void {
        App.soon(f.app, quit);
        f.app.run();
        f.app.stopping = false;
    }

    /// Runs the loop for `ms`.
    fn wait(f: *Fixture, ms: u64) void {
        App.after(ms, f.app, quit);
        f.app.run();
        f.app.stopping = false;
    }

    fn quit(ctx: ?*anyopaque) callconv(.c) void {
        const app: *App = @ptrCast(@alignCast(ctx.?));
        app.quit();
    }
};

test "the warm-up waits for a hidden palette and is done once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.agent;
    _ = try a.openPanel();
    // Not wanted, as in a UI process.
    a.warmUpSoon();
    try testing.expect(!a.warming_up);
    // Shown before it began: the close goes on with it.
    a.warm_up_step = 0;
    a.visible = true;
    a.warmUpSoon();
    f.wait(20);
    try testing.expect(a.warm_up_step == 0 and !a.warming_up);
    a.wentAway("Test");
    for (0..200) |_| {
        if (a.warm_up_step == null) break;
        f.wait(10);
    }
    try testing.expect(a.warm_up_step == null and !a.warming_up);
    a.visible = true;
    a.wentAway("Test");
    try testing.expect(!a.warming_up);
    // Unloaded in the middle: nothing to draw with until the next show.
    a.warm_up_step = 1;
    a.warmUpSoon();
    Agent.unloadIfIdle(a);
    f.wait(20);
    try testing.expect(a.panel == null and a.warm_up_step == 1 and !a.warming_up);
}

test "an unloaded panel is freed and the next show makes a new one" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.agent;
    const first = try a.openPanel();
    try testing.expectEqual(first, try a.openPanel());
    // Not while it is on screen, nor before its time.
    a.visible = true;
    Agent.unloadIfIdle(a);
    try testing.expectEqual(@as(?*Panel, first), a.panel);
    a.visible = false;
    a.unload_due_ms = nowMs(a) + std.time.ms_per_hour;
    Agent.unloadIfIdle(a);
    try testing.expectEqual(@as(?*Panel, first), a.panel);
    a.unload_due_ms = 0;
    Agent.unloadIfIdle(a);
    try testing.expect(a.panel == null and !a.focused());
    // Nothing is left to unload or to draw.
    Agent.unloadIfIdle(a);
    a.redraw();
    _ = try a.openPanel();
}

test "a window closed from outside is a close, and its panel is freed once" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.agent;
    try a.palette.setQuery("12 * 3");
    const p = try a.openPanel();
    a.visible = true;
    // The window outlives its panel here, to be closed a second time.
    const window = p.window;
    objc.retain(window);
    defer objc.release(window);
    objc.msg(void, window, "close", .{});
    try testing.expect(a.panel == null and !a.visible);
    try testing.expectEqual(@as(usize, 1), a.palette.calc.history.items.len);
    objc.msg(void, window, "close", .{});
    const next = try a.openPanel();
    f.turn();
    try testing.expectEqual(@as(?*Panel, next), a.panel);
}

test "a panel that lost the keyboard is a close" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = &f.agent;
    try a.palette.setQuery("12 * 3");
    _ = try a.openPanel();
    a.show_started_us = nowUs();
    a.visible = true;
    Agent.keyChanged(a, true);
    try testing.expect(a.visible and a.show_started_us == null);
    Agent.keyChanged(a, false);
    Agent.keyChanged(a, false);
    try testing.expect(!a.visible);
    try testing.expectEqual(@as(usize, 1), a.palette.calc.history.items.len);
}
