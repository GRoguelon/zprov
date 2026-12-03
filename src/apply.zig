//! The `apply` flow after the plan is shown (docs/SPEC.md §1.4):
//! confirmation (once, per step with `-i`, or none with `-y`), then each
//! changing step is checked again and applied in order.
const std = @import("std");
const style = @import("style.zig");
const Style = style.Style;
const Io = std.Io;
const resolve = @import("resolve.zig");
const checks = @import("checks.zig");
const execute = @import("execute.zig");
const secrets = @import("secrets.zig");
const Progress = @import("progress.zig").Progress;
const interrupt = @import("interrupt.zig");

pub const Confirm = enum {
    /// Ask once for all changes.
    once,
    /// Ask before each changing step (`-i`).
    each,
    /// Do not ask (`-y`).
    never,
};

pub const Options = struct {
    confirm: Confirm = .once,
    keep_going: bool = false,
    show_diff: bool = true,
    config_path: []const u8 = "zprov.yaml",
    /// Hides fetched secret values in what is printed.
    masker: ?*const secrets.Resolver = null,
    style: Style = .plain,
    /// Live status line while a step runs (on a terminal only).
    progress: ?*Progress = null,
};

pub const Result = enum {
    /// Nothing needed changing.
    up_to_date,
    /// Changes were applied (some steps may have been declined with `-i`).
    applied,
    /// At least one step failed.
    failed,
    /// The user declined or quit.
    aborted,
    /// Ctrl-C while a step was applied; later steps did not run.
    interrupted,
};

pub const Summary = struct {
    result: Result,
    applied: usize = 0,
    failed: usize = 0,
    declined: usize = 0,
};

/// Confirm and apply. `outcomes` is the plan already shown for `steps`;
/// answers are read from `input` (null means no terminal: only valid with
/// `confirm = .never`).
pub fn run(
    w: *Io.Writer,
    input: ?*Io.Reader,
    steps: []const resolve.Step,
    outcomes: []const checks.Outcome,
    checker: *checks.Checker,
    executor: *execute.Executor,
    options: Options,
) !Summary {
    var pending: usize = 0;
    for (outcomes) |o| {
        if (o.isChange()) pending += 1;
    }
    const st = options.style;
    if (pending == 0) {
        try w.print("{f}\n", .{st.paint(.ok, "Up to date.")});
        return .{ .result = .up_to_date };
    }

    var confirm = options.confirm;
    if (confirm == .once) {
        try w.writeByte('\n');
        try st.start(w, .prompt);
        try w.print("Apply {d} change{s}?", .{ pending, if (pending == 1) "" else "s" });
        try st.end(w);
        try w.writeAll(" [y/N] ");
        if (!try yes(w, input)) {
            try w.print("{f}\n", .{st.paint(.change, "Aborted; nothing was changed.")});
            return .{ .result = .aborted };
        }
        confirm = .never;
    }
    try w.writeByte('\n');

    var sum: Summary = .{ .result = .applied };
    for (steps, outcomes, 1..) |s, planned, n| {
        if (!planned.isChange()) continue;
        // Earlier steps change the machine: check again right before acting.
        const now = try checker.check(s.action.*);
        switch (now) {
            .in_sync => {
                try stepLine(w, st, n, st.paint(.ok, "✓"), s.id);
                try w.print("{f}\n", .{st.paint(.dim, "already up to date")});
                continue;
            },
            .skipped => |why| {
                try stepLine(w, st, n, st.paint(.dim, "○"), s.id);
                try st.start(w, .dim);
                try w.print("skipped: {s}", .{why});
                try st.end(w);
                try w.writeByte('\n');
                continue;
            },
            .failed, .pending => |f| {
                try writeFailure(w, n, s.id, options, f);
                sum.failed += 1;
                if (!options.keep_going) break;
                continue;
            },
            .create, .change, .unknown => {},
        }

        if (confirm == .each) {
            const answer = try askStep(w, st, input, n, s.id, now, options.masker);
            switch (answer) {
                .yes => {},
                .no => {
                    try stepLine(w, st, n, st.paint(.dim, "○"), s.id);
                    try w.print("{f}\n", .{st.paint(.dim, "skipped by you")});
                    sum.declined += 1;
                    continue;
                },
                .all => confirm = .never,
                .quit => {
                    try w.print("{f}\n", .{st.paint(.change, "Stopped; steps already applied stay applied.")});
                    sum.result = .aborted;
                    return sum;
                },
            }
        }

        if (options.progress) |p| {
            try w.flush();
            p.begin(n, s.id, summaryOf(now));
        } else {
            try stepLine(w, st, n, st.paint(.unknown, "…"), s.id);
            try secrets.Resolver.writeMasked(options.masker, w, summaryOf(now));
            try w.writeByte('\n');
            try w.flush();
        }
        interrupt.beginStep();
        const result = executor.apply(s.action.*);
        interrupt.endStep();
        if (options.progress) |p| p.end();
        result catch |err| switch (err) {
            error.ApplyFailed => {
                if (interrupt.requested()) {
                    // The command stopped because of Ctrl-C: say so rather
                    // than "killed by a signal".
                    try stepLine(w, st, n, st.paint(.failed, "✗"), s.id);
                    try w.print("{f}\n", .{st.paint(.failed, "interrupted")});
                    sum.failed += 1;
                    break;
                }
                try writeFailure(w, n, s.id, options, executor.failure);
                sum.failed += 1;
                if (!options.keep_going) break;
                continue;
            },
            else => return err,
        };
        try stepLine(w, st, n, st.paint(.ok, "✓"), s.id);
        if (options.progress != null) {
            // The running line is gone: keep what was done on this one.
            try secrets.Resolver.writeMasked(options.masker, w, summaryOf(now));
            try w.writeAll("  ");
        }
        try w.print("{f}\n", .{st.paint(.ok, "done")});
        sum.applied += 1;
        if (interrupt.requested()) break;
    }
    if (interrupt.requested()) {
        sum.result = .interrupted;
        try w.print("\n{f}\n", .{st.paint(.change, "Interrupted; steps already applied stay applied.")});
    }
    try w.writeByte('\n');
    try st.start(w, if (sum.applied > 0) .ok else .dim);
    try w.print("Applied {d}", .{sum.applied});
    try st.end(w);
    try w.writeAll(", ");
    try st.start(w, if (sum.failed > 0) .failed else .dim);
    try w.print("failed {d}", .{sum.failed});
    try st.end(w);
    if (sum.declined > 0) try w.print(", skipped by you {d}", .{sum.declined});
    try w.writeByte('\n');
    if (sum.failed > 0 and sum.result != .interrupted) sum.result = .failed;
    return sum;
}

fn summaryOf(o: checks.Outcome) []const u8 {
    return switch (o) {
        .create, .change => |c| c.summary,
        .unknown => |why| why,
        else => "",
    };
}

/// `  12 ✓ id  ` before the step's status text.
fn stepLine(w: *Io.Writer, st: Style, n: usize, mark: style.Painted, id: []const u8) Io.Writer.Error!void {
    try st.start(w, .dim);
    try w.print("  {d:>3}", .{n});
    try st.end(w);
    try w.print(" {f} {s}  ", .{ mark, id });
}

fn writeFailure(w: *Io.Writer, n: usize, id: []const u8, options: Options, f: checks.Failure) Io.Writer.Error!void {
    const st = options.style;
    try stepLine(w, st, n, st.paint(.failed, "✗"), id);
    try w.print("{f}\n        ", .{st.paint(.failed, "failed")});
    if (f.pos) |pos| try w.print("{s}:{d}:{d}: ", .{ options.config_path, pos.line, pos.col });
    try st.start(w, .removed);
    try secrets.Resolver.writeMasked(options.masker, w, f.message);
    try st.end(w);
    try w.writeByte('\n');
}

/// A unified diff, indented, with added, removed and hunk lines colored.
/// Secret values are masked before coloring.
pub fn writeDiff(w: *Io.Writer, st: Style, text: []const u8, masker: ?*const secrets.Resolver) Io.Writer.Error!void {
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |line| {
        try w.writeAll("        ");
        const role: ?style.Role = if (std.mem.startsWith(u8, line, "@@"))
            .hunk
        else if (std.mem.startsWith(u8, line, "+"))
            .added
        else if (std.mem.startsWith(u8, line, "-"))
            .removed
        else
            null;
        if (role) |r| try st.start(w, r);
        try secrets.Resolver.writeMasked(masker, w, line);
        if (role != null) try st.end(w);
        try w.writeByte('\n');
    }
}

/// Read a line; true only for "y" or "yes". End of input means no.
fn yes(w: *Io.Writer, input: ?*Io.Reader) !bool {
    try w.flush();
    const line = try readLine(input) orelse return false;
    return std.ascii.eqlIgnoreCase(line, "y") or std.ascii.eqlIgnoreCase(line, "yes");
}

fn readLine(input: ?*Io.Reader) !?[]const u8 {
    const r = input orelse return null;
    const line = r.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return "",
        error.ReadFailed => return null,
    } orelse return null;
    return std.mem.trim(u8, line, " \t\r");
}

const Answer = enum { yes, no, all, quit };

fn askStep(w: *Io.Writer, st: Style, input: ?*Io.Reader, n: usize, id: []const u8, o: checks.Outcome, masker: ?*const secrets.Resolver) !Answer {
    while (true) {
        try stepLine(w, st, n, st.paint(.unknown, "?"), id);
        try secrets.Resolver.writeMasked(masker, w, summaryOf(o));
        try w.print("\n      {f} [y]es / [n]o / [a]ll remaining / [d]iff / [q]uit ", .{st.paint(.prompt, "Apply this step?")});
        try w.flush();
        const line = try readLine(input) orelse return .quit;
        if (line.len == 0) continue;
        switch (std.ascii.toLower(line[0])) {
            'y' => return .yes,
            'n' => return .no,
            'a' => return .all,
            'q' => return .quit,
            'd' => {
                const d = switch (o) {
                    .create, .change => |c| c.diff,
                    else => null,
                };
                if (d) |text| {
                    try writeDiff(w, st, text.text, masker);
                } else try w.print("        {f}\n", .{st.paint(.dim, "(no diff for this step)")});
            },
            else => {},
        }
    }
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const config = @import("config.zig");
const yaml = @import("yaml.zig");
const system = @import("system.zig");
const context = @import("context.zig");
const template = @import("template.zig");
const facts_mod = @import("facts.zig");

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    fake: system.FakeSystem,
    checker: checks.Checker,
    executor: execute.Executor,
    steps: []const resolve.Step,
    outcomes: []const checks.Outcome,
    out: Io.Writer.Allocating,

    fn init(fx: *Fixture, src: []const u8, files: []const system.FakeSystem.File, commands: []const system.FakeSystem.Command) !void {
        fx.arena = .init(testing.allocator);
        const a = fx.arena.allocator();
        var diag: yaml.Diagnostic = .{};
        const cfg = try config.parse(a, src, &diag);
        const r = try resolve.resolve(a, cfg, &.{}, &diag);
        const scope = try a.create(template.Scope);
        scope.* = try context.rootScope(a, r, checks.mac, .{ .map = &.{} }, .{ .map = &.{} });
        fx.fake = try .init(a, files, commands);
        fx.checker = .{ .arena = a, .sys = fx.fake.system(), .machine = .{ .arena = a, .facts = checks.mac, .scope = scope }, .home = "/home/me", .config_dir = "/conf" };
        fx.executor = .{ .checker = &fx.checker };
        fx.steps = r.steps;
        const outcomes = try a.alloc(checks.Outcome, r.steps.len);
        for (r.steps, outcomes) |s, *o| o.* = try fx.checker.check(s.action.*);
        fx.outcomes = outcomes;
        fx.out = .init(a);
    }

    fn deinit(fx: *Fixture) void {
        fx.arena.deinit();
    }

    fn apply(fx: *Fixture, answers: ?[]const u8, options: Options) !Summary {
        var reader: Io.Reader = .fixed(answers orelse "");
        return run(&fx.out.writer, if (answers != null) &reader else null, fx.steps, fx.outcomes, &fx.checker, &fx.executor, options);
    }
};

const two_files =
    \\actions:
    \\  - file: /home/me/a
    \\    content: "a\n"
    \\  - file: /home/me/b
    \\    content: "b\n"
    \\  - file: /home/me/same
    \\    content: "same\n"
;
const home: []const system.FakeSystem.File = &.{
    .{ .path = "/home/me", .kind = .directory },
    .{ .path = "/home/me/same", .content = "same\n" },
};

test "nothing to do" {
    var fx: Fixture = undefined;
    try fx.init("actions:\n  - file: /home/me/same\n    content: \"same\\n\"\n", home, &.{});
    defer fx.deinit();
    const sum = try fx.apply(null, .{ .confirm = .never });
    try testing.expectEqual(Result.up_to_date, sum.result);
    try testing.expectEqualStrings("Up to date.\n", fx.out.written());
}

test "-y applies everything" {
    var fx: Fixture = undefined;
    try fx.init(two_files, home, &.{});
    defer fx.deinit();
    const sum = try fx.apply(null, .{ .confirm = .never });
    try testing.expectEqual(Summary{ .result = .applied, .applied = 2 }, sum);
    try testing.expectEqualStrings("a\n", fx.fake.find("/home/me/a").?.content);
    try testing.expectEqualStrings("b\n", fx.fake.find("/home/me/b").?.content);
    try testing.expectEqualStrings(
        \\
        \\    1 … default#1  create file +1
        \\    1 ✓ default#1  done
        \\    2 … default#2  create file +1
        \\    2 ✓ default#2  done
        \\
        \\Applied 2, failed 0
        \\
    , fx.out.written());
}

test "global confirmation" {
    var yes_fx: Fixture = undefined;
    try yes_fx.init(two_files, home, &.{});
    defer yes_fx.deinit();
    try testing.expectEqual(Result.applied, (try yes_fx.apply("yes\n", .{})).result);
    try testing.expect(std.mem.startsWith(u8, yes_fx.out.written(), "\nApply 2 changes? [y/N] "));

    var no_fx: Fixture = undefined;
    try no_fx.init(two_files, home, &.{});
    defer no_fx.deinit();
    try testing.expectEqual(Result.aborted, (try no_fx.apply("\n", .{})).result);
    try testing.expect(no_fx.fake.find("/home/me/a") == null);

    var eof_fx: Fixture = undefined;
    try eof_fx.init(two_files, home, &.{});
    defer eof_fx.deinit();
    try testing.expectEqual(Result.aborted, (try eof_fx.apply("", .{})).result);
}

test "interactive: no, then all" {
    var fx: Fixture = undefined;
    try fx.init(two_files, home, &.{});
    defer fx.deinit();
    const sum = try fx.apply("d\nn\na\n", .{ .confirm = .each });
    try testing.expectEqual(Summary{ .result = .applied, .applied = 1, .declined = 1 }, sum);
    try testing.expect(fx.fake.find("/home/me/a") == null);
    try testing.expect(fx.fake.find("/home/me/b") != null);
    try testing.expect(std.mem.find(u8, fx.out.written(), "        +a") != null);
}

test "interactive: quit" {
    var fx: Fixture = undefined;
    try fx.init(two_files, home, &.{});
    defer fx.deinit();
    const sum = try fx.apply("y\nq\n", .{ .confirm = .each });
    try testing.expectEqual(Result.aborted, sum.result);
    try testing.expect(fx.fake.find("/home/me/a") != null);
    try testing.expect(fx.fake.find("/home/me/b") == null);
}

test "failures stop the run unless keep-going" {
    const src =
        \\actions:
        \\  - run: "false"
        \\  - file: /home/me/a
        \\    content: "a\n"
    ;
    const cmds: []const system.FakeSystem.Command = &.{.{ .argv = "/bin/sh -c false", .code = 1 }};

    var stop: Fixture = undefined;
    try stop.init(src, home, cmds);
    defer stop.deinit();
    const s1 = try stop.apply(null, .{ .confirm = .never });
    try testing.expectEqual(Summary{ .result = .failed, .failed = 1 }, s1);
    try testing.expect(stop.fake.find("/home/me/a") == null);
    try testing.expect(std.mem.find(u8, stop.out.written(), "'/bin/sh -c false' exited with 1") != null);

    var go: Fixture = undefined;
    try go.init(src, home, cmds);
    defer go.deinit();
    const s2 = try go.apply(null, .{ .confirm = .never, .keep_going = true });
    try testing.expectEqual(Summary{ .result = .failed, .applied = 1, .failed = 1 }, s2);
}

test "steps fixed by earlier steps are not applied twice" {
    var fx: Fixture = undefined;
    try fx.init(
        \\actions:
        \\  - file: /home/me/a
        \\    content: "a\n"
        \\  - file: /home/me/a
        \\    content: "a\n"
    , home, &.{});
    defer fx.deinit();
    const sum = try fx.apply(null, .{ .confirm = .never });
    try testing.expectEqual(@as(usize, 1), sum.applied);
    try testing.expect(std.mem.find(u8, fx.out.written(), "2 ✓ default#2  already up to date") != null);
}

test "an edit of a file created by an earlier step" {
    const src =
        \\actions:
        \\  - file: /home/me/rc
        \\  - edit: /home/me/rc
        \\    lines: ["x"]
    ;
    var fx: Fixture = undefined;
    try fx.init(src, home, &.{});
    defer fx.deinit();
    try testing.expect(fx.outcomes[1] == .unknown);
    const sum = try fx.apply(null, .{ .confirm = .never });
    try testing.expectEqual(Summary{ .result = .applied, .applied = 2 }, sum);
    try testing.expectEqualStrings("x\n", fx.fake.find("/home/me/rc").?.content);
}

test "an edit of a file nothing creates fails during apply" {
    var fx: Fixture = undefined;
    try fx.init("actions:\n  - edit: /home/me/missing\n    lines: [\"x\"]\n", home, &.{});
    defer fx.deinit();
    const sum = try fx.apply(null, .{ .confirm = .never });
    try testing.expectEqual(Summary{ .result = .failed, .failed = 1 }, sum);
    try testing.expect(std.mem.find(u8, fx.out.written(), "'/home/me/missing' does not exist") != null);
}

test "with a live status line, the result replaces it" {
    var fx: Fixture = undefined;
    try fx.init("actions:\n  - file: /home/me/a\n    content: \"a\\n\"\n", home, &.{});
    defer fx.deinit();
    var p: Progress = .{ .w = &fx.out.writer, .width = 80 };
    fx.executor.progress = &p;
    const sum = try fx.apply(null, .{ .confirm = .never, .progress = &p });
    try testing.expectEqual(Summary{ .result = .applied, .applied = 1 }, sum);
    try testing.expectEqualStrings(
        "\n" ++
            "\r\x1b[2K    1 ⠋ default#1  create file +1" ++
            "\r\x1b[2K" ++
            "    1 ✓ default#1  create file +1  done\n" ++
            "\nApplied 1, failed 0\n",
        fx.out.written(),
    );
}

test "Ctrl-C during a step stops before the next one" {
    var fx: Fixture = undefined;
    try fx.init(two_files, home, &.{});
    defer fx.deinit();
    interrupt.request();
    defer interrupt.reset();
    const sum = try fx.apply(null, .{ .confirm = .never });
    try testing.expectEqual(Summary{ .result = .interrupted, .applied = 1 }, sum);
    try testing.expect(fx.fake.find("/home/me/a") != null);
    try testing.expect(fx.fake.find("/home/me/b") == null);
    try testing.expectEqualStrings(
        \\
        \\    1 … default#1  create file +1
        \\    1 ✓ default#1  done
        \\
        \\Interrupted; steps already applied stay applied.
        \\
        \\Applied 1, failed 0
        \\
    , fx.out.written());
}

test "a command stopped by Ctrl-C shows as interrupted" {
    var fx: Fixture = undefined;
    try fx.init("actions:\n  - run: sleep 60\n  - file: /home/me/a\n", home, &.{.{ .argv = "/bin/sh -c sleep 60", .code = 130 }});
    defer fx.deinit();
    interrupt.request();
    defer interrupt.reset();
    const sum = try fx.apply(null, .{ .confirm = .never, .keep_going = true });
    try testing.expectEqual(Summary{ .result = .interrupted, .failed = 1 }, sum);
    try testing.expect(std.mem.find(u8, fx.out.written(), "1 ✗ default#1  interrupted\n") != null);
    try testing.expect(fx.fake.find("/home/me/a") == null);
}
