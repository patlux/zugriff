const std = @import("std");

const manifest = @import("build.zig.zon");

/// The one place the version is written.
const version = manifest.version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const nanoui = nanouiModule(b, target, optimize);

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const exe = b.addExecutable(.{ .name = "zugriff", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "nanoui", .module = nanoui }},
    }) });
    exe.root_module.addOptions("build_options", options);
    linkFrameworks(exe.root_module);
    dropUnusedDylibs(exe);
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run Zugriff (GUI test host only; see AGENTS.md)").dependOn(&run.step);

    // Core, platform helpers and the palette, rendered offscreen with
    // ui.Tester: no window, no hotkey, no key events to other apps.
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "nanoui", .module = nanoui }},
    }) });
    tests.root_module.addOptions("build_options", options);
    linkFrameworks(tests.root_module);
    dropUnusedDylibs(tests);
    const test_step = b.step("test", "Run the tests (offscreen, no window)");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // The palette's states as pictures, rendered offscreen.
    const shots = b.addExecutable(.{ .name = "shots", .root_module = b.createModule(.{
        .root_source_file = b.path("src/shots.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "nanoui", .module = nanoui }},
    }) });
    shots.root_module.addOptions("build_options", options);
    linkFrameworks(shots.root_module);
    dropUnusedDylibs(shots);
    const shoot = b.addRunArtifact(shots);
    shoot.has_side_effects = true;
    const pictures = shoot.addOutputDirectoryArg2("shots", .{});
    const install_shots = b.addInstallDirectory(.{
        .source_dir = pictures,
        .install_dir = .prefix,
        .install_subdir = "shots",
    });
    b.step("shots", "Render the palette's states to zig-out/shots (offscreen)").dependOn(&install_shots.step);
}

/// nanoui's sources as one module of our binaries, with the frameworks its
/// own `build.zig` links.
///
/// nanoui 0.14.4's module (`dependency.module("nanoui")`) is two: the app
/// compiles the parts it calls, and a static library `libnanoui-rt.a`,
/// compiled from the same sources, makes the app, the windows and the
/// frames. Both hold their own copy of nanoui's globals. A surface is
/// listed in the library's copy; a frame the app asks for (`Window.redraw`,
/// `Surface.resizeInTransaction`) runs in the app's copy and queues its
/// ticks and wakes there, where they find no surface and are dropped. The
/// surface then waits for them for ever: the frame never comes, the checks
/// on the display link stop, and a closed window's surface (20 KB) is never
/// freed. One copy has neither problem, and the binary is smaller.
///
/// `in_rt` is the option nanoui's build sets for its library: its code then
/// calls itself instead of the library. After a nanoui update, check its
/// `build.zig` for new options and frameworks.
fn nanouiModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) *std.Build.Module {
    const dependency = b.dependency("nanoui", .{ .target = target, .optimize = optimize });
    const options = b.addOptions();
    options.addOption(bool, "portable", false);
    options.addOption(bool, "in_rt", true);
    options.addOption([]const u8, "version", nanoui_version);
    const m = b.createModule(.{
        .root_source_file = dependency.path("src/nanoui.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    m.addOptions("build_options", options);
    for ([_][]const u8{
        "AppKit",     "WebKit",  "Metal",                  "QuartzCore", "CoreText", "CoreGraphics", "CoreFoundation",
        "Foundation", "ImageIO", "UniformTypeIdentifiers", "CoreVideo",
    }) |framework| m.linkFramework(framework, .{});
    m.linkSystemLibrary("objc", .{});
    return m;
}

/// The pinned nanoui's version, from its package hash (`nanoui-0.14.4-…`).
const nanoui_version = blk: {
    const hash = manifest.dependencies.nanoui.hash;
    var parts = std.mem.splitScalar(u8, hash, '-');
    _ = parts.next();
    break :blk parts.next().?;
};

/// Carbon for the hot keys and the secure-input check, ApplicationServices
/// for the Accessibility check and the synthetic ⌘V. nanoui links AppKit.
fn linkFrameworks(m: *std.Build.Module) void {
    m.linkFramework("Carbon", .{});
    m.linkFramework("ApplicationServices", .{});
}

/// nanoui links every framework it can use, WebKit for its web view among
/// them. The palette has no web view, and WebKit alone makes dyld load 35
/// more images at every start (JavaScriptCore, WebCore, …). Drop each
/// framework no symbol is imported from; the ones nanoui reaches only
/// through the Objective-C runtime (Foundation, UniformTypeIdentifiers)
/// come with AppKit anyway.
fn dropUnusedDylibs(c: *std.Build.Step.Compile) void {
    c.dead_strip_dylibs = true;
}
