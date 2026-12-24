//! The palette's colours and sizes.
//!
//! A deliberately fixed warm dark surface: the palette opens over any app.
//! The values come from the warm dark Vicinae theme the Rust version
//! took over. The window is not opaque: AppKit blurs what is behind it and
//! these surfaces paint over that blur with a fixed transparency. Text does
//! not: it owns its contrast.
const std = @import("std");
const theme = @This();

/// An sRGB colour, each part from 0 to 1, not premultiplied.
pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    pub const transparent: Color = .{ .r = 0, .g = 0, .b = 0, .a = 0 };

    /// `0xRRGGBB`, opaque.
    pub fn hex(v: u24) Color {
        return .{
            .r = @as(f32, @floatFromInt((v >> 16) & 0xff)) / 255,
            .g = @as(f32, @floatFromInt((v >> 8) & 0xff)) / 255,
            .b = @as(f32, @floatFromInt(v & 0xff)) / 255,
        };
    }

    /// The colour at `a` times its opacity.
    pub fn alpha(c: Color, a: f32) Color {
        return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a * a };
    }
};

pub const header_height: f32 = 62;
pub const footer_height: f32 = 36;
pub const row_height: f32 = 44;
/// Edge length of the icon or monogram tile at the start of a row.
pub const row_icon_size: f32 = 26;

fn rgba(v: u32) Color {
    return Color.hex(@intCast(v >> 8)).alpha(@as(f32, @floatFromInt(v & 0xff)) / 255);
}

/// #101116 at 62 %: the warm base stays dark, the blur shows through as
/// movement and colour rather than as a readable picture.
pub const background = rgba(0x1011169e);
/// A light wash instead of a second dark surface.
pub const surface = rgba(0xffffff0d);
pub const border = rgba(0xffffff1a);
pub const text = Color.hex(0xece7df);
pub const muted = Color.hex(0xb8afa6);
pub const placeholder = Color.hex(0x7c7480);
pub const accent = Color.hex(0xf0b35a);
pub const selection = rgba(0xffffff17);
/// Costly or blocked states, always paired with words.
pub const warning = Color.hex(0xee8b6f);
pub const selection_overlay = rgba(0xf0b35a2e);
pub const accent_border = accent.alpha(0.3);

/// Dark tints for the letter tile that stands in for an application icon.
pub const monogram_tints = [_]Color{
    .hex(0x2a2d39), .hex(0x342c26), .hex(0x2b322c), .hex(0x33283a),
    .hex(0x2c313b), .hex(0x3a2f2b), .hex(0x27323a), .hex(0x35322a),
};

test "surfaces let the backdrop through and text stays opaque" {
    for ([_]Color{ background, surface, border, selection }) |c| {
        try std.testing.expect(c.a < 1 and c.a > 0);
    }
    for ([_]Color{ text, muted, placeholder, accent, warning }) |c| {
        try std.testing.expectEqual(@as(f32, 1), c.a);
    }
}

test "a colour reads its bytes and keeps them at another opacity" {
    const c = Color.hex(0xff8000);
    try std.testing.expectEqual(Color{ .r = 1, .g = 128.0 / 255.0, .b = 0 }, c);
    try std.testing.expectEqual(Color{ .r = 1, .g = 128.0 / 255.0, .b = 0, .a = 0.25 }, c.alpha(0.5).alpha(0.5));
}

// nanoui: the same colours for the views it still draws. From here to the
// end everything goes with it.

const ui = @import("nanoui").ui;

/// `c` as nanoui takes it.
pub fn nanouiColor(c: Color) ui.Color {
    return .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
}

/// The palette's colours by the same names, as nanoui takes them.
pub const nanoui_colors = struct {
    pub const background = nanouiColor(theme.background);
    pub const surface = nanouiColor(theme.surface);
    pub const border = nanouiColor(theme.border);
    pub const text = nanouiColor(theme.text);
    pub const muted = nanouiColor(theme.muted);
    pub const placeholder = nanouiColor(theme.placeholder);
    pub const accent = nanouiColor(theme.accent);
    pub const selection = nanouiColor(theme.selection);
    pub const selection_overlay = nanouiColor(theme.selection_overlay);
    pub const accent_border = nanouiColor(theme.accent_border);
};

/// The window's theme: nanoui's widgets in these colours, and a clear
/// root, so the palette's own background is the only one over the blur.
pub const window: ui.Theme = blk: {
    var t = ui.Theme.dark_theme;
    t.background = nanouiColor(Color.transparent);
    t.surface = nanoui_colors.surface;
    t.surface_hover = nanoui_colors.selection;
    t.text = nanoui_colors.text;
    t.muted = nanoui_colors.muted;
    t.border = nanoui_colors.border;
    t.accent = nanoui_colors.accent;
    t.accent_text = nanouiColor(Color.hex(0x101116));
    break :blk t;
};
