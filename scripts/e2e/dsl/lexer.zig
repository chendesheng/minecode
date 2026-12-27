//! Single-pass tokenizer for the Minecode E2E DSL.
//! Handles JSON-escaped strings, Markdown-style fenced raw strings with
//! closing-fence dedent, durations, CSS-style selectors, and newline
//! suppression inside `(...)` and `[...]`.
const std = @import("std");
const ast = @import("ast.zig");
const Allocator = std.mem.Allocator;
const mem = std.mem;
const Str = ast.Str;

pub const Tag = enum {
    eof,
    newline,
    // Punctuation
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    comma,
    dot,
    colon,
    // Operators
    assign,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    // Keywords
    kw_expect,
    kw_fswatch,
    kw_not,
    kw_and,
    kw_or,
    kw_contains,
    kw_matches,
    kw_true,
    kw_false,
    kw_null,
    // Literals & identifiers
    ident,
    string,
    int,
    float,
    duration,
    selector,
};

pub const Payload = union(enum) {
    none,
    string: Str,
    int: i64,
    float: f64,
    duration_ms: u64,
    selector: ast.Selector,
};

pub const Token = struct {
    tag: Tag,
    span: ast.Span,
    text: Str,
    payload: Payload = .none,
};

pub const Location = struct {
    line: usize = 0,
    col: usize = 0,
    source: Str = "",
};

const keywords = std.StaticStringMap(Tag).initComptime(.{
    .{ "expect", .kw_expect },
    .{ "fswatch", .kw_fswatch },
    .{ "not", .kw_not },
    .{ "and", .kw_and },
    .{ "or", .kw_or },
    .{ "contains", .kw_contains },
    .{ "matches", .kw_matches },
    .{ "true", .kw_true },
    .{ "false", .kw_false },
    .{ "null", .kw_null },
});

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentCont(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isSelChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn parseRowNumber(s: Str) !usize {
    if (mem.eql(u8, s, "last")) return ast.last;
    if (s.len == 0 or s[0] == '0') return error.InvalidSelector;
    const n = std.fmt.parseInt(usize, s, 10) catch return error.InvalidSelector;
    if (n == 0) return error.InvalidSelector;
    return n;
}

pub fn tokenize(a: Allocator, source: Str, at: *Location) ![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    var pos: usize = 0;
    var line: usize = 1;
    var line_start: usize = 0;
    var paren_depth: usize = 0;
    var can_start_expr = true;

    while (pos < source.len) {
        const c = source[pos];
        if (c == ' ' or c == '\t') {
            pos += 1;
            continue;
        }
        if (c == '#') {
            while (pos < source.len and source[pos] != '\n') : (pos += 1) {}
            continue;
        }
        if (c == '\n') {
            const start = pos;
            const col = pos - line_start + 1;
            pos += 1;
            if (paren_depth == 0) {
                if (tokens.items.len > 0 and tokens.items[tokens.items.len - 1].tag != .newline) {
                    try tokens.append(a, .{
                        .tag = .newline,
                        .span = .{ .line = line, .col = col, .start = start, .end = pos },
                        .text = "\n",
                    });
                }
                can_start_expr = true;
            }
            line += 1;
            line_start = pos;
            continue;
        }

        const start = pos;
        const start_line = line;
        const start_col = pos - line_start + 1;
        at.* = .{ .line = start_line, .col = start_col, .source = ast.lineSlice(source, start_line) };

        // Fenced raw string: ```[lang]\n...\n```
        if (c == '`') {
            var fence_len: usize = 0;
            while (pos < source.len and source[pos] == '`') : (pos += 1) fence_len += 1;
            if (fence_len < 3) return error.InvalidRawString;
            // Optional language tag: [A-Za-z_][A-Za-z0-9_-]*
            if (pos < source.len and isIdentStart(source[pos])) {
                pos += 1;
                while (pos < source.len and (isIdentCont(source[pos]) or source[pos] == '-')) : (pos += 1) {}
            }
            while (pos < source.len and (source[pos] == ' ' or source[pos] == '\t')) : (pos += 1) {}
            if (pos >= source.len or source[pos] != '\n') return error.InvalidRawString;
            pos += 1;
            line += 1;
            line_start = pos;

            const body_start = pos;
            var closing_line_start: usize = 0;
            var dedent_prefix: Str = "";
            var found_close = false;

            while (pos < source.len) {
                const cur_line_start = pos;
                var ws_end = pos;
                while (ws_end < source.len and (source[ws_end] == ' ' or source[ws_end] == '\t')) : (ws_end += 1) {}
                var ticks: usize = 0;
                while (ws_end + ticks < source.len and source[ws_end + ticks] == '`') : (ticks += 1) {}
                if (ticks == fence_len) {
                    const after = ws_end + ticks;
                    const valid_after = after == source.len or switch (source[after]) {
                        '\n', ' ', '\t', ')', ',', ']', '}', '#' => true,
                        else => false,
                    };
                    if (valid_after) {
                        closing_line_start = cur_line_start;
                        dedent_prefix = source[cur_line_start..ws_end];
                        pos = after;
                        found_close = true;
                        break;
                    }
                }
                while (pos < source.len and source[pos] != '\n') : (pos += 1) {}
                if (pos < source.len and source[pos] == '\n') {
                    pos += 1;
                    line += 1;
                    line_start = pos;
                }
            }
            if (!found_close) return error.UnterminatedRawString;

            const raw_body = source[body_start..closing_line_start];
            const decoded = try dedentRawBody(a, raw_body, dedent_prefix);
            try tokens.append(a, .{
                .tag = .string,
                .span = .{ .line = start_line, .col = start_col, .start = start, .end = pos },
                .text = source[start..pos],
                .payload = .{ .string = decoded },
            });
            can_start_expr = false;
            continue;
        }

        // Quoted JSON string
        if (c == '"') {
            pos += 1;
            while (pos < source.len and source[pos] != '"') : (pos += 1) {
                if (source[pos] == '\n') return error.UnterminatedString;
                if (source[pos] == '\\') {
                    pos += 1;
                    if (pos >= source.len or source[pos] == '\n') return error.UnterminatedString;
                }
            }
            if (pos >= source.len) return error.UnterminatedString;
            pos += 1;
            const raw = source[start..pos];
            const decoded = std.json.parseFromSliceLeaky(Str, a, raw, .{}) catch return error.InvalidStringEscape;
            try tokens.append(a, .{
                .tag = .string,
                .span = .{ .line = start_line, .col = start_col, .start = start, .end = pos },
                .text = raw,
                .payload = .{ .string = decoded },
            });
            can_start_expr = false;
            continue;
        }

        // CSS-like selector in expression-start position: `.editor`, `.editor.content:2`, `:last`
        if (can_start_expr and (c == '.' or c == ':')) {
            var sel: ast.Selector = .{};
            if (c == '.') {
                pos += 1;
                const name_start = pos;
                while (pos < source.len and isSelChar(source[pos])) : (pos += 1) {}
                const name = source[name_start..pos];
                if (name.len == 0 or name[0] == '.' or name[name.len - 1] == '.' or mem.find(u8, name, "..") != null) {
                    return error.InvalidSelector;
                }
                if (!mem.eql(u8, name, "screen")) sel.test_id = name;
                if (pos < source.len and source[pos] == ':') {
                    pos += 1;
                    const row_start = pos;
                    while (pos < source.len and std.ascii.isAlphanumeric(source[pos])) : (pos += 1) {}
                    sel.row_number = try parseRowNumber(source[row_start..pos]);
                }
            } else {
                pos += 1;
                const row_start = pos;
                while (pos < source.len and std.ascii.isAlphanumeric(source[pos])) : (pos += 1) {}
                sel.row_number = try parseRowNumber(source[row_start..pos]);
            }
            if (pos < source.len and source[pos] == ':') return error.InvalidSelector;
            try tokens.append(a, .{
                .tag = .selector,
                .span = .{ .line = start_line, .col = start_col, .start = start, .end = pos },
                .text = source[start..pos],
                .payload = .{ .selector = sel },
            });
            can_start_expr = false;
            continue;
        }

        // Numbers & durations (including negative numbers in JSON/expression position)
        if (std.ascii.isDigit(c) or (c == '-' and can_start_expr and pos + 1 < source.len and std.ascii.isDigit(source[pos + 1]))) {
            const negative = c == '-';
            if (negative) pos += 1;
            while (pos < source.len and std.ascii.isDigit(source[pos])) : (pos += 1) {}
            var is_float = false;
            if (pos + 1 < source.len and source[pos] == '.' and std.ascii.isDigit(source[pos + 1])) {
                is_float = true;
                pos += 1;
                while (pos < source.len and std.ascii.isDigit(source[pos])) : (pos += 1) {}
            }
            const num_text = source[start..pos];
            // Check duration unit suffix: `ms` or `s`
            if (pos < source.len and isIdentStart(source[pos])) {
                const unit_start = pos;
                while (pos < source.len and isIdentCont(source[pos])) : (pos += 1) {}
                const unit = source[unit_start..pos];
                if (negative) return error.InvalidDuration;
                const mult: f64 = if (mem.eql(u8, unit, "ms"))
                    1.0
                else if (mem.eql(u8, unit, "s"))
                    1000.0
                else
                    return error.InvalidNumber;
                const val = std.fmt.parseFloat(f64, num_text) catch return error.InvalidDuration;
                const ms_f = val * mult;
                if (!std.math.isFinite(ms_f) or ms_f < 0 or ms_f > @as(f64, @floatFromInt(std.math.maxInt(i64) / 2))) {
                    return error.InvalidDuration;
                }
                try tokens.append(a, .{
                    .tag = .duration,
                    .span = .{ .line = start_line, .col = start_col, .start = start, .end = pos },
                    .text = source[start..pos],
                    .payload = .{ .duration_ms = @intFromFloat(@round(ms_f)) },
                });
                can_start_expr = false;
                continue;
            }
            if (is_float) {
                const val = std.fmt.parseFloat(f64, num_text) catch return error.InvalidNumber;
                if (!std.math.isFinite(val)) return error.InvalidNumber;
                try tokens.append(a, .{
                    .tag = .float,
                    .span = .{ .line = start_line, .col = start_col, .start = start, .end = pos },
                    .text = num_text,
                    .payload = .{ .float = val },
                });
            } else {
                const val = std.fmt.parseInt(i64, num_text, 10) catch return error.InvalidNumber;
                try tokens.append(a, .{
                    .tag = .int,
                    .span = .{ .line = start_line, .col = start_col, .start = start, .end = pos },
                    .text = num_text,
                    .payload = .{ .int = val },
                });
            }
            can_start_expr = false;
            continue;
        }

        // Identifiers & keywords
        if (isIdentStart(c)) {
            pos += 1;
            while (pos < source.len and isIdentCont(source[pos])) : (pos += 1) {}
            const word = source[start..pos];
            const tag = keywords.get(word) orelse .ident;
            try tokens.append(a, .{
                .tag = tag,
                .span = .{ .line = start_line, .col = start_col, .start = start, .end = pos },
                .text = word,
            });
            can_start_expr = switch (tag) {
                .kw_expect, .kw_not, .kw_and, .kw_or, .kw_contains, .kw_matches => true,
                else => false,
            };
            continue;
        }

        // Two-character operators
        if (pos + 1 < source.len) {
            const two = source[pos .. pos + 2];
            const op_tag: ?Tag = if (mem.eql(u8, two, "=="))
                .eq
            else if (mem.eql(u8, two, "!="))
                .ne
            else if (mem.eql(u8, two, "<="))
                .le
            else if (mem.eql(u8, two, ">="))
                .ge
            else
                null;
            if (op_tag) |t| {
                pos += 2;
                try tokens.append(a, .{
                    .tag = t,
                    .span = .{ .line = start_line, .col = start_col, .start = start, .end = pos },
                    .text = two,
                });
                can_start_expr = true;
                continue;
            }
        }

        // Single-character tokens
        const single_tag: Tag = switch (c) {
            '(' => blk: {
                paren_depth += 1;
                can_start_expr = true;
                break :blk .lparen;
            },
            ')' => blk: {
                if (paren_depth > 0) paren_depth -= 1;
                can_start_expr = false;
                break :blk .rparen;
            },
            '[' => blk: {
                paren_depth += 1;
                can_start_expr = true;
                break :blk .lbracket;
            },
            ']' => blk: {
                if (paren_depth > 0) paren_depth -= 1;
                can_start_expr = false;
                break :blk .rbracket;
            },
            '{' => blk: {
                can_start_expr = true;
                break :blk .lbrace;
            },
            '}' => blk: {
                can_start_expr = false;
                break :blk .rbrace;
            },
            ',' => blk: {
                can_start_expr = true;
                break :blk .comma;
            },
            '.' => blk: {
                can_start_expr = false;
                break :blk .dot;
            },
            ':' => blk: {
                can_start_expr = true;
                break :blk .colon;
            },
            '=' => blk: {
                can_start_expr = true;
                break :blk .assign;
            },
            '<' => blk: {
                can_start_expr = true;
                break :blk .lt;
            },
            '>' => blk: {
                can_start_expr = true;
                break :blk .gt;
            },
            else => return error.UnexpectedCharacter,
        };
        pos += 1;
        try tokens.append(a, .{
            .tag = single_tag,
            .span = .{ .line = start_line, .col = start_col, .start = start, .end = pos },
            .text = source[start..pos],
        });
    }

    try tokens.append(a, .{
        .tag = .eof,
        .span = .{ .line = line, .col = pos - line_start + 1, .start = pos, .end = pos },
        .text = "",
    });
    return tokens.items;
}

fn dedentRawBody(a: Allocator, body: Str, prefix: Str) !Str {
    if (prefix.len == 0 or body.len == 0) return body;
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    while (start < body.len) {
        const nl = mem.findScalarPos(u8, body, start, '\n') orelse body.len;
        const line = body[start..nl];
        const has_nl = nl < body.len;
        if (mem.trim(u8, line, " \t").len == 0) {
            if (has_nl) try out.append(a, '\n');
        } else {
            if (!mem.startsWith(u8, line, prefix)) return error.InsufficientBlockIndent;
            try out.appendSlice(a, line[prefix.len..]);
            if (has_nl) try out.append(a, '\n');
        }
        start = if (has_nl) nl + 1 else body.len;
    }
    return out.items;
}

test "lexer distinguishes selectors from member access" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var at: Location = .{};
    const toks = try tokenize(arena.allocator(), "expect screen(.editor.content).highlights == screen(:last).text", &at);
    try std.testing.expectEqual(Tag.kw_expect, toks[0].tag);
    try std.testing.expectEqual(Tag.ident, toks[1].tag);
    try std.testing.expectEqual(Tag.lparen, toks[2].tag);
    try std.testing.expectEqual(Tag.selector, toks[3].tag);
    try std.testing.expectEqualStrings("editor.content", toks[3].payload.selector.test_id.?);
    try std.testing.expectEqual(Tag.rparen, toks[4].tag);
    try std.testing.expectEqual(Tag.dot, toks[5].tag);
    try std.testing.expectEqual(Tag.ident, toks[6].tag);
    try std.testing.expectEqualStrings("highlights", toks[6].text);
    try std.testing.expectEqual(Tag.eq, toks[7].tag);
    try std.testing.expectEqual(Tag.ident, toks[8].tag);
    try std.testing.expectEqual(Tag.lparen, toks[9].tag);
    try std.testing.expectEqual(Tag.selector, toks[10].tag);
    try std.testing.expectEqual(@as(?Str, null), toks[10].payload.selector.test_id);
    try std.testing.expectEqual(@as(?usize, ast.last), toks[10].payload.selector.row_number);
    try std.testing.expectEqual(Tag.rparen, toks[11].tag);
    try std.testing.expectEqual(Tag.dot, toks[12].tag);
    try std.testing.expectEqual(Tag.ident, toks[13].tag);
}

test "lexer handles fenced raw strings with literal and closing-fence dedent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var at: Location = .{};
    const toks = try tokenize(arena.allocator(),
        \\file("a.py").write(```py
        \\  keep_indent()
        \\```)
        \\sh(```sh
        \\    git init -q
        \\    if true; then
        \\        echo hi
        \\    fi
        \\    ```)
        \\file("doc.md").write(````md
        \\```py
        \\print(1)
        \\```
        \\````)
    , &at);
    // Find the three string tokens that represent fenced blocks (after .write( and sh()
    var strings: std.ArrayList(Str) = .empty;
    for (toks) |t| if (t.tag == .string) try strings.append(arena.allocator(), t.payload.string);
    try std.testing.expectEqual(@as(usize, 5), strings.items.len);
    try std.testing.expectEqualStrings("  keep_indent()\n", strings.items[1]);
    try std.testing.expectEqualStrings("git init -q\nif true; then\n    echo hi\nfi\n", strings.items[2]);
    try std.testing.expectEqualStrings("```py\nprint(1)\n```\n", strings.items[4]);
}

test "lexer rejects insufficient raw-string indent and invalid durations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var at: Location = .{};
    try std.testing.expectError(error.InsufficientBlockIndent, tokenize(arena.allocator(),
        \\sh(```sh
        \\  too_short
        \\    ```)
    , &at));
    try std.testing.expectError(error.InvalidDuration, tokenize(arena.allocator(), "expect(timeout=-5s) true", &at));
    try std.testing.expectError(error.InvalidSelector, tokenize(arena.allocator(), "screen(:0)", &at));
    try std.testing.expectError(error.InvalidSelector, tokenize(arena.allocator(), "screen(.bad..id)", &at));
}
