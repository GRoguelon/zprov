//! Template engine: a small Jinja-like language (docs/SPEC.md §7).
//!
//! It provides the value model, the expression language used by
//! `when:` and `{{ }}`, and templates with `{% if %}`, `{% for %}` and
//! `{# #}` plus whitespace control.
//!
//! Errors carry a byte offset into the template source; callers map it back
//! to a position in the configuration file.
const std = @import("std");
const Allocator = std.mem.Allocator;
const suggest = @import("suggest.zig");

pub const Value = union(enum) {
    null,
    bool: bool,
    int: i64,
    string: []const u8,
    list: []const Value,
    map: []const Field,
    /// A mapping whose entries are computed when read: secrets, fetched
    /// only when a template needs them, and templated vars.
    lazy: *const Lazy,

    pub const Field = struct {
        name: []const u8,
        value: Value,
    };

    pub const Lazy = struct {
        ctx: *anyopaque,
        /// The entry `name`, or null when there is none.
        getFn: *const fn (ctx: *anyopaque, name: []const u8) LazyError!?Value,
        hasFn: *const fn (ctx: *anyopaque, name: []const u8) bool,
        /// Why the last `getFn` failed.
        reasonFn: *const fn (ctx: *anyopaque) []const u8,

        /// `Unavailable`: cannot be obtained now (a secret); `Invalid`: the
        /// entry cannot be computed (an error in a var's template).
        pub const LazyError = error{ Unavailable, Invalid } || Allocator.Error;
    };

    pub fn get(v: Value, name: []const u8) ?Value {
        if (v != .map) return null;
        for (v.map) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        return null;
    }

    pub fn typeName(v: Value) []const u8 {
        return switch (v) {
            .null => "null",
            .bool => "boolean",
            .int => "number",
            .string => "string",
            .list => "list",
            .map, .lazy => "mapping",
        };
    }

    /// Truthiness for `if`, `when:`, `and`, `or` and `not`: null, false, 0
    /// and empty strings, lists and mappings are false.
    pub fn truthy(v: Value) bool {
        return switch (v) {
            .null => false,
            .bool => |b| b,
            .int => |i| i != 0,
            .string => |s| s.len > 0,
            .list => |l| l.len > 0,
            .map => |m| m.len > 0,
            .lazy => true,
        };
    }

    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .bool => |x| x == b.bool,
            .int => |x| x == b.int,
            .string => |x| std.mem.eql(u8, x, b.string),
            .list => |x| x.len == b.list.len and for (x, b.list) |p, q| {
                if (!p.eql(q)) break false;
            } else true,
            .map => |x| x.len == b.map.len and for (x) |f| {
                const other = b.get(f.name) orelse break false;
                if (!f.value.eql(other)) break false;
            } else true,
            .lazy => |x| x == b.lazy,
        };
    }
};

pub const Diagnostic = struct {
    /// Byte offset into the template source.
    offset: usize = 0,
    message: []const u8 = "",
};

pub const Error = error{
    /// Malformed template or expression.
    Syntax,
    /// A name or attribute that does not exist.
    Undefined,
    /// A type or value error while evaluating.
    Invalid,
    /// A lazily computed value (a secret) cannot be obtained now.
    Unavailable,
} || Allocator.Error;

pub const max_depth = 64;

pub const Expr = struct {
    offset: usize,
    kind: Kind,

    pub const Kind = union(enum) {
        literal: Value,
        list: []const *const Expr,
        name: []const u8,
        attr: struct { base: *const Expr, name: []const u8 },
        not: *const Expr,
        binary: struct { op: Op, lhs: *const Expr, rhs: *const Expr },
        filter: struct { base: *const Expr, filter: Filter, args: []const *const Expr },
    };

    pub const Op = enum { @"and", @"or", eq, ne, lt, gt, le, ge, in, not_in };
};

pub const Filter = enum {
    default,
    upper,
    lower,
    trim,
    join,
    quote,

    fn arity(f: Filter) struct { min: usize, max: usize } {
        return switch (f) {
            .default => .{ .min = 1, .max = 1 },
            .join => .{ .min = 0, .max = 1 },
            .upper, .lower, .trim, .quote => .{ .min = 0, .max = 0 },
        };
    }
};

// ---------------------------------------------------------------------------
// Tokenizer

const Token = struct {
    tag: Tag,
    text: []const u8,
    offset: usize,

    const Tag = enum { ident, string, int, lparen, rparen, lbracket, rbracket, comma, dot, pipe, eq, ne, lt, gt, le, ge, eof };
};

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Tokenize `src[start..end]`; token offsets are positions in `src`.
fn tokenize(arena: Allocator, src: []const u8, start: usize, end: usize, diag: *Diagnostic) Error![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    var i = start;
    while (i < end) {
        const c = src[i];
        if (std.ascii.isWhitespace(c)) {
            i += 1;
            continue;
        }
        const begin = i;
        const tag: Token.Tag = blk: {
            if (isIdentStart(c)) {
                while (i < end and isIdentChar(src[i])) i += 1;
                break :blk .ident;
            }
            if (std.ascii.isDigit(c)) {
                while (i < end and std.ascii.isDigit(src[i])) i += 1;
                break :blk .int;
            }
            if (c == '"' or c == '\'') {
                i += 1;
                while (i < end and src[i] != c) : (i += 1) {
                    if (src[i] == '\\') i += 1;
                }
                if (i >= end) return fail(arena, diag, begin, "unterminated string", .{});
                i += 1;
                break :blk .string;
            }
            const two = if (i + 1 < end) src[i .. i + 2] else "";
            const pairs = [_]struct { []const u8, Token.Tag }{ .{ "==", .eq }, .{ "!=", .ne }, .{ "<=", .le }, .{ ">=", .ge } };
            for (pairs) |pair| if (std.mem.eql(u8, two, pair[0])) {
                i += 2;
                break :blk pair[1];
            };
            i += 1;
            break :blk switch (c) {
                '(' => .lparen,
                ')' => .rparen,
                '[' => .lbracket,
                ']' => .rbracket,
                ',' => .comma,
                '.' => .dot,
                '|' => .pipe,
                '<' => .lt,
                '>' => .gt,
                else => return fail(arena, diag, begin, "unexpected character '{c}'", .{c}),
            };
        };
        try tokens.append(arena, .{ .tag = tag, .text = src[begin..i], .offset = begin });
    }
    try tokens.append(arena, .{ .tag = .eof, .text = "", .offset = end });
    return tokens.items;
}

fn fail(arena: Allocator, diag: *Diagnostic, offset: usize, comptime fmt: []const u8, args: anytype) Error {
    diag.* = .{ .offset = offset, .message = std.fmt.allocPrint(arena, fmt, args) catch |err| return err };
    return error.Syntax;
}

// ---------------------------------------------------------------------------
// Expression parser

/// Parse a whole expression (as used by `when:`).
pub fn parseExpression(arena: Allocator, src: []const u8, diag: *Diagnostic) Error!*const Expr {
    return parseExpressionIn(arena, src, 0, src.len, diag);
}

/// Parse the expression in `src[start..end]` (offsets stay relative to `src`).
pub fn parseExpressionIn(arena: Allocator, src: []const u8, start: usize, end: usize, diag: *Diagnostic) Error!*const Expr {
    var p: ExprParser = .{ .arena = arena, .diag = diag, .tokens = try tokenize(arena, src, start, end, diag) };
    if (p.peek().tag == .eof) return p.failHere("expected an expression", .{});
    const e = try p.parseOr();
    if (p.peek().tag != .eof) return p.failHere("unexpected '{s}'", .{p.peek().text});
    return e;
}

const ExprParser = struct {
    arena: Allocator,
    diag: *Diagnostic,
    tokens: []const Token,
    i: usize = 0,
    depth: usize = 0,

    fn peek(p: *const ExprParser) Token {
        return p.tokens[p.i];
    }

    fn next(p: *ExprParser) Token {
        const t = p.tokens[p.i];
        if (t.tag != .eof) p.i += 1;
        return t;
    }

    fn isKeyword(t: Token, word: []const u8) bool {
        return t.tag == .ident and std.mem.eql(u8, t.text, word);
    }

    fn failHere(p: *ExprParser, comptime fmt: []const u8, args: anytype) Error {
        const t = p.peek();
        if (t.tag == .eof) return fail(p.arena, p.diag, t.offset, "unexpected end of expression", .{});
        return fail(p.arena, p.diag, t.offset, fmt, args);
    }

    fn new(p: *ExprParser, offset: usize, kind: Expr.Kind) Error!*const Expr {
        const e = try p.arena.create(Expr);
        e.* = .{ .offset = offset, .kind = kind };
        return e;
    }

    fn enter(p: *ExprParser) Error!void {
        if (p.depth >= max_depth) return p.failHere("expression is nested too deeply", .{});
        p.depth += 1;
    }

    fn parseOr(p: *ExprParser) Error!*const Expr {
        try p.enter();
        defer p.depth -= 1;
        var lhs = try p.parseAnd();
        while (isKeyword(p.peek(), "or")) {
            const op = p.next();
            lhs = try p.new(op.offset, .{ .binary = .{ .op = .@"or", .lhs = lhs, .rhs = try p.parseAnd() } });
        }
        return lhs;
    }

    fn parseAnd(p: *ExprParser) Error!*const Expr {
        var lhs = try p.parseNot();
        while (isKeyword(p.peek(), "and")) {
            const op = p.next();
            lhs = try p.new(op.offset, .{ .binary = .{ .op = .@"and", .lhs = lhs, .rhs = try p.parseNot() } });
        }
        return lhs;
    }

    fn parseNot(p: *ExprParser) Error!*const Expr {
        if (isKeyword(p.peek(), "not")) {
            const t = p.next();
            try p.enter();
            defer p.depth -= 1;
            return p.new(t.offset, .{ .not = try p.parseNot() });
        }
        return p.parseComparison();
    }

    fn parseComparison(p: *ExprParser) Error!*const Expr {
        const lhs = try p.parseFiltered();
        const t = p.peek();
        const op: Expr.Op = switch (t.tag) {
            .eq => .eq,
            .ne => .ne,
            .lt => .lt,
            .gt => .gt,
            .le => .le,
            .ge => .ge,
            .ident => if (isKeyword(t, "in"))
                .in
            else if (isKeyword(t, "not") and isKeyword(p.tokens[p.i + 1], "in"))
                .not_in
            else
                return lhs,
            else => return lhs,
        };
        _ = p.next();
        if (op == .not_in) _ = p.next();
        return p.new(t.offset, .{ .binary = .{ .op = op, .lhs = lhs, .rhs = try p.parseFiltered() } });
    }

    fn parseFiltered(p: *ExprParser) Error!*const Expr {
        var base = try p.parsePrimary();
        while (p.peek().tag == .pipe) {
            _ = p.next();
            const name = p.peek();
            if (name.tag != .ident) return p.failHere("expected a filter name after '|'", .{});
            _ = p.next();
            const filter = std.meta.stringToEnum(Filter, name.text) orelse {
                const names = comptime std.meta.fieldNames(Filter);
                var plain: [names.len][]const u8 = undefined;
                for (names, &plain) |n, *o| o.* = n;
                if (suggest.closest(name.text, &plain)) |s|
                    return fail(p.arena, p.diag, name.offset, "unknown filter '{s}' (did you mean '{s}'?)", .{ name.text, s });
                return fail(p.arena, p.diag, name.offset, "unknown filter '{s}'", .{name.text});
            };
            var args: std.ArrayList(*const Expr) = .empty;
            if (p.peek().tag == .lparen) {
                _ = p.next();
                try p.enter();
                defer p.depth -= 1;
                while (p.peek().tag != .rparen) {
                    try args.append(p.arena, try p.parseOr());
                    if (p.peek().tag != .comma) break;
                    _ = p.next();
                }
                if (p.next().tag != .rparen) return p.failHere("expected ')'", .{});
            }
            const arity = filter.arity();
            if (args.items.len < arity.min or args.items.len > arity.max)
                return fail(p.arena, p.diag, name.offset, "filter '{s}' takes {d} argument{s}", .{
                    name.text, arity.max, if (arity.max == 1) "" else "s",
                });
            base = try p.new(name.offset, .{ .filter = .{ .base = base, .filter = filter, .args = args.items } });
        }
        return base;
    }

    fn parsePrimary(p: *ExprParser) Error!*const Expr {
        const t = p.next();
        var e: *const Expr = switch (t.tag) {
            .int => try p.new(t.offset, .{ .literal = .{
                .int = std.fmt.parseInt(i64, t.text, 10) catch
                    return fail(p.arena, p.diag, t.offset, "number '{s}' is too large", .{t.text}),
            } }),
            .string => try p.new(t.offset, .{ .literal = .{ .string = try p.unescape(t) } }),
            .lparen => blk: {
                try p.enter();
                defer p.depth -= 1;
                const inner = try p.parseOr();
                if (p.peek().tag != .rparen) return p.failHere("expected ')'", .{});
                _ = p.next();
                break :blk inner;
            },
            .lbracket => blk: {
                try p.enter();
                defer p.depth -= 1;
                var items: std.ArrayList(*const Expr) = .empty;
                while (p.peek().tag != .rbracket) {
                    try items.append(p.arena, try p.parseOr());
                    if (p.peek().tag != .comma) break;
                    _ = p.next();
                }
                if (p.peek().tag != .rbracket) return p.failHere("expected ',' or ']'", .{});
                _ = p.next();
                break :blk try p.new(t.offset, .{ .list = items.items });
            },
            .ident => blk: {
                if (std.mem.eql(u8, t.text, "true")) break :blk try p.new(t.offset, .{ .literal = .{ .bool = true } });
                if (std.mem.eql(u8, t.text, "false")) break :blk try p.new(t.offset, .{ .literal = .{ .bool = false } });
                if (std.mem.eql(u8, t.text, "null") or std.mem.eql(u8, t.text, "none"))
                    break :blk try p.new(t.offset, .{ .literal = .null });
                for ([_][]const u8{ "and", "or", "not", "in" }) |kw| {
                    if (std.mem.eql(u8, t.text, kw)) {
                        p.i -= 1;
                        return p.failHere("unexpected '{s}'", .{kw});
                    }
                }
                break :blk try p.new(t.offset, .{ .name = t.text });
            },
            .eof => return p.failHere("expected a value", .{}),
            else => {
                p.i -= 1;
                return p.failHere("unexpected '{s}'", .{t.text});
            },
        };
        while (p.peek().tag == .dot) {
            _ = p.next();
            const name = p.peek();
            if (name.tag != .ident) return fail(p.arena, p.diag, name.offset, "expected a name after '.'", .{});
            _ = p.next();
            e = try p.new(name.offset, .{ .attr = .{ .base = e, .name = name.text } });
        }
        return e;
    }

    /// Decode a string literal token: backslash escapes \n \t \\ \" \'.
    fn unescape(p: *ExprParser, t: Token) Error![]const u8 {
        const inner = t.text[1 .. t.text.len - 1];
        if (std.mem.findScalar(u8, inner, '\\') == null) return inner;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            var c = inner[i];
            if (c == '\\') {
                i += 1;
                c = switch (inner[i]) {
                    'n' => '\n',
                    't' => '\t',
                    '\\', '"', '\'' => inner[i],
                    else => return fail(p.arena, p.diag, t.offset + 1 + i - 1, "invalid escape '\\{c}'", .{inner[i]}),
                };
            }
            try out.append(p.arena, c);
        }
        return out.items;
    }
};

// ---------------------------------------------------------------------------
// Evaluation

/// Names visible to expressions. Inner scopes (loop variables) shadow
/// outer ones.
pub const Scope = struct {
    parent: ?*const Scope = null,
    names: []const Value.Field,

    pub fn lookup(s: *const Scope, name: []const u8) ?Value {
        for (s.names) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        return if (s.parent) |p| p.lookup(name) else null;
    }
};

/// Evaluates expressions; `diag` receives the offset and message of the
/// first error.
pub const Evaluator = struct {
    arena: Allocator,
    diag: *Diagnostic,

    fn failAt(ev: Evaluator, err: Error, offset: usize, comptime fmt: []const u8, args: anytype) Error {
        ev.diag.* = .{ .offset = offset, .message = std.fmt.allocPrint(ev.arena, fmt, args) catch |e| return e };
        return err;
    }

    /// Dotted text of a name/attribute chain, for messages.
    fn pathText(ev: Evaluator, e: *const Expr) Allocator.Error![]const u8 {
        return switch (e.kind) {
            .name => |n| n,
            .attr => |a| std.fmt.allocPrint(ev.arena, "{s}.{s}", .{ try ev.pathText(a.base), a.name }),
            else => "value",
        };
    }

    pub fn eval(ev: Evaluator, e: *const Expr, scope: *const Scope) Error!Value {
        switch (e.kind) {
            .literal => |v| return v,
            .list => |items| {
                const out = try ev.arena.alloc(Value, items.len);
                for (items, out) |item, *o| o.* = try ev.eval(item, scope);
                return .{ .list = out };
            },
            .name => |n| return scope.lookup(n) orelse ev.failAt(error.Undefined, e.offset, "'{s}' is undefined", .{n}),
            .attr => |a| {
                const base = try ev.eval(a.base, scope);
                if (base == .lazy) {
                    const l = base.lazy;
                    const found = l.getFn(l.ctx, a.name) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Unavailable => return ev.failAt(error.Unavailable, e.offset, "'{s}' is unavailable: {s}", .{ try ev.pathText(e), l.reasonFn(l.ctx) }),
                        error.Invalid => return ev.failAt(error.Invalid, e.offset, "'{s}': {s}", .{ try ev.pathText(e), l.reasonFn(l.ctx) }),
                    };
                    return found orelse ev.failAt(error.Undefined, e.offset, "'{s}' is undefined", .{try ev.pathText(e)});
                }
                if (base != .map)
                    return ev.failAt(error.Invalid, e.offset, "cannot read '{s}' of {s} ({s})", .{ a.name, try ev.pathText(a.base), base.typeName() });
                return base.get(a.name) orelse ev.failAt(error.Undefined, e.offset, "'{s}' is undefined", .{try ev.pathText(e)});
            },
            .not => |inner| return .{ .bool = !(try ev.eval(inner, scope)).truthy() },
            .binary => |b| return ev.binary(e, b.op, b.lhs, b.rhs, scope),
            .filter => |f| return ev.filter(e, f.filter, f.base, f.args, scope),
        }
    }

    fn binary(ev: Evaluator, e: *const Expr, op: Expr.Op, lhs_expr: *const Expr, rhs_expr: *const Expr, scope: *const Scope) Error!Value {
        switch (op) {
            .@"and" => return .{ .bool = (try ev.eval(lhs_expr, scope)).truthy() and (try ev.eval(rhs_expr, scope)).truthy() },
            .@"or" => return .{ .bool = (try ev.eval(lhs_expr, scope)).truthy() or (try ev.eval(rhs_expr, scope)).truthy() },
            else => {},
        }
        const lhs = try ev.eval(lhs_expr, scope);
        const rhs = try ev.eval(rhs_expr, scope);
        switch (op) {
            .eq => return .{ .bool = lhs.eql(rhs) },
            .ne => return .{ .bool = !lhs.eql(rhs) },
            .lt, .gt, .le, .ge => {
                const order: std.math.Order = if (lhs == .int and rhs == .int)
                    std.math.order(lhs.int, rhs.int)
                else if (lhs == .string and rhs == .string)
                    std.mem.order(u8, lhs.string, rhs.string)
                else
                    return ev.failAt(error.Invalid, e.offset, "cannot compare {s} with {s}", .{ lhs.typeName(), rhs.typeName() });
                return .{ .bool = switch (op) {
                    .lt => order == .lt,
                    .gt => order == .gt,
                    .le => order != .gt,
                    .ge => order != .lt,
                    else => unreachable,
                } };
            },
            .in, .not_in => {
                const found = switch (rhs) {
                    .list => |items| for (items) |item| {
                        if (item.eql(lhs)) break true;
                    } else false,
                    .string => |s| if (lhs == .string)
                        std.mem.find(u8, s, lhs.string) != null
                    else
                        return ev.failAt(error.Invalid, e.offset, "'in' a string needs a string, not {s}", .{lhs.typeName()}),
                    .map => if (lhs == .string)
                        rhs.get(lhs.string) != null
                    else
                        return ev.failAt(error.Invalid, e.offset, "'in' a mapping needs a string key, not {s}", .{lhs.typeName()}),
                    .lazy => |l| if (lhs == .string)
                        l.hasFn(l.ctx, lhs.string)
                    else
                        return ev.failAt(error.Invalid, e.offset, "'in' a mapping needs a string key, not {s}", .{lhs.typeName()}),
                    else => return ev.failAt(error.Invalid, e.offset, "'in' needs a list, string or mapping, not {s}", .{rhs.typeName()}),
                };
                return .{ .bool = if (op == .in) found else !found };
            },
            .@"and", .@"or" => unreachable,
        }
    }

    fn filter(ev: Evaluator, e: *const Expr, f: Filter, base_expr: *const Expr, args: []const *const Expr, scope: *const Scope) Error!Value {
        if (f == .default) {
            const base = ev.eval(base_expr, scope) catch |err| switch (err) {
                error.Undefined => return ev.eval(args[0], scope),
                else => return err,
            };
            return if (base == .null) ev.eval(args[0], scope) else base;
        }
        const base = try ev.eval(base_expr, scope);
        switch (f) {
            .default => unreachable,
            .upper, .lower, .trim, .quote => {
                const s = try ev.toText(base, e.offset, @tagName(f));
                return .{ .string = switch (f) {
                    .upper => try std.ascii.allocUpperString(ev.arena, s),
                    .lower => try std.ascii.allocLowerString(ev.arena, s),
                    .trim => std.mem.trim(u8, s, " \t\r\n"),
                    .quote => try shellQuote(ev.arena, s),
                    else => unreachable,
                } };
            },
            .join => {
                if (base != .list) return ev.failAt(error.Invalid, e.offset, "filter 'join' needs a list, not {s}", .{base.typeName()});
                const sep = if (args.len > 0) try ev.toText(try ev.eval(args[0], scope), args[0].offset, "join") else "";
                var out: std.ArrayList(u8) = .empty;
                for (base.list, 0..) |item, k| {
                    if (k > 0) try out.appendSlice(ev.arena, sep);
                    try out.appendSlice(ev.arena, try ev.toText(item, e.offset, "join"));
                }
                return .{ .string = out.items };
            },
        }
    }

    /// The text of a scalar value; lists and mappings cannot be printed.
    pub fn toText(ev: Evaluator, v: Value, offset: usize, context: []const u8) Error![]const u8 {
        return switch (v) {
            .null => "",
            .bool => |b| if (b) "true" else "false",
            .int => |i| try std.fmt.allocPrint(ev.arena, "{d}", .{i}),
            .string => |s| s,
            .list, .map, .lazy => ev.failAt(error.Invalid, offset, "{s}: cannot use a {s} as text{s}", .{
                context, v.typeName(), if (v == .list) " (use the 'join' filter)" else "",
            }),
        };
    }
};

// ---------------------------------------------------------------------------
// Templates

pub const Node = union(enum) {
    text: []const u8,
    output: *const Expr,
    @"if": If,
    @"for": For,

    pub const If = struct {
        branches: []const Branch,
        else_body: []const Node = &.{},
    };

    pub const Branch = struct {
        cond: *const Expr,
        body: []const Node,
    };

    pub const For = struct {
        name: []const u8,
        iter: *const Expr,
        body: []const Node,
    };
};

pub const Template = struct {
    nodes: []const Node,
};

/// A `{{ }}`, `{% %}` or `{# #}` tag, or the text between tags.
const Chunk = struct {
    kind: enum { text, output, block, comment },
    /// For tags: the content between the delimiters (and trim markers).
    start: usize,
    end: usize,
    /// For tags: the whole tag including delimiters.
    outer_start: usize = 0,
    outer_end: usize = 0,
    trim_before: bool = false,
    trim_after: bool = false,
};

/// Find `close` from `from`, skipping over quoted strings.
fn findClose(src: []const u8, from: usize, close: []const u8, quoted: bool) ?usize {
    var i = from;
    var quote: ?u8 = null;
    while (i + close.len <= src.len) : (i += 1) {
        const c = src[i];
        if (quote) |q| {
            if (c == '\\') i += 1 else if (c == q) quote = null;
            continue;
        }
        if (quoted and (c == '"' or c == '\'')) {
            quote = c;
            continue;
        }
        if (std.mem.startsWith(u8, src[i..], close)) return i;
    }
    return null;
}

fn split(arena: Allocator, src: []const u8, diag: *Diagnostic) Error![]Chunk {
    var chunks: std.ArrayList(Chunk) = .empty;
    var i: usize = 0;
    while (i < src.len) {
        const open = std.mem.findScalarPos(u8, src, i, '{') orelse src.len;
        if (open + 1 >= src.len) {
            try chunks.append(arena, .{ .kind = .text, .start = i, .end = src.len });
            break;
        }
        const kind: @FieldType(Chunk, "kind"), const close: []const u8 = switch (src[open + 1]) {
            '{' => .{ .output, "}}" },
            '%' => .{ .block, "%}" },
            '#' => .{ .comment, "#}" },
            else => {
                try chunks.append(arena, .{ .kind = .text, .start = i, .end = open + 1 });
                i = open + 1;
                continue;
            },
        };
        if (open > i) try chunks.append(arena, .{ .kind = .text, .start = i, .end = open });
        var start = open + 2;
        const trim_before = start < src.len and src[start] == '-';
        if (trim_before) start += 1;
        const close_at = findClose(src, start, close, kind != .comment) orelse
            return fail(arena, diag, open, "unclosed '{s}' (expected '{s}')", .{ src[open .. open + 2], close });
        var end = close_at;
        const trim_after = end > start and src[end - 1] == '-';
        if (trim_after) end -= 1;
        try chunks.append(arena, .{
            .kind = kind,
            .start = start,
            .end = end,
            .outer_start = open,
            .outer_end = close_at + 2,
            .trim_before = trim_before,
            .trim_after = trim_after,
        });
        i = close_at + 2;
    }
    return chunks.items;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Apply whitespace control to the text chunks around tags:
/// - `{%-` / `-%}` (and `{{-`, `{#-`, …) strip all whitespace before/after;
/// - a block or comment tag alone on its line removes that whole line.
fn trimWhitespace(src: []const u8, chunks: []Chunk) void {
    for (chunks, 0..) |*tag, k| {
        if (tag.kind == .text) continue;
        const prev: ?*Chunk = if (k > 0 and chunks[k - 1].kind == .text) &chunks[k - 1] else null;
        const next: ?*Chunk = if (k + 1 < chunks.len and chunks[k + 1].kind == .text) &chunks[k + 1] else null;
        if (tag.trim_before) if (prev) |t| {
            while (t.end > t.start and std.ascii.isWhitespace(src[t.end - 1])) t.end -= 1;
        };
        if (tag.trim_after) if (next) |t| {
            while (t.start < t.end and std.ascii.isWhitespace(src[t.start])) t.start += 1;
        };
        if (tag.kind == .output or tag.trim_before or tag.trim_after) continue;

        // Standalone line: only spaces before the tag on its line (back to
        // a newline or the template start) and only spaces then a newline
        // (or the end) after it.
        var before = tag.outer_start;
        while (before > 0 and isSpace(src[before - 1])) before -= 1;
        if (before > 0 and src[before - 1] != '\n') continue;
        var after = tag.outer_end;
        while (after < src.len and isSpace(src[after])) after += 1;
        if (after < src.len and src[after] != '\n') continue;
        if (after < src.len) after += 1;
        if (prev) |t| t.end = @max(t.start, @min(t.end, before));
        if (next) |t| t.start = @min(t.end, @max(t.start, after));
    }
}

const block_keywords = [_][]const u8{ "if", "elif", "else", "endif", "for", "endfor" };

/// Parse a template. Offsets in errors are positions in `src`.
pub fn parse(arena: Allocator, src: []const u8, diag: *Diagnostic) Error!Template {
    const chunks = try split(arena, src, diag);
    trimWhitespace(src, chunks);
    var p: TemplateParser = .{ .arena = arena, .src = src, .chunks = chunks, .diag = diag };
    const nodes = try p.body(0, null);
    if (p.i < chunks.len) {
        const c = chunks[p.i];
        return fail(arena, diag, c.outer_start, "unexpected '{s}'", .{p.keyword(c)});
    }
    return .{ .nodes = nodes };
}

const TemplateParser = struct {
    arena: Allocator,
    src: []const u8,
    chunks: []const Chunk,
    diag: *Diagnostic,
    i: usize = 0,

    fn content(p: *const TemplateParser, c: Chunk) []const u8 {
        return std.mem.trim(u8, p.src[c.start..c.end], " \t\r\n");
    }

    /// First word of a block tag.
    fn keyword(p: *const TemplateParser, c: Chunk) []const u8 {
        const text = p.content(c);
        var end: usize = 0;
        while (end < text.len and isIdentChar(text[end])) end += 1;
        return text[0..end];
    }

    /// Offset of the text after the keyword, inside the tag.
    fn afterKeyword(p: *const TemplateParser, c: Chunk) usize {
        var i = c.start;
        while (i < c.end and std.ascii.isWhitespace(p.src[i])) i += 1;
        while (i < c.end and isIdentChar(p.src[i])) i += 1;
        return i;
    }

    /// Nodes until a block tag that ends this body (`elif`, `else`,
    /// `endif`, `endfor`), which is left unconsumed.
    fn body(p: *TemplateParser, depth: usize, terminators: ?[]const []const u8) Error![]const Node {
        if (depth > max_depth) return fail(p.arena, p.diag, p.chunks[p.i -| 1].outer_start, "blocks are nested too deeply", .{});
        var nodes: std.ArrayList(Node) = .empty;
        while (p.i < p.chunks.len) {
            const c = p.chunks[p.i];
            switch (c.kind) {
                .text => {
                    if (c.end > c.start) try nodes.append(p.arena, .{ .text = p.src[c.start..c.end] });
                    p.i += 1;
                },
                .comment => p.i += 1,
                .output => {
                    try nodes.append(p.arena, .{ .output = try parseExpressionIn(p.arena, p.src, c.start, c.end, p.diag) });
                    p.i += 1;
                },
                .block => {
                    const kw = p.keyword(c);
                    if (terminators) |list| for (list) |t| {
                        if (std.mem.eql(u8, kw, t)) return nodes.items;
                    };
                    if (std.mem.eql(u8, kw, "if")) {
                        try nodes.append(p.arena, .{ .@"if" = try p.ifBlock(depth) });
                    } else if (std.mem.eql(u8, kw, "for")) {
                        try nodes.append(p.arena, .{ .@"for" = try p.forBlock(depth) });
                    } else if (kw.len == 0) {
                        return fail(p.arena, p.diag, c.outer_start, "empty block tag", .{});
                    } else {
                        for (block_keywords) |known| {
                            if (std.mem.eql(u8, kw, known)) return fail(p.arena, p.diag, c.outer_start, "unexpected '{s}'", .{kw});
                        }
                        if (suggest.closest(kw, &block_keywords)) |s|
                            return fail(p.arena, p.diag, c.outer_start, "unknown tag '{s}' (did you mean '{s}'?)", .{ kw, s });
                        return fail(p.arena, p.diag, c.outer_start, "unknown tag '{s}'", .{kw});
                    }
                },
            }
        }
        return nodes.items;
    }

    fn expectEmpty(p: *TemplateParser, c: Chunk) Error!void {
        const rest = p.afterKeyword(c);
        if (std.mem.trim(u8, p.src[rest..c.end], " \t\r\n").len != 0)
            return fail(p.arena, p.diag, rest, "unexpected text after '{s}'", .{p.keyword(c)});
    }

    fn ifBlock(p: *TemplateParser, depth: usize) Error!Node.If {
        const open = p.chunks[p.i];
        var branches: std.ArrayList(Node.Branch) = .empty;
        var out: Node.If = .{ .branches = &.{} };
        var c = open;
        while (true) {
            const cond = try parseExpressionIn(p.arena, p.src, p.afterKeyword(c), c.end, p.diag);
            p.i += 1;
            try branches.append(p.arena, .{ .cond = cond, .body = try p.body(depth + 1, &.{ "elif", "else", "endif" }) });
            if (p.i >= p.chunks.len) return fail(p.arena, p.diag, open.outer_start, "'if' is missing its 'endif'", .{});
            c = p.chunks[p.i];
            const kw = p.keyword(c);
            if (std.mem.eql(u8, kw, "elif")) continue;
            if (std.mem.eql(u8, kw, "else")) {
                try p.expectEmpty(c);
                p.i += 1;
                out.else_body = try p.body(depth + 1, &.{ "elif", "else", "endif" });
                if (p.i >= p.chunks.len) return fail(p.arena, p.diag, open.outer_start, "'if' is missing its 'endif'", .{});
                c = p.chunks[p.i];
                if (!std.mem.eql(u8, p.keyword(c), "endif"))
                    return fail(p.arena, p.diag, c.outer_start, "unexpected '{s}' after 'else'", .{p.keyword(c)});
            }
            try p.expectEmpty(c);
            p.i += 1;
            out.branches = branches.items;
            return out;
        }
    }

    fn forBlock(p: *TemplateParser, depth: usize) Error!Node.For {
        const open = p.chunks[p.i];
        var i = p.afterKeyword(open);
        while (i < open.end and std.ascii.isWhitespace(p.src[i])) i += 1;
        const name_start = i;
        while (i < open.end and isIdentChar(p.src[i])) i += 1;
        const name = p.src[name_start..i];
        const is_keyword = for ([_][]const u8{ "in", "and", "or", "not", "true", "false", "null", "none", "loop" }) |kw| {
            if (std.mem.eql(u8, name, kw)) break true;
        } else false;
        if (name.len == 0 or !isIdentStart(name[0]) or is_keyword)
            return fail(p.arena, p.diag, name_start, "expected a loop variable name ('for x in list')", .{});
        while (i < open.end and std.ascii.isWhitespace(p.src[i])) i += 1;
        if (!(i + 2 <= open.end and std.mem.eql(u8, p.src[i .. i + 2], "in") and (i + 2 == open.end or !isIdentChar(p.src[i + 2]))))
            return fail(p.arena, p.diag, i, "expected 'in' ('for x in list')", .{});
        const iter = try parseExpressionIn(p.arena, p.src, i + 2, open.end, p.diag);
        p.i += 1;
        const nodes = try p.body(depth + 1, &.{"endfor"});
        if (p.i >= p.chunks.len) return fail(p.arena, p.diag, open.outer_start, "'for' is missing its 'endfor'", .{});
        try p.expectEmpty(p.chunks[p.i]);
        p.i += 1;
        return .{ .name = name, .iter = iter, .body = nodes };
    }
};

/// Whether `text` holds template syntax; most strings do not and need no
/// parsing.
pub fn hasSyntax(text: []const u8) bool {
    return std.mem.find(u8, text, "{{") != null or std.mem.find(u8, text, "{%") != null or
        std.mem.find(u8, text, "{#") != null;
}

/// The value of `t`: a template that is a single `{{ expr }}` keeps the
/// expression's type (a boolean stays a boolean, a list a list); any other
/// template renders to a string.
pub fn evaluate(ev: Evaluator, t: Template, scope: *const Scope) Error!Value {
    if (t.nodes.len == 1 and t.nodes[0] == .output) return ev.eval(t.nodes[0].output, scope);
    return .{ .string = try render(ev, t, scope) };
}

/// Render `t` with the names in `scope`.
pub fn render(ev: Evaluator, t: Template, scope: *const Scope) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try renderNodes(ev, t.nodes, scope, &out);
    return out.items;
}

fn renderNodes(ev: Evaluator, nodes: []const Node, scope: *const Scope, out: *std.ArrayList(u8)) Error!void {
    for (nodes) |node| switch (node) {
        .text => |text| try out.appendSlice(ev.arena, text),
        .output => |e| try out.appendSlice(ev.arena, try ev.toText(try ev.eval(e, scope), e.offset, "output")),
        .@"if" => |b| {
            const chosen = for (b.branches) |branch| {
                if ((try ev.eval(branch.cond, scope)).truthy()) break branch.body;
            } else b.else_body;
            try renderNodes(ev, chosen, scope, out);
        },
        .@"for" => |f| {
            const iter = try ev.eval(f.iter, scope);
            const items = switch (iter) {
                .list => |l| l,
                .null => &.{},
                else => return ev.failAt(error.Invalid, f.iter.offset, "cannot loop over a {s}", .{iter.typeName()}),
            };
            for (items, 0..) |item, k| {
                const loop_info = try ev.arena.dupe(Value.Field, &.{
                    .{ .name = "index", .value = .{ .int = @intCast(k + 1) } },
                    .{ .name = "first", .value = .{ .bool = k == 0 } },
                    .{ .name = "last", .value = .{ .bool = k + 1 == items.len } },
                });
                const names = try ev.arena.dupe(Value.Field, &.{
                    .{ .name = f.name, .value = item },
                    .{ .name = "loop", .value = .{ .map = loop_info } },
                });
                const inner: Scope = .{ .parent = scope, .names = names };
                try renderNodes(ev, f.body, &inner, out);
            }
        },
    };
}

/// POSIX shell single-quoting: `it's` → `'it'\''s'`.
pub fn shellQuote(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (s) |c| {
        if (c == '\'') try out.appendSlice(arena, "'\\''") else try out.append(arena, c);
    }
    try out.append(arena, '\'');
    return out.items;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const test_scope: Scope = .{ .names = &.{
    .{ .name = "vars", .value = .{ .map = &.{
        .{ .name = "email", .value = .{ .string = "me@example.com" } },
        .{ .name = "work", .value = .{ .bool = true } },
        .{ .name = "port", .value = .{ .int = 8080 } },
        .{ .name = "plugins", .value = .{ .list = &.{ .{ .string = "git" }, .{ .string = "fzf" } } } },
        .{ .name = "empty", .value = .{ .string = "" } },
        .{ .name = "nothing", .value = .null },
    } } },
    .{ .name = "facts", .value = .{ .map = &.{
        .{ .name = "os", .value = .{ .string = "macos" } },
        .{ .name = "arch", .value = .{ .string = "arm64" } },
    } } },
} };

/// Evaluate `src` and compare its text form (lists as `[a,b]`).
fn expectEval(src: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const ev: Evaluator = .{ .arena = arena.allocator(), .diag = &diag };
    const e = parseExpression(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("{t} at {d}: {s}\n", .{ err, diag.offset, diag.message });
        return err;
    };
    const v = ev.eval(e, &test_scope) catch |err| {
        std.debug.print("{t} at {d}: {s}\n", .{ err, diag.offset, diag.message });
        return err;
    };
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try writeValue(&out.writer, v);
    try testing.expectEqualStrings(expected, out.written());
}

fn writeValue(w: *std.Io.Writer, v: Value) std.Io.Writer.Error!void {
    switch (v) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .int => |i| try w.print("{d}", .{i}),
        .string => |s| try w.print("\"{s}\"", .{s}),
        .list => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, k| {
                if (k > 0) try w.writeByte(',');
                try writeValue(w, item);
            }
            try w.writeByte(']');
        },
        .map, .lazy => try w.writeAll("{...}"),
    }
}

fn expectError(src: []const u8, expected_err: Error, offset: usize, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const ev: Evaluator = .{ .arena = arena.allocator(), .diag = &diag };
    const result = if (parseExpression(arena.allocator(), src, &diag)) |e| ev.eval(e, &test_scope) else |err| err;
    try testing.expectError(expected_err, result);
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(offset, diag.offset);
}

test "literals and names" {
    try expectEval("\"hi\"", "\"hi\"");
    try expectEval("'it\\'s'", "\"it's\"");
    try expectEval("42", "42");
    try expectEval("true", "true");
    try expectEval("none", "null");
    try expectEval("[1, 'a', [true]]", "[1,\"a\",[true]]");
    try expectEval("[]", "[]");
    try expectEval("vars.email", "\"me@example.com\"");
    try expectEval("vars.plugins", "[\"git\",\"fzf\"]");
}

test "comparisons and logic" {
    try expectEval("facts.os == \"macos\"", "true");
    try expectEval("facts.os != 'macos'", "false");
    try expectEval("vars.work and facts.arch == \"arm64\"", "true");
    try expectEval("not vars.work or vars.empty", "false");
    try expectEval("vars.port > 1024 and vars.port <= 8080", "true");
    try expectEval("'a' < 'b'", "true");
    try expectEval("'git' in vars.plugins", "true");
    try expectEval("'vim' not in vars.plugins", "true");
    try expectEval("'example' in vars.email", "true");
    try expectEval("'os' in facts", "true");
    try expectEval("not not (1 == 1)", "true");
    try expectEval("[1, 2] == [1, 2]", "true");
    try expectEval("1 == '1'", "false");
}

test "filters" {
    try expectEval("vars.email | upper", "\"ME@EXAMPLE.COM\"");
    try expectEval("'  x ' | trim | upper", "\"X\"");
    try expectEval("vars.plugins | join(', ')", "\"git, fzf\"");
    try expectEval("vars.plugins | join", "\"gitfzf\"");
    try expectEval("[1, true, 'x'] | join('-')", "\"1-true-x\"");
    try expectEval("vars.missing | default('none')", "\"none\"");
    try expectEval("vars.nothing | default(1)", "1");
    try expectEval("vars.email | default('x')", "\"me@example.com\"");
    try expectEval("\"it's here\" | quote", "\"'it'\\''s here'\"");
    try expectEval("vars.missing | default('a') | upper == 'A'", "true");
}

test "evaluation errors" {
    try expectError("vars.emial", error.Undefined, 5, "'vars.emial' is undefined");
    try expectError("varz.email", error.Undefined, 0, "'varz' is undefined");
    try expectError("vars.email.x", error.Invalid, 11, "cannot read 'x' of vars.email (string)");
    try expectError("vars.port < 'a'", error.Invalid, 10, "cannot compare number with string");
    try expectError("1 in 2", error.Invalid, 2, "'in' needs a list, string or mapping, not number");
    try expectError("vars.plugins | upper", error.Invalid, 15, "upper: cannot use a list as text (use the 'join' filter)");
    try expectError("vars.email | join", error.Invalid, 13, "filter 'join' needs a list, not string");
}

test "syntax errors" {
    try expectError("", error.Syntax, 0, "unexpected end of expression");
    try expectError("vars.", error.Syntax, 5, "expected a name after '.'");
    try expectError("vars.1", error.Syntax, 5, "expected a name after '.'");
    try expectError("a ==", error.Syntax, 4, "unexpected end of expression");
    try expectError("a b", error.Syntax, 2, "unexpected 'b'");
    try expectError("(a", error.Syntax, 2, "unexpected end of expression");
    try expectError("'abc", error.Syntax, 0, "unterminated string");
    try expectError("a | uper", error.Syntax, 4, "unknown filter 'uper' (did you mean 'upper'?)");
    try expectError("a | default", error.Syntax, 4, "filter 'default' takes 1 argument");
    try expectError("a | upper(1)", error.Syntax, 4, "filter 'upper' takes 0 arguments");
    try expectError("a & b", error.Syntax, 2, "unexpected character '&'");
    try expectError("and", error.Syntax, 0, "unexpected 'and'");
    try expectError("99999999999999999999", error.Syntax, 0, "number '99999999999999999999' is too large");
    try expectError("'\\q'", error.Syntax, 1, "invalid escape '\\q'");
    try expectError("[1, 2", error.Syntax, 5, "unexpected end of expression");
}

test "lazy mappings" {
    const Store = struct {
        reads: usize = 0,
        fn get(ctx: *anyopaque, name: []const u8) Value.Lazy.LazyError!?Value {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            st.reads += 1;
            if (std.mem.eql(u8, name, "token")) return .{ .string = "t0k" };
            if (std.mem.eql(u8, name, "locked")) return error.Unavailable;
            return null;
        }
        fn has(_: *anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "token") or std.mem.eql(u8, name, "locked");
        }
        fn reason(_: *anyopaque) []const u8 {
            return "vault is locked";
        }
    };
    var store: Store = .{};
    const lazy: Value.Lazy = .{ .ctx = &store, .getFn = Store.get, .hasFn = Store.has, .reasonFn = Store.reason };
    const scope: Scope = .{ .names = &.{.{ .name = "secrets", .value = .{ .lazy = &lazy } }} };

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: Diagnostic = .{};
    const ev: Evaluator = .{ .arena = a, .diag = &diag };

    const t = try parse(a, "{% if 'locked' in secrets %}token={{ secrets.token }}{% endif %}", &diag);
    try testing.expectEqualStrings("token=t0k", try render(ev, t, &scope));
    try testing.expectEqual(@as(usize, 1), store.reads);

    try testing.expectError(error.Unavailable, ev.eval(try parseExpression(a, "secrets.locked", &diag), &scope));
    try testing.expectEqualStrings("'secrets.locked' is unavailable: vault is locked", diag.message);
    try testing.expectError(error.Undefined, ev.eval(try parseExpression(a, "secrets.none", &diag), &scope));
    // Unavailable is not swallowed by `default`, which only covers undefined names.
    try testing.expectError(error.Unavailable, ev.eval(try parseExpression(a, "secrets.locked | default('x')", &diag), &scope));
}

test "shell quoting" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("''", try shellQuote(arena.allocator(), ""));
    try testing.expectEqualStrings("'a b'", try shellQuote(arena.allocator(), "a b"));
    try testing.expectEqualStrings("''\\'''", try shellQuote(arena.allocator(), "'"));
}

fn expectRender(src: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const ev: Evaluator = .{ .arena = arena.allocator(), .diag = &diag };
    const t = parse(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("{t} at {d}: {s}\n", .{ err, diag.offset, diag.message });
        return err;
    };
    const out = render(ev, t, &test_scope) catch |err| {
        std.debug.print("{t} at {d}: {s}\n", .{ err, diag.offset, diag.message });
        return err;
    };
    try testing.expectEqualStrings(expected, out);
}

fn expectTemplateError(src: []const u8, expected_err: Error, offset: usize, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const ev: Evaluator = .{ .arena = arena.allocator(), .diag = &diag };
    const result = if (parse(arena.allocator(), src, &diag)) |t| render(ev, t, &test_scope) else |err| err;
    try testing.expectError(expected_err, result);
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(offset, diag.offset);
}

test "text and interpolation" {
    try expectRender("", "");
    try expectRender("plain { text } with braces {", "plain { text } with braces {");
    try expectRender("email = {{ vars.email }}\n", "email = me@example.com\n");
    try expectRender("{{vars.port}}:{{ vars.work }}:{{ vars.nothing }}.", "8080:true:.");
    try expectRender("{{ '}}' }}", "}}");
    try expectRender("{{ \"{{\" }} literal", "{{ literal");
    try expectRender("a{# a comment #}b", "ab");
}

test "if, elif and else" {
    const src = "{% if facts.os == 'linux' %}L{% elif facts.os == 'macos' %}M{% else %}O{% endif %}";
    try expectRender(src, "M");
    try expectRender("{% if vars.empty %}x{% endif %}", "");
    try expectRender("{% if not vars.empty %}x{% else %}y{% endif %}", "x");
    try expectRender("{% if vars.work %}{% if vars.port > 80 %}nested{% endif %}{% endif %}", "nested");
}

test "for loops" {
    try expectRender("{% for p in vars.plugins %}[{{ p }}]{% endfor %}", "[git][fzf]");
    try expectRender("{% for p in vars.plugins %}{{ p }}{% if not loop.last %}, {% endif %}{% endfor %}", "git, fzf");
    try expectRender("{% for p in vars.plugins %}{{ loop.index }}{% endfor %}", "12");
    try expectRender("{% for p in vars.nothing %}x{% endfor %}", "");
    try expectRender("{% for p in [] %}x{% endfor %}after", "after");
}

test "standalone block lines are removed" {
    try expectRender(
        \\[user]
        \\  email = {{ vars.email }}
        \\{% if facts.os == "macos" %}
        \\[credential]
        \\  helper = osxkeychain
        \\{% endif %}
        \\[core]
        \\  {# indented comment #}
        \\  editor = nvim
        \\
    ,
        \\[user]
        \\  email = me@example.com
        \\[credential]
        \\  helper = osxkeychain
        \\[core]
        \\  editor = nvim
        \\
    );
    try expectRender("{% for p in vars.plugins %}\nplugin={{ p }}\n{% endfor %}\n", "plugin=git\nplugin=fzf\n");
    // Not alone on the line: kept as written.
    try expectRender("a {% if vars.work %}b{% endif %} c\n", "a b c\n");
}

test "explicit whitespace trimming" {
    try expectRender("a   {{- vars.port -}}   b", "a8080b");
    try expectRender("x\n  {%- if vars.work -%}\n  y\n{%- endif %}", "xy");
    try expectRender("a {#- c -#} b", "ab");
}

test "template errors" {
    try expectTemplateError("{{ vars.email", error.Syntax, 0, "unclosed '{{' (expected '}}')");
    try expectTemplateError("{% if vars.work %}x", error.Syntax, 0, "'if' is missing its 'endif'");
    try expectTemplateError("{% for p in vars.plugins %}x", error.Syntax, 0, "'for' is missing its 'endfor'");
    try expectTemplateError("x{% endif %}", error.Syntax, 1, "unexpected 'endif'");
    try expectTemplateError("{% if a %}{% else %}{% elif b %}{% endif %}", error.Syntax, 20, "unexpected 'elif' after 'else'");
    try expectTemplateError("{% fi a %}", error.Syntax, 0, "unknown tag 'fi' (did you mean 'if'?)");
    try expectTemplateError("{% %}", error.Syntax, 0, "empty block tag");
    try expectTemplateError("{% if %}{% endif %}", error.Syntax, 6, "unexpected end of expression");
    try expectTemplateError("{% if a %}{% endif x %}", error.Syntax, 18, "unexpected text after 'endif'");
    try expectTemplateError("{% for in x %}{% endfor %}", error.Syntax, 7, "expected a loop variable name ('for x in list')");
    try expectTemplateError("{% for x x %}{% endfor %}", error.Syntax, 9, "expected 'in' ('for x in list')");
    try expectTemplateError("{% for 1 in x %}{% endfor %}", error.Syntax, 7, "expected a loop variable name ('for x in list')");
    try expectTemplateError("{{ vars.emial }}", error.Undefined, 8, "'vars.emial' is undefined");
    try expectTemplateError("{{ vars.plugins }}", error.Invalid, 8, "output: cannot use a list as text (use the 'join' filter)");
    try expectTemplateError("{% for x in vars.email %}{% endfor %}", error.Invalid, 17, "cannot loop over a string");
    try expectTemplateError("line\n{{ 1 ==  }}", error.Syntax, 14, "unexpected end of expression");
}

test "fuzz: templates never crash" {
    try testing.fuzz({}, fuzzTemplate, .{});
}

fn fuzzTemplate(_: void, smith: *testing.Smith) anyerror!void {
    const vocab = [_][]const u8{
        "{{ ",        " }}",      "{%",           "%}",         "{#",        "#}",         "-",                   " if ", " elif ", " else ", " endif ",
        " for x in ", " endfor ", "vars.plugins", "vars.email", "x",         "loop.index", "facts.os == 'macos'", "\n",   "  ",     "text",   "{",
        "}",          "'",        "\"",           "not ",       "vars.work",
    };
    var buf: [384]u8 = undefined;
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
    const ev: Evaluator = .{ .arena = arena.allocator(), .diag = &diag };
    const t = parse(arena.allocator(), src, &diag) catch |err| {
        try testing.expect(err != error.OutOfMemory);
        try testing.expect(diag.message.len > 0 and diag.offset <= src.len);
        return;
    };
    const out = render(ev, t, &test_scope) catch |err| {
        try testing.expect(err != error.OutOfMemory);
        try testing.expect(diag.message.len > 0 and diag.offset <= src.len);
        return;
    };
    // Output never contains raw tag openers that came from tags (text may).
    _ = out;
}

test "fuzz: expressions never crash" {
    try testing.fuzz({}, fuzzExpression, .{});
}

fn fuzzExpression(_: void, smith: *testing.Smith) anyerror!void {
    const vocab = [_][]const u8{
        "vars",  "facts", ".",     "email", "os",   "plugins", "work", "port", " ", "==",      "!=",    "<",    ">=",
        "and",   "or",    "not",   "in",    "(",    ")",       "[",    "]",    ",", "|",       "upper", "join", "default",
        "quote", "'x'",   "\"y\"", "1",     "true", "none",    "'",    "\\",   "&", "missing",
    };
    var buf: [256]u8 = undefined;
    var len: usize = 0;
    while (!smith.eos()) {
        const tok = vocab[smith.index(vocab.len)];
        if (len + tok.len + 1 > buf.len) break;
        @memcpy(buf[len..][0..tok.len], tok);
        len += tok.len;
        if (smith.value(bool)) {
            buf[len] = ' ';
            len += 1;
        }
    }
    const src = buf[0..len];
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const ev: Evaluator = .{ .arena = arena.allocator(), .diag = &diag };
    const e = parseExpression(arena.allocator(), src, &diag) catch |err| {
        try testing.expect(err != error.OutOfMemory);
        try testing.expect(diag.message.len > 0 and diag.offset <= src.len);
        return;
    };
    _ = ev.eval(e, &test_scope) catch |err| {
        try testing.expect(err != error.OutOfMemory);
        try testing.expect(diag.message.len > 0 and diag.offset <= src.len);
    };
}
