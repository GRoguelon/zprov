//! Profile resolution (docs/SPEC.md §2.2): checks cross-document rules,
//! then flattens the selected profiles and their `extends` into one ordered
//! list of actions with merged vars and secrets.
const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const suggest = @import("suggest.zig");

pub const Pos = config.Pos;
pub const Diagnostic = config.Diagnostic;
pub const Error = config.Error;

/// Position used for problems that come from the command line rather than
/// from the file.
pub const no_pos: Pos = .{ .line = 0, .col = 0 };

pub const Step = struct {
    action: *const config.Action,
    profile: []const u8,
    /// Explicit `id`, or `<profile>#<n>` (1-based) when the action has none.
    id: []const u8,
};

pub const Resolved = struct {
    /// Profiles in application order: parents before children.
    profiles: []const *const config.Profile,
    /// Merged; a later profile overrides an earlier one with the same name.
    vars: []const config.Var,
    secrets: []const config.Secret,
    steps: []const Step,
};

/// Check rules spanning several documents: `extends` targets exist, no
/// cycles, action ids are unique.
pub fn check(arena: Allocator, cfg: config.Config, diag: *Diagnostic) Error!void {
    var r: Resolver = .{ .arena = arena, .cfg = cfg, .diag = diag };
    for (cfg.profiles) |*p| {
        for (p.extends, 0..) |ext, k| {
            if (r.find(ext.value) == null) {
                if (suggest.closest(ext.value, try r.profileNames())) |s|
                    return r.fail(ext.pos, "profile '{s}' extends unknown profile '{s}' (did you mean '{s}'?)", .{ p.name.value, ext.value, s });
                return r.fail(ext.pos, "profile '{s}' extends unknown profile '{s}'", .{ p.name.value, ext.value });
            }
            for (p.extends[0..k]) |prev| {
                if (std.mem.eql(u8, prev.value, ext.value))
                    return r.fail(ext.pos, "profile '{s}' is listed twice in 'extends'", .{ext.value});
            }
        }
    }
    try r.checkCycles();
    try r.checkIds();
}

/// Resolve the profiles named in `selected` (in order), or `default` when
/// none is given. Expects `check` to have succeeded.
pub fn resolve(arena: Allocator, cfg: config.Config, selected: []const []const u8, diag: *Diagnostic) Error!Resolved {
    var r: Resolver = .{ .arena = arena, .cfg = cfg, .diag = diag };
    var order: std.ArrayList(*const config.Profile) = .empty;
    if (selected.len == 0) {
        if (r.find("default")) |p| {
            try r.visit(p, &order);
        } else if (cfg.profiles.len > 0) {
            const list = try std.mem.join(arena, ", ", try r.profileNames());
            return r.fail(no_pos, "no profile selected and no 'default' profile (available: {s})", .{list});
        }
    }
    for (selected) |name| {
        const p = r.find(name) orelse {
            if (suggest.closest(name, try r.profileNames())) |s|
                return r.fail(no_pos, "unknown profile '{s}' (did you mean '{s}'?)", .{ name, s });
            return r.fail(no_pos, "unknown profile '{s}'", .{name});
        };
        try r.visit(p, &order);
    }

    var vars: std.ArrayList(config.Var) = .empty;
    var secrets: std.ArrayList(config.Secret) = .empty;
    var steps: std.ArrayList(Step) = .empty;
    for (order.items) |p| {
        for (p.vars) |v| try mergeByName(config.Var, arena, &vars, v);
        for (p.secrets) |s| try mergeByName(config.Secret, arena, &secrets, s);
        for (p.actions, 1..) |*a, n| try steps.append(arena, .{
            .action = a,
            .profile = p.name.value,
            .id = if (a.id) |id| id.value else try std.fmt.allocPrint(arena, "{s}#{d}", .{ p.name.value, n }),
        });
    }
    return .{ .profiles = order.items, .vars = vars.items, .secrets = secrets.items, .steps = steps.items };
}

/// A `--var name=value` from the command line.
pub const Override = struct {
    name: []const u8,
    value: []const u8,
};

/// Apply `--var` overrides to the merged variables. Only variables the
/// selected profiles define can be overridden, so a typo is reported rather
/// than ignored. The value is read like a plain YAML scalar: `true` becomes a
/// boolean and `8080` a number. It is not a template.
pub fn overrideVars(arena: Allocator, r: *Resolved, overrides: []const Override, diag: *Diagnostic) Error!void {
    if (overrides.len == 0) return;
    const vars = try arena.dupe(config.Var, r.vars);
    for (overrides) |o| {
        const v = for (vars) |*v| {
            if (std.mem.eql(u8, v.name, o.name)) break v;
        } else {
            const names = try arena.alloc([]const u8, vars.len);
            for (vars, names) |v, *n| n.* = v.name;
            const message = if (suggest.closest(o.name, names)) |s|
                try std.fmt.allocPrint(arena, "--var: unknown variable '{s}' (did you mean '{s}'?)", .{ o.name, s })
            else
                try std.fmt.allocPrint(arena, "--var: unknown variable '{s}' (define it under 'vars:' first)", .{o.name});
            diag.* = .{ .pos = no_pos, .message = message };
            return error.Invalid;
        };
        v.value = .{ .pos = no_pos, .value = .{ .scalar = .{ .text = o.value, .style = .plain } } };
        v.literal = true;
    }
    r.vars = vars;
}

/// Replace the item with the same name (keeping its place) or append.
fn mergeByName(comptime T: type, arena: Allocator, list: *std.ArrayList(T), item: T) Allocator.Error!void {
    for (list.items) |*existing| {
        if (std.mem.eql(u8, existing.name, item.name)) {
            existing.* = item;
            return;
        }
    }
    try list.append(arena, item);
}

const Resolver = struct {
    arena: Allocator,
    cfg: config.Config,
    diag: *Diagnostic,

    fn fail(r: *Resolver, pos: Pos, comptime fmt: []const u8, args: anytype) Error {
        const message = std.fmt.allocPrint(r.arena, fmt, args) catch |err| return err;
        r.diag.* = .{ .pos = pos, .message = message };
        return error.Invalid;
    }

    fn find(r: *const Resolver, name: []const u8) ?*const config.Profile {
        for (r.cfg.profiles) |*p| if (std.mem.eql(u8, p.name.value, name)) return p;
        return null;
    }

    fn profileNames(r: *Resolver) Allocator.Error![]const []const u8 {
        const out = try r.arena.alloc([]const u8, r.cfg.profiles.len);
        for (r.cfg.profiles, out) |p, *o| o.* = p.name.value;
        return out;
    }

    /// Append `p` after its parents, each profile at most once.
    fn visit(r: *Resolver, p: *const config.Profile, order: *std.ArrayList(*const config.Profile)) Error!void {
        for (order.items) |seen| if (seen == p) return;
        for (p.extends) |ext| try r.visit(r.find(ext.value).?, order);
        try order.append(r.arena, p);
    }

    fn checkCycles(r: *Resolver) Error!void {
        const State = enum { unvisited, in_progress, done };
        const states = try r.arena.alloc(State, r.cfg.profiles.len);
        @memset(states, .unvisited);
        var path: std.ArrayList(usize) = .empty;
        for (0..r.cfg.profiles.len) |i| try r.dfs(i, states, &path);
    }

    fn index(r: *const Resolver, name: []const u8) usize {
        for (r.cfg.profiles, 0..) |p, i| if (std.mem.eql(u8, p.name.value, name)) return i;
        unreachable;
    }

    fn dfs(r: *Resolver, i: usize, states: anytype, path: *std.ArrayList(usize)) Error!void {
        if (states[i] == .done) return;
        try path.append(r.arena, i);
        states[i] = .in_progress;
        for (r.cfg.profiles[i].extends) |ext| {
            const j = r.index(ext.value);
            if (states[j] == .in_progress) {
                // Render the cycle from the first occurrence of `j`.
                const start = std.mem.findScalar(usize, path.items, j).?;
                var text: std.ArrayList(u8) = .empty;
                for (path.items[start..]) |k| {
                    try text.appendSlice(r.arena, r.cfg.profiles[k].name.value);
                    try text.appendSlice(r.arena, " → ");
                }
                try text.appendSlice(r.arena, r.cfg.profiles[j].name.value);
                return r.fail(ext.pos, "profiles extend each other in a cycle: {s}", .{text.items});
            }
            try r.dfs(j, states, path);
        }
        states[i] = .done;
        _ = path.pop();
    }

    fn checkIds(r: *Resolver) Error!void {
        var seen: std.StringHashMapUnmanaged(Pos) = .empty;
        for (r.cfg.profiles) |p| {
            for (p.actions) |a| {
                const id = a.id orelse continue;
                const entry = try seen.getOrPut(r.arena, id.value);
                if (entry.found_existing)
                    return r.fail(id.pos, "duplicate action id '{s}' (first used on line {d})", .{ id.value, entry.value_ptr.line });
                entry.value_ptr.* = id.pos;
            }
        }
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    cfg: config.Config,
    diag: Diagnostic = .{},

    fn init(src: []const u8) !Fixture {
        var f: Fixture = .{ .arena = .init(testing.allocator), .cfg = undefined };
        errdefer f.arena.deinit();
        f.cfg = try config.parse(f.arena.allocator(), src, &f.diag);
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
    }

    fn resolved(f: *Fixture, selected: []const []const u8) !Resolved {
        try check(f.arena.allocator(), f.cfg, &f.diag);
        return resolve(f.arena.allocator(), f.cfg, selected, &f.diag);
    }

    fn expectError(f: *Fixture, selected: []const []const u8, line: usize, col: usize, message: []const u8) !void {
        if (f.resolved(selected)) |_| return error.TestExpectedError else |err| try testing.expectEqual(error.Invalid, err);
        try testing.expectEqualStrings(message, f.diag.message);
        try testing.expectEqual(Pos{ .line = line, .col = col }, f.diag.pos);
    }
};

fn expectSteps(r: Resolved, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, r.steps.len);
    for (expected, r.steps) |e, s| try testing.expectEqualStrings(e, s.id);
}

const sample =
    \\vars:
    \\  email: me@example.com
    \\  editor: nvim
    \\actions:
    \\  - install: git
    \\  - install: curl
    \\    id: curl
    \\---
    \\profile: pro
    \\extends: [default]
    \\vars:
    \\  email: me@work.com
    \\actions:
    \\  - install: slack
    \\---
    \\profile: game
    \\extends: [default]
    \\actions:
    \\  - install: steam
    \\---
    \\profile: all
    \\extends: [pro, game]
;

test "default profile when none selected" {
    var f = try Fixture.init(sample);
    defer f.deinit();
    const r = try f.resolved(&.{});
    try testing.expectEqual(@as(usize, 1), r.profiles.len);
    try expectSteps(r, &.{ "default#1", "curl" });
}

test "parents first, vars overridden by later profiles" {
    var f = try Fixture.init(sample);
    defer f.deinit();
    const r = try f.resolved(&.{"pro"});
    try expectSteps(r, &.{ "default#1", "curl", "pro#1" });
    try testing.expectEqual(@as(usize, 2), r.vars.len);
    try testing.expectEqualStrings("email", r.vars[0].name);
    try testing.expectEqualStrings("me@work.com", r.vars[0].value.value.scalar.text);
    try testing.expectEqualStrings("nvim", r.vars[1].value.value.scalar.text);
}

test "--var overrides a merged variable" {
    var f = try Fixture.init(sample);
    defer f.deinit();
    var r = try f.resolved(&.{"pro"});
    try overrideVars(f.arena.allocator(), &r, &.{ .{ .name = "editor", .value = "hx" }, .{ .name = "editor", .value = "vim" } }, &f.diag);
    try testing.expectEqualStrings("me@work.com", r.vars[0].value.value.scalar.text);
    try testing.expectEqualStrings("vim", r.vars[1].value.value.scalar.text);
    try testing.expectEqual(@as(usize, 2), r.vars.len);
}

test "--var rejects unknown variables" {
    var f = try Fixture.init(sample);
    defer f.deinit();
    var r = try f.resolved(&.{});
    try testing.expectError(error.Invalid, overrideVars(f.arena.allocator(), &r, &.{.{ .name = "emial", .value = "x" }}, &f.diag));
    try testing.expectEqualStrings("--var: unknown variable 'emial' (did you mean 'email'?)", f.diag.message);
    try testing.expectError(error.Invalid, overrideVars(f.arena.allocator(), &r, &.{.{ .name = "zzzzzz", .value = "x" }}, &f.diag));
    try testing.expectEqualStrings("--var: unknown variable 'zzzzzz' (define it under 'vars:' first)", f.diag.message);
}

test "shared parents appear once" {
    var f = try Fixture.init(sample);
    defer f.deinit();
    const r = try f.resolved(&.{"all"});
    try testing.expectEqual(@as(usize, 4), r.profiles.len);
    try expectSteps(r, &.{ "default#1", "curl", "pro#1", "game#1" });
    const twice = try f.resolved(&.{ "game", "pro", "default" });
    try expectSteps(twice, &.{ "default#1", "curl", "game#1", "pro#1" });
}

test "selection errors" {
    var f = try Fixture.init(sample);
    defer f.deinit();
    try f.expectError(&.{"porn"}, 0, 0, "unknown profile 'porn' (did you mean 'pro'?)");
    try f.expectError(&.{"work"}, 0, 0, "unknown profile 'work'");

    var g = try Fixture.init("profile: pro\n---\nprofile: game\n");
    defer g.deinit();
    try g.expectError(&.{}, 0, 0, "no profile selected and no 'default' profile (available: pro, game)");

    var empty = try Fixture.init("");
    defer empty.deinit();
    const r = try empty.resolved(&.{});
    try testing.expectEqual(@as(usize, 0), r.steps.len);
}

test "extends errors" {
    var f = try Fixture.init("profile: pro\nextends: [defualt]\n---\nprofile: default\n");
    defer f.deinit();
    try f.expectError(&.{}, 2, 11, "profile 'pro' extends unknown profile 'defualt' (did you mean 'default'?)");

    var twice = try Fixture.init("profile: a\nextends: [b, b]\n---\nprofile: b\n");
    defer twice.deinit();
    try twice.expectError(&.{"a"}, 2, 14, "profile 'b' is listed twice in 'extends'");
}

test "cycles" {
    var self = try Fixture.init("profile: a\nextends: [a]\n");
    defer self.deinit();
    try self.expectError(&.{"a"}, 2, 11, "profiles extend each other in a cycle: a → a");

    var three = try Fixture.init(
        \\profile: a
        \\extends: [b]
        \\---
        \\profile: b
        \\extends: [c]
        \\---
        \\profile: c
        \\extends: [a]
    );
    defer three.deinit();
    try three.expectError(&.{"a"}, 8, 11, "profiles extend each other in a cycle: a → b → c → a");
}

test "duplicate action ids across profiles" {
    var f = try Fixture.init(
        \\actions:
        \\  - install: git
        \\    id: git
        \\---
        \\profile: pro
        \\actions:
        \\  - install: git
        \\    id: git
    );
    defer f.deinit();
    try f.expectError(&.{}, 8, 9, "duplicate action id 'git' (first used on line 3)");
}

test "secrets are merged like vars" {
    var f = try Fixture.init(
        \\secrets:
        \\  token: { command: a }
        \\---
        \\profile: pro
        \\extends: [default]
        \\secrets:
        \\  token: { command: b }
        \\  other: { command: c }
    );
    defer f.deinit();
    const r = try f.resolved(&.{"pro"});
    try testing.expectEqual(@as(usize, 2), r.secrets.len);
    try testing.expectEqualStrings("b", r.secrets[0].source.choices[0].value.?.command.shell.value);
}

test "fuzz: resolution invariants on generated profile graphs" {
    try testing.fuzz({}, fuzzResolve, .{});
}

/// Builds up to 5 profiles with random `extends` edges and actions, then
/// checks that resolution either fails cleanly or orders parents first.
fn fuzzResolve(_: void, smith: *testing.Smith) anyerror!void {
    const profile_names = [_][]const u8{ "default", "a", "b", "c", "d" };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src: std.Io.Writer.Allocating = .init(arena);
    const count = smith.valueRangeAtMost(u8, 1, profile_names.len);
    for (profile_names[0..count], 0..) |name, i| {
        if (i > 0) try src.writer.writeAll("---\n");
        try src.writer.print("profile: {s}\nextends: [", .{name});
        for (profile_names[0..count]) |other| {
            if (smith.boolWeighted(3, 1)) continue;
            try src.writer.print("{s}, ", .{other});
        }
        try src.writer.writeAll("]\nactions:\n");
        for (0..smith.valueRangeAtMost(u8, 0, 3)) |_| {
            try src.writer.writeAll("  - install: x\n");
            if (smith.boolWeighted(3, 1)) try src.writer.print("    id: id{d}\n", .{smith.valueRangeAtMost(u8, 0, 4)});
        }
    }

    var diag: Diagnostic = .{};
    // The generated YAML is always well-formed, so decoding must succeed.
    const cfg = try config.parse(arena, src.written(), &diag);
    check(arena, cfg, &diag) catch |err| {
        try testing.expectEqual(error.Invalid, err);
        try testing.expect(diag.message.len > 0);
        return;
    };
    var selected: [3][]const u8 = undefined;
    const n = smith.valueRangeAtMost(u8, 0, selected.len);
    for (selected[0..n]) |*s| s.* = profile_names[smith.index(count)];
    const r = resolve(arena, cfg, selected[0..n], &diag) catch |err| {
        try testing.expectEqual(error.Invalid, err);
        return;
    };
    // Each profile once, and after all of its parents.
    for (r.profiles, 0..) |p, i| {
        for (r.profiles[0..i]) |q| try testing.expect(p != q);
        for (p.extends) |ext| {
            const parent_index = for (r.profiles, 0..) |q, k| {
                if (std.mem.eql(u8, q.name.value, ext.value)) break k;
            } else return error.TestUnexpectedResult;
            try testing.expect(parent_index < i);
        }
    }
    // Step ids are unique.
    for (r.steps, 0..) |s, i| for (r.steps[0..i]) |t| try testing.expect(!std.mem.eql(u8, s.id, t.id));
}
