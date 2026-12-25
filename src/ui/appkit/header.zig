//! The header: the search icon, the chip that names a mode, the search field
//! and the hint at the help. And the keyboard: the field has it all the
//! time, so every key of the palette comes through here.
//!
//! The field is an `NSTextField` with a field editor of our own, which gives
//! the caret, the selection, dead keys and input methods. A key goes
//! through three places, and the first that knows it takes it:
//!
//! 1. `keyEquivalent`: ⎋ and the combinations with ⌘, ⌥ or ⌃. The panel asks
//!    it for key equivalents, and the field editor for every other key.
//! 2. `command`: what the text input makes of a key (`moveDown:`,
//!    `insertNewline:`), so key bindings of the user's work too.
//! 3. The field, which reports the new text (`textChanged`).
//!
//! While an input method composes, all keys are its own.
const std = @import("std");
const Allocator = std.mem.Allocator;
const objc = @import("../../mac/objc.zig");
const theme = @import("../theme.zig");
const texts = @import("../texts.zig");
const palette = @import("../palette.zig");
const help_view = @import("../help_view.zig");
const draw_mod = @import("draw.zig");
const PaletteView = @import("palette_view.zig").PaletteView;
const Key = palette.Key;
const Mods = palette.Mods;
const Canvas = draw_mod.Canvas;
const Point = draw_mod.Point;
const Rect = draw_mod.Rect;
const rect = draw_mod.rect;
const Object = objc.Object;

const log = std.log.scoped(.zugriff);

const width = 640;
const bar_height = theme.header_height;
/// The bar and the line below it.
pub const height = bar_height + 1;
const padding = 16;
const gap = 12;
const icon_side = 18;
const chip_height = 22;
const chip_padding = 8;
const badge_height = 18;
const badge_padding = 6;
const hint_gap = 6;
/// `NSTextFieldCell` starts its text this far inside the field.
const cell_inset = 2;

/// `NSNotFound`: for a text input, "where the caret is".
const at_caret: objc.NSRange = .{ .location = std.math.maxInt(objc.NSInteger), .length = 0 };

const key_escape = 53;
const key_return = 36;
const key_enter = 76;
const key_left = 123;
const key_right = 124;

/// Where the parts are; the field takes what the others leave.
const Layout = struct {
    chip: ?struct { label: []const u8, place: Rect } = null,
    hint: ?struct { place: Rect, badge: Rect, label: Rect } = null,
    field_x: f64,
    field_width: f64,
};

pub const Header = struct {
    owner: *PaletteView,
    view: Object,
    /// `NSTextField`.
    field: Object,
    /// The `NSTextView` that edits it (`fieldEditor`).
    editor: Object,
    /// Over the hint; it is all that takes clicks.
    pointer: draw_mod.Pointer(void) = .{},
    /// The query's generation the field shows; null shows it again.
    shown: ?u64 = null,
    placeholder: []const u8 = "",
    /// Whether the editor has the placeholder too (`syncPlaceholder`).
    placeholder_handed_on: bool = false,
    /// The field is being changed from here, not by the user.
    syncing: bool = false,
    /// The modifiers of the key the text input is working on.
    held: Mods = .{},

    /// In place: the views point at `h`.
    pub fn init(h: *Header, owner: *PaletteView) void {
        const cls = draw_mod.viewClass(Header, "ZugriffHeaderView", &.{
            .{ .name = "controlTextDidChange:", .imp = &didChange, .types = "v@:@" },
            .{ .name = "control:textView:doCommandBySelector:", .imp = &doCommand, .types = "B@:@@:" },
        });
        const view = draw_mod.newView(cls, rect(0, 0, width, height), h);
        const field = newField(owner.style.face(.regular_18).font, owner.style.color(.text));
        h.* = .{ .owner = owner, .view = view, .field = field, .editor = newEditor(h, owner.style.color(.accent)) };
        objc.msg(void, field, "setDelegate:", .{view});
        draw_mod.addSubview(view, field);
        draw_mod.trackPointer(view);
    }

    pub fn deinit(h: *Header) void {
        objc.msg(void, h.field, "setDelegate:", .{@as(?Object, null)});
        if (h.isEditing()) if (h.window()) |w| {
            _ = objc.msg(objc.BOOL, w, "makeFirstResponder:", .{@as(?Object, null)});
        };
        objc.setZig(h.editor, null);
        objc.setZig(h.view, null);
        objc.msg(void, h.field, "removeFromSuperview", .{});
        objc.msg(void, h.view, "removeFromSuperview", .{});
        objc.release(h.editor);
        objc.release(h.field);
        objc.release(h.view);
        h.* = undefined;
    }

    pub fn sync(h: *Header) void {
        const l = h.layout(h.owner.scratch());
        h.placeField(l);
        h.syncField();
        h.syncPlaceholder();
        draw_mod.redraw(h.view);
    }

    /// For a panel that just came to the front: the keyboard goes to the
    /// field, and the field shows the query and its selection again.
    pub fn show(h: *Header) void {
        h.shown = null;
        h.syncField();
    }

    pub fn closed(h: *Header) void {
        h.pointer = .{};
    }

    /// The panel's field editor for the search field; null for another one.
    pub fn fieldEditor(h: *const Header, client: ?Object) ?Object {
        return if (client == h.field) h.editor else null;
    }

    fn window(h: *const Header) ?Object {
        return objc.msg(?Object, h.field, "window", .{});
    }

    /// Whether the field has the keyboard (of its window).
    pub fn isEditing(h: *const Header) bool {
        return objc.msg(?Object, h.field, "currentEditor", .{}) != null;
    }

    fn isComposing(h: *const Header) bool {
        return h.isEditing() and objc.msg(objc.BOOL, h.editor, "hasMarkedText", .{});
    }

    /// Also of text an input method has not finished.
    fn editorIsEmpty(h: *const Header) bool {
        const text = objc.msg(?Object, h.editor, "string", .{}) orelse return true;
        return objc.msg(objc.NSUInteger, text, "length", .{}) == 0;
    }

    // The field.

    fn placeField(h: *Header, l: Layout) void {
        const face = h.owner.style.face(.regular_18);
        // The text's baseline as if its line stood in the middle of the bar.
        const line_top = (bar_height - face.lineHeight()) / 2;
        const baseline = @round(2 * (line_top + face.leading / 2 + face.ascent)) / 2;
        const cell = objc.msg(Object, h.field, "cell", .{});
        const cell_height = @ceil(objc.msg(objc.CGSize, cell, "cellSize", .{}).height);
        const w = l.field_width + 2 * cell_inset;
        draw_mod.setFrame(h.field, rect(l.field_x - cell_inset, line_top, w, cell_height));
        const to_baseline = objc.msg(objc.CGFloat, h.field, "firstBaselineOffsetFromTop", .{});
        const y = @round(2 * (baseline - to_baseline)) / 2;
        draw_mod.setFrame(h.field, rect(l.field_x - cell_inset, y, w, cell_height));
    }

    /// While the field is being edited, its editor draws the placeholder.
    /// AppKit hands a new one on to it only while the editor is empty, and
    /// never one the field has already. So one that came while there was a
    /// text is taken back and set again as soon as that is gone.
    fn syncPlaceholder(h: *Header) void {
        const str = h.owner.p.placeholder;
        const is_new = h.placeholder.ptr != str.ptr or h.placeholder.len != str.len;
        const takes_it = h.isEditing() and h.editorIsEmpty();
        if (!is_new and (h.placeholder_handed_on or !takes_it)) return;
        h.placeholder = str;
        h.placeholder_handed_on = takes_it;
        const set = "setPlaceholderAttributedString:";
        if (!is_new) objc.msg(void, h.field, set, .{@as(?Object, null)});
        const attributes = h.owner.style.attributesOf(.regular_18, .placeholder, .left);
        const text = objc.nsString(str);
        const styled = objc.msg(Object, objc.alloc("NSAttributedString"), "initWithString:attributes:", .{
            text, attributes,
        });
        defer objc.release(styled);
        objc.msg(void, h.field, set, .{styled});
        // While it is being edited, the field does not do this by itself.
        draw_mod.redraw(h.field);
        objc.msg(void, h.field, "setAccessibilityLabel:", .{text});
    }

    /// Takes over the query after the palette changed it by itself.
    fn syncField(h: *Header) void {
        const q = &h.owner.p.query;
        if (h.shown == q.generation) return;
        h.shown = q.generation;
        h.syncing = true;
        defer h.syncing = false;
        const text = q.text();
        objc.msg(void, h.field, "setStringValue:", .{objc.nsString(text)});
        if (q.focused and !h.isEditing()) if (h.window()) |w| {
            _ = objc.msg(objc.BOOL, w, "makeFirstResponder:", .{h.field});
            // The editor starts with the field's placeholder.
            h.placeholder_handed_on = h.isEditing() and h.editorIsEmpty();
        };
        if (!h.isEditing()) return;
        // The input method's text is gone with the old query.
        if (objc.msg(objc.BOOL, h.editor, "hasMarkedText", .{})) {
            objc.msg(void, h.editor, "unmarkText", .{});
            if (objc.msg(?Object, h.editor, "inputContext", .{})) |context|
                objc.msg(void, context, "discardMarkedText", .{});
        }
        objc.msg(void, h.editor, "setString:", .{objc.nsString(text)});
        const range: objc.NSRange = if (q.selection) |s| .{
            .location = objc.utf16Len(text[0..s.start]),
            .length = objc.utf16Len(text[s.start..s.end]),
        } else .{ .location = objc.utf16Len(text) };
        objc.msg(void, h.editor, "setSelectedRange:", .{range});
        objc.msg(void, h.editor, "scrollRangeToVisible:", .{range});
        // ⌘Z would undo edits of a text that is no longer there.
        if (objc.msg(?Object, h.editor, "undoManager", .{})) |undo| objc.msg(void, undo, "removeAllActions", .{});
    }

    /// The user changed the field's text.
    fn textChanged(h: *Header) void {
        if (h.syncing) return;
        const source: struct { Object, bool } = if (h.isEditing()) .{ h.editor, true } else .{ h.field, false };
        const text = if (source[1])
            objc.msg(?Object, source[0], "string", .{})
        else
            objc.msg(?Object, source[0], "stringValue", .{});
        h.owner.p.setUserQuery(objc.fromNSString(text)) catch |e| log.err("Suche: {t}", .{e});
        h.owner.sync();
    }

    /// Before the field changes the preview of a pasted block: the block
    /// goes, the field is empty and the sheet is off the screen. An input
    /// method that starts to compose reports no text that would do that.
    /// False when there is none.
    fn dissolveBlock(h: *Header) bool {
        if (!h.owner.p.dissolveBlock()) return false;
        h.owner.sync();
        return true;
    }

    /// ⌘V: several lines become a block, one line goes in at the caret.
    pub fn paste(h: *Header) void {
        const p = h.owner.p;
        const raw = p.host.clipboard(p.host.ctx, p.gpa) orelse return;
        defer p.gpa.free(raw);
        const action = p.preparePaste(raw) catch |e| return log.err("Einfügen: {t}", .{e});
        switch (action) {
            .none => return,
            .block_set => {},
            .insert_line => |line| {
                defer p.gpa.free(line);
                // Empties the field if the line replaces a block.
                h.syncField();
                h.insert(line);
            },
        }
        h.owner.sync();
    }

    /// Types `str` at the caret, or at the end while the field has none.
    pub fn insert(h: *Header, str: []const u8) void {
        if (h.isEditing())
            return objc.msg(void, h.editor, "insertText:replacementRange:", .{ objc.nsString(str), at_caret });
        h.owner.p.typeAhead(str) catch |e| log.err("Eingabe: {t}", .{e});
        h.owner.sync();
    }

    // Keys.

    /// Hands a key to the palette. False when it is the field's.
    pub fn key(h: *Header, k: Key, m: Mods) bool {
        const taken = h.owner.p.handleKey(k, m) catch |e| failed: {
            log.err("Taste {t}: {t}", .{ k, e });
            break :failed true;
        };
        if (taken) h.owner.sync();
        return taken;
    }

    /// Hands a character with modifiers to the palette, lowercase.
    pub fn char(h: *Header, ch: u21, m: Mods) bool {
        const taken = h.owner.p.handleCharShortcut(ch, m) catch |e| failed: {
            log.err("Kürzel: {t}", .{e});
            break :failed true;
        };
        if (taken) h.owner.sync();
        return taken;
    }

    /// ⎋ with whatever is held, and the combinations. An app that is not
    /// active has no menu to take ⌘C and the like, so they are here.
    pub fn keyEquivalent(h: *Header, event: Object) bool {
        if (h.isComposing()) return false;
        const m = modsOf(event);
        switch (objc.msg(c_ushort, event, "keyCode", .{})) {
            key_escape => return h.key(.escape, m),
            key_return, key_enter => {
                if (std.meta.eql(m, .{})) return false;
                _ = h.key(.enter, m);
                return true;
            },
            key_left => if (m.alt) return h.key(.left, m),
            key_right => if (m.alt) return h.key(.right, m),
            else => {},
        }
        if (!m.cmd and !m.ctrl) return false;
        // With ⌘, `characters` is the Latin letter also on a keyboard
        // without any; with ⌃, it is a control character.
        const chars = objc.fromNSString(if (m.cmd)
            objc.msg(?Object, event, "characters", .{})
        else
            objc.msg(?Object, event, "charactersIgnoringModifiers", .{}));
        if (chars.len != 1) return false;
        const ch = std.ascii.toLower(chars[0]);
        return h.edit(ch, m) or h.char(ch, m);
    }

    /// The combinations an Edit menu has.
    fn edit(h: *Header, ch: u8, m: Mods) bool {
        if (!m.cmd or m.ctrl or m.alt) return false;
        if (ch == 'v' and !m.shift) {
            h.paste();
            return true;
        }
        if (!h.isEditing()) return false;
        const sender: ?Object = null;
        if (ch == 'z') {
            const undo = objc.msg(?Object, h.editor, "undoManager", .{}) orelse return true;
            if (m.shift) objc.msg(void, undo, "redo", .{}) else objc.msg(void, undo, "undo", .{});
            // The field reports what is typed, not what is undone.
            h.textChanged();
            return true;
        }
        if (m.shift) return false;
        switch (ch) {
            'a' => objc.msg(void, h.editor, "selectAll:", .{sender}),
            'c' => objc.msg(void, h.editor, "copy:", .{sender}),
            'x' => objc.msg(void, h.editor, "cut:", .{sender}),
            else => return false,
        }
        return true;
    }

    /// What the text input made of a key. False when the field does it.
    pub fn command(h: *Header, selector: objc.SEL) bool {
        if (h.isComposing()) return false;
        const p = h.owner.p;
        // The keyboard never leaves the field, and ↵ never ends its editing,
        // also with modifiers that mean nothing to the palette.
        const always = [_]struct { objc.SEL, Key, Mods }{
            .{ objc.sel("cancelOperation:"), .escape, h.held },
            .{ objc.sel("insertNewline:"), .enter, h.held },
            .{ objc.sel("insertNewlineIgnoringFieldEditor:"), .enter, h.held },
            .{ objc.sel("insertLineBreak:"), .enter, h.held },
            .{ objc.sel("insertTab:"), .tab, h.held },
            .{ objc.sel("insertBacktab:"), .tab, .{ .shift = true } },
            .{ objc.sel("insertTabIgnoringFieldEditor:"), .tab, h.held },
            .{ objc.sel("moveUp:"), .up, .{} },
            .{ objc.sel("moveDown:"), .down, .{} },
        };
        for (always) |known| if (selector == known[0]) {
            _ = h.key(known[1], known[2]);
            return true;
        };
        // A pasted block goes as a whole, wherever the caret is in its preview.
        const deletes = selector == objc.sel("deleteBackward:") or
            selector == objc.sel("deleteForward:") or
            selector == objc.sel("deleteToBeginningOfLine:");
        if (deletes and p.block != null) return h.key(.backspace, .{});
        if (selector == objc.sel("deleteBackward:"))
            return p.text().len == 0 and p.block == null and h.key(.backspace, .{});
        if (!p.emoji.active()) return false;
        const in_grid = [_]struct { objc.SEL, Key, Mods }{
            .{ objc.sel("moveLeft:"), .left, .{} },
            .{ objc.sel("moveRight:"), .right, .{} },
            .{ objc.sel("moveWordLeft:"), .left, .{ .alt = true } },
            .{ objc.sel("moveWordRight:"), .right, .{ .alt = true } },
        };
        for (in_grid) |known| if (selector == known[0]) return h.key(known[1], known[2]);
        return false;
    }

    // The mouse.

    fn onHint(h: *Header, at: Point) ?void {
        const hint = h.layout(h.owner.scratch()).hint orelse return null;
        return if (draw_mod.contains(hint.place, at)) {} else null;
    }

    pub fn hover(h: *Header, at: ?Point) void {
        if (h.pointer.move(if (at) |point| h.onHint(point) else null)) draw_mod.redraw(h.view);
    }

    pub fn press(h: *Header, event: draw_mod.Press) void {
        h.pointer.press(if (event.secondary) null else h.onHint(event.at));
    }

    pub fn drag(_: *Header, _: draw_mod.Press) void {}

    pub fn release(h: *Header, event: draw_mod.Press) void {
        if (h.pointer.release(h.onHint(event.at)) == null) return;
        help_view.clickHint(h.owner.p);
        h.owner.sync();
    }

    // Drawing.

    fn layout(h: *Header, a: Allocator) Layout {
        const s = &h.owner.style;
        const p = h.owner.p;
        var l: Layout = .{ .field_x = padding + icon_side + gap, .field_width = 0 };
        if (p.headerLabel(a)) |label| {
            const w = s.textWidth(label, .regular_13) + 2 * chip_padding;
            l.chip = .{ .label = label, .place = rect(l.field_x, (bar_height - chip_height) / 2, w, chip_height) };
            l.field_x += w + gap;
        }
        var end: f64 = width - padding;
        if (help_view.showsHint(p)) {
            const label_width = s.textWidth(texts.of(p.lang).help_title, .regular_11);
            const badge_width = s.textWidth(help_view.query, .medium_11) + 2 * badge_padding;
            const x = end - label_width - hint_gap - badge_width;
            const y = (bar_height - badge_height) / 2;
            l.hint = .{
                .place = rect(x, y, end - x, badge_height),
                .badge = rect(x, y, badge_width, badge_height),
                .label = rect(end - label_width, y, label_width, badge_height),
            };
            end = x - gap;
        }
        l.field_width = end - l.field_x;
        return l;
    }

    pub fn draw(h: *Header, dirty: Rect) void {
        const l = h.layout(h.owner.scratch());
        const c: Canvas = .begin(&h.owner.style, h.view);
        c.fill(dirty, .background);
        c.fill(rect(0, 0, width, bar_height), .surface);
        c.fill(rect(0, bar_height, width, 1), .border);
        c.searchIcon(padding, (bar_height - icon_side) / 2, icon_side, .muted);
        if (l.chip) |chip| {
            c.fillRounded(chip.place, 6, .selection_overlay);
            const text = draw_mod.inset(chip.place, chip_padding, 0);
            c.text(chip.label, text, .{ .font = .regular_13, .paint = .accent });
        }
        if (l.hint) |hint| {
            const radius = 5;
            c.fillRounded(hint.badge, radius, .surface);
            c.strokeRounded(hint.badge, radius, .border);
            c.text(help_view.query, hint.badge, .{ .font = .medium_11, .paint = .muted, .alignment = .center });
            c.text(texts.of(h.owner.p.lang).help_title, hint.label, .{
                .font = .regular_11,
                .paint = if (h.pointer.over != null) .muted else .placeholder,
            });
        }
    }
};

fn modsOf(event: Object) Mods {
    const flags = objc.msg(objc.NSUInteger, event, "modifierFlags", .{});
    return .{
        .shift = flags & (1 << 17) != 0,
        .ctrl = flags & (1 << 18) != 0,
        .alt = flags & (1 << 19) != 0,
        .cmd = flags & (1 << 20) != 0,
    };
}

fn newField(font: Object, color: Object) Object {
    const field = objc.msg(Object, objc.alloc("NSTextField"), "initWithFrame:", .{Rect{}});
    objc.msg(void, field, "setBordered:", .{objc.NO});
    objc.msg(void, field, "setBezeled:", .{objc.NO});
    objc.msg(void, field, "setDrawsBackground:", .{objc.NO});
    objc.msg(void, field, "setFocusRingType:", .{@as(objc.NSUInteger, 1)}); // NSFocusRingTypeNone
    objc.msg(void, field, "setEditable:", .{objc.YES});
    objc.msg(void, field, "setSelectable:", .{objc.YES});
    objc.msg(void, field, "setFont:", .{font});
    objc.msg(void, field, "setTextColor:", .{color});
    // The field hands these two on to its editor.
    turnOff(field, "setAllowsWritingTools:", objc.NO);
    turnOff(field, "setAutomaticTextCompletionEnabled:", objc.NO);
    // One line that scrolls sideways.
    const cell = objc.msg(Object, field, "cell", .{});
    objc.msg(void, cell, "setUsesSingleLineMode:", .{objc.YES});
    objc.msg(void, cell, "setWraps:", .{objc.NO});
    objc.msg(void, cell, "setScrollable:", .{objc.YES});
    return field;
}

/// The field editor. Nothing changes or completes what is typed: a query is
/// not prose, and the calculator reads quotes and dashes itself.
fn newEditor(h: *Header, caret: Object) Object {
    const cls = objc.defineClass(.{ .name = "ZugriffFieldEditor", .superclass = "NSTextView", .methods = &.{
        .{ .name = "keyDown:", .imp = &editorKeyDown, .types = "v@:@" },
        .{ .name = "insertText:replacementRange:", .imp = &editorInsert, .types = "v@:@{_NSRange=QQ}" },
        .{
            .name = "setMarkedText:selectedRange:replacementRange:",
            .imp = &editorCompose,
            .types = "v@:@{_NSRange=QQ}{_NSRange=QQ}",
        },
        .{
            .name = "shouldChangeTextInRange:replacementString:",
            .imp = &editorShouldChange,
            .types = "B@:{_NSRange=QQ}@",
        },
        .{ .name = "paste:", .imp = &editorPaste, .types = "v@:@" },
        .{ .name = "pasteAsPlainText:", .imp = &editorPaste, .types = "v@:@" },
        .{ .name = "pasteAsRichText:", .imp = &editorPaste, .types = "v@:@" },
    } });
    const editor = objc.msg(Object, objc.msg(Object, cls, "alloc", .{}), "initWithFrame:", .{Rect{}});
    objc.setZig(editor, h);
    objc.msg(void, editor, "setFieldEditor:", .{objc.YES});
    objc.msg(void, editor, "setRichText:", .{objc.NO});
    objc.msg(void, editor, "setAllowsUndo:", .{objc.YES});
    objc.msg(void, editor, "setInsertionPointColor:", .{caret});
    inline for (.{
        "setContinuousSpellCheckingEnabled:",
        "setGrammarCheckingEnabled:",
        "setAutomaticSpellingCorrectionEnabled:",
        "setAutomaticQuoteSubstitutionEnabled:",
        "setAutomaticDashSubstitutionEnabled:",
        "setAutomaticTextReplacementEnabled:",
        "setAutomaticDataDetectionEnabled:",
        "setAutomaticLinkDetectionEnabled:",
        "setSmartInsertDeleteEnabled:",
    }) |name| turnOff(editor, name, objc.NO);
    // `NSTextInputTraitTypeNo`: no grey text ahead of the caret.
    turnOff(editor, "setInlinePredictionType:", @as(objc.NSInteger, 1));
    turnOff(editor, "setMathExpressionCompletionType:", @as(objc.NSInteger, 1));
    turnOff(editor, "setWritingToolsBehavior:", @as(objc.NSInteger, -1)); // NSWritingToolsBehaviorNone
    return editor;
}

/// Sets a property that not every macOS has.
fn turnOff(target: Object, comptime setter: [:0]const u8, value: anytype) void {
    if (objc.msg(objc.BOOL, target, "respondsToSelector:", .{objc.sel(setter)}))
        objc.msg(void, target, setter, .{value});
}

// The header view is the field's delegate.

fn didChange(self: Object, _: objc.SEL, _: Object) callconv(.c) void {
    if (objc.getZig(Header, self)) |h| h.textChanged();
}

fn doCommand(self: Object, _: objc.SEL, _: Object, _: Object, selector: objc.SEL) callconv(.c) objc.BOOL {
    const h = objc.getZig(Header, self) orelse return false;
    return h.command(selector);
}

// The field editor.

const text_view = "NSTextView";

fn editorKeyDown(self: Object, _: objc.SEL, event: Object) callconv(.c) void {
    if (objc.getZig(Header, self)) |h| {
        // ⌥⎋ and the like never come as a key equivalent.
        if (h.keyEquivalent(event)) return;
        h.held = modsOf(event);
    }
    objc.msgSuper(void, self, objc.class(text_view), "keyDown:", .{event});
    // The key may have closed the panel for good.
    if (objc.getZig(Header, self)) |h| h.held = .{};
}

fn editorInsert(self: Object, _: objc.SEL, text: Object, range: objc.NSRange) callconv(.c) void {
    const replaced = if (objc.getZig(Header, self)) |h| h.dissolveBlock() else false;
    const at = if (replaced) at_caret else range;
    objc.msgSuper(void, self, objc.class(text_view), "insertText:replacementRange:", .{ text, at });
}

fn editorCompose(
    self: Object,
    _: objc.SEL,
    text: Object,
    selected: objc.NSRange,
    range: objc.NSRange,
) callconv(.c) void {
    const replaced = if (objc.getZig(Header, self)) |h| h.dissolveBlock() else false;
    const at = if (replaced) at_caret else range;
    const name = "setMarkedText:selectedRange:replacementRange:";
    objc.msgSuper(void, self, objc.class(text_view), name, .{ text, selected, at });
    // Nothing left to compose: the field has another text than before and
    // does not report it.
    if (objc.getZig(Header, self)) |h| if (!h.isComposing()) h.textChanged();
}

/// ⌘X, ⌥⌫ and other edits of a block's preview drop the block; what they
/// put in its place is the query.
fn editorShouldChange(self: Object, _: objc.SEL, range: objc.NSRange, text: ?Object) callconv(.c) objc.BOOL {
    if (objc.getZig(Header, self)) |h| if (!h.syncing and h.owner.p.block != null) {
        h.owner.p.setQuery(objc.fromNSString(text)) catch |e| log.err("Block: {t}", .{e});
        h.owner.sync();
        return false;
    };
    const name = "shouldChangeTextInRange:replacementString:";
    return objc.msgSuper(objc.BOOL, self, objc.class(text_view), name, .{ range, text });
}

fn editorPaste(self: Object, _: objc.SEL, _: ?Object) callconv(.c) void {
    if (objc.getZig(Header, self)) |h| h.paste();
}
