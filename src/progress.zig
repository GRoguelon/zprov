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
//!
//! When the terminal is resized (SIGWINCH), the next tick reads the new
//! width and redraws the line. If the terminal narrowed, the old line has
//! reflowed over several rows; those are cleared first. This assumes the
//! terminal reflows long lines, as most do (iTerm2, Ghostty, Terminal.app,
//! tmux).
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
    /// The terminal, to read its new width after a resize.
    tty: ?Io.File = null,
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
    /// Columns of the line on screen.
    drawn: usize = 0,

    /// Show step `n` as running.
    pub fn begin(p: *Progress, n: usize, id: []const u8, summary: []const u8) void {
        p.* = .{ .w = p.w, .st = p.st, .width = p.width, .tty = p.tty, .masker = p.masker, .active = true, .n = n, .id = id, .summary = summary };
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
        // Windows has no SIGWINCH: compare the width at every tick.
        const polled = builtin.os.tag == .windows;
        if (resized.swap(false, .acq_rel) or polled) {
            const width = if (p.tty) |t| terminalWidth(t) orelse p.width else p.width;
            if (!polled or width != p.width) return p.resize(width);
        }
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

    /// Redraw the line for a terminal now `width` columns wide.
    pub fn resize(p: *Progress, width: usize) void {
        const old = p.drawn;
        p.width = width;
        if (!p.active) return;
        // The old line now takes this many rows; the cursor is on the last.
        const rows = if (width == 0) 1 else @max(1, (old + width - 1) / width);
        if (rows > 1) p.w.print("\r\x1b[{d}A\x1b[J", .{rows - 1}) catch {};
        p.draw();
    }

    fn clear(p: *Progress) void {
        p.drawn = 0;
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
            room -= try p.part(w, .dim, mask(p.masker, p.tail_buf[0..p.tail_len], &masked), room);
        }
        p.drawn = (p.width -| 1) - room;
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

/// Set by SIGWINCH; the next tick redraws the line.
var resized: std.atomic.Value(bool) = .init(false);
var watching_resize: bool = false;

/// Redraw the status line when the terminal is resized. The handler stays
/// installed: SIGWINCH is ignored by default, so nothing else changes.
pub fn watchResize() void {
    switch (builtin.os.tag) {
        .linux, .macos, .freebsd, .netbsd, .openbsd, .dragonfly => {},
        else => return,
    }
    if (watching_resize) return;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onResize },
        .mask = std.posix.sigemptyset(),
        .flags = std.posix.SA.RESTART,
    };
    std.posix.sigaction(.WINCH, &act, null);
    watching_resize = true;
}

fn onResize(_: std.posix.SIG) callconv(.c) void {
    resized.store(true, .release);
}

/// `text` with secret values masked, in `buf` (cut if it does not fit).
fn mask(masker: ?*const secrets.Resolver, text: []const u8, buf: []u8) []const u8 {
    if (masker == null) return text;
    var w: Io.Writer = .fixed(buf);
    secrets.Resolver.writeMasked(masker, &w, text) catch {};
    return trimPartial(w.buffered());
}

/// Columns `text` takes on a terminal.
fn columns(text: []const u8) usize {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = nextChar(text, i);
        i += c.len;
        cols += c.width;
    }
    return cols;
}

/// The longest prefix of `text` that fits in `room` columns, without
/// splitting a UTF-8 sequence or a wide character.
fn fitColumns(text: []const u8, room: usize) []const u8 {
    var cols: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const c = nextChar(text, i);
        if (c.cut or cols + c.width > room) break;
        // Zero-width marks belong to the character before them; keep them
        // only once something is shown.
        if (c.width == 0 and i == 0) break;
        i += c.len;
        cols += c.width;
    }
    return text[0..i];
}

const Char = struct {
    /// Bytes, at least 1.
    len: usize,
    width: usize,
    /// A UTF-8 sequence cut at the end of the text (the rest of it).
    cut: bool = false,
};

/// The character at `text[i]`. An invalid byte counts as one column (the
/// terminal shows a replacement character).
fn nextChar(text: []const u8, i: usize) Char {
    const len = std.unicode.utf8ByteSequenceLength(text[i]) catch return .{ .len = 1, .width = 1 };
    if (i + len > text.len) return .{ .len = text.len - i, .width = 1, .cut = true };
    const cp = std.unicode.utf8Decode(text[i..][0..len]) catch return .{ .len = 1, .width = 1 };
    return .{ .len = len, .width = codepointWidth(cp) };
}

/// Columns a code point takes, like wcwidth(3): 2 for East Asian wide
/// characters and emoji, 0 for combining marks and zero-width characters,
/// 1 otherwise. When in doubt it says 2: a line a bit too short is better
/// than one that wraps.
pub fn codepointWidth(cp: u21) usize {
    if (cp < 0x300) return 1;
    for (zero_width) |r| {
        if (cp < r[0]) break;
        if (cp <= r[1]) return 0;
    }
    for (wide) |r| {
        if (cp < r[0]) break;
        if (cp <= r[1]) return 2;
    }
    return 1;
}

/// Sorted, inclusive ranges.
const zero_width = [_][2]u21{
    .{ 0x0300, 0x036F }, // combining diacritical marks
    .{ 0x0483, 0x0489 },
    .{ 0x0591, 0x05BD },
    .{ 0x0610, 0x061A },
    .{ 0x064B, 0x065F },
    .{ 0x0E31, 0x0E31 },
    .{ 0x0E34, 0x0E3A },
    .{ 0x0E47, 0x0E4E },
    .{ 0x1AB0, 0x1AFF },
    .{ 0x1DC0, 0x1DFF },
    .{ 0x200B, 0x200F }, // zero-width space, joiners, direction marks
    .{ 0x2028, 0x202E },
    .{ 0x2060, 0x2064 },
    .{ 0x20D0, 0x20FF }, // combining marks for symbols
    .{ 0xFE00, 0xFE0F }, // variation selectors
    .{ 0xFE20, 0xFE2F },
    .{ 0xFEFF, 0xFEFF },
    .{ 0xE0100, 0xE01EF },
};

const wide = [_][2]u21{
    .{ 0x1100, 0x115F }, // Hangul Jamo
    .{ 0x231A, 0x231B }, // watch, hourglass
    .{ 0x2329, 0x232A },
    .{ 0x23E9, 0x23EC },
    .{ 0x23F0, 0x23F0 },
    .{ 0x23F3, 0x23F3 },
    .{ 0x25FD, 0x25FE },
    .{ 0x2614, 0x2615 },
    .{ 0x2648, 0x2653 },
    .{ 0x267F, 0x267F },
    .{ 0x2693, 0x2693 },
    .{ 0x26A1, 0x26A1 },
    .{ 0x26AA, 0x26AB },
    .{ 0x26BD, 0x26BE },
    .{ 0x26C4, 0x26C5 },
    .{ 0x26CE, 0x26CE },
    .{ 0x26D4, 0x26D4 },
    .{ 0x26EA, 0x26EA },
    .{ 0x26F2, 0x26F3 },
    .{ 0x26F5, 0x26F5 },
    .{ 0x26FA, 0x26FA },
    .{ 0x26FD, 0x26FD },
    .{ 0x2705, 0x2705 },
    .{ 0x270A, 0x270B },
    .{ 0x2728, 0x2728 },
    .{ 0x274C, 0x274C },
    .{ 0x274E, 0x274E },
    .{ 0x2753, 0x2755 },
    .{ 0x2757, 0x2757 },
    .{ 0x2795, 0x2797 },
    .{ 0x27B0, 0x27B0 },
    .{ 0x27BF, 0x27BF },
    .{ 0x2B1B, 0x2B1C },
    .{ 0x2B50, 0x2B50 },
    .{ 0x2B55, 0x2B55 },
    .{ 0x2E80, 0x303E }, // CJK radicals, punctuation
    .{ 0x3041, 0x33FF }, // kana, CJK symbols
    .{ 0x3400, 0x4DBF }, // CJK extension A
    .{ 0x4E00, 0x9FFF }, // CJK unified ideographs
    .{ 0xA000, 0xA4CF }, // Yi
    .{ 0xA960, 0xA97F },
    .{ 0xAC00, 0xD7A3 }, // Hangul syllables
    .{ 0xF900, 0xFAFF }, // CJK compatibility ideographs
    .{ 0xFE10, 0xFE19 },
    .{ 0xFE30, 0xFE6F },
    .{ 0xFF00, 0xFF60 }, // fullwidth forms
    .{ 0xFFE0, 0xFFE6 },
    .{ 0x16FE0, 0x16FE4 },
    .{ 0x17000, 0x18CFF }, // Tangut
    .{ 0x1B000, 0x1B2FF }, // kana supplement
    .{ 0x1F004, 0x1F004 },
    .{ 0x1F0CF, 0x1F0CF },
    .{ 0x1F18E, 0x1F18E },
    .{ 0x1F191, 0x1F19A },
    .{ 0x1F200, 0x1F251 },
    .{ 0x1F300, 0x1F64F }, // pictographs, emoticons
    .{ 0x1F680, 0x1F6FF }, // transport and map symbols
    .{ 0x1F7E0, 0x1F7EB },
    .{ 0x1F90C, 0x1F9FF }, // supplemental symbols and pictographs
    .{ 0x1FA70, 0x1FAFF },
    .{ 0x20000, 0x2FFFD }, // CJK extensions B–F
    .{ 0x30000, 0x3FFFD },
};

comptime {
    for ([_][]const [2]u21{ &zero_width, &wide }) |table| {
        for (table, 0..) |r, k| {
            if (r[0] > r[1]) @compileError("bad range");
            if (k > 0 and table[k - 1][1] >= r[0]) @compileError("ranges must be sorted");
        }
    }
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
        .windows => return @import("console.zig").width(file.handle),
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

test "wide and zero-width characters" {
    try testing.expectEqual(@as(usize, 4), columns("日本"));
    try testing.expectEqual(@as(usize, 6), columns("한국어"));
    try testing.expectEqual(@as(usize, 2), columns("🍺"));
    try testing.expectEqual(@as(usize, 3), columns("a✅"));
    // e + combining acute accent, and a variation selector.
    try testing.expectEqual(@as(usize, 1), columns("e\u{301}"));
    try testing.expectEqual(@as(usize, 1), columns("☺\u{FE0E}"));
    try testing.expectEqual(@as(usize, 9), columns("Ｆｕｌｌ "));
    // Invalid bytes show as one replacement character each.
    try testing.expectEqual(@as(usize, 2), columns("\xff\xfe"));

    // A wide character never straddles the edge.
    try testing.expectEqualStrings("日", fitColumns("日本", 3));
    try testing.expectEqualStrings("a", fitColumns("a日", 2));
    // A combining mark stays with its letter.
    try testing.expectEqualStrings("e\u{301}", fitColumns("e\u{301}x", 1));
    // A cut sequence at the end is left out.
    try testing.expectEqualStrings("a", fitColumns("a\xe6\x97", 5));
}

test "status line with wide characters fits the width" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var p: Progress = .{ .w = &out.writer, .width = 20 };
    p.begin(1, "fonts", "インストール");
    // 19 columns: `    1 ⠋ fonts  ` is 15, then two of the wide characters.
    try testing.expectEqualStrings("\r\x1b[2K    1 ⠋ fonts  イン", out.written());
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

test "resizing redraws the line, clearing rows it reflowed onto" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var p: Progress = .{ .w = &out.writer, .width = 60 };
    p.begin(3, "apps", "install slack (cask)");
    try testing.expectEqual(@as(usize, 34), p.drawn);
    out.clearRetainingCapacity();

    // Wider: the line still takes one row.
    p.resize(100);
    try testing.expectEqualStrings("\r\x1b[2K    3 ⠋ apps  install slack (cask)", out.written());
    out.clearRetainingCapacity();

    // 34 columns in a 12-column terminal take 3 rows: go up 2, clear.
    p.resize(12);
    try testing.expectEqualStrings("\r\x1b[2A\x1b[J\r\x1b[2K    3 ⠋ app", out.written());
    try testing.expectEqual(@as(usize, 11), p.drawn);
    out.clearRetainingCapacity();

    // After the step, only the width is kept.
    p.end();
    out.clearRetainingCapacity();
    p.resize(80);
    try testing.expectEqualStrings("", out.written());
    try testing.expectEqual(@as(usize, 80), p.width);
}

test "SIGWINCH makes the next tick redraw" {
    switch (builtin.os.tag) {
        .linux, .macos => {},
        else => return error.SkipZigTest,
    }
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var p: Progress = .{ .w = &out.writer, .width = 40 };
    p.begin(1, "x", "");
    out.clearRetainingCapacity();
    watchResize();
    try std.posix.raise(.WINCH);
    // No terminal here: the width stays, but the line is drawn again.
    p.tick();
    try testing.expectEqualStrings("\r\x1b[2K    1 ⠙ x", out.written());
    out.clearRetainingCapacity();
    p.tick();
    try testing.expectEqualStrings("\x1b7\r\x1b[6C⠹\x1b8", out.written());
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
    const room = smith.value(u8) % 16;
    const fit = fitColumns(line, room);
    try testing.expect(fit.len <= line.len);
    try testing.expect(columns(fit) <= room);
    _ = columns(text);
}
