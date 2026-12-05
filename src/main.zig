const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const zprov = @import("zprov");
const cli = zprov.cli;

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_file: Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const stdout = &stdout_file.interface;
    defer stdout.flush() catch {};

    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file: Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const stderr = &stderr_file.interface;
    defer stderr.flush() catch {};

    const args = try arena.alloc([]const u8, argv.len -| 1);
    for (args, argv[1..]) |*dst, src| dst.* = src;

    var discard_buffer: [256]u8 = undefined;
    var discard: Io.Writer.Discarding = .init(&discard_buffer);

    var diag: cli.Diagnostic = .{};
    const opts = cli.parse(arena, args, &diag) catch |err| switch (err) {
        error.Usage => {
            try stderr.print("zprov: {s}\nRun 'zprov help' for usage.\n", .{diag.message});
            return @backingInt(cli.ExitCode.usage);
        },
        error.OutOfMemory => return err,
    };

    switch (opts.command) {
        .help => try stdout.writeAll(cli.usage),
        .version => try stdout.print("zprov {s}\n", .{zprov.version}),
        .completion => try stdout.writeAll(zprov.completion.script(opts.shell)),
        .validate, .list, .facts, .render, .plan, .apply, .secrets, .__complete => {
            const no_color = init.environ_map.get("NO_COLOR");
            const term = init.environ_map.get("TERM");
            const code = try zprov.app.run(.{
                .arena = arena,
                .io = init.io,
                .environ = init.environ_map,
                .stdout = stdout,
                // Completion must stay quiet: a broken configuration just
                // completes nothing.
                .stderr = if (opts.command == .__complete) &discard.writer else stderr,
                .out = .{ .color = zprov.style.enabled(opts.color, ansiTerminal(init.io, .stdout()), no_color, term) },
                .err = .{ .color = zprov.style.enabled(opts.color, ansiTerminal(init.io, .stderr()), no_color, term) },
                .live = ansiTerminal(init.io, .stdout()) and
                    !(term != null and std.mem.eql(u8, term.?, "dumb")),
            }, opts);
            return @backingInt(code);
        },
    }
    return @backingInt(cli.ExitCode.ok);
}

/// Whether `file` is a terminal that understands escape sequences. A
/// Windows console is switched to them first (Windows Terminal already
/// is; the older console host is not).
fn ansiTerminal(io: Io, file: Io.File) bool {
    if (!(file.isTty(io) catch false)) return false;
    if (builtin.os.tag != .windows) return true;
    file.enableAnsiEscapeCodes(io) catch {};
    return file.supportsAnsiEscapeCodes(io) catch false;
}
