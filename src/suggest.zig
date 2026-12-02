//! "Did you mean …?" suggestions for misspelled names.
const std = @import("std");

/// Names longer than this are never compared (keeps the cost bounded).
pub const max_len = 64;

/// The candidate closest to `word`, if it is close enough to be a likely
/// typo. Returns null for an exact match or when nothing is close.
pub fn closest(word: []const u8, candidates: []const []const u8) ?[]const u8 {
    if (word.len == 0 or word.len > max_len) return null;
    var best: ?[]const u8 = null;
    var best_distance: usize = std.math.maxInt(usize);
    for (candidates) |candidate| {
        if (candidate.len > max_len) continue;
        const d = distance(word, candidate);
        if (d < best_distance) {
            best = candidate;
            best_distance = d;
        }
    }
    if (best_distance == 0 or best_distance > threshold(word.len)) return null;
    return best;
}

fn threshold(len: usize) usize {
    return if (len <= 3) 1 else if (len <= 7) 2 else 3;
}

/// Optimal string alignment distance: Levenshtein plus transpositions of
/// adjacent characters. Both inputs must be at most `max_len` long.
pub fn distance(a: []const u8, b: []const u8) usize {
    std.debug.assert(a.len <= max_len and b.len <= max_len);
    var prev2: [max_len + 1]usize = undefined;
    var prev: [max_len + 1]usize = undefined;
    var cur: [max_len + 1]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 1..) |ca, i| {
        cur[0] = i;
        for (b, 1..) |cb, j| {
            const cost: usize = @intFromBool(ca != cb);
            var v = @min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost);
            if (i > 1 and j > 1 and ca == b[j - 2] and a[i - 2] == cb) v = @min(v, prev2[j - 2] + 1);
            cur[j] = v;
        }
        prev2 = prev;
        prev = cur;
    }
    return prev[b.len];
}

const testing = std.testing;

test "distance" {
    try testing.expectEqual(@as(usize, 0), distance("", ""));
    try testing.expectEqual(@as(usize, 3), distance("", "abc"));
    try testing.expectEqual(@as(usize, 1), distance("instal", "install"));
    try testing.expectEqual(@as(usize, 1), distance("serivce", "service"));
    try testing.expectEqual(@as(usize, 3), distance("kitten", "sitting"));
}

test "closest" {
    const actions = [_][]const u8{ "install", "uninstall", "file", "edit", "delete", "run", "service" };
    try testing.expectEqualStrings("install", closest("instal", &actions).?);
    try testing.expectEqualStrings("file", closest("fiel", &actions).?);
    try testing.expectEqualStrings("service", closest("serivce", &actions).?);
    try testing.expectEqualStrings("run", closest("rn", &actions).?);
    try testing.expect(closest("install", &actions) == null);
    try testing.expect(closest("completely", &actions) == null);
    try testing.expect(closest("", &actions) == null);
    const too_long: [max_len + 1]u8 = @splat('x');
    try testing.expect(closest(&too_long, &actions) == null);
}

test "fuzz: distance is a metric on small inputs" {
    try testing.fuzz({}, fuzzDistance, .{});
}

fn fuzzDistance(_: void, smith: *testing.Smith) anyerror!void {
    var a_buf: [max_len]u8 = undefined;
    var b_buf: [max_len]u8 = undefined;
    const a = a_buf[0..smith.slice(&a_buf)];
    const b = b_buf[0..smith.slice(&b_buf)];
    const d = distance(a, b);
    try testing.expectEqual(d, distance(b, a));
    try testing.expectEqual(@as(usize, 0), distance(a, a));
    try testing.expect(d <= @max(a.len, b.len));
    try testing.expect(d >= @max(a.len, b.len) - @min(a.len, b.len));
    try testing.expectEqual(d == 0, std.mem.eql(u8, a, b));
}
