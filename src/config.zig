//! Typed configuration (docs/SPEC.md §2–6): decodes YAML documents into
//! profiles and actions, reporting schema errors at their source position.
//!
//! This stage checks each document on its own; resolving profiles across
//! documents (`extends`, action id uniqueness) happens afterwards.
const std = @import("std");
const Allocator = std.mem.Allocator;
const yaml = @import("yaml.zig");
const platform = @import("platform.zig");
const suggest = @import("suggest.zig");

pub const Pos = yaml.Pos;
pub const Diagnostic = yaml.Diagnostic;
pub const Error = error{ Syntax, Invalid } || Allocator.Error;

/// A string from the configuration with its position, so later stages
/// (templates, execution) can still point at the source.
pub const Text = struct {
    value: []const u8,
    pos: Pos,
};

/// A value that may differ per platform: either one value for every
/// platform (a single `default` choice) or an override map.
pub fn ByPlatform(comptime T: type) type {
    return struct {
        choices: []const Choice,

        pub const Choice = struct {
            selector: platform.Selector,
            pos: Pos,
            /// null: explicitly nothing on this platform (`~`).
            value: ?T,
        };
    };
}

pub const Packages = ByPlatform([]const Text);

/// `sudo:` in YAML is `auto`, `true` or `false`.
pub const Sudo = enum { auto, always, never };

pub const Delete = struct {
    path: Text,
    recursive: bool = false,
};

pub const Action = struct {
    pos: Pos,
    id: ?Text = null,
    name: ?Text = null,
    platforms: []const platform.Selector = &.{},
    when: ?Text = null,
    sudo: Sudo = .auto,
    kind: Kind,

    pub const Type = enum { install, uninstall, delete };

    pub const Kind = union(Type) {
        install: Packages,
        uninstall: Packages,
        delete: Delete,
    };
};

pub const Var = struct {
    name: []const u8,
    pos: Pos,
    /// Any YAML value: string, list or mapping.
    value: yaml.Node,
};

pub const Profile = struct {
    name: Text,
    pos: Pos,
    description: ?Text = null,
    extends: []const Text = &.{},
    vars: []const Var = &.{},
    actions: []const Action = &.{},
};

pub const Config = struct {
    profiles: []const Profile,
};

/// Parse and decode a configuration file. All memory belongs to `arena`.
pub fn parse(arena: Allocator, source: []const u8, diag: *Diagnostic) Error!Config {
    const docs = try yaml.parse(arena, source, diag);
    var d: Decoder = .{ .arena = arena, .diag = diag };
    var profiles: std.ArrayList(Profile) = .empty;
    for (docs) |doc| {
        if (doc.value == .null) continue;
        const p = try d.profile(doc);
        for (profiles.items) |prev| {
            if (std.mem.eql(u8, prev.name.value, p.name.value))
                return d.fail(p.name.pos, "profile '{s}' is already defined on line {d}", .{ p.name.value, prev.name.pos.line });
        }
        try profiles.append(arena, p);
    }
    return .{ .profiles = profiles.items };
}

/// Tag names of an enum, as plain slices.
fn names(comptime E: type) []const []const u8 {
    comptime {
        const fields = @typeInfo(E).@"enum".field_names;
        var out: [fields.len][]const u8 = undefined;
        for (fields, &out) |f, *o| o.* = f;
        const final = out;
        return &final;
    }
}

/// "a, b or c"
fn joined(comptime list: []const []const u8) []const u8 {
    comptime {
        var s: []const u8 = "";
        for (list, 0..) |item, k| {
            const sep = if (k == 0) "" else if (k == list.len - 1) " or " else ", ";
            s = s ++ sep ++ item;
        }
        const final = s[0..s.len].*;
        return &final;
    }
}

/// Keys shared by every action type.
const Common = enum { id, name, platforms, when, sudo };

fn kindName(node: yaml.Node) []const u8 {
    return switch (node.value) {
        .null => "nothing",
        .scalar => "a string",
        .seq => "a list",
        .map => "a mapping",
    };
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn isIdentifier(s: []const u8) bool {
    if (s.len == 0 or std.ascii.isDigit(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

const Decoder = struct {
    arena: Allocator,
    diag: *Diagnostic,

    fn fail(d: *Decoder, pos: Pos, comptime fmt: []const u8, args: anytype) Error {
        const message = std.fmt.allocPrint(d.arena, fmt, args) catch |err| return err;
        d.diag.* = .{ .pos = pos, .message = message };
        return error.Invalid;
    }

    fn unknownKey(d: *Decoder, e: yaml.Entry, candidates: []const []const u8, context: []const u8) Error {
        if (suggest.closest(e.key, candidates)) |s|
            return d.fail(e.key_pos, "unknown key '{s}' in {s} (did you mean '{s}'?)", .{ e.key, context, s });
        return d.fail(e.key_pos, "unknown key '{s}' in {s}", .{ e.key, context });
    }

    fn key(d: *Decoder, comptime K: type, e: yaml.Entry, context: []const u8) Error!K {
        return std.meta.stringToEnum(K, e.key) orelse d.unknownKey(e, comptime names(K), context);
    }

    fn map(d: *Decoder, node: yaml.Node, what: []const u8) Error![]const yaml.Entry {
        return switch (node.value) {
            .map => |entries| entries,
            else => d.fail(node.pos, "{s} must be a mapping, found {s}", .{ what, kindName(node) }),
        };
    }

    /// A mapping, or nothing (an empty section such as `vars:`).
    fn optionalMap(d: *Decoder, node: yaml.Node, what: []const u8) Error![]const yaml.Entry {
        if (node.value == .null) return &.{};
        return d.map(node, what);
    }

    fn text(d: *Decoder, node: yaml.Node, what: []const u8) Error!Text {
        return switch (node.value) {
            .scalar => |s| .{ .value = s.text, .pos = node.pos },
            else => d.fail(node.pos, "{s} must be a string, found {s}", .{ what, kindName(node) }),
        };
    }

    fn nonEmptyText(d: *Decoder, node: yaml.Node, what: []const u8) Error!Text {
        const t = try d.text(node, what);
        if (t.value.len == 0) return d.fail(node.pos, "{s} must not be empty", .{what});
        return t;
    }

    /// A string or a list of strings.
    fn textList(d: *Decoder, node: yaml.Node, what: []const u8) Error![]const Text {
        switch (node.value) {
            .scalar => {
                const one = try d.arena.alloc(Text, 1);
                one[0] = try d.text(node, what);
                return one;
            },
            .seq => |items| {
                const out = try d.arena.alloc(Text, items.len);
                for (items, out) |item, *o| o.* = try d.text(item, what);
                return out;
            },
            else => return d.fail(node.pos, "{s} must be a string or a list of strings, found {s}", .{ what, kindName(node) }),
        }
    }

    fn boolean(d: *Decoder, node: yaml.Node, what: []const u8) Error!bool {
        if (node.value == .scalar) {
            const s = node.value.scalar;
            if (s.style == .plain) {
                if (std.mem.eql(u8, s.text, "true")) return true;
                if (std.mem.eql(u8, s.text, "false")) return false;
            }
        }
        return d.fail(node.pos, "{s} must be true or false", .{what});
    }

    /// A profile name or action id: letters, digits, '.', '_' and '-'.
    fn name(d: *Decoder, node: yaml.Node, what: []const u8) Error!Text {
        const t = try d.nonEmptyText(node, what);
        for (t.value) |c| {
            if (!isNameChar(c))
                return d.fail(node.pos, "invalid {s} '{s}' (use letters, digits, '.', '_' and '-')", .{ what, t.value });
        }
        return t;
    }

    fn nameList(d: *Decoder, node: yaml.Node, what: []const u8, item: []const u8) Error![]const Text {
        const list = try d.textList(node, what);
        for (list) |t| _ = try d.name(.{ .pos = t.pos, .value = .{ .scalar = .{ .text = t.value, .style = .plain } } }, item);
        return list;
    }

    fn selector(d: *Decoder, text_value: []const u8, pos: Pos) Error!platform.Selector {
        var message: []const u8 = "";
        return platform.parse(d.arena, text_value, &message) catch |err| switch (err) {
            error.InvalidSelector => d.fail(pos, "{s}", .{message}),
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    fn selectorList(d: *Decoder, node: yaml.Node) Error![]const platform.Selector {
        const list = try d.textList(node, "'platforms'");
        if (list.len == 0) return d.fail(node.pos, "'platforms' must not be empty", .{});
        const out = try d.arena.alloc(platform.Selector, list.len);
        for (list, out) |t, *o| {
            o.* = try d.selector(t.value, t.pos);
            if (o.isDefault()) return d.fail(t.pos, "'default' is not allowed in 'platforms'", .{});
        }
        return out;
    }

    /// A value, or an override map keyed by platform selectors.
    fn byPlatform(
        d: *Decoder,
        comptime T: type,
        node: yaml.Node,
        what: []const u8,
        comptime decode: fn (*Decoder, yaml.Node, []const u8) Error!T,
    ) Error!ByPlatform(T) {
        const Choice = ByPlatform(T).Choice;
        switch (node.value) {
            .null => return d.fail(node.pos, "missing {s}", .{what}),
            .map => |entries| {
                const choices = try d.arena.alloc(Choice, entries.len);
                for (entries, choices) |e, *c| c.* = .{
                    .selector = try d.selector(e.key, e.key_pos),
                    .pos = e.key_pos,
                    .value = if (e.value.value == .null) null else try decode(d, e.value, what),
                };
                return .{ .choices = choices };
            },
            else => {
                const choices = try d.arena.alloc(Choice, 1);
                choices[0] = .{ .selector = .default, .pos = node.pos, .value = try decode(d, node, what) };
                return .{ .choices = choices };
            },
        }
    }

    fn packageList(d: *Decoder, node: yaml.Node, what: []const u8) Error![]const Text {
        const list = try d.textList(node, what);
        if (list.len == 0) return d.fail(node.pos, "missing {s}", .{what});
        for (list) |t| {
            if (t.value.len == 0) return d.fail(t.pos, "{s} must not be empty", .{what});
            if (std.mem.findAny(u8, t.value, " \t\n") != null)
                return d.fail(t.pos, "{s} '{s}' contains whitespace (use a list for several packages)", .{ what, t.value });
        }
        return list;
    }

    fn profile(d: *Decoder, node: yaml.Node) Error!Profile {
        const entries = try d.map(node, "a profile document");
        var p: Profile = .{ .name = .{ .value = "default", .pos = node.pos }, .pos = node.pos };
        const K = enum { profile, description, extends, vars, actions };
        for (entries) |e| switch (try d.key(K, e, "profile")) {
            .profile => p.name = try d.name(e.value, "profile name"),
            .description => p.description = try d.text(e.value, "'description'"),
            .extends => p.extends = if (e.value.value == .null) &.{} else try d.nameList(e.value, "'extends'", "profile name"),
            .vars => p.vars = try d.vars(e.value),
            .actions => p.actions = try d.actions(e.value),
        };
        return p;
    }

    fn vars(d: *Decoder, node: yaml.Node) Error![]const Var {
        const entries = try d.optionalMap(node, "'vars'");
        const out = try d.arena.alloc(Var, entries.len);
        for (entries, out) |e, *v| {
            if (!isIdentifier(e.key))
                return d.fail(e.key_pos, "invalid variable name '{s}' (use letters, digits and '_', not starting with a digit)", .{e.key});
            v.* = .{ .name = e.key, .pos = e.key_pos, .value = e.value };
        }
        return out;
    }

    fn actions(d: *Decoder, node: yaml.Node) Error![]const Action {
        const items = switch (node.value) {
            .null => return &.{},
            .seq => |items| items,
            else => return d.fail(node.pos, "'actions' must be a list, found {s}", .{kindName(node)}),
        };
        const out = try d.arena.alloc(Action, items.len);
        for (items, out) |item, *a| a.* = try d.action(item);
        return out;
    }

    fn action(d: *Decoder, node: yaml.Node) Error!Action {
        const entries = try d.map(node, "an action");
        var type_entry: ?yaml.Entry = null;
        var type_tag: Action.Type = undefined;
        for (entries) |e| {
            const t = std.meta.stringToEnum(Action.Type, e.key) orelse continue;
            if (type_entry) |prev|
                return d.fail(e.key_pos, "action has two types, '{s}' and '{s}'", .{ prev.key, e.key });
            type_entry = e;
            type_tag = t;
        }
        const te = type_entry orelse return d.noType(node, entries);

        var a: Action = .{ .pos = node.pos, .kind = undefined };
        var rest: std.ArrayList(yaml.Entry) = .empty;
        for (entries) |e| {
            if (std.meta.stringToEnum(Common, e.key)) |c| switch (c) {
                .id => a.id = try d.name(e.value, "action id"),
                .name => a.name = try d.nonEmptyText(e.value, "'name'"),
                .platforms => a.platforms = try d.selectorList(e.value),
                .when => a.when = try d.nonEmptyText(e.value, "'when'"),
                .sudo => a.sudo = try d.sudo(e.value),
            } else if (std.meta.stringToEnum(Action.Type, e.key) == null) {
                try rest.append(d.arena, e);
            }
        }
        a.kind = switch (type_tag) {
            .install => .{ .install = try d.packages(te, rest.items) },
            .uninstall => .{ .uninstall = try d.packages(te, rest.items) },
            .delete => .{ .delete = try d.delete(te, rest.items) },
        };
        return a;
    }

    fn noType(d: *Decoder, node: yaml.Node, entries: []const yaml.Entry) Error {
        for (entries) |e| {
            if (std.meta.stringToEnum(Common, e.key) != null) continue;
            if (suggest.closest(e.key, comptime names(Action.Type))) |s|
                return d.fail(e.key_pos, "unknown key '{s}' in action (did you mean '{s}'?)", .{ e.key, s });
        }
        return d.fail(node.pos, "action has no type (expected one of {s})", .{comptime joined(names(Action.Type))});
    }

    /// Key of a type-specific field; unknown keys get suggestions from both
    /// the type's own keys and the common ones.
    fn fieldKey(d: *Decoder, comptime K: type, e: yaml.Entry, comptime action_type: Action.Type) Error!K {
        const candidates = comptime names(K) ++ names(Common);
        return std.meta.stringToEnum(K, e.key) orelse
            d.unknownKey(e, candidates, "'" ++ @tagName(action_type) ++ "' action");
    }

    fn sudo(d: *Decoder, node: yaml.Node) Error!Sudo {
        const t = try d.text(node, "'sudo'");
        if (std.mem.eql(u8, t.value, "auto")) return .auto;
        if (std.mem.eql(u8, t.value, "true")) return .always;
        if (std.mem.eql(u8, t.value, "false")) return .never;
        return d.fail(node.pos, "'sudo' must be auto, true or false", .{});
    }

    fn packages(d: *Decoder, te: yaml.Entry, rest: []const yaml.Entry) Error!Packages {
        const t = std.meta.stringToEnum(Action.Type, te.key).?;
        if (rest.len > 0) return d.unknownKey(rest[0], comptime names(Common), if (t == .install) "'install' action" else "'uninstall' action");
        return d.byPlatform([]const Text, te.value, "package name", packageList);
    }

    fn delete(d: *Decoder, te: yaml.Entry, rest: []const yaml.Entry) Error!Delete {
        var out: Delete = .{ .path = try d.nonEmptyText(te.value, "'delete' path") };
        const K = enum { recursive };
        for (rest) |e| switch (try d.fieldKey(K, e, .delete)) {
            .recursive => out.recursive = try d.boolean(e.value, "'recursive'"),
        };
        return out;
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const TestConfig = struct {
    arena: std.heap.ArenaAllocator,
    config: Config,

    fn deinit(t: *TestConfig) void {
        t.arena.deinit();
    }
};

fn expectConfig(src: []const u8) !TestConfig {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    errdefer arena.deinit();
    var diag: Diagnostic = .{};
    const config = parse(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("unexpected {t} at {d}:{d}: {s}\n", .{ err, diag.pos.line, diag.pos.col, diag.message });
        return err;
    };
    return .{ .arena = arena, .config = config };
}

fn expectInvalid(src: []const u8, line: usize, col: usize, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    if (parse(arena.allocator(), src, &diag)) |_| {
        return error.TestExpectedError;
    } else |err| switch (err) {
        error.Invalid, error.Syntax => {},
        else => return err,
    }
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(Pos{ .line = line, .col = col }, diag.pos);
}

test "empty file has no profiles" {
    var t = try expectConfig("# nothing yet\n");
    defer t.deinit();
    try testing.expectEqual(@as(usize, 0), t.config.profiles.len);
}

test "profiles, extends and vars" {
    var t = try expectConfig(
        \\description: Base setup
        \\vars:
        \\  email: me@example.com
        \\  plugins: [git, fzf]
        \\---
        \\profile: pro
        \\extends: [default]
        \\vars:
        \\  email: me@work.com
        \\---
        \\profile: game
        \\extends: default
        \\actions:
    );
    defer t.deinit();
    const profiles = t.config.profiles;
    try testing.expectEqual(@as(usize, 3), profiles.len);
    try testing.expectEqualStrings("default", profiles[0].name.value);
    try testing.expectEqualStrings("Base setup", profiles[0].description.?.value);
    try testing.expectEqualStrings("email", profiles[0].vars[0].name);
    try testing.expectEqualStrings("plugins", profiles[0].vars[1].name);
    try testing.expect(profiles[0].vars[1].value.value == .seq);
    try testing.expectEqualStrings("pro", profiles[1].name.value);
    try testing.expectEqualStrings("default", profiles[1].extends[0].value);
    try testing.expectEqualStrings("default", profiles[2].extends[0].value);
    try testing.expectEqual(@as(usize, 0), profiles[2].actions.len);
}

test "install and uninstall actions" {
    var t = try expectConfig(
        \\actions:
        \\  - install: git
        \\  - install: [git, curl, jq]
        \\    id: tools
        \\    name: Base tools
        \\  - install:
        \\      linux.apt: docker.io
        \\      linux.dnf: [docker, docker-compose]
        \\      macos.cask: firefox
        \\      default: ~
        \\    platforms: [macos, linux.apt]
        \\    when: vars.work and facts.arch == "arm64"
        \\    sudo: true
        \\  - uninstall: [nano, telnet]
    );
    defer t.deinit();
    const actions = t.config.profiles[0].actions;
    try testing.expectEqual(@as(usize, 4), actions.len);

    const single = actions[0].kind.install.choices;
    try testing.expectEqual(@as(usize, 1), single.len);
    try testing.expect(single[0].selector.isDefault());
    try testing.expectEqualStrings("git", single[0].value.?[0].value);

    try testing.expectEqualStrings("tools", actions[1].id.?.value);
    try testing.expectEqualStrings("Base tools", actions[1].name.?.value);
    try testing.expectEqual(@as(usize, 3), actions[1].kind.install.choices[0].value.?.len);

    const overrides = actions[2].kind.install.choices;
    try testing.expectEqual(@as(usize, 4), overrides.len);
    try testing.expectEqual(@as(u8, 2), overrides[0].selector.specificity());
    try testing.expectEqual(@as(usize, 2), overrides[1].value.?.len);
    try testing.expect(overrides[3].selector.isDefault());
    try testing.expect(overrides[3].value == null);
    try testing.expectEqual(@as(usize, 2), actions[2].platforms.len);
    try testing.expectEqualStrings("vars.work and facts.arch == \"arm64\"", actions[2].when.?.value);
    try testing.expectEqual(Sudo.always, actions[2].sudo);

    try testing.expectEqual(@as(usize, 2), actions[3].kind.uninstall.choices[0].value.?.len);
}

test "delete action" {
    var t = try expectConfig(
        \\actions:
        \\  - delete: ~/.old_vimrc
        \\  - delete: ~/.cache/legacy
        \\    recursive: true
    );
    defer t.deinit();
    const actions = t.config.profiles[0].actions;
    try testing.expectEqualStrings("~/.old_vimrc", actions[0].kind.delete.path.value);
    try testing.expect(!actions[0].kind.delete.recursive);
    try testing.expect(actions[1].kind.delete.recursive);
    try testing.expectEqual(Pos{ .line = 2, .col = 13 }, actions[0].kind.delete.path.pos);
}

test "profile errors" {
    try expectInvalid("action:\n  - install: git\n", 1, 1, "unknown key 'action' in profile (did you mean 'actions'?)");
    try expectInvalid("colour: red\n", 1, 1, "unknown key 'colour' in profile");
    try expectInvalid("- a\n", 1, 1, "a profile document must be a mapping, found a list");
    try expectInvalid("profile: pro\n---\nprofile: pro\n", 3, 10, "profile 'pro' is already defined on line 1");
    try expectInvalid("vars: {a: 1}\n---\nactions: []\n", 3, 1, "profile 'default' is already defined on line 1");
    try expectInvalid("profile: my profile\n", 1, 10, "invalid profile name 'my profile' (use letters, digits, '.', '_' and '-')");
    try expectInvalid("extends: [a, 'b c']\n", 1, 14, "invalid profile name 'b c' (use letters, digits, '.', '_' and '-')");
    try expectInvalid("vars:\n  2fa: x\n", 2, 3, "invalid variable name '2fa' (use letters, digits and '_', not starting with a digit)");
    try expectInvalid("vars:\n  my-var: x\n", 2, 3, "invalid variable name 'my-var' (use letters, digits and '_', not starting with a digit)");
    try expectInvalid("vars: [a]\n", 1, 7, "'vars' must be a mapping, found a list");
    try expectInvalid("actions:\n  install: git\n", 2, 3, "'actions' must be a list, found a mapping");
    try expectInvalid("a: b: c\n", 1, 5, "unexpected ': ' in a plain value; quote the value");
}

test "action errors" {
    try expectInvalid("actions:\n  - git\n", 2, 5, "an action must be a mapping, found a string");
    try expectInvalid("actions:\n  - instal: git\n", 2, 5, "unknown key 'instal' in action (did you mean 'install'?)");
    try expectInvalid("actions:\n  - id: x\n", 2, 5, "action has no type (expected one of install, uninstall or delete)");
    try expectInvalid("actions:\n  - install: git\n    delete: x\n", 3, 5, "action has two types, 'install' and 'delete'");
    try expectInvalid("actions:\n  - install: git\n    recursive: true\n", 3, 5, "unknown key 'recursive' in 'install' action");
    try expectInvalid("actions:\n  - delete: x\n    recursiv: true\n", 3, 5, "unknown key 'recursiv' in 'delete' action (did you mean 'recursive'?)");
    try expectInvalid("actions:\n  - delete: x\n    recursive: yes\n", 3, 16, "'recursive' must be true or false");
    try expectInvalid("actions:\n  - delete: x\n    sudo: maybe\n", 3, 11, "'sudo' must be auto, true or false");
    try expectInvalid("actions:\n  - delete: x\n    id: a b\n", 3, 9, "invalid action id 'a b' (use letters, digits, '.', '_' and '-')");
    try expectInvalid("actions:\n  - delete: \"\"\n", 2, 13, "'delete' path must not be empty");
    try expectInvalid("actions:\n  - delete: x\n    when: \"\"\n", 3, 11, "'when' must not be empty");
}

test "install and platform errors" {
    try expectInvalid("actions:\n  - install:\n", 2, 5, "missing package name");
    try expectInvalid("actions:\n  - install: git curl\n", 2, 14, "package name 'git curl' contains whitespace (use a list for several packages)");
    try expectInvalid("actions:\n  - install: []\n", 2, 14, "missing package name");
    try expectInvalid("actions:\n  - install: {linux.atp: x}\n", 2, 15, "unknown qualifier 'atp' for linux (did you mean 'apt'?)");
    try expectInvalid("actions:\n  - install: {linux: {a: b}}\n", 2, 22, "package name must be a string or a list of strings, found a mapping");
    try expectInvalid("actions:\n  - delete: x\n    platforms: [default]\n", 3, 17, "'default' is not allowed in 'platforms'");
    try expectInvalid("actions:\n  - delete: x\n    platforms: macOS\n", 3, 16, "unknown platform 'macOS' (did you mean 'macos'?)");
    try expectInvalid("actions:\n  - delete: x\n    platforms: []\n", 3, 16, "'platforms' must not be empty");
}

test "fuzz: config fragments never crash the decoder" {
    try testing.fuzz({}, fuzzConfig, .{});
}

fn fuzzConfig(_: void, smith: *testing.Smith) anyerror!void {
    const vocab = [_][]const u8{
        "profile: ", "description: ",              "extends: ", "vars:\n",     "actions:\n",   "---\n",
        "  - ",      "    ",                       "install: ", "uninstall: ", "delete: ",     "id: ",
        "name: ",    "platforms: ",                "when: ",    "sudo: ",      "recursive: ",  "git",
        "[a, b]",    "{linux.apt: x, default: ~}", "macos",     "linux.atp",   "true",         "auto",
        "~",         "\n",                         "x: y\n",    "pro",         "a b",          "\"\"",
        "[]",        "{}",                         "default",   ": ",          "  email: e\n",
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
    const config = parse(arena.allocator(), src, &diag) catch |err| switch (err) {
        error.Invalid, error.Syntax => {
            try testing.expect(diag.message.len > 0);
            try testing.expect(diag.pos.line >= 1 and diag.pos.line <= lines and diag.pos.col >= 1);
            return;
        },
        error.OutOfMemory => return err,
    };
    for (config.profiles, 0..) |p, k| {
        for (config.profiles[0..k]) |prev| try testing.expect(!std.mem.eql(u8, prev.name.value, p.name.value));
        for (p.actions) |a| for (a.platforms) |s| try testing.expect(!s.isDefault());
    }
}
