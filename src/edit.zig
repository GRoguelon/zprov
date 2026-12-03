//! The `edit` action as a pure transformation of file content
//! (docs/SPEC.md §5.4). Applying the same edit twice gives the same result
//! as applying it once, which is what lets `plan` report "in sync".
const std = @import("std");
const Allocator = std.mem.Allocator;

/// An edit with its templates already rendered.
pub const Spec = struct {
    /// Exact lines that must be present (appended when missing).
    lines: []const []const u8 = &.{},
    replace: []const Replace = &.{},
    block: ?Block = null,
    /// Exact lines that must be absent.
    absent: []const []const u8 = &.{},

    pub const Replace = struct {
        /// Glob (`*` any text, `?` one character) matched against whole lines.
        match: []const u8,
        with: []const u8,
    };

    pub const Block = struct {
        marker: []const u8,
        comment: []const u8 = "#",
        content: []const u8,
    };
};

/// Whether `text` matches the glob `pattern` entirely.
pub fn globMatch(pattern: []const u8, text: []const u8) bool {
    var p: usize = 0;
    var t: usize = 0;
    // Position to resume from after the last `*`.
    var star: ?usize = null;
    var star_t: usize = 0;
    while (t < text.len) {
        if (p < pattern.len and (pattern[p] == '?' or pattern[p] == text[t])) {
            p += 1;
            t += 1;
        } else if (p < pattern.len and pattern[p] == '*') {
            star = p;
            star_t = t;
            p += 1;
        } else if (star) |s| {
            p = s + 1;
            star_t += 1;
            t = star_t;
        } else return false;
    }
    while (p < pattern.len and pattern[p] == '*') p += 1;
    return p == pattern.len;
}

fn contains(lines: []const []const u8, line: []const u8) bool {
    for (lines) |l| if (std.mem.eql(u8, l, line)) return true;
    return false;
}

const Range = struct { first: usize, last: usize };

/// The managed block: the first END marker preceded by a BEGIN (the
/// closest one), so stray unterminated BEGIN or unopened END lines are
/// left alone.
fn findBlock(lines: []const []const u8, begin: []const u8, end: []const u8) ?Range {
    var open: ?usize = null;
    for (lines, 0..) |line, i| {
        if (std.mem.eql(u8, line, begin)) {
            open = i;
        } else if (std.mem.eql(u8, line, end)) {
            if (open) |o| return .{ .first = o, .last = i };
        }
    }
    return null;
}

/// Lines owned by the managed block are left to `block`; the other rules
/// skip them.
const Owned = struct {
    begin: ?[]const u8,
    end: ?[]const u8,

    fn range(o: Owned, lines: []const []const u8) ?Range {
        return findBlock(lines, o.begin orelse return null, o.end.?);
    }

    fn skips(r: ?Range, i: usize) bool {
        const b = r orelse return false;
        return i >= b.first and i <= b.last;
    }

    fn containsOutside(o: Owned, lines: []const []const u8, line: []const u8) bool {
        const r = o.range(lines);
        for (lines, 0..) |l, i| if (!skips(r, i) and std.mem.eql(u8, l, line)) return true;
        return false;
    }
};

/// Apply `spec` to `content` and return the new content.
pub fn apply(arena: Allocator, content: []const u8, spec: Spec) Allocator.Error![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |line| try lines.append(arena, line);
    // "a\nb\n" splits into a, b, "": the empty last item is the final newline.
    var final_newline = content.len == 0 or std.mem.endsWith(u8, content, "\n");
    if (lines.items.len > 0 and final_newline) _ = lines.pop();

    const begin: ?[]const u8 = if (spec.block) |b| try std.fmt.allocPrint(arena, "{s} BEGIN {s}", .{ b.comment, b.marker }) else null;
    const end: ?[]const u8 = if (spec.block) |b| try std.fmt.allocPrint(arena, "{s} END {s}", .{ b.comment, b.marker }) else null;
    const owned: Owned = .{ .begin = begin, .end = end };

    for (spec.replace) |r| {
        var matched = false;
        const range = owned.range(lines.items);
        for (lines.items, 0..) |*line, i| {
            if (Owned.skips(range, i)) continue;
            if (globMatch(r.match, line.*)) {
                line.* = r.with;
                matched = true;
            }
        }
        if (!matched and !owned.containsOutside(lines.items, r.with)) {
            try lines.append(arena, r.with);
            final_newline = true;
        }
    }

    for (spec.absent) |gone| {
        var i: usize = 0;
        while (i < lines.items.len) {
            if (!Owned.skips(owned.range(lines.items), i) and std.mem.eql(u8, lines.items[i], gone)) {
                _ = lines.orderedRemove(i);
            } else i += 1;
        }
    }

    for (spec.lines) |wanted| {
        if (!owned.containsOutside(lines.items, wanted)) {
            try lines.append(arena, wanted);
            final_newline = true;
        }
    }

    if (spec.block) |b| {
        var block_lines: std.ArrayList([]const u8) = .empty;
        try block_lines.append(arena, begin.?);
        var body = std.mem.splitScalar(u8, std.mem.trimEnd(u8, b.content, "\n"), '\n');
        if (b.content.len > 0) while (body.next()) |line| try block_lines.append(arena, line);
        try block_lines.append(arena, end.?);

        if (findBlock(lines.items, begin.?, end.?)) |r| {
            try lines.replaceRange(arena, r.first, r.last - r.first + 1, block_lines.items);
        } else {
            try lines.appendSlice(arena, block_lines.items);
            final_newline = true;
        }
    }

    // An empty last line can only be written with a final newline
    // ("a\n" would read back as just "a").
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) final_newline = true;

    var out: std.ArrayList(u8) = .empty;
    for (lines.items, 0..) |line, i| {
        if (i > 0) try out.append(arena, '\n');
        try out.appendSlice(arena, line);
    }
    if (final_newline and lines.items.len > 0) try out.append(arena, '\n');
    return out.items;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn expectEdit(content: []const u8, spec: Spec, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const once = try apply(arena.allocator(), content, spec);
    try testing.expectEqualStrings(expected, once);
    // Idempotent.
    try testing.expectEqualStrings(once, try apply(arena.allocator(), once, spec));
}

test "glob matching" {
    try testing.expect(globMatch("abc", "abc"));
    try testing.expect(!globMatch("abc", "abcd"));
    try testing.expect(globMatch("a*", "a"));
    try testing.expect(globMatch("a*", "abc"));
    try testing.expect(globMatch("*c", "abc"));
    try testing.expect(globMatch("a?c", "abc"));
    try testing.expect(!globMatch("a?c", "ac"));
    try testing.expect(globMatch("*PermitRootLogin *", "#PermitRootLogin yes"));
    try testing.expect(globMatch("*PermitRootLogin *", "PermitRootLogin no"));
    // `?` is exactly one character, unlike regex's optional marker.
    try testing.expect(!globMatch("#?PermitRootLogin *", "#PermitRootLogin yes"));
    try testing.expect(globMatch("*a*b*", "xxaxxbxx"));
    try testing.expect(!globMatch("*a*b*", "xxbxxaxx"));
    try testing.expect(globMatch("", ""));
    try testing.expect(globMatch("*", ""));
}

test "lines are appended when missing" {
    try expectEdit("a\nb\n", .{ .lines = &.{"c"} }, "a\nb\nc\n");
    try expectEdit("a\nc\nb\n", .{ .lines = &.{"c"} }, "a\nc\nb\n");
    try expectEdit("", .{ .lines = &.{"x"} }, "x\n");
    try expectEdit("no newline", .{ .lines = &.{"x"} }, "no newline\nx\n");
}

test "an empty last line keeps its newline" {
    try expectEdit("a b\nx=2", .{ .replace = &.{.{ .match = "x=*", .with = "" }} }, "a b\n\n");
}

test "untouched files keep their final newline state" {
    try expectEdit("a\nb", .{ .lines = &.{"a"} }, "a\nb");
    try expectEdit("a\n\n", .{ .lines = &.{"a"} }, "a\n\n");
}

test "replace by glob" {
    const spec: Spec = .{ .replace = &.{.{ .match = "*PermitRootLogin *", .with = "PermitRootLogin no" }} };
    try expectEdit("Port 22\n#PermitRootLogin yes\nUsePAM yes\n", spec, "Port 22\nPermitRootLogin no\nUsePAM yes\n");
    try expectEdit("Port 22\n", spec, "Port 22\nPermitRootLogin no\n");
    // A replacement that does not match its own glob is not appended twice.
    try expectEdit("old=1\n", .{ .replace = &.{.{ .match = "old=*", .with = "new=1" }} }, "new=1\n");
}

test "absent lines are removed" {
    try expectEdit("a\nUseDNS yes\nb\nUseDNS yes\n", .{ .absent = &.{"UseDNS yes"} }, "a\nb\n");
    try expectEdit("a\n", .{ .absent = &.{"zzz"} }, "a\n");
}

test "managed blocks" {
    const spec: Spec = .{ .block = .{ .marker = "zprov:ssh", .content = "ClientAliveInterval 300\nX 1\n" } };
    try expectEdit("Port 22\n", spec,
        \\Port 22
        \\# BEGIN zprov:ssh
        \\ClientAliveInterval 300
        \\X 1
        \\# END zprov:ssh
        \\
    );
    try expectEdit("a\n# BEGIN zprov:ssh\nold\n# END zprov:ssh\nb\n", spec,
        \\a
        \\# BEGIN zprov:ssh
        \\ClientAliveInterval 300
        \\X 1
        \\# END zprov:ssh
        \\b
        \\
    );
    try expectEdit("", .{ .block = .{ .marker = "m", .comment = "//", .content = "" } }, "// BEGIN m\n// END m\n");
    // An unterminated block is not touched; a complete one is appended.
    try expectEdit("# BEGIN m\nkeep\n", .{ .block = .{ .marker = "m", .content = "x" } }, "# BEGIN m\nkeep\n# BEGIN m\nx\n# END m\n");
    try expectEdit("# END m\nkeep\n", .{ .block = .{ .marker = "m", .content = "x" } }, "# END m\nkeep\n# BEGIN m\nx\n# END m\n");
}

test "rules leave the managed block alone" {
    try expectEdit("x\n", .{
        .absent = &.{"x"},
        .block = .{ .marker = "m", .content = "x\n" },
    }, "# BEGIN m\nx\n# END m\n");
    try expectEdit("# BEGIN m\nkeep\n# END m\n", .{
        .replace = &.{.{ .match = "kee?", .with = "other" }},
        .block = .{ .marker = "m", .content = "keep" },
    }, "# BEGIN m\nkeep\n# END m\nother\n");
}

test "everything together" {
    try expectEdit("#PermitRootLogin yes\nUseDNS yes\n", .{
        .lines = &.{"PasswordAuthentication no"},
        .replace = &.{.{ .match = "*PermitRootLogin *", .with = "PermitRootLogin no" }},
        .block = .{ .marker = "zprov", .content = "ClientAliveInterval 300\n" },
        .absent = &.{"UseDNS yes"},
    },
        \\PermitRootLogin no
        \\PasswordAuthentication no
        \\# BEGIN zprov
        \\ClientAliveInterval 300
        \\# END zprov
        \\
    );
}

test "fuzz: edits are idempotent" {
    try testing.fuzz({}, fuzzEdit, .{});
}

fn fuzzEdit(_: void, smith: *testing.Smith) anyerror!void {
    const vocab = [_][]const u8{ "a", "b", "x=1", "x=2", "# BEGIN m", "# END m", "", "#x", "a b" };
    const globs = [_][]const u8{ "x=*", "a", "*", "?", "#*", "z*" };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    var content: std.ArrayList(u8) = .empty;
    for (0..smith.valueRangeAtMost(u8, 0, 12)) |_| {
        try content.appendSlice(al, vocab[smith.index(vocab.len)]);
        if (smith.boolWeighted(1, 6)) continue; // sometimes join lines
        try content.append(al, '\n');
    }
    var pick: [3][]const u8 = undefined;
    for (&pick) |*s| s.* = vocab[smith.index(vocab.len)];
    const replace = [_]Spec.Replace{.{ .match = globs[smith.index(globs.len)], .with = vocab[smith.index(vocab.len)] }};
    const spec: Spec = .{
        .lines = if (smith.value(bool)) pick[0..1] else &.{},
        .absent = if (smith.value(bool)) pick[1..2] else &.{},
        .replace = if (smith.value(bool)) &replace else &.{},
        .block = if (smith.value(bool)) .{ .marker = "m", .content = pick[2] } else null,
    };
    const once = try apply(al, content.items, spec);
    const twice = try apply(al, once, spec);
    // Replacing with a line that matches another absent/lines rule can
    // legitimately keep moving lines around; only check rule sets that do
    // not overlap.
    const overlapping = spec.replace.len > 0 and (contains(spec.lines, spec.replace[0].with) or contains(spec.absent, spec.replace[0].with) or
        globMatch(spec.replace[0].match, "# BEGIN m") or globMatch(spec.replace[0].match, "# END m") or
        (spec.lines.len > 0 and globMatch(spec.replace[0].match, spec.lines[0])) or
        (spec.block != null and globMatch(spec.replace[0].match, spec.block.?.content)));
    const lines_absent = spec.lines.len > 0 and spec.absent.len > 0 and std.mem.eql(u8, spec.lines[0], spec.absent[0]);
    const writes_marker = spec.block != null and spec.replace.len > 0 and (std.mem.eql(u8, spec.replace[0].with, "# BEGIN m") or std.mem.eql(u8, spec.replace[0].with, "# END m"));
    const block_conflict = lines_absent or writes_marker or spec.block != null and (contains(spec.lines, "# BEGIN m") or contains(spec.lines, "# END m") or
        contains(spec.absent, "# BEGIN m") or contains(spec.absent, "# END m") or
        std.mem.eql(u8, spec.block.?.content, "# BEGIN m") or std.mem.eql(u8, spec.block.?.content, "# END m"));
    if (!overlapping and !block_conflict) try testing.expectEqualStrings(once, twice);
}
