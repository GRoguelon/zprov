//! YAML subset parser for zprov configuration files (docs/SPEC.md §8).
//!
//! Supported: block and flow mappings and sequences; plain, quoted and block
//! (`|`, `>`) scalars; comments; multiple documents separated by `---`.
//! Every node carries its source position so later stages can report
//! `line:col` errors.
//!
//! Scalars are kept as text: interpreting `true`, numbers or modes is left to
//! the schema layer, which avoids YAML 1.1 surprises (`no` becoming false).
//! Only `~`, `null` and empty values become `.null`.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Pos = struct {
    line: usize,
    col: usize,
};

pub const Style = enum { plain, single_quoted, double_quoted, literal, folded };

pub const Scalar = struct {
    text: []const u8,
    style: Style,
    /// Column (0-based) where the content lines of a block scalar start.
    indent: usize = 0,
};

pub const Entry = struct {
    key: []const u8,
    key_pos: Pos,
    value: Node,
};

pub const Node = struct {
    pos: Pos,
    value: Value,

    pub const Value = union(enum) {
        null,
        scalar: Scalar,
        seq: []const Node,
        map: []const Entry,
    };
};

pub const Diagnostic = struct {
    pos: Pos = .{ .line = 0, .col = 0 },
    message: []const u8 = "",
};

pub const Error = error{Syntax} || Allocator.Error;

/// Maximum nesting of collections, to keep recursion bounded.
pub const max_depth = 64;

/// Parse every document in `source`. All returned memory belongs to `arena`;
/// scalar text may also point into `source`.
pub fn parse(arena: Allocator, source: []const u8, diag: *Diagnostic) Error![]const Node {
    var src = source;
    if (std.mem.startsWith(u8, src, "\xEF\xBB\xBF")) src = src[3..];
    if (std.mem.find(u8, src, "\r\n") != null) {
        src = try std.mem.replaceOwned(u8, arena, src, "\r\n", "\n");
    }
    var p: Parser = .{ .arena = arena, .src = src, .diag = diag };
    return p.parseStream();
}

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isNull(text: []const u8) bool {
    const names = [_][]const u8{ "~", "null", "Null", "NULL" };
    for (names) |n| if (std.mem.eql(u8, text, n)) return true;
    return false;
}

/// Characters that cannot start a plain key.
fn isIndicator(c: u8) bool {
    return switch (c) {
        '[', ']', '{', '}', ',', '&', '*', '!', '|', '>', '%', '@', '`', '"', '\'' => true,
        else => false,
    };
}

/// `---` or `...` at column 1, followed by whitespace or end of input.
fn isMarker(rest: []const u8, marker: []const u8) bool {
    if (!std.mem.startsWith(u8, rest, marker)) return false;
    if (rest.len == marker.len) return true;
    return switch (rest[marker.len]) {
        ' ', '\t', '\n' => true,
        else => false,
    };
}

const Line = struct {
    kind: enum { content, eof, doc_start, doc_end },
    indent: usize,
};

const Parser = struct {
    arena: Allocator,
    src: []const u8,
    diag: *Diagnostic,
    i: usize = 0,
    line: usize = 1,
    line_start: usize = 0,
    depth: usize = 0,

    fn pos(p: *const Parser) Pos {
        return .{ .line = p.line, .col = p.i - p.line_start + 1 };
    }

    fn failAt(p: *Parser, at: Pos, comptime fmt: []const u8, args: anytype) Error {
        const message = std.fmt.allocPrint(p.arena, fmt, args) catch |err| return err;
        p.diag.* = .{ .pos = at, .message = message };
        return error.Syntax;
    }

    fn fail(p: *Parser, comptime fmt: []const u8, args: anytype) Error {
        return p.failAt(p.pos(), fmt, args);
    }

    fn peek(p: *const Parser) ?u8 {
        return if (p.i < p.src.len) p.src[p.i] else null;
    }

    /// Whether the byte at `offset` from the cursor is whitespace or the end.
    fn isWsAt(p: *const Parser, offset: usize) bool {
        const j = p.i + offset;
        if (j >= p.src.len) return true;
        return switch (p.src[j]) {
            ' ', '\t', '\n' => true,
            else => false,
        };
    }

    fn isSeqIndicator(p: *const Parser) bool {
        return p.peek() == '-' and p.isWsAt(1);
    }

    fn newline(p: *Parser) void {
        std.debug.assert(p.src[p.i] == '\n');
        p.i += 1;
        p.line += 1;
        p.line_start = p.i;
    }

    fn skipInlineSpace(p: *Parser) void {
        while (p.peek()) |c| {
            if (!isBlank(c)) break;
            p.i += 1;
        }
    }

    fn skipToLineEnd(p: *Parser) void {
        while (p.peek()) |c| {
            if (c == '\n') break;
            p.i += 1;
        }
    }

    /// After skipping spaces: end of line, end of input or a comment.
    fn atValueEnd(p: *const Parser) bool {
        const c = p.peek() orelse return true;
        return c == '\n' or c == '#';
    }

    /// Consume trailing spaces, an optional comment and the newline.
    fn expectLineEnd(p: *Parser) Error!void {
        p.skipInlineSpace();
        if (p.peek() == '#') p.skipToLineEnd();
        const c = p.peek() orelse return;
        if (c != '\n') return p.fail("unexpected '{c}', expected end of line", .{c});
        p.newline();
    }

    /// Skip blank and comment-only lines. Must be called at a line start.
    fn skipBlankLines(p: *Parser) void {
        while (p.i < p.src.len) {
            var j = p.i;
            while (j < p.src.len and isBlank(p.src[j])) j += 1;
            p.i = j;
            if (j == p.src.len) return;
            switch (p.src[j]) {
                '\n' => p.newline(),
                '#' => {
                    p.skipToLineEnd();
                    if (p.i < p.src.len) p.newline();
                },
                else => {
                    p.i = p.line_start;
                    return;
                },
            }
        }
    }

    /// Inspect the next non-blank line. Leaves the cursor at its start.
    fn nextLine(p: *Parser) Error!Line {
        p.skipBlankLines();
        if (p.i >= p.src.len) return .{ .kind = .eof, .indent = 0 };
        var j = p.i;
        while (j < p.src.len and p.src[j] == ' ') j += 1;
        const indent = j - p.i;
        if (j < p.src.len and p.src[j] == '\t')
            return p.failAt(.{ .line = p.line, .col = indent + 1 }, "tabs are not allowed for indentation", .{});
        if (indent == 0) {
            const rest = p.src[p.i..];
            if (isMarker(rest, "---")) return .{ .kind = .doc_start, .indent = 0 };
            if (isMarker(rest, "...")) return .{ .kind = .doc_end, .indent = 0 };
        }
        return .{ .kind = .content, .indent = indent };
    }

    fn failIndent(p: *Parser, line: Line) Error {
        return p.failAt(.{ .line = p.line, .col = line.indent + 1 }, "unexpected indentation", .{});
    }

    fn enter(p: *Parser) Error!void {
        if (p.depth >= max_depth) return p.fail("nesting is deeper than {d} levels", .{max_depth});
        p.depth += 1;
    }

    fn parseStream(p: *Parser) Error![]const Node {
        var docs: std.ArrayList(Node) = .empty;
        var line = try p.nextLine();
        while (true) switch (line.kind) {
            .eof => break,
            .doc_end => {
                p.i += 3;
                try p.expectLineEnd();
                line = try p.nextLine();
            },
            .doc_start, .content => {
                const start = p.pos();
                if (line.kind == .doc_start) {
                    p.i += 3;
                    try p.expectLineEnd();
                }
                try docs.append(p.arena, try p.parseBlockNode(0, start));
                line = try p.nextLine();
                if (line.kind == .content)
                    return p.failAt(.{ .line = p.line, .col = line.indent + 1 }, "unexpected content; separate documents with '---'", .{});
            },
        };
        return docs.toOwnedSlice(p.arena);
    }

    /// Parse a block node indented by at least `min_indent`, or return null
    /// (positioned at `empty_pos`) when the next line belongs to a parent.
    fn parseBlockNode(p: *Parser, min_indent: usize, empty_pos: Pos) Error!Node {
        const line = try p.nextLine();
        if (line.kind != .content or line.indent < min_indent) return .{ .pos = empty_pos, .value = .null };
        p.i += line.indent;
        return p.parseBlockContent(line.indent, if (min_indent == 0) null else min_indent - 1);
    }

    /// Cursor is on the first character of a node starting at column `ind`.
    /// `parent` is the indentation of the enclosing block (null at top level);
    /// block scalar content must be indented further.
    fn parseBlockContent(p: *Parser, ind: usize, parent: ?usize) Error!Node {
        if (p.isSeqIndicator()) return p.parseBlockSeq(ind);
        if (try p.looksLikeKey()) return p.parseBlockMap(ind);
        return p.parseInlineValue(parent);
    }

    fn looksLikeKey(p: *Parser) Error!bool {
        const saved = .{ p.i, p.line, p.line_start };
        defer p.i, p.line, p.line_start = saved;
        const key = p.readKey() catch |err| switch (err) {
            error.Syntax => return false,
            error.OutOfMemory => return err,
        };
        return key != null;
    }

    /// If the line continues with `key:`, consume it and return the key.
    fn readKey(p: *Parser) Error!?[]const u8 {
        const c = p.peek() orelse return null;
        if (c == '"' or c == '\'') {
            const key = try p.parseQuoted();
            p.skipInlineSpace();
            if (p.peek() != ':' or !p.isWsAt(1)) return null;
            p.i += 1;
            return key.text;
        }
        if (isIndicator(c)) return null;
        var j = p.i;
        while (j < p.src.len) : (j += 1) {
            switch (p.src[j]) {
                '\n' => return null,
                '#' => if (j > p.i and isBlank(p.src[j - 1])) return null,
                ':' => if (j + 1 == p.src.len or isBlank(p.src[j + 1]) or p.src[j + 1] == '\n') {
                    const key = std.mem.trimEnd(u8, p.src[p.i..j], " \t");
                    p.i = j + 1;
                    return key;
                },
                else => {},
            }
        }
        return null;
    }

    fn parseBlockSeq(p: *Parser, ind: usize) Error!Node {
        try p.enter();
        defer p.depth -= 1;
        const start = p.pos();
        var items: std.ArrayList(Node) = .empty;
        while (true) {
            const dash = p.pos();
            p.i += 1;
            try items.append(p.arena, try p.parseSeqItem(ind, dash));
            const line = try p.nextLine();
            if (line.kind != .content or line.indent < ind) break;
            if (line.indent > ind) return p.failIndent(line);
            p.i += ind;
            if (!p.isSeqIndicator()) {
                // A sibling key of a parent mapping (`key:\n- a\nother: b`).
                p.i -= ind;
                break;
            }
        }
        return .{ .pos = start, .value = .{ .seq = try items.toOwnedSlice(p.arena) } };
    }

    fn parseSeqItem(p: *Parser, ind: usize, dash: Pos) Error!Node {
        p.skipInlineSpace();
        if (p.atValueEnd()) {
            try p.expectLineEnd();
            return p.parseBlockNode(ind + 1, dash);
        }
        // Compact form: `- key: value` or `- - nested`, indented at this column.
        return p.parseBlockContent(p.i - p.line_start, ind);
    }

    fn parseBlockMap(p: *Parser, ind: usize) Error!Node {
        try p.enter();
        defer p.depth -= 1;
        const start = p.pos();
        var entries: std.ArrayList(Entry) = .empty;
        while (true) {
            const key_pos = p.pos();
            const key = (try p.readKey()) orelse return p.failAt(key_pos, "expected 'key: value'", .{});
            if (key.len == 0) return p.failAt(key_pos, "empty mapping key", .{});
            for (entries.items) |e| {
                if (std.mem.eql(u8, e.key, key)) return p.failAt(key_pos, "duplicate key '{s}'", .{key});
            }
            const value = try p.parseMapValue(ind, key_pos);
            try entries.append(p.arena, .{ .key = key, .key_pos = key_pos, .value = value });
            const line = try p.nextLine();
            if (line.kind != .content or line.indent < ind) break;
            if (line.indent > ind) return p.failIndent(line);
            p.i += ind;
            if (p.isSeqIndicator()) return p.fail("expected 'key: value', found a sequence item", .{});
        }
        return .{ .pos = start, .value = .{ .map = try entries.toOwnedSlice(p.arena) } };
    }

    fn parseMapValue(p: *Parser, ind: usize, key_pos: Pos) Error!Node {
        p.skipInlineSpace();
        if (!p.atValueEnd()) {
            if (p.isSeqIndicator()) return p.fail("a sequence cannot start on the same line as its key", .{});
            return p.parseInlineValue(ind);
        }
        try p.expectLineEnd();
        const line = try p.nextLine();
        if (line.kind == .content) {
            if (line.indent > ind) {
                p.i += line.indent;
                return p.parseBlockContent(line.indent, ind);
            }
            if (line.indent == ind) {
                // Sequences may sit at the key's indentation.
                p.i += ind;
                if (p.isSeqIndicator()) return p.parseBlockSeq(ind);
                p.i -= ind;
            }
        }
        return .{ .pos = key_pos, .value = .null };
    }

    /// A value that fits on the current line.
    fn parseInlineValue(p: *Parser, parent: ?usize) Error!Node {
        const c = p.peek().?;
        try p.rejectUnsupported(c);
        switch (c) {
            ']', '}', ',' => return p.fail("unexpected '{c}'", .{c}),
            '"', '\'', '[', '{' => {
                const node = try p.parseFlowNode();
                try p.expectLineEnd();
                return node;
            },
            '|', '>' => return p.parseBlockScalar(parent),
            else => return p.parsePlain(),
        }
    }

    /// Errors for YAML features outside the supported subset.
    fn rejectUnsupported(p: *Parser, c: u8) Error!void {
        switch (c) {
            '&' => return p.fail("anchors ('&') are not supported", .{}),
            '*' => return p.fail("aliases ('*') are not supported", .{}),
            '!' => return p.fail("tags ('!') are not supported", .{}),
            '%' => return p.fail("directives ('%') are not supported", .{}),
            '@', '`' => return p.fail("'{c}' is reserved and cannot start a value", .{c}),
            '?' => if (p.isWsAt(1)) return p.fail("complex keys ('? ') are not supported", .{}),
            '{' => if (p.peekAt(1) == '{') return p.fail("a value starting with '{{{{' must be quoted", .{}),
            else => {},
        }
    }

    /// Whitespace inside flow collections: may span lines and hold comments.
    fn skipFlowSpace(p: *Parser) void {
        while (p.peek()) |c| switch (c) {
            ' ', '\t' => p.i += 1,
            '\n' => p.newline(),
            '#' => {
                if (p.i != p.line_start and !isBlank(p.src[p.i - 1])) return;
                p.skipToLineEnd();
            },
            else => return,
        };
    }

    /// A node inside (or starting) a flow context: collection or scalar.
    fn parseFlowNode(p: *Parser) Error!Node {
        const c = p.peek().?;
        try p.rejectUnsupported(c);
        switch (c) {
            '[' => return p.parseFlowSeq(),
            '{' => return p.parseFlowMap(),
            '"', '\'' => {
                const start = p.pos();
                return .{ .pos = start, .value = .{ .scalar = try p.parseQuoted() } };
            },
            ']', '}', ',', '|', '>' => return p.fail("unexpected '{c}'", .{c}),
            else => {
                const start = p.pos();
                const text = try p.flowPlainText();
                if (isNull(text)) return .{ .pos = start, .value = .null };
                return .{ .pos = start, .value = .{ .scalar = .{ .text = text, .style = .plain } } };
            },
        }
    }

    /// A plain scalar inside a flow collection; it ends at a flow indicator,
    /// at `: `, at a comment or at the end of the line.
    fn flowPlainText(p: *Parser) Error![]const u8 {
        const begin = p.i;
        var end = p.i;
        while (p.peek()) |ch| {
            switch (ch) {
                '\n', ',', '[', ']', '{', '}' => break,
                '#' => if (p.i > begin and isBlank(p.src[p.i - 1])) break,
                ':' => switch (p.peekAt(1) orelse '\n') {
                    ' ', '\t', '\n', ',', '[', ']', '{', '}' => break,
                    else => {},
                },
                else => {},
            }
            p.i += 1;
            if (!isBlank(ch)) end = p.i;
        }
        p.i = end;
        if (end == begin) return p.fail("expected a value", .{});
        return p.src[begin..end];
    }

    fn parseFlowSeq(p: *Parser) Error!Node {
        try p.enter();
        defer p.depth -= 1;
        const start = p.pos();
        p.i += 1;
        var items: std.ArrayList(Node) = .empty;
        while (true) {
            p.skipFlowSpace();
            const c = p.peek() orelse return p.failAt(start, "unterminated flow sequence", .{});
            if (c == ']') break;
            try items.append(p.arena, try p.parseFlowNode());
            p.skipFlowSpace();
            switch (p.peek() orelse return p.failAt(start, "unterminated flow sequence", .{})) {
                ',' => p.i += 1,
                ']' => break,
                else => return p.fail("expected ',' or ']'", .{}),
            }
        }
        p.i += 1;
        return .{ .pos = start, .value = .{ .seq = try items.toOwnedSlice(p.arena) } };
    }

    fn parseFlowMap(p: *Parser) Error!Node {
        try p.enter();
        defer p.depth -= 1;
        const start = p.pos();
        p.i += 1;
        var entries: std.ArrayList(Entry) = .empty;
        while (true) {
            p.skipFlowSpace();
            const c = p.peek() orelse return p.failAt(start, "unterminated flow mapping", .{});
            if (c == '}') break;
            const key_pos = p.pos();
            const key = switch (c) {
                '"', '\'' => (try p.parseQuoted()).text,
                '[', '{' => return p.fail("collection keys are not supported", .{}),
                ']', ',' => return p.fail("unexpected '{c}'", .{c}),
                else => try p.flowPlainText(),
            };
            if (key.len == 0) return p.failAt(key_pos, "empty mapping key", .{});
            for (entries.items) |e| {
                if (std.mem.eql(u8, e.key, key)) return p.failAt(key_pos, "duplicate key '{s}'", .{key});
            }
            p.skipFlowSpace();
            if (p.peek() != ':') return p.fail("expected ':' after key '{s}'", .{key});
            p.i += 1;
            p.skipFlowSpace();
            const next = p.peek() orelse return p.failAt(start, "unterminated flow mapping", .{});
            const value: Node = if (next == ',' or next == '}')
                .{ .pos = key_pos, .value = .null }
            else
                try p.parseFlowNode();
            try entries.append(p.arena, .{ .key = key, .key_pos = key_pos, .value = value });
            p.skipFlowSpace();
            switch (p.peek() orelse return p.failAt(start, "unterminated flow mapping", .{})) {
                ',' => p.i += 1,
                '}' => break,
                else => return p.fail("expected ',' or '}}'", .{}),
            }
        }
        p.i += 1;
        return .{ .pos = start, .value = .{ .map = try entries.toOwnedSlice(p.arena) } };
    }

    /// Literal (`|`) or folded (`>`) block scalar, with optional chomping
    /// (`-` strip, `+` keep) and indentation (1-9) indicators. Content lines
    /// must be indented more than `parent`.
    fn parseBlockScalar(p: *Parser, parent: ?usize) Error!Node {
        const start = p.pos();
        const literal = p.peek() == '|';
        p.i += 1;
        var chomp: ?enum { strip, keep } = null;
        var explicit: ?usize = null;
        while (p.peek()) |c| {
            switch (c) {
                '-', '+' => {
                    if (chomp != null) return p.fail("invalid block scalar header", .{});
                    chomp = if (c == '-') .strip else .keep;
                },
                '1'...'9' => {
                    if (explicit != null) return p.fail("invalid block scalar header", .{});
                    explicit = c - '0';
                },
                else => break,
            }
            p.i += 1;
        }
        if (!p.isWsAt(0)) return p.fail("invalid block scalar header", .{});
        try p.expectLineEnd();

        const min = if (parent) |n| n + 1 else 0;
        const indent = if (explicit) |m| (if (parent) |n| n + m else m - 1) else p.detectIndent(min);

        // Collect content lines with the indentation removed; blank lines are "".
        var lines: std.ArrayList([]const u8) = .empty;
        while (p.i < p.src.len) {
            const line_end = std.mem.findScalarPos(u8, p.src, p.i, '\n') orelse p.src.len;
            const line = p.src[p.i..line_end];
            var spaces: usize = 0;
            while (spaces < line.len and line[spaces] == ' ') spaces += 1;
            if (spaces == line.len) {
                try lines.append(p.arena, "");
            } else {
                if (spaces < indent) break;
                if (indent == 0 and (isMarker(line, "---") or isMarker(line, "..."))) break;
                try lines.append(p.arena, line[indent..]);
            }
            p.i = line_end;
            if (p.i < p.src.len) p.newline();
        }

        var out: std.ArrayList(u8) = .empty;
        var empty_run: usize = 0;
        var last: enum { none, normal, more } = .none;
        for (lines.items) |line| {
            if (line.len == 0) {
                empty_run += 1;
                continue;
            }
            const kind: @TypeOf(last) = if (isBlank(line[0])) .more else .normal;
            if (last == .none) {
                try out.appendNTimes(p.arena, '\n', empty_run);
            } else if (!literal and last == .normal and kind == .normal) {
                // Folding: a single line break becomes a space; each empty
                // line in between becomes a newline.
                if (empty_run == 0) try out.append(p.arena, ' ') else try out.appendNTimes(p.arena, '\n', empty_run);
            } else {
                try out.appendNTimes(p.arena, '\n', empty_run + 1);
            }
            try out.appendSlice(p.arena, line);
            last = kind;
            empty_run = 0;
        }
        if (chomp) |c| switch (c) {
            .strip => {},
            .keep => try out.appendNTimes(p.arena, '\n', empty_run + @intFromBool(last != .none)),
        } else if (last != .none) {
            try out.append(p.arena, '\n');
        }
        const style: Style = if (literal) .literal else .folded;
        return .{ .pos = start, .value = .{ .scalar = .{ .text = out.items, .style = style, .indent = indent } } };
    }

    /// Indentation of the first non-blank line ahead, or `min` when that line
    /// is less indented (the block scalar is then empty).
    fn detectIndent(p: *const Parser, min: usize) usize {
        var j = p.i;
        while (j < p.src.len) {
            var spaces: usize = 0;
            while (j + spaces < p.src.len and p.src[j + spaces] == ' ') spaces += 1;
            const k = j + spaces;
            if (k < p.src.len and p.src[k] != '\n') return @max(spaces, min);
            j = k + 1;
        }
        return min;
    }

    /// Parse a single- or double-quoted scalar, which must end on its line.
    /// The text points into the source unless it contained escapes.
    fn parseQuoted(p: *Parser) Error!Scalar {
        const quote = p.peek().?;
        const open = p.pos();
        p.i += 1;
        const begin = p.i;
        var out: std.ArrayList(u8) = .empty;
        var copied = false;
        while (true) {
            const c = p.peek() orelse return p.failAt(open, "unterminated string", .{});
            if (c == '\n') return p.failAt(open, "unterminated string (quoted strings must end on the same line)", .{});
            if (c == quote) {
                if (quote == '"' or p.peekAt(1) != '\'') break;
                // '' is an escaped single quote.
                if (!copied) try out.appendSlice(p.arena, p.src[begin..p.i]);
                copied = true;
                try out.append(p.arena, '\'');
                p.i += 2;
                continue;
            }
            if (c == '\\' and quote == '"') {
                if (!copied) try out.appendSlice(p.arena, p.src[begin..p.i]);
                copied = true;
                try p.parseEscape(&out);
                continue;
            }
            if (copied) try out.append(p.arena, c);
            p.i += 1;
        }
        const text = if (copied) out.items else p.src[begin..p.i];
        p.i += 1;
        return .{ .text = text, .style = if (quote == '"') .double_quoted else .single_quoted };
    }

    fn peekAt(p: *const Parser, offset: usize) ?u8 {
        const j = p.i + offset;
        return if (j < p.src.len) p.src[j] else null;
    }

    /// Decode one backslash escape of a double-quoted string into `out`.
    fn parseEscape(p: *Parser, out: *std.ArrayList(u8)) Error!void {
        const at = p.pos();
        const c = p.peekAt(1) orelse return p.failAt(at, "unterminated string", .{});
        if (c == '\n') return p.failAt(at, "line continuations are not supported in quoted strings", .{});
        p.i += 2;
        const byte: ?u8 = switch (c) {
            '0' => 0,
            'a' => 0x07,
            'b' => 0x08,
            't', '\t' => '\t',
            'n' => '\n',
            'v' => 0x0B,
            'f' => 0x0C,
            'r' => '\r',
            'e' => 0x1B,
            ' ', '"', '/', '\\' => c,
            else => null,
        };
        if (byte) |b| return out.append(p.arena, b);
        const code_point: u32 = switch (c) {
            'N' => 0x85,
            '_' => 0xA0,
            'L' => 0x2028,
            'P' => 0x2029,
            'x' => try p.parseHex(2, at),
            'u' => try p.parseHex(4, at),
            'U' => try p.parseHex(8, at),
            else => return p.failAt(at, "invalid escape '\\{c}'", .{c}),
        };
        var buf: [4]u8 = undefined;
        const cp = std.math.cast(u21, code_point) orelse
            return p.failAt(at, "invalid Unicode code point in escape", .{});
        const n = std.unicode.utf8Encode(cp, &buf) catch
            return p.failAt(at, "invalid Unicode code point in escape", .{});
        try out.appendSlice(p.arena, buf[0..n]);
    }

    fn parseHex(p: *Parser, digits: usize, at: Pos) Error!u32 {
        if (p.i + digits > p.src.len) return p.failAt(at, "expected {d} hex digits in escape", .{digits});
        const hex = p.src[p.i..][0..digits];
        for (hex) |h| {
            if (!std.ascii.isHex(h)) return p.failAt(at, "expected {d} hex digits in escape", .{digits});
        }
        p.i += digits;
        return std.fmt.parseInt(u32, hex, 16) catch unreachable;
    }

    fn parsePlain(p: *Parser) Error!Node {
        const start = p.pos();
        const begin = p.i;
        var end = p.i;
        while (p.peek()) |ch| {
            switch (ch) {
                '\n' => break,
                '#' => if (isBlank(p.src[p.i - 1])) break,
                ':' => if (p.isWsAt(1)) return p.fail("unexpected ': ' in a plain value; quote the value", .{}),
                else => {},
            }
            p.i += 1;
            if (!isBlank(ch)) end = p.i;
        }
        p.i = end;
        try p.expectLineEnd();
        const text = p.src[begin..end];
        if (isNull(text)) return .{ .pos = start, .value = .null };
        return .{ .pos = start, .value = .{ .scalar = .{ .text = text, .style = .plain } } };
    }
};

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

/// Compact, unambiguous rendering used by tests: `{k:v}`, `[a,b]`, `"s"`, `~`.
fn dump(node: Node, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (node.value) {
        .null => try w.writeAll("~"),
        .scalar => |s| {
            try w.writeByte('"');
            for (s.text) |c| switch (c) {
                '\n' => try w.writeAll("\\n"),
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                else => try w.writeByte(c),
            };
            try w.writeByte('"');
        },
        .seq => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, k| {
                if (k > 0) try w.writeByte(',');
                try dump(item, w);
            }
            try w.writeByte(']');
        },
        .map => |entries| {
            try w.writeByte('{');
            for (entries, 0..) |e, k| {
                if (k > 0) try w.writeByte(',');
                try w.print("{s}:", .{e.key});
                try dump(e.value, w);
            }
            try w.writeByte('}');
        },
    }
}

/// Parse `src` and compare its documents, rendered by `dump` and joined by
/// ` --- `, with `expected`.
fn expectYaml(src: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const docs = parse(arena.allocator(), src, &diag) catch |err| {
        std.debug.print("unexpected {t} at {d}:{d}: {s}\n", .{ err, diag.pos.line, diag.pos.col, diag.message });
        return err;
    };
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    for (docs, 0..) |doc, k| {
        if (k > 0) try out.writer.writeAll(" --- ");
        try dump(doc, &out.writer);
    }
    try testing.expectEqualStrings(expected, out.written());
}

fn expectSyntax(src: []const u8, line: usize, col: usize, message: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.Syntax, parse(arena.allocator(), src, &diag));
    try testing.expectEqualStrings(message, diag.message);
    try testing.expectEqual(Pos{ .line = line, .col = col }, diag.pos);
}

test "empty input and comments have no documents" {
    try expectYaml("", "");
    try expectYaml("\n\n  \n", "");
    try expectYaml("# just a comment\n  # another\n", "");
}

test "plain scalar document" {
    try expectYaml("hello world", "\"hello world\"");
    try expectYaml("  hello  # comment\n", "\"hello\"");
    try expectYaml("a#b", "\"a#b\"");
    try expectYaml("http://example.com:8080/x", "\"http://example.com:8080/x\"");
}

test "nulls" {
    try expectYaml("~", "~");
    try expectYaml("a:\nb: ~\nc: null\nd: Null\ne: NULL\nf: nil\n", "{a:~,b:~,c:~,d:~,e:~,f:\"nil\"}");
}

test "single-quoted scalars" {
    try expectYaml("a: 'hello: world # not a comment'", "{a:\"hello: world # not a comment\"}");
    try expectYaml("a: 'it''s'  # comment\n", "{a:\"it's\"}");
    try expectYaml("a: ''\nb: 'null'\n", "{a:\"\",b:\"null\"}");
    try expectYaml("a: 'back\\slash'", "{a:\"back\\\\slash\"}");
}

test "double-quoted scalars and escapes" {
    try expectYaml("a: \"0644\"", "{a:\"0644\"}");
    try expectYaml("a: \"tab\\tnl\\n q\\\" bs\\\\ sl\\/\"", "{a:\"tab\tnl\\n q\\\" bs\\\\ sl/\"}");
    try expectYaml("a: \"\\x41\\u00e9\\U0001F600\"", "{a:\"Aé😀\"}");
    try expectYaml("a: \"\\0\\a\\b\\v\\f\\r\\e\\ \"", "{a:\"\x00\x07\x08\x0b\x0c\r\x1b \"}");
    try expectYaml("a: \"\\N\\_\\L\\P\"", "{a:\"\u{85}\u{a0}\u{2028}\u{2029}\"}");
}

test "quoted keys and sequence items" {
    try expectYaml("\"key: with colon\": v\n'it''s': w\n", "{key: with colon:\"v\",it's:\"w\"}");
    try expectYaml("- \"x\"\n- 'y'\n", "[\"x\",\"y\"]");
    try expectYaml(
        \\actions:
        \\  - file: ~/.gitconfig
        \\    mode: "0644"
    , "{actions:[{file:\"~/.gitconfig\",mode:\"0644\"}]}");
}

test "quoted scalar errors" {
    try expectSyntax("a: \"abc", 1, 4, "unterminated string");
    try expectSyntax("a: \"abc\n  def\"\n", 1, 4, "unterminated string (quoted strings must end on the same line)");
    try expectSyntax("a: 'x' y\n", 1, 8, "unexpected 'y', expected end of line");
    try expectSyntax("a: \"\\q\"", 1, 5, "invalid escape '\\q'");
    try expectSyntax("a: \"\\xZZ\"", 1, 5, "expected 2 hex digits in escape");
    try expectSyntax("a: \"\\u12\"", 1, 5, "expected 4 hex digits in escape");
    try expectSyntax("a: \"\\uD800\"", 1, 5, "invalid Unicode code point in escape");
    try expectSyntax("a: \"\\UFFFFFFFF\"", 1, 5, "invalid Unicode code point in escape");
    try expectSyntax("a: \"x\\\n\"", 1, 6, "line continuations are not supported in quoted strings");
    try expectSyntax("\"a\": 1\n'a': 2\n", 2, 1, "duplicate key 'a'");
    try expectSyntax("\"\": 1\n", 1, 1, "empty mapping key");
}

test "flow sequences" {
    try expectYaml("a: [1, 2, three]", "{a:[\"1\",\"2\",\"three\"]}");
    try expectYaml("a: []\nb: [ ]\n", "{a:[],b:[]}");
    try expectYaml("[a, b,]", "[\"a\",\"b\"]");
    try expectYaml("- [a, 'b c', \"d\"]\n", "[[\"a\",\"b c\",\"d\"]]");
    try expectYaml("a: [http://x.y:80/z, ~, null]", "{a:[\"http://x.y:80/z\",~,~]}");
    try expectYaml("a: [b#c, d #comment\n]", "{a:[\"b#c\",\"d\"]}");
}

test "flow mappings" {
    try expectYaml("a: {}", "{a:{}}");
    try expectYaml(
        "a: {name: x, mode: \"0644\", empty: , n: null}",
        "{a:{name:\"x\",mode:\"0644\",empty:~,n:~}}",
    );
    try expectYaml("{\"a\":1, 'b' : [2]}", "{a:\"1\",b:[\"2\"]}");
    try expectYaml("a: {b: {c: [d, {e: f}]}}", "{a:{b:{c:[\"d\",{e:\"f\"}]}}}");
}

test "multi-line flow collections" {
    try expectYaml(
        \\install: [
        \\  git,   # version control
        \\  curl,
        \\
        \\]
        \\service: { linux.systemd: docker,
        \\           macos.brew: colima }
        \\state: running
    , "{install:[\"git\",\"curl\"],service:{linux.systemd:\"docker\",macos.brew:\"colima\"},state:\"running\"}");
}

test "flow collection errors" {
    try expectSyntax("a: [1, 2", 1, 4, "unterminated flow sequence");
    try expectSyntax("a: {b: 1", 1, 4, "unterminated flow mapping");
    try expectSyntax("a: [\"1\" 2]", 1, 9, "expected ',' or ']'");
    try expectYaml("a: [1 2]", "{a:[\"1 2\"]}");
    try expectSyntax("a: {b: \"1\" c}", 1, 12, "expected ',' or '}'");
    try expectSyntax("a: {b}", 1, 6, "expected ':' after key 'b'");
    try expectSyntax("a: {b: 1, b: 2}", 1, 11, "duplicate key 'b'");
    try expectSyntax("a: [,]", 1, 5, "unexpected ','");
    try expectSyntax("a: [1], x", 1, 7, "unexpected ',', expected end of line");
    try expectSyntax("a: {[1]: x}", 1, 5, "collection keys are not supported");
    try expectSyntax("a: [&x 1]", 1, 5, "anchors ('&') are not supported");
    try expectSyntax("a: [: x]", 1, 5, "expected a value");
    try expectSyntax("a: {{ vars.email }}", 1, 4, "a value starting with '{{' must be quoted");
    try expectYaml("a: \"{{ vars.email }}\"", "{a:\"{{ vars.email }}\"}");
}

test "literal block scalars" {
    try expectYaml(
        \\script: |
        \\  line1
        \\    indented
        \\  # not a comment
        \\
        \\  line3
        \\
        \\next: x
    , "{script:\"line1\\n  indented\\n# not a comment\\n\\nline3\\n\",next:\"x\"}");
    try expectYaml("a: |\n\n  x\n", "{a:\"\\nx\\n\"}");
    try expectYaml("a: | # header comment\n  x\n", "{a:\"x\\n\"}");
}

test "chomping indicators" {
    try expectYaml("a: |\n  x\n\n\nb: 1\n", "{a:\"x\\n\",b:\"1\"}");
    try expectYaml("a: |-\n  x\n\n\nb: 1\n", "{a:\"x\",b:\"1\"}");
    try expectYaml("a: |+\n  x\n\n\nb: 1\n", "{a:\"x\\n\\n\\n\",b:\"1\"}");
    try expectYaml("a: |\n  x", "{a:\"x\\n\"}");
    try expectYaml("a: >-\n  x\n  y\n", "{a:\"x y\"}");
    try expectYaml("a: |-2\n    x\n", "{a:\"  x\"}");
    try expectYaml("a: |2-\n    x\n", "{a:\"  x\"}");
}

test "folded block scalars" {
    try expectYaml(
        \\a: >
        \\  one
        \\  two
        \\
        \\  three
        \\    more
        \\  four
    , "{a:\"one two\\nthree\\n  more\\nfour\\n\"}");
}

test "empty block scalars" {
    try expectYaml("a: |\nb: 1\n", "{a:\"\",b:\"1\"}");
    try expectYaml("a: >-\n", "{a:\"\"}");
    try expectYaml("a: |+\n\n\nb: 1\n", "{a:\"\\n\\n\",b:\"1\"}");
}

test "block scalars in sequences and documents" {
    try expectYaml("- |\n  x\n- y\n", "[\"x\\n\",\"y\"]");
    try expectYaml(
        \\actions:
        \\  - run: |
        \\      echo hi
        \\    id: x
    , "{actions:[{run:\"echo hi\\n\",id:\"x\"}]}");
    try expectYaml("|\n text\n", "\"text\\n\"");
    try expectYaml("|\nfoo\n---\nbar\n", "\"foo\\n\" --- \"bar\"");
}

test "template content in a block scalar" {
    try expectYaml(
        \\- file: ~/.gitconfig
        \\  template: true
        \\  content: |
        \\    [user]
        \\      email = {{ vars.email }}
        \\    {% if facts.os == "macos" %}
        \\    [credential]
        \\      helper = osxkeychain
        \\    {% endif %}
    , "[{file:\"~/.gitconfig\",template:\"true\",content:\"[user]\\n  email = {{ vars.email }}\\n{% if facts.os == \\\"macos\\\" %}\\n[credential]\\n  helper = osxkeychain\\n{% endif %}\\n\"}]");
}

test "block scalar errors" {
    try expectSyntax("a: |x\n", 1, 5, "invalid block scalar header");
    try expectSyntax("a: |--\n", 1, 6, "invalid block scalar header");
    try expectSyntax("a: |0\n", 1, 5, "invalid block scalar header");
    try expectSyntax("a: |12\n", 1, 6, "invalid block scalar header");
    try expectSyntax("a: | x\n", 1, 6, "unexpected 'x', expected end of line");
}

test "block mapping" {
    try expectYaml(
        \\profile: default
        \\description: Base setup   # trailing comment
        \\mode: 0644
        \\enabled: true
    , "{profile:\"default\",description:\"Base setup\",mode:\"0644\",enabled:\"true\"}");
}

test "nested mappings" {
    try expectYaml(
        \\install:
        \\  linux.apt: docker.io
        \\  macos.brew: podman
        \\
        \\  # a comment between entries
        \\  default: docker
        \\other: x
    , "{install:{linux.apt:\"docker.io\",macos.brew:\"podman\",default:\"docker\"},other:\"x\"}");
}

test "block sequences" {
    try expectYaml("- a\n- b\n-   c  \n", "[\"a\",\"b\",\"c\"]");
    try expectYaml("-\n- x\n-\n", "[~,\"x\",~]");
    try expectYaml("- - a\n  - b\n- c\n", "[[\"a\",\"b\"],\"c\"]");
    try expectYaml("-\n  - a\n", "[[\"a\"]]");
}

test "sequence of mappings (compact form)" {
    try expectYaml(
        \\actions:
        \\  - install: git
        \\    id: git
        \\  -
        \\    file: x
        \\  - run: echo hi
    , "{actions:[{install:\"git\",id:\"git\"},{file:\"x\"},{run:\"echo hi\"}]}");
}

test "sequence at the same indentation as its key" {
    try expectYaml(
        \\install:
        \\- git
        \\- curl
        \\uninstall:
        \\- nano
    , "{install:[\"git\",\"curl\"],uninstall:[\"nano\"]}");
}

test "value on the following line" {
    try expectYaml("a:\n  b\n", "{a:\"b\"}");
}

test "multiple documents" {
    try expectYaml(
        \\a: 1
        \\---
        \\profile: pro
        \\--- # comment
        \\- x
        \\...
        \\---
    , "{a:\"1\"} --- {profile:\"pro\"} --- [\"x\"] --- ~");
    try expectYaml("---\na: 1\n", "{a:\"1\"}");
    try expectYaml("---a: 1\n", "{---a:\"1\"}");
}

test "CRLF line endings and BOM" {
    try expectYaml("\xEF\xBB\xBFa: 1\r\nb:\r\n  - x\r\n", "{a:\"1\",b:[\"x\"]}");
}

test "positions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const docs = try parse(arena.allocator(),
        \\a:
        \\  - x
        \\  - y: 1
    , &diag);
    const root = docs[0];
    try testing.expectEqual(Pos{ .line = 1, .col = 1 }, root.pos);
    const entry = root.value.map[0];
    try testing.expectEqual(Pos{ .line = 1, .col = 1 }, entry.key_pos);
    try testing.expectEqual(Pos{ .line = 2, .col = 3 }, entry.value.pos);
    const items = entry.value.value.seq;
    try testing.expectEqual(Pos{ .line = 2, .col = 5 }, items[0].pos);
    try testing.expectEqual(Pos{ .line = 3, .col = 5 }, items[1].pos);
    try testing.expectEqual(Pos{ .line = 3, .col = 8 }, items[1].value.map[0].value.pos);
}

test "indentation errors" {
    try expectSyntax("a: 1\n  b: 2\n", 2, 3, "unexpected indentation");
    try expectSyntax("a:\n    b: 1\n  c: 2\n", 3, 3, "unexpected indentation");
    try expectSyntax("- a\n  - b\n", 2, 3, "unexpected indentation");
    try expectSyntax("a:\n\tb: 1\n", 2, 1, "tabs are not allowed for indentation");
    try expectSyntax("a: 1\n- b\n", 2, 1, "expected 'key: value', found a sequence item");
}

test "mapping errors" {
    try expectSyntax("a: 1\na: 2\n", 2, 1, "duplicate key 'a'");
    try expectSyntax("a: b: c\n", 1, 5, "unexpected ': ' in a plain value; quote the value");
    try expectSyntax(": x\n", 1, 1, "empty mapping key");
    try expectSyntax("a: - b\n", 1, 4, "a sequence cannot start on the same line as its key");
    try expectSyntax("a: 1\nplain\n", 2, 1, "expected 'key: value'");
    try expectSyntax("x\ny\n", 2, 1, "unexpected content; separate documents with '---'");
}

test "unsupported features are reported" {
    try expectSyntax("a: &x 1\n", 1, 4, "anchors ('&') are not supported");
    try expectSyntax("a: *x\n", 1, 4, "aliases ('*') are not supported");
    try expectSyntax("a: !!str 1\n", 1, 4, "tags ('!') are not supported");
    try expectSyntax("%YAML 1.2\n", 1, 1, "directives ('%') are not supported");
    try expectSyntax("? a\n", 1, 1, "complex keys ('? ') are not supported");
    try expectSyntax("--- x\n", 1, 5, "unexpected 'x', expected end of line");
}

test "nesting depth is bounded" {
    var buf: [2 * (max_depth + 1) + 1]u8 = undefined;
    for (0..max_depth + 1) |k| @memcpy(buf[2 * k ..][0..2], "- ");
    buf[buf.len - 1] = 'x';
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(error.Syntax, parse(arena.allocator(), &buf, &diag));
    try testing.expectEqualStrings("nesting is deeper than 64 levels", diag.message);
}

/// Parse arbitrary input and check the result is well-formed either way.
fn checkParse(src: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: Diagnostic = .{};
    const lines = std.mem.countScalar(u8, src, '\n') + 1;
    const docs = parse(arena.allocator(), src, &diag) catch |err| switch (err) {
        error.Syntax => {
            try testing.expect(diag.message.len > 0);
            try testing.expect(diag.pos.line >= 1 and diag.pos.line <= lines);
            try testing.expect(diag.pos.col >= 1);
            return;
        },
        error.OutOfMemory => return err,
    };
    for (docs) |doc| try checkNode(doc, lines, 0);
}

fn checkNode(node: Node, lines: usize, depth: usize) !void {
    try testing.expect(depth <= max_depth);
    try testing.expect(node.pos.line >= 1 and node.pos.line <= lines and node.pos.col >= 1);
    switch (node.value) {
        .null => {},
        .scalar => |s| try testing.expect(s.text.len > 0 or s.style != .plain),
        .seq => |items| for (items) |item| try checkNode(item, lines, depth + 1),
        .map => |entries| for (entries, 0..) |e, k| {
            try testing.expect(e.key.len > 0);
            for (entries[0..k]) |prev| try testing.expect(!std.mem.eql(u8, prev.key, e.key));
            try checkNode(e.value, lines, depth + 1);
        },
    }
}

test "fuzz: raw bytes" {
    try testing.fuzz({}, fuzzRaw, .{});
}

fn fuzzRaw(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [512]u8 = undefined;
    try checkParse(buf[0..smith.slice(&buf)]);
}

test "fuzz: YAML-like token soup" {
    try testing.fuzz({}, fuzzTokens, .{});
}

/// Inputs assembled from YAML fragments so the fuzzer reaches deep structure.
fn fuzzTokens(_: void, smith: *testing.Smith) anyerror!void {
    const vocab = [_][]const u8{
        "a",    "b",        ":",      ": ",           "- ", "-",      " ",      "  ",     "\n",      "\n  ",
        "#c",   " #c",      "---",    "...",          "~",  "\t",     "\r\n",   "x: y\n", "- z\n",   "  - w\n",
        "k:\n", "\"",       "'",      "[",            "{",  "|",      ">",      "&a",     "*a",      "!t",
        "?",    "? ",       "null",   "\xEF\xBB\xBF", "%",  "@",      ",",      "\\",     "\\u00e9", "\\x4",
        "''",   "\"k\": ",  "'v'",    "]",            "}",  "[a, b]", "{k: v}", "{{",     "|-",      ">+",
        "|2",   "  text\n", "a: |\n",
    };
    var buf: [512]u8 = undefined;
    var len: usize = 0;
    while (!smith.eos()) {
        const tok = vocab[smith.index(vocab.len)];
        if (len + tok.len > buf.len) break;
        @memcpy(buf[len..][0..tok.len], tok);
        len += tok.len;
    }
    try checkParse(buf[0..len]);
}
