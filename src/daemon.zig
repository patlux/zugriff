//! `run --unload-after <s> --unload-mode process`: a small resident daemon
//! with the hot keys and the public control socket, and no window. The
//! palette runs in a UI process (`zugriff ui`, the agent in `agent.zig`)
//! the daemon starts on the first show; that process ends itself after the
//! idle time, so between uses only the daemon stays in memory. A show then
//! waits for the UI process to start (about 150 ms or more); keys typed in
//! that time are kept by the key catcher (`mac/catcher.zig`) and handed to
//! the UI process.
const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");
const control = @import("control.zig");
const messages = @import("messages.zig");
const sync = @import("sync.zig");
const agent = @import("agent.zig");
const core = @import("core.zig");
const locale = @import("mac/locale.zig");
const App = @import("mac/app.zig").App;
const Catcher = @import("mac/catcher.zig").Catcher;
const intelligence = @import("mac/intelligence.zig");
const priority = @import("mac/priority.zig");

const log = std.log.scoped(.zugriff);

/// A UI process that has not asked for the typed keys after this long has
/// failed to start; the catcher goes so the keys reach the app in front.
const catch_timeout_ms = 3000;

pub const Daemon = struct {
    gpa: Allocator,
    io: std.Io,
    app: *App,
    settings: agent.Settings,
    lang: core.Language,
    /// This binary, started again as the UI process.
    exe: []const u8,
    /// The UI process's private socket, next to the public one.
    ui_socket: []const u8,
    child: ?std.process.Child = null,
    server: ?control.Server = null,
    commands_mutex: sync.Mutex = .{},
    commands: std.ArrayList(control.Command) = .empty,
    catcher: Catcher = .{},
    /// Coordinates the socket thread waiting for `endCatch` on the main thread.
    catch_mutex: sync.Mutex = .{},
    catch_cond: sync.Condition = .{},
    catch_wanted: u64 = 0,
    catch_done: u64 = 0,
    stopping: bool = false,
    /// When the catcher came to the front (`nowMs`).
    catch_started_ms: i64 = 0,

    pub fn run(gpa: Allocator, io: std.Io, home: ?[]const u8, init: std.process.Init, settings: agent.Settings) !void {
        const arena = init.arena.allocator();
        const socket = try control.socketPath(arena, home);
        const lang = (settings.locale orelse locale.current()).language;
        if (control.isRunning(io, socket)) {
            _ = control.request(arena, io, socket, "show") catch |e| log.warn("show: {t}", .{e});
            std.debug.print("{s}", .{messages.of(lang).already_running});
            return;
        }
        var exe_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const exe_len = try std.process.executablePath(io, &exe_buf);

        // The hot keys arrive on the main thread, which starts the UI process.
        priority.interactive("Main Thread");
        intelligence.optOut();
        const app: *App = try .create(gpa, .accessory);
        defer app.destroy();
        const d = try gpa.create(Daemon);
        defer gpa.destroy(d);
        d.* = .{
            .gpa = gpa,
            .io = io,
            .app = app,
            .settings = settings,
            .lang = lang,
            .exe = try arena.dupe(u8, exe_buf[0..exe_len]),
            .ui_socket = try uiSocketPath(arena, socket),
        };
        defer d.shutdown();

        agent.registerHotkeys(settings, d, palettePressed, emojiPressed);
        d.server = try control.Server.bind(
            io,
            socket,
            .{ .ctx = d, .command = commandFromSocket, .status = status, .typed = typed },
        );
        try d.server.?.spawn();
        log.info("Daemon bereit; die Palette startet beim ersten Aufruf", .{});
        app.run();
        log.info("Zugriff beendet", .{});
    }

    fn shutdown(d: *Daemon) void {
        d.catch_mutex.lock();
        d.stopping = true;
        d.catch_mutex.unlock();
        d.catch_cond.broadcast();
        d.catcher.deinit();
        if (d.childRunning()) d.forward(.quit) catch |e| log.warn("UI-Prozess nicht beendet: {t}", .{e});
        if (d.server) |*s| s.unlink();
        d.commands.deinit(d.gpa);
    }

    fn palettePressed(ctx: *anyopaque) void {
        const d: *Daemon = @ptrCast(@alignCast(ctx));
        log.info("Hotkey: Palette", .{});
        d.handle(.toggle);
    }

    fn emojiPressed(ctx: *anyopaque) void {
        const d: *Daemon = @ptrCast(@alignCast(ctx));
        log.info("Hotkey: Emoji", .{});
        d.handle(.emoji);
    }

    /// From the socket's thread: queued for the main thread.
    fn commandFromSocket(ctx: *anyopaque, c: control.Command) void {
        const d: *Daemon = @ptrCast(@alignCast(ctx));
        d.commands_mutex.lock();
        d.commands.append(d.gpa, c) catch |e| log.warn("Befehl {t} verworfen: {t}", .{ c, e });
        d.commands_mutex.unlock();
        App.onMain(d, drainCommands);
    }

    fn drainCommands(ctx: ?*anyopaque) callconv(.c) void {
        const d: *Daemon = @ptrCast(@alignCast(ctx.?));
        while (true) {
            d.commands_mutex.lock();
            const next = if (d.commands.items.len > 0) d.commands.orderedRemove(0) else null;
            d.commands_mutex.unlock();
            const c = next orelse return;
            log.info("Befehl über Socket: {t}", .{c});
            d.handle(c);
        }
    }

    /// The daemon's line, then the UI process's when it runs.
    fn status(ctx: *anyopaque, buf: []u8) []const u8 {
        const d: *Daemon = @ptrCast(@alignCast(ctx));
        var answer_buf: [512]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&answer_buf);
        const lang = d.lang;
        const ui = control.request(fba.allocator(), d.io, d.ui_socket, "status") catch messages.of(lang).ui_not_loaded;
        return messages.bufPrint(buf, lang, "daemon_status", .{
            build_options.version,
            std.c.getpid(),
            ui,
        }) catch "Zugriff";
    }

    fn handle(d: *Daemon, c: control.Command) void {
        switch (c) {
            .quit => {
                log.info("beendet sich auf Befehl", .{});
                d.app.quit();
            },
            .hide => if (d.childRunning()) d.forward(.hide) catch |e| log.debug("hide: {t}", .{e}),
            .show, .toggle, .emoji => {
                if (d.forward(c)) |_| return else |_| {}
                // Started a moment ago and not listening yet: the hot key
                // again closes the palette once it is there, as ⎋ would.
                if (d.childRunning()) {
                    if (c != .show and d.catcher.isCatching()) {
                        d.catcher.cancel();
                        return log.info("UI-Prozess startet noch; {t} schließt sie gleich wieder", .{c});
                    }
                    return log.info("UI-Prozess startet noch; {t} übergangen", .{c});
                }
                // Nothing on screen: a toggle shows. Keys typed until the UI
                // process has the keyboard go to the catcher, not the app in
                // front. The UI process starts before the catcher's panel
                // comes to the front: that takes 20 ms the first time, which
                // the start does not wait for.
                d.catcher.arm();
                if (!d.spawn(if (c == .toggle) .show else c)) return d.catcher.end();
                d.catcher.front();
                d.catch_started_ms = agent.nowMs(d);
                App.after(catch_timeout_ms, d, endStaleCatch);
            },
        }
    }

    /// From the socket's thread: the UI process is about to show its panel and
    /// takes the keys typed since the hot key. The catcher goes first on the
    /// main thread, while it is still the key window: ordering it out only
    /// after the UI panel took the keyboard would leave the daemon behind the
    /// UI panel on the window server's key stack, so closing the palette would
    /// hand the keyboard back to the daemon instead of the app in front.
    fn typed(ctx: *anyopaque, buf: []u8) []const u8 {
        const d: *Daemon = @ptrCast(@alignCast(ctx));
        const text = d.catcher.take(buf[1 .. buf.len - 1]);
        d.endCatchSync();
        log.info("an UI-Prozess übergeben: {d} getippte Bytes", .{text.len});
        buf[0] = '[';
        buf[text.len + 1] = ']';
        return buf[0 .. text.len + 2];
    }

    fn endCatchSync(d: *Daemon) void {
        d.catch_mutex.lock();
        if (d.stopping) {
            d.catch_mutex.unlock();
            return;
        }
        d.catch_wanted += 1;
        const target = d.catch_wanted;
        d.catch_mutex.unlock();
        App.onMain(d, endCatch);
        d.catch_mutex.lock();
        while (d.catch_done < target and !d.stopping) d.catch_cond.wait(&d.catch_mutex);
        d.catch_mutex.unlock();
    }

    fn endCatch(ctx: ?*anyopaque) callconv(.c) void {
        const d: *Daemon = @ptrCast(@alignCast(ctx.?));
        d.catch_mutex.lock();
        const wanted = d.catch_wanted;
        d.catch_mutex.unlock();
        d.catcher.end();
        d.catch_mutex.lock();
        d.catch_done = @max(d.catch_done, wanted);
        d.catch_mutex.unlock();
        d.catch_cond.broadcast();
    }

    fn endStaleCatch(ctx: ?*anyopaque) callconv(.c) void {
        const d: *Daemon = @ptrCast(@alignCast(ctx.?));
        if (!d.catcher.isCatching() or agent.nowMs(d) - d.catch_started_ms < catch_timeout_ms) return;
        log.warn("UI-Prozess hat die getippten Tasten nicht abgeholt; Tastenfang beendet", .{});
        d.catcher.end();
    }

    fn forward(d: *Daemon, c: control.Command) !void {
        var buf: [512]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        const started = agent.nowUs();
        _ = try control.request(fba.allocator(), d.io, d.ui_socket, @tagName(c));
        log.info("an UI-Prozess weitergereicht: {t} ({d} µs)", .{ c, agent.nowUs() - started });
    }

    /// Whether the UI process lives; collects it once it has ended.
    fn childRunning(d: *Daemon) bool {
        const child = d.child orelse return false;
        const pid = child.id orelse {
            d.child = null;
            return false;
        };
        var st: c_int = 0;
        if (std.c.waitpid(pid, &st, std.c.W.NOHANG) == 0) return true;
        log.info("UI-Prozess {d} ist beendet", .{pid});
        d.child = null;
        return false;
    }

    /// Starts the UI process, which shows `then`. False when it did not start.
    fn spawn(d: *Daemon, then: control.Command) bool {
        var secs_buf: [16]u8 = undefined;
        const secs = std.mem.print(&secs_buf, "{d}", .{d.settings.unload_after_s orelse 0}) catch unreachable;
        const all = [_][]const u8{
            d.exe,
            "ui",
            "--socket",
            d.ui_socket,
            "--unload-after",
            secs,
            "--then",
            @tagName(then),
            "--language",
            if (d.settings.chosen_language) |l| l.code() else "",
        };
        // Without `--language` the UI process reads macOS as the daemon did.
        const argv = if (d.settings.chosen_language != null) all[0..] else all[0 .. all.len - 2];
        const started_us = agent.nowUs();
        d.child = std.process.spawn(d.io, .{ .argv = argv }) catch |e| {
            log.err("UI-Prozess lässt sich nicht starten: {t}", .{e});
            return false;
        };
        log.info("UI-Prozess gestartet (pid {d}) in {d} µs", .{ d.child.?.id.?, agent.nowUs() - started_us });
        return true;
    }
};

/// `ui.sock` next to the public socket.
fn uiSocketPath(a: Allocator, socket: []const u8) ![]const u8 {
    const dir = std.Io.Dir.path.dirname(socket) orelse return error.NoDirectory;
    return a.print("{s}/ui.sock", .{dir});
}

test "typed waits until the main thread has ended the catcher" {
    const objc = @import("mac/objc.zig");
    if (!objc.isMainThread()) return error.SkipZigTest;
    const app: *App = try .create(std.testing.allocator, .prohibited);
    defer app.destroy();
    var d: Daemon = .{
        .gpa = std.testing.allocator,
        .io = std.testing.io,
        .app = app,
        .settings = .{},
        .lang = .en,
        .exe = "",
        .ui_socket = "",
    };
    defer d.catcher.deinit();
    d.catcher.arm();
    const Worker = struct {
        fn run(daemon: *Daemon) void {
            var buf: [64]u8 = undefined;
            const answer = Daemon.typed(daemon, &buf);
            std.debug.assert(std.mem.eql(u8, answer, "[]"));
            std.debug.assert(daemon.catch_done == 1);
            App.onMain(daemon, quitApp);
        }
        fn quitApp(ctx: ?*anyopaque) callconv(.c) void {
            const daemon: *Daemon = @ptrCast(@alignCast(ctx.?));
            daemon.app.quit();
        }
    };
    const t = try std.Thread.spawn(.{}, Worker.run, .{&d});
    app.run();
    t.join();
    try std.testing.expectEqual(@as(u64, 1), d.catch_done);
    try std.testing.expect(!d.catcher.isCatching());
    // While stopping, `endCatchSync` does not block waiting for a stopped loop.
    d.stopping = true;
    d.endCatchSync();
    try std.testing.expectEqual(@as(u64, 1), d.catch_wanted);
}
