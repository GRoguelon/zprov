//! The Windows console calls zprov needs and std does not provide: the
//! window width and a Ctrl-C handler.
const std = @import("std");
const builtin = @import("builtin");

const is_windows = builtin.os.tag == .windows;

const Coord = extern struct { x: i16, y: i16 };
const SmallRect = extern struct { left: i16, top: i16, right: i16, bottom: i16 };
const ScreenBufferInfo = extern struct {
    size: Coord,
    cursor: Coord,
    attributes: u16,
    window: SmallRect,
    max_window: Coord,
};

const kernel32 = if (is_windows) struct {
    extern "kernel32" fn GetConsoleScreenBufferInfo(console: std.os.windows.HANDLE, info: *ScreenBufferInfo) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const CtrlHandler, add: c_int) callconv(.winapi) c_int;
} else struct {};

/// Called on the console's control events; returns non-zero when handled
/// (otherwise the next handler runs, by default ending the process).
pub const CtrlHandler = fn (event: u32) callconv(.winapi) c_int;

pub const ctrl_c_event: u32 = 0;
pub const ctrl_break_event: u32 = 1;

/// Columns of the console window behind `handle`, or null when it is not
/// a console.
pub fn width(handle: std.Io.File.Handle) ?usize {
    if (!is_windows) return null;
    var info: ScreenBufferInfo = undefined;
    if (kernel32.GetConsoleScreenBufferInfo(handle, &info) == 0) return null;
    const columns = @as(i32, info.window.right) - info.window.left + 1;
    return if (columns > 0) @intCast(columns) else null;
}

/// Add or remove a console control handler.
pub fn setCtrlHandler(handler: *const CtrlHandler, add: bool) void {
    if (!is_windows) return;
    _ = kernel32.SetConsoleCtrlHandler(handler, @intFromBool(add));
}
