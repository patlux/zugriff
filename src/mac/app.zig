//! The process as a macOS app: `NSApplication`, its run loop, and work
//! handed to the main thread.
//!
//! `quit` ends the run loop and `run` returns, so the caller's `defer`s run:
//! the socket file goes, the clipboard gets its old items back. AppKit's own
//! way to quit is `exit()`, which skips them; the delegate turns that one
//! (log out, a quit event from another app) into `quit` as well.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("objc.zig");

/// `NSApplicationActivationPolicy`.
pub const Activation = enum(objc.NSInteger) {
    /// A Dock icon and a menu bar.
    regular = 0,
    /// Neither, but it can show windows.
    accessory = 1,
    /// Nothing on screen, ever: offscreen rendering and tests.
    prohibited = 2,
};

/// `NSEventTypeApplicationDefined`.
const event_application_defined: objc.NSUInteger = 15;
/// `NSTerminateCancel`.
const terminate_cancel: objc.NSUInteger = 0;

pub const App = struct {
    gpa: Allocator,
    nsapp: objc.Object,
    delegate: objc.Object,
    running: bool = false,
    stopping: bool = false,

    /// Main thread, once per process and before anything else of AppKit
    /// (after `intelligence.optOut`).
    pub fn create(gpa: Allocator, activation: Activation) !*App {
        if (!objc.isMainThread()) return error.NotMainThread;
        const app = try gpa.create(App);
        const pool = objc.Pool.push();
        defer pool.pop();
        const nsapp = objc.msg(objc.Object, objc.class("NSApplication"), "sharedApplication", .{});
        _ = objc.msg(objc.BOOL, nsapp, "setActivationPolicy:", .{@backingInt(activation)});
        const delegate_class = objc.defineClass(.{
            .name = "ZugriffAppDelegate",
            .protocols = &.{"NSApplicationDelegate"},
            .methods = &.{.{ .name = "applicationShouldTerminate:", .imp = &shouldTerminate, .types = "Q@:@" }},
        });
        const delegate = objc.msg(objc.Object, delegate_class, "new", .{});
        objc.setZig(delegate, app);
        objc.msg(void, nsapp, "setDelegate:", .{delegate});
        app.* = .{ .gpa = gpa, .nsapp = nsapp, .delegate = delegate };
        return app;
    }

    pub fn destroy(app: *App) void {
        objc.msg(void, app.nsapp, "setDelegate:", .{@as(?objc.Object, null)});
        objc.setZig(app.delegate, null);
        objc.release(app.delegate);
        app.gpa.destroy(app);
    }

    /// Main thread: handles events until `quit`; returns at once when that
    /// was called before.
    pub fn run(app: *App) void {
        if (app.stopping) return;
        app.running = true;
        defer app.running = false;
        objc.msg(void, app.nsapp, "run", .{});
    }

    /// Main thread: `run` returns once the current event is handled.
    pub fn quit(app: *App) void {
        if (app.stopping) return;
        app.stopping = true;
        if (!app.running) return;
        const pool = objc.Pool.push();
        defer pool.pop();
        objc.msg(void, app.nsapp, "stop:", .{@as(?objc.Object, null)});
        // The loop looks at `stop:` only after an event, and what called us
        // (a timer, a block on the main queue) may not be one: post one.
        const make_event = "otherEventWithType:location:modifierFlags:timestamp:windowNumber:" ++
            "context:subtype:data1:data2:";
        const event = objc.msg(objc.Object, objc.class("NSEvent"), make_event, .{
            event_application_defined,
            objc.CGPoint{},
            @as(objc.NSUInteger, 0), // modifier flags
            @as(f64, 0), // timestamp
            @as(objc.NSInteger, 0), // window number
            @as(?objc.Object, null), // context
            @as(c_short, 0), // subtype
            @as(objc.NSInteger, 0), // data 1
            @as(objc.NSInteger, 0), // data 2
        });
        objc.msg(void, app.nsapp, "postEvent:atStart:", .{ event, objc.YES });
    }

    /// From any thread: calls `func(ctx)` on the main thread, in the order
    /// of the calls. Such a call that opens a modal dialog or a menu holds
    /// back the later ones, but not `soon`.
    pub fn onMain(ctx: ?*anyopaque, func: objc.Work) void {
        objc.dispatchMain(ctx, func);
    }

    /// From any thread: calls `func(ctx)` on the main thread after `ms`
    /// milliseconds. It waits where `onMain` does.
    pub fn after(ms: u64, ctx: ?*anyopaque, func: objc.Work) void {
        objc.dispatchAfter(ms *| std.time.ns_per_ms, ctx, func);
    }

    /// Main thread: calls `func(ctx)` once the current event is done, also
    /// under a modal dialog or a menu that `onMain`'s work opened.
    pub fn soon(ctx: ?*anyopaque, func: objc.Work) void {
        objc.soon(ctx, func);
    }

    /// The system's alert sound.
    pub fn beep() void {
        objc.beep();
    }
};

/// `terminate:` asks this first. Yes would call `exit()`; the loop ends
/// instead, and the process with it.
fn shouldTerminate(self: objc.Object, _: objc.SEL, _: objc.Object) callconv(.c) objc.NSUInteger {
    if (objc.getZig(App, self)) |app| app.quit();
    return terminate_cancel;
}

const testing = std.testing;

/// Runs an app that shows nothing, and what a test queued for it.
const Run = struct {
    app: *App,
    /// What ran, in order.
    log: std.ArrayList(u8) = .empty,
    buf: [8]u8 = undefined,

    fn init(r: *Run) !void {
        r.* = .{ .app = try .create(testing.allocator, .prohibited) };
        r.log = .initBuffer(&r.buf);
    }

    fn of(ctx: ?*anyopaque) *Run {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn first(ctx: ?*anyopaque) callconv(.c) void {
        of(ctx).log.appendAssumeCapacity('1');
        App.soon(ctx, second);
        App.soon(ctx, third);
    }

    fn second(ctx: ?*anyopaque) callconv(.c) void {
        of(ctx).log.appendAssumeCapacity('2');
    }

    fn third(ctx: ?*anyopaque) callconv(.c) void {
        of(ctx).log.appendAssumeCapacity('3');
        App.after(1, ctx, last);
    }

    fn last(ctx: ?*anyopaque) callconv(.c) void {
        of(ctx).log.appendAssumeCapacity('4');
        of(ctx).app.quit();
    }

    /// Runs the loop as an open menu does, until work gets through.
    fn track(ctx: ?*anyopaque) callconv(.c) void {
        App.onMain(ctx, last);
        App.soon(ctx, second);
        const loop = objc.msg(objc.Object, objc.class("NSRunLoop"), "currentRunLoop", .{});
        const mode = objc.nsString("NSEventTrackingRunLoopMode");
        for (0..200) |_| {
            if (of(ctx).log.items.len > 0) break;
            const step = @as(f64, 0.01);
            const end = objc.msg(objc.Object, objc.class("NSDate"), "dateWithTimeIntervalSinceNow:", .{step});
            _ = objc.msg(objc.BOOL, loop, "runMode:beforeDate:", .{ mode, end });
        }
        of(ctx).log.appendAssumeCapacity('m');
    }

    /// As ⌘Q or a log out does.
    fn terminate(ctx: ?*anyopaque) callconv(.c) void {
        objc.msg(void, of(ctx).app.nsapp, "terminate:", .{@as(?objc.Object, null)});
    }
};

test "work for the main thread runs in order, and quit ends the loop" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    var r: Run = undefined;
    try r.init();
    defer r.app.destroy();
    App.onMain(&r, Run.first);
    r.app.run();
    try testing.expectEqualStrings("1234", r.log.items);
    try testing.expect(!r.app.running);
}

test "soon gets through while a menu is open" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    var r: Run = undefined;
    try r.init();
    defer r.app.destroy();
    App.onMain(&r, Run.track);
    r.app.run();
    try testing.expectEqualStrings("2m4", r.log.items);
}

test "terminating ends the loop instead of the process" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    var r: Run = undefined;
    try r.init();
    defer r.app.destroy();
    App.onMain(&r, Run.terminate);
    r.app.run();
    try testing.expect(r.app.stopping);
}

test "a quit before the loop starts keeps it from starting" {
    if (!objc.isMainThread()) return error.SkipZigTest;
    const app: *App = try .create(testing.allocator, .prohibited);
    defer app.destroy();
    app.quit();
    app.run();
    try testing.expect(!app.running);
}

test "the app belongs to the main thread" {
    const Other = struct {
        fn create(failure: *?anyerror) void {
            const app = App.create(testing.allocator, .prohibited) catch |e| {
                failure.* = e;
                return;
            };
            app.destroy();
        }
    };
    var failure: ?anyerror = null;
    const t = try std.Thread.spawn(.{}, Other.create, .{&failure});
    t.join();
    try testing.expectEqual(@as(?anyerror, error.NotMainThread), failure);
}

test "what has no caller yet is compiled" {
    _ = &App.beep;
    // The clipboard's own tests come along until the agent uses it.
    _ = @import("clipboard.zig");
}
