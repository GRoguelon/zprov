//! Typed configuration (docs/SPEC.md §2–6): decodes YAML documents into
//! profiles and actions, reporting schema errors at their source position.
//!
//! This stage checks each document on its own; resolving profiles across
//! documents (`extends`, action id uniqueness) happens afterwards.
const std = @import("std");
const Allocator = std.mem.Allocator;
const yaml = @import("yaml.zig");
const Shell = @import("shell.zig").Shell;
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
    style: yaml.Style = .plain,
    /// Content indentation of block scalars (see `locate`).
    indent: usize = 0,

    /// File position of byte `offset` of `value`. Exact for plain values
    /// and literal blocks; approximate after escapes or folding.
    pub fn locate(t: Text, offset: usize) Pos {
        const before = t.value[0..@min(offset, t.value.len)];
        switch (t.style) {
            .plain => return .{ .line = t.pos.line, .col = t.pos.col + before.len },
            .single_quoted, .double_quoted => return .{ .line = t.pos.line, .col = t.pos.col + 1 + before.len },
            .literal, .folded => {
                // Content starts on the line after the `|` or `>` header.
                const newlines = std.mem.countScalar(u8, before, '\n');
                const line_start = if (std.mem.findScalarLast(u8, before, '\n')) |i| i + 1 else 0;
                return .{ .line = t.pos.line + 1 + newlines, .col = t.indent + 1 + before.len - line_start };
            },
        }
    }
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

pub const File = struct {
    path: Text,
    type: Type = .file,
    /// Inline content (`content:`) or a path relative to the config file
    /// (`source:`); at most one is set.
    content: ?Text = null,
    source: ?Text = null,
    /// Link target, for `type: link`.
    target: ?Text = null,
    /// Render content/source as a template (default false).
    template: bool = false,
    mode: ?u12 = null,
    owner: ?Text = null,
    group: ?Text = null,

    pub const Type = enum { file, directory, link };
};

pub const Edit = struct {
    path: Text,
    /// Exact lines that must be present.
    lines: []const Text = &.{},
    replace: []const Replace = &.{},
    block: ?Block = null,
    /// Exact lines that must be absent.
    absent: []const Text = &.{},

    pub const Replace = struct {
        /// Glob (`*`, `?`) matched against whole lines.
        match: Text,
        with: Text,
    };

    /// Content kept between `<comment> BEGIN <marker>` / `<comment> END <marker>`.
    pub const Block = struct {
        marker: Text,
        comment: []const u8 = "#",
        content: Text,
        template: bool = false,
    };
};

/// A command: a string run by a shell (`/bin/sh -c` by default, see
/// `Shell`), or an argv list run directly.
pub const Command = union(enum) {
    shell: Text,
    argv: []const Text,
};

pub const Run = struct {
    command: Command,
    /// Shell for string commands (the command, `skip_if`, `run_if`);
    /// null means `facts.shell`.
    shell: ?Shell = null,
    cwd: ?Text = null,
    env: []const EnvVar = &.{},
    /// Skip when this path exists.
    creates: ?Text = null,
    /// Skip when this command exits 0.
    skip_if: ?Command = null,
    /// Run only when this command exits 0.
    run_if: ?Command = null,
    /// Given to the command on standard input (rendered as a template), so
    /// secrets need not appear in its arguments.
    stdin: ?Text = null,

    pub const EnvVar = struct {
        name: []const u8,
        pos: Pos,
        value: Text,
    };
};

pub const Service = struct {
    name: ByPlatform(Text),
    state: State = .running,
    /// Start at boot / login; null leaves it unmanaged.
    enabled: ?bool = null,
    scope: Scope = .system,

    pub const State = enum { running, stopped };
    pub const Scope = enum { system, user };
};

/// Where a secret's value comes from (docs/SPEC.md §6).
pub const SecretSource = union(enum) {
    /// `op read <reference>`; the reference starts with `op://`.
    onepassword: Text,
    bitwarden: Bitwarden,
    keychain: Keychain,
    /// Linux libsecret: `secret-tool lookup <attribute> <value>…`.
    secret_tool: []const Attribute,
    /// Any command; its trimmed stdout is the value.
    command: Command,

    pub const Bitwarden = struct {
        item: Text,
        field: []const u8 = "password",
    };

    pub const Keychain = struct {
        service: Text,
        account: Text,
    };

    pub const Attribute = struct {
        name: []const u8,
        value: Text,
    };

    /// Backend names as written in YAML, in `SecretSource` field order.
    pub const yaml_names = [_][]const u8{ "1password", "bitwarden", "keychain", "secret-tool", "command" };
};

pub const Secret = struct {
    name: []const u8,
    pos: Pos,
    source: ByPlatform(SecretSource),
};

/// What the selectors of an override map choose between.
pub const Purpose = enum { packages, services, secrets };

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

    pub const Type = enum { install, uninstall, file, edit, delete, run, service };

    pub const Kind = union(Type) {
        install: Packages,
        uninstall: Packages,
        file: File,
        edit: Edit,
        delete: Delete,
        run: Run,
        service: Service,
    };
};

pub const Var = struct {
    name: []const u8,
    pos: Pos,
    /// Any YAML value: string, list or mapping. Strings are templates.
    value: yaml.Node,
    /// Set by `--var`: the value is used as is, never as a template.
    literal: bool = false,
};

pub const Profile = struct {
    name: Text,
    pos: Pos,
    description: ?Text = null,
    extends: []const Text = &.{},
    vars: []const Var = &.{},
    secrets: []const Secret = &.{},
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
            .scalar => |s| .{ .value = s.text, .pos = node.pos, .style = s.style, .indent = s.indent },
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

    /// A selector in an override map: its qualifier must make sense for
    /// what the map chooses (no `linux.systemd` for packages).
    fn selectorFor(d: *Decoder, purpose: Purpose, text_value: []const u8, pos: Pos) Error!platform.Selector {
        const s = try d.selector(text_value, pos);
        const q = s.qualifier orelse return s;
        switch (purpose) {
            .packages => if (q.kind == .service_manager)
                return d.fail(pos, "'{f}' selects a service manager, not a package manager", .{s}),
            .services => if (q.kind == .package_manager and !std.mem.eql(u8, q.name, "brew"))
                return d.fail(pos, "'{f}' selects a package manager; services use systemd, launchd or brew", .{s}),
            .secrets => if (q.kind != .distro)
                return d.fail(pos, "'{f}' cannot select a secret; use an os or a distro", .{s}),
        }
        return s;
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
        comptime purpose: Purpose,
        comptime decode: fn (*Decoder, yaml.Node, []const u8) Error!T,
    ) Error!ByPlatform(T) {
        const Choice = ByPlatform(T).Choice;
        switch (node.value) {
            .null => return d.fail(node.pos, "missing {s}", .{what}),
            .map => |entries| {
                const choices = try d.arena.alloc(Choice, entries.len);
                for (entries, choices) |e, *c| c.* = .{
                    .selector = try d.selectorFor(purpose, e.key, e.key_pos),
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
        const K = enum { profile, description, extends, vars, secrets, actions };
        for (entries) |e| switch (try d.key(K, e, "profile")) {
            .profile => p.name = try d.name(e.value, "profile name"),
            .description => p.description = try d.text(e.value, "'description'"),
            .extends => p.extends = if (e.value.value == .null) &.{} else try d.nameList(e.value, "'extends'", "profile name"),
            .vars => p.vars = try d.vars(e.value),
            .secrets => p.secrets = try d.secrets(e.value),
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

    fn secrets(d: *Decoder, node: yaml.Node) Error![]const Secret {
        const entries = try d.optionalMap(node, "'secrets'");
        const out = try d.arena.alloc(Secret, entries.len);
        for (entries, out) |e, *s| {
            if (!isIdentifier(e.key))
                return d.fail(e.key_pos, "invalid secret name '{s}' (use letters, digits and '_', not starting with a digit)", .{e.key});
            s.* = .{ .name = e.key, .pos = e.key_pos, .source = try d.secretSources(e.value) };
        }
        return out;
    }

    /// Either one backend (`{1password: op://…}`) or a platform map whose
    /// values are backends (`{macos: {keychain: …}, linux: {…}}`).
    fn secretSources(d: *Decoder, node: yaml.Node) Error!ByPlatform(SecretSource) {
        const Choice = ByPlatform(SecretSource).Choice;
        const entries = try d.map(node, "a secret");
        if (entries.len > 0 and isBackend(entries[0].key)) {
            const choices = try d.arena.alloc(Choice, 1);
            choices[0] = .{ .selector = .default, .pos = node.pos, .value = try d.secretSource(node) };
            return .{ .choices = choices };
        }
        const choices = try d.arena.alloc(Choice, entries.len);
        for (entries, choices) |e, *c| {
            var ignored: []const u8 = "";
            if (platform.parse(d.arena, e.key, &ignored)) |_| {} else |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                // Not a platform: most likely a misspelled backend.
                if (suggest.closest(e.key, &SecretSource.yaml_names)) |s|
                    return d.fail(e.key_pos, "unknown secret backend '{s}' (did you mean '{s}'?)", .{ e.key, s });
            }
            c.* = .{
                .selector = try d.selectorFor(.secrets, e.key, e.key_pos),
                .pos = e.key_pos,
                .value = if (e.value.value == .null) null else try d.secretSource(e.value),
            };
        }
        return .{ .choices = choices };
    }

    fn isBackend(name_value: []const u8) bool {
        for (SecretSource.yaml_names) |n| if (std.mem.eql(u8, n, name_value)) return true;
        return false;
    }

    /// A mapping with exactly one backend key.
    fn secretSource(d: *Decoder, node: yaml.Node) Error!SecretSource {
        const entries = try d.map(node, "a secret source");
        if (entries.len != 1)
            return d.fail(node.pos, "a secret source needs exactly one backend ({s})", .{comptime joined(&SecretSource.yaml_names)});
        const e = entries[0];
        const K = enum { @"1password", bitwarden, keychain, @"secret-tool", command };
        return switch (try d.key(K, e, "secret source")) {
            .@"1password" => blk: {
                const ref = try d.nonEmptyText(e.value, "'1password'");
                if (!std.mem.startsWith(u8, ref.value, "op://"))
                    return d.fail(ref.pos, "'1password' expects an op:// reference", .{});
                break :blk .{ .onepassword = ref };
            },
            .bitwarden => .{ .bitwarden = try d.bitwarden(e.value) },
            .keychain => .{ .keychain = try d.keychain(e.value) },
            .@"secret-tool" => .{ .secret_tool = try d.secretToolAttributes(e.value) },
            .command => .{ .command = try d.command(e.value, "'command'") },
        };
    }

    fn bitwarden(d: *Decoder, node: yaml.Node) Error!SecretSource.Bitwarden {
        if (node.value == .scalar) return .{ .item = try d.nonEmptyText(node, "'bitwarden' item") };
        var item: ?Text = null;
        var out: SecretSource.Bitwarden = .{ .item = undefined };
        const K = enum { item, field };
        for (try d.map(node, "'bitwarden'")) |e| switch (try d.key(K, e, "'bitwarden'")) {
            .item => item = try d.nonEmptyText(e.value, "'item'"),
            .field => out.field = (try d.nonEmptyText(e.value, "'field'")).value,
        };
        out.item = item orelse return d.fail(node.pos, "'bitwarden' requires 'item'", .{});
        return out;
    }

    fn keychain(d: *Decoder, node: yaml.Node) Error!SecretSource.Keychain {
        var service_name: ?Text = null;
        var account: ?Text = null;
        const K = enum { service, account };
        for (try d.map(node, "'keychain'")) |e| switch (try d.key(K, e, "'keychain'")) {
            .service => service_name = try d.nonEmptyText(e.value, "'service'"),
            .account => account = try d.nonEmptyText(e.value, "'account'"),
        };
        return .{
            .service = service_name orelse return d.fail(node.pos, "'keychain' requires 'service'", .{}),
            .account = account orelse return d.fail(node.pos, "'keychain' requires 'account'", .{}),
        };
    }

    fn secretToolAttributes(d: *Decoder, node: yaml.Node) Error![]const SecretSource.Attribute {
        const entries = try d.map(node, "'secret-tool'");
        if (entries.len == 0) return d.fail(node.pos, "'secret-tool' needs at least one attribute", .{});
        const out = try d.arena.alloc(SecretSource.Attribute, entries.len);
        for (entries, out) |e, *a| a.* = .{ .name = e.key, .value = try d.nonEmptyText(e.value, "a 'secret-tool' attribute") };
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
            .file => .{ .file = try d.file(te, rest.items) },
            .edit => .{ .edit = try d.edit(te, rest.items) },
            .delete => .{ .delete = try d.delete(te, rest.items) },
            .run => .{ .run = try d.run(te, rest.items) },
            .service => .{ .service = try d.service(te, rest.items) },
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
        return d.byPlatform([]const Text, te.value, "package name", .packages, packageList);
    }

    fn delete(d: *Decoder, te: yaml.Entry, rest: []const yaml.Entry) Error!Delete {
        var out: Delete = .{ .path = try d.nonEmptyText(te.value, "'delete' path") };
        const K = enum { recursive };
        for (rest) |e| switch (try d.fieldKey(K, e, .delete)) {
            .recursive => out.recursive = try d.boolean(e.value, "'recursive'"),
        };
        return out;
    }

    fn command(d: *Decoder, node: yaml.Node, what: []const u8) Error!Command {
        switch (node.value) {
            .scalar => return .{ .shell = try d.nonEmptyText(node, what) },
            .seq => |items| {
                if (items.len == 0) return d.fail(node.pos, "{s} must not be empty", .{what});
                const argv = try d.arena.alloc(Text, items.len);
                for (items, argv) |item, *a| a.* = try d.text(item, what);
                if (argv[0].value.len == 0) return d.fail(argv[0].pos, "{s}: the program name must not be empty", .{what});
                return .{ .argv = argv };
            },
            else => return d.fail(node.pos, "{s} must be a string or a list of strings, found {s}", .{ what, kindName(node) }),
        }
    }

    fn run(d: *Decoder, te: yaml.Entry, rest: []const yaml.Entry) Error!Run {
        var out: Run = .{ .command = try d.command(te.value, "'run' command") };
        const K = enum { cwd, env, creates, skip_if, run_if, stdin, shell };
        for (rest) |e| switch (try d.fieldKey(K, e, .run)) {
            .shell => {
                const t = try d.text(e.value, "'shell'");
                out.shell = std.meta.stringToEnum(Shell, t.value) orelse
                    return d.fail(e.value.pos, "'shell' must be {s}", .{comptime joined(std.meta.fieldNames(Shell))});
            },
            .cwd => out.cwd = try d.nonEmptyText(e.value, "'cwd'"),
            .env => out.env = try d.env(e.value),
            .creates => out.creates = try d.nonEmptyText(e.value, "'creates'"),
            .skip_if => out.skip_if = try d.command(e.value, "'skip_if'"),
            .run_if => out.run_if = try d.command(e.value, "'run_if'"),
            .stdin => out.stdin = try d.text(e.value, "'stdin'"),
        };
        return out;
    }

    fn env(d: *Decoder, node: yaml.Node) Error![]const Run.EnvVar {
        const entries = try d.map(node, "'env'");
        const out = try d.arena.alloc(Run.EnvVar, entries.len);
        for (entries, out) |e, *v| {
            if (!isIdentifier(e.key))
                return d.fail(e.key_pos, "invalid environment variable name '{s}'", .{e.key});
            v.* = .{ .name = e.key, .pos = e.key_pos, .value = try d.text(e.value, "an environment variable value") };
        }
        return out;
    }

    fn service(d: *Decoder, te: yaml.Entry, rest: []const yaml.Entry) Error!Service {
        var out: Service = .{ .name = try d.byPlatform(Text, te.value, "service name", .services, serviceName) };
        const K = enum { state, enabled, scope };
        for (rest) |e| switch (try d.fieldKey(K, e, .service)) {
            .state => {
                const t = try d.text(e.value, "'state'");
                out.state = std.meta.stringToEnum(Service.State, t.value) orelse
                    return d.fail(e.value.pos, "'state' must be running or stopped", .{});
            },
            .enabled => out.enabled = try d.boolean(e.value, "'enabled'"),
            .scope => {
                const t = try d.text(e.value, "'scope'");
                out.scope = std.meta.stringToEnum(Service.Scope, t.value) orelse
                    return d.fail(e.value.pos, "'scope' must be system or user", .{});
            },
        };
        return out;
    }

    fn serviceName(d: *Decoder, node: yaml.Node, what: []const u8) Error!Text {
        const t = try d.nonEmptyText(node, what);
        if (std.mem.findAny(u8, t.value, " \t\n") != null)
            return d.fail(t.pos, "{s} '{s}' contains whitespace", .{ what, t.value });
        return t;
    }

    /// File mode as an octal string: "644", "0644" or "1777".
    fn mode(d: *Decoder, node: yaml.Node) Error!u12 {
        const t = try d.text(node, "'mode'");
        const valid = t.value.len >= 3 and t.value.len <= 4 and for (t.value) |c| {
            if (c < '0' or c > '7') break false;
        } else true;
        if (!valid) return d.fail(node.pos, "'mode' must be an octal string such as \"0644\"", .{});
        return std.fmt.parseInt(u12, t.value, 8) catch unreachable;
    }

    fn file(d: *Decoder, te: yaml.Entry, rest: []const yaml.Entry) Error!File {
        var out: File = .{ .path = try d.nonEmptyText(te.value, "'file' path") };
        var template_pos: ?Pos = null;
        var mode_pos: ?Pos = null;
        const K = enum { type, content, source, target, template, mode, owner, group };
        for (rest) |e| switch (try d.fieldKey(K, e, .file)) {
            .type => {
                const t = try d.text(e.value, "'type'");
                out.type = std.meta.stringToEnum(File.Type, t.value) orelse
                    return d.fail(e.value.pos, "'type' must be file, directory or link", .{});
            },
            .content => out.content = try d.text(e.value, "'content'"),
            .source => out.source = try d.nonEmptyText(e.value, "'source'"),
            .target => out.target = try d.nonEmptyText(e.value, "'target'"),
            .template => {
                out.template = try d.boolean(e.value, "'template'");
                template_pos = e.key_pos;
            },
            .mode => {
                out.mode = try d.mode(e.value);
                mode_pos = e.key_pos;
            },
            .owner => out.owner = try d.nonEmptyText(e.value, "'owner'"),
            .group => out.group = try d.nonEmptyText(e.value, "'group'"),
        };

        if (out.content != null and out.source != null)
            return d.fail(out.source.?.pos, "'content' and 'source' cannot be used together", .{});
        const has_body = out.content != null or out.source != null;
        switch (out.type) {
            .file => if (out.target) |t| return d.fail(t.pos, "'target' is only allowed with 'type: link'", .{}),
            .directory => {
                if (out.content orelse out.source orelse out.target) |t|
                    return d.fail(t.pos, "a directory takes no 'content', 'source' or 'target'", .{});
            },
            .link => {
                if (out.target == null) return d.fail(te.key_pos, "'type: link' requires 'target'", .{});
                if (out.content orelse out.source) |t| return d.fail(t.pos, "a link takes no 'content' or 'source'", .{});
                if (mode_pos) |p| return d.fail(p, "a link takes no 'mode'", .{});
            },
        }
        if (template_pos) |p| if (!has_body) return d.fail(p, "'template' requires 'content' or 'source'", .{});
        return out;
    }

    /// A string that must fit on one line.
    fn singleLine(d: *Decoder, t: Text, what: []const u8) Error!Text {
        if (std.mem.findScalar(u8, t.value, '\n') != null)
            return d.fail(t.pos, "{s} must be a single line", .{what});
        return t;
    }

    fn lineList(d: *Decoder, node: yaml.Node, what: []const u8) Error![]const Text {
        const list = try d.textList(node, what);
        for (list) |t| _ = try d.singleLine(t, what);
        return list;
    }

    fn edit(d: *Decoder, te: yaml.Entry, rest: []const yaml.Entry) Error!Edit {
        var out: Edit = .{ .path = try d.nonEmptyText(te.value, "'edit' path") };
        const K = enum { lines, replace, block, absent };
        for (rest) |e| switch (try d.fieldKey(K, e, .edit)) {
            .lines => out.lines = try d.lineList(e.value, "'lines'"),
            .absent => out.absent = try d.lineList(e.value, "'absent'"),
            .replace => out.replace = try d.replaceList(e.value),
            .block => out.block = try d.block(e.value),
        };
        if (out.lines.len == 0 and out.replace.len == 0 and out.block == null and out.absent.len == 0)
            return d.fail(te.key_pos, "'edit' needs at least one of lines, replace, block or absent", .{});
        for (out.absent) |gone| for (out.lines) |wanted| {
            if (std.mem.eql(u8, gone.value, wanted.value))
                return d.fail(gone.pos, "'{s}' is listed in both 'lines' and 'absent'", .{gone.value});
        };
        return out;
    }

    fn replaceList(d: *Decoder, node: yaml.Node) Error![]const Edit.Replace {
        const items = switch (node.value) {
            .seq => |items| items,
            else => return d.fail(node.pos, "'replace' must be a list, found {s}", .{kindName(node)}),
        };
        const out = try d.arena.alloc(Edit.Replace, items.len);
        for (items, out) |item, *r| {
            var match: ?Text = null;
            var with: ?Text = null;
            const K = enum { match, with };
            for (try d.map(item, "a 'replace' entry")) |e| switch (try d.key(K, e, "'replace' entry")) {
                .match => match = try d.singleLine(try d.nonEmptyText(e.value, "'match'"), "'match'"),
                .with => with = try d.singleLine(try d.text(e.value, "'with'"), "'with'"),
            };
            r.* = .{
                .match = match orelse return d.fail(item.pos, "'replace' entry requires 'match'", .{}),
                .with = with orelse return d.fail(item.pos, "'replace' entry requires 'with'", .{}),
            };
        }
        return out;
    }

    fn block(d: *Decoder, node: yaml.Node) Error!Edit.Block {
        var marker: ?Text = null;
        var content: ?Text = null;
        var out: Edit.Block = .{ .marker = undefined, .content = undefined };
        const K = enum { marker, comment, content, template };
        for (try d.map(node, "'block'")) |e| switch (try d.key(K, e, "'block'")) {
            .marker => marker = try d.singleLine(try d.nonEmptyText(e.value, "'marker'"), "'marker'"),
            .comment => out.comment = (try d.singleLine(try d.nonEmptyText(e.value, "'comment'"), "'comment'")).value,
            .content => content = try d.text(e.value, "'content'"),
            .template => out.template = try d.boolean(e.value, "'template'"),
        };
        out.marker = marker orelse return d.fail(node.pos, "'block' requires 'marker'", .{});
        out.content = content orelse return d.fail(node.pos, "'block' requires 'content'", .{});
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

test "run shell" {
    var t = try expectConfig("actions:\n  - run: Get-Date\n    shell: pwsh\n");
    defer t.deinit();
    try testing.expectEqual(Shell.pwsh, t.config.profiles[0].actions[0].kind.run.shell.?);
    try expectInvalid("actions:\n  - run: x\n    shell: zsh\n", 3, 12, "'shell' must be sh, bash, pwsh, powershell or cmd");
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

test "file actions" {
    var t = try expectConfig(
        \\actions:
        \\  - file: ~/.gitconfig
        \\    template: true
        \\    content: |
        \\      [user]
        \\        email = {{ vars.email }}
        \\    mode: "0644"
        \\    owner: "{{ facts.user }}"
        \\    group: staff
        \\  - file: ~/.config/starship.toml
        \\    source: files/starship.toml
        \\    mode: 600
        \\  - file: ~/.local/share/scripts
        \\    type: directory
        \\    mode: "1777"
        \\  - file: ~/.zshrc
        \\    type: link
        \\    target: ~/dotfiles/zshrc
        \\  - file: ~/.hushlogin
    );
    defer t.deinit();
    const actions = t.config.profiles[0].actions;
    const gitconfig = actions[0].kind.file;
    try testing.expect(gitconfig.template);
    try testing.expectEqualStrings("[user]\n  email = {{ vars.email }}\n", gitconfig.content.?.value);
    try testing.expectEqual(@as(?u12, 0o644), gitconfig.mode);
    try testing.expectEqualStrings("{{ facts.user }}", gitconfig.owner.?.value);
    try testing.expectEqualStrings("staff", gitconfig.group.?.value);

    try testing.expectEqualStrings("files/starship.toml", actions[1].kind.file.source.?.value);
    try testing.expect(!actions[1].kind.file.template);
    try testing.expectEqual(@as(?u12, 0o600), actions[1].kind.file.mode);
    try testing.expectEqual(File.Type.directory, actions[2].kind.file.type);
    try testing.expectEqual(@as(?u12, 0o1777), actions[2].kind.file.mode);
    try testing.expectEqual(File.Type.link, actions[3].kind.file.type);
    try testing.expectEqualStrings("~/dotfiles/zshrc", actions[3].kind.file.target.?.value);
    try testing.expect(actions[4].kind.file.content == null);
}

test "file errors" {
    const p = "actions:\n  - file: x\n";
    try expectInvalid(p ++ "    content: a\n    source: b\n", 4, 13, "'content' and 'source' cannot be used together");
    try expectInvalid(p ++ "    mode: 644x\n", 3, 11, "'mode' must be an octal string such as \"0644\"");
    try expectInvalid(p ++ "    mode: \"0844\"\n", 3, 11, "'mode' must be an octal string such as \"0644\"");
    try expectInvalid(p ++ "    mode: \"12\"\n", 3, 11, "'mode' must be an octal string such as \"0644\"");
    try expectInvalid(p ++ "    type: socket\n", 3, 11, "'type' must be file, directory or link");
    try expectInvalid(p ++ "    target: y\n", 3, 13, "'target' is only allowed with 'type: link'");
    try expectInvalid(p ++ "    type: directory\n    content: y\n", 4, 14, "a directory takes no 'content', 'source' or 'target'");
    try expectInvalid(p ++ "    type: link\n", 2, 5, "'type: link' requires 'target'");
    try expectInvalid(p ++ "    type: link\n    target: y\n    mode: \"0644\"\n", 5, 5, "a link takes no 'mode'");
    try expectInvalid(p ++ "    template: true\n", 3, 5, "'template' requires 'content' or 'source'");
    try expectInvalid(p ++ "    contents: y\n", 3, 5, "unknown key 'contents' in 'file' action (did you mean 'content'?)");
}

test "edit actions" {
    var t = try expectConfig(
        \\actions:
        \\  - edit: /etc/ssh/sshd_config
        \\    lines:
        \\      - "PasswordAuthentication no"
        \\    replace:
        \\      - match: "*PermitRootLogin *"
        \\        with: "PermitRootLogin no"
        \\    block:
        \\      marker: "zprov:ssh-hardening"
        \\      content: |
        \\        ClientAliveInterval 300
        \\    absent: ["UseDNS yes"]
        \\  - edit: ~/.bashrc
        \\    block:
        \\      marker: path
        \\      comment: "//"
        \\      template: true
        \\      content: export PATH={{ env.HOME }}/bin:$PATH
    );
    defer t.deinit();
    const sshd = t.config.profiles[0].actions[0].kind.edit;
    try testing.expectEqualStrings("PasswordAuthentication no", sshd.lines[0].value);
    try testing.expectEqualStrings("*PermitRootLogin *", sshd.replace[0].match.value);
    try testing.expectEqualStrings("PermitRootLogin no", sshd.replace[0].with.value);
    try testing.expectEqualStrings("zprov:ssh-hardening", sshd.block.?.marker.value);
    try testing.expectEqualStrings("#", sshd.block.?.comment);
    try testing.expectEqualStrings("ClientAliveInterval 300\n", sshd.block.?.content.value);
    try testing.expectEqualStrings("UseDNS yes", sshd.absent[0].value);
    const bashrc = t.config.profiles[0].actions[1].kind.edit;
    try testing.expectEqualStrings("//", bashrc.block.?.comment);
    try testing.expect(bashrc.block.?.template);
}

test "edit errors" {
    const p = "actions:\n  - edit: x\n";
    try expectInvalid(p, 2, 5, "'edit' needs at least one of lines, replace, block or absent");
    try expectInvalid(p ++ "    lines: [a, b]\n    absent: [c, b]\n", 4, 17, "'b' is listed in both 'lines' and 'absent'");
    try expectInvalid(p ++ "    lines: [\"a\\nb\"]\n", 3, 13, "'lines' must be a single line");
    try expectInvalid(p ++ "    replace: {match: a, with: b}\n", 3, 14, "'replace' must be a list, found a mapping");
    try expectInvalid(p ++ "    replace:\n      - match: a\n", 4, 9, "'replace' entry requires 'with'");
    try expectInvalid(p ++ "    replace:\n      - with: a\n", 4, 9, "'replace' entry requires 'match'");
    try expectInvalid(p ++ "    replace:\n      - match: a\n        width: b\n", 5, 9, "unknown key 'width' in 'replace' entry (did you mean 'with'?)");
    try expectInvalid(p ++ "    block:\n      content: a\n", 4, 7, "'block' requires 'marker'");
    try expectInvalid(p ++ "    block:\n      marker: m\n", 4, 7, "'block' requires 'content'");
    try expectInvalid(p ++ "    block: text\n", 3, 12, "'block' must be a mapping, found a string");
}

test "run actions" {
    var t = try expectConfig(
        \\actions:
        \\  - run: curl -fsSL https://mise.run | sh
        \\    creates: ~/.local/bin/mise
        \\  - run: mise install
        \\    cwd: ~/
        \\    skip_if: mise ls --missing --quiet
        \\    env:
        \\      GITHUB_TOKEN: "{{ secrets.github_token }}"
        \\      DEBUG: 1
        \\  - run: [defaults, write, com.apple.dock, autohide, -bool, "true"]
        \\    run_if: [test, -f, x]
    );
    defer t.deinit();
    const actions = t.config.profiles[0].actions;
    try testing.expectEqualStrings("curl -fsSL https://mise.run | sh", actions[0].kind.run.command.shell.value);
    try testing.expectEqualStrings("~/.local/bin/mise", actions[0].kind.run.creates.?.value);

    const mise = actions[1].kind.run;
    try testing.expectEqualStrings("~/", mise.cwd.?.value);
    try testing.expectEqualStrings("mise ls --missing --quiet", mise.skip_if.?.shell.value);
    try testing.expectEqualStrings("GITHUB_TOKEN", mise.env[0].name);
    try testing.expectEqualStrings("{{ secrets.github_token }}", mise.env[0].value.value);
    try testing.expectEqualStrings("1", mise.env[1].value.value);

    const argv = actions[2].kind.run.command.argv;
    try testing.expectEqual(@as(usize, 6), argv.len);
    try testing.expectEqualStrings("-bool", argv[4].value);
    try testing.expectEqual(@as(usize, 3), actions[2].kind.run.run_if.?.argv.len);
}

test "run stdin" {
    var t = try expectConfig(
        \\actions:
        \\  - run: gh auth login --with-token
        \\    stdin: "{{ secrets.gh }}"
    );
    defer t.deinit();
    try testing.expectEqualStrings("{{ secrets.gh }}", t.config.profiles[0].actions[0].kind.run.stdin.?.value);
    try expectInvalid("actions:\n  - run: x\n    stdin: [a]\n", 3, 12, "'stdin' must be a string, found a list");
}

test "run errors" {
    try expectInvalid("actions:\n  - run: \"\"\n", 2, 10, "'run' command must not be empty");
    try expectInvalid("actions:\n  - run: []\n", 2, 10, "'run' command must not be empty");
    try expectInvalid("actions:\n  - run: [\"\", x]\n", 2, 11, "'run' command: the program name must not be empty");
    try expectInvalid("actions:\n  - run: {a: b}\n", 2, 10, "'run' command must be a string or a list of strings, found a mapping");
    try expectInvalid("actions:\n  - run: x\n    env: [A]\n", 3, 10, "'env' must be a mapping, found a list");
    try expectInvalid("actions:\n  - run: x\n    env:\n      MY-VAR: 1\n", 4, 7, "invalid environment variable name 'MY-VAR'");
    try expectInvalid("actions:\n  - run: x\n    skipif: y\n", 3, 5, "unknown key 'skipif' in 'run' action (did you mean 'skip_if'?)");
}

test "service actions" {
    var t = try expectConfig(
        \\actions:
        \\  - service:
        \\      linux.systemd: docker
        \\      macos.brew: colima
        \\    state: running
        \\    enabled: true
        \\    scope: system
        \\  - service:
        \\      macos.launchd: com.example.backup
        \\    state: stopped
        \\    scope: user
        \\  - service: sshd
    );
    defer t.deinit();
    const actions = t.config.profiles[0].actions;
    const docker = actions[0].kind.service;
    try testing.expectEqual(@as(usize, 2), docker.name.choices.len);
    try testing.expectEqualStrings("docker", docker.name.choices[0].value.?.value);
    try testing.expectEqual(Service.State.running, docker.state);
    try testing.expectEqual(@as(?bool, true), docker.enabled);
    const backup = actions[1].kind.service;
    try testing.expectEqual(Service.State.stopped, backup.state);
    try testing.expectEqual(Service.Scope.user, backup.scope);
    try testing.expectEqual(@as(?bool, null), backup.enabled);
    try testing.expect(actions[2].kind.service.name.choices[0].selector.isDefault());
}

test "service and selector purpose errors" {
    try expectInvalid("actions:\n  - service: {linux.apt: x}\n", 2, 15, "'linux.apt' selects a package manager; services use systemd, launchd or brew");
    try expectInvalid("actions:\n  - install: {linux.systemd: x}\n", 2, 15, "'linux.systemd' selects a service manager, not a package manager");
    try expectInvalid("actions:\n  - service: x\n    state: started\n", 3, 12, "'state' must be running or stopped");
    try expectInvalid("actions:\n  - service: x\n    scope: global\n", 3, 12, "'scope' must be system or user");
    try expectInvalid("actions:\n  - service: x\n    enabled: on\n", 3, 14, "'enabled' must be true or false");
    try expectInvalid("actions:\n  - service: my service\n", 2, 14, "service name 'my service' contains whitespace");
    try expectInvalid("actions:\n  - service:\n", 2, 5, "missing service name");
}

test "secrets" {
    var t = try expectConfig(
        \\secrets:
        \\  github_token:
        \\    1password: op://Personal/GitHub/token
        \\  npm_token:
        \\    bitwarden: { item: npm, field: token }
        \\  bw_short:
        \\    bitwarden: npm
        \\  work_email:
        \\    keychain: { service: zprov, account: work_email }
        \\  db_pass:
        \\    secret-tool: { service: db, user: me }
        \\  other:
        \\    command: pass show other
        \\  ssh_key:
        \\    macos: { keychain: { service: ssh, account: main } }
        \\    linux.ubuntu: { 1password: op://Personal/SSH/key }
        \\    linux: ~
    );
    defer t.deinit();
    const s = t.config.profiles[0].secrets;
    try testing.expectEqual(@as(usize, 7), s.len);
    try testing.expectEqualStrings("github_token", s[0].name);
    try testing.expectEqualStrings("op://Personal/GitHub/token", s[0].source.choices[0].value.?.onepassword.value);
    try testing.expectEqualStrings("token", s[1].source.choices[0].value.?.bitwarden.field);
    try testing.expectEqualStrings("npm", s[2].source.choices[0].value.?.bitwarden.item.value);
    try testing.expectEqualStrings("password", s[2].source.choices[0].value.?.bitwarden.field);
    try testing.expectEqualStrings("work_email", s[3].source.choices[0].value.?.keychain.account.value);
    try testing.expectEqualStrings("user", s[4].source.choices[0].value.?.secret_tool[1].name);
    try testing.expectEqualStrings("pass show other", s[5].source.choices[0].value.?.command.shell.value);
    const ssh = s[6].source.choices;
    try testing.expectEqual(@as(usize, 3), ssh.len);
    try testing.expectEqualStrings("ssh", ssh[0].value.?.keychain.service.value);
    try testing.expectEqual(@as(u8, 3), ssh[1].selector.specificity());
    try testing.expect(ssh[2].value == null);
}

test "secret errors" {
    const p = "secrets:\n  s:\n";
    try expectInvalid(p ++ "    onepassword: op://x\n", 3, 5, "unknown secret backend 'onepassword' (did you mean '1password'?)");
    try expectInvalid(p ++ "    1password: Personal/x\n", 3, 16, "'1password' expects an op:// reference");
    try expectInvalid(p ++ "    1password: op://x\n    bitwarden: y\n", 3, 5, "a secret source needs exactly one backend (1password, bitwarden, keychain, secret-tool or command)");
    try expectInvalid(p ++ "    keychain: { service: x }\n", 3, 15, "'keychain' requires 'account'");
    try expectInvalid(p ++ "    bitwarden: { field: f }\n", 3, 16, "'bitwarden' requires 'item'");
    try expectInvalid(p ++ "    secret-tool: {}\n", 3, 18, "'secret-tool' needs at least one attribute");
    try expectInvalid(p ++ "    macos.brew: { command: x }\n", 3, 5, "'macos.brew' cannot select a secret; use an os or a distro");
    try expectInvalid(p ++ "    macos: { keychian: {} }\n", 3, 14, "unknown key 'keychian' in secret source (did you mean 'keychain'?)");
    try expectInvalid("secrets:\n  my-secret:\n    command: x\n", 2, 3, "invalid secret name 'my-secret' (use letters, digits and '_', not starting with a digit)");
    try expectInvalid("secrets:\n  s: op://x\n", 2, 6, "a secret must be a mapping, found a string");
}

test "locate offsets inside values" {
    var t = try expectConfig(
        \\actions:
        \\  - file: ~/{{ x }}
        \\    owner: "{{ y }}"
        \\    content: |
        \\      line one
        \\        {{ z }}
    );
    defer t.deinit();
    const f = t.config.profiles[0].actions[0].kind.file;
    // `{{` of each template.
    try testing.expectEqual(Pos{ .line = 2, .col = 13 }, f.path.locate(2));
    try testing.expectEqual(Pos{ .line = 3, .col = 13 }, f.owner.?.locate(0));
    const content = f.content.?;
    const brace = std.mem.find(u8, content.value, "{{").?;
    try testing.expectEqual(Pos{ .line = 6, .col = 9 }, content.locate(brace));
    try testing.expectEqual(Pos{ .line = 5, .col = 7 }, content.locate(0));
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
    try expectInvalid("actions:\n  - id: x\n", 2, 5, "action has no type (expected one of install, uninstall, file, edit, delete, run or service)");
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
        "profile: ",                         "description: ",                      "extends: ",           "vars:\n",            "actions:\n",      "---\n",
        "  - ",                              "    ",                               "install: ",           "uninstall: ",        "delete: ",        "id: ",
        "name: ",                            "platforms: ",                        "when: ",              "sudo: ",             "recursive: ",     "git",
        "[a, b]",                            "{linux.apt: x, default: ~}",         "macos",               "linux.atp",          "true",            "auto",
        "~",                                 "\n",                                 "x: y\n",              "pro",                "a b",             "\"\"",
        "[]",                                "{}",                                 "default",             ": ",                 "  email: e\n",    "file: ",
        "edit: ",                            "content: |\n      x\n",              "mode: ",              "\"0644\"",           "type: ",          "link",
        "directory",                         "target: ",                           "source: ",            "template: ",         "lines: ",         "replace:\n",
        "- match: ",                         "with: ",                             "block:\n",            "marker: ",           "absent: ",        "comment: ",
        "run: ",                             "service: ",                          "cwd: ",               "env:\n      A: b\n", "creates: ",       "skip_if: ",
        "run_if: ",                          "state: ",                            "running",             "enabled: ",          "scope: ",         "user",
        "{linux.systemd: d, macos.brew: c}", "[ls, -l]",                           "secrets:\n",          "  s:\n",             "    1password: ", "op://x",
        "bitwarden: ",                       "keychain: {service: a, account: b}", "secret-tool: {a: b}", "command: ",          "macos: ",         "onepassword: ",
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
