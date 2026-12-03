//! The live status line of a running step during `apply` on a terminal
//! (docs/SPEC.md §1.6):
//!
//!     3 ⠹ apps  install slack, zed (cask)  ==> Downloading Slack-4.41.dmg
//!
//! The spinner turns while the step's command runs, and the end of the line
//! shows the last line the command printed. When the step ends the line is
//! cleared and the caller prints the result in its place.
//!
//! Spinner ticks only rewrite the spinner character (saving and restoring
//! the cursor), so a prompt another program writes to the terminal, such as
//! sudo's `Password:` from within `brew install`, stays visible. The whole
//! line is redrawn only when the command prints something new.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const style = @import("style.zig");
const Style = style.Style;
const system = @import("system.zig");
const secrets = @import("secrets.zig");

const frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

pub const Progress = struct {
    w: *Io.Writer,
    st: Style = .plain,
    /// Terminal columns; the line is cut to fit so it never wraps.
    width: usize = 80,
    masker: ?*const secrets.Resolver = null,

    active: bool = false,
    n: usize = 0,
    id: []const u8 = "",
    summary: []const u8 = "",
    frame: usize = 0,
    /// Column (0-based) of the spinner on the line.
    spinner_col: usize = 0,
    /// The last line of the command's output, cleaned up.
    tail_buf: [512]u8 = undefined,
    tail_len: usize = 0,
    /// How much of each stream was already seen.
    seen: [2]usize = .{ 0, 0 },

    /// Show step `n` as running.
    pub fn begin(p: *Progress, n: usize, id: []const u8, summary: []const u8) void {
        p.* = .{ .w = p.w, .st = p.st, .width = p.width, .masker = p.masker, .active = true, .n = n, .id = id, .summary = summary };
        p.draw();
    }

    /// Clear the line; the caller then prints the step's result.
    pub fn end(p: *Progress) void {
        if (!p.active) return;
        p.active = false;
        p.clear();
    }

    /// Hide the line while another program uses the terminal (`sudo -v`).
    pub fn pause(p: *Progress) void {
        if (p.active) p.clear();
    }

    pub fn @"resume"(p: *Progress) void {
        if (p.active) p.draw();
    }

    /// The hooks `System.run` calls while a command runs.
    pub fn watch(p: *Progress) system.Watch {
        return .{ .ctx = p, .tickFn = tickHook, .outputFn = outputHook };
    }

    fn tickHook(ctx: *anyopaque) void {
        const p: *Progress = @ptrCast(@alignCast(ctx));
        p.tick();
    }

    fn outputHook(ctx: *anyopaque, stdout: []const u8, stderr: []const u8) void {
        const p: *Progress = @ptrCast(@alignCast(ctx));
        p.output(stdout, stderr);
    }

    /// Advance the spinner in place.
    pub fn tick(p: *Progress) void {
        if (!p.active) return;
        p.frame +%= 1;
        // Save the cursor, go to the spinner, write it, restore the cursor.
        p.w.print("\x1b7\r\x1b[{d}C{f}\x1b8", .{ p.spinner_col, p.st.paint(.unknown, frames[p.frame % frames.len]) }) catch {};
        p.w.flush() catch {};
    }

    /// The command's output so far; redraw if its last line changed.
    pub fn output(p: *Progress, stdout: []const u8, stderr: []const u8) void {
        if (!p.active) return;
        // Show whichever stream printed most recently.
        const streams = [2][]const u8{ stdout, stderr };
        var latest: ?[]const u8 = null;
        for (streams, &p.seen) |s, *seen| {
            if (s.len > seen.*) latest = s;
            seen.* = s.len;
        }
        const text = latest orelse return;
        var buf: [512]u8 = undefined;
        const line = lastLine(text, &buf);
        if (line.len == 0 or std.mem.eql(u8, line, p.tail_buf[0..p.tail_len])) return;
        @memcpy(p.tail_buf[0..line.len], line);
        p.tail_len = line.len;
        p.draw();
    }

    fn clear(p: *Progress) void {
        p.w.writeAll("\r\x1b[2K") catch {};
        p.w.flush() catch {};
    }

    fn draw(p: *Progress) void {
        p.drawLine() catch {};
        p.w.flush() catch {};
    }

    fn drawLine(p: *Progress) Io.Writer.Error!void {
        const w = p.w;
        try w.writeAll("\r\x1b[2K");
        var num: [24]u8 = undefined;
        const number = std.fmt.bufPrint(&num, "  {d:>3} ", .{p.n}) catch unreachable;
        p.spinner_col = number.len;
        // Keep one column free so the line never wraps.
        var room: usize = p.width -| 1;
        room -= try p.part(w, .dim, number, room);
        room -= try p.part(w, .unknown, frames[p.frame % frames.len], room);
        room -= try p.part(w, null, " ", room);
        room -= try p.part(w, null, p.id, room);
        var masked: [512]u8 = undefined;
        if (p.summary.len > 0) {
            room -= try p.part(w, null, "  ", room);
            room -= try p.part(w, null, mask(p.masker, p.summary, &masked), room);
        }
        if (p.tail_len > 0) {
            room -= try p.part(w, null, "  ", room);
            _ = try p.part(w, .dim, mask(p.masker, p.tail_buf[0..p.tail_len], &masked), room);
        }
    }

    /// Write as much of `text` as fits in `room` columns; returns the
    /// columns used.
    fn part(p: *Progress, w: *Io.Writer, role: ?style.Role, text: []const u8, room: usize) Io.Writer.Error!usize {
        const fit = fitColumns(text, room);
        if (fit.len == 0) return 0;
        if (role) |r| try p.st.start(w, r);
        try w.writeAll(fit);
        if (role != null) try p.st.end(w);
        return columns(fit);
    }
};

/// `text` with secret values masked, in `buf` (cut if it does not fit).
fn mask(masker: ?*const secrets.Resolver, text: []const u8, buf: []u8) []const u8 {
    if (masker == null) return text;
    var w: Io.Writer = .fixed(buf);
    secrets.Resolver.writeMasked(masker, &w, text) catch {};
    return trimPartial(w.buffered());
}

/// Columns `text` takes, counting one per code point (good enough for the
/// text zprov shows: ids, package names, command output).
fn columns(text: []const u8) usize {
    return std.unicode.utf8CountCodepoints(text) catch text.len;
}

/// The longest prefix of `text` that fits in `room` columns, without
/// splitting a UTF-8 sequence.
fn fitColumns(text: []const u8, room: usize) []const u8 {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (cols == room) break;
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (i + len > text.len) break;
        i += len;
        cols += 1;
    }
    return text[0..i];
}

/// Drop an incomplete UTF-8 sequence at the end (after a cut).
fn trimPartial(text: []const u8) []const u8 {
    var start = text.len;
    while (start > 0 and start > text.len -| 4) {
        start -= 1;
        const len = std.unicode.utf8ByteSequenceLength(text[start]) catch continue;
        return if (start + len <= text.len) text else text[0..start];
    }
    return text;
}

/// The last non-empty line of `text`, after a `\n` or a `\r` (progress
/// bars redraw with `\r`), without escape sequences or control characters,
/// copied into `buf`.
pub fn lastLine(text: []const u8, buf: []u8) []const u8 {
    var end = text.len;
    while (true) {
        while (end > 0 and (text[end - 1] == '\n' or text[end - 1] == '\r' or text[end - 1] == ' ')) end -= 1;
        if (end == 0) return "";
        const start = if (std.mem.findLastAny(u8, text[0..end], "\r\n")) |i| i + 1 else 0;
        const cleaned = clean(text[start..end], buf);
        if (cleaned.len > 0) return cleaned;
        end = start;
    }
}

/// Remove ANSI escape sequences and control characters; tabs become spaces.
fn clean(line: []const u8, buf: []u8) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len and n < buf.len) {
        const c = line[i];
        if (c == 0x1b) {
            // CSI: ESC [ params final-byte; other escapes: ESC + one byte.
            i += 1;
            if (i < line.len and line[i] == '[') {
                i += 1;
                while (i < line.len and !(line[i] >= 0x40 and line[i] <= 0x7e)) i += 1;
            }
            i += 1;
            continue;
        }
        if (c == '\t') {
            buf[n] = ' ';
            n += 1;
        } else if (c >= 0x20 and c != 0x7f) {
            buf[n] = c;
            n += 1;
        }
        i += 1;
    }
    return trimPartial(std.mem.trim(u8, buf[0..n], " "));
}

/// Columns of the terminal behind `file`, or null when unknown.
pub fn terminalWidth(file: Io.File) ?usize {
    var ws: std.posix.winsize = undefined;
    const ok = switch (builtin.os.tag) {
        .linux => std.os.linux.errno(std.os.linux.ioctl(file.handle, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws))) == .SUCCESS,
        .macos, .freebsd, .netbsd, .openbsd, .dragonfly => std.c.ioctl(file.handle, std.c.T.IOCGWINSZ, &ws) == 0,
        else => false,
    };
    if (!ok or ws.col == 0) return null;
    return ws.col;
}

const testing = std.testing;

test "last line of command output" {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings("==> Pouring git", lastLine("==> Downloading\n==> Pouring git\n", &buf));
    try testing.expectEqualStrings("45%", lastLine("Downloading\n 10%\r 45%", &buf));
    try testing.expectEqualStrings("done", lastLine("done\n\n  \n", &buf));
    try testing.expectEqualStrings("==> Installing", lastLine("\x1b[34m==>\x1b[0m \x1b[1mInstalling\x1b[0m\n", &buf));
    try testing.expectEqualStrings("a b", lastLine("a\tb\x07\n", &buf));
    try testing.expectEqualStrings("kept", lastLine("kept\n\x1b[2K\n", &buf));
    try testing.expectEqualStrings("", lastLine("\n\r\n", &buf));
    try testing.expectEqualStrings("", lastLine("", &buf));
}

test "fitting text into columns" {
    try testing.expectEqualStrings("ab", fitColumns("abc", 2));
    try testing.expectEqualStrings("⠋a", fitColumns("⠋ab", 2));
    try testing.expectEqualStrings("", fitColumns("abc", 0));
    try testing.expectEqual(@as(usize, 3), columns("⠋••"));
}

fn expectDrawn(p: *Progress, out: *Io.Writer.Allocating, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, out.written());
    out.clearRetainingCapacity();
    _ = p;
}

test "status line: begin, output, tick, end" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var p: Progress = .{ .w = &out.writer, .width = 60 };
    p.begin(3, "apps", "install slack (cask)");
    try expectDrawn(&p, &out, "\r\x1b[2K    3 ⠋ apps  install slack (cask)");

    p.output("==> Downloading Slack\n", "");
    try expectDrawn(&p, &out, "\r\x1b[2K    3 ⠋ apps  install slack (cask)  ==> Downloading Slack");
    // The same last line again: nothing to redraw.
    p.output("==> Downloading Slack\n\n", "");
    try expectDrawn(&p, &out, "");

    p.tick();
    try expectDrawn(&p, &out, "\x1b7\r\x1b[6C⠙\x1b8");

    p.end();
    try expectDrawn(&p, &out, "\r\x1b[2K");
    p.tick();
    p.output("late\n", "");
    try expectDrawn(&p, &out, "");
}

test "status line is cut to the terminal width" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var p: Progress = .{ .w = &out.writer, .width = 30 };
    p.begin(12, "apps", "install a-very-long-package-name");
    // 29 columns: one is kept free so the line never wraps.
    try testing.expectEqualStrings("\r\x1b[2K   12 ⠋ apps  install a-very-", out.written());
    try testing.expectEqual(@as(usize, 29), columns(out.written()["\r\x1b[2K".len..]));
}

test "status line uses the latest stream and colors" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var p: Progress = .{ .w = &out.writer, .st = .colored, .width = 80 };
    p.begin(1, "x", "");
    out.clearRetainingCapacity();
    p.output("one\n", "");
    out.clearRetainingCapacity();
    p.output("one\n", "warning: two\n");
    try testing.expectEqualStrings("\r\x1b[2K\x1b[2m    1 \x1b[0m\x1b[36m⠋\x1b[0m x  \x1b[2mwarning: two\x1b[0m", out.written());
}

test "pause hides the line, resume shows it again" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var p: Progress = .{ .w = &out.writer };
    p.pause();
    try testing.expectEqualStrings("", out.written());
    p.begin(1, "x", "install git");
    out.clearRetainingCapacity();
    p.pause();
    p.@"resume"();
    try testing.expectEqualStrings("\r\x1b[2K\r\x1b[2K    1 ⠋ x  install git", out.written());
}

test "fuzz: lastLine never crashes and returns clean text" {
    try testing.fuzz({}, fuzzLastLine, .{});
}

fn fuzzLastLine(_: void, smith: *testing.Smith) anyerror!void {
    var input: [256]u8 = undefined;
    const text = input[0..smith.slice(&input)];
    var buf: [64]u8 = undefined;
    const line = lastLine(text, &buf);
    for (line) |c| try testing.expect(c >= 0x20 and c != 0x7f);
    try testing.expect(fitColumns(line, 10).len <= line.len);
}
