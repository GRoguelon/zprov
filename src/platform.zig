//! Platform selectors, `os[.qualifier]` (docs/SPEC.md §4), used by
//! `platforms:`, per-platform override maps and `--platform`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const suggest = @import("suggest.zig");

pub const Os = enum { macos, linux, windows, wsl };

pub const QualifierKind = enum {
    package_manager,
    service_manager,
    distro,
};

pub const Qualifier = struct {
    name: []const u8,
    kind: QualifierKind,
    os: []const Os,
};

const linuxish: []const Os = &.{ .linux, .wsl };

/// Every qualifier zprov knows. A typo such as `linux.atp` must be an error,
/// otherwise the override would silently never match.
pub const qualifiers = [_]Qualifier{
    .{ .name = "brew", .kind = .package_manager, .os = &.{.macos} },
    .{ .name = "cask", .kind = .package_manager, .os = &.{.macos} },
    .{ .name = "launchd", .kind = .service_manager, .os = &.{.macos} },
    .{ .name = "apt", .kind = .package_manager, .os = linuxish },
    .{ .name = "dnf", .kind = .package_manager, .os = linuxish },
    .{ .name = "pacman", .kind = .package_manager, .os = linuxish },
    .{ .name = "systemd", .kind = .service_manager, .os = linuxish },
    .{ .name = "choco", .kind = .package_manager, .os = &.{.windows} },
    .{ .name = "winget", .kind = .package_manager, .os = &.{.windows} },
    .{ .name = "scm", .kind = .service_manager, .os = &.{.windows} },
} ++ distros(&.{
    "debian",   "ubuntu", "linuxmint", "pop",  "fedora",  "rhel",
    "centos",   "rocky",  "almalinux", "arch", "manjaro", "endeavouros",
    "opensuse", "alpine", "nixos",
});

fn distros(comptime names: []const []const u8) [names.len]Qualifier {
    var out: [names.len]Qualifier = undefined;
    for (names, &out) |name, *q| q.* = .{ .name = name, .kind = .distro, .os = linuxish };
    return out;
}

pub fn findQualifier(name: []const u8) ?Qualifier {
    for (qualifiers) |q| if (std.mem.eql(u8, q.name, name)) return q;
    return null;
}

pub const Selector = struct {
    /// null means `default`, the fallback entry of an override map.
    os: ?Os,
    qualifier: ?Qualifier = null,

    pub const default: Selector = .{ .os = null };

    pub fn isDefault(s: Selector) bool {
        return s.os == null;
    }

    /// Ranking used to pick the best override:
    /// default (0) < os (1) < os.manager (2) < os.distro (3).
    pub fn specificity(s: Selector) u8 {
        if (s.os == null) return 0;
        const q = s.qualifier orelse return 1;
        return switch (q.kind) {
            .package_manager, .service_manager => 2,
            .distro => 3,
        };
    }

    pub fn format(s: Selector, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const os = s.os orelse return w.writeAll("default");
        try w.writeAll(@tagName(os));
        if (s.qualifier) |q| try w.print(".{s}", .{q.name});
    }
};

pub const ParseError = error{InvalidSelector} || Allocator.Error;

/// Parse a selector. On error, `message` describes the problem (allocated
/// from `arena`). `default` is accepted; callers that do not allow it check
/// `isDefault()`.
pub fn parse(arena: Allocator, text: []const u8, message: *[]const u8) ParseError!Selector {
    const dot = std.mem.findScalar(u8, text, '.');
    const os_name = if (dot) |d| text[0..d] else text;
    const qualifier_name: ?[]const u8 = if (dot) |d| text[d + 1 ..] else null;

    if (std.mem.eql(u8, os_name, "default")) {
        if (qualifier_name != null) return fail(arena, message, "'default' takes no qualifier", .{});
        return .default;
    }
    const os = std.meta.stringToEnum(Os, os_name) orelse {
        const names = [_][]const u8{ "macos", "linux", "windows", "wsl", "default" };
        if (suggest.closest(os_name, &names)) |s|
            return fail(arena, message, "unknown platform '{s}' (did you mean '{s}'?)", .{ os_name, s });
        return fail(arena, message, "unknown platform '{s}' (expected macos, linux, windows, wsl or default)", .{os_name});
    };
    const qname = qualifier_name orelse return .{ .os = os };

    const q = findQualifier(qname) orelse {
        var names: [qualifiers.len][]const u8 = undefined;
        var n: usize = 0;
        for (qualifiers) |cand| {
            if (std.mem.findScalar(Os, cand.os, os) != null) {
                names[n] = cand.name;
                n += 1;
            }
        }
        if (suggest.closest(qname, names[0..n])) |s|
            return fail(arena, message, "unknown qualifier '{s}' for {t} (did you mean '{s}'?)", .{ qname, os, s });
        return fail(arena, message, "unknown qualifier '{s}' for {t}", .{ qname, os });
    };
    if (std.mem.findScalar(Os, q.os, os) == null)
        return fail(arena, message, "'{s}' does not apply to {t}", .{ qname, os });
    return .{ .os = os, .qualifier = q };
}

fn fail(arena: Allocator, message: *[]const u8, comptime fmt: []const u8, args: anytype) ParseError {
    message.* = try std.fmt.allocPrint(arena, fmt, args);
    return error.InvalidSelector;
}

const testing = std.testing;

fn expectSelector(text: []const u8, specificity: u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    const s = try parse(arena.allocator(), text, &message);
    try testing.expectEqual(specificity, s.specificity());
    const rendered = try std.fmt.allocPrint(arena.allocator(), "{f}", .{s});
    try testing.expectEqualStrings(text, rendered);
}

fn expectInvalid(text: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    try testing.expectError(error.InvalidSelector, parse(arena.allocator(), text, &message));
    try testing.expectEqualStrings(expected, message);
}

test "valid selectors and specificity" {
    try expectSelector("default", 0);
    try expectSelector("macos", 1);
    try expectSelector("wsl", 1);
    try expectSelector("macos.brew", 2);
    try expectSelector("macos.cask", 2);
    try expectSelector("linux.systemd", 2);
    try expectSelector("wsl.apt", 2);
    try expectSelector("windows.choco", 2);
    try expectSelector("linux.ubuntu", 3);
}

test "invalid selectors" {
    try expectInvalid("", "unknown platform '' (expected macos, linux, windows, wsl or default)");
    try expectInvalid("macOS", "unknown platform 'macOS' (did you mean 'macos'?)");
    try expectInvalid("linx.apt", "unknown platform 'linx' (did you mean 'linux'?)");
    try expectInvalid("bsd", "unknown platform 'bsd' (expected macos, linux, windows, wsl or default)");
    try expectInvalid("linux.atp", "unknown qualifier 'atp' for linux (did you mean 'apt'?)");
    try expectInvalid("linux.", "unknown qualifier '' for linux");
    try expectInvalid("macos.apt", "'apt' does not apply to macos");
    try expectInvalid("linux.brew", "'brew' does not apply to linux");
    try expectInvalid("default.apt", "'default' takes no qualifier");
    try expectInvalid("linux.apt.x", "unknown qualifier 'apt.x' for linux (did you mean 'apt'?)");
}

test "fuzz: parse never crashes and round-trips" {
    try testing.fuzz({}, fuzzParse, .{});
}

fn fuzzParse(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [32]u8 = undefined;
    var len: usize = 0;
    // Mix known names and dots with raw bytes.
    const vocab = [_][]const u8{ "macos", "linux", "wsl", "windows", "default", ".", "apt", "brew", "ubuntu", "systemd" };
    while (!smith.eos() and len < buf.len) {
        if (smith.boolWeighted(1, 3)) {
            buf[len] = smith.value(u8);
            len += 1;
        } else {
            const tok = vocab[smith.index(vocab.len)];
            if (len + tok.len > buf.len) break;
            @memcpy(buf[len..][0..tok.len], tok);
            len += tok.len;
        }
    }
    const text = buf[0..len];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var message: []const u8 = "";
    const s = parse(arena.allocator(), text, &message) catch |err| switch (err) {
        error.InvalidSelector => return testing.expect(message.len > 0),
        error.OutOfMemory => return err,
    };
    const rendered = try std.fmt.allocPrint(arena.allocator(), "{f}", .{s});
    try testing.expectEqualStrings(text, rendered);
}
