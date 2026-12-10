//! Applying one action: the half of `apply` that changes the machine
//! (docs/SPEC.md §5). Each action recomputes what it needs right before
//! acting, so it is correct whatever earlier steps did.
const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const facts_mod = @import("facts.zig");
const system = @import("system.zig");
const checks = @import("checks.zig");
const Progress = @import("progress.zig").Progress;
const edit = @import("edit.zig");

pub const Error = error{
    /// The action failed; `Executor.failure` says why.
    ApplyFailed,
} || Allocator.Error;

pub const SudoMode = enum { auto, never };

pub const Executor = struct {
    checker: *checks.Checker,
    sudo_mode: SudoMode = .auto,
    /// Where files are staged before `sudo cp` puts them in place.
    tmp_dir: []const u8 = "/tmp",
    /// sudo can run commands without prompting (checked or authenticated).
    sudo_ready: bool = false,
    /// The live status line, on a terminal: commands report their output
    /// to it, and it is hidden while `sudo -v` asks for a password.
    progress: ?*Progress = null,
    failure: checks.Failure = .{ .message = "" },

    fn arena(e: *Executor) Allocator {
        return e.checker.arena;
    }

    fn sys(e: *Executor) system.System {
        return e.checker.sys;
    }

    fn fail(e: *Executor, pos: ?config.Pos, comptime fmt: []const u8, args: anytype) Error {
        e.failure = .{ .pos = pos, .message = try std.fmt.allocPrint(e.arena(), fmt, args) };
        return error.ApplyFailed;
    }

    /// Convert errors from checker helpers (rendering, inspection).
    fn lift(e: *Executor, err: checks.Error) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.CheckFailed => blk: {
                e.failure = e.checker.failure;
                break :blk error.ApplyFailed;
            },
            error.SystemError, error.AccessDenied => e.fail(null, "{s}", .{e.sys().lastError()}),
            error.SecretUnavailable => blk: {
                e.failure = e.checker.failure;
                break :blk error.ApplyFailed;
            },
        };
    }

    /// Apply `a`, which `plan` found to need a change.
    pub fn apply(e: *Executor, a: config.Action) Error!void {
        // Any step can install or remove packages (a `run` of a script too).
        defer e.checker.forgetPackages();
        return switch (a.kind) {
            .file => |f| e.file(a, f),
            .edit => |ed| e.editFile(a, ed),
            .delete => |d| e.delete(a, d),
            .install => |p| e.packages(a, p, .install),
            .uninstall => |p| e.packages(a, p, .uninstall),
            .run => |r| e.run(a, r),
            .service => |s| e.service(a, s),
        };
    }

    // -- privileges -------------------------------------------------------

    fn sudoAllowed(e: *Executor, a: config.Action) bool {
        return a.sudo != .never and e.sudo_mode != .never;
    }

    /// Authenticate once before the first use: nothing to do when sudo
    /// needs no password (`sudo -n true` succeeds), else `sudo -v` on the
    /// terminal. `sudo -v` alone could still prompt under NOPASSWD, since
    /// it asks unless every sudoers entry for the user is NOPASSWD.
    fn ensureSudo(e: *Executor, a: config.Action) Error!void {
        if (!e.sudoAllowed(a))
            return e.fail(a.pos, "this action needs root, but sudo is disabled ({s})", .{if (a.sudo == .never) "sudo: false" else "--sudo never"});
        if (e.sudo_ready) return;
        const probe = e.sys().run(e.arena(), &.{ "sudo", "-n", "true" }, .{}) catch |err| return e.lift(err);
        if (probe.ok()) {
            e.sudo_ready = true;
            return;
        }
        if (e.progress) |p| p.pause();
        defer if (e.progress) |p| p.@"resume"();
        const code = e.sys().runAttached(e.arena(), &.{ "sudo", "-v" }) catch |err| return e.lift(err);
        if (code != 0) return e.fail(a.pos, "sudo authentication failed", .{});
        e.sudo_ready = true;
    }

    /// Run a command, through `sudo -n` when `root`; fails on a non-zero
    /// exit with the end of its output.
    fn command(e: *Executor, a: config.Action, argv: []const []const u8, options: system.RunOptions, root: bool) Error!void {
        return e.commandAs(a, argv, null, options, root);
    }

    /// `command`, named `label` in error messages instead of its argv.
    fn commandAs(e: *Executor, a: config.Action, argv: []const []const u8, label: ?[]const u8, options: system.RunOptions, root: bool) Error!void {
        var full = argv;
        var opts = options;
        if (e.progress) |p| if (!opts.interactive) {
            opts.watch = p.watch();
        };
        // Windows has no sudo: such a command needs zprov itself to run
        // elevated, which the error then says.
        const windows = e.checker.machine.facts.os == .windows;
        if (root and !windows) {
            try e.ensureSudo(a);
            // Pass the environment through `env`, which sudo would drop.
            var list: std.ArrayList([]const u8) = .empty;
            try list.appendSlice(e.arena(), &.{ "sudo", "-n" });
            if (options.env.len > 0) {
                try list.append(e.arena(), "env");
                for (options.env) |v| try list.append(e.arena(), try std.fmt.allocPrint(e.arena(), "{s}={s}", .{ v.name, v.value }));
            }
            try list.appendSlice(e.arena(), argv);
            full = list.items;
            opts.env = &.{};
        }
        const res = e.sys().run(e.arena(), full, opts) catch |err| return e.lift(err);
        if (res.ok()) return;
        const output = std.mem.trim(u8, if (res.stderr.len > 0) res.stderr else res.stdout, " \n");
        const tail = output[(std.mem.findScalarLast(u8, output[0..output.len -| 1], '\n') orelse 0)..];
        const joined = label orelse try std.mem.join(e.arena(), " ", full);
        const hint = if (root and windows) " (it may need an elevated terminal)" else "";
        if (res.code) |code|
            return e.fail(a.pos, "'{s}' exited with {d}{s}{s}{s}", .{ joined, code, if (tail.len > 0) ": " else "", std.mem.trim(u8, tail, " \r\n"), hint });
        return e.fail(a.pos, "'{s}' was killed by a signal", .{joined});
    }

    /// Run a file operation; on a permission error, retry it through sudo
    /// with `fallback` (when allowed).
    fn privileged(e: *Executor, a: config.Action, result: system.Error!void, fallback: []const []const u8) Error!void {
        result catch |err| switch (err) {
            error.AccessDenied => {
                if (e.checker.machine.facts.os == .windows) return e.fail(a.pos, "{s} (run zprov from an elevated terminal)", .{e.sys().lastError()});
                if (!e.sudoAllowed(a)) return e.fail(a.pos, "{s}", .{e.sys().lastError()});
                return e.command(a, fallback, .{}, true);
            },
            else => return e.lift(err),
        };
    }

    fn octal(e: *Executor, mode: u12) Error![]const u8 {
        return std.fmt.allocPrint(e.arena(), "{o:0>4}", .{mode});
    }

    fn write(e: *Executor, a: config.Action, path: []const u8, data: []const u8, mode: ?u12) Error!void {
        e.sys().writeFile(e.arena(), path, data, mode) catch |err| switch (err) {
            error.AccessDenied => {
                if (e.checker.machine.facts.os == .windows) return e.fail(a.pos, "{s} (run zprov from an elevated terminal)", .{e.sys().lastError()});
                if (!e.sudoAllowed(a)) return e.fail(a.pos, "{s}", .{e.sys().lastError()});
                // Stage as ourselves, then copy in place as root (cp keeps
                // the target's owner and mode when it exists).
                const staged = try std.fmt.allocPrint(e.arena(), "{s}/zprov-{s}", .{ e.tmp_dir, std.fs.path.basename(path) });
                e.sys().writeFile(e.arena(), staged, data, 0o600) catch |err2| return e.lift(err2);
                defer e.sys().delete(staged, false) catch {};
                try e.command(a, &.{ "cp", staged, path }, .{}, true);
                if (mode) |m| try e.command(a, &.{ "chmod", try e.octal(m), path }, .{}, true);
            },
            else => return e.lift(err),
        };
    }

    fn makeDir(e: *Executor, a: config.Action, path: []const u8, mode: ?u12) Error!void {
        try e.privileged(a, e.sys().makeDir(path, mode), &.{ "mkdir", "-p", path });
        if (mode) |m| if (e.sys().info(path) catch |err| return e.lift(err)) |i| if (i.mode != m)
            try e.command(a, &.{ "chmod", try e.octal(m), path }, .{}, true);
    }

    fn ensureParent(e: *Executor, a: config.Action, path: []const u8) Error!void {
        const parent = std.fs.path.dirname(path) orelse return;
        if ((e.sys().info(parent) catch |err| return e.lift(err)) == null) try e.makeDir(a, parent, null);
    }

    fn setOwner(e: *Executor, a: config.Action, path: []const u8, f: config.File) Error!void {
        if (f.owner == null and f.group == null) return;
        const current = (e.sys().owner(e.arena(), path) catch |err| return e.lift(err)) orelse return;
        const user = if (f.owner) |o| e.checker.render(o) catch |err| return e.lift(err) else current.user;
        const group = if (f.group) |g| e.checker.render(g) catch |err| return e.lift(err) else current.group;
        if (std.mem.eql(u8, user, current.user) and std.mem.eql(u8, group, current.group)) return;
        const spec = try std.fmt.allocPrint(e.arena(), "{s}:{s}", .{ user, group });
        // Changing ownership usually needs root; try as ourselves first.
        const res = e.sys().run(e.arena(), &.{ "chown", "-h", spec, path }, .{}) catch |err| return e.lift(err);
        if (!res.ok()) try e.command(a, &.{ "chown", "-h", spec, path }, .{}, true);
    }

    // -- actions ----------------------------------------------------------

    fn file(e: *Executor, a: config.Action, f: config.File) Error!void {
        const c = e.checker;
        const path = c.path(f.path) catch |err| return e.lift(err);
        switch (f.type) {
            .file => {
                try e.ensureParent(a, path);
                const wanted = c.wantedContent(f) catch |err| return e.lift(err);
                const cur = e.sys().info(path) catch |err| return e.lift(err);
                const existing = if (cur != null and cur.?.kind == .file) (e.sys().readFile(e.arena(), path) catch |err| return e.lift(err)) else null;
                if (wanted) |w| {
                    if (existing == null or !std.mem.eql(u8, existing.?, w)) try e.write(a, path, w, f.mode);
                } else if (existing == null) {
                    try e.write(a, path, "", f.mode);
                }
                if (f.mode) |m| if (e.sys().info(path) catch |err| return e.lift(err)) |i| if (i.mode != m)
                    try e.privileged(a, e.sys().setMode(path, m), &.{ "chmod", try e.octal(m), path });
            },
            .directory => try e.makeDir(a, path, f.mode),
            .link => {
                try e.ensureParent(a, path);
                const target = system.expandHome(e.arena(), c.render(f.target.?) catch |err| return e.lift(err), c.home) catch |err| return e.lift(err);
                try e.privileged(a, e.sys().symlink(e.arena(), target, path), &.{ "ln", "-sfn", target, path });
            },
        }
        try e.setOwner(a, path, f);
    }

    fn editFile(e: *Executor, a: config.Action, ed: config.Edit) Error!void {
        const c = e.checker;
        const path = c.path(ed.path) catch |err| return e.lift(err);
        const existing = (e.sys().readFile(e.arena(), path) catch |err| return e.lift(err)) orelse
            return e.fail(ed.path.pos, "'{s}' does not exist", .{path});
        const spec = c.editSpec(ed) catch |err| return e.lift(err);
        const updated = try edit.apply(e.arena(), existing, spec);
        if (!std.mem.eql(u8, existing, updated)) try e.write(a, path, updated, null);
    }

    fn delete(e: *Executor, a: config.Action, d: config.Delete) Error!void {
        const path = e.checker.path(d.path) catch |err| return e.lift(err);
        const cur = (e.sys().info(path) catch |err| return e.lift(err)) orelse return;
        const fallback: []const []const u8 = if (cur.kind != .directory)
            &.{ "rm", "-f", path }
        else if (d.recursive)
            &.{ "rm", "-rf", path }
        else
            &.{ "rmdir", path };
        try e.privileged(a, e.sys().delete(path, d.recursive), fallback);
    }

    fn packages(e: *Executor, a: config.Action, p: config.Packages, comptime direction: enum { install, uninstall }) Error!void {
        const c = e.checker;
        const choice = p.choices[facts_mod.choose(p.choices, c.machine.facts).?];
        const mgr = c.manager(choice.selector) orelse return e.fail(choice.pos, "no package manager found on this machine", .{});
        var names: std.ArrayList([]const u8) = .empty;
        for (choice.value.?) |t| {
            const name = c.render(t) catch |err| return e.lift(err);
            const installed = c.isInstalled(mgr, name, t.pos) catch |err| return e.lift(err);
            if (installed != (direction == .install)) try names.append(e.arena(), name);
        }
        if (names.items.len == 0) return;

        const eql = std.mem.eql;
        const install = direction == .install;
        const base: []const []const u8 = if (eql(u8, mgr, "brew"))
            if (install) &.{ "brew", "install" } else &.{ "brew", "uninstall" }
        else if (eql(u8, mgr, "cask"))
            if (install) &.{ "brew", "install", "--cask" } else &.{ "brew", "uninstall", "--cask" }
        else if (eql(u8, mgr, "apt"))
            if (install) &.{ "apt-get", "install", "-y" } else &.{ "apt-get", "remove", "-y" }
        else if (eql(u8, mgr, "dnf"))
            if (install) &.{ "dnf", "install", "-y" } else &.{ "dnf", "remove", "-y" }
        else if (eql(u8, mgr, "pacman"))
            if (install) &.{ "pacman", "-S", "--noconfirm", "--needed" } else &.{ "pacman", "-R", "--noconfirm" }
        else if (eql(u8, mgr, "choco"))
            if (install) &.{ "choco", "install", "-y", "--no-progress" } else &.{ "choco", "uninstall", "-y" }
        else if (eql(u8, mgr, "winget")) {
            // One id per call: winget takes a single query.
            for (names.items) |id| {
                const argv: []const []const u8 = if (install)
                    &.{ "winget", "install", "--exact", "--id", id, "--silent", "--accept-package-agreements", "--accept-source-agreements", "--disable-interactivity" }
                else
                    &.{ "winget", "uninstall", "--exact", "--id", id, "--silent", "--accept-source-agreements", "--disable-interactivity" };
                try e.command(a, argv, .{}, false);
            }
            return;
        } else return e.fail(choice.pos, "{s} is not supported yet", .{mgr});
        const argv = try std.mem.concat(e.arena(), []const u8, &.{ base, names.items });
        const is_brew = eql(u8, mgr, "brew") or eql(u8, mgr, "cask");
        // Homebrew refuses to run as root.
        if (is_brew and a.sudo == .always) return e.fail(a.pos, "Homebrew must not run as root; remove 'sudo: true'", .{});
        // Windows has no sudo: Chocolatey needs an elevated terminal.
        const root = !is_brew and a.sudo != .never and c.machine.facts.os != .windows;
        const env: []const system.EnvVar = if (eql(u8, mgr, "apt")) &.{.{ .name = "DEBIAN_FRONTEND", .value = "noninteractive" }} else &.{};
        try e.command(a, argv, .{ .env = env }, root);
    }

    fn run(e: *Executor, a: config.Action, r: config.Run) Error!void {
        const c = e.checker;
        var options = c.runOptions(r) catch |err| return e.lift(err);
        if (r.stdin) |t| options.stdin = c.render(t) catch |err| return e.lift(err);
        switch (r.command) {
            .shell => |t| {
                const sh = c.shellFor(r);
                const prepared = c.prepareShell(sh, t) catch |err| return e.lift(err);
                defer e.sys().finishShell(prepared);
                // sh's argv reads well; the others hide the command
                // (encoded, or in a script).
                const label = if (sh == .sh) null else try std.fmt.allocPrint(e.arena(), "{t}: {s}", .{ sh, prepared.command });
                try e.commandAs(a, prepared.argv, label, options, a.sudo == .always);
            },
            .argv => |list| {
                const argv = try e.arena().alloc([]const u8, list.len);
                for (list, argv) |t, *o| o.* = c.render(t) catch |err| return e.lift(err);
                try e.command(a, argv, options, a.sudo == .always);
            },
        }
    }

    fn service(e: *Executor, a: config.Action, svc: config.Service) Error!void {
        const c = e.checker;
        const choice = svc.name.choices[facts_mod.choose(svc.name.choices, c.machine.facts).?];
        const name = c.render(choice.value.?) catch |err| return e.lift(err);
        const backend = c.serviceBackend(choice.selector, choice.pos) catch |err| return e.lift(err);
        const state = c.serviceState(backend, name, svc.scope, choice.value.?.pos) catch |err| return e.lift(err);
        const want_running = svc.state == .running;
        const system_scope = svc.scope == .system;
        const root = system_scope and a.sudo != .never and backend != .brew;

        switch (backend) {
            .systemd => {
                const base: []const []const u8 = if (system_scope) &.{"systemctl"} else &.{ "systemctl", "--user" };
                if (svc.enabled) |want| if (state.enabled != want)
                    try e.command(a, try std.mem.concat(e.arena(), []const u8, &.{ base, &.{ if (want) "enable" else "disable", name } }), .{}, root);
                if (state.running != want_running)
                    try e.command(a, try std.mem.concat(e.arena(), []const u8, &.{ base, &.{ if (want_running) "start" else "stop", name } }), .{}, root);
            },
            .scm => {
                if (svc.enabled) |want| if (state.enabled != want)
                    try e.command(a, &.{ "sc.exe", "config", name, "start=", if (want) "auto" else "demand" }, .{}, root);
                if (state.running != want_running)
                    try e.command(a, &.{ "sc.exe", if (want_running) "start" else "stop", name }, .{}, root);
            },
            .launchd => {
                const domain = if (system_scope) "system" else blk: {
                    const id = e.sys().run(e.arena(), &.{ "id", "-u" }, .{}) catch |err| return e.lift(err);
                    break :blk try std.fmt.allocPrint(e.arena(), "gui/{s}", .{std.mem.trim(u8, id.stdout, " \n")});
                };
                const target = try std.fmt.allocPrint(e.arena(), "{s}/{s}", .{ domain, name });
                if (svc.enabled) |want| if (state.enabled != want)
                    try e.command(a, &.{ "launchctl", if (want) "enable" else "disable", target }, .{}, root);
                if (want_running and !state.running) {
                    const loaded = (e.sys().run(e.arena(), &.{ "launchctl", "print", target }, .{}) catch |err| return e.lift(err)).ok();
                    if (!loaded) {
                        const plist = if (system_scope)
                            try std.fmt.allocPrint(e.arena(), "/Library/LaunchDaemons/{s}.plist", .{name})
                        else
                            try std.fmt.allocPrint(e.arena(), "{s}/Library/LaunchAgents/{s}.plist", .{ c.home, name });
                        try e.command(a, &.{ "launchctl", "bootstrap", domain, plist }, .{}, root);
                    }
                    try e.command(a, &.{ "launchctl", "kickstart", target }, .{}, root);
                } else if (!want_running and state.running) {
                    try e.command(a, &.{ "launchctl", "bootout", target }, .{}, root);
                }
            },
            .brew => {
                if (want_running and (!state.running or (svc.enabled != null and state.enabled != svc.enabled.?))) {
                    // `start` also registers it to start at login; `run` does not.
                    const verb = if (svc.enabled == false) "run" else "start";
                    if (state.running) try e.command(a, &.{ "brew", "services", "stop", name }, .{}, false);
                    try e.command(a, &.{ "brew", "services", verb, name }, .{}, false);
                } else if (!want_running and state.running) {
                    try e.command(a, &.{ "brew", "services", "stop", name }, .{}, false);
                }
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const yaml = @import("yaml.zig");
const resolve = @import("resolve.zig");
const context = @import("context.zig");
const template = @import("template.zig");

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    fake: *system.FakeSystem,
    checker: *checks.Checker,
    executor: Executor,
    steps: []const resolve.Step,

    fn init(src: []const u8, f: facts_mod.Facts, files: []const system.FakeSystem.File, commands: []const system.FakeSystem.Command) !*Fixture {
        const fx = try testing.allocator.create(Fixture);
        fx.arena = .init(testing.allocator);
        const a = fx.arena.allocator();
        var diag: yaml.Diagnostic = .{};
        const cfg = try config.parse(a, src, &diag);
        const r = try resolve.resolve(a, cfg, &.{}, &diag);
        const scope = try a.create(template.Scope);
        scope.* = try context.rootScope(a, r, f, .{ .map = &.{} }, .{ .map = &.{} });
        fx.fake = try a.create(system.FakeSystem);
        fx.fake.* = try .init(a, files, commands);
        fx.checker = try a.create(checks.Checker);
        fx.checker.* = .{
            .arena = a,
            .sys = fx.fake.system(),
            .machine = .{ .arena = a, .facts = f, .scope = scope },
            .home = "/home/me",
            .config_dir = "/conf",
        };
        fx.executor = .{ .checker = fx.checker };
        fx.steps = r.steps;
        return fx;
    }

    fn deinit(fx: *Fixture) void {
        fx.arena.deinit();
        testing.allocator.destroy(fx);
    }

    /// Apply every step; returns the failure message of the first failure.
    fn applyAll(fx: *Fixture) !?[]const u8 {
        for (fx.steps) |s| {
            fx.executor.apply(s.action.*) catch |err| switch (err) {
                error.ApplyFailed => return fx.executor.failure.message,
                else => return err,
            };
        }
        return null;
    }

    /// Every step now checks as in sync.
    fn expectConverged(fx: *Fixture) !void {
        for (fx.steps) |s| {
            const o = try fx.checker.check(s.action.*);
            testing.expectEqual(checks.Outcome.in_sync, o) catch |err| {
                std.debug.print("step {s}: {any}\n", .{ s.id, o });
                return err;
            };
        }
    }

    fn ran(fx: *Fixture) []const []const u8 {
        return fx.fake.ran.items;
    }
};

const mac = checks.mac;

test "files, directories, links and edits converge" {
    var fx = try Fixture.init(
        \\vars: { email: me@example.com }
        \\actions:
        \\  - file: ~/.config/git/config
        \\    template: true
        \\    content: "email = {{ vars.email }}\n"
        \\    mode: "0600"
        \\  - file: ~/.hushlogin
        \\  - file: ~/bin
        \\    type: directory
        \\    mode: "0700"
        \\  - file: ~/.zshrc
        \\    type: link
        \\    target: ~/dotfiles/zshrc
        \\  - edit: ~/.profile
        \\    lines: ["export EDITOR=nvim"]
        \\  - delete: ~/old
    , mac, &.{
        .{ .path = "/home/me", .kind = .directory },
        .{ .path = "/home/me/.zshrc", .content = "old" },
        .{ .path = "/home/me/.profile", .content = "PATH=x\n" },
        .{ .path = "/home/me/old" },
    }, &.{});
    defer fx.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try fx.applyAll());
    try fx.expectConverged();
    try testing.expectEqualStrings("email = me@example.com\n", fx.fake.find("/home/me/.config/git/config").?.content);
    try testing.expectEqual(system.Kind.directory, fx.fake.find("/home/me/.config/git").?.kind);
    try testing.expectEqualStrings("PATH=x\nexport EDITOR=nvim\n", fx.fake.find("/home/me/.profile").?.content);
    try testing.expect(fx.fake.find("/home/me/old") == null);
}

test "permission errors retry through sudo" {
    var fx = try Fixture.init(
        \\actions:
        \\  - file: /etc/motd
        \\    content: "hello\n"
        \\    mode: "0644"
        \\  - file: /etc/nosudo
        \\    content: x
        \\    sudo: false
    , mac, &.{.{ .path = "/etc", .kind = .directory }}, &.{
        .{ .argv = "sudo -n true", .code = 1, .stderr = "sudo: a password is required" },
        .{ .argv = "sudo -v" },
        .{ .argv = "sudo -n cp /tmp/zprov-motd /etc/motd" },
        .{ .argv = "sudo -n chmod 0644 /etc/motd" },
    });
    defer fx.deinit();
    fx.fake.protected = &.{"/etc/"};
    try fx.executor.apply(fx.steps[0].action.*);
    try testing.expectEqualStrings("sudo -n true", fx.ran()[0]);
    try testing.expectEqualStrings("sudo -v", fx.ran()[1]);
    try testing.expectEqualStrings("sudo -n cp /tmp/zprov-motd /etc/motd", fx.ran()[2]);
    try testing.expectError(error.ApplyFailed, fx.executor.apply(fx.steps[1].action.*));
}

test "passwordless sudo does not prompt" {
    const debian: facts_mod.Facts = .{ .os = .linux, .arch = "x86_64", .pkg = "apt", .pkg_managers = &.{"apt"}, .service = "systemd" };
    var fx = try Fixture.init(
        \\actions:
        \\  - install: [git]
        \\  - install: [vim]
    , debian, &.{}, &.{
        .{ .argv = "dpkg-query -W -f=${Package} ${Architecture} ${Status}\n" },
        .{ .argv = "sudo -n true" },
        .{ .argv = "sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y git" },
        .{ .argv = "sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y vim" },
    });
    defer fx.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try fx.applyAll());
    var probes: usize = 0;
    for (fx.ran()) |cmd| {
        try testing.expect(!std.mem.eql(u8, cmd, "sudo -v"));
        if (std.mem.eql(u8, cmd, "sudo -n true")) probes += 1;
    }
    try testing.expectEqual(@as(usize, 1), probes);
}

test "packages" {
    var fx = try Fixture.init(
        \\actions:
        \\  - install: [git, jq]
        \\  - install: { macos.cask: firefox }
        \\  - uninstall: telnet
    , mac, &.{}, &.{
        .{ .argv = "brew list --formula -1", .stdout = "git\ntelnet\n" },
        .{ .argv = "brew install jq" },
        .{ .argv = "brew list --cask -1" },
        .{ .argv = "brew install --cask firefox" },
        .{ .argv = "brew uninstall telnet" },
    });
    defer fx.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try fx.applyAll());
    var installs: usize = 0;
    for (fx.ran()) |cmd| {
        if (std.mem.startsWith(u8, cmd, "brew install") or std.mem.startsWith(u8, cmd, "brew uninstall")) installs += 1;
        try testing.expect(!std.mem.startsWith(u8, cmd, "sudo"));
    }
    try testing.expectEqual(@as(usize, 3), installs);
    // The formula list is read again after jq was installed.
    var lists: usize = 0;
    for (fx.ran()) |cmd| {
        if (std.mem.eql(u8, cmd, "brew list --formula -1")) lists += 1;
    }
    try testing.expectEqual(@as(usize, 2), lists);
}

test "apt uses sudo and a non-interactive frontend" {
    const debian: facts_mod.Facts = .{ .os = .linux, .arch = "x86_64", .pkg = "apt", .pkg_managers = &.{"apt"}, .service = "systemd" };
    var fx = try Fixture.init(
        \\actions:
        \\  - install: [git, vim]
    , debian, &.{}, &.{
        .{ .argv = "dpkg-query -W -f=${Package} ${Architecture} ${Status}\n", .stdout = "vim amd64 install ok installed\n" },
        .{ .argv = "sudo -v" },
        .{ .argv = "sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y git" },
    });
    defer fx.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try fx.applyAll());
    try testing.expectEqualStrings("sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y git", fx.ran()[fx.ran().len - 1]);
}

test "run passes stdin to the command only" {
    var fx = try Fixture.init(
        \\vars: { token: t0k }
        \\actions:
        \\  - run: gh auth login --with-token
        \\    stdin: "{{ vars.token }}"
        \\    skip_if: gh auth status
    , mac, &.{}, &.{
        .{ .argv = "/bin/sh -c gh auth status", .code = 1 },
        .{ .argv = "/bin/sh -c gh auth login --with-token" },
    });
    defer fx.deinit();
    _ = try fx.checker.check(fx.steps[0].action.*);
    try fx.executor.apply(fx.steps[0].action.*);
    const inputs = fx.fake.inputs.items;
    try testing.expectEqual(@as(?[]const u8, null), inputs[0]);
    try testing.expectEqualStrings("t0k", inputs[inputs.len - 1].?);
}

test "failed commands report their exit code and output" {
    var fx = try Fixture.init(
        \\actions:
        \\  - run: [make, install]
        \\  - install: jq
        \\    sudo: true
    , mac, &.{}, &.{
        .{ .argv = "make install", .code = 2, .stdout = "compiling\nerror: missing header\n" },
        .{ .argv = "brew list --formula -1" },
    });
    defer fx.deinit();
    try testing.expectError(error.ApplyFailed, fx.executor.apply(fx.steps[0].action.*));
    try testing.expectEqualStrings("'make install' exited with 2: error: missing header", fx.executor.failure.message);
    try testing.expectError(error.ApplyFailed, fx.executor.apply(fx.steps[1].action.*));
    try testing.expectEqualStrings("Homebrew must not run as root; remove 'sudo: true'", fx.executor.failure.message);
}

test "packages on Windows" {
    const windows: facts_mod.Facts = .{ .os = .windows, .arch = "x86_64", .pkg = "winget", .pkg_managers = &.{ "winget", "choco" }, .shell = "pwsh" };
    var fx = try Fixture.init(
        \\actions:
        \\  - install: [Git.Git, Microsoft.PowerToys]
        \\  - uninstall: { windows.choco: [7zip, firefox] }
    , windows, &.{}, &.{
        .{ .argv = "winget list --exact --id Git.Git --accept-source-agreements --disable-interactivity", .code = 0x14 },
        .{ .argv = "winget list --exact --id Microsoft.PowerToys --accept-source-agreements --disable-interactivity", .code = 0x14 },
        .{ .argv = "winget install --exact --id Git.Git --silent --accept-package-agreements --accept-source-agreements --disable-interactivity" },
        .{ .argv = "winget install --exact --id Microsoft.PowerToys --silent --accept-package-agreements --accept-source-agreements --disable-interactivity" },
        .{ .argv = "choco list --limit-output", .stdout = "7zip|24.8.0\r\n" },
        .{ .argv = "choco uninstall -y 7zip" },
    });
    defer fx.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try fx.applyAll());
    for (fx.ran()) |cmd| try testing.expect(!std.mem.startsWith(u8, cmd, "sudo"));
    try testing.expectEqualStrings("choco uninstall -y 7zip", fx.ran()[fx.ran().len - 1]);
}

test "services on Windows, without sudo" {
    const checks_mod = @import("checks.zig");
    const windows: facts_mod.Facts = .{ .os = .windows, .arch = "x86_64", .service = "scm", .shell = "pwsh" };
    var fx = try Fixture.init(
        \\actions:
        \\  - service: sshd
        \\    enabled: true
        \\  - service: Spooler
        \\    state: stopped
        \\    enabled: false
    , windows, &.{}, &.{
        .{ .argv = "sc.exe query sshd", .stdout = checks_mod.sc_stopped },
        .{ .argv = "sc.exe qc sshd", .stdout = checks_mod.scConfig("3   DEMAND_START") },
        .{ .argv = "sc.exe config sshd start= auto" },
        .{ .argv = "sc.exe start sshd" },
        .{ .argv = "sc.exe query Spooler", .stdout = checks_mod.sc_running },
        .{ .argv = "sc.exe qc Spooler", .stdout = checks_mod.scConfig("2   AUTO_START") },
        .{ .argv = "sc.exe config Spooler start= demand", .code = 5, .stdout = "[SC] ChangeServiceConfig FAILED 5:\r\n\r\nAccess is denied.\r\n" },
    });
    defer fx.deinit();
    try fx.executor.apply(fx.steps[0].action.*);
    try testing.expectEqualStrings("sc.exe start sshd", fx.ran()[fx.ran().len - 1]);
    try testing.expectError(error.ApplyFailed, fx.executor.apply(fx.steps[1].action.*));
    try testing.expectEqualStrings("'sc.exe config Spooler start= demand' exited with 5: Access is denied. (it may need an elevated terminal)", fx.executor.failure.message);
    for (fx.ran()) |cmd| try testing.expect(!std.mem.startsWith(u8, cmd, "sudo"));
}

test "failed shell commands are named by their command" {
    const windows: facts_mod.Facts = .{ .os = .windows, .arch = "x86_64", .shell = "powershell" };
    var fx = try Fixture.init(
        \\actions:
        \\  - run: exit 3
        \\    shell: cmd
    , windows, &.{}, &.{
        .{ .argv = "/tmp/zprov-1.cmd", .code = 3 },
    });
    defer fx.deinit();
    try testing.expectError(error.ApplyFailed, fx.executor.apply(fx.steps[0].action.*));
    try testing.expectEqualStrings("'cmd: exit 3' exited with 3", fx.executor.failure.message);
    try testing.expect(fx.fake.find("/tmp/zprov-1.cmd") == null);
}

test "sudo can be disabled" {
    const debian: facts_mod.Facts = .{ .os = .linux, .arch = "x86_64", .pkg = "apt", .pkg_managers = &.{"apt"}, .service = "systemd" };
    var fx = try Fixture.init(
        \\actions:
        \\  - install: git
    , debian, &.{}, &.{.{ .argv = "dpkg-query -W -f=${Package} ${Architecture} ${Status}\n" }});
    defer fx.deinit();
    fx.executor.sudo_mode = .never;
    try testing.expectError(error.ApplyFailed, fx.executor.apply(fx.steps[0].action.*));
    try testing.expectEqualStrings("this action needs root, but sudo is disabled (--sudo never)", fx.executor.failure.message);
}

test "services" {
    const debian: facts_mod.Facts = .{ .os = .linux, .arch = "x86_64", .pkg = "apt", .pkg_managers = &.{"apt"}, .service = "systemd" };
    var fx = try Fixture.init(
        \\actions:
        \\  - service: docker
        \\    enabled: true
        \\  - service: syncthing
        \\    scope: user
        \\    state: stopped
    , debian, &.{}, &.{
        .{ .argv = "systemctl is-active docker", .code = 3, .stdout = "inactive" },
        .{ .argv = "systemctl is-enabled docker", .code = 1, .stdout = "disabled" },
        .{ .argv = "sudo -v" },
        .{ .argv = "sudo -n systemctl enable docker" },
        .{ .argv = "sudo -n systemctl start docker" },
        .{ .argv = "systemctl --user is-active syncthing", .stdout = "active" },
        .{ .argv = "systemctl --user is-enabled syncthing", .stdout = "enabled" },
        .{ .argv = "systemctl --user stop syncthing" },
    });
    defer fx.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try fx.applyAll());
    const want = [_][]const u8{ "sudo -n systemctl enable docker", "sudo -n systemctl start docker", "systemctl --user stop syncthing" };
    for (want) |w| {
        const found = for (fx.ran()) |cmd| {
            if (std.mem.eql(u8, cmd, w)) break true;
        } else false;
        try testing.expect(found);
    }
}

test "launchd and brew services" {
    var fx = try Fixture.init(
        \\actions:
        \\  - service: { macos.launchd: com.example.backup }
        \\    scope: user
        \\  - service: { macos.brew: colima }
        \\    enabled: false
    , mac, &.{}, &.{
        .{ .argv = "id -u", .stdout = "501\n" },
        .{ .argv = "launchctl print gui/501/com.example.backup", .code = 113 },
        .{ .argv = "launchctl print-disabled gui/501" },
        .{ .argv = "launchctl bootstrap gui/501 /home/me/Library/LaunchAgents/com.example.backup.plist" },
        .{ .argv = "launchctl kickstart gui/501/com.example.backup" },
        .{ .argv = "brew services info colima --json", .stdout = "[{\"running\":false,\"loaded\":false}]" },
        .{ .argv = "brew services run colima" },
    });
    defer fx.deinit();
    try testing.expectEqual(@as(?[]const u8, null), try fx.applyAll());
    const ran = fx.ran();
    try testing.expectEqualStrings("brew services run colima", ran[ran.len - 1]);
}
