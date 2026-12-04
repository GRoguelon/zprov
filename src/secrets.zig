//! Secret resolution through password manager CLIs (docs/SPEC.md §6).
//!
//! Secrets are fetched lazily, the first time a template reads them, so a
//! run can install the password manager's CLI in an earlier step. Fetched
//! values are cached for the run (never written anywhere) and remembered
//! for masking in output.
const std = @import("std");
const Allocator = std.mem.Allocator;
const config = @import("config.zig");
const facts_mod = @import("facts.zig");
const system = @import("system.zig");

pub const Error = error{
    /// The secret cannot be fetched now; `Resolver.reason` says why.
    Unavailable,
} || Allocator.Error;

/// Replacement for secret values in output.
pub const mask_text = "••••••";

pub const Resolver = struct {
    arena: Allocator,
    sys: system.System,
    facts: facts_mod.Facts,
    secrets: []const config.Secret,
    /// May prompt on the terminal (password manager sign-in).
    interactive: bool = false,
    /// Session token from `BW_SESSION` or `bw unlock`.
    bw_session: ?[]const u8 = null,
    /// Session token from `op signin --raw`.
    op_session: ?[]const u8 = null,
    /// Sign-in was attempted (and is not retried) during this run.
    op_signin_tried: bool = false,
    bw_unlock_tried: bool = false,
    cache: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// Every value fetched, for masking.
    values: std.ArrayList([]const u8) = .empty,
    reason: []const u8 = "",

    fn unavailable(r: *Resolver, comptime fmt: []const u8, args: anytype) Error {
        r.reason = try std.fmt.allocPrint(r.arena, fmt, args);
        return error.Unavailable;
    }

    pub fn exists(r: *const Resolver, name: []const u8) bool {
        for (r.secrets) |s| if (std.mem.eql(u8, s.name, name)) return true;
        return false;
    }

    /// The value of secret `name`, fetching it on first use.
    pub fn get(r: *Resolver, name: []const u8) Error![]const u8 {
        if (r.cache.get(name)) |v| return v;
        const secret = for (r.secrets) |s| {
            if (std.mem.eql(u8, s.name, name)) break s;
        } else return r.unavailable("unknown secret '{s}'", .{name});
        const choices = secret.source.choices;
        const i = facts_mod.choose(choices, r.facts) orelse return r.unavailable("no source for this platform", .{});
        const source = choices[i].value orelse return r.unavailable("not available on this platform", .{});
        const raw = try r.fetch(source);
        const value = std.mem.trimEnd(u8, raw, "\r\n");
        try r.cache.put(r.arena, name, value);
        try r.values.append(r.arena, value);
        return value;
    }

    fn fetch(r: *Resolver, source: config.SecretSource) Error![]const u8 {
        return switch (source) {
            .onepassword => |ref| r.onePassword(ref.value),
            .bitwarden => |bw| r.bitwarden(bw.item.value, bw.field),
            .keychain => |k| r.simple(&.{ "security", "find-generic-password", "-s", k.service.value, "-a", k.account.value, "-w" }, "the macOS keychain ('security')"),
            .secret_tool => |attrs| blk: {
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.appendSlice(r.arena, &.{ "secret-tool", "lookup" });
                for (attrs) |a| try argv.appendSlice(r.arena, &.{ a.name, a.value.value });
                break :blk r.simple(argv.items, "libsecret ('secret-tool')");
            },
            .command => |cmd| switch (cmd) {
                .shell => |t| blk: {
                    const prepared = r.sys.prepareShell(r.arena, .fromFact(r.facts.shell), t.value) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return r.unavailable("{s}", .{r.sys.lastError()}),
                    };
                    defer r.sys.finishShell(prepared);
                    break :blk r.simple(prepared.argv, "the command");
                },
                .argv => |list| blk: {
                    const argv = try r.arena.alloc([]const u8, list.len);
                    for (list, argv) |t, *o| o.* = t.value;
                    break :blk r.simple(argv, "the command");
                },
            },
        };
    }

    /// First line of a command's error output, for messages.
    fn firstLine(res: system.RunResult) []const u8 {
        const text = std.mem.trim(u8, if (res.stderr.len > 0) res.stderr else res.stdout, " \r\n");
        return text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    }

    fn run(r: *Resolver, argv: []const []const u8, options: system.RunOptions) Error!system.RunResult {
        return r.sys.run(r.arena, argv, options) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => r.unavailable("{s}", .{r.sys.lastError()}),
        };
    }

    fn simple(r: *Resolver, argv: []const []const u8, what: []const u8) Error![]const u8 {
        const res = try r.run(argv, .{});
        if (res.code == 127) return r.unavailable("needs '{s}', which is not installed", .{argv[0]});
        if (!res.ok()) return r.unavailable("{s} failed: {s}", .{ what, firstLine(res) });
        return res.stdout;
    }

    fn onePassword(r: *Resolver, ref: []const u8) Error![]const u8 {
        while (true) {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.appendSlice(r.arena, &.{ "op", "read", "--no-newline", ref });
            if (r.op_session) |token| try argv.appendSlice(r.arena, &.{ "--session", token });
            const res = try r.run(argv.items, .{});
            if (res.code == 127) return r.unavailable("needs 'op' (1Password CLI), which is not installed", .{});
            if (res.ok()) return res.stdout;
            if (!r.interactive or r.op_signin_tried) {
                const why = firstLine(res);
                if (why.len == 0) return r.unavailable("1Password: 'op read' failed (exit code {?d}; signed in?)", .{res.code});
                return r.unavailable("1Password: {s}", .{why});
            }
            r.op_signin_tried = true;
            const signin = try r.run(&.{ "op", "signin", "--raw" }, .{ .interactive = true });
            if (!signin.ok()) return r.unavailable("1Password sign-in failed", .{});
            const token = std.mem.trim(u8, signin.stdout, " \r\n");
            // With the desktop app integration there is no token: retry as is.
            if (token.len > 0) r.op_session = token;
        }
    }

    fn bitwarden(r: *Resolver, item: []const u8, field: []const u8) Error![]const u8 {
        if (r.bw_session == null and r.interactive and !r.bw_unlock_tried) {
            r.bw_unlock_tried = true;
            const unlock = try r.run(&.{ "bw", "unlock", "--raw" }, .{ .interactive = true });
            if (unlock.code == 127) return r.unavailable("needs 'bw' (Bitwarden CLI), which is not installed", .{});
            if (!unlock.ok()) return r.unavailable("Bitwarden unlock failed (run 'bw login' first?)", .{});
            r.bw_session = std.mem.trim(u8, unlock.stdout, " \r\n");
        }
        const env: []const system.EnvVar = if (r.bw_session) |s| &.{.{ .name = "BW_SESSION", .value = s }} else &.{};
        const res = try r.run(&.{ "bw", "get", "item", item }, .{ .env = try r.arena.dupe(system.EnvVar, env) });
        if (res.code == 127) return r.unavailable("needs 'bw' (Bitwarden CLI), which is not installed", .{});
        if (!res.ok()) {
            if (r.bw_session == null) return r.unavailable("Bitwarden vault is locked (set BW_SESSION, or run apply on a terminal)", .{});
            return r.unavailable("Bitwarden: {s}", .{firstLine(res)});
        }
        const Item = struct {
            login: ?struct { username: ?[]const u8 = null, password: ?[]const u8 = null } = null,
            notes: ?[]const u8 = null,
            fields: []const struct { name: []const u8 = "", value: ?[]const u8 = null } = &.{},
        };
        const parsed = std.json.parseFromSliceLeaky(Item, r.arena, res.stdout, .{ .ignore_unknown_fields = true }) catch
            return r.unavailable("Bitwarden returned unexpected output for '{s}'", .{item});
        const eql = std.mem.eql;
        const value: ?[]const u8 = if (eql(u8, field, "password"))
            if (parsed.login) |l| l.password else null
        else if (eql(u8, field, "username"))
            if (parsed.login) |l| l.username else null
        else if (eql(u8, field, "notes"))
            parsed.notes
        else for (parsed.fields) |f| {
            if (eql(u8, f.name, field)) break f.value;
        } else null;
        return value orelse r.unavailable("Bitwarden item '{s}' has no field '{s}'", .{ item, field });
    }

    /// Write `text` with every fetched secret value replaced by `mask_text`.
    pub fn writeMasked(r: ?*const Resolver, w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
        const resolver = r orelse return w.writeAll(text);
        var start: usize = 0;
        var i: usize = 0;
        outer: while (i < text.len) {
            for (resolver.values.items) |v| {
                if (v.len >= 3 and std.mem.startsWith(u8, text[i..], v)) {
                    try w.writeAll(text[start..i]);
                    try w.writeAll(mask_text);
                    i += v.len;
                    start = i;
                    continue :outer;
                }
            }
            i += 1;
        }
        try w.writeAll(text[start..]);
    }

    /// `text` with every fetched secret value replaced by `mask_text`.
    pub fn mask(r: *const Resolver, arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
        var out = text;
        for (r.values.items) |v| {
            if (v.len < 3 or std.mem.find(u8, out, v) == null) continue;
            out = try std.mem.replaceOwned(u8, arena, out, v, mask_text);
        }
        return out;
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;
const yaml = @import("yaml.zig");

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    fake: system.FakeSystem,
    resolver: Resolver,

    fn init(fx: *Fixture, src: []const u8, commands: []const system.FakeSystem.Command) !void {
        fx.arena = .init(testing.allocator);
        const a = fx.arena.allocator();
        var diag: yaml.Diagnostic = .{};
        const cfg = try config.parse(a, src, &diag);
        fx.fake = try .init(a, &.{}, commands);
        fx.resolver = .{
            .arena = a,
            .sys = fx.fake.system(),
            .facts = .{ .os = .macos, .arch = "arm64" },
            .secrets = cfg.profiles[0].secrets,
        };
    }

    fn deinit(fx: *Fixture) void {
        fx.arena.deinit();
    }

    fn expectUnavailable(fx: *Fixture, name: []const u8, reason: []const u8) !void {
        try testing.expectError(error.Unavailable, fx.resolver.get(name));
        try testing.expectEqualStrings(reason, fx.resolver.reason);
    }
};

test "backends" {
    var fx: Fixture = undefined;
    try fx.init(
        \\secrets:
        \\  gh: { 1password: op://Personal/GitHub/token }
        \\  mail: { keychain: { service: zprov, account: mail } }
        \\  db: { secret-tool: { service: db, user: me } }
        \\  other: { command: pass show other }
        \\  argv: { command: [pass, show, argv] }
    , &.{
        .{ .argv = "op read --no-newline op://Personal/GitHub/token", .stdout = "ghp_secret" },
        .{ .argv = "security find-generic-password -s zprov -a mail -w", .stdout = "me@x.y\n" },
        .{ .argv = "secret-tool lookup service db user me", .stdout = "pw\r\n" },
        .{ .argv = "/bin/sh -c pass show other", .stdout = "multi\nline\n" },
        .{ .argv = "pass show argv", .stdout = "a" },
    });
    defer fx.deinit();
    const r = &fx.resolver;
    try testing.expectEqualStrings("ghp_secret", try r.get("gh"));
    try testing.expectEqualStrings("me@x.y", try r.get("mail"));
    try testing.expectEqualStrings("pw", try r.get("db"));
    try testing.expectEqualStrings("multi\nline", try r.get("other"));
    try testing.expectEqualStrings("a", try r.get("argv"));
    // Cached: no second command.
    const before = fx.fake.ran.items.len;
    _ = try r.get("gh");
    try testing.expectEqual(before, fx.fake.ran.items.len);
}

test "missing CLIs are unavailable, and retried later" {
    var fx: Fixture = undefined;
    try fx.init("secrets:\n  gh: { 1password: op://x/y/z }\n", &.{});
    defer fx.deinit();
    try fx.expectUnavailable("gh", "needs 'op' (1Password CLI), which is not installed");
    // `op` appears (installed by an earlier step).
    fx.fake.commands = &.{.{ .argv = "op read --no-newline op://x/y/z", .stdout = "v" }};
    try testing.expectEqualStrings("v", try fx.resolver.get("gh"));
}

test "1Password sign-in only when interactive" {
    var fx: Fixture = undefined;
    try fx.init("secrets:\n  gh: { 1password: op://x/y/z }\n", &.{
        .{ .argv = "op read --no-newline op://x/y/z", .code = 1 },
        .{ .argv = "op signin --raw", .stdout = "TOKEN\n" },
        .{ .argv = "op read --no-newline op://x/y/z --session TOKEN", .stdout = "v" },
    });
    defer fx.deinit();
    try fx.expectUnavailable("gh", "1Password: 'op read' failed (exit code 1; signed in?)");
    fx.resolver.interactive = true;
    try testing.expectEqualStrings("v", try fx.resolver.get("gh"));
}

test "Bitwarden fields and sessions" {
    var fx: Fixture = undefined;
    const item =
        \\{"login":{"username":"me","password":"hunter2"},"notes":"n","fields":[{"name":"token","value":"tok"}]}
    ;
    try fx.init(
        \\secrets:
        \\  pw: { bitwarden: npm }
        \\  user: { bitwarden: { item: npm, field: username } }
        \\  tok: { bitwarden: { item: npm, field: token } }
        \\  nope: { bitwarden: { item: npm, field: missing } }
    , &.{
        .{ .argv = "bw get item npm", .code = 1 },
        .{ .argv = "bw unlock --raw", .stdout = "SESSION" },
    });
    defer fx.deinit();
    try fx.expectUnavailable("pw", "Bitwarden vault is locked (set BW_SESSION, or run apply on a terminal)");
    // With a session (fake ignores env, so give the item directly).
    fx.resolver.bw_session = "SESSION";
    fx.fake.commands = &.{.{ .argv = "bw get item npm", .stdout = item }};
    try testing.expectEqualStrings("hunter2", try fx.resolver.get("pw"));
    try testing.expectEqualStrings("me", try fx.resolver.get("user"));
    try testing.expectEqualStrings("tok", try fx.resolver.get("tok"));
    try fx.expectUnavailable("nope", "Bitwarden item 'npm' has no field 'missing'");
}

test "per-platform sources" {
    var fx: Fixture = undefined;
    try fx.init(
        \\secrets:
        \\  key:
        \\    macos: { command: mac-key }
        \\    linux: { command: linux-key }
        \\  linux_only:
        \\    linux: { command: x }
        \\  not_here:
        \\    macos: ~
    , &.{.{ .argv = "/bin/sh -c mac-key", .stdout = "M" }});
    defer fx.deinit();
    try testing.expectEqualStrings("M", try fx.resolver.get("key"));
    try fx.expectUnavailable("linux_only", "no source for this platform");
    try fx.expectUnavailable("not_here", "not available on this platform");
}

test "masking" {
    var fx: Fixture = undefined;
    try fx.init("secrets:\n  a: { command: a }\n  b: { command: b }\n", &.{
        .{ .argv = "/bin/sh -c a", .stdout = "s3cr3t" },
        .{ .argv = "/bin/sh -c b", .stdout = "xy" },
    });
    defer fx.deinit();
    const r = &fx.resolver;
    _ = try r.get("a");
    _ = try r.get("b");
    const a = fx.arena.allocator();
    try testing.expectEqualStrings("token=•••••• and ••••••!", try r.mask(a, "token=s3cr3t and s3cr3t!"));
    // Too short to mask safely.
    try testing.expectEqualStrings("xy", try r.mask(a, "xy"));
    var out: std.Io.Writer.Allocating = .init(a);
    try Resolver.writeMasked(r, &out.writer, "a s3cr3ts3cr3t xy");
    try testing.expectEqualStrings("a •••••••••••• xy", out.written());
}
