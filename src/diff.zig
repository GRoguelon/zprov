//! Line diffs (Myers' algorithm) rendered as unified diffs, for showing
//! what `plan` would change in a file.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Edit = struct {
    kind: Kind,
    /// The line, including its newline when it has one.
    line: []const u8,

    pub const Kind = enum { equal, delete, insert };
};

/// Above this many differences, the diff degrades to "delete everything,
/// insert everything" to keep time and memory bounded.
pub const max_edits = 1000;

/// Split into lines, each keeping its trailing newline (the last one may
/// have none).
pub fn splitLines(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    while (start < text.len) {
        const end = if (std.mem.findScalarPos(u8, text, start, '\n')) |nl| nl + 1 else text.len;
        try out.append(arena, text[start..end]);
        start = end;
    }
    return out.items;
}

/// The edits turning `a` into `b`.
pub fn diffLines(arena: Allocator, a: []const []const u8, b: []const []const u8) Allocator.Error![]const Edit {
    // Common prefix and suffix are equal lines; diff only the middle.
    var prefix: usize = 0;
    while (prefix < a.len and prefix < b.len and std.mem.eql(u8, a[prefix], b[prefix])) prefix += 1;
    var suffix: usize = 0;
    while (suffix < a.len - prefix and suffix < b.len - prefix and
        std.mem.eql(u8, a[a.len - 1 - suffix], b[b.len - 1 - suffix])) suffix += 1;

    var out: std.ArrayList(Edit) = .empty;
    for (a[0..prefix]) |line| try out.append(arena, .{ .kind = .equal, .line = line });
    const mid_a = a[prefix .. a.len - suffix];
    const mid_b = b[prefix .. b.len - suffix];
    if (try myers(arena, mid_a, mid_b)) |edits| {
        try out.appendSlice(arena, edits);
    } else {
        for (mid_a) |line| try out.append(arena, .{ .kind = .delete, .line = line });
        for (mid_b) |line| try out.append(arena, .{ .kind = .insert, .line = line });
    }
    for (a[a.len - suffix ..]) |line| try out.append(arena, .{ .kind = .equal, .line = line });
    return out.items;
}

/// Myers' O((N+M)·D) diff. Returns null when more than `max_edits`
/// differences would be needed.
fn myers(arena: Allocator, a: []const []const u8, b: []const []const u8) Allocator.Error!?[]const Edit {
    const n: isize = @intCast(a.len);
    const m: isize = @intCast(b.len);
    const max_d: isize = @min(n + m, max_edits);
    // v[k] is the furthest x reached on diagonal k (x - y = k), stored at
    // index k + offset.
    const offset: isize = max_d + 1;
    const v = try arena.alloc(isize, @intCast(2 * max_d + 3));
    @memset(v, 0);
    // trace[d]: copy of v[-d-1 ..= d+1] before step d, for backtracking.
    var trace: std.ArrayList([]const isize) = .empty;

    var d: isize = 0;
    const final_d: isize = outer: while (d <= max_d) : (d += 1) {
        try trace.append(arena, try arena.dupe(isize, v[@intCast(offset - d - 1)..@intCast(offset + d + 2)]));
        var k: isize = -d;
        while (k <= d) : (k += 2) {
            const down = k == -d or (k != d and v[@intCast(offset + k - 1)] < v[@intCast(offset + k + 1)]);
            var x: isize = if (down) v[@intCast(offset + k + 1)] else v[@intCast(offset + k - 1)] + 1;
            var y = x - k;
            while (x < n and y < m and std.mem.eql(u8, a[@intCast(x)], b[@intCast(y)])) {
                x += 1;
                y += 1;
            }
            v[@intCast(offset + k)] = x;
            if (x >= n and y >= m) break :outer d;
        }
    } else return null;

    // Backtrack from (n, m), collecting edits in reverse.
    var rev: std.ArrayList(Edit) = .empty;
    var x = n;
    var y = m;
    d = final_d;
    while (d >= 0) : (d -= 1) {
        const snap = trace.items[@intCast(d)];
        const at = struct {
            fn get(s: []const isize, dd: isize, kk: isize) isize {
                return s[@intCast(kk + dd + 1)];
            }
        }.get;
        const k = x - y;
        if (d == 0) {
            while (x > 0 and y > 0) {
                x -= 1;
                y -= 1;
                try rev.append(arena, .{ .kind = .equal, .line = a[@intCast(x)] });
            }
            break;
        }
        const down = k == -d or (k != d and at(snap, d, k - 1) < at(snap, d, k + 1));
        const prev_k = if (down) k + 1 else k - 1;
        const prev_x = at(snap, d, prev_k);
        const prev_y = prev_x - prev_k;
        while (x > prev_x and y > prev_y) {
            x -= 1;
            y -= 1;
            try rev.append(arena, .{ .kind = .equal, .line = a[@intCast(x)] });
        }
        if (down) {
            try rev.append(arena, .{ .kind = .insert, .line = b[@intCast(prev_y)] });
        } else {
            try rev.append(arena, .{ .kind = .delete, .line = a[@intCast(prev_x)] });
        }
        x = prev_x;
        y = prev_y;
    }
    std.mem.reverse(Edit, rev.items);
    return rev.items;
}

pub const Unified = struct {
    /// The hunks, empty when the texts are equal.
    text: []const u8,
    added: usize,
    removed: usize,
};

/// A unified diff (hunks only, no file header) with `context` lines of
/// context around changes.
pub fn unified(arena: Allocator, old: []const u8, new: []const u8, context: usize) Allocator.Error!Unified {
    const edits = try diffLines(arena, try splitLines(arena, old), try splitLines(arena, new));
    var out: std.ArrayList(u8) = .empty;
    var added: usize = 0;
    var removed: usize = 0;

    // Line numbers (0-based) in old and new before each edit.
    const a_pos = try arena.alloc(usize, edits.len + 1);
    const b_pos = try arena.alloc(usize, edits.len + 1);
    a_pos[0] = 0;
    b_pos[0] = 0;
    for (edits, 0..) |e, i| {
        a_pos[i + 1] = a_pos[i] + @intFromBool(e.kind != .insert);
        b_pos[i + 1] = b_pos[i] + @intFromBool(e.kind != .delete);
        switch (e.kind) {
            .insert => added += 1,
            .delete => removed += 1,
            .equal => {},
        }
    }

    var i: usize = 0;
    while (i < edits.len) {
        // Next change.
        while (i < edits.len and edits[i].kind == .equal) i += 1;
        if (i == edits.len) break;
        const start = i -| context;
        // Extend while the gap of equal lines to the next change is small.
        var end = i;
        while (true) {
            while (end < edits.len and edits[end].kind != .equal) end += 1;
            var gap = end;
            while (gap < edits.len and edits[gap].kind == .equal) gap += 1;
            if (gap < edits.len and gap - end <= 2 * context) {
                end = gap;
                continue;
            }
            end = @min(edits.len, end + context);
            break;
        }
        const a_count = a_pos[end] - a_pos[start];
        const b_count = b_pos[end] - b_pos[start];
        try out.print(arena, "@@ -{d},{d} +{d},{d} @@\n", .{
            if (a_count == 0) a_pos[start] else a_pos[start] + 1, a_count,
            if (b_count == 0) b_pos[start] else b_pos[start] + 1, b_count,
        });
        for (edits[start..end]) |e| {
            try out.append(arena, switch (e.kind) {
                .equal => ' ',
                .delete => '-',
                .insert => '+',
            });
            try out.appendSlice(arena, e.line);
            if (!std.mem.endsWith(u8, e.line, "\n")) try out.appendSlice(arena, "\n\\ No newline at end of file\n");
        }
        i = end;
    }
    return .{ .text = out.items, .added = added, .removed = removed };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn expectUnified(old: []const u8, new: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const u = try unified(arena.allocator(), old, new, 3);
    try testing.expectEqualStrings(expected, u.text);
}

test "equal texts have no hunks" {
    try expectUnified("", "", "");
    try expectUnified("a\nb\n", "a\nb\n", "");
}

test "simple changes" {
    try expectUnified("a\nb\nc\n", "a\nB\nc\n",
        \\@@ -1,3 +1,3 @@
        \\ a
        \\-b
        \\+B
        \\ c
        \\
    );
    try expectUnified("", "new\n", "@@ -0,0 +1,1 @@\n+new\n");
    try expectUnified("old\n", "", "@@ -1,1 +0,0 @@\n-old\n");
}

test "context and separate hunks" {
    const old = "1\n2\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n";
    const new = "1\nTWO\n3\n4\n5\n6\n7\n8\n9\n10\nELEVEN\n12\n";
    try expectUnified(old, new,
        \\@@ -1,5 +1,5 @@
        \\ 1
        \\-2
        \\+TWO
        \\ 3
        \\ 4
        \\ 5
        \\@@ -8,5 +8,5 @@
        \\ 8
        \\ 9
        \\ 10
        \\-11
        \\+ELEVEN
        \\ 12
        \\
    );
    // Close changes share one hunk.
    try expectUnified("1\n2\n3\n4\n5\n", "1\nX\n3\n4\nY\n",
        \\@@ -1,5 +1,5 @@
        \\ 1
        \\-2
        \\+X
        \\ 3
        \\ 4
        \\-5
        \\+Y
        \\
    );
}

test "missing final newline" {
    try expectUnified("a\nb", "a\nb\n",
        \\@@ -1,2 +1,2 @@
        \\ a
        \\-b
        \\\ No newline at end of file
        \\+b
        \\
    );
}

test "stats" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const u = try unified(arena.allocator(), "[user]\n  email = old\n", "[user]\n  email = new\n  key = k\n", 3);
    try testing.expectEqual(@as(usize, 2), u.added);
    try testing.expectEqual(@as(usize, 1), u.removed);
}

test "large rewrites degrade gracefully" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    for (0..max_edits) |k| {
        try old.print(a, "old {d}\n", .{k});
        try new.print(a, "new {d}\n", .{k});
    }
    const u = try unified(a, old.items, new.items, 3);
    try testing.expectEqual(@as(usize, max_edits), u.added);
    try testing.expectEqual(@as(usize, max_edits), u.removed);
}

test "fuzz: edits reconstruct both texts" {
    try testing.fuzz({}, fuzzDiff, .{});
}

fn fuzzDiff(_: void, smith: *testing.Smith) anyerror!void {
    const vocab = [_][]const u8{ "a\n", "b\n", "c\n", "\n", "a", "long line\n" };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();
    var texts: [2]std.ArrayList(u8) = .{ .empty, .empty };
    for (&texts) |*t| {
        const n = smith.valueRangeAtMost(u8, 0, 40);
        for (0..n) |_| try t.appendSlice(al, vocab[smith.index(vocab.len)]);
    }
    const a = try splitLines(al, texts[0].items);
    const b = try splitLines(al, texts[1].items);
    const edits = try diffLines(al, a, b);
    var ra: std.ArrayList(u8) = .empty;
    var rb: std.ArrayList(u8) = .empty;
    for (edits) |e| {
        if (e.kind != .insert) try ra.appendSlice(al, e.line);
        if (e.kind != .delete) try rb.appendSlice(al, e.line);
    }
    // Lines are split at newlines, so concatenation restores the inputs.
    try testing.expectEqualStrings(texts[0].items, ra.items);
    try testing.expectEqualStrings(texts[1].items, rb.items);
    const u = try unified(al, texts[0].items, texts[1].items, 3);
    try testing.expectEqual(u.text.len == 0, std.mem.eql(u8, texts[0].items, texts[1].items));
}
