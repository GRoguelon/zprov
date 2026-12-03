//! The names templates and `when:` can use: `vars`, `facts`, `env` and
//! `secrets` (docs/SPEC.md §6–7).
const std = @import("std");
const Allocator = std.mem.Allocator;
const yaml = @import("yaml.zig");
const config = @import("config.zig");
const facts_mod = @import("facts.zig");
const resolve = @import("resolve.zig");
const template = @import("template.zig");
const secrets_mod = @import("secrets.zig");
const system = @import("system.zig");
const Value = template.Value;

/// Convert a YAML value. Plain `true`/`false` become booleans and plain
/// decimal integers (no leading zero) become numbers, so `when: vars.work`
/// and comparisons behave as expected; everything else, including `0644`
/// and quoted values, stays a string.
pub fn fromYaml(arena: Allocator, node: yaml.Node) Allocator.Error!Value {
    return switch (node.value) {
        .null => .null,
        .scalar => |s| if (s.style == .plain) plainScalar(s.text) else .{ .string = s.text },
        .seq => |items| blk: {
            const out = try arena.alloc(Value, items.len);
            for (items, out) |item, *o| o.* = try fromYaml(arena, item);
            break :blk .{ .list = out };
        },
        .map => |entries| blk: {
            const out = try arena.alloc(Value.Field, entries.len);
            for (entries, out) |e, *o| o.* = .{ .name = e.key, .value = try fromYaml(arena, e.value) };
            break :blk .{ .map = out };
        },
    };
}

fn plainScalar(text: []const u8) Value {
    if (std.mem.eql(u8, text, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, text, "false")) return .{ .bool = false };
    const digits = if (std.mem.startsWith(u8, text, "-")) text[1..] else text;
    const is_int = digits.len > 0 and (digits.len == 1 or digits[0] != '0') and
        for (digits) |c| {
            if (!std.ascii.isDigit(c)) break false;
        } else true;
    if (is_int) {
        if (std.fmt.parseInt(i64, text, 10)) |i| return .{ .int = i } else |_| {}
    }
    return .{ .string = text };
}

/// `facts.*`, field by field.
pub fn fromFacts(arena: Allocator, f: facts_mod.Facts) Allocator.Error!Value {
    const names = @typeInfo(facts_mod.Facts).@"struct".field_names;
    const out = try arena.alloc(Value.Field, names.len);
    inline for (names, 0..) |name, k| {
        const v = @field(f, name);
        out[k] = .{ .name = name, .value = switch (@TypeOf(v)) {
            []const u8 => .{ .string = v },
            ?[]const u8 => if (v) |s| .{ .string = s } else .null,
            bool => .{ .bool = v },
            @import("platform.zig").Os => .{ .string = @tagName(v) },
            []const []const u8 => blk: {
                const items = try arena.alloc(Value, v.len);
                for (v, items) |s, *o| o.* = .{ .string = s };
                break :blk .{ .list = items };
            },
            else => @compileError("no template value for fact '" ++ name ++ "'"),
        } };
    }
    return .{ .map = out };
}

/// `env.*` from the process environment.
pub fn fromEnviron(arena: Allocator, environ: *const std.process.Environ.Map) Allocator.Error!Value {
    const keys = environ.keys();
    const out = try arena.alloc(Value.Field, keys.len);
    for (keys, out) |k, *o| o.* = .{ .name = k, .value = .{ .string = environ.get(k).? } };
    return .{ .map = out };
}

/// Stand-in text for a secret that has not been resolved.
pub fn secretPlaceholder(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "<secret:{s}>", .{name});
}

/// `secrets.*` as placeholders (resolution through password managers comes
/// later).
pub fn placeholderSecrets(arena: Allocator, secrets: []const config.Secret) Allocator.Error!Value {
    const out = try arena.alloc(Value.Field, secrets.len);
    for (secrets, out) |s, *o| o.* = .{ .name = s.name, .value = .{ .string = try secretPlaceholder(arena, s.name) } };
    return .{ .map = out };
}

/// `secrets.*` fetched through `resolver` when a template reads them.
pub fn lazySecrets(arena: Allocator, resolver: *secrets_mod.Resolver) Allocator.Error!Value {
    const Hooks = struct {
        fn get(ctx: *anyopaque, name: []const u8) Value.Lazy.LazyError!?Value {
            const r: *secrets_mod.Resolver = @ptrCast(@alignCast(ctx));
            if (!r.exists(name)) return null;
            return .{ .string = r.get(name) catch |err| switch (err) {
                error.Unavailable => return error.Unavailable,
                error.OutOfMemory => return error.OutOfMemory,
            } };
        }
        fn has(ctx: *anyopaque, name: []const u8) bool {
            const r: *secrets_mod.Resolver = @ptrCast(@alignCast(ctx));
            return r.exists(name);
        }
        fn reason(ctx: *anyopaque) []const u8 {
            const r: *secrets_mod.Resolver = @ptrCast(@alignCast(ctx));
            return r.reason;
        }
    };
    const lazy = try arena.create(Value.Lazy);
    lazy.* = .{ .ctx = resolver, .getFn = Hooks.get, .hasFn = Hooks.has, .reasonFn = Hooks.reason };
    return .{ .lazy = lazy };
}

/// The root scope for a resolved plan on a machine.
pub fn rootScope(
    arena: Allocator,
    r: resolve.Resolved,
    f: facts_mod.Facts,
    env: Value,
    secrets: Value,
) Allocator.Error!template.Scope {
    const vars = try arena.alloc(Value.Field, r.vars.len);
    for (r.vars, vars) |v, *o| o.* = .{ .name = v.name, .value = try fromYaml(arena, v.value) };
    const names = try arena.dupe(Value.Field, &.{
        .{ .name = "vars", .value = .{ .map = vars } },
        .{ .name = "facts", .value = try fromFacts(arena, f) },
        .{ .name = "env", .value = env },
        .{ .name = "secrets", .value = secrets },
    });
    return .{ .names = names };
}

const testing = std.testing;

test "YAML values get template types" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: yaml.Diagnostic = .{};
    const docs = try yaml.parse(arena.allocator(),
        \\work: true
        \\quoted: "true"
        \\port: 8080
        \\negative: -3
        \\mode: 0644
        \\zero: 0
        \\big: 99999999999999999999
        \\name: me
        \\list: [a, 1, false]
        \\nested: {k: v}
        \\empty:
    , &diag);
    const v = try fromYaml(arena.allocator(), docs[0]);
    try testing.expectEqual(Value{ .bool = true }, v.get("work").?);
    try testing.expectEqualStrings("true", v.get("quoted").?.string);
    try testing.expectEqual(Value{ .int = 8080 }, v.get("port").?);
    try testing.expectEqual(Value{ .int = -3 }, v.get("negative").?);
    try testing.expectEqualStrings("0644", v.get("mode").?.string);
    try testing.expectEqual(Value{ .int = 0 }, v.get("zero").?);
    try testing.expectEqualStrings("99999999999999999999", v.get("big").?.string);
    try testing.expectEqualStrings("me", v.get("name").?.string);
    try testing.expectEqual(@as(usize, 3), v.get("list").?.list.len);
    try testing.expectEqual(Value{ .int = 1 }, v.get("list").?.list[1]);
    try testing.expectEqualStrings("v", v.get("nested").?.get("k").?.string);
    try testing.expectEqual(Value.null, v.get("empty").?);
}

test "facts as template values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const v = try fromFacts(arena.allocator(), .{ .os = .linux, .arch = "x86_64", .wsl = true, .pkg_managers = &.{ "apt", "dnf" } });
    try testing.expectEqualStrings("linux", v.get("os").?.string);
    try testing.expectEqual(Value{ .bool = true }, v.get("wsl").?);
    try testing.expectEqual(Value.null, v.get("pkg").?);
    try testing.expectEqualStrings("dnf", v.get("pkg_managers").?.list[1].string);
    try testing.expectEqualStrings("", v.get("distro").?.string);
}

test "secrets are fetched when a template reads them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: yaml.Diagnostic = .{};
    const cfg = try config.parse(a,
        \\secrets:
        \\  token: { command: get-token }
        \\  unused: { command: never-run }
    , &diag);
    var fake: system.FakeSystem = try .init(a, &.{}, &.{.{ .argv = "/bin/sh -c get-token", .stdout = "t0k\n" }});
    var resolver: secrets_mod.Resolver = .{ .arena = a, .sys = fake.system(), .facts = .{ .os = .macos, .arch = "arm64" }, .secrets = cfg.profiles[0].secrets };
    const scope: template.Scope = .{ .names = &.{.{ .name = "secrets", .value = try lazySecrets(a, &resolver) }} };
    var tdiag: template.Diagnostic = .{};
    const t = try template.parse(a, "Bearer {{ secrets.token }}", &tdiag);
    try testing.expectEqualStrings("Bearer t0k", try template.render(.{ .arena = a, .diag = &tdiag }, t, &scope));
    try testing.expectEqual(@as(usize, 1), fake.ran.items.len);
}

test "root scope renders a template" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: yaml.Diagnostic = .{};
    const cfg = try config.parse(a,
        \\vars:
        \\  email: me@example.com
        \\  work: true
        \\secrets:
        \\  token: { command: x }
    , &diag);
    const r = try resolve.resolve(a, cfg, &.{}, &diag);
    const env: Value = .{ .map = &.{.{ .name = "HOME", .value = .{ .string = "/home/me" } }} };
    const scope = try rootScope(a, r, .{ .os = .macos, .arch = "arm64" }, env, try placeholderSecrets(a, r.secrets));

    var tdiag: template.Diagnostic = .{};
    const t = try template.parse(a, "{{ vars.email }} {{ facts.os }} {{ env.HOME }} {{ secrets.token }}{% if vars.work %}!{% endif %}", &tdiag);
    const out = try template.render(.{ .arena = a, .diag = &tdiag }, t, &scope);
    try testing.expectEqualStrings("me@example.com macos /home/me <secret:token>!", out);
}
