//! Ctrl-C while `apply` changes the machine.
//!
//! Outside a step, Ctrl-C keeps its default effect: zprov stops at once,
//! which is safe since nothing is being changed. While a step is applied,
//! the first Ctrl-C is only recorded: the terminal also sends it to the
//! step's command, which stops on its own, and a file being written is
//! finished rather than cut off. `apply` then stops before the next step.
//! A second Ctrl-C stops zprov at once, for a command that ignores the
//! first.
//!
//! On Windows a console control handler does the same: the console also
//! sends Ctrl-C to the step's command.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const console = @import("console.zig");

const signals = switch (builtin.os.tag) {
    .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => true,
    else => false,
};
const windows = builtin.os.tag == .windows;

var requested_flag: std.atomic.Value(bool) = .init(false);
var previous: posix.Sigaction = undefined;
var installed: bool = false;
/// stdout shows the live status line: clear it before stopping on the
/// second Ctrl-C.
pub var clear_line_on_abort: bool = false;

/// Catch Ctrl-C until `endStep`.
pub fn beginStep() void {
    if (installed) return;
    if (windows) {
        console.setCtrlHandler(&handleWindows, true);
        installed = true;
        return;
    }
    if (!signals) return;
    const act: posix.Sigaction = .{
        .handler = .{ .handler = handle },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    posix.sigaction(.INT, &act, &previous);
    installed = true;
}

/// Restore the default effect of Ctrl-C.
pub fn endStep() void {
    if (!installed) return;
    if (windows) console.setCtrlHandler(&handleWindows, false) else posix.sigaction(.INT, &previous, null);
    installed = false;
}

/// Whether Ctrl-C was pressed during a step.
pub fn requested() bool {
    return requested_flag.load(.acquire);
}

fn handle(_: posix.SIG) callconv(.c) void {
    if (requested_flag.swap(true, .acq_rel)) {
        // The second Ctrl-C: stop now, with the default effect. write(2)
        // is safe in a signal handler; the buffered writer is not.
        if (clear_line_on_abort) {
            const clear = "\r\x1b[2K";
            _ = posix.system.write(posix.STDOUT_FILENO, clear, clear.len);
        }
        posix.sigaction(.INT, &previous, null);
        posix.raise(.INT) catch {};
    }
}

/// The first Ctrl-C (or Ctrl-Break) is handled; the second goes on to the
/// default handler, which ends zprov.
fn handleWindows(event: u32) callconv(.winapi) c_int {
    if (event != console.ctrl_c_event and event != console.ctrl_break_event) return 0;
    return @intFromBool(!requested_flag.swap(true, .acq_rel));
}

/// Record a Ctrl-C, as the handler does (for tests).
pub fn request() void {
    requested_flag.store(true, .release);
}

/// Forget an earlier Ctrl-C (for tests).
pub fn reset() void {
    requested_flag.store(false, .release);
}

const testing = std.testing;

test "Ctrl-C during a step is recorded, not fatal" {
    if (!signals) return error.SkipZigTest;
    reset();
    defer reset();
    beginStep();
    try posix.raise(.INT);
    endStep();
    try testing.expect(requested());
}

test "a command keeps running when zprov gets Ctrl-C" {
    if (!signals) return error.SkipZigTest;
    const system = @import("system.zig");
    reset();
    defer reset();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("PATH", "/usr/bin:/bin");
    var real: system.RealSystem = .{ .io = testing.io, .environ = &environ, .gpa = a };
    beginStep();
    // The child interrupts its parent (this test), then finishes normally:
    // reading its output survives the signal.
    const res = try real.system().shell(a, .sh, "kill -INT $PPID; sleep 0.2; echo finished", .{});
    try testing.expect(requested());
    try testing.expectEqualStrings("finished\n", res.stdout);

    // The same while watched, as with the live status line.
    reset();
    const Nop = struct {
        fn tick(_: *anyopaque) void {}
        fn output(_: *anyopaque, _: []const u8, _: []const u8) void {}
    };
    var dummy: u8 = 0;
    const watched = try real.system().shell(a, .sh, "echo started; kill -INT $PPID; sleep 0.2; echo finished", .{
        .watch = .{ .ctx = &dummy, .tickFn = Nop.tick, .outputFn = Nop.output },
    });
    endStep();
    try testing.expect(requested());
    try testing.expectEqualStrings("started\nfinished\n", watched.stdout);
}
