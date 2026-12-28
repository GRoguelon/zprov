//! Command-line parsing for zprov.
//!
//! `parse` turns argv (without the program name) into `Options` and enforces
//! which options are valid for which command. Usage errors are reported via
//! `Diagnostic` so the caller decides how to print them.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Command = enum {
    apply,
    plan,
    validate,
    list,
    facts,
    render,
    secrets,
    completion,
    version,
    help,
    /// Hidden: names for shell completion, one per line.
    __complete,
};
pub const Shell = enum { bash, zsh, fish };
/// What `__complete` lists.
pub const Completable = enum { profiles, ids, vars, platforms };
pub const Color = @import("style.zig").Mode;
pub const SecretsMode = enum { resolve, skip };
pub const SudoMode = enum { auto, never };

/// Process exit codes, as defined in docs/SPEC.md.
pub const ExitCode = enum(u8) {
    ok = 0,
    failed = 1,
    changes = 2,
    usage = 3,
    secrets = 4,
    aborted = 5,
    interrupted = 130,
};

pub const Var = @import("resolve.zig").Override;

pub const Options = struct {
    command: Command = .help,

    // Global options.
    file: ?[]const u8 = null,
    profiles: []const []const u8 = &.{},
    vars: []const Var = &.{},
    color: Color = .auto,

    // apply / plan.
    dry_run: bool = false,
    yes: bool = false,
    interactive: bool = false,
    only: []const []const u8 = &.{},
    skip: []const []const u8 = &.{},
    from: ?[]const u8 = null,
    keep_going: bool = false,
    no_diff: bool = false,
    platform: ?[]const u8 = null,
    secrets: SecretsMode = .resolve,
    sudo: SudoMode = .auto,

    // secrets.
    reveal: bool = false,

    // facts.
    json: bool = false,

    // render.
    render_id: ?[]const u8 = null,

    // completion.
    shell: Shell = .bash,

    // __complete.
    completable: Completable = .profiles,
};

pub const Diagnostic = struct {
    message: []const u8 = "",
};

pub const Error = error{Usage} || Allocator.Error;

pub const usage =
    \\Usage: zprov [global options] <command> [command options]
    \\
    \\Commands:
    \\  apply               Converge the machine to the configuration
    \\  plan                Show what apply would change (apply --dry-run)
    \\  validate            Check the configuration without touching the machine
    \\  list                List profiles and their actions
    \\  facts               Print detected platform facts
    \\  render <id>         Render a file action's template
    \\  secrets             Check secret resolution
    \\  completion <shell>  Print a completion script (bash, zsh, fish)
    \\  version             Print the version
    \\  help                Print this help
    \\
    \\Global options:
    \\  -f, --file <path>         Configuration file, - for stdin (default: ./zprov.yaml,
    \\                            ./.zprov.yaml, ~/.zprov.yaml,
    \\                            ~/.config/zprov/zprov.yaml, or .yml)
    \\  -p, --profile <name>      Profile to apply, repeatable (default: default)
    \\      --var <key=value>     Override a variable, repeatable
    \\      --color <when>        auto | always | never (honours NO_COLOR)
    \\  -h, --help                Print this help
    \\
    \\apply / plan options:
    \\  -n, --dry-run             Only check, change nothing
    \\  -y, --yes                 Apply without confirmation (apply only)
    \\  -i, --interactive         Confirm each step (apply only)
    \\      --only <id>           Run only these actions, repeatable
    \\      --skip <id>           Skip these actions, repeatable
    \\      --from <id>           Start at this action
    \\      --keep-going          Continue after a failure
    \\      --no-diff             Hide file diffs
    \\      --platform <sel>      Pretend to be another platform (plan, list, render)
    \\      --secrets <mode>      resolve | skip
    \\      --sudo <mode>         auto | never
    \\
    \\secrets options:
    \\      --reveal              Show secret values
    \\
    \\facts options:
    \\      --json                Print the facts as JSON
    \\
;

const Opt = enum {
    file,
    profile,
    var_,
    color,
    help,
    dry_run,
    yes,
    interactive,
    only,
    skip,
    from,
    keep_going,
    no_diff,
    platform,
    secrets,
    sudo,
    reveal,
    json,
};

const Spec = struct {
    opt: Opt,
    long: []const u8,
    short: ?u8 = null,
    takes_value: bool = false,
};

const specs = [_]Spec{
    .{ .opt = .file, .long = "file", .short = 'f', .takes_value = true },
    .{ .opt = .profile, .long = "profile", .short = 'p', .takes_value = true },
    .{ .opt = .var_, .long = "var", .takes_value = true },
    .{ .opt = .color, .long = "color", .takes_value = true },
    .{ .opt = .help, .long = "help", .short = 'h' },
    .{ .opt = .dry_run, .long = "dry-run", .short = 'n' },
    .{ .opt = .yes, .long = "yes", .short = 'y' },
    .{ .opt = .interactive, .long = "interactive", .short = 'i' },
    .{ .opt = .only, .long = "only", .takes_value = true },
    .{ .opt = .skip, .long = "skip", .takes_value = true },
    .{ .opt = .from, .long = "from", .takes_value = true },
    .{ .opt = .keep_going, .long = "keep-going" },
    .{ .opt = .no_diff, .long = "no-diff" },
    .{ .opt = .platform, .long = "platform", .takes_value = true },
    .{ .opt = .secrets, .long = "secrets", .takes_value = true },
    .{ .opt = .sudo, .long = "sudo", .takes_value = true },
    .{ .opt = .reveal, .long = "reveal" },
    .{ .opt = .json, .long = "json" },
};

fn specFor(opt: Opt) Spec {
    for (specs) |s| if (s.opt == opt) return s;
    unreachable;
}

fn findLong(name: []const u8) ?Spec {
    for (specs) |s| if (std.mem.eql(u8, s.long, name)) return s;
    return null;
}

fn findShort(c: u8) ?Spec {
    for (specs) |s| if (s.short == c) return s;
    return null;
}

/// Whether `opt` may be given together with `cmd`.
fn allowed(cmd: Command, opt: Opt) bool {
    return switch (opt) {
        .file, .profile, .var_, .color, .help => true,
        .dry_run => cmd == .apply or cmd == .plan,
        .yes, .interactive => cmd == .apply,
        .only, .skip, .from, .keep_going, .no_diff, .sudo => cmd == .apply or cmd == .plan,
        .secrets => cmd == .apply or cmd == .plan or cmd == .render,
        .platform => cmd == .apply or cmd == .plan or cmd == .list or cmd == .render,
        .reveal => cmd == .secrets,
        .json => cmd == .facts,
    };
}

fn isRepeatable(opt: Opt) bool {
    return switch (opt) {
        .profile, .var_, .only, .skip => true,
        else => false,
    };
}

/// Comma-separated list of an enum's tag names, for error messages.
fn choices(comptime T: type) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (@typeInfo(T).@"enum".field_names, 0..) |name, k| {
            s = s ++ (if (k == 0) "" else ", ") ++ name;
        }
        const final = s[0..s.len].*;
        return &final;
    }
}

/// Parse `args` (argv without the program name). Returned slices point into
/// `args` or into memory allocated from `arena`.
pub fn parse(arena: Allocator, args: []const []const u8, diag: *Diagnostic) Error!Options {
    var p: Parser = .{ .arena = arena, .diag = diag };
    var i: usize = 0;
    var only_positionals = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (only_positionals) {
            try p.positionals.append(arena, arg);
        } else if (std.mem.eql(u8, arg, "--")) {
            only_positionals = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            try p.parseLong(args, &i);
        } else if (arg.len > 1 and arg[0] == '-') {
            try p.parseShort(args, &i);
        } else {
            try p.positionals.append(arena, arg);
        }
    }
    return p.finish();
}

const Parser = struct {
    arena: Allocator,
    diag: *Diagnostic,
    opts: Options = .{},
    seen: std.EnumSet(Opt) = .empty,
    help: bool = false,
    profiles: std.ArrayList([]const u8) = .empty,
    vars: std.ArrayList(Var) = .empty,
    only: std.ArrayList([]const u8) = .empty,
    skip: std.ArrayList([]const u8) = .empty,
    positionals: std.ArrayList([]const u8) = .empty,

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        p.diag.message = std.fmt.allocPrint(p.arena, fmt, args) catch |err| return err;
        return error.Usage;
    }

    /// Fetch the value following an option, advancing `i`.
    fn nextValue(p: *Parser, args: []const []const u8, i: *usize, spec: Spec) Error![]const u8 {
        i.* += 1;
        if (i.* >= args.len) return p.fail("option '--{s}' requires a value", .{spec.long});
        return args[i.*];
    }

    fn parseLong(p: *Parser, args: []const []const u8, i: *usize) Error!void {
        const body = args[i.*][2..];
        const eq = std.mem.findScalar(u8, body, '=');
        const name = if (eq) |e| body[0..e] else body;
        const inline_value: ?[]const u8 = if (eq) |e| body[e + 1 ..] else null;
        const spec = findLong(name) orelse return p.fail("unknown option '--{s}'", .{name});
        if (spec.takes_value) {
            const value = inline_value orelse try p.nextValue(args, i, spec);
            try p.apply(spec, value);
        } else {
            if (inline_value != null) return p.fail("option '--{s}' does not take a value", .{name});
            try p.apply(spec, null);
        }
    }

    /// Short options may be clustered (`-ny`); a value-taking option ends the
    /// cluster and takes the rest of it (`-fpath`) or the next argument.
    fn parseShort(p: *Parser, args: []const []const u8, i: *usize) Error!void {
        const cluster = args[i.*][1..];
        for (cluster, 0..) |c, j| {
            const spec = findShort(c) orelse return p.fail("unknown option '-{c}'", .{c});
            if (spec.takes_value) {
                const rest = cluster[j + 1 ..];
                const value = if (rest.len > 0) rest else try p.nextValue(args, i, spec);
                return p.apply(spec, value);
            }
            try p.apply(spec, null);
        }
    }

    fn apply(p: *Parser, spec: Spec, value: ?[]const u8) Error!void {
        if (spec.takes_value and !isRepeatable(spec.opt) and p.seen.contains(spec.opt))
            return p.fail("option '--{s}' given more than once", .{spec.long});
        p.seen.insert(spec.opt);
        const o = &p.opts;
        switch (spec.opt) {
            .file => o.file = try p.nonEmpty(spec, value.?),
            .profile => try p.profiles.append(p.arena, try p.nonEmpty(spec, value.?)),
            .var_ => try p.vars.append(p.arena, try p.parseVar(value.?)),
            .color => o.color = try p.parseEnum(Color, spec, value.?),
            .help => p.help = true,
            .dry_run => o.dry_run = true,
            .yes => o.yes = true,
            .interactive => o.interactive = true,
            .only => try p.only.append(p.arena, try p.nonEmpty(spec, value.?)),
            .skip => try p.skip.append(p.arena, try p.nonEmpty(spec, value.?)),
            .from => o.from = try p.nonEmpty(spec, value.?),
            .keep_going => o.keep_going = true,
            .no_diff => o.no_diff = true,
            .platform => o.platform = try p.nonEmpty(spec, value.?),
            .secrets => o.secrets = try p.parseEnum(SecretsMode, spec, value.?),
            .sudo => o.sudo = try p.parseEnum(SudoMode, spec, value.?),
            .reveal => o.reveal = true,
            .json => o.json = true,
        }
    }

    fn nonEmpty(p: *Parser, spec: Spec, value: []const u8) Error![]const u8 {
        if (value.len == 0) return p.fail("option '--{s}' requires a non-empty value", .{spec.long});
        return value;
    }

    fn parseEnum(p: *Parser, comptime T: type, spec: Spec, value: []const u8) Error!T {
        return std.meta.stringToEnum(T, value) orelse
            p.fail("invalid value '{s}' for '--{s}' (expected {s})", .{ value, spec.long, comptime choices(T) });
    }

    fn parseVar(p: *Parser, value: []const u8) Error!Var {
        const eq = std.mem.findScalar(u8, value, '=') orelse 0;
        if (eq == 0) return p.fail("invalid --var '{s}' (expected key=value)", .{value});
        return .{ .name = value[0..eq], .value = value[eq + 1 ..] };
    }

    fn finish(p: *Parser) Error!Options {
        var o = p.opts;
        o.profiles = p.profiles.items;
        o.vars = p.vars.items;
        o.only = p.only.items;
        o.skip = p.skip.items;

        // `-h` anywhere wins over everything else.
        if (p.help) {
            o.command = .help;
            return o;
        }

        const pos = p.positionals.items;
        if (pos.len > 0) {
            o.command = std.meta.stringToEnum(Command, pos[0]) orelse
                return p.fail("unknown command '{s}'", .{pos[0]});
        }
        const extra = pos[@min(pos.len, 1)..];
        if (o.command == .render) {
            if (extra.len != 1) return p.fail("'render' expects exactly one action id", .{});
            o.render_id = extra[0];
        } else if (o.command == .completion) {
            if (extra.len != 1) return p.fail("'completion' expects a shell ({s})", .{comptime choices(Shell)});
            o.shell = std.meta.stringToEnum(Shell, extra[0]) orelse
                return p.fail("unsupported shell '{s}' (expected {s})", .{ extra[0], comptime choices(Shell) });
        } else if (o.command == .__complete) {
            if (extra.len != 1) return p.fail("'__complete' expects one of {s}", .{comptime choices(Completable)});
            o.completable = std.meta.stringToEnum(Completable, extra[0]) orelse
                return p.fail("'__complete' expects one of {s}", .{comptime choices(Completable)});
        } else if (extra.len > 0) {
            return p.fail("unexpected argument '{s}'", .{extra[0]});
        }

        var it = p.seen.iterator();
        while (it.next()) |opt| {
            if (!allowed(o.command, opt))
                return p.fail("option '--{s}' is not valid with '{s}'", .{ specFor(opt).long, @tagName(o.command) });
        }

        if (o.command == .plan) o.dry_run = true;
        if (o.yes and o.interactive)
            return p.fail("'--yes' and '--interactive' cannot be used together", .{});
        if (o.dry_run and (o.yes or o.interactive))
            return p.fail("'--{s}' has no effect with '--dry-run'", .{if (o.yes) "yes" else "interactive"});
        if (o.platform != null and o.command == .apply and !o.dry_run)
            return p.fail("'--platform' is only allowed with plan, list or render", .{});
        return o;
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn expectParse(args: []const []const u8) !struct { std.heap.ArenaAllocator, Options } {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var diag: Diagnostic = .{};
    const o = parse(arena.allocator(), args, &diag) catch |err| {
        std.debug.print("unexpected error {t}: {s}\n", .{ err, diag.message });
        return err;
    };
    return .{ arena, o };
}

fn expectUsage(args: []const []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.Usage, parse(arena.allocator(), args, &diag));
    try testing.expectEqualStrings(expected, diag.message);
}

test "no arguments means help" {
    var arena, const o = try expectParse(&.{});
    defer arena.deinit();
    try testing.expectEqual(Command.help, o.command);
}

test "commands are recognised" {
    inline for (@typeInfo(Command).@"enum".field_names) |name| {
        if (comptime std.mem.eql(u8, name, "render") or std.mem.eql(u8, name, "completion") or
            std.mem.eql(u8, name, "__complete")) continue;
        var arena, const o = try expectParse(&.{name});
        defer arena.deinit();
        try testing.expectEqualStrings(name, @tagName(o.command));
    }
}

test "unknown command" {
    try expectUsage(&.{"deploy"}, "unknown command 'deploy'");
}

test "global options before and after the command" {
    var arena, const o = try expectParse(&.{ "-f", "a.yaml", "apply", "-p", "default", "--profile=pro", "--var", "email=me@x.y", "--var=k=v=w", "-y" });
    defer arena.deinit();
    try testing.expectEqual(Command.apply, o.command);
    try testing.expectEqualStrings("a.yaml", o.file.?);
    try testing.expectEqual(@as(usize, 2), o.profiles.len);
    try testing.expectEqualStrings("default", o.profiles[0]);
    try testing.expectEqualStrings("pro", o.profiles[1]);
    try testing.expectEqualStrings("email", o.vars[0].name);
    try testing.expectEqualStrings("me@x.y", o.vars[0].value);
    try testing.expectEqualStrings("k", o.vars[1].name);
    try testing.expectEqualStrings("v=w", o.vars[1].value);
    try testing.expect(o.yes);
}

test "short option clusters and attached values" {
    var arena, const o = try expectParse(&.{ "apply", "-yfconf.yaml", "-pgame" });
    defer arena.deinit();
    try testing.expect(o.yes);
    try testing.expectEqualStrings("conf.yaml", o.file.?);
    try testing.expectEqualStrings("game", o.profiles[0]);
}

test "stdin as file" {
    var arena, const o = try expectParse(&.{ "validate", "-f", "-" });
    defer arena.deinit();
    try testing.expectEqualStrings("-", o.file.?);
}

test "enum options" {
    var arena, const o = try expectParse(&.{ "plan", "--secrets=skip", "--sudo", "never", "--color", "never" });
    defer arena.deinit();
    try testing.expectEqual(Color.never, o.color);
    try expectUsage(&.{ "facts", "--color=rainbow" }, "invalid value 'rainbow' for '--color' (expected auto, always, never)");
    try testing.expectEqual(SecretsMode.skip, o.secrets);
    try testing.expectEqual(SudoMode.never, o.sudo);
    try expectUsage(&.{ "plan", "--sudo=always" }, "invalid value 'always' for '--sudo' (expected auto, never)");
}

test "plan implies dry-run" {
    var arena, const o = try expectParse(&.{ "plan", "--only", "a", "--only=b", "--skip", "c", "--from", "d", "--keep-going", "--no-diff" });
    defer arena.deinit();
    try testing.expect(o.dry_run);
    try testing.expectEqual(@as(usize, 2), o.only.len);
    try testing.expectEqualStrings("c", o.skip[0]);
    try testing.expectEqualStrings("d", o.from.?);
    try testing.expect(o.keep_going and o.no_diff);
}

test "render takes exactly one id" {
    var arena, const o = try expectParse(&.{ "render", "gitconfig", "--platform", "linux.apt" });
    defer arena.deinit();
    try testing.expectEqualStrings("gitconfig", o.render_id.?);
    try testing.expectEqualStrings("linux.apt", o.platform.?);
    try expectUsage(&.{"render"}, "'render' expects exactly one action id");
    try expectUsage(&.{ "render", "a", "b" }, "'render' expects exactly one action id");
}

test "double dash ends options" {
    var arena, const o = try expectParse(&.{ "render", "--", "-weird-id" });
    defer arena.deinit();
    try testing.expectEqualStrings("-weird-id", o.render_id.?);
}

test "help flag wins" {
    var arena, const o = try expectParse(&.{ "apply", "-y", "-i", "-h" });
    defer arena.deinit();
    try testing.expectEqual(Command.help, o.command);
}

test "confirmation flag rules" {
    try expectUsage(&.{ "apply", "-y", "-i" }, "'--yes' and '--interactive' cannot be used together");
    try expectUsage(&.{ "apply", "-n", "-y" }, "'--yes' has no effect with '--dry-run'");
    try expectUsage(&.{ "plan", "-i" }, "option '--interactive' is not valid with 'plan'");
    var arena, const o = try expectParse(&.{ "apply", "-i" });
    defer arena.deinit();
    try testing.expect(o.interactive and !o.dry_run);
}

test "platform only for dry runs" {
    try expectUsage(&.{ "apply", "--platform", "macos" }, "'--platform' is only allowed with plan, list or render");
    try expectUsage(&.{ "facts", "--platform", "macos" }, "option '--platform' is not valid with 'facts'");
    var arena, const o = try expectParse(&.{ "apply", "-n", "--platform", "macos" });
    defer arena.deinit();
    try testing.expect(o.dry_run);
}

test "option validity per command" {
    try expectUsage(&.{ "validate", "--reveal" }, "option '--reveal' is not valid with 'validate'");
    try expectUsage(&.{ "plan", "--json" }, "option '--json' is not valid with 'plan'");
    try expectUsage(&.{ "list", "--only", "x" }, "option '--only' is not valid with 'list'");
    var arena, const o = try expectParse(&.{ "secrets", "--reveal" });
    defer arena.deinit();
    try testing.expect(o.reveal);
}

test "malformed options" {
    try expectUsage(&.{"--nope"}, "unknown option '--nope'");
    try expectUsage(&.{"-z"}, "unknown option '-z'");
    try expectUsage(&.{ "apply", "-f" }, "option '--file' requires a value");
    try expectUsage(&.{ "apply", "--yes=1" }, "option '--yes' does not take a value");
    try expectUsage(&.{ "apply", "--file=" }, "option '--file' requires a non-empty value");
    try expectUsage(&.{ "apply", "-f", "a", "-f", "b" }, "option '--file' given more than once");
    try expectUsage(&.{ "apply", "--var", "novalue" }, "invalid --var 'novalue' (expected key=value)");
    try expectUsage(&.{ "apply", "--var", "=v" }, "invalid --var '=v' (expected key=value)");
    try expectUsage(&.{ "version", "extra" }, "unexpected argument 'extra'");
}

test "fuzz: parse never crashes and upholds invariants" {
    try testing.fuzz({}, fuzzParse, .{});
}

test "fuzz: parse of real tokens upholds invariants" {
    try testing.fuzz({}, fuzzParseTokens, .{});
}

/// Raw bytes: arguments separated by NUL, like a real argv.
fn fuzzParse(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];

    var args_buf: [256][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, input, 0);
    while (it.next()) |a| : (n += 1) args_buf[n] = a;
    try checkParse(args_buf[0..n]);
}

/// Arguments mostly drawn from real commands, options and values, so the
/// fuzzer reaches the per-command validation rules.
fn fuzzParseTokens(_: void, smith: *testing.Smith) anyerror!void {
    const vocab = [_][]const u8{
        "apply",     "plan",      "validate",      "list",       "facts",        "render",
        "secrets",   "version",   "help",          "-y",         "-i",           "-n",
        "-h",        "-yf",       "-f",            "-p",         "-fconf",       "--json",
        "--var",     "--color",   "--color=never", "--platform", "--only",       "--skip",
        "--from",    "--secrets", "--sudo",        "--reveal",   "--keep-going", "--no-diff",
        "--dry-run", "--yes",     "--interactive", "--help",     "--file=",      "--",
        "-",         "x",         "k=v",           "=v",         "json",         "skip",
        "never",     "linux.apt",
    };
    var args: [12][]const u8 = undefined;
    var scratch: [12][8]u8 = undefined;
    var n: usize = 0;
    while (n < args.len and !smith.eos()) : (n += 1) {
        if (smith.boolWeighted(4, 1)) {
            args[n] = vocab[smith.index(vocab.len)];
        } else {
            args[n] = scratch[n][0..smith.slice(&scratch[n])];
        }
    }
    try checkParse(args[0..n]);
}

fn checkParse(args: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const o = parse(arena.allocator(), args, &diag) catch |err| switch (err) {
        error.Usage => return testing.expect(diag.message.len > 0),
        error.OutOfMemory => return err,
    };
    // `-h` short-circuits validation: the other options are ignored.
    if (o.command == .help) return;
    try testing.expect(!(o.yes and o.interactive));
    if (o.command == .plan) try testing.expect(o.dry_run);
    if (o.command == .render) try testing.expect(o.render_id != null);
    if (o.platform != null) try testing.expect(o.dry_run or o.command == .list or o.command == .render);
    if (o.reveal) try testing.expectEqual(Command.secrets, o.command);
}

test "completion commands" {
    {
        var arena, const o = try expectParse(&.{ "completion", "zsh" });
        defer arena.deinit();
        try testing.expectEqual(Command.completion, o.command);
        try testing.expectEqual(Shell.zsh, o.shell);
    }
    {
        var arena, const o = try expectParse(&.{ "-f", "x.yaml", "-p", "work", "__complete", "ids" });
        defer arena.deinit();
        try testing.expectEqual(Command.__complete, o.command);
        try testing.expectEqual(Completable.ids, o.completable);
        try testing.expectEqualStrings("work", o.profiles[0]);
    }
    try expectUsage(&.{"completion"}, "'completion' expects a shell (bash, zsh, fish)");
    try expectUsage(&.{ "completion", "tcsh" }, "unsupported shell 'tcsh' (expected bash, zsh, fish)");
    try expectUsage(&.{ "__complete", "x" }, "'__complete' expects one of profiles, ids, vars, platforms");
    try expectUsage(&.{ "completion", "bash", "-y" }, "option '--yes' is not valid with 'completion'");
}
