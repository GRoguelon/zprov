//! What each action would do on a machine: the read-only half of `apply`,
//! used by `plan` (docs/SPEC.md §1.3).
const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const facts_mod = @import("facts.zig");
const template = @import("template.zig");
const system = @import("system.zig");
const Shell = @import("shell.zig").Shell;
const diff = @import("diff.zig");
const edit = @import("edit.zig");
const Text = config.Text;
const System = system.System;

// ---------------------------------------------------------------------------
// Applicability: platforms and `when:`

/// Whether a step concerns a machine at all.
pub const Status = union(enum) {
    applies,
    skipped: []const u8,
    /// `when:` could not be evaluated.
    unknown: []const u8,
    /// `when:` needs a secret that cannot be fetched yet.
    pending: []const u8,
};

/// The machine a plan is evaluated for: its facts and, to evaluate
/// `when:` and templates, the template scope (null skips `when:`).
pub const Machine = struct {
    arena: Allocator,
    facts: facts_mod.Facts,
    scope: ?*const template.Scope = null,
};

pub fn stepStatus(m: Machine, a: config.Action) Allocator.Error!Status {
    if (!facts_mod.matchesAny(m.facts, a.platforms)) return .{ .skipped = "not for this platform" };
    const by_platform: Status = switch (a.kind) {
        .install, .uninstall => |p| choiceStatus(p.choices, m.facts),
        .service => |s| choiceStatus(s.name.choices, m.facts),
        .file, .edit, .delete, .run => .applies,
    };
    if (by_platform != .applies) return by_platform;
    const when = a.when orelse return .applies;
    const scope = m.scope orelse return .applies;
    var tdiag: template.Diagnostic = .{};
    const ev: template.Evaluator = .{ .arena = m.arena, .diag = &tdiag };
    const value = if (template.parseExpression(m.arena, when.value, &tdiag)) |e| ev.eval(e, scope) else |err| err;
    const v = value catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unavailable => return .{ .pending = try std.fmt.allocPrint(m.arena, "when: {s}", .{tdiag.message}) },
        else => return .{ .unknown = try std.fmt.allocPrint(m.arena, "when: {s}", .{tdiag.message}) },
    };
    if (!v.truthy()) return .{ .skipped = try std.fmt.allocPrint(m.arena, "when: {s} is false", .{when.value}) };
    return .applies;
}

fn choiceStatus(choices: anytype, f: facts_mod.Facts) Status {
    const i = facts_mod.choose(choices, f) orelse return .{ .skipped = "no override for this platform" };
    if (choices[i].value == null) return .{ .skipped = "nothing to do on this platform" };
    return .applies;
}

// ---------------------------------------------------------------------------
// Outcomes

pub const Failure = struct {
    /// Where in the configuration, when the problem comes from it.
    pos: ?config.Pos = null,
    message: []const u8,
};

pub const Change = struct {
    /// What would be done, e.g. "update content +2 -1, mode 0644 → 0600".
    summary: []const u8,
    /// Content diff, for files.
    diff: ?diff.Unified = null,
};

pub const Outcome = union(enum) {
    in_sync,
    create: Change,
    change: Change,
    /// Would run, but cannot be checked in advance.
    unknown: []const u8,
    /// Needs a secret that cannot be fetched yet (e.g. its password
    /// manager is installed by an earlier step).
    pending: Failure,
    skipped: []const u8,
    failed: Failure,

    pub fn isChange(o: Outcome) bool {
        return switch (o) {
            .create, .change, .unknown, .pending => true,
            .in_sync, .skipped, .failed => false,
        };
    }
};

pub const Error = error{
    /// The check could not be done; `Checker.failure` says why.
    CheckFailed,
    /// A secret the action needs cannot be fetched (yet); the reason is
    /// in `Checker.failure`.
    SecretUnavailable,
} || system.Error;

pub const Checker = struct {
    arena: Allocator,
    sys: System,
    machine: Machine,
    /// Expansion of `~` in paths.
    home: []const u8,
    /// Directory that `source:` paths are relative to.
    config_dir: []const u8,
    /// The facts describe another platform (`--platform`): nothing on this
    /// machine is compared, only templates are rendered.
    simulated: bool = false,
    failure: Failure = .{ .message = "" },
    /// Installed packages per package manager, listed on first use and
    /// kept until `forgetPackages`.
    installed: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(void)) = .empty,

    /// Drop the cached package lists, after a step changed the machine.
    pub fn forgetPackages(c: *Checker) void {
        c.installed = .empty;
    }

    pub fn check(c: *Checker, a: config.Action) Allocator.Error!Outcome {
        switch (try stepStatus(c.machine, a)) {
            .applies => {},
            .skipped => |why| return .{ .skipped = why },
            .unknown => |why| return .{ .failed = .{ .pos = a.when.?.pos, .message = why } },
            .pending => |why| return .{ .pending = .{ .pos = a.when.?.pos, .message = why } },
        }
        const outcome = if (c.simulated) c.simulate(a) else c.checkKind(a);
        return outcome catch |err| switch (err) {
            error.CheckFailed => .{ .failed = c.failure },
            error.SystemError, error.AccessDenied => .{ .failed = .{ .message = c.sys.lastError() } },
            error.SecretUnavailable => .{ .pending = c.failure },
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    /// Render what can be rendered without looking at the machine.
    fn simulate(c: *Checker, a: config.Action) Error!Outcome {
        switch (a.kind) {
            .file => |f| {
                _ = try c.path(f.path);
                if (f.content != null and f.template) _ = try c.wantedContent(f);
            },
            .edit => |e| {
                _ = try c.path(e.path);
                _ = try c.editSpec(e);
            },
            .delete => |d| _ = try c.path(d.path),
            .install, .uninstall => |p| for (p.choices[facts_mod.choose(p.choices, c.machine.facts).?].value.?) |t| {
                _ = try c.render(t);
            },
            .run => |r| _ = try c.runOptions(r),
            .service => {},
        }
        return .{ .unknown = "not checked (simulated platform)" };
    }

    fn checkKind(c: *Checker, a: config.Action) Error!Outcome {
        return switch (a.kind) {
            .file => |f| c.file(f),
            .delete => |d| c.delete(d),
            .edit => |e| c.editFile(e),
            .install => |p| c.packages(p, .install),
            .uninstall => |p| c.packages(p, .uninstall),
            .run => |r| c.runCheck(r),
            .service => |svc| c.service(svc),
        };
    }

    fn secretUnavailable(c: *Checker, pos: config.Pos, message: []const u8) Error {
        c.failure = .{ .pos = pos, .message = message };
        return error.SecretUnavailable;
    }

    fn fail(c: *Checker, pos: ?config.Pos, comptime fmt: []const u8, args: anytype) Error {
        c.failure = .{ .pos = pos, .message = try std.fmt.allocPrint(c.arena, fmt, args) };
        return error.CheckFailed;
    }

    /// Render a configuration string through the template engine.
    pub fn render(c: *Checker, t: Text) Error![]const u8 {
        if (std.mem.find(u8, t.value, "{{") == null and std.mem.find(u8, t.value, "{%") == null and
            std.mem.find(u8, t.value, "{#") == null) return t.value;
        return c.renderSource(t.value, t);
    }

    /// Render `source` as a template; errors are located through `t`.
    fn renderSource(c: *Checker, source: []const u8, t: Text) Error![]const u8 {
        var tdiag: template.Diagnostic = .{};
        const ev: template.Evaluator = .{ .arena = c.arena, .diag = &tdiag };
        const out = if (template.parse(c.arena, source, &tdiag)) |parsed| template.render(ev, parsed, c.machine.scope.?) else |err| err;
        return out catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unavailable => c.secretUnavailable(t.locate(tdiag.offset), tdiag.message),
            else => c.fail(t.locate(tdiag.offset), "{s}", .{tdiag.message}),
        };
    }

    /// A rendered path with `~` expanded.
    pub fn path(c: *Checker, t: Text) Error![]const u8 {
        return system.expandHome(c.arena, try c.render(t), c.home);
    }

    /// The content a `file` action wants, or null when it manages none.
    pub fn wantedContent(c: *Checker, f: config.File) Error!?[]const u8 {
        if (f.content) |body| return if (f.template) try c.renderSource(body.value, body) else body.value;
        const src = f.source orelse return null;
        const src_path = try system.expandHome(c.arena, try c.render(src), c.home);
        const full = if (std.fs.path.isAbsolute(src_path)) src_path else try system.joinPath(c.arena, c.config_dir, src_path);
        const body = (try c.sys.readFile(c.arena, full)) orelse return c.fail(src.pos, "source '{s}' does not exist", .{full});
        if (!f.template) return body;
        // Errors inside a source file are reported relative to that file.
        var tdiag: template.Diagnostic = .{};
        const ev: template.Evaluator = .{ .arena = c.arena, .diag = &tdiag };
        const out = if (template.parse(c.arena, body, &tdiag)) |parsed| template.render(ev, parsed, c.machine.scope.?) else |err| err;
        return out catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unavailable => c.secretUnavailable(src.pos, tdiag.message),
            else => c.fail(src.pos, "in {s}: {s}", .{ full, tdiag.message }),
        };
    }

    fn file(c: *Checker, f: config.File) Error!Outcome {
        const target_path = try c.path(f.path);
        const current = try c.sys.info(target_path);
        var parts: std.ArrayList([]const u8) = .empty;
        var content_diff: ?diff.Unified = null;

        switch (f.type) {
            .file => {
                const wanted = try c.wantedContent(f);
                if (current) |cur| {
                    if (cur.kind == .directory or cur.kind == .other) return c.refuse(f.path.pos, target_path, cur.kind);
                    if (cur.kind != .file) {
                        try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "replace {t} with a file", .{cur.kind}));
                    } else if (wanted) |w| {
                        const existing = (try c.sys.readFile(c.arena, target_path)) orelse "";
                        if (!std.mem.eql(u8, existing, w)) {
                            content_diff = try diff.unified(c.arena, existing, w, 3);
                            try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "update content +{d} -{d}", .{ content_diff.?.added, content_diff.?.removed }));
                        }
                    }
                } else if (wanted) |w| {
                    content_diff = try diff.unified(c.arena, "", w, 3);
                }
            },
            .directory => if (current) |cur| if (cur.kind != .directory) {
                return c.fail(f.path.pos, "'{s}' already exists as a {t}; delete it first", .{ target_path, cur.kind });
            },
            .link => {
                const target = try system.expandHome(c.arena, try c.render(f.target.?), c.home);
                if (current) |cur| {
                    if (cur.kind == .directory or cur.kind == .other) return c.refuse(f.path.pos, target_path, cur.kind);
                    if (cur.kind != .symlink) {
                        try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "replace {t} with a link to {s}", .{ cur.kind, target }));
                    } else {
                        const existing = (try c.sys.readLink(c.arena, target_path)) orelse "";
                        if (!system.samePath(c.machine.facts.os == .windows, existing, target))
                            try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "link target {s} → {s}", .{ existing, target }));
                    }
                } else {
                    return .{ .create = .{ .summary = try std.fmt.allocPrint(c.arena, "link to {s}", .{target}) } };
                }
            },
        }

        // Windows has no permission bits or POSIX owners: `mode` is
        // ignored there, `owner` and `group` are an error.
        const windows = c.machine.facts.os == .windows;
        const mode = if (windows) null else f.mode;
        if (windows) if (f.owner orelse f.group) |t| return c.fail(t.pos, "'owner' and 'group' are not supported on Windows", .{});

        const cur = current orelse {
            const what = switch (f.type) {
                .file => "file",
                .directory => "directory",
                .link => unreachable,
            };
            var summary: std.ArrayList(u8) = .empty;
            try summary.print(c.arena, "create {s}", .{what});
            if (mode) |m| try summary.print(c.arena, ", mode {o:0>4}", .{m});
            if (content_diff) |d| try summary.print(c.arena, " +{d}", .{d.added});
            return .{ .create = .{ .summary = summary.items, .diff = content_diff } };
        };

        // Metadata, when the kind is already right.
        const kind_ok = switch (f.type) {
            .file => cur.kind == .file,
            .directory => cur.kind == .directory,
            .link => cur.kind == .symlink,
        };
        if (kind_ok) {
            if (mode) |m| if (cur.mode != m)
                try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "mode {o:0>4} → {o:0>4}", .{ cur.mode, m }));
            if (f.owner != null or f.group != null) {
                const own = (try c.sys.owner(c.arena, target_path)) orelse return c.fail(f.path.pos, "cannot read the owner of '{s}'", .{target_path});
                if (f.owner) |o| {
                    const want = try c.render(o);
                    if (!std.mem.eql(u8, own.user, want)) try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "owner {s} → {s}", .{ own.user, want }));
                }
                if (f.group) |g| {
                    const want = try c.render(g);
                    if (!std.mem.eql(u8, own.group, want)) try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "group {s} → {s}", .{ own.group, want }));
                }
            }
        }
        if (parts.items.len == 0) return .in_sync;
        return .{ .change = .{ .summary = try std.mem.join(c.arena, ", ", parts.items), .diff = content_diff } };
    }

    /// The package manager for an override: the one it names, or the
    /// machine's main one.
    pub fn manager(c: *Checker, selector: @import("platform.zig").Selector) ?[]const u8 {
        if (selector.qualifier) |q| if (q.kind == .package_manager) return q.name;
        return c.machine.facts.pkg;
    }

    fn packages(c: *Checker, p: config.Packages, comptime direction: enum { install, uninstall }) Error!Outcome {
        const choice = p.choices[facts_mod.choose(p.choices, c.machine.facts).?];
        const mgr = c.manager(choice.selector) orelse return c.fail(choice.pos, "no package manager found on this machine", .{});
        var todo: std.ArrayList([]const u8) = .empty;
        for (choice.value.?) |t| {
            const name = try c.render(t);
            const installed = try c.isInstalled(mgr, name, t.pos);
            if (installed != (direction == .install)) try todo.append(c.arena, name);
        }
        if (todo.items.len == 0) return .in_sync;
        return .{ .change = .{ .summary = try std.fmt.allocPrint(c.arena, "{t} {s} ({s})", .{ direction, try std.mem.join(c.arena, ", ", todo.items), mgr }) } };
    }

    /// Whether `name` is installed with `mgr`. The manager's whole list is
    /// read once, so a failing package manager is an error rather than
    /// "not installed" (which would make apply reinstall everything).
    pub fn isInstalled(c: *Checker, mgr: []const u8, name: []const u8, pos: config.Pos) Error!bool {
        if (std.mem.eql(u8, mgr, "winget")) return c.wingetHas(name, pos);
        const set = c.installed.get(mgr) orelse blk: {
            const listed = try c.listInstalled(mgr, pos);
            try c.installed.put(c.arena, mgr, listed);
            break :blk listed;
        };
        return set.contains(try c.packageKey(mgr, name));
    }

    /// The name a package manager lists a package under: Homebrew lists
    /// `owner/tap/name` as `name`; Chocolatey ignores case.
    fn packageKey(c: *Checker, mgr: []const u8, name: []const u8) Allocator.Error![]const u8 {
        if (std.mem.eql(u8, mgr, "brew") or std.mem.eql(u8, mgr, "cask"))
            if (std.mem.findScalarLast(u8, name, '/')) |i| return name[i + 1 ..];
        if (std.mem.eql(u8, mgr, "choco")) return std.ascii.allocLowerString(c.arena, name);
        return name;
    }

    /// Whether winget has the package with this id. winget's list is a
    /// table with cut columns, so each id is asked for on its own.
    fn wingetHas(c: *Checker, id: []const u8, pos: config.Pos) Error!bool {
        const argv: []const []const u8 = &.{ "winget", "list", "--exact", "--id", id, "--accept-source-agreements", "--disable-interactivity" };
        const res = try c.sys.run(c.arena, argv, .{});
        return switch (res.code orelse 255) {
            0 => true,
            // APPINSTALLER_CLI_ERROR_NO_APPLICATIONS_FOUND (0x8A150014);
            // exit codes are cut to their low byte.
            0x14 => false,
            127 => c.fail(pos, "'winget' is not available on this machine", .{}),
            else => |code| c.fail(pos, "cannot check '{s}': 'winget list' exited with {d}", .{ id, code }),
        };
    }

    fn listInstalled(c: *Checker, mgr: []const u8, pos: config.Pos) Error!std.StringHashMapUnmanaged(void) {
        const eql = std.mem.eql;
        const argv: []const []const u8 = if (eql(u8, mgr, "brew"))
            &.{ "brew", "list", "--formula", "-1" }
        else if (eql(u8, mgr, "cask"))
            &.{ "brew", "list", "--cask", "-1" }
        else if (eql(u8, mgr, "apt"))
            &.{ "dpkg-query", "-W", "-f=${Package} ${Architecture} ${Status}\n" }
        else if (eql(u8, mgr, "dnf"))
            &.{ "rpm", "-qa", "--qf", "%{NAME}\n" }
        else if (eql(u8, mgr, "pacman"))
            &.{ "pacman", "-Qq" }
        else if (eql(u8, mgr, "choco"))
            &.{ "choco", "list", "--limit-output" }
        else
            return c.fail(pos, "checking packages with {s} is not supported yet", .{mgr});
        const res = try c.sys.run(c.arena, argv, .{});
        if (res.code == 127) return c.fail(pos, "'{s}' is not available on this machine", .{argv[0]});
        if (!res.ok()) {
            const output = std.mem.trim(u8, if (res.stderr.len > 0) res.stderr else res.stdout, " \n");
            const tail = std.mem.trim(u8, output[(std.mem.findScalarLast(u8, output, '\n') orelse 0)..], " \n");
            const joined = try std.mem.join(c.arena, " ", argv);
            if (res.code) |code|
                return c.fail(pos, "cannot list installed packages: '{s}' exited with {d}{s}{s}", .{ joined, code, if (tail.len > 0) ": " else "", tail });
            return c.fail(pos, "cannot list installed packages: '{s}' was killed by a signal", .{joined});
        }
        var set: std.StringHashMapUnmanaged(void) = .empty;
        var lines = std.mem.tokenizeScalar(u8, res.stdout, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            if (line.len == 0) continue;
            if (eql(u8, mgr, "apt")) {
                // `<name> <arch> <want> <error> <status>`: installed only
                // when the status is `installed` (not `config-files`).
                var fields = std.mem.tokenizeScalar(u8, line, ' ');
                const pkg = fields.next() orelse continue;
                const arch = fields.next() orelse continue;
                var status: []const u8 = "";
                while (fields.next()) |f| status = f;
                if (!eql(u8, status, "installed")) continue;
                try set.put(c.arena, pkg, {});
                try set.put(c.arena, try std.fmt.allocPrint(c.arena, "{s}:{s}", .{ pkg, arch }), {});
            } else if (eql(u8, mgr, "choco")) {
                // `<name>|<version>`
                const bar = std.mem.findScalar(u8, line, '|') orelse continue;
                try set.put(c.arena, try std.ascii.allocLowerString(c.arena, line[0..bar]), {});
            } else {
                try set.put(c.arena, line, {});
            }
        }
        return set;
    }

    /// Working directory and environment of a `run` action, rendered.
    pub fn runOptions(c: *Checker, r: config.Run) Error!system.RunOptions {
        const env = try c.arena.alloc(system.EnvVar, r.env.len);
        for (r.env, env) |v, *o| o.* = .{ .name = v.name, .value = try c.render(v.value) };
        return .{ .cwd = if (r.cwd) |cwd| try c.path(cwd) else null, .env = env };
    }

    /// The shell for a `run` action's string commands.
    pub fn shellFor(c: *Checker, r: config.Run) Shell {
        return r.shell orelse .fromFact(c.machine.facts.shell);
    }

    /// Get a string command ready to run with `sh` (see
    /// `System.prepareShell`).
    pub fn prepareShell(c: *Checker, sh: Shell, t: Text) Error!system.ShellRun {
        if (sh == .cmd and c.machine.facts.os != .windows) return c.fail(t.pos, "'shell: cmd' works only on Windows", .{});
        return c.sys.prepareShell(c.arena, sh, try c.render(t));
    }

    pub fn runCommand(c: *Checker, cmd: config.Command, sh: Shell, options: system.RunOptions) Error!system.RunResult {
        switch (cmd) {
            .shell => |t| {
                const prepared = try c.prepareShell(sh, t);
                defer c.sys.finishShell(prepared);
                return c.sys.run(c.arena, prepared.argv, options);
            },
            .argv => |argv| {
                const rendered = try c.arena.alloc([]const u8, argv.len);
                for (argv, rendered) |t, *o| o.* = try c.render(t);
                return c.sys.run(c.arena, rendered, options);
            },
        }
    }

    fn runCheck(c: *Checker, r: config.Run) Error!Outcome {
        if (r.creates) |t| {
            if (try c.sys.info(try c.path(t)) != null) return .in_sync;
        }
        const options = try c.runOptions(r);
        if (r.skip_if) |cmd| {
            if ((try c.runCommand(cmd, c.shellFor(r), options)).ok()) return .in_sync;
        }
        if (r.run_if) |cmd| {
            if (!(try c.runCommand(cmd, c.shellFor(r), options)).ok()) return .in_sync;
        }
        if (r.creates == null and r.skip_if == null and r.run_if == null) return .{ .unknown = "will run (no check defined)" };
        return .{ .change = .{ .summary = "will run" } };
    }

    pub const ServiceBackend = enum { systemd, launchd, brew, scm };

    pub fn serviceBackend(c: *Checker, selector: @import("platform.zig").Selector, pos: config.Pos) Error!ServiceBackend {
        const name = blk: {
            if (selector.qualifier) |q| if (q.kind == .service_manager or std.mem.eql(u8, q.name, "brew")) break :blk q.name;
            break :blk c.machine.facts.service orelse {
                if (c.machine.facts.wsl) return c.fail(pos, "systemd is not running in this WSL distro; enable it with '[boot] systemd=true' in /etc/wsl.conf, then run 'wsl --shutdown' from Windows", .{});
                return c.fail(pos, "no service manager found on this machine", .{});
            };
        };
        return std.meta.stringToEnum(ServiceBackend, name) orelse c.fail(pos, "services with {s} are not supported", .{name});
    }

    pub const ServiceState = struct { running: bool, enabled: bool };

    pub fn serviceState(c: *Checker, backend: ServiceBackend, name: []const u8, scope: config.Service.Scope, pos: config.Pos) Error!ServiceState {
        switch (backend) {
            .systemd => {
                const user: []const []const u8 = if (scope == .user) &.{"--user"} else &.{};
                const active = try c.sys.run(c.arena, try std.mem.concat(c.arena, []const u8, &.{ &.{"systemctl"}, user, &.{ "is-active", name } }), .{});
                if (active.code == 127) return c.fail(pos, "'systemctl' is not available on this machine", .{});
                const enabled = try c.sys.run(c.arena, try std.mem.concat(c.arena, []const u8, &.{ &.{"systemctl"}, user, &.{ "is-enabled", name } }), .{});
                return .{
                    .running = std.mem.eql(u8, std.mem.trim(u8, active.stdout, " \n"), "active"),
                    .enabled = std.mem.eql(u8, std.mem.trim(u8, enabled.stdout, " \n"), "enabled"),
                };
            },
            .brew => {
                const res = try c.sys.run(c.arena, &.{ "brew", "services", "info", name, "--json" }, .{});
                if (res.code == 127) return c.fail(pos, "'brew' is not available on this machine", .{});
                if (!res.ok()) return c.fail(pos, "brew services does not know '{s}'", .{name});
                const Info = struct { running: bool = false, loaded: bool = false };
                const parsed = std.json.parseFromSliceLeaky([]const Info, c.arena, res.stdout, .{ .ignore_unknown_fields = true }) catch
                    return c.fail(pos, "unexpected output from 'brew services info'", .{});
                if (parsed.len == 0) return c.fail(pos, "brew services does not know '{s}'", .{name});
                return .{ .running = parsed[0].running, .enabled = parsed[0].loaded };
            },
            .scm => {
                if (scope == .user) return c.fail(pos, "'scope: user' is not supported for Windows services", .{});
                const query = try c.sys.run(c.arena, &.{ "sc.exe", "query", name }, .{});
                if (query.code == 127) return c.fail(pos, "'sc.exe' is not available on this machine", .{});
                // ERROR_SERVICE_DOES_NOT_EXIST (1060), cut to its low byte.
                if (query.code == 1060 & 0xFF) return c.fail(pos, "there is no service named '{s}'", .{name});
                if (!query.ok()) return c.fail(pos, "'sc.exe query {s}' exited with {?d}", .{ name, query.code });
                const config_res = try c.sys.run(c.arena, &.{ "sc.exe", "qc", name }, .{});
                if (!config_res.ok()) return c.fail(pos, "'sc.exe qc {s}' exited with {?d}", .{ name, config_res.code });
                const state = scField(query.stdout, "STATE") orelse return c.fail(pos, "unexpected output from 'sc.exe query'", .{});
                const start = scField(config_res.stdout, "START_TYPE") orelse return c.fail(pos, "unexpected output from 'sc.exe qc'", .{});
                return .{
                    .running = std.mem.find(u8, state, "RUNNING") != null,
                    // 0 boot, 1 system, 2 auto; 3 is on demand, 4 disabled.
                    .enabled = start.len > 0 and start[0] <= '2',
                };
            },
            .launchd => {
                const domain = if (scope == .user) blk: {
                    const id = try c.sys.run(c.arena, &.{ "id", "-u" }, .{});
                    break :blk try std.fmt.allocPrint(c.arena, "gui/{s}", .{std.mem.trim(u8, id.stdout, " \n")});
                } else "system";
                const target = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ domain, name });
                const printed = try c.sys.run(c.arena, &.{ "launchctl", "print", target }, .{});
                if (printed.code == 127) return c.fail(pos, "'launchctl' is not available on this machine", .{});
                const loaded = printed.ok();
                const disabled_list = try c.sys.run(c.arena, &.{ "launchctl", "print-disabled", domain }, .{});
                const disabled_marker = try std.fmt.allocPrint(c.arena, "\"{s}\" => disabled", .{name});
                const disabled = std.mem.find(u8, disabled_list.stdout, disabled_marker) != null;
                return .{
                    .running = loaded and std.mem.find(u8, printed.stdout, "state = running") != null,
                    .enabled = loaded and !disabled,
                };
            },
        }
    }

    /// The value of `KEY : value` in `sc.exe` output.
    fn scField(output: []const u8, key: []const u8) ?[]const u8 {
        var lines = std.mem.tokenizeAny(u8, output, "\r\n");
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t");
            if (!std.mem.startsWith(u8, line, key)) continue;
            const rest = std.mem.trimStart(u8, line[key.len..], " \t");
            if (rest.len == 0 or rest[0] != ':') continue;
            return std.mem.trim(u8, rest[1..], " \t");
        }
        return null;
    }

    fn service(c: *Checker, svc: config.Service) Error!Outcome {
        const choice = svc.name.choices[facts_mod.choose(svc.name.choices, c.machine.facts).?];
        const name_text = choice.value.?;
        const name = try c.render(name_text);
        const backend = try c.serviceBackend(choice.selector, choice.pos);
        const state = try c.serviceState(backend, name, svc.scope, name_text.pos);
        var todo: std.ArrayList([]const u8) = .empty;
        const want_running = svc.state == .running;
        if (state.running != want_running) try todo.append(c.arena, if (want_running) "start" else "stop");
        if (svc.enabled) |want| if (state.enabled != want) try todo.append(c.arena, if (want) "enable" else "disable");
        if (todo.items.len == 0) return .in_sync;
        return .{ .change = .{ .summary = try std.fmt.allocPrint(c.arena, "{s} {s} ({t})", .{ try std.mem.join(c.arena, " and ", todo.items), name, backend }) } };
    }

    /// Directories (and sockets, devices…) are never replaced implicitly.
    fn refuse(c: *Checker, pos: config.Pos, target_path: []const u8, kind: system.Kind) Error {
        return c.fail(pos, "'{s}' is a {t}; zprov only replaces files and links", .{ target_path, kind });
    }

    fn delete(c: *Checker, d: config.Delete) Error!Outcome {
        const target_path = try c.path(d.path);
        const cur = (try c.sys.info(target_path)) orelse return .in_sync;
        if (cur.kind == .directory and !d.recursive)
            return .{ .change = .{ .summary = "delete directory (fails if not empty; set 'recursive: true')" } };
        return .{ .change = .{ .summary = try std.fmt.allocPrint(c.arena, "delete {t}{s}", .{ cur.kind, if (d.recursive and cur.kind == .directory) " recursively" else "" }) } };
    }

    fn editFile(c: *Checker, e: config.Edit) Error!Outcome {
        const target_path = try c.path(e.path);
        const spec = try c.editSpec(e);
        // An earlier step may create the file (`file` then `edit`); apply
        // checks again right before this step and fails if it is still
        // missing.
        const existing = (try c.sys.readFile(c.arena, target_path)) orelse
            return .{ .unknown = try std.fmt.allocPrint(c.arena, "'{s}' does not exist yet; an earlier step must create it", .{target_path}) };
        const updated = try edit.apply(c.arena, existing, spec);
        if (std.mem.eql(u8, existing, updated)) return .in_sync;
        const d = try diff.unified(c.arena, existing, updated, 3);
        return .{ .change = .{ .summary = try std.fmt.allocPrint(c.arena, "update content +{d} -{d}", .{ d.added, d.removed }), .diff = d } };
    }

    /// The edit with its strings rendered.
    pub fn editSpec(c: *Checker, e: config.Edit) Error!edit.Spec {
        const lines = try c.arena.alloc([]const u8, e.lines.len);
        for (e.lines, lines) |t, *o| o.* = try c.render(t);
        const absent = try c.arena.alloc([]const u8, e.absent.len);
        for (e.absent, absent) |t, *o| o.* = try c.render(t);
        const replace = try c.arena.alloc(edit.Spec.Replace, e.replace.len);
        for (e.replace, replace) |r, *o| o.* = .{ .match = try c.render(r.match), .with = try c.render(r.with) };
        const block: ?edit.Spec.Block = if (e.block) |b| .{
            .marker = try c.render(b.marker),
            .comment = b.comment,
            .content = if (b.template) try c.renderSource(b.content.value, b.content) else b.content.value,
        } else null;
        return .{ .lines = lines, .absent = absent, .replace = replace, .block = block };
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const yaml = @import("yaml.zig");
const resolve = @import("resolve.zig");
const context = @import("context.zig");

pub const TestRun = struct {
    arena: std.heap.ArenaAllocator,
    outcomes: []const Outcome,
    fake: *system.FakeSystem,

    pub fn deinit(t: *TestRun) void {
        t.arena.deinit();
    }
};

/// Check every action of `src` (default profile) on a fake machine.
pub fn checkOnFake(src: []const u8, f: facts_mod.Facts, files: []const system.FakeSystem.File, commands: []const system.FakeSystem.Command) !TestRun {
    var t: TestRun = .{ .arena = .init(testing.allocator), .outcomes = &.{}, .fake = undefined };
    errdefer t.arena.deinit();
    const a = t.arena.allocator();
    var diag: yaml.Diagnostic = .{};
    const cfg = config.parse(a, src, &diag) catch |err| {
        std.debug.print("{d}:{d}: {s}\n", .{ diag.pos.line, diag.pos.col, diag.message });
        return err;
    };
    const r = try resolve.resolve(a, cfg, &.{}, &diag);
    const scope = try a.create(template.Scope);
    scope.* = try context.rootScope(a, r, f, .{ .map = &.{.{ .name = "HOME", .value = .{ .string = "/home/me" } }} }, try context.placeholderSecrets(a, r.secrets));
    t.fake = try a.create(system.FakeSystem);
    t.fake.* = try .init(a, files, commands);
    var c: Checker = .{
        .arena = a,
        .sys = t.fake.system(),
        .machine = .{ .arena = a, .facts = f, .scope = scope },
        .home = "/home/me",
        .config_dir = "/conf",
    };
    const outcomes = try a.alloc(Outcome, r.steps.len);
    for (r.steps, outcomes) |s, *o| o.* = try c.check(s.action.*);
    t.outcomes = outcomes;
    return t;
}

pub const mac: facts_mod.Facts = .{ .os = .macos, .arch = "arm64", .pkg = "brew", .pkg_managers = &.{ "brew", "cask" }, .service = "launchd", .user = "me" };

fn expectSummary(o: Outcome, tag: std.meta.Tag(Outcome), summary: []const u8) !void {
    try testing.expectEqual(tag, std.meta.activeTag(o));
    const text = switch (o) {
        .create, .change => |ch| ch.summary,
        .unknown, .skipped => |s| s,
        .failed, .pending => |f| f.message,
        .in_sync => "",
    };
    try testing.expectEqualStrings(summary, text);
}

test "file: create, update, in sync" {
    var t = try checkOnFake(
        \\vars: { email: me@example.com }
        \\actions:
        \\  - file: ~/.gitconfig
        \\    template: true
        \\    content: |
        \\      [user]
        \\        email = {{ vars.email }}
        \\  - file: ~/.new
        \\    content: "hi\n"
        \\    mode: "0600"
        \\  - file: /etc/same
        \\    content: "same\n"
        \\    mode: "0644"
        \\  - file: /etc/meta
        \\    mode: "0600"
        \\    owner: root
        \\    group: "{{ facts.user }}"
    , mac, &.{
        .{ .path = "/home/me/.gitconfig", .content = "[user]\n  email = old@example.com\n" },
        .{ .path = "/etc/same", .content = "same\n" },
        .{ .path = "/etc/meta", .mode = 0o644, .user = "me", .group = "staff" },
    }, &.{});
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "update content +1 -1");
    try testing.expectEqualStrings("@@ -1,2 +1,2 @@\n [user]\n-  email = old@example.com\n+  email = me@example.com\n", o[0].change.diff.?.text);
    try expectSummary(o[1], .create, "create file, mode 0600 +1");
    try testing.expectEqualStrings("@@ -0,0 +1,1 @@\n+hi\n", o[1].create.diff.?.text);
    try testing.expectEqual(Outcome.in_sync, o[2]);
    try expectSummary(o[3], .change, "mode 0644 → 0600, owner me → root, group staff → me");
}

test "file: source, directories and links" {
    var t = try checkOnFake(
        \\vars: { name: zprov }
        \\actions:
        \\  - file: ~/.zshrc
        \\    source: files/zshrc
        \\    template: true
        \\  - file: ~/bin
        \\    type: directory
        \\    mode: "0755"
        \\  - file: ~/link
        \\    type: link
        \\    target: ~/dotfiles/link
        \\  - file: ~/other
        \\    type: link
        \\    target: /x
        \\  - file: ~/new-link
        \\    type: link
        \\    target: /x
        \\  - file: ~/was-file
        \\    type: directory
    , mac, &.{
        .{ .path = "/conf/files/zshrc", .content = "# {{ vars.name }}\n" },
        .{ .path = "/home/me/.zshrc", .content = "# zprov\n" },
        .{ .path = "/home/me/bin", .kind = .directory, .mode = 0o700 },
        .{ .path = "/home/me/link", .kind = .symlink, .target = "/home/me/dotfiles/link" },
        .{ .path = "/home/me/other", .kind = .symlink, .target = "/y" },
        .{ .path = "/home/me/was-file", .kind = .file },
    }, &.{});
    defer t.deinit();
    const o = t.outcomes;
    try testing.expectEqual(Outcome.in_sync, o[0]);
    try expectSummary(o[1], .change, "mode 0700 → 0755");
    try testing.expectEqual(Outcome.in_sync, o[2]);
    try expectSummary(o[3], .change, "link target /y → /x");
    try expectSummary(o[4], .create, "link to /x");
    try expectSummary(o[5], .failed, "'/home/me/was-file' already exists as a file; delete it first");
}

test "file: failures" {
    var t = try checkOnFake(
        \\actions:
        \\  - file: ~/a
        \\    source: files/missing
        \\  - file: "~/{{ env.NOPE }}"
        \\    content: x
    , mac, &.{}, &.{});
    defer t.deinit();
    try expectSummary(t.outcomes[0], .failed, "source '/conf/files/missing' does not exist");
    try testing.expectEqual(config.Pos{ .line = 3, .col = 13 }, t.outcomes[0].failed.pos.?);
    try expectSummary(t.outcomes[1], .failed, "'env.NOPE' is undefined");
    try testing.expectEqual(config.Pos{ .line = 4, .col = 21 }, t.outcomes[1].failed.pos.?);
}

test "directories are never replaced" {
    var t = try checkOnFake(
        \\actions:
        \\  - file: ~/dir
        \\    content: x
        \\  - file: ~/dir
        \\    type: link
        \\    target: /x
        \\  - file: ~/link
        \\    content: x
    , mac, &.{
        .{ .path = "/home/me/dir", .kind = .directory },
        .{ .path = "/home/me/link", .kind = .symlink, .target = "/y" },
    }, &.{});
    defer t.deinit();
    try expectSummary(t.outcomes[0], .failed, "'/home/me/dir' is a directory; zprov only replaces files and links");
    try expectSummary(t.outcomes[1], .failed, "'/home/me/dir' is a directory; zprov only replaces files and links");
    try expectSummary(t.outcomes[2], .change, "replace symlink with a file");
}

test "delete" {
    var t = try checkOnFake(
        \\actions:
        \\  - delete: ~/gone
        \\  - delete: ~/old
        \\  - delete: ~/dir
        \\  - delete: ~/tree
        \\    recursive: true
    , mac, &.{
        .{ .path = "/home/me/old" },
        .{ .path = "/home/me/dir", .kind = .directory },
        .{ .path = "/home/me/tree", .kind = .directory },
    }, &.{});
    defer t.deinit();
    const o = t.outcomes;
    try testing.expectEqual(Outcome.in_sync, o[0]);
    try expectSummary(o[1], .change, "delete file");
    try expectSummary(o[2], .change, "delete directory (fails if not empty; set 'recursive: true')");
    try expectSummary(o[3], .change, "delete directory recursively");
}

test "edit" {
    var t = try checkOnFake(
        \\actions:
        \\  - edit: /etc/ssh/sshd_config
        \\    replace:
        \\      - match: "*PermitRootLogin *"
        \\        with: "PermitRootLogin no"
        \\  - edit: /etc/done
        \\    lines: ["x"]
        \\  - edit: /etc/missing
        \\    lines: ["x"]
    , mac, &.{
        .{ .path = "/etc/ssh/sshd_config", .content = "Port 22\n#PermitRootLogin yes\n" },
        .{ .path = "/etc/done", .content = "x\n" },
    }, &.{});
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "update content +1 -1");
    try testing.expectEqual(Outcome.in_sync, o[1]);
    try expectSummary(o[2], .unknown, "'/etc/missing' does not exist yet; an earlier step must create it");
}

test "install and uninstall" {
    var t = try checkOnFake(
        \\actions:
        \\  - install: [git, jq]
        \\  - install: { macos.cask: firefox, linux.apt: firefox-esr }
        \\  - install: curl
        \\  - uninstall: [telnet, nano]
        \\  - install: [hashicorp/tap/terraform]
    , mac, &.{}, &.{
        .{ .argv = "brew list --formula -1", .stdout = "curl\ngit\ntelnet\nterraform\n" },
        .{ .argv = "brew list --cask -1", .stdout = "firefox-developer-edition\n" },
    });
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "install jq (brew)");
    try expectSummary(o[1], .change, "install firefox (cask)");
    try testing.expectEqual(Outcome.in_sync, o[2]);
    try expectSummary(o[3], .change, "uninstall telnet (brew)");
    try testing.expectEqual(Outcome.in_sync, o[4]);
    // Each list is read once for the whole plan.
    try testing.expectEqual(@as(usize, 2), t.fake.ran.items.len);
}

test "a failing package manager is an error, not 'not installed'" {
    var t = try checkOnFake(
        \\actions:
        \\  - install: { macos.cask: [slack, zed] }
    , mac, &.{}, &.{
        .{ .argv = "brew list --cask -1", .code = 1, .stderr = "Traceback\nError: Operation not permitted @ rb_sysopen\n" },
    });
    defer t.deinit();
    try expectSummary(t.outcomes[0], .failed, "cannot list installed packages: 'brew list --cask -1' exited with 1: Error: Operation not permitted @ rb_sysopen");
}

test "install on linux package managers" {
    const debian: facts_mod.Facts = .{ .os = .linux, .arch = "x86_64", .distro = "debian", .pkg = "apt", .pkg_managers = &.{ "apt", "dnf" }, .service = "systemd" };
    var t = try checkOnFake(
        \\actions:
        \\  - install: [git, vim, "libc6:i386"]
        \\  - install: { linux.dnf: htop }
        \\  - install: { linux.pacman: fd }
    , debian, &.{}, &.{
        .{ .argv = "dpkg-query -W -f=${Package} ${Architecture} ${Status}\n", .stdout = "git amd64 install ok installed\nvim amd64 deinstall ok config-files\nlibc6 i386 install ok installed\n" },
        .{ .argv = "rpm -qa --qf %{NAME}\n", .stdout = "htop\nbash\n" },
    });
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "install vim (apt)");
    try testing.expectEqual(Outcome.in_sync, o[1]);
    try expectSummary(o[2], .skipped, "no override for this platform");
}

test "install on Windows package managers" {
    const windows: facts_mod.Facts = .{ .os = .windows, .arch = "x86_64", .pkg = "winget", .pkg_managers = &.{ "winget", "choco" }, .shell = "pwsh" };
    var t = try checkOnFake(
        \\actions:
        \\  - install: [Git.Git, Microsoft.PowerToys]
        \\  - install: { windows.choco: [Firefox, 7zip] }
        \\  - install: { windows.winget: Odd.Failure }
    , windows, &.{}, &.{
        .{ .argv = "winget list --exact --id Git.Git --accept-source-agreements --disable-interactivity", .stdout = "Git  Git.Git  2.47.0  winget\n" },
        .{ .argv = "winget list --exact --id Microsoft.PowerToys --accept-source-agreements --disable-interactivity", .code = 0x14 },
        .{ .argv = "choco list --limit-output", .stdout = "chocolatey|2.4.1\r\nfirefox|133.0\r\n" },
        .{ .argv = "winget list --exact --id Odd.Failure --accept-source-agreements --disable-interactivity", .code = 1 },
    });
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "install Microsoft.PowerToys (winget)");
    try expectSummary(o[1], .change, "install 7zip (choco)");
    try expectSummary(o[2], .failed, "cannot check 'Odd.Failure': 'winget list' exited with 1");
}

test "install failures" {
    const bare: facts_mod.Facts = .{ .os = .linux, .arch = "x86_64" };
    var t = try checkOnFake(
        \\actions:
        \\  - install: git
    , bare, &.{}, &.{});
    defer t.deinit();
    try expectSummary(t.outcomes[0], .failed, "no package manager found on this machine");

    var u = try checkOnFake(
        \\actions:
        \\  - install: git
    , mac, &.{}, &.{});
    defer u.deinit();
    try expectSummary(u.outcomes[0], .failed, "'brew' is not available on this machine");
}

test "run" {
    var t = try checkOnFake(
        \\actions:
        \\  - run: install mise
        \\    creates: ~/.local/bin/mise
        \\  - run: install other
        \\    creates: ~/.local/bin/other
        \\  - run: gh auth login
        \\    skip_if: gh auth status
        \\  - run: [defaults, write, x]
        \\    run_if: [test, "1", "=", "1"]
        \\  - run: echo always
        \\  - run: echo maybe
        \\    run_if: "false"
    , mac, &.{.{ .path = "/home/me/.local/bin/mise" }}, &.{
        .{ .argv = "/bin/sh -c gh auth status" },
        .{ .argv = "test 1 = 1" },
        .{ .argv = "/bin/sh -c false", .code = 1 },
    });
    defer t.deinit();
    const o = t.outcomes;
    try testing.expectEqual(Outcome.in_sync, o[0]);
    try expectSummary(o[1], .change, "will run");
    try testing.expectEqual(Outcome.in_sync, o[2]);
    try expectSummary(o[3], .change, "will run");
    try expectSummary(o[4], .unknown, "will run (no check defined)");
    try testing.expectEqual(Outcome.in_sync, o[5]);
    // Checks ran, the actions themselves did not.
    for (t.fake.ran.items) |cmd| try testing.expect(std.mem.find(u8, cmd, "echo") == null);
}

test "run with another shell" {
    const windows: facts_mod.Facts = .{ .os = .windows, .arch = "x86_64", .shell = "pwsh" };
    var t = try checkOnFake(
        \\actions:
        \\  - run: echo a
        \\    skip_if: if (-not (Test-Path x)) { exit 1 }
        \\  - run: echo b
        \\    shell: cmd
        \\    skip_if: where git
        \\  - run: echo c
        \\    shell: bash
        \\    skip_if: "[ -f x ]"
    , windows, &.{}, &.{
        .{ .argv = "/tmp/zprov-2.cmd" },
        .{ .argv = "bash -c [ -f x ]", .code = 1 },
    });
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "will run");
    try testing.expect(std.mem.startsWith(u8, t.fake.ran.items[0], "pwsh -NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "));
    try testing.expectEqual(Outcome.in_sync, o[1]);
    try testing.expect(t.fake.find("/tmp/zprov-2.cmd") == null);
    try expectSummary(o[2], .change, "will run");
}

test "files on Windows ignore modes and reject owners" {
    const windows: facts_mod.Facts = .{ .os = .windows, .arch = "x86_64", .shell = "pwsh" };
    var t = try checkOnFake(
        \\actions:
        \\  - file: C:/Users/me/a
        \\    content: "a\n"
        \\    mode: "0600"
        \\  - file: C:/Users/me/b
        \\    content: "b\n"
        \\    mode: "0600"
        \\  - file: C:/Users/me/c
        \\    owner: me
    , windows, &.{.{ .path = "C:/Users/me/a", .content = "a\n", .mode = 0o644 }}, &.{});
    defer t.deinit();
    try testing.expectEqual(Outcome.in_sync, t.outcomes[0]);
    try expectSummary(t.outcomes[1], .create, "create file +1");
    try expectSummary(t.outcomes[2], .failed, "'owner' and 'group' are not supported on Windows");
}

test "links on Windows match either separator" {
    const windows: facts_mod.Facts = .{ .os = .windows, .arch = "x86_64", .shell = "pwsh" };
    var t = try checkOnFake(
        \\actions:
        \\  - file: ~/.gitconfig
        \\    type: link
        \\    target: ~/dotfiles/gitconfig
    , windows, &.{.{ .path = "/home/me/.gitconfig", .kind = .symlink, .target = "\\home\\me\\dotfiles\\gitconfig" }}, &.{});
    defer t.deinit();
    try testing.expectEqual(Outcome.in_sync, t.outcomes[0]);
}

test "cmd needs Windows" {
    var t = try checkOnFake(
        \\actions:
        \\  - run: echo b
        \\    shell: cmd
        \\    skip_if: where git
    , mac, &.{}, &.{});
    defer t.deinit();
    try expectSummary(t.outcomes[0], .failed, "'shell: cmd' works only on Windows");
    try testing.expectEqual(@as(usize, 0), t.fake.ran.items.len);
}

test "services" {
    const debian: facts_mod.Facts = .{ .os = .linux, .arch = "x86_64", .pkg = "apt", .pkg_managers = &.{"apt"}, .service = "systemd" };
    var t = try checkOnFake(
        \\actions:
        \\  - service: docker
        \\    enabled: true
        \\  - service: sshd
        \\  - service: { linux.systemd: syncthing }
        \\    scope: user
        \\    state: stopped
    , debian, &.{}, &.{
        .{ .argv = "systemctl is-active docker", .code = 3, .stdout = "inactive\n" },
        .{ .argv = "systemctl is-enabled docker", .code = 1, .stdout = "disabled\n" },
        .{ .argv = "systemctl is-active sshd", .stdout = "active\n" },
        .{ .argv = "systemctl is-enabled sshd", .stdout = "enabled\n" },
        .{ .argv = "systemctl --user is-active syncthing", .stdout = "active\n" },
        .{ .argv = "systemctl --user is-enabled syncthing", .stdout = "enabled\n" },
    });
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "start and enable docker (systemd)");
    try testing.expectEqual(Outcome.in_sync, o[1]);
    try expectSummary(o[2], .change, "stop syncthing (systemd)");
}

test "services on WSL without systemd" {
    const wsl: facts_mod.Facts = .{ .os = .linux, .wsl = true, .arch = "x86_64", .pkg = "apt", .pkg_managers = &.{"apt"} };
    var t = try checkOnFake(
        \\actions:
        \\  - service: docker
    , wsl, &.{}, &.{});
    defer t.deinit();
    try expectSummary(t.outcomes[0], .failed, "systemd is not running in this WSL distro; enable it with '[boot] systemd=true' in /etc/wsl.conf, then run 'wsl --shutdown' from Windows");
}

pub const sc_running = "\r\nSERVICE_NAME: Spooler\r\n        TYPE               : 110  WIN32_OWN_PROCESS  (interactive)\r\n        STATE              : 4  RUNNING\r\n                                (STOPPABLE, NOT_PAUSABLE, ACCEPTS_SHUTDOWN)\r\n";
pub const sc_stopped = "\r\nSERVICE_NAME: sshd\r\n        TYPE               : 10  WIN32_OWN_PROCESS\r\n        STATE              : 1  STOPPED\r\n";
pub fn scConfig(comptime start: []const u8) []const u8 {
    return "[SC] QueryServiceConfig SUCCESS\r\n\r\nSERVICE_NAME: x\r\n        TYPE               : 10  WIN32_OWN_PROCESS\r\n        START_TYPE         : " ++ start ++ "\r\n        ERROR_CONTROL      : 1   NORMAL\r\n";
}

test "services on Windows" {
    const windows: facts_mod.Facts = .{ .os = .windows, .arch = "x86_64", .service = "scm", .shell = "pwsh" };
    var t = try checkOnFake(
        \\actions:
        \\  - service: Spooler
        \\    enabled: true
        \\  - service: { windows.scm: sshd }
        \\    enabled: true
        \\  - service: Nope
        \\  - service: sshd
        \\    scope: user
    , windows, &.{}, &.{
        .{ .argv = "sc.exe query Spooler", .stdout = sc_running },
        .{ .argv = "sc.exe qc Spooler", .stdout = scConfig("2   AUTO_START") },
        .{ .argv = "sc.exe query sshd", .stdout = sc_stopped },
        .{ .argv = "sc.exe qc sshd", .stdout = scConfig("3   DEMAND_START") },
        .{ .argv = "sc.exe query Nope", .code = 1060 & 0xFF, .stdout = "[SC] EnumQueryServicesStatus:OpenService FAILED 1060:\r\n" },
    });
    defer t.deinit();
    const o = t.outcomes;
    try testing.expectEqual(Outcome.in_sync, o[0]);
    try expectSummary(o[1], .change, "start and enable sshd (scm)");
    try expectSummary(o[2], .failed, "there is no service named 'Nope'");
    try expectSummary(o[3], .failed, "'scope: user' is not supported for Windows services");
}

test "services on macOS" {
    var t = try checkOnFake(
        \\actions:
        \\  - service: { macos.brew: colima }
        \\    enabled: true
        \\  - service: { macos.launchd: com.example.backup }
        \\    scope: user
        \\  - service: { macos.launchd: com.example.off }
    , mac, &.{}, &.{
        .{ .argv = "brew services info colima --json", .stdout = "[{\"name\":\"colima\",\"running\":false,\"loaded\":false,\"pid\":null}]" },
        .{ .argv = "id -u", .stdout = "501\n" },
        .{ .argv = "launchctl print gui/501/com.example.backup", .stdout = "gui/501/com.example.backup = {\n\tstate = running\n}" },
        .{ .argv = "launchctl print-disabled gui/501", .stdout = "disabled services = {\n}" },
        .{ .argv = "launchctl print system/com.example.off", .code = 113 },
        .{ .argv = "launchctl print-disabled system", .stdout = "" },
    });
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "start and enable colima (brew)");
    try testing.expectEqual(Outcome.in_sync, o[1]);
    try expectSummary(o[2], .change, "start com.example.off (launchd)");
}

test "unavailable secrets make steps unknown" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: yaml.Diagnostic = .{};
    const cfg = try config.parse(a,
        \\secrets:
        \\  gh: { 1password: op://x/y/z }
        \\actions:
        \\  - file: /home/me/token
        \\    template: true
        \\    content: "{{ secrets.gh }}"
        \\  - run: echo
        \\    when: secrets.gh != ""
    , &diag);
    const r = try resolve.resolve(a, cfg, &.{}, &diag);
    var fake: system.FakeSystem = try .init(a, &.{}, &.{});
    var resolver: @import("secrets.zig").Resolver = .{ .arena = a, .sys = fake.system(), .facts = mac, .secrets = r.secrets };
    const scope = try context.rootScope(a, r, mac, .{ .map = &.{} }, try context.lazySecrets(a, &resolver));
    var c: Checker = .{ .arena = a, .sys = fake.system(), .machine = .{ .arena = a, .facts = mac, .scope = &scope }, .home = "/home/me", .config_dir = "/conf" };
    try expectSummary(try c.check(r.steps[0].action.*), .pending, "'secrets.gh' is unavailable: needs 'op' (1Password CLI), which is not installed");
    try expectSummary(try c.check(r.steps[1].action.*), .pending, "when: 'secrets.gh' is unavailable: needs 'op' (1Password CLI), which is not installed");
}

test "skipped steps" {
    var t = try checkOnFake(
        \\vars: { work: false }
        \\actions:
        \\  - file: x
        \\    platforms: [linux]
        \\  - file: y
        \\    when: vars.work
    , mac, &.{}, &.{});
    defer t.deinit();
    try expectSummary(t.outcomes[0], .skipped, "not for this platform");
    try expectSummary(t.outcomes[1], .skipped, "when: vars.work is false");
}
