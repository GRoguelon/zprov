const std = @import("std");
const Io = std.Io;
const zprov = @import("zprov");

const usage =
    \\Usage: zprov [global options] <command> [command options]
    \\
    \\Commands:
    \\  apply      Converge the machine to the configuration
    \\  plan       Show what apply would change (alias of apply --dry-run)
    \\  validate   Check the configuration without touching the machine
    \\  list       List profiles and their actions
    \\  facts      Print detected platform facts
    \\  render     Render a file action's template
    \\  secrets    Check secret resolution
    \\  version    Print the version
    \\  help       Print this help
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file.interface;
    defer stdout.flush() catch {};

    const command: []const u8 = if (args.len > 1) args[1] else "help";
    if (std.mem.eql(u8, command, "version")) {
        try stdout.print("zprov {s}\n", .{zprov.version});
    } else {
        try stdout.writeAll(usage);
    }
}
