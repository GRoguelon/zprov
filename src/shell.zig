//! The shells that run string commands (`run:`, `skip_if`, `run_if`,
//! secret `command:`), and how each one is invoked.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Shell = enum {
    sh,
    bash,
    /// PowerShell 7.
    pwsh,
    /// Windows PowerShell 5.1.
    powershell,
    /// cmd.exe (Windows).
    cmd,

    /// The shell named by `facts.shell`.
    pub fn fromFact(name: []const u8) Shell {
        return std.meta.stringToEnum(Shell, name) orelse .sh;
    }

    /// cmd.exe gets the command in a script file: its command line follows
    /// no quoting rule a program can produce reliably.
    pub fn needsScript(s: Shell) bool {
        return s == .cmd;
    }
};

/// Content of the script that runs `command` for a shell that `needsScript`.
pub fn script(arena: Allocator, command: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ "@echo off\r\n", command, "\r\n" });
}

/// The argv that runs `command` with `shell`. `script_path` is where
/// `script` was written, for a shell that `needsScript`.
///
/// PowerShell gets the command as `-EncodedCommand` (UTF-16LE, base64),
/// which needs no quoting, with `$ErrorActionPreference = 'Stop'` so a
/// failing cmdlet fails the command (exit code 1), as a failing program
/// does.
pub fn argv(arena: Allocator, shell: Shell, command: []const u8, script_path: ?[]const u8) Allocator.Error![]const []const u8 {
    return switch (shell) {
        .sh => arena.dupe([]const u8, &.{ "/bin/sh", "-c", command }),
        .bash => arena.dupe([]const u8, &.{ "bash", "-c", command }),
        .pwsh, .powershell => arena.dupe([]const u8, &.{
            @tagName(shell),
            "-NoLogo",
            "-NoProfile",
            "-NonInteractive",
            "-ExecutionPolicy",
            "Bypass",
            "-EncodedCommand",
            try encodePowerShell(arena, command),
        }),
        .cmd => arena.dupe([]const u8, &.{script_path.?}),
    };
}

const prelude = "$ErrorActionPreference = 'Stop'\n";

/// Base64 of the UTF-16LE encoding of `prelude ++ command`, as
/// `-EncodedCommand` expects. Invalid UTF-8 becomes U+FFFD.
fn encodePowerShell(arena: Allocator, command: []const u8) Allocator.Error![]const u8 {
    var units: std.ArrayList(u16) = .empty;
    for ([_][]const u8{ prelude, command }) |text| {
        var i: usize = 0;
        while (i < text.len) {
            const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
            const decoded: ?u21 = if (len > 0 and i + len <= text.len) std.unicode.utf8Decode(text[i .. i + len]) catch null else null;
            const cp = decoded orelse 0xFFFD;
            i += if (decoded != null) len else 1;
            if (cp >= 0x10000) {
                const v = cp - 0x10000;
                try units.appendSlice(arena, &.{ @intCast(0xD800 + (v >> 10)), @intCast(0xDC00 + (v & 0x3FF)) });
            } else {
                try units.append(arena, @intCast(cp));
            }
        }
    }
    const bytes = try arena.alloc(u8, units.items.len * 2);
    for (units.items, 0..) |u, k| std.mem.writeInt(u16, bytes[k * 2 ..][0..2], u, .little);
    const encoder = std.base64.standard.Encoder;
    const out = try arena.alloc(u8, encoder.calcSize(bytes.len));
    return encoder.encode(out, bytes);
}

const testing = std.testing;

test "argv per shell" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectArgv(&.{ "/bin/sh", "-c", "echo hi" }, try argv(a, .sh, "echo hi", null));
    try expectArgv(&.{ "bash", "-c", "echo hi" }, try argv(a, .bash, "echo hi", null));
    try expectArgv(&.{"C:\\Temp\\zprov-1.cmd"}, try argv(a, .cmd, "echo hi", "C:\\Temp\\zprov-1.cmd"));
    const ps = try argv(a, .pwsh, "echo hi", null);
    try testing.expectEqualStrings("pwsh", ps[0]);
    try testing.expectEqualStrings("-EncodedCommand", ps[ps.len - 2]);
    try testing.expectEqualStrings("powershell", (try argv(a, .powershell, "x", null))[0]);
}

test "PowerShell commands are UTF-16LE base64" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const encoded = try encodePowerShell(a, "é😀\xff");
    const decoder = std.base64.standard.Decoder;
    const bytes = try a.alloc(u8, try decoder.calcSizeForSlice(encoded));
    try decoder.decode(bytes, encoded);
    const units = try a.alloc(u16, bytes.len / 2);
    for (units, 0..) |*u, k| u.* = std.mem.readInt(u16, bytes[k * 2 ..][0..2], .little);
    const text = try std.unicode.utf16LeToUtf8Alloc(a, units);
    try testing.expectEqualStrings(prelude ++ "é😀\u{FFFD}", text);
}

test "cmd scripts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("@echo off\r\nver && dir\r\n", try script(arena.allocator(), "ver && dir"));
    try testing.expect(Shell.cmd.needsScript());
    try testing.expect(!Shell.pwsh.needsScript());
    try testing.expectEqual(Shell.pwsh, Shell.fromFact("pwsh"));
    try testing.expectEqual(Shell.sh, Shell.fromFact("zsh"));
}

fn expectArgv(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}
