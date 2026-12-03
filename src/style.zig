//! Terminal colors (docs/SPEC.md §1.6). Output code names what a piece of
//! text *is* (a change, a failure, a diff line) and `Style` decides how it
//! looks, so no escape codes are scattered around and tests can use
//! `Style.plain`.
//!
//! Only the 16 basic ANSI colors are used, so the terminal's theme decides
//! the actual shades.
const std = @import("std");
const Io = std.Io;

/// What a piece of text means.
pub const Role = enum {
    /// In sync, done, a fetched secret.
    ok,
    /// Will be created.
    create,
    /// Will change.
    change,
    /// Cannot tell in advance (`?`).
    unknown,
    /// Skipped; also secondary text such as reasons.
    dim,
    /// A failure.
    failed,
    /// Headings, ids in prompts, the summary label.
    bold,
    /// Diff lines.
    added,
    removed,
    hunk,
    /// The caret under an error in the configuration.
    caret,
    /// A question that waits for an answer.
    prompt,

    fn code(r: Role) []const u8 {
        return switch (r) {
            .ok, .create, .added => "32",
            .change => "33",
            .unknown, .hunk => "36",
            .dim => "2",
            .failed => "1;31",
            .removed => "31",
            .bold, .prompt => "1",
            .caret => "1;31",
        };
    }
};

pub const Style = struct {
    color: bool = false,

    pub const plain: Style = .{};
    pub const colored: Style = .{ .color = true };

    /// Start text with this role; pair with `end`.
    pub fn start(s: Style, w: *Io.Writer, role: Role) Io.Writer.Error!void {
        if (s.color) try w.print("\x1b[{s}m", .{role.code()});
    }

    pub fn end(s: Style, w: *Io.Writer) Io.Writer.Error!void {
        if (s.color) try w.writeAll("\x1b[0m");
    }

    /// `text` with `role`, for `{f}` in a format string.
    pub fn paint(s: Style, role: Role, text: []const u8) Painted {
        return .{ .style = s, .role = role, .text = text };
    }
};

pub const Painted = struct {
    style: Style,
    role: Role,
    text: []const u8,

    pub fn format(p: Painted, w: *Io.Writer) Io.Writer.Error!void {
        if (p.text.len == 0) return;
        try p.style.start(w, p.role);
        try w.writeAll(p.text);
        try p.style.end(w);
    }
};

pub const Mode = enum { auto, always, never };

/// Whether to color a stream: `--color always/never` wins; in `auto`, only
/// a terminal gets colors, and never when `NO_COLOR` is set (non-empty, see
/// no-color.org) or `TERM` is `dumb`.
pub fn enabled(mode: Mode, is_tty: bool, no_color: ?[]const u8, term: ?[]const u8) bool {
    return switch (mode) {
        .always => true,
        .never => false,
        .auto => is_tty and
            (no_color == null or no_color.?.len == 0) and
            !(term != null and std.mem.eql(u8, term.?, "dumb")),
    };
}

const testing = std.testing;

test "plain style writes text only" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.print("{f} {f}", .{ Style.plain.paint(.ok, "✓"), Style.plain.paint(.failed, "x") });
    try testing.expectEqualStrings("✓ x", out.written());
}

test "colored style wraps text in ANSI codes" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try out.writer.print("{f}|{f}|{f}", .{ Style.colored.paint(.change, "~"), Style.colored.paint(.failed, "✗"), Style.colored.paint(.dim, "") });
    try testing.expectEqualStrings("\x1b[33m~\x1b[0m|\x1b[1;31m✗\x1b[0m|", out.written());
}

test "when colors are enabled" {
    try testing.expect(enabled(.auto, true, null, "xterm-256color"));
    try testing.expect(!enabled(.auto, false, null, "xterm"));
    try testing.expect(!enabled(.auto, true, "1", "xterm"));
    try testing.expect(enabled(.auto, true, "", "xterm"));
    try testing.expect(!enabled(.auto, true, null, "dumb"));
    try testing.expect(enabled(.always, false, "1", "dumb"));
    try testing.expect(!enabled(.never, true, null, "xterm"));
}
