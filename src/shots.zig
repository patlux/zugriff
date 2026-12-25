//! The palette's states as pictures, rendered offscreen (`zig build shots`):
//! the app list, the calculator, a sheet, the history, the emoji grid and
//! the help, in German (`de/`) and in English (`en/`).
//! There is no window, so the search field shows no caret. The app list holds
//! apps every Mac has, with the icons AppKit draws for them; the icon cache
//! stays untouched.
const std = @import("std");
const core = @import("core.zig");
const palette_mod = @import("ui/palette.zig");
const Palette = palette_mod.Palette;
const PaletteView = @import("ui/appkit/palette_view.zig").PaletteView;
const Picture = @import("ui/appkit/offscreen.zig").Picture;
const App = @import("mac/app.zig").App;
const icons = @import("mac/icons.zig");

const Host = struct {
    clipboard: []const u8 = "",
    now: i64 = 1_000_000,

    fn emit(_: *anyopaque, _: palette_mod.Event) void {}
    fn readClipboard(ctx: *anyopaque, gpa: std.mem.Allocator) ?[]u8 {
        const h: *Host = @ptrCast(@alignCast(ctx));
        return gpa.dupe(u8, h.clipboard) catch null;
    }
    fn nowMs(ctx: *anyopaque) i64 {
        const h: *Host = @ptrCast(@alignCast(ctx));
        return h.now;
    }
    fn beep(_: *anyopaque) void {}
};

const SampleApp = struct { title: []const u8, path: []const u8 };

/// Apps that come with macOS, sorted by name as the scan sorts them.
const sample_apps = [_]SampleApp{
    .{ .title = "Calculator", .path = "/System/Applications/Calculator.app" },
    .{ .title = "Calendar", .path = "/System/Applications/Calendar.app" },
    .{ .title = "Finder", .path = "/System/Library/CoreServices/Finder.app" },
    .{ .title = "Mail", .path = "/System/Applications/Mail.app" },
    .{ .title = "Maps", .path = "/System/Applications/Maps.app" },
    .{ .title = "Music", .path = "/System/Applications/Music.app" },
    .{ .title = "Notes", .path = "/System/Applications/Notes.app" },
    .{ .title = "Photos", .path = "/System/Applications/Photos.app" },
    .{ .title = "Safari", .path = "/Applications/Safari.app" },
    .{ .title = "Shortcuts", .path = "/System/Applications/Shortcuts.app" },
    .{ .title = "System Settings", .path = "/System/Applications/System Settings.app" },
    .{ .title = "Terminal", .path = "/System/Applications/Utilities/Terminal.app" },
};

/// The app's icon as AppKit draws it, kept in memory. An app this Mac lacks
/// keeps its monogram tile.
fn appIcon(a: std.mem.Allocator, io: std.Io, app: []const u8) ?core.Icon {
    std.Io.Dir.cwd().access(io, app, .{}) catch return null;
    const png = icons.renderPng(a, io, app) catch return null;
    return .{ .path = app, .png = png };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const out_dir = if (args.len > 1) args[1] else "zig-out/shots";
    try std.Io.Dir.cwd().createDirPath(io, out_dir);
    const app: *App = try .create(gpa, .prohibited);
    defer app.destroy();

    var items: [sample_apps.len]core.Item = undefined;
    for (sample_apps, &items) |sample, *it| it.* = .{
        .title = sample.title,
        .subtitle = std.Io.Dir.path.dirname(sample.path) orelse "/",
        .icon = appIcon(init.arena.allocator(), io, sample.path),
        .action = .{ .launch_application = sample.path },
    };

    const languages = [_]struct { core.Language, []const Shot }{ .{ .de, &shots_de }, .{ .en, &shots_en } };
    for (languages) |language| {
        const dir = try init.arena.allocator().print("{s}/{s}", .{ out_dir, language[0].code() });
        try std.Io.Dir.cwd().createDirPath(io, dir);
        for (language[1]) |shot| try render(gpa, io, init.environ_map.get("HOME"), &items, language[0], dir, shot);
    }
}

/// Renders one state of the palette to `dir/<name>.png`.
fn render(
    gpa: std.mem.Allocator,
    io: std.Io,
    home: ?[]const u8,
    items: []const core.Item,
    lang: core.Language,
    dir: []const u8,
    shot: Shot,
) !void {
    var host: Host = .{};
    var p: Palette = .init(gpa, io, home, .both(lang), .{
        .ctx = &host,
        .emit = Host.emit,
        .clipboard = Host.readClipboard,
        .now_ms = Host.nowMs,
        .beep = Host.beep,
    });
    defer p.deinit();
    // Pictures do not depend on how busy the machine is.
    p.calc.budget_ns = 5 * std.time.ns_per_s;
    _ = try p.setCatalog(items);
    const view: *PaletteView = try .create(gpa, &p);
    defer view.destroy();
    for (shot.steps) |step| switch (step) {
        .type => |str| view.header.insert(str),
        .paste => |str| {
            host.clipboard = str;
            view.header.paste();
        },
        .key => |k| _ = view.header.key(k, .{}),
        .emoji => try p.showEmoji(),
        .help_tip => p.setHelpSeen(false),
    };
    view.sync();
    var picture: Picture = try .of(view);
    defer picture.deinit();
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.mem.print(&buf, "{s}/{s}.png", .{ dir, shot.name });
    try picture.write(gpa, io, path);
    std.debug.print("{s}\n", .{path});
}

const Shot = struct { name: []const u8, steps: []const Step };

const shots_de = [_]Shot{
    .{ .name = "01-apps", .steps = &.{} },
    .{ .name = "02-search", .steps = &.{.{ .type = "s" }} },
    .{ .name = "03-calc", .steps = &.{.{ .type = "(1.299 + 89,90) × 3" }} },
    .{ .name = "04-calc-pasted", .steps = &.{.{ .paste = "Netto 1.299,00 € zzgl. 19 % MwSt." }} },
    .{ .name = "05-calc-units", .steps = &.{.{ .type = "2,4 GB in MB" }} },
    .{ .name = "06-calc-unfinished", .steps = &.{.{ .type = "(1.299 + 89,90) ×" }} },
    .{
        .name = "07-sheet",
        .steps = &.{.{ .paste = "Hotel 3 × 129,00\nBahn 2 × 89,90\nEssen 146,35\n" ++
            "Taxi 38,50 − 10 %\nTrinkgeld" }},
    },
    .{ .name = "08-emoji", .steps = &.{.emoji} },
    .{ .name = "09-emoji-search", .steps = &.{ .emoji, .{ .type = "daumen" } } },
    .{
        .name = "10-emoji-tones",
        .steps = &.{ .emoji, .{ .type = "daumen hoch" }, .{ .key = .tab } },
    },
    .{ .name = "11-empty", .steps = &.{.{ .type = "xylofon" }} },
    .{ .name = "12-direct", .steps = &.{.{ .type = "https://example.com" }} },
    .{ .name = "13-help", .steps = &.{ .{ .type = "?" }, down, down, down } },
    .{ .name = "14-help-word", .steps = &.{.{ .type = "hilfe" }} },
    .{ .name = "15-help-tried", .steps = &.{ .{ .type = "?" }, down, down, down, .{ .key = .enter } } },
    .{ .name = "16-help-tip", .steps = &.{.help_tip} },
};

const shots_en = [_]Shot{
    .{ .name = "01-apps", .steps = &.{} },
    .{ .name = "02-search", .steps = &.{.{ .type = "s" }} },
    .{ .name = "03-calc", .steps = &.{.{ .type = "(1,299 + 89.90) × 3" }} },
    .{ .name = "04-calc-pasted", .steps = &.{.{ .paste = "Net $1,299.00 plus 19% sales tax" }} },
    .{ .name = "05-calc-units", .steps = &.{.{ .type = "2.4 GB in MB" }} },
    .{ .name = "06-calc-unfinished", .steps = &.{.{ .type = "(1,299 + 89.90) ×" }} },
    .{
        .name = "07-sheet",
        .steps = &.{.{ .paste = "Hotel 3 × 129.00\nTrain 2 × 89.90\nDinner 146.35\n" ++
            "Taxi 38.50 − 10%\nTip" }},
    },
    .{ .name = "08-emoji", .steps = &.{.emoji} },
    .{ .name = "09-emoji-search", .steps = &.{ .emoji, .{ .type = "thumbs" } } },
    .{
        .name = "10-emoji-tones",
        .steps = &.{ .emoji, .{ .type = "thumbs up" }, .{ .key = .tab } },
    },
    .{ .name = "11-empty", .steps = &.{.{ .type = "xylophone" }} },
    .{ .name = "12-direct", .steps = &.{.{ .type = "https://example.com" }} },
    .{ .name = "13-help", .steps = &.{ .{ .type = "?" }, down, down, down } },
    .{ .name = "14-help-word", .steps = &.{.{ .type = "help" }} },
    .{ .name = "15-help-tried", .steps = &.{ .{ .type = "?" }, down, down, down, .{ .key = .enter } } },
    .{ .name = "16-help-tip", .steps = &.{.help_tip} },
};

const Step = union(enum) {
    type: []const u8,
    paste: []const u8,
    key: palette_mod.Key,
    emoji,
    /// The help was never opened: the footer tip shows.
    help_tip,
};

const down: Step = .{ .key = .down };
