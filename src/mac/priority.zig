//! Gives the main thread the quality of service of an app's main thread.
//!
//! An app that LaunchServices starts runs its main thread at user-interactive.
//! A process that launchd starts gets the default class instead (priority 31
//! in `ps -M`), the same as a compiler or any other job from a terminal. On a
//! busy Mac the hot key, the shows and every frame of the palette then wait
//! for their turn behind that work. Raised, the main thread of a launch agent
//! runs at 37 (macOS 27.2). Threads it starts keep the default class, so the
//! app scan, the icons and the preferences do not compete with the palette.
//!
//! Measured on an M2 Max with 24 busy loops at the default class on its 12
//! cores (median of 32, from the show command until the panel has the keys):
//! a show that makes the window again 25 → 15 ms, a show of the loaded window
//! 4.3 → 2.1 ms. Without load both stay as they were. Raising the socket
//! listener as well changed nothing measurable, so it keeps the default.
const std = @import("std");

const log = std.log.scoped(.zugriff);

/// Raises the calling thread to user-interactive; `what` names it in the log.
pub fn interactive(what: []const u8) void {
    const rc = std.c.pthread_set_qos_class_self_np(.USER_INTERACTIVE, 0);
    if (rc != 0) log.warn("{s}: Priorität nicht erhöht (Fehler {d})", .{ what, rc });
}

fn currentClass() std.c.qos_class_t {
    var class: std.c.qos_class_t = .UNSPECIFIED;
    var relative: c_int = 0;
    if (std.c.pthread_get_qos_class_np(std.c.pthread_self(), &class, &relative) != 0) return .UNSPECIFIED;
    return class;
}

const testing = std.testing;

/// For the test: what a raised thread and a thread it starts run at.
const Probe = struct {
    raised: std.c.qos_class_t = .UNSPECIFIED,
    child: std.c.qos_class_t = .UNSPECIFIED,
    failed: bool = false,

    fn raise(p: *Probe) void {
        interactive("Test");
        p.raised = currentClass();
        const t = std.Thread.spawn(.{}, record, .{&p.child}) catch {
            p.failed = true;
            return;
        };
        t.join();
    }

    fn record(out: *std.c.qos_class_t) void {
        out.* = currentClass();
    }
};

// On threads of their own: the test runner's main thread stays as it is.
test "interactive raises the calling thread, not the threads it starts" {
    var probe: Probe = .{};
    const t = try std.Thread.spawn(.{}, Probe.raise, .{&probe});
    t.join();
    try testing.expect(!probe.failed);
    try testing.expectEqual(std.c.qos_class_t.USER_INTERACTIVE, probe.raised);
    try testing.expect(probe.child != .USER_INTERACTIVE);
}
