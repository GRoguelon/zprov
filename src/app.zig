//! Glue between the command line and the core: locating and loading the
//! configuration, rendering diagnostics, and the read-only commands.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("cli.zig");
const config = @import("config.zig");
const resolve = @import("resolve.zig");
const check = @import("check.zig");
const context = @import("context.zig");
const template = @import("template.zig");
const checks = @import("checks.zig");
const system = @import("system.zig");
const execute = @import("execute.zig");
const secrets_mod = @import("secrets.zig");
const apply_mod = @import("apply.zig");
const suggest = @import("suggest.zig");
const yaml = @import("yaml.zig");
const facts_mod = @import("facts.zig");
const platform = @import("platform.zig");
const style = @import("style.zig");
const progress_mod = @import("progress.zig");
const completion = @import("completion.zig");
const interrupt = @import("interrupt.zig");
const Style = style.Style;

/// Configuration files larger than this are rejected.
const max_config_size = 16 * 1024 * 1024;

pub const Context = struct {
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    /// Colors for stdout and stderr, decided separately (one may be a
    /// terminal and the other a file).
    out: Style = .plain,
    err: Style = .plain,
    /// stdout is a terminal that understands cursor movement: `apply` can
    /// show a live status line.
    live: bool = false,
};

pub const Loaded = struct {
    path: []const u8,
    source: []const u8,
    config: config.Config,
    resolved: resolve.Resolved,
};

/// Exit codes come from the spec; any I/O failure while writing output is
/// returned as an error instead.
pub fn run(ctx: Context, opts: cli.Options) !cli.ExitCode {
    return switch (opts.command) {
        .validate => validate(ctx, opts),
        .list => list(ctx, opts),
        .facts => facts(ctx, opts),
        .render => renderCommand(ctx, opts),
        .plan => plan(ctx, opts),
        .secrets => secretsCommand(ctx, opts),
        .apply => if (opts.dry_run) plan(ctx, opts) else applyCommand(ctx, opts),
        .__complete => complete(ctx, opts),
        else => unreachable,
    };
}

/// Names for shell completion, one per line.
fn complete(ctx: Context, opts: cli.Options) !cli.ExitCode {
    if (opts.completable == .platforms) {
        try completion.writePlatforms(ctx.stdout);
        return .ok;
    }
    const loaded = (try load(ctx, opts)) orelse return .usage;
    switch (opts.completable) {
        .profiles => for (loaded.config.profiles) |p| try ctx.stdout.print("{s}\n", .{p.name.value}),
        // Only ids written in the file: `default#7` is not worth offering.
        .ids => for (loaded.resolved.steps) |s| {
            if (s.action.id != null) try ctx.stdout.print("{s}\n", .{s.id});
        },
        .vars => for (loaded.resolved.vars) |v| try ctx.stdout.print("{s}\n", .{v.name}),
        .platforms => unreachable,
    }
    return .ok;
}

fn validate(ctx: Context, opts: cli.Options) !cli.ExitCode {
    const loaded = (try load(ctx, opts)) orelse return .usage;
    if (!try checkSources(ctx, loaded)) return .usage;
    var actions: usize = 0;
    for (loaded.config.profiles) |p| actions += p.actions.len;
    try ctx.stdout.print("{f} {s}: {d} profile{s}, {d} action{s}\n", .{
        ctx.out.paint(.ok, "✓"),
        loaded.path,
        loaded.config.profiles.len,
        plural(loaded.config.profiles.len),
        actions,
        plural(actions),
    });
    return .ok;
}

/// Path of a `source:` file: relative paths are relative to the
/// configuration file's directory (or the current one for stdin).
fn sourcePath(ctx: Context, config_path: []const u8, src: []const u8) Allocator.Error![]const u8 {
    if (std.fs.path.isAbsolute(src) or std.mem.eql(u8, config_path, "<stdin>")) return src;
    return system.joinPath(ctx.arena, std.fs.path.dirname(config_path) orelse ".", src);
}

/// Every `source:` file must be readable; templated ones are checked like
/// inline templates. Problems are reported; returns false if any.
fn checkSources(ctx: Context, loaded: Loaded) !bool {
    for (loaded.config.profiles) |p| for (p.actions) |a| {
        const file = switch (a.kind) {
            .file => |f| f,
            else => continue,
        };
        const src = file.source orelse continue;
        const path = try sourcePath(ctx, loaded.path, src.value);
        const body = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(max_config_size)) catch |err| {
            const message = try std.fmt.allocPrint(ctx.arena, "cannot read source '{s}': {t}", .{ path, err });
            try report(ctx.stderr, ctx.err, loaded.path, loaded.source, .{ .pos = src.pos, .message = message });
            return false;
        };
        if (!file.template) continue;
        var diag: yaml.Diagnostic = .{};
        check.sourceTemplate(ctx.arena, loaded.config, p.name.value, body, &diag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try report(ctx.stderr, ctx.err, path, body, diag);
                return false;
            },
        };
    };
    return true;
}

fn list(ctx: Context, opts: cli.Options) !cli.ExitCode {
    const loaded = (try load(ctx, opts)) orelse return .usage;
    const f = (try machineFacts(ctx, opts)) orelse return .usage;
    const scope = try context.rootScope(
        ctx.arena,
        loaded.resolved,
        f,
        try context.fromEnviron(ctx.arena, ctx.environ),
        try context.placeholderSecrets(ctx.arena, loaded.resolved.secrets),
    );
    try writePlan(ctx.stdout, ctx.out, loaded.config, loaded.resolved, .{ .arena = ctx.arena, .facts = f, .scope = &scope });
    return .ok;
}

/// Facts of this machine, or of the platform given with `--platform`.
/// An invalid `--platform` is reported and yields null.
fn machineFacts(ctx: Context, opts: cli.Options) !?facts_mod.Facts {
    const detected = try facts_mod.detectSystem(ctx.arena, ctx.io, ctx.environ);
    const text = opts.platform orelse return detected;
    var message: []const u8 = "";
    const s = platform.parse(ctx.arena, text, &message) catch |err| switch (err) {
        error.InvalidSelector => {
            try ctx.stderr.print("zprov: --platform: {s}\n", .{message});
            return null;
        },
        error.OutOfMemory => return err,
    };
    if (s.isDefault()) {
        try ctx.stderr.writeAll("zprov: --platform: 'default' is not a platform\n");
        return null;
    }
    return try facts_mod.simulate(ctx.arena, detected, s);
}

pub const Status = checks.Status;
pub const Machine = checks.Machine;
pub const stepStatus = checks.stepStatus;

fn writePlatform(w: *Io.Writer, f: facts_mod.Facts) Io.Writer.Error!void {
    try w.print("{t}", .{f.os});
    if (f.wsl) try w.writeAll(" (wsl)");
    if (f.distro.len > 0) try w.print(" {s}", .{f.distro});
    try w.print(" {s}", .{f.arch});
    if (f.pkg) |pkg| try w.print(", {s}", .{pkg});
}

/// `  12 ~ gitconfig   file      `: number, mark, id padded to `id_width`,
/// and the action type.
fn writeStepStart(w: *Io.Writer, st: Style, n: usize, mark: style.Painted, s: resolve.Step, id_width: usize) Io.Writer.Error!void {
    try st.start(w, .dim);
    try w.print("  {d:>3}", .{n});
    try st.end(w);
    try w.print(" {f} {s}", .{ mark, s.id });
    try w.splatByteAll(' ', id_width - s.id.len + 2);
    const kind = @tagName(s.action.kind);
    try w.print("{f}", .{st.paint(.dim, kind)});
    try w.splatByteAll(' ', 10 -| kind.len);
}

/// The profile list followed by the resolved steps, each marked with
/// whether it applies to the machine described by `f`.
pub fn writePlan(w: *Io.Writer, st: Style, cfg: config.Config, r: resolve.Resolved, m: Machine) (Io.Writer.Error || Allocator.Error)!void {
    const f = m.facts;
    try w.print("{f}\n", .{st.paint(.bold, "Profiles:")});
    for (cfg.profiles) |p| {
        try w.print("  {f}", .{st.paint(.bold, p.name.value)});
        if (p.extends.len > 0) {
            try w.writeAll(" (extends ");
            for (p.extends, 0..) |ext, k| try w.print("{s}{s}", .{ if (k > 0) ", " else "", ext.value });
            try w.writeByte(')');
        }
        if (p.description) |desc| {
            try st.start(w, .dim);
            try w.print(" — {s}", .{desc.value});
            try st.end(w);
        }
        try w.writeByte('\n');
    }

    var applying: usize = 0;
    for (r.steps) |s| {
        if (try stepStatus(m, s.action.*) == .applies) applying += 1;
    }
    try w.writeByte('\n');
    try st.start(w, .bold);
    try w.writeAll("Plan for ");
    for (r.profiles, 0..) |p, k| try w.print("{s}{s}", .{ if (k > 0) ", " else "", p.name.value });
    try w.writeAll(" on ");
    try writePlatform(w, f);
    try st.end(w);
    try w.print(" ({d} step{s}, {d} appl{s}):\n", .{ r.steps.len, plural(r.steps.len), applying, if (applying == 1) "ies" else "y" });

    var id_width: usize = 0;
    for (r.steps) |s| id_width = @max(id_width, s.id.len);
    for (r.steps, 1..) |s, n| {
        const status = try stepStatus(m, s.action.*);
        const mark = switch (status) {
            .applies => st.paint(.ok, "✓"),
            .skipped => st.paint(.dim, "○"),
            .unknown, .pending => st.paint(.unknown, "?"),
        };
        try writeStepStart(w, st, n, mark, s, id_width);
        try describe(w, s.action.*, f);
        if (s.action.platforms.len > 0) {
            try st.start(w, .dim);
            try w.writeAll("  [");
            for (s.action.platforms, 0..) |sel, k| try w.print("{s}{f}", .{ if (k > 0) ", " else "", sel });
            try w.writeByte(']');
            try st.end(w);
        }
        switch (status) {
            .applies => {},
            .skipped, .unknown, .pending => |why| {
                try st.start(w, .dim);
                try w.print("  — {s}", .{why});
                try st.end(w);
            },
        }
        try w.writeByte('\n');
    }
}

/// The steps `--only`, `--skip` and `--from` select. Unknown ids are
/// reported and yield null.
fn selectSteps(ctx: Context, opts: cli.Options, steps: []const resolve.Step) !?[]const bool {
    const selected = try ctx.arena.alloc(bool, steps.len);
    @memset(selected, opts.only.len == 0);
    const ids = try ctx.arena.alloc([]const u8, steps.len);
    for (steps, ids) |s, *o| o.* = s.id;
    const lists = [_]struct { []const []const u8, bool }{ .{ opts.only, true }, .{ opts.skip, false } };
    for (lists) |entry| for (entry[0]) |id| {
        const i = for (ids, 0..) |known, k| {
            if (std.mem.eql(u8, known, id)) break k;
        } else {
            try reportUnknownId(ctx, id, ids);
            return null;
        };
        selected[i] = entry[1];
    };
    if (opts.from) |id| {
        const start = for (ids, 0..) |known, k| {
            if (std.mem.eql(u8, known, id)) break k;
        } else {
            try reportUnknownId(ctx, id, ids);
            return null;
        };
        @memset(selected[0..start], false);
    }
    return selected;
}

fn reportUnknownId(ctx: Context, id: []const u8, ids: []const []const u8) !void {
    if (suggest.closest(id, ids)) |s| {
        try ctx.stderr.print("zprov: no action '{s}' in the selected profiles (did you mean '{s}'?)\n", .{ id, s });
    } else try ctx.stderr.print("zprov: no action '{s}' in the selected profiles\n", .{id});
}

/// Everything `plan` and `apply` share: the loaded config, the selected
/// steps, the checker and the outcomes of the checks (already printed).
const Planned = struct {
    loaded: Loaded,
    steps: []const resolve.Step,
    outcomes: []const checks.Outcome,
    summary: PlanSummary,
    checker: *checks.Checker,
    real: *system.RealSystem,
    resolver: *secrets_mod.Resolver,
};

fn planSteps(ctx: Context, opts: cli.Options) !?Planned {
    const loaded = (try load(ctx, opts)) orelse return null;
    const f = (try machineFacts(ctx, opts)) orelse return null;
    const selected = (try selectSteps(ctx, opts, loaded.resolved.steps)) orelse return null;
    const real = try ctx.arena.create(system.RealSystem);
    real.* = .{ .io = ctx.io, .environ = ctx.environ, .gpa = ctx.arena };
    // Secrets are fetched when a step first needs them; never for a
    // simulated platform or with --secrets skip.
    const use_placeholders = opts.secrets == .skip or opts.platform != null;
    const resolver = try ctx.arena.create(secrets_mod.Resolver);
    resolver.* = .{
        .arena = ctx.arena,
        .sys = real.system(),
        .facts = f,
        .secrets = loaded.resolved.secrets,
        .bw_session = env(ctx, "BW_SESSION"),
    };
    const scope = try ctx.arena.create(template.Scope);
    scope.* = try context.rootScope(
        ctx.arena,
        loaded.resolved,
        f,
        try context.fromEnviron(ctx.arena, ctx.environ),
        if (use_placeholders)
            try context.placeholderSecrets(ctx.arena, loaded.resolved.secrets)
        else
            try context.lazySecrets(ctx.arena, resolver),
    );
    const checker = try ctx.arena.create(checks.Checker);
    checker.* = .{
        .arena = ctx.arena,
        .sys = real.system(),
        .machine = .{ .arena = ctx.arena, .facts = f, .scope = scope },
        .home = if (f.home.len > 0) f.home else "/",
        .config_dir = if (std.mem.eql(u8, loaded.path, "<stdin>")) "." else std.fs.path.dirname(loaded.path) orelse ".",
        .simulated = opts.platform != null,
    };

    const w = ctx.stdout;
    const st = ctx.out;
    try w.print("{f} {f} profile ", .{ st.paint(.bold, "zprov"), st.paint(.dim, "·") });
    for (loaded.resolved.profiles, 0..) |p, k| try w.print("{s}{f}", .{ if (k > 0) ", " else "", st.paint(.bold, p.name.value) });
    try w.print(" {f} ", .{st.paint(.dim, "·")});
    try writePlatform(w, f);
    if (opts.platform != null) try w.print(" {f}", .{st.paint(.change, "(simulated)")});
    try w.writeByte('\n');
    if (loaded.resolved.secrets.len > 0) {
        try w.print("{f}  ", .{st.paint(.dim, "secrets")});
        if (use_placeholders) {
            try w.print("{d} replaced by placeholders ({s})\n", .{ loaded.resolved.secrets.len, if (opts.platform != null) "simulated platform" else "--secrets skip" });
        } else try w.print("{d} fetched when first needed\n", .{loaded.resolved.secrets.len});
    }
    try w.writeByte('\n');

    const steps = loaded.resolved.steps;
    const outcomes = try ctx.arena.alloc(checks.Outcome, steps.len);
    for (steps, outcomes, selected) |s, *o, sel| {
        o.* = if (sel) try checker.check(s.action.*) else .{ .skipped = "not selected" };
    }
    const summary = try writeOutcomes(w, st, loaded.path, steps, outcomes, f, !opts.no_diff, resolver);
    return .{ .loaded = loaded, .steps = steps, .outcomes = outcomes, .summary = summary, .checker = checker, .real = real, .resolver = resolver };
}

fn plan(ctx: Context, opts: cli.Options) !cli.ExitCode {
    const p = (try planSteps(ctx, opts)) orelse return .usage;
    if (p.summary.failed > 0) return .failed;
    return if (p.summary.changes + p.summary.unknown > 0) .changes else .ok;
}

fn applyCommand(ctx: Context, opts: cli.Options) !cli.ExitCode {
    const tty = Io.File.stdin().isTty(ctx.io) catch false;
    if (!opts.yes and !tty) {
        try ctx.stderr.writeAll("zprov: confirmation needed but stdin is not a terminal; use -y to apply without asking\n");
        return .usage;
    }
    const p = (try planSteps(ctx, opts)) orelse return .usage;
    if (p.summary.failed > 0) {
        try ctx.stdout.print("\n{f}\n", .{ctx.out.paint(.failed, "Some checks failed; fix them before applying. Nothing was changed.")});
        return .failed;
    }

    // From here on, password managers may ask to sign in on the terminal.
    p.resolver.interactive = tty;
    var executor: execute.Executor = .{
        .checker = p.checker,
        .sudo_mode = switch (opts.sudo) {
            .auto => .auto,
            .never => .never,
        },
        .tmp_dir = env(ctx, "TMPDIR") orelse "/tmp",
    };
    var progress: progress_mod.Progress = .{
        .w = ctx.stdout,
        .st = ctx.out,
        .width = progress_mod.terminalWidth(Io.File.stdout()) orelse 80,
        .tty = Io.File.stdout(),
        .masker = p.resolver,
    };
    if (ctx.live) {
        executor.progress = &progress;
        progress_mod.watchResize();
        interrupt.clear_line_on_abort = true;
    }
    var buf: [256]u8 = undefined;
    var stdin_reader = Io.File.stdin().reader(ctx.io, &buf);
    const sum = try apply_mod.run(
        ctx.stdout,
        if (tty) &stdin_reader.interface else null,
        p.steps,
        p.outcomes,
        p.checker,
        &executor,
        .{
            .confirm = if (opts.yes) .never else if (opts.interactive) .each else .once,
            .keep_going = opts.keep_going,
            .show_diff = !opts.no_diff,
            .config_path = p.loaded.path,
            .masker = p.resolver,
            .style = ctx.out,
            .progress = if (ctx.live) &progress else null,
        },
    );
    return switch (sum.result) {
        .up_to_date => .ok,
        .applied => if (sum.applied > 0) .changes else .ok,
        .failed => .failed,
        .aborted => .aborted,
        .interrupted => .interrupted,
    };
}

pub const PlanSummary = struct {
    changes: usize = 0,
    /// Steps that will run or could not be checked (`?`).
    unknown: usize = 0,
    in_sync: usize = 0,
    skipped: usize = 0,
    failed: usize = 0,
};

/// One line per step with its outcome, diffs indented below, then a
/// summary line.
pub fn writeOutcomes(
    w: *Io.Writer,
    st: Style,
    config_path: []const u8,
    steps: []const resolve.Step,
    outcomes: []const checks.Outcome,
    f: facts_mod.Facts,
    show_diff: bool,
    masker: ?*const secrets_mod.Resolver,
) Io.Writer.Error!PlanSummary {
    const masked = secrets_mod.Resolver.writeMasked;
    var sum: PlanSummary = .{};
    var id_width: usize = 0;
    for (steps) |s| id_width = @max(id_width, s.id.len);
    for (steps, outcomes, 1..) |s, o, n| {
        try writeStepStart(w, st, n, outcomeMark(st, o), s, id_width);
        try describe(w, s.action.*, f);
        try w.writeAll("  ");
        switch (o) {
            .in_sync => {
                try w.print("{f}\n", .{st.paint(.dim, "— up to date")});
                sum.in_sync += 1;
            },
            .create, .change => |ch| {
                try w.writeAll("— ");
                try masked(masker, w, ch.summary);
                try w.writeByte('\n');
                sum.changes += 1;
                if (show_diff) if (ch.diff) |d| try apply_mod.writeDiff(w, st, d.text, masker);
            },
            .unknown => |why| {
                try w.writeAll("— ");
                try masked(masker, w, why);
                try w.writeByte('\n');
                sum.unknown += 1;
            },
            .pending => |p| {
                try w.writeAll("— ");
                try masked(masker, w, p.message);
                try w.writeByte('\n');
                sum.unknown += 1;
            },
            .skipped => |why| {
                try st.start(w, .dim);
                try w.print("— skipped: {s}", .{why});
                try st.end(w);
                try w.writeByte('\n');
                sum.skipped += 1;
            },
            .failed => |fail| {
                try w.print("{f}\n        ", .{st.paint(.failed, "— failed")});
                if (fail.pos) |pos| try w.print("{s}:{d}:{d}: ", .{ config_path, pos.line, pos.col });
                try st.start(w, .removed);
                try masked(masker, w, fail.message);
                try st.end(w);
                try w.writeByte('\n');
                sum.failed += 1;
            },
        }
    }
    try writePlanSummary(w, st, sum);
    return sum;
}

/// The status mark of an outcome, colored by what it means.
pub fn outcomeMark(st: Style, o: checks.Outcome) style.Painted {
    return switch (o) {
        .in_sync => st.paint(.ok, "✓"),
        .create => st.paint(.create, "+"),
        .change => st.paint(.change, "~"),
        .unknown, .pending => st.paint(.unknown, "?"),
        .skipped => st.paint(.dim, "○"),
        .failed => st.paint(.failed, "✗"),
    };
}

/// `Plan: 3 to change, 1 unknown, …`; counts above zero take the color of
/// their mark.
fn writePlanSummary(w: *Io.Writer, st: Style, sum: PlanSummary) Io.Writer.Error!void {
    try w.print("\n{f} ", .{st.paint(.bold, "Plan:")});
    const parts = [_]struct { usize, []const u8, style.Role }{
        .{ sum.changes, "to change", .change },
        .{ sum.unknown, "unknown", .unknown },
        .{ sum.in_sync, "up to date", .ok },
        .{ sum.skipped, "skipped", .dim },
        .{ sum.failed, "failed", .failed },
    };
    for (parts, 0..) |part, k| {
        const count, const label, const role = part;
        if (role == .failed and count == 0) continue;
        if (k > 0) try w.writeAll(", ");
        try st.start(w, if (count == 0) .dim else role);
        try w.print("{d} {s}", .{ count, label });
        try st.end(w);
    }
    try w.writeByte('\n');
}

/// Fetch every secret of the selected profiles and report each one.
fn secretsCommand(ctx: Context, opts: cli.Options) !cli.ExitCode {
    const loaded = (try load(ctx, opts)) orelse return .usage;
    const f = try facts_mod.detectSystem(ctx.arena, ctx.io, ctx.environ);
    const all = loaded.resolved.secrets;
    if (all.len == 0) {
        try ctx.stdout.writeAll("No secrets in the selected profiles.\n");
        return .ok;
    }
    var real: system.RealSystem = .{ .io = ctx.io, .environ = ctx.environ, .gpa = ctx.arena };
    var resolver: secrets_mod.Resolver = .{
        .arena = ctx.arena,
        .sys = real.system(),
        .facts = f,
        .secrets = all,
        .bw_session = env(ctx, "BW_SESSION"),
        .interactive = Io.File.stdin().isTty(ctx.io) catch false,
    };
    var width: usize = 0;
    for (all) |s| width = @max(width, s.name.len);
    var failed: usize = 0;
    const w = ctx.stdout;
    for (all) |s| {
        try w.print("  {s}", .{s.name});
        try w.splatByteAll(' ', width - s.name.len + 2);
        if (facts_mod.choose(s.source.choices, f)) |i| {
            if (s.source.choices[i].value) |source| try w.print("{s:<12}", .{switch (source) {
                .onepassword => "1password",
                .bitwarden => "bitwarden",
                .keychain => "keychain",
                .secret_tool => "secret-tool",
                .command => "command",
            }}) else try w.print("{s:<12}", .{"-"});
        } else try w.print("{s:<12}", .{"-"});
        try w.flush();
        if (resolver.get(s.name)) |value| {
            try w.print("{f} {s}\n", .{ ctx.out.paint(.ok, "✓"), if (opts.reveal) value else secrets_mod.mask_text });
        } else |err| switch (err) {
            error.Unavailable => {
                try w.print("{f} {f}\n", .{ ctx.out.paint(.failed, "✗"), ctx.out.paint(.removed, resolver.reason) });
                failed += 1;
            },
            error.OutOfMemory => return err,
        }
    }
    return if (failed > 0) .secrets else .ok;
}

fn renderCommand(ctx: Context, opts: cli.Options) !cli.ExitCode {
    const loaded = (try load(ctx, opts)) orelse return .usage;
    const id = opts.render_id.?;
    const step = for (loaded.resolved.steps) |s| {
        if (std.mem.eql(u8, s.id, id)) break s;
    } else {
        const ids = try ctx.arena.alloc([]const u8, loaded.resolved.steps.len);
        for (loaded.resolved.steps, ids) |s, *o| o.* = s.id;
        if (suggest.closest(id, ids)) |s| {
            try ctx.stderr.print("zprov: no action '{s}' in the selected profiles (did you mean '{s}'?)\n", .{ id, s });
        } else try ctx.stderr.print("zprov: no action '{s}' in the selected profiles\n", .{id});
        return .usage;
    };
    const file = switch (step.action.kind) {
        .file => |f| f,
        else => |kind| {
            try ctx.stderr.print("zprov: action '{s}' has type '{t}'; render only works on file actions\n", .{ id, kind });
            return .usage;
        },
    };

    // The body: inline content, or a source file relative to the config.
    var body_path = loaded.path;
    var body_source = loaded.source;
    const body: config.Text = if (file.content) |c| c else if (file.source) |src| blk: {
        const path = try sourcePath(ctx, loaded.path, src.value);
        const found = (try readFile(ctx, path, true)) orelse return .failed;
        body_path = found.path;
        body_source = found.source;
        break :blk .{ .value = found.source, .pos = .{ .line = 1, .col = 1 }, .style = .literal, .indent = 0 };
    } else {
        try ctx.stderr.print("zprov: '{s}' has no content to render\n", .{id});
        return .usage;
    };
    if (!file.template) {
        try ctx.stdout.writeAll(body.value);
        return .ok;
    }

    const f = (try machineFacts(ctx, opts)) orelse return .usage;
    const scope = try context.rootScope(
        ctx.arena,
        loaded.resolved,
        f,
        try context.fromEnviron(ctx.arena, ctx.environ),
        try context.placeholderSecrets(ctx.arena, loaded.resolved.secrets),
    );
    var tdiag: template.Diagnostic = .{};
    const ev: template.Evaluator = .{ .arena = ctx.arena, .diag = &tdiag };
    const out = if (template.parse(ctx.arena, body.value, &tdiag)) |t| template.render(ev, t, &scope) else |err| err;
    const text = out catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const pos = if (file.content != null) body.locate(tdiag.offset) else offsetPos(body.value, tdiag.offset);
            try report(ctx.stderr, ctx.err, body_path, body_source, .{ .pos = pos, .message = tdiag.message });
            return .failed;
        },
    };
    try ctx.stdout.writeAll(text);
    return .ok;
}

/// Line and column (1-based) of byte `offset` in `text`.
fn offsetPos(text: []const u8, offset: usize) config.Pos {
    const before = text[0..@min(offset, text.len)];
    const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
    return .{ .line = std.mem.countScalar(u8, before, '\n') + 1, .col = before.len - line_start + 1 };
}

fn facts(ctx: Context, opts: cli.Options) !cli.ExitCode {
    const f = try facts_mod.detectSystem(ctx.arena, ctx.io, ctx.environ);
    if (opts.json) {
        try ctx.stdout.print("{f}\n", .{std.json.fmt(f, .{ .whitespace = .indent_2 })});
    } else {
        try writeFacts(ctx.stdout, f);
    }
    return .ok;
}

/// `name  value` lines, one per fact, as referenced in templates
/// (`facts.<name>`). Missing values print as `-`.
pub fn writeFacts(w: *Io.Writer, f: facts_mod.Facts) Io.Writer.Error!void {
    const info = @typeInfo(facts_mod.Facts).@"struct";
    var width: usize = 0;
    inline for (info.field_names) |name| width = @max(width, name.len);
    inline for (info.field_names) |name| {
        const value = @field(f, name);
        try w.writeAll(name);
        try w.splatByteAll(' ', width - name.len + 2);
        switch (@TypeOf(value)) {
            []const u8 => try w.writeAll(if (value.len == 0) "-" else value),
            ?[]const u8 => try w.writeAll(value orelse "-"),
            bool => try w.writeAll(if (value) "true" else "false"),
            platform.Os => try w.writeAll(@tagName(value)),
            []const []const u8 => {
                if (value.len == 0) try w.writeAll("-");
                for (value, 0..) |item, k| try w.print("{s}{s}", .{ if (k > 0) ", " else "", item });
            },
            else => @compileError("no rendering for fact '" ++ name ++ "'"),
        }
        try w.writeByte('\n');
    }
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// One-line summary of what an action manages. For per-platform values,
/// the choice for `f` is shown when there is one.
pub fn describe(w: *Io.Writer, a: config.Action, f: ?facts_mod.Facts) Io.Writer.Error!void {
    switch (a.kind) {
        .install, .uninstall => |pkgs| try describeChoices([]const config.Text, w, pkgs.choices, f, writeTexts),
        .service => |svc| try describeChoices(config.Text, w, svc.name.choices, f, writeText),
        .file => |file| try w.writeAll(file.path.value),
        .edit => |e| try w.writeAll(e.path.value),
        .delete => |d| try w.writeAll(d.path.value),
        .run => |r| try writeCommand(w, r.command),
    }
}

fn describeChoices(
    comptime T: type,
    w: *Io.Writer,
    choices: []const config.ByPlatform(T).Choice,
    f: ?facts_mod.Facts,
    comptime write: fn (*Io.Writer, T) Io.Writer.Error!void,
) Io.Writer.Error!void {
    if (choices.len == 1 and choices[0].selector.isDefault()) {
        if (choices[0].value) |v| try write(w, v);
        return;
    }
    if (f) |machine| if (facts_mod.choose(choices, machine)) |i| {
        if (choices[i].value) |v| {
            try write(w, v);
            return w.print(" ({f})", .{choices[i].selector});
        }
    };
    for (choices, 0..) |c, k| {
        try w.print("{s}{f}: ", .{ if (k > 0) "; " else "", c.selector });
        if (c.value) |v| try write(w, v) else try w.writeAll("~");
    }
}

fn writeText(w: *Io.Writer, t: config.Text) Io.Writer.Error!void {
    try w.writeAll(t.value);
}

fn writeTexts(w: *Io.Writer, list_value: []const config.Text) Io.Writer.Error!void {
    for (list_value, 0..) |t, k| try w.print("{s}{s}", .{ if (k > 0) ", " else "", t.value });
}

fn writeCommand(w: *Io.Writer, cmd: config.Command) Io.Writer.Error!void {
    const max = 60;
    switch (cmd) {
        .shell => |t| {
            const first_line = t.value[0 .. std.mem.findScalar(u8, t.value, '\n') orelse t.value.len];
            if (first_line.len > max or first_line.len < t.value.len) {
                try w.print("{s}…", .{first_line[0..@min(first_line.len, max)]});
            } else try w.writeAll(first_line);
        },
        .argv => |argv| try writeTexts(w, argv),
    }
}

/// Read, decode, check and resolve the configuration. Problems are reported
/// on stderr and yield null.
pub fn load(ctx: Context, opts: cli.Options) !?Loaded {
    const found = (try readConfig(ctx, opts)) orelse return null;
    var diag: yaml.Diagnostic = .{};
    const cfg = config.parse(ctx.arena, found.source, &diag) catch |err| switch (err) {
        error.Syntax, error.Invalid => {
            try report(ctx.stderr, ctx.err, found.path, found.source, diag);
            return null;
        },
        error.OutOfMemory => return err,
    };
    resolve.check(ctx.arena, cfg, &diag) catch |err| switch (err) {
        error.Invalid, error.Syntax => {
            try report(ctx.stderr, ctx.err, found.path, found.source, diag);
            return null;
        },
        error.OutOfMemory => return err,
    };
    check.templates(ctx.arena, cfg, &diag) catch |err| switch (err) {
        error.Invalid, error.Syntax => {
            try report(ctx.stderr, ctx.err, found.path, found.source, diag);
            return null;
        },
        error.OutOfMemory => return err,
    };
    const selected = if (opts.profiles.len > 0) opts.profiles else try envProfiles(ctx);
    var resolved = resolve.resolve(ctx.arena, cfg, selected, &diag) catch |err| switch (err) {
        error.Invalid, error.Syntax => {
            try report(ctx.stderr, ctx.err, found.path, found.source, diag);
            return null;
        },
        error.OutOfMemory => return err,
    };
    resolve.overrideVars(ctx.arena, &resolved, opts.vars, &diag) catch |err| switch (err) {
        error.Invalid, error.Syntax => {
            try report(ctx.stderr, ctx.err, found.path, found.source, diag);
            return null;
        },
        error.OutOfMemory => return err,
    };
    return .{ .path = found.path, .source = found.source, .config = cfg, .resolved = resolved };
}

/// An environment variable; empty counts as unset (as XDG specifies).
fn env(ctx: Context, name: []const u8) ?[]const u8 {
    return envVar(ctx.environ, name);
}

fn envVar(environ: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
    const value = environ.get(name) orelse return null;
    return if (value.len == 0) null else value;
}

/// `$ZPROV_PROFILE`, comma-separated, empty entries ignored.
fn envProfiles(ctx: Context) Allocator.Error![]const []const u8 {
    const value = env(ctx, "ZPROV_PROFILE") orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |raw| {
        const name = std.mem.trim(u8, raw, " ");
        if (name.len > 0) try out.append(ctx.arena, name);
    }
    return out.items;
}

const Source = struct {
    path: []const u8,
    source: []const u8,
};

/// `-f`, then `$ZPROV_FILE`, then the first of `configCandidates` that
/// exists.
fn readConfig(ctx: Context, opts: cli.Options) !?Source {
    const explicit = opts.file orelse env(ctx, "ZPROV_FILE");
    if (explicit) |path| {
        if (std.mem.eql(u8, path, "-")) {
            var buf: [4096]u8 = undefined;
            var reader = Io.File.stdin().reader(ctx.io, &buf);
            const source = reader.interface.allocRemaining(ctx.arena, .limited(max_config_size)) catch |err| {
                try ctx.stderr.print("zprov: cannot read the configuration from stdin: {t}\n", .{err});
                return null;
            };
            return .{ .path = "<stdin>", .source = source };
        }
        return try readFile(ctx, path, true);
    }

    const candidates = try configCandidates(ctx.arena, ctx.environ);
    for (candidates) |path| {
        if (try readFile(ctx, path, false)) |found| return found;
    }
    try ctx.stderr.writeAll("zprov: no configuration found (tried");
    for (candidates, 0..) |path, k| try ctx.stderr.print("{s} {s}", .{ if (k > 0) "," else "", path });
    try ctx.stderr.writeAll("); use -f <path>\n");
    return null;
}

/// Where the configuration is looked for, in order: `./zprov.yaml`,
/// `./.zprov.yaml`, `~/.zprov.yaml`, then `$XDG_CONFIG_HOME/zprov/zprov.yaml` (default
/// `~/.config`), each also with the `.yml` extension.
fn configCandidates(arena: Allocator, environ: *const std.process.Environ.Map) Allocator.Error![]const []const u8 {
    var bases: std.ArrayList([]const u8) = .empty;
    try bases.append(arena, "zprov");
    try bases.append(arena, ".zprov");
    const home = envVar(environ, "HOME");
    if (home) |h| try bases.append(arena, try system.joinPath(arena, h, ".zprov"));
    if (envVar(environ, "XDG_CONFIG_HOME")) |xdg| {
        try bases.append(arena, try system.joinPath(arena, xdg, "zprov/zprov"));
    } else if (home) |h| {
        try bases.append(arena, try system.joinPath(arena, h, ".config/zprov/zprov"));
    }
    var out: std.ArrayList([]const u8) = .empty;
    for (bases.items) |base| {
        for ([_][]const u8{ ".yaml", ".yml" }) |ext| try out.append(arena, try std.mem.concat(arena, u8, &.{ base, ext }));
    }
    return out.items;
}

/// Read `path`. A missing file yields null, reported only when `required`.
fn readFile(ctx: Context, path: []const u8, required: bool) !?Source {
    const source = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(max_config_size)) catch |err| {
        if (err == error.FileNotFound and !required) return null;
        try ctx.stderr.print("zprov: cannot read '{s}': {t}\n", .{ path, err });
        return null;
    };
    return .{ .path = path, .source = source };
}

/// Print `path:line:col: message` followed by the source line and a caret.
/// Diagnostics without a position (from the command line) print as
/// `zprov: message`.
pub fn report(w: *Io.Writer, st: Style, path: []const u8, source: []const u8, diag: yaml.Diagnostic) Io.Writer.Error!void {
    if (diag.pos.line == 0) return w.print("{f} {s}\n", .{ st.paint(.failed, "zprov:"), diag.message });
    try st.start(w, .bold);
    try w.print("{s}:{d}:{d}:", .{ path, diag.pos.line, diag.pos.col });
    try st.end(w);
    try w.print(" {s}\n", .{diag.message});
    const text = sourceLine(source, diag.pos.line) orelse return;
    try st.start(w, .dim);
    try w.print("{d:>5} |", .{diag.pos.line});
    try st.end(w);
    try w.print(" {s}\n", .{text});
    try w.print("{f} ", .{st.paint(.dim, "      |")});
    // Reproduce tabs so the caret lines up whatever the tab width.
    for (text[0..@min(diag.pos.col - 1, text.len)]) |c| try w.writeByte(if (c == '\t') '\t' else ' ');
    try w.print("{f}\n", .{st.paint(.caret, "^")});
}

/// Line `n` (1-based) without its line ending or a leading BOM.
fn sourceLine(source: []const u8, n: usize) ?[]const u8 {
    var it = std.mem.splitScalar(u8, source, '\n');
    var k: usize = 1;
    while (it.next()) |line| : (k += 1) {
        if (k != n) continue;
        var text = std.mem.trimEnd(u8, line, "\r");
        if (n == 1 and std.mem.startsWith(u8, text, "\xEF\xBB\xBF")) text = text[3..];
        return text;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn expectReport(source: []const u8, diag: yaml.Diagnostic, expected: []const u8) !void {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try report(&out.writer, .plain, "zprov.yaml", source, diag);
    try testing.expectEqualStrings(expected, out.written());
}

test "report with source excerpt" {
    try expectReport("actions:\n  - instal: git\n", .{ .pos = .{ .line = 2, .col = 5 }, .message = "unknown key" },
        \\zprov.yaml:2:5: unknown key
        \\    2 |   - instal: git
        \\      |     ^
        \\
    );
    try expectReport("a:\r\n\tb\r\n", .{ .pos = .{ .line = 2, .col = 2 }, .message = "tab" }, "zprov.yaml:2:2: tab\n    2 | \tb\n      | \t^\n");
    try expectReport("x", .{ .pos = .{ .line = 0, .col = 0 }, .message = "unknown profile 'p'" }, "zprov: unknown profile 'p'\n");
    try expectReport("x", .{ .pos = .{ .line = 9, .col = 1 }, .message = "past end" }, "zprov.yaml:9:1: past end\n");
}

fn expectDescribe(src: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: yaml.Diagnostic = .{};
    const cfg = try config.parse(arena.allocator(), src, &diag);
    var out: Io.Writer.Allocating = .init(arena.allocator());
    try describe(&out.writer, cfg.profiles[0].actions[0], null);
    try testing.expectEqualStrings(expected, out.written());
}

test "describe actions" {
    try expectDescribe("actions:\n  - install: [git, curl]\n", "git, curl");
    try expectDescribe("actions:\n  - install: {linux.apt: docker.io, macos.brew: podman, default: ~}\n", "linux.apt: docker.io; macos.brew: podman; default: ~");
    try expectDescribe("actions:\n  - file: ~/.gitconfig\n", "~/.gitconfig");
    try expectDescribe("actions:\n  - run: |\n      echo a\n      echo b\n", "echo a…");
    try expectDescribe("actions:\n  - run: [ls, -l]\n", "ls, -l");
    try expectDescribe("actions:\n  - service: {linux.systemd: docker}\n", "linux.systemd: docker");
}

test "step status per platform" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: yaml.Diagnostic = .{};
    const cfg = try config.parse(arena.allocator(),
        \\actions:
        \\  - install: git
        \\  - install: { macos.brew: podman, linux.apt: docker.io }
        \\  - install: { macos.cask: slack, default: ~ }
        \\  - service: { linux.systemd: docker }
        \\  - run: defaults write x
        \\    platforms: [macos]
    , &diag);
    const actions = cfg.profiles[0].actions;
    const mac: facts_mod.Facts = .{ .os = .macos, .arch = "arm64", .pkg = "brew", .pkg_managers = &.{ "brew", "cask" }, .service = "launchd" };
    const debian: facts_mod.Facts = .{ .os = .linux, .arch = "x86_64", .distro = "debian", .pkg = "apt", .pkg_managers = &.{"apt"}, .service = "systemd" };
    const expected = [_]struct { ?[]const u8, ?[]const u8 }{
        .{ null, null },
        .{ null, null },
        .{ null, "nothing to do on this platform" },
        .{ "no override for this platform", null },
        .{ null, "not for this platform" },
    };
    for (actions, expected) |a, e| {
        inline for (.{ mac, debian }, 0..) |machine, k| {
            const want = e[k];
            switch (try stepStatus(.{ .arena = arena.allocator(), .facts = machine }, a)) {
                .applies => try testing.expect(want == null),
                .skipped, .unknown, .pending => |why| try testing.expectEqualStrings(want.?, why),
            }
        }
    }

    var out: Io.Writer.Allocating = .init(arena.allocator());
    try describe(&out.writer, actions[1], debian);
    try testing.expectEqualStrings("docker.io (linux.apt)", out.written());
}

test "configuration lookup order" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var environ: std.process.Environ.Map = .init(a);
    try environ.put("HOME", "/home/me");
    try expectStrings(&.{
        "zprov.yaml",                        "zprov.yml",
        ".zprov.yaml",                       ".zprov.yml",
        "/home/me/.zprov.yaml",              "/home/me/.zprov.yml",
        "/home/me/.config/zprov/zprov.yaml", "/home/me/.config/zprov/zprov.yml",
    }, try configCandidates(a, &environ));

    try environ.put("XDG_CONFIG_HOME", "/xdg");
    try expectStrings(&.{
        "zprov.yaml",            "zprov.yml",
        ".zprov.yaml",           ".zprov.yml",
        "/home/me/.zprov.yaml",  "/home/me/.zprov.yml",
        "/xdg/zprov/zprov.yaml", "/xdg/zprov/zprov.yml",
    }, try configCandidates(a, &environ));

    try environ.put("HOME", "");
    try environ.put("XDG_CONFIG_HOME", "");
    try expectStrings(&.{ "zprov.yaml", "zprov.yml", ".zprov.yaml", ".zprov.yml" }, try configCandidates(a, &environ));
}

fn expectStrings(want: []const []const u8, got: []const []const u8) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try testing.expectEqualStrings(w, g);
}

test "step status evaluates when:" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: yaml.Diagnostic = .{};
    const cfg = try config.parse(a,
        \\vars: { work: true, port: 22 }
        \\actions:
        \\  - run: a
        \\    when: vars.work and facts.os == "macos"
        \\  - run: b
        \\    when: vars.port > 1024
        \\  - run: c
        \\    when: env.MISSING == "x"
        \\  - run: d
        \\    when: facts.os == "linux"
        \\    platforms: [linux]
    , &diag);
    const r = try resolve.resolve(a, cfg, &.{}, &diag);
    const mac: facts_mod.Facts = .{ .os = .macos, .arch = "arm64" };
    const scope = try context.rootScope(a, r, mac, .{ .map = &.{} }, .{ .map = &.{} });
    const m: Machine = .{ .arena = a, .facts = mac, .scope = &scope };
    const steps = r.steps;
    try testing.expectEqual(Status.applies, try stepStatus(m, steps[0].action.*));
    try testing.expectEqualStrings("when: vars.port > 1024 is false", (try stepStatus(m, steps[1].action.*)).skipped);
    try testing.expectEqualStrings("when: 'env.MISSING' is undefined", (try stepStatus(m, steps[2].action.*)).unknown);
    // Platform filters come first.
    try testing.expectEqualStrings("not for this platform", (try stepStatus(m, steps[3].action.*)).skipped);
}

test "offset positions in source files" {
    try testing.expectEqual(config.Pos{ .line = 1, .col = 1 }, offsetPos("abc", 0));
    try testing.expectEqual(config.Pos{ .line = 1, .col = 3 }, offsetPos("abc", 2));
    try testing.expectEqual(config.Pos{ .line = 2, .col = 1 }, offsetPos("ab\ncd", 3));
    try testing.expectEqual(config.Pos{ .line = 3, .col = 2 }, offsetPos("a\n\nxy", 4));
    try testing.expectEqual(config.Pos{ .line = 1, .col = 4 }, offsetPos("abc", 99));
}

test "plan output" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: yaml.Diagnostic = .{};
    const cfg = try config.parse(a,
        \\actions:
        \\  - install: git
        \\  - file: /etc/x
        \\  - run: echo hi
        \\  - delete: /tmp/y
        \\  - file: /etc/z
    , &diag);
    const r = try resolve.resolve(a, cfg, &.{}, &diag);
    const outcomes = [_]checks.Outcome{
        .in_sync,
        .{ .change = .{ .summary = "update content +1 -1", .diff = .{ .text = "@@ -1 +1 @@\n-a\n+b\n", .added = 1, .removed = 1 } } },
        .{ .unknown = "will run (no check defined)" },
        .{ .skipped = "not selected" },
        .{ .failed = .{ .pos = .{ .line = 6, .col = 11 }, .message = "boom" } },
    };
    var out: Io.Writer.Allocating = .init(a);
    const sum = try writeOutcomes(&out.writer, .plain, "z.yaml", r.steps, &outcomes, .{ .os = .macos, .arch = "arm64" }, true, null);
    try testing.expectEqualStrings(
        \\    1 ✓ default#1  install   git  — up to date
        \\    2 ~ default#2  file      /etc/x  — update content +1 -1
        \\        @@ -1 +1 @@
        \\        -a
        \\        +b
        \\    3 ? default#3  run       echo hi  — will run (no check defined)
        \\    4 ○ default#4  delete    /tmp/y  — skipped: not selected
        \\    5 ✗ default#5  file      /etc/z  — failed
        \\        z.yaml:6:11: boom
        \\
        \\Plan: 1 to change, 1 unknown, 1 up to date, 1 skipped, 1 failed
        \\
    , out.written());
    try testing.expectEqual(PlanSummary{ .changes = 1, .unknown = 1, .in_sync = 1, .skipped = 1, .failed = 1 }, sum);
}

test "plan output in color" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: yaml.Diagnostic = .{};
    const cfg = try config.parse(a, "actions:\n  - file: /etc/x\n  - file: /etc/z\n", &diag);
    const r = try resolve.resolve(a, cfg, &.{}, &diag);
    const outcomes = [_]checks.Outcome{
        .{ .change = .{ .summary = "update content +1 -1", .diff = .{ .text = "@@ -1 +1 @@\n-a\n+b\n", .added = 1, .removed = 1 } } },
        .{ .failed = .{ .message = "boom" } },
    };
    var out: Io.Writer.Allocating = .init(a);
    _ = try writeOutcomes(&out.writer, .colored, "z.yaml", r.steps, &outcomes, .{ .os = .macos, .arch = "arm64" }, true, null);
    // Readable tags instead of escape codes.
    var text: []const u8 = out.written();
    const codes = [_][2][]const u8{
        .{ "\x1b[0m", ">" },         .{ "\x1b[1;31m", "<FAIL " }, .{ "\x1b[31m", "<red " }, .{ "\x1b[32m", "<green " },
        .{ "\x1b[33m", "<yellow " }, .{ "\x1b[36m", "<cyan " },   .{ "\x1b[2m", "<dim " },  .{ "\x1b[1m", "<bold " },
    };
    for (codes) |c| text = try std.mem.replaceOwned(u8, a, text, c[0], c[1]);
    try testing.expectEqualStrings(
        \\<dim     1> <yellow ~> default#1  <dim file>      /etc/x  — update content +1 -1
        \\        <cyan @@ -1 +1 @@>
        \\        <red -a>
        \\        <green +b>
        \\<dim     2> <FAIL ✗> default#2  <dim file>      /etc/z  <FAIL — failed>
        \\        <red boom>
        \\
        \\<bold Plan:> <yellow 1 to change>, <dim 0 unknown>, <dim 0 up to date>, <dim 0 skipped>, <FAIL 1 failed>
        \\
    , text);
}

test "write facts" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeFacts(&out.writer, .{
        .os = .linux,
        .os_version = "6.8.0",
        .distro = "ubuntu",
        .distro_version = "24.04",
        .distro_like = &.{"debian"},
        .arch = "x86_64",
        .wsl = true,
        .pkg = "apt",
        .pkg_managers = &.{ "apt", "dnf" },
        .hostname = "box",
        .user = "me",
        .home = "/home/me",
    });
    try testing.expectEqualStrings(
        \\os              linux
        \\os_version      6.8.0
        \\distro          ubuntu
        \\distro_version  24.04
        \\distro_like     debian
        \\arch            x86_64
        \\wsl             true
        \\pkg             apt
        \\pkg_managers    apt, dnf
        \\service         -
        \\shell           sh
        \\hostname        box
        \\user            me
        \\home            /home/me
        \\
    , out.written());
}

test "fuzz: report never crashes" {
    try testing.fuzz({}, fuzzReport, .{});
}

fn fuzzReport(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [128]u8 = undefined;
    const source = buf[0..smith.slice(&buf)];
    const diag: yaml.Diagnostic = .{
        .pos = .{ .line = smith.valueRangeAtMost(u8, 0, 8), .col = smith.valueRangeAtMost(u8, 1, 200) },
        .message = "m",
    };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try report(&out.writer, .plain, "f", source, diag);
}
