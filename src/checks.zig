//! What each action would do on a machine: the read-only half of `apply`,
//! used by `plan` (docs/SPEC.md §1.3).
const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const facts_mod = @import("facts.zig");
const template = @import("template.zig");
const system = @import("system.zig");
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
    skipped: []const u8,
    failed: Failure,

    pub fn isChange(o: Outcome) bool {
        return switch (o) {
            .create, .change, .unknown => true,
            .in_sync, .skipped, .failed => false,
        };
    }
};

pub const Error = error{
    /// The check could not be done; `Checker.failure` says why.
    CheckFailed,
} || system.Error;

pub const Checker = struct {
    arena: Allocator,
    sys: System,
    machine: Machine,
    /// Expansion of `~` in paths.
    home: []const u8,
    /// Directory that `source:` paths are relative to.
    config_dir: []const u8,
    failure: Failure = .{ .message = "" },

    pub fn check(c: *Checker, a: config.Action) Allocator.Error!Outcome {
        switch (try stepStatus(c.machine, a)) {
            .applies => {},
            .skipped => |why| return .{ .skipped = why },
            .unknown => |why| return .{ .failed = .{ .pos = a.when.?.pos, .message = why } },
        }
        return c.checkKind(a) catch |err| switch (err) {
            error.CheckFailed => .{ .failed = c.failure },
            error.SystemError => .{ .failed = .{ .message = c.sys.lastError() } },
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    fn checkKind(c: *Checker, a: config.Action) Error!Outcome {
        return switch (a.kind) {
            .file => |f| c.file(f),
            .delete => |d| c.delete(d),
            .edit => |e| c.editFile(e),
            .install => |p| c.packages(p, .install),
            .uninstall => |p| c.packages(p, .uninstall),
            .run, .service => .{ .unknown = "not checked yet" },
        };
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
            else => c.fail(t.locate(tdiag.offset), "{s}", .{tdiag.message}),
        };
    }

    /// A rendered path with `~` expanded.
    fn path(c: *Checker, t: Text) Error![]const u8 {
        return system.expandHome(c.arena, try c.render(t), c.home);
    }

    /// The content a `file` action wants, or null when it manages none.
    fn wantedContent(c: *Checker, f: config.File) Error!?[]const u8 {
        if (f.content) |body| return if (f.template) try c.renderSource(body.value, body) else body.value;
        const src = f.source orelse return null;
        const src_path = try system.expandHome(c.arena, try c.render(src), c.home);
        const full = if (std.fs.path.isAbsolute(src_path)) src_path else try std.fs.path.join(c.arena, &.{ c.config_dir, src_path });
        const body = (try c.sys.readFile(c.arena, full)) orelse return c.fail(src.pos, "source '{s}' does not exist", .{full});
        if (!f.template) return body;
        // Errors inside a source file are reported relative to that file.
        var tdiag: template.Diagnostic = .{};
        const ev: template.Evaluator = .{ .arena = c.arena, .diag = &tdiag };
        const out = if (template.parse(c.arena, body, &tdiag)) |parsed| template.render(ev, parsed, c.machine.scope.?) else |err| err;
        return out catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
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
                try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "replace {t} with a directory", .{cur.kind}));
            },
            .link => {
                const target = try system.expandHome(c.arena, try c.render(f.target.?), c.home);
                if (current) |cur| {
                    if (cur.kind != .symlink) {
                        try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "replace {t} with a link to {s}", .{ cur.kind, target }));
                    } else {
                        const existing = (try c.sys.readLink(c.arena, target_path)) orelse "";
                        if (!std.mem.eql(u8, existing, target))
                            try parts.append(c.arena, try std.fmt.allocPrint(c.arena, "link target {s} → {s}", .{ existing, target }));
                    }
                } else {
                    return .{ .create = .{ .summary = try std.fmt.allocPrint(c.arena, "link to {s}", .{target}) } };
                }
            },
        }

        const cur = current orelse {
            const what = switch (f.type) {
                .file => "file",
                .directory => "directory",
                .link => unreachable,
            };
            var summary: std.ArrayList(u8) = .empty;
            try summary.print(c.arena, "create {s}", .{what});
            if (f.mode) |m| try summary.print(c.arena, ", mode {o:0>4}", .{m});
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
            if (f.mode) |m| if (cur.mode != m)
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

    pub fn isInstalled(c: *Checker, mgr: []const u8, name: []const u8, pos: config.Pos) Error!bool {
        const eql = std.mem.eql;
        const argv: []const []const u8 = if (eql(u8, mgr, "brew"))
            &.{ "brew", "list", "--formula", "--versions", name }
        else if (eql(u8, mgr, "cask"))
            &.{ "brew", "list", "--cask", "--versions", name }
        else if (eql(u8, mgr, "apt"))
            &.{ "dpkg-query", "-W", "-f=${Status}", name }
        else if (eql(u8, mgr, "dnf"))
            &.{ "rpm", "-q", "--quiet", name }
        else if (eql(u8, mgr, "pacman"))
            &.{ "pacman", "-Q", name }
        else
            return c.fail(pos, "checking packages with {s} is not supported yet", .{mgr});
        const res = try c.sys.run(c.arena, argv, .{});
        if (res.code == 127) return c.fail(pos, "'{s}' is not available on this machine", .{argv[0]});
        if (eql(u8, mgr, "apt")) return res.ok() and std.mem.find(u8, res.stdout, "install ok installed") != null;
        return res.ok();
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
        const existing = (try c.sys.readFile(c.arena, target_path)) orelse
            return c.fail(e.path.pos, "'{s}' does not exist", .{target_path});
        const spec = try c.editSpec(e);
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
    t.fake.* = .{ .arena = a, .files = files, .commands = commands };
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
        .failed => |f| f.message,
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
    try expectSummary(o[5], .change, "replace file with a directory");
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
    try expectSummary(o[2], .failed, "'/etc/missing' does not exist");
}

test "install and uninstall" {
    var t = try checkOnFake(
        \\actions:
        \\  - install: [git, jq]
        \\  - install: { macos.cask: firefox, linux.apt: firefox-esr }
        \\  - install: curl
        \\  - uninstall: [telnet, nano]
    , mac, &.{}, &.{
        .{ .argv = "brew list --formula --versions git", .stdout = "git 2.47.0\n" },
        .{ .argv = "brew list --formula --versions jq", .code = 1 },
        .{ .argv = "brew list --cask --versions firefox", .code = 1 },
        .{ .argv = "brew list --formula --versions curl", .stdout = "curl 8.0\n" },
        .{ .argv = "brew list --formula --versions telnet", .stdout = "telnet 1\n" },
        .{ .argv = "brew list --formula --versions nano", .code = 1 },
    });
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "install jq (brew)");
    try expectSummary(o[1], .change, "install firefox (cask)");
    try testing.expectEqual(Outcome.in_sync, o[2]);
    try expectSummary(o[3], .change, "uninstall telnet (brew)");
}

test "install on linux package managers" {
    const debian: facts_mod.Facts = .{ .os = .linux, .arch = "x86_64", .distro = "debian", .pkg = "apt", .pkg_managers = &.{ "apt", "dnf" }, .service = "systemd" };
    var t = try checkOnFake(
        \\actions:
        \\  - install: [git, vim]
        \\  - install: { linux.dnf: htop }
        \\  - install: { linux.pacman: fd }
    , debian, &.{}, &.{
        .{ .argv = "dpkg-query -W -f=${Status} git", .stdout = "install ok installed" },
        .{ .argv = "dpkg-query -W -f=${Status} vim", .stdout = "deinstall ok config-files" },
        .{ .argv = "rpm -q --quiet htop" },
    });
    defer t.deinit();
    const o = t.outcomes;
    try expectSummary(o[0], .change, "install vim (apt)");
    try testing.expectEqual(Outcome.in_sync, o[1]);
    try expectSummary(o[2], .skipped, "no override for this platform");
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
