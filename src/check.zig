//! Static checks of templates and `when:` expressions (used by
//! `zprov validate`): syntax, and references to `vars`, `secrets` and
//! `facts` that do not exist in the profile using them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const yaml = @import("yaml.zig");
const resolve = @import("resolve.zig");
const facts_mod = @import("facts.zig");
const suggest = @import("suggest.zig");
const template = @import("template.zig");
const Text = config.Text;

pub const Diagnostic = config.Diagnostic;
pub const Error = config.Error;

const roots = [_][]const u8{ "vars", "facts", "env", "secrets" };

/// Check every action of every profile. Expects `resolve.check` to have
/// passed. Each profile is checked against the vars and secrets visible
/// when it is applied (its own and those of the profiles it extends).
pub fn templates(arena: Allocator, cfg: config.Config, diag: *Diagnostic) Error!void {
    for (cfg.profiles) |p| {
        const r = try resolve.resolve(arena, cfg, &.{p.name.value}, diag);
        var c: Checker = .{ .arena = arena, .diag = diag, .vars = try names(arena, r.vars), .secrets = try names(arena, r.secrets) };
        for (p.vars) |v| try c.yamlValue(v.value);
        for (p.actions) |a| try c.action(a);
        try varCycles(arena, r.vars, diag);
    }
}

/// Report a var whose template uses itself, directly or through other
/// vars. Expects the var templates to have been checked.
fn varCycles(arena: Allocator, vars: []const config.Var, diag: *Diagnostic) Error!void {
    // The vars each var's templates read.
    const uses = try arena.alloc([]const []const u8, vars.len);
    for (vars, uses) |v, *u| {
        var refs: std.ArrayList([]const u8) = .empty;
        var c: Checker = .{ .arena = arena, .diag = diag, .vars = &.{}, .secrets = &.{}, .refs = &refs };
        try c.yamlValue(v.value);
        u.* = refs.items;
    }
    const State = enum { todo, busy, done };
    const state = try arena.alloc(State, vars.len);
    @memset(state, .todo);
    var path: std.ArrayList(usize) = .empty;
    for (vars, 0..) |_, start| {
        if (try visit(arena, vars, uses, state, &path, start)) |cycle| {
            var chain: std.ArrayList(u8) = .empty;
            for (cycle) |k| try chain.print(arena, "vars.{s} → ", .{vars[k].name});
            try chain.print(arena, "vars.{s}", .{vars[cycle[0]].name});
            const first = vars[cycle[0]];
            diag.* = .{ .pos = first.pos, .message = try std.fmt.allocPrint(arena, "variable '{s}' uses itself ({s})", .{ first.name, chain.items }) };
            return error.Invalid;
        }
    }
}

/// Depth-first search from `k`; returns the vars of a cycle, if any.
fn visit(
    arena: Allocator,
    vars: []const config.Var,
    uses: []const []const []const u8,
    state: anytype,
    path: *std.ArrayList(usize),
    k: usize,
) Allocator.Error!?[]const usize {
    switch (state[k]) {
        .done => return null,
        .busy => {
            const from = std.mem.findScalar(usize, path.items, k).?;
            return path.items[from..];
        },
        .todo => {},
    }
    state[k] = .busy;
    try path.append(arena, k);
    for (uses[k]) |name| {
        const next = for (vars, 0..) |v, j| {
            if (std.mem.eql(u8, v.name, name)) break j;
        } else continue;
        if (try visit(arena, vars, uses, state, path, next)) |cycle| return cycle;
    }
    _ = path.pop();
    state[k] = .done;
    return null;
}

/// Check a template read from a `source:` file, used by `profile`.
/// Positions in `diag` are relative to that file.
pub fn sourceTemplate(arena: Allocator, cfg: config.Config, profile: []const u8, body: []const u8, diag: *Diagnostic) Error!void {
    const r = try resolve.resolve(arena, cfg, &.{profile}, diag);
    var c: Checker = .{ .arena = arena, .diag = diag, .vars = try names(arena, r.vars), .secrets = try names(arena, r.secrets) };
    // A literal block whose first line is line 1, column 1 of the file.
    try c.text(.{ .value = body, .pos = .{ .line = 0, .col = 1 }, .style = .literal, .indent = 0 });
}

fn names(arena: Allocator, items: anytype) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |item, *o| o.* = item.name;
    return out;
}

const fact_names = blk: {
    const fields = @typeInfo(facts_mod.Facts).@"struct".field_names;
    var out: [fields.len][]const u8 = undefined;
    for (fields, &out) |f, *o| o.* = f;
    break :blk out;
};

const Checker = struct {
    arena: Allocator,
    diag: *Diagnostic,
    vars: []const []const u8,
    secrets: []const []const u8,
    /// When set, collects the vars templates read instead of checking
    /// names.
    refs: ?*std.ArrayList([]const u8) = null,

    fn failAt(c: *Checker, t: Text, offset: usize, comptime fmt: []const u8, args: anytype) Error {
        const message = std.fmt.allocPrint(c.arena, fmt, args) catch |err| return err;
        c.diag.* = .{ .pos = t.locate(offset), .message = message };
        return error.Invalid;
    }

    fn action(c: *Checker, a: config.Action) Error!void {
        if (a.when) |w| try c.expression(w);
        if (a.name) |n| try c.text(n);
        switch (a.kind) {
            .install, .uninstall => |pkgs| for (pkgs.choices) |choice| {
                if (choice.value) |list| for (list) |t| try c.text(t);
            },
            .file => |f| {
                for ([_]?Text{ f.path, f.source, f.target, f.owner, f.group }) |t| if (t) |v| try c.text(v);
                if (f.content) |body| if (f.template) try c.text(body);
            },
            .edit => |e| {
                try c.text(e.path);
                for (e.lines) |t| try c.text(t);
                for (e.absent) |t| try c.text(t);
                for (e.replace) |r| {
                    try c.text(r.match);
                    try c.text(r.with);
                }
                if (e.block) |b| {
                    try c.text(b.marker);
                    if (b.template) try c.text(b.content);
                }
            },
            .delete => |d| try c.text(d.path),
            .run => |r| {
                try c.command(r.command);
                if (r.skip_if) |cmd| try c.command(cmd);
                if (r.run_if) |cmd| try c.command(cmd);
                for ([_]?Text{ r.cwd, r.creates, r.stdin }) |t| if (t) |v| try c.text(v);
                for (r.env) |v| try c.text(v.value);
            },
            .service => |s| for (s.name.choices) |choice| {
                if (choice.value) |t| try c.text(t);
            },
        }
    }

    /// Every string in a var's value (a scalar, list or mapping).
    fn yamlValue(c: *Checker, node: yaml.Node) Error!void {
        switch (node.value) {
            .null => {},
            .scalar => |s| try c.text(.{ .value = s.text, .pos = node.pos, .style = s.style, .indent = s.indent }),
            .seq => |items| for (items) |item| try c.yamlValue(item),
            .map => |entries| for (entries) |e| try c.yamlValue(e.value),
        }
    }

    fn command(c: *Checker, cmd: config.Command) Error!void {
        switch (cmd) {
            .shell => |t| try c.text(t),
            .argv => |argv| for (argv) |t| try c.text(t),
        }
    }

    fn expression(c: *Checker, t: Text) Error!void {
        var tdiag: template.Diagnostic = .{};
        const e = template.parseExpression(c.arena, t.value, &tdiag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.failAt(t, tdiag.offset, "in 'when': {s}", .{tdiag.message}),
        };
        try c.expr(t, e, &.{});
    }

    fn text(c: *Checker, t: Text) Error!void {
        if (!template.hasSyntax(t.value)) return;
        var tdiag: template.Diagnostic = .{};
        const parsed = template.parse(c.arena, t.value, &tdiag) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return c.failAt(t, tdiag.offset, "{s}", .{tdiag.message}),
        };
        try c.nodes(t, parsed.nodes, &.{});
    }

    fn nodes(c: *Checker, t: Text, list: []const template.Node, locals: []const []const u8) Error!void {
        for (list) |node| switch (node) {
            .text => {},
            .output => |e| try c.expr(t, e, locals),
            .@"if" => |b| {
                for (b.branches) |branch| {
                    try c.expr(t, branch.cond, locals);
                    try c.nodes(t, branch.body, locals);
                }
                try c.nodes(t, b.else_body, locals);
            },
            .@"for" => |f| {
                try c.expr(t, f.iter, locals);
                const inner = try std.mem.concat(c.arena, []const u8, &.{ locals, &.{ f.name, "loop" } });
                try c.nodes(t, f.body, inner);
            },
        };
    }

    fn expr(c: *Checker, t: Text, e: *const template.Expr, locals: []const []const u8) Error!void {
        switch (e.kind) {
            .literal => {},
            .list => |items| for (items) |item| try c.expr(t, item, locals),
            .name => |n| try c.rootName(t, e.offset, n, locals),
            .attr => |a| switch (a.base.kind) {
                .name => |root| {
                    try c.rootName(t, a.base.offset, root, locals);
                    if (isLocal(root, locals)) return;
                    if (c.refs) |refs| {
                        if (std.mem.eql(u8, root, "vars")) try refs.append(c.arena, a.name);
                        return;
                    }
                    const known: ?[]const []const u8 = if (std.mem.eql(u8, root, "vars"))
                        c.vars
                    else if (std.mem.eql(u8, root, "secrets"))
                        c.secrets
                    else if (std.mem.eql(u8, root, "facts"))
                        &fact_names
                    else
                        null; // env: machine-specific
                    const list = known orelse return;
                    for (list) |k| if (std.mem.eql(u8, k, a.name)) return;
                    if (suggest.closest(a.name, list)) |s|
                        return c.failAt(t, e.offset, "'{s}.{s}' is not defined (did you mean '{s}.{s}'?)", .{ root, a.name, root, s });
                    return c.failAt(t, e.offset, "'{s}.{s}' is not defined", .{ root, a.name });
                },
                else => try c.expr(t, a.base, locals),
            },
            .not => |inner| try c.expr(t, inner, locals),
            .binary => |b| {
                try c.expr(t, b.lhs, locals);
                try c.expr(t, b.rhs, locals);
            },
            .filter => |f| {
                // `x | default(...)` tolerates a missing `x`.
                if (f.filter != .default) try c.expr(t, f.base, locals);
                for (f.args) |arg| try c.expr(t, arg, locals);
            },
        }
    }

    fn rootName(c: *Checker, t: Text, offset: usize, n: []const u8, locals: []const []const u8) Error!void {
        if (isLocal(n, locals) or c.refs != null) return;
        for (roots) |r| if (std.mem.eql(u8, r, n)) return;
        if (suggest.closest(n, &roots)) |s|
            return c.failAt(t, offset, "'{s}' is not defined (did you mean '{s}'?)", .{ n, s });
        return c.failAt(t, offset, "'{s}' is not defined (use vars, facts, env or secrets)", .{n});
    }
};

fn isLocal(n: []const u8, locals: []const []const u8) bool {
    for (locals) |l| if (std.mem.eql(u8, l, n)) return true;
    return false;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn run(src: []const u8, diag: *Diagnostic, arena: Allocator) Error!void {
    const cfg = try config.parse(arena, src, diag);
    try resolve.check(arena, cfg, diag);
    try templates(arena, cfg, diag);
}

fn expectValid(src: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    run(src, &diag, arena.allocator()) catch |err| {
        std.debug.print("unexpected {t} at {d}:{d}: {s}\n", .{ err, diag.pos.line, diag.pos.col, diag.message });
        return err;
    };
}

fn expectInvalid(src: []const u8, line: usize, col: usize, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.Invalid, run(src, &diag, arena.allocator()));
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(config.Pos{ .line = line, .col = col }, diag.pos);
}

test "valid templates" {
    try expectValid(
        \\vars:
        \\  email: me@example.com
        \\  plugins: [git, fzf]
        \\secrets:
        \\  gh: { command: x }
        \\actions:
        \\  - file: "{{ env.HOME }}/.gitconfig"
        \\    template: true
        \\    content: |
        \\      email = {{ vars.email }}
        \\      {% for p in vars.plugins %}
        \\      plugin {{ loop.index }} = {{ p | upper }}
        \\      {% endfor %}
        \\      {{ vars.missing | default("x") }}
        \\    owner: "{{ facts.user }}"
        \\  - run: gh auth status
        \\    env: { GH_TOKEN: "{{ secrets.gh }}" }
        \\    when: facts.os == "macos" and vars.email
        \\  - file: ~/.not-a-template
        \\    content: "{{ literally anything }}"
    );
}

test "vars from extended profiles are visible" {
    try expectValid(
        \\vars: { email: a }
        \\---
        \\profile: pro
        \\extends: [default]
        \\actions:
        \\  - run: "echo {{ vars.email }}"
    );
}

test "template errors are located in the file" {
    try expectInvalid(
        \\vars: { email: a }
        \\actions:
        \\  - run: "echo {{ vars.emial }}"
    , 3, 24, "'vars.emial' is not defined (did you mean 'vars.email'?)");
    try expectInvalid(
        \\actions:
        \\  - file: x
        \\    template: true
        \\    content: |
        \\      ok
        \\        {% if facts.oss == "linux" %}x{% endif %}
    , 6, 21, "'facts.oss' is not defined (did you mean 'facts.os'?)");
    try expectInvalid(
        \\actions:
        \\  - run: x
        \\    when: facts.os = "macos"
    , 3, 20, "in 'when': unexpected character '='");
    try expectInvalid(
        \\actions:
        \\  - run: x
        \\    when: var.work
    , 3, 11, "'var' is not defined (did you mean 'vars'?)");
    try expectInvalid(
        \\actions:
        \\  - delete: "{{ secrets.token }}"
    , 2, 25, "'secrets.token' is not defined");
    try expectInvalid(
        \\actions:
        \\  - run: "{% if x %}"
    , 2, 11, "'if' is missing its 'endif'");
}

test "each profile is checked with its own vars" {
    try expectInvalid(
        \\actions:
        \\  - run: "{{ vars.work_email }}"
        \\---
        \\profile: pro
        \\vars: { work_email: x }
    , 2, 19, "'vars.work_email' is not defined");
}

test "var templates are checked" {
    try expectValid(
        \\vars:
        \\  user: "{{ facts.user }}"
        \\  email: "{{ vars.user }}@example.com"
        \\  dirs: ["{{ env.HOME }}/a", b]
        \\  nested: { k: "{{ vars.email | upper }}" }
        \\  work: "{{ facts.hostname == 'mbp-work' }}"
    );
    try expectInvalid(
        \\vars:
        \\  user: me
        \\  email: "{{ vars.usr }}@example.com"
    , 3, 19, "'vars.usr' is not defined (did you mean 'vars.user'?)");
    try expectInvalid(
        \\vars:
        \\  dirs:
        \\    - "{{ fact.home }}"
    , 3, 11, "'fact' is not defined (did you mean 'facts'?)");
}

test "a var using itself is reported" {
    try expectInvalid(
        \\vars:
        \\  a: "{{ vars.b }}"
        \\  b: "x {% if vars.c %}{{ vars.a }}{% endif %}"
        \\  c: true
    , 2, 3, "variable 'a' uses itself (vars.a → vars.b → vars.a)");
    try expectInvalid(
        \\vars:
        \\  ok: "{{ vars.self | default('') }}"
        \\  self: "{{ vars.self }}!"
    , 3, 3, "variable 'self' uses itself (vars.self → vars.self)");
}

test "source templates are checked with file positions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    const cfg = try config.parse(a, "vars: { email: e }\n", &diag);
    try sourceTemplate(a, cfg, "default", "ok {{ vars.email }}\n", &diag);
    try testing.expectError(error.Invalid, sourceTemplate(a, cfg, "default", "line\n  {{ vars.emial }}\n", &diag));
    try testing.expectEqual(config.Pos{ .line = 2, .col = 11 }, diag.pos);
    try testing.expectEqualStrings("'vars.emial' is not defined (did you mean 'vars.email'?)", diag.message);
}

test "fuzz: checking generated configs never crashes" {
    try testing.fuzz({}, fuzzCheck, .{});
}

fn fuzzCheck(_: void, smith: *testing.Smith) anyerror!void {
    const vocab = [_][]const u8{
        "vars:\n  email: e\n", "actions:\n", "  - run: \"", "  - file: x\n    template: true\n    content: |\n      ",
        "\"\n",                "\n",         "{{ ",         " }}",
        "{% if ",              " %}",        "{% endif %}", "{% for p in vars.plugins %}",
        "{% endfor %}",        "vars.email", "vars.x",      "facts.os",
        "p",                   "loop.index", "secrets.s",   " | default('d')",
        "    when: ",          "env.HOME",   " == ",        "'",
    };
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    while (!smith.eos()) {
        const tok = vocab[smith.index(vocab.len)];
        if (len + tok.len > buf.len) break;
        @memcpy(buf[len..][0..tok.len], tok);
        len += tok.len;
    }
    const src = buf[0..len];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const lines = std.mem.countScalar(u8, src, '\n') + 1;
    run(src, &diag, arena.allocator()) catch |err| {
        try testing.expect(err != error.OutOfMemory);
        try testing.expect(diag.message.len > 0);
        try testing.expect(diag.pos.line <= lines + 1);
    };
}
