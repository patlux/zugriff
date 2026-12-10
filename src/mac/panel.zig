//! The palette's window: a non-activating panel over everything, centred on
//! the screen under the pointer, with the system's blur behind it.
//!
//! nanoui makes the panel (`title_bar = .popover`: a borderless,
//! non-activating NSPanel that takes keys and hides when it loses them).
//! The rest of the configuration happens once, from the start path; a show
//! only centres the panel, orders it front and draws one frame.
const std = @import("std");
const nanoui = @import("nanoui");
const objc = nanoui.objc;

/// Logical size of the palette.
pub const width: f64 = 640;
pub const height: f64 = 420;
/// Corner radius of the panel: the one nanoui gives a popover's content view.
pub const corner_radius: f64 = 12;

/// The window options nanoui creates the panel with.
pub fn options(
    view: nanoui.ui.View,
    theme: nanoui.ui.Theme,
    ctx: *anyopaque,
    on_key: *const fn (ctx: *anyopaque, w: *nanoui.Window) void,
    on_close: *const fn (ctx: *anyopaque, w: *nanoui.Window) void,
) nanoui.WindowOptions {
    return .{
        .title = "Zugriff",
        .width = width,
        .height = height,
        .min_width = width,
        .min_height = height,
        .resizable = false,
        .title_bar = .popover,
        .visible = false,
        .theme = theme,
        .on_key = .{ .ctx = ctx, .func = on_key },
        .on_close = .{ .ctx = ctx, .func = on_close },
        .content = .{ .view = view },
    };
}

/// Applies what the show path should not pay for: the panel's behaviour,
/// the dark appearance and the blurred backdrop.
pub fn configure(w: *nanoui.Window) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    const win = w.nswindow;

    // AppKit caches the WindowServer's "prevents activation" tag when the
    // window is made; refresh it, or a show still activates the app and the
    // app in front loses its active window appearance. Private SPI, guarded.
    if (objc.msg(objc.BOOL, win, "respondsToSelector:", .{objc.sel("_setPreventsActivation:")})) {
        objc.msg(void, win, "_setPreventsActivation:", .{objc.YES});
    } else std.log.warn("-[NSWindow _setPreventsActivation:] fehlt; das Panel nimmt den Fokus", .{});

    // A launcher appears and disappears at once.
    objc.msg(void, win, "setAnimationBehavior:", .{@as(objc.NSInteger, 2)}); // NSWindowAnimationBehaviorNone
    // CanJoinAllSpaces | FullScreenAuxiliary | Transient | IgnoresCycle
    const behavior: objc.NSUInteger = (1 << 0) | (1 << 8) | (1 << 3) | (1 << 6);
    objc.msg(void, win, "setCollectionBehavior:", .{behavior});
    objc.msg(void, win, "setHidesOnDeactivate:", .{objc.NO});
    if (objc.msg(objc.BOOL, win, "isKindOfClass:", .{objc.class("NSPanel")})) {
        const level = objc.msg(objc.NSInteger, win, "level", .{});
        objc.msg(void, win, "setFloatingPanel:", .{objc.YES});
        objc.msg(void, win, "setBecomesKeyOnlyIfNeeded:", .{objc.NO});
        objc.msg(void, win, "setWorksWhenModal:", .{objc.YES});
        // `setFloatingPanel:` resets the level to the floating one.
        objc.msg(void, win, "setLevel:", .{level});
    }

    // The theme is dark and stays dark: the blur must not turn light under
    // light text when the system is in light mode.
    if (objc.msg(
        ?objc.Object,
        objc.class("NSAppearance"),
        "appearanceNamed:",
        .{objc.nsString("NSAppearanceNameDarkAqua")},
    )) |dark| {
        objc.msg(void, win, "setAppearance:", .{dark});
    }
    installBackdrop(w);
}

/// The system's blur behind the panel: an NSVisualEffectView under the
/// view nanoui draws into, which presents a translucent frame.
fn installBackdrop(w: *nanoui.Window) void {
    const surface = w.surface orelse return;
    const bounds = objc.msg(objc.CGRect, surface.nsview, "bounds", .{});
    const effect = objc.msg(objc.Object, objc.alloc("NSVisualEffectView"), "initWithFrame:", .{bounds});
    objc.msg(void, effect, "setMaterial:", .{@as(objc.NSInteger, 13)}); // HUDWindow
    objc.msg(void, effect, "setBlendingMode:", .{@as(objc.NSInteger, 0)}); // behind the window
    // The panel never activates the app, and an inactive effect view does not blur.
    objc.msg(void, effect, "setState:", .{@as(objc.NSInteger, 1)}); // active
    surface.attachBackdrop(effect);
    objc.release(effect);
    roundContent(w.nswindow);
}

/// `attachBackdrop` puts a new host view in as the content view. nanoui
/// rounded the old one for the popover; without the same on the host, the
/// blur and the window shadow keep square corners around the rounded frame.
fn roundContent(win: objc.Object) void {
    const content = objc.msg(?objc.Object, win, "contentView", .{}) orelse return;
    objc.msg(void, content, "setWantsLayer:", .{objc.YES});
    const layer = objc.msg(?objc.Object, content, "layer", .{}) orelse return;
    objc.msg(void, layer, "setCornerRadius:", .{corner_radius});
    objc.msg(void, layer, "setMasksToBounds:", .{objc.YES});
    objc.msg(void, win, "invalidateShadow", .{});
}

/// Centres the panel on the screen with the pointer, makes it the key
/// window without activating the app, and draws the palette's current state
/// into it: one frame, on screen together with the panel.
///
/// AppKit orders a window in with the Core Animation transaction it is in:
/// until that is committed, nothing of the panel is on screen. (Checked on
/// macOS 27.2: with the main thread held for 14 s after
/// `makeKeyAndOrderFront:`, a screenshot shows no panel, for a panel shown
/// before and for a new one.) So the frame is drawn after the call, when
/// the panel has the keys and the field its caret, and committed with it.
/// The frame a hidden panel showed last (the emoji grid after the emoji
/// picker) is never seen, and no frame is drawn twice.
///
/// `costly`: the palette's next frame has a lot to make first (the emoji
/// grid's pictures, when none are cached). It is then laid out once before
/// the panel is ordered front. AppKit tells the panel that it has the keys
/// from inside `makeKeyAndOrderFront:`, and nanoui lays the palette out
/// there; when that takes 15 ms, AppKit often takes 10 to 25 ms more
/// before it returns.
pub fn show(w: *nanoui.Window, costly: bool) void {
    const pool = objc.Pool.push();
    defer pool.pop();
    centerOnPointerScreen(w.nswindow);
    if (costly) layOutHidden(w);
    w.show();
    drawShown(w);
}

/// One frame of a hidden panel: nanoui lays it out and presents nothing.
/// What the frame made (pictures, shaped text) is there for the next one.
fn layOutHidden(w: *nanoui.Window) void {
    const s = w.surface orelse return;
    if (w.isVisible()) return;
    s.frame();
}

/// Draws the frame the panel comes on screen with, in the show's
/// transaction, and hands that transaction to the WindowServer at once. It
/// would otherwise wait until the run loop next waits, which in a freshly
/// started UI process is after its whole first turn, and nanoui itself
/// draws only after AppKit reports the panel visible and at the display
/// link's tick after that, about 30 ms later.
///
/// nanoui 0.14.4 draws in a transaction only for a live-resize step
/// (`Surface.resizeInTransaction`), which needs a visible surface and no
/// display link (a layer with a link refuses `nextDrawable`). So the link is
/// dropped for this one frame and the surface counts as visible while it
/// draws. A frame without a link is paced by a timer: for the caret's next
/// blink alone nanoui would build the frame again 8 ms later and present
/// that too. The timer is held back for this frame; with the link back,
/// what the frame asked for (the blink, the emoji pictures still to load,
/// the row under the pointer) is paced as after any other frame.
///
/// The transaction goes out before the link comes back: making a link takes
/// 20 ms in some first shows, and the panel does not wait for that.
fn drawShown(w: *nanoui.Window) void {
    const s = w.surface orelse return;
    if (!w.isVisible() or s.in_frame or s.dead) return;
    // `release` shrank the drawables; `Surface.visible` sizes them again
    // only when it finds the window on screen.
    if (s.released) {
        s.released = false;
        s.renderer.resize(s.size, s.scale);
    }
    const had_link = s.display_link != null;
    s.stopLink();
    // On screen with this transaction; AppKit's occlusion report follows later.
    s.is_visible = true;
    const ticking = s.tick_scheduled;
    s.tick_scheduled = true;
    const hot = s.ctx.hot;
    const drawn = s.resizeInTransaction();
    s.tick_scheduled = ticking;
    const presented = drawn and !s.full_pending;
    if (presented) objc.msg(void, objc.class("CATransaction"), "flush", .{});
    if (had_link) s.startLink();
    if (!presented) {
        // No drawable, or one that could not be presented: the link draws.
        if (!drawn) std.log.warn("Palette nicht gleich gezeichnet; der Display-Link zeichnet sie", .{});
        return s.requestFrame();
    }
    s.updatePacing(CACurrentMediaTime(), s.ctx.hot != hot);
}

extern "c" fn CACurrentMediaTime() f64;

pub fn hide(w: *nanoui.Window) void {
    w.hide();
    release(w);
}

/// Lets go of what a hidden panel does not need: the drawables (five of
/// 4 MB at 640×420 on a Retina screen) and the decoded pictures. nanoui
/// 0.14.4 does this when the window stops being visible, but `Window.hide`
/// marks the surface hidden first, so that path never runs; this runs it as
/// a change from visible. The next show sizes the drawables again.
pub fn release(w: *nanoui.Window) void {
    const surface = w.surface orelse return;
    if (surface.released or w.isVisible()) return;
    surface.is_visible = true;
    surface.occlusionChanged();
}

fn centerOnPointerScreen(win: objc.Object) void {
    const pointer = objc.msg(objc.CGPoint, objc.class("NSEvent"), "mouseLocation", .{});
    const screens = objc.msg(objc.Object, objc.class("NSScreen"), "screens", .{});
    const count = objc.msg(objc.NSUInteger, screens, "count", .{});
    var screen: ?objc.Object = null;
    for (0..count) |i| {
        const s = objc.msg(objc.Object, screens, "objectAtIndex:", .{i});
        const f = objc.msg(objc.CGRect, s, "frame", .{});
        if (pointer.x >= f.origin.x and pointer.x < f.origin.x + f.size.width and
            pointer.y >= f.origin.y and pointer.y < f.origin.y + f.size.height)
        {
            screen = s;
            break;
        }
    }
    const target = screen orelse objc.msg(?objc.Object, objc.class("NSScreen"), "mainScreen", .{}) orelse return;
    const visible = objc.msg(objc.CGRect, target, "visibleFrame", .{});
    const x = visible.origin.x + (visible.size.width - width) / 2;
    const top = visible.origin.y + visible.size.height - (visible.size.height - height) / 2;
    objc.msg(void, win, "setFrameTopLeftPoint:", .{objc.CGPoint{ .x = x, .y = top }});
}
