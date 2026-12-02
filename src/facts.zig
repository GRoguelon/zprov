//! Facts about the machine (docs/SPEC.md §3), detected once at startup and
//! used by templates, `when:` expressions and platform matching.
const std = @import("std");
const Allocator = std.mem.Allocator;

/// The fields of `/etc/os-release` that zprov uses.
pub const OsRelease = struct {
    id: []const u8 = "",
    version_id: []const u8 = "",
    /// Distros this one derives from (`ID_LIKE`), e.g. `debian` for Ubuntu.
    id_like: []const []const u8 = &.{},
};

/// Parse an os-release file (freedesktop.org format: `KEY=value` lines,
/// values optionally quoted). Unknown keys and malformed lines are ignored.
pub fn parseOsRelease(arena: Allocator, text: []const u8) Allocator.Error!OsRelease {
    var out: OsRelease = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = line[0..eq];
        const value = try unquote(arena, line[eq + 1 ..]);
        if (std.mem.eql(u8, key, "ID")) {
            out.id = value;
        } else if (std.mem.eql(u8, key, "VERSION_ID")) {
            out.version_id = value;
        } else if (std.mem.eql(u8, key, "ID_LIKE")) {
            var list: std.ArrayList([]const u8) = .empty;
            var words = std.mem.tokenizeAny(u8, value, " \t");
            while (words.next()) |w| try list.append(arena, w);
            out.id_like = list.items;
        }
    }
    return out;
}

/// Shell-style quoting as used by os-release: "double" (with backslash
/// escapes) or 'single'. Unbalanced quotes are kept as they are.
fn unquote(arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
    if (value.len < 2) return value;
    const q = value[0];
    if ((q != '"' and q != '\'') or value[value.len - 1] != q) return value;
    const inner = value[1 .. value.len - 1];
    if (q == '\'' or std.mem.findScalar(u8, inner, '\\') == null) return inner;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        if (inner[i] == '\\' and i + 1 < inner.len) i += 1;
        try out.append(arena, inner[i]);
    }
    return out.items;
}

/// `ProductVersion` from macOS's SystemVersion.plist (XML), or null.
pub fn plistProductVersion(xml: []const u8) ?[]const u8 {
    const key = "<key>ProductVersion</key>";
    const after_key = (std.mem.find(u8, xml, key) orelse return null) + key.len;
    const open = "<string>";
    const start = (std.mem.findPos(u8, xml, after_key, open) orelse return null) + open.len;
    // The value must directly follow the key (only whitespace in between).
    if (std.mem.trim(u8, xml[after_key .. start - open.len], " \t\r\n").len != 0) return null;
    const end = std.mem.findPos(u8, xml, start, "</string>") orelse return null;
    return std.mem.trim(u8, xml[start..end], " \t\r\n");
}

/// Whether a Linux kernel release string (`/proc/sys/kernel/osrelease`)
/// belongs to Windows Subsystem for Linux.
pub fn isWslKernel(release: []const u8) bool {
    return std.ascii.findIgnoreCase(release, "microsoft") != null or
        std.ascii.findIgnoreCase(release, "wsl") != null;
}

const testing = std.testing;

test "parse os-release" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ubuntu = try parseOsRelease(arena.allocator(),
        \\PRETTY_NAME="Ubuntu 24.04.1 LTS"
        \\NAME="Ubuntu"
        \\VERSION_ID="24.04"
        \\# comment
        \\ID=ubuntu
        \\ID_LIKE=debian
        \\
    );
    try testing.expectEqualStrings("ubuntu", ubuntu.id);
    try testing.expectEqualStrings("24.04", ubuntu.version_id);
    try testing.expectEqual(@as(usize, 1), ubuntu.id_like.len);
    try testing.expectEqualStrings("debian", ubuntu.id_like[0]);

    const rocky = try parseOsRelease(arena.allocator(), "ID=\"rocky\"\r\nID_LIKE=\"rhel centos fedora\"\r\nVERSION_ID='9.4'\r\n");
    try testing.expectEqualStrings("rocky", rocky.id);
    try testing.expectEqualStrings("9.4", rocky.version_id);
    try testing.expectEqual(@as(usize, 3), rocky.id_like.len);
    try testing.expectEqualStrings("fedora", rocky.id_like[2]);

    const odd = try parseOsRelease(arena.allocator(), "garbage\nID=\"unbalanced\nVERSION_ID=\"a\\\"b\"\n=x\n");
    try testing.expectEqualStrings("\"unbalanced", odd.id);
    try testing.expectEqualStrings("a\"b", odd.version_id);
}

test "plist product version" {
    const plist = "<?xml version=\"1.0\"?>\n<plist version=\"1.0\">\n<dict>\n" ++
        "\t<key>ProductName</key>\n\t<string>macOS</string>\n" ++
        "\t<key>ProductVersion</key>\n\t<string>15.2</string>\n</dict>\n</plist>\n";
    try testing.expectEqualStrings("15.2", plistProductVersion(plist).?);
    try testing.expect(plistProductVersion("<key>ProductVersion</key><key>x</key><string>1</string>") == null);
    try testing.expect(plistProductVersion("<key>ProductVersion</key><string>1") == null);
    try testing.expect(plistProductVersion("") == null);
}

test "wsl kernel detection" {
    try testing.expect(isWslKernel("5.15.153.1-microsoft-standard-WSL2"));
    try testing.expect(isWslKernel("4.4.0-19041-Microsoft"));
    try testing.expect(!isWslKernel("6.8.0-45-generic"));
}

test "fuzz: parsers never crash" {
    try testing.fuzz({}, fuzzParsers, .{});
}

fn fuzzParsers(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try parseOsRelease(arena.allocator(), input);
    for (r.id_like) |w| try testing.expect(w.len > 0);
    if (plistProductVersion(input)) |v| try testing.expect(v.len <= input.len);
    _ = isWslKernel(input);
}
