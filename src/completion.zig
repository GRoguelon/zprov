//! Shell completion: the scripts `zprov completion <shell>` prints, and the
//! names `zprov __complete <kind>` lists for them.
const std = @import("std");
const Io = std.Io;
const cli = @import("cli.zig");
const platform = @import("platform.zig");

pub fn script(shell: cli.Shell) []const u8 {
    return switch (shell) {
        .bash => @embedFile("completions/zprov.bash"),
        .zsh => @embedFile("completions/_zprov"),
        .fish => @embedFile("completions/zprov.fish"),
    };
}

/// Every `--platform` value worth offering: each supported OS, alone and
/// with each qualifier that applies to it.
pub fn writePlatforms(w: *Io.Writer) Io.Writer.Error!void {
    for ([_]platform.Os{ .macos, .linux }) |os| {
        try w.print("{t}\n", .{os});
        for (platform.qualifiers) |q| {
            if (std.mem.findScalar(platform.Os, q.os, os) != null) try w.print("{t}.{s}\n", .{ os, q.name });
        }
    }
}

const testing = std.testing;

test "scripts are embedded" {
    try testing.expect(std.mem.indexOf(u8, script(.bash), "complete -F _zprov zprov") != null);
    try testing.expect(std.mem.startsWith(u8, script(.zsh), "#compdef zprov\n"));
    try testing.expect(std.mem.indexOf(u8, script(.fish), "complete -c zprov") != null);
}

test "platform values all parse" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writePlatforms(&out.writer);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var it = std.mem.tokenizeScalar(u8, out.written(), '\n');
    var n: usize = 0;
    while (it.next()) |sel| : (n += 1) {
        var message: []const u8 = "";
        _ = try platform.parse(arena.allocator(), sel, &message);
    }
    try testing.expect(n > 10);
    try testing.expect(std.mem.indexOf(u8, out.written(), "macos.cask\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "linux.arch\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "macos.apt") == null);
}
