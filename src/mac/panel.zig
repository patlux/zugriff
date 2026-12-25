//! The palette's window: a borderless, non-activating panel over everything,
//! centred on the screen under the pointer, with the system's blur behind it.
//!
//! The panel is made and configured once, from the start path; a show only
//! brings the view to the palette's state, centres the panel and orders it
//! front. The app in front stays active and keeps its look: the panel takes
//! the keyboard without activating Zugriff, and hides when it loses it.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("objc.zig");
const Palette = @import("../ui/palette.zig").Palette;
const PaletteView = @import("../ui/appkit/palette_view.zig").PaletteView;
const palette_view = @import("../ui/appkit/palette_view.zig");
const Object = objc.Object;

const log = std.log.scoped(.zugriff);

/// Logical size of the palette.
pub const width: f64 = palette_view.width;
pub const height: f64 = palette_view.height;
/// Corner radius of the panel.
pub const corner_radius: f64 = 12;

// AppKit's names for the numbers below.
const style_nonactivating: objc.NSUInteger = 1 << 7; // NSWindowStyleMaskNonactivatingPanel, borderless otherwise
const backing_buffered: objc.NSUInteger = 2;
const animation_none: objc.NSInteger = 2;
const level_pop_up_menu: objc.NSInteger = 101;
/// CanJoinAllSpaces | FullScreenAuxiliary | Transient | IgnoresCycle
const collection_behavior: objc.NSUInteger = (1 << 0) | (1 << 8) | (1 << 3) | (1 << 6);
const material_hud_window: objc.NSInteger = 13;
const blending_behind_window: objc.NSInteger = 0;
const state_active: objc.NSInteger = 1;

const no_object: ?Object = null;

/// What the panel tells whoever shows it: the agent.
pub const Listener = struct {
    ctx: *anyopaque,
    /// The panel got the keyboard, or lost it to something else: then it
    /// has hidden itself, which is a close like any other. `hide` and
    /// `close` do not report.
    on_key: *const fn (ctx: *anyopaque, focused: bool) void,
    /// The window was closed by something other than `Panel.close`, which
    /// still has to be called, once the current event is done.
    on_close: *const fn (ctx: *anyopaque) void,
};

pub const Panel = struct {
    gpa: Allocator,
    listener: Listener,
    /// `ZugriffPanel`, an `NSPanel`.
    window: Object,
    delegate: Object,
    view: *PaletteView,
    /// Shown and not hidden since. AppKit's `isVisible` still says yes while
    /// the panel is being ordered out.
    visible: bool = false,

    /// Makes the panel, hidden, for `p`, which has to outlive it. Main thread.
    pub fn create(gpa: Allocator, p: *Palette, listener: Listener) Allocator.Error!*Panel {
        const panel = try gpa.create(Panel);
        errdefer gpa.destroy(panel);
        const pool = objc.Pool.push();
        defer pool.pop();
        const view: *PaletteView = try .create(gpa, p);
        const window = makeWindow();
        const delegate = objc.msg(Object, delegateClass(), "new", .{});
        panel.* = .{ .gpa = gpa, .listener = listener, .window = window, .delegate = delegate, .view = view };
        objc.setZig(window, panel);
        objc.setZig(delegate, panel);
        objc.msg(void, window, "setDelegate:", .{delegate});

        const backdrop = makeBackdrop();
        defer objc.release(backdrop);
        objc.msg(void, backdrop, "addSubview:", .{view.root});
        objc.msg(void, window, "setContentView:", .{backdrop});
        objc.msg(void, window, "setInitialFirstResponder:", .{view.header.field});
        objc.msg(void, window, "invalidateShadow", .{});
        return panel;
    }

    /// Closes the panel and frees it with its view. The next show needs a
    /// new one.
    pub fn close(p: *Panel) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        p.visible = false;
        // Nothing below shall come back here.
        objc.msg(void, p.window, "setDelegate:", .{no_object});
        objc.setZig(p.delegate, null);
        objc.setZig(p.window, null);
        objc.msg(void, p.window, "orderOut:", .{no_object});
        p.view.onUnloaded();
        p.view.destroy();
        objc.msg(void, p.window, "close", .{});
        objc.release(p.window);
        objc.release(p.delegate);
        const gpa = p.gpa;
        p.* = undefined;
        gpa.destroy(p);
    }

    /// Gives the search field the keyboard of the hidden panel. AppKit loads
    /// its text input with the first field that gets it (about 40 ms on an
    /// M1), and the first show then has that behind it. Call it once the hot
    /// keys are registered; without it, the first show takes longer.
    pub fn prepare(p: *Panel) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        p.view.header.show();
    }

    /// Centres the panel on the screen with the pointer, puts it in front
    /// with the keyboard, and draws the palette's current state into it.
    ///
    /// AppKit orders a window in with the Core Animation transaction it is
    /// in: panel and picture come on screen together once that is
    /// committed, at the end of this call and not when the run loop next
    /// waits.
    pub fn show(p: *Panel) void {
        const pool = objc.Pool.push();
        defer pool.pop();
        p.view.sync();
        centerOnPointerScreen(p.window);
        p.visible = true;
        objc.msg(void, p.window, "makeKeyAndOrderFront:", .{no_object});
        p.view.header.show();
        if (objc.msg(?Object, p.window, "contentView", .{})) |content|
            objc.msg(void, content, "displayIfNeeded", .{});
        objc.msg(void, objc.class("CATransaction"), "flush", .{});
        // Nothing is spoken of a hidden panel, so the row it opens with is
        // left to say. It may have lost the keyboard again by now.
        if (p.visible) p.view.speakSelection(true);
    }

    pub fn hide(p: *Panel) void {
        if (!p.visible) return;
        const pool = objc.Pool.push();
        defer pool.pop();
        // First: ordering out takes the keyboard away, which would hide again.
        p.visible = false;
        objc.msg(void, p.window, "orderOut:", .{no_object});
        p.view.onClosed();
    }

    /// Brings a shown panel to the palette's state after a change from
    /// outside: a new app list, an icon. A show does it by itself, so a
    /// hidden panel has nothing to do.
    pub fn redraw(p: *Panel) void {
        if (!p.visible) return;
        p.view.sync();
    }

    /// Whether typing goes to the panel.
    pub fn isFocused(p: *const Panel) bool {
        return p.visible and objc.msg(objc.BOOL, p.window, "isKeyWindow", .{});
    }

    fn lostKeyboard(p: *Panel) void {
        // `hide` and `close` are at it already.
        if (!p.visible) return;
        p.hide();
        p.listener.on_key(p.listener.ctx, false);
    }
};

fn makeWindow() Object {
    const cls = objc.defineClass(.{ .name = "ZugriffPanel", .superclass = "NSPanel", .methods = &.{
        .{ .name = "canBecomeKeyWindow", .imp = &yes, .types = "B@:" },
        .{ .name = "canBecomeMainWindow", .imp = &no, .types = "B@:" },
        .{ .name = "performKeyEquivalent:", .imp = &performKeyEquivalent, .types = "B@:@" },
    } });
    const rect: objc.CGRect = .{ .size = .{ .width = width, .height = height } };
    const raw = objc.msg(Object, cls, "alloc", .{});
    const window = objc.msg(Object, raw, "initWithContentRect:styleMask:backing:defer:", .{
        rect, style_nonactivating, backing_buffered, objc.YES,
    });
    objc.msg(void, window, "setReleasedWhenClosed:", .{objc.NO});
    objc.msg(void, window, "setTitle:", .{objc.nsString("Zugriff")});

    // AppKit caches the WindowServer's "prevents activation" tag when the
    // window is made; refresh it, or a show still activates the app and the
    // app in front loses its active window appearance. Private SPI, guarded.
    if (objc.msg(objc.BOOL, window, "respondsToSelector:", .{objc.sel("_setPreventsActivation:")})) {
        objc.msg(void, window, "_setPreventsActivation:", .{objc.YES});
    } else log.warn("-[NSWindow _setPreventsActivation:] fehlt; das Panel nimmt den Fokus", .{});

    // A launcher appears and disappears at once.
    objc.msg(void, window, "setAnimationBehavior:", .{animation_none});
    objc.msg(void, window, "setCollectionBehavior:", .{collection_behavior});
    objc.msg(void, window, "setHidesOnDeactivate:", .{objc.NO});
    objc.msg(void, window, "setFloatingPanel:", .{objc.YES});
    objc.msg(void, window, "setBecomesKeyOnlyIfNeeded:", .{objc.NO});
    objc.msg(void, window, "setWorksWhenModal:", .{objc.YES});
    // `setFloatingPanel:` resets the level to the floating one.
    objc.msg(void, window, "setLevel:", .{level_pop_up_menu});

    // The theme is dark and stays dark: the blur must not turn light under
    // light text when the system is in light mode.
    const dark = objc.nsString("NSAppearanceNameDarkAqua");
    if (objc.msg(?Object, objc.class("NSAppearance"), "appearanceNamed:", .{dark})) |appearance|
        objc.msg(void, window, "setAppearance:", .{appearance});
    objc.msg(void, window, "setOpaque:", .{objc.NO});
    const clear = objc.msg(Object, objc.class("NSColor"), "clearColor", .{});
    objc.msg(void, window, "setBackgroundColor:", .{clear});
    objc.msg(void, window, "setHasShadow:", .{objc.YES});
    return window;
}

/// The system's blur behind the panel, with round corners. The caller owns it.
fn makeBackdrop() Object {
    const rect: objc.CGRect = .{ .size = .{ .width = width, .height = height } };
    const effect = objc.msg(Object, objc.alloc("NSVisualEffectView"), "initWithFrame:", .{rect});
    objc.msg(void, effect, "setMaterial:", .{material_hud_window});
    objc.msg(void, effect, "setBlendingMode:", .{blending_behind_window});
    // The panel never activates the app, and an inactive effect view does not blur.
    objc.msg(void, effect, "setState:", .{state_active});
    objc.msg(void, effect, "setWantsLayer:", .{objc.YES});
    if (objc.msg(?Object, effect, "layer", .{})) |layer| {
        objc.msg(void, layer, "setCornerRadius:", .{corner_radius});
        objc.msg(void, layer, "setMasksToBounds:", .{objc.YES});
    }
    return effect;
}

fn delegateClass() objc.Class {
    return objc.defineClass(.{
        .name = "ZugriffWindowDelegate",
        .protocols = &.{"NSWindowDelegate"},
        .methods = &.{
            .{ .name = "windowDidBecomeKey:", .imp = &didBecomeKey, .types = "v@:@" },
            .{ .name = "windowDidResignKey:", .imp = &didResignKey, .types = "v@:@" },
            .{ .name = "windowWillReturnFieldEditor:toObject:", .imp = &fieldEditor, .types = "@@:@@" },
            .{ .name = "windowWillClose:", .imp = &willClose, .types = "v@:@" },
        },
    });
}

fn yes(_: Object, _: objc.SEL) callconv(.c) objc.BOOL {
    return true;
}

fn no(_: Object, _: objc.SEL) callconv(.c) objc.BOOL {
    return false;
}

/// The app is not active and has no menu, so the panel's combinations are
/// the palette's. What it does not know goes on to the views.
fn performKeyEquivalent(self: Object, _: objc.SEL, event: Object) callconv(.c) objc.BOOL {
    if (objc.getZig(Panel, self)) |p| if (p.view.keyEquivalent(event)) return true;
    return objc.msgSuper(objc.BOOL, self, objc.class("NSPanel"), "performKeyEquivalent:", .{event});
}

fn didBecomeKey(self: Object, _: objc.SEL, _: Object) callconv(.c) void {
    if (objc.getZig(Panel, self)) |p| p.listener.on_key(p.listener.ctx, true);
}

fn didResignKey(self: Object, _: objc.SEL, _: Object) callconv(.c) void {
    if (objc.getZig(Panel, self)) |p| p.lostKeyboard();
}

/// Null lets AppKit give its own field editor.
fn fieldEditor(self: Object, _: objc.SEL, _: Object, client: ?Object) callconv(.c) ?Object {
    const p = objc.getZig(Panel, self) orelse return null;
    return p.view.header.fieldEditor(client);
}

fn willClose(self: Object, _: objc.SEL, _: Object) callconv(.c) void {
    const p = objc.getZig(Panel, self) orelse return;
    p.visible = false;
    p.listener.on_close(p.listener.ctx);
}

fn centerOnPointerScreen(window: Object) void {
    const pointer = objc.msg(objc.CGPoint, objc.class("NSEvent"), "mouseLocation", .{});
    const screens = objc.msg(Object, objc.class("NSScreen"), "screens", .{});
    var target: ?Object = null;
    for (0..objc.msg(objc.NSUInteger, screens, "count", .{})) |i| {
        const screen = objc.msg(Object, screens, "objectAtIndex:", .{i});
        const f = objc.msg(objc.CGRect, screen, "frame", .{});
        if (pointer.x >= f.origin.x and pointer.x < f.origin.x + f.size.width and
            pointer.y >= f.origin.y and pointer.y < f.origin.y + f.size.height)
        {
            target = screen;
            break;
        }
    }
    const screen = target orelse objc.msg(?Object, objc.class("NSScreen"), "mainScreen", .{}) orelse return;
    const visible = objc.msg(objc.CGRect, screen, "visibleFrame", .{});
    const x = visible.origin.x + (visible.size.width - width) / 2;
    const top = visible.origin.y + visible.size.height - (visible.size.height - height) / 2;
    objc.msg(void, window, "setFrameTopLeftPoint:", .{objc.CGPoint{ .x = x, .y = top }});
}

const testing = std.testing;
const App = @import("app.zig").App;
const TestPalette = @import("../ui/palette.zig").TestPalette;

/// A panel that never comes on screen, and what it reported.
const Fixture = struct {
    t: TestPalette,
    app: *App,
    panel: *Panel,
    got: usize = 0,
    lost: usize = 0,
    closed: usize = 0,

    fn init(f: *Fixture) !void {
        if (!objc.isMainThread()) return error.SkipZigTest;
        const app: *App = try .create(testing.allocator, .prohibited);
        errdefer app.destroy();
        f.* = .{ .t = undefined, .app = app, .panel = undefined };
        try f.t.init(&.{});
        errdefer f.t.deinit();
        f.panel = try .create(testing.allocator, &f.t.palette, .{ .ctx = f, .on_key = onKey, .on_close = onClose });
    }

    /// The test closes the panel itself.
    fn deinit(f: *Fixture) void {
        f.t.deinit();
        f.app.destroy();
        f.* = undefined;
    }

    fn onKey(ctx: *anyopaque, focused: bool) void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        if (focused) f.got += 1 else f.lost += 1;
    }

    fn onClose(ctx: *anyopaque) void {
        const f: *Fixture = @ptrCast(@alignCast(ctx));
        f.closed += 1;
    }

    /// As AppKit tells the delegate.
    fn notify(f: *Fixture, comptime selector: [:0]const u8) void {
        objc.msg(void, f.panel.delegate, selector, .{no_object});
    }
};

test "the panel takes the keyboard without being a window of the app" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer f.panel.close();
    const pool = objc.Pool.push();
    defer pool.pop();
    const w = f.panel.window;
    try testing.expect(objc.msg(objc.BOOL, w, "canBecomeKeyWindow", .{}));
    try testing.expect(!objc.msg(objc.BOOL, w, "canBecomeMainWindow", .{}));
    try testing.expect(objc.msg(objc.NSUInteger, w, "styleMask", .{}) & style_nonactivating != 0);
    try testing.expectEqual(level_pop_up_menu, objc.msg(objc.NSInteger, w, "level", .{}));
    try testing.expectEqual(collection_behavior, objc.msg(objc.NSUInteger, w, "collectionBehavior", .{}));
    for ([_]bool{
        objc.msg(objc.BOOL, w, "hidesOnDeactivate", .{}),
        objc.msg(objc.BOOL, w, "isReleasedWhenClosed", .{}),
        objc.msg(objc.BOOL, w, "becomesKeyOnlyIfNeeded", .{}),
        objc.msg(objc.BOOL, w, "isOpaque", .{}),
        objc.msg(objc.BOOL, w, "isVisible", .{}),
    }) |on| try testing.expect(!on);
    const size = objc.msg(objc.CGRect, w, "frame", .{}).size;
    try testing.expectEqual(objc.CGSize{ .width = width, .height = height }, size);

    const content = objc.msg(Object, w, "contentView", .{});
    try testing.expect(objc.msg(objc.BOOL, content, "isKindOfClass:", .{objc.class("NSVisualEffectView")}));
    try testing.expectEqual(content, objc.msg(Object, f.panel.view.root, "superview", .{}));
    const layer = objc.msg(Object, content, "layer", .{});
    try testing.expectEqual(corner_radius, objc.msg(objc.CGFloat, layer, "cornerRadius", .{}));
}

test "the search field gets our field editor, others get AppKit's" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer f.panel.close();
    const pool = objc.Pool.push();
    defer pool.pop();
    const header = &f.panel.view.header;
    const w = f.panel.window;
    const editor = objc.msg(?Object, w, "fieldEditor:forObject:", .{ objc.YES, header.field });
    try testing.expectEqual(@as(?Object, header.editor), editor);
    const other = objc.new("NSTextField");
    defer objc.release(other);
    try testing.expect(objc.msg(?Object, w, "fieldEditor:forObject:", .{ objc.YES, other }) != editor);

    try testing.expect(!header.isEditing());
    f.panel.prepare();
    try testing.expect(header.isEditing());
    // The field has set its editor up and left these alone.
    const caret = objc.msg(Object, header.editor, "insertionPointColor", .{});
    try testing.expect(objc.msg(objc.BOOL, caret, "isEqual:", .{f.panel.view.style.color(.accent)}));
    inline for (.{
        "isAutomaticQuoteSubstitutionEnabled",
        "isAutomaticDashSubstitutionEnabled",
        "isAutomaticTextReplacementEnabled",
        "isAutomaticSpellingCorrectionEnabled",
        "isAutomaticTextCompletionEnabled",
        "isContinuousSpellCheckingEnabled",
        "drawsBackground",
    }) |name| try testing.expect(!objc.msg(objc.BOOL, header.editor, name, .{}));
}

test "losing the keyboard hides once, hiding reports nothing" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer f.panel.close();
    f.notify("windowDidBecomeKey:");
    try testing.expectEqual(@as(usize, 1), f.got);
    // Hidden already: nothing to hide or to tell.
    f.notify("windowDidResignKey:");
    try testing.expectEqual(@as(usize, 0), f.lost);
    f.panel.visible = true;
    f.notify("windowDidResignKey:");
    f.notify("windowDidResignKey:");
    try testing.expectEqual(@as(usize, 1), f.lost);
    try testing.expect(!f.panel.visible and !f.panel.isFocused());
    f.panel.visible = true;
    f.panel.hide();
    try testing.expectEqual(@as(usize, 1), f.lost);
    f.notify("windowWillClose:");
    try testing.expectEqual(@as(usize, 1), f.closed);
}

test "a hidden panel leaves changes from outside to the next show" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    defer f.panel.close();
    const p = &f.t.palette;
    const header = &f.panel.view.header;
    f.panel.view.sync();
    try p.setQuery("zed");
    f.panel.redraw();
    try testing.expect(header.shown != p.query.generation);
    f.panel.visible = true;
    f.panel.redraw();
    try testing.expectEqual(p.query.generation, header.shown.?);
}

/// A reference that does not keep its object alive.
const Weak = struct {
    slot: ?Object = null,

    extern "c" fn objc_storeWeak(slot: *?Object, obj: ?Object) ?Object;
    extern "c" fn objc_loadWeakRetained(slot: *?Object) ?Object;

    fn isGone(w: *Weak) bool {
        objc.release(objc_loadWeakRetained(&w.slot) orelse return true);
        return false;
    }
};

test "a closed panel is freed with everything in it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var weak: [7]Weak = @splat(.{});
    {
        const pool = objc.Pool.push();
        defer pool.pop();
        const v = f.panel.view;
        // In use: the field has the keyboard, a cell is held down.
        try f.t.palette.showEmoji();
        v.sync();
        v.emoji.cells.press(.{ .at = .{ .x = 30, .y = 40 } });
        try testing.expect(v.header.isEditing() and v.emoji.cells.timer != null);
        const parts = [weak.len]Object{
            f.panel.window,     f.panel.delegate, v.root,          v.body.rows.view,
            v.emoji.cells.view, v.header.field,   v.header.editor,
        };
        for (&weak, parts) |*w, part| _ = Weak.objc_storeWeak(&w.slot, part);
        f.panel.close();
    }
    // The text system lets go of a field that was edited a moment later.
    for (0..100) |_| {
        const pool = objc.Pool.push();
        defer pool.pop();
        for (&weak) |*w| {
            if (!w.isGone()) break;
        } else break;
        const soon = objc.msg(Object, objc.class("NSDate"), "dateWithTimeIntervalSinceNow:", .{@as(f64, 0.05)});
        const loop = objc.msg(Object, objc.class("NSRunLoop"), "currentRunLoop", .{});
        objc.msg(void, loop, "runUntilDate:", .{soon});
    }
    for (&weak) |*w| try testing.expect(w.isGone());
    try testing.expectEqual(@as(usize, 0), f.lost + f.closed);
}

test "what comes on screen is only compiled" {
    _ = &Panel.show;
}
