const std = @import("std");

/// The one place the version is written.
const version = @import("build.zig.zon").version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const exe = b.addExecutable(.{ .name = "zugriff", .root_module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    exe.root_module.addOptions("build_options", options);
    linkFrameworks(exe.root_module);
    dropUnusedDylibs(exe);
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run Zugriff (GUI test host only; see AGENTS.md)").dependOn(&run.step);

    // Core, platform helpers and the palette, driven and drawn offscreen
    // (`ui/appkit/offscreen.zig`): nothing on screen, no hot key, no key
    // events to other apps.
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    tests.root_module.addOptions("build_options", options);
    linkFrameworks(tests.root_module);
    dropUnusedDylibs(tests);
    const test_step = b.step("test", "Run the tests (offscreen, nothing on screen)");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // The palette's states as pictures, rendered offscreen.
    const shots = b.addExecutable(.{ .name = "shots", .root_module = b.createModule(.{
        .root_source_file = b.path("src/shots.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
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

/// AppKit and what lies below it for the palette, Carbon for the hot keys
/// and the secure-input check, ApplicationServices for the Accessibility
/// check, and the Objective-C runtime (`mac/objc.zig`).
fn linkFrameworks(m: *std.Build.Module) void {
    for ([_][]const u8{
        "AppKit",         "Foundation", "QuartzCore", "CoreGraphics", "CoreText",
        "CoreFoundation", "IOSurface",  "Metal",      "Carbon",       "ApplicationServices",
    }) |framework| m.linkFramework(framework, .{});
    m.linkSystemLibrary("objc", .{});
}

/// Drops each framework no symbol is imported from. QuartzCore, reached only
/// through the Objective-C runtime (`CATransaction`), comes with AppKit.
fn dropUnusedDylibs(c: *std.Build.Step.Compile) void {
    c.dead_strip_dylibs = true;
}
