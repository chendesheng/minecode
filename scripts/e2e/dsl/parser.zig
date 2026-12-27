//! Zero-backtracking LL(2) recursive-descent parser for the Minecode E2E DSL.
const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("lexer.zig");
const Allocator = std.mem.Allocator;
const Token = lexer.Token;
const Tag = lexer.Tag;

const Parser = struct {
    a: Allocator,
    source: ast.Str,
    tokens: []const Token,
    pos: usize = 0,
    at: *lexer.Location,

    fn peek(self: *const Parser, offset: usize) Token {
        const idx = self.pos + offset;
        if (idx >= self.tokens.len) return self.tokens[self.tokens.len - 1];
        return self.tokens[idx];
    }

    fn setAt(self: *Parser, span: ast.Span) void {
        self.at.* = .{
            .line = span.line,
            .col = span.col,
            .source = ast.lineSlice(self.source, span.line),
        };
    }

    fn advance(self: *Parser) Token {
        const tok = self.peek(0);
        if (self.pos + 1 < self.tokens.len) self.pos += 1;
        return tok;
    }

    fn expectTag(self: *Parser, tag: Tag) !Token {
        const tok = self.peek(0);
        self.setAt(tok.span);
        if (tok.tag != tag) return switch (tag) {
            .rparen => error.ExpectedClosingParenthesis,
            .rbrace => error.ExpectedClosingBrace,
            .rbracket => error.ExpectedClosingBracket,
            .lparen => error.ExpectedOpeningParenthesis,
            .lbrace => error.ExpectedOpeningBrace,
            .colon => error.ExpectedColon,
            .comma => error.ExpectedComma,
            .ident => error.ExpectedIdentifier,
            .string => error.ExpectedString,
            .assign => error.ExpectedEquals,
            else => error.UnexpectedToken,
        };
        return self.advance();
    }

    fn skipNewlines(self: *Parser) void {
        while (self.peek(0).tag == .newline) _ = self.advance();
    }

    fn allocExpr(self: *Parser, expr: ast.Expr) !*const ast.Expr {
        const ptr = try self.a.create(ast.Expr);
        ptr.* = expr;
        return ptr;
    }

    fn parseScript(self: *Parser) !ast.Script {
        self.skipNewlines();
        const stmts = try self.parseStmtList(.eof);
        if (self.peek(0).tag != .eof) {
            self.setAt(self.peek(0).span);
            return error.UnexpectedToken;
        }
        return .{ .source = self.source, .stmts = stmts };
    }

    fn parseStmtList(self: *Parser, stop: Tag) ![]const ast.Stmt {
        var stmts: std.ArrayList(ast.Stmt) = .empty;
        self.skipNewlines();
        while (self.peek(0).tag != stop and self.peek(0).tag != .eof) {
            const stmt = try self.parseStmt();
            try stmts.append(self.a, stmt);
            if (self.peek(0).tag == stop or self.peek(0).tag == .eof) break;
            if (self.peek(0).tag != .newline) {
                self.setAt(self.peek(0).span);
                return error.ExpectedNewline;
            }
            self.skipNewlines();
        }
        return stmts.items;
    }

    fn parseStmt(self: *Parser) anyerror!ast.Stmt {
        const tok = self.peek(0);
        self.setAt(tok.span);
        return switch (tok.tag) {
            .kw_expect => .{ .expect = try self.parseExpectStmt() },
            .kw_fswatch => .{ .fswatch = try self.parseFsWatchStmt() },
            else => {
                const expr = try self.parsePostfixExpr();
                return switch (expr) {
                    .call => |call| .{ .call = call },
                    else => {
                        self.setAt(expr.span());
                        return error.ExpectedCallStatement;
                    },
                };
            },
        };
    }

    fn parseExpectStmt(self: *Parser) !ast.ExpectStmt {
        const kw = self.advance();
        var opts: []const ast.KwArg = &.{};
        // LL(2) disambiguation: `(` followed by `ident =` is always expect options,
        // never a parenthesized expression (the DSL has no assignment expression).
        if (self.peek(0).tag == .lparen and self.peek(1).tag == .ident and self.peek(2).tag == .assign) {
            _ = self.advance();
            var list: std.ArrayList(ast.KwArg) = .empty;
            while (self.peek(0).tag != .rparen) {
                const name = try self.expectTag(.ident);
                _ = try self.expectTag(.assign);
                const val = try self.parseExpr();
                try list.append(self.a, .{ .span = name.span, .name = name.text, .value = val });
                if (self.peek(0).tag == .comma) {
                    _ = self.advance();
                    if (self.peek(0).tag == .rparen) break;
                } else break;
            }
            if (list.items.len == 0) return error.EmptyExpectOptions;
            _ = try self.expectTag(.rparen);
            opts = list.items;
        }
        var exprs: std.ArrayList(ast.Expr) = .empty;
        var is_block = false;
        if (self.peek(0).tag == .lbrace) {
            is_block = true;
            _ = self.advance();
            self.skipNewlines();
            while (self.peek(0).tag != .rbrace and self.peek(0).tag != .eof) {
                try exprs.append(self.a, try self.parseExpr());
                if (self.peek(0).tag == .rbrace) break;
                if (self.peek(0).tag != .newline) {
                    self.setAt(self.peek(0).span);
                    return error.ExpectedNewline;
                }
                self.skipNewlines();
            }
            _ = try self.expectTag(.rbrace);
            if (exprs.items.len == 0) {
                self.setAt(kw.span);
                return error.EmptyExpectBlock;
            }
        } else {
            try exprs.append(self.a, try self.parseExpr());
        }
        return .{ .span = kw.span, .is_block = is_block, .opts = opts, .exprs = exprs.items };
    }

    fn parseFsWatchStmt(self: *Parser) !ast.FsWatchStmt {
        const kw = self.advance();
        _ = try self.expectTag(.lparen);
        const dir = try self.parseExpr();
        _ = try self.expectTag(.comma);
        const log = try self.parseExpr();
        if (self.peek(0).tag == .comma) _ = self.advance();
        _ = try self.expectTag(.rparen);
        _ = try self.expectTag(.lbrace);
        const body = try self.parseStmtList(.rbrace);
        _ = try self.expectTag(.rbrace);
        return .{ .span = kw.span, .dir = dir, .log = log, .body = body };
    }

    fn parseExpr(self: *Parser) anyerror!ast.Expr {
        return self.parseOrExpr();
    }

    fn parseOrExpr(self: *Parser) anyerror!ast.Expr {
        var left = try self.parseAndExpr();
        while (self.peek(0).tag == .kw_or) {
            const op_tok = self.advance();
            const right = try self.parseAndExpr();
            const lhs = try self.allocExpr(left);
            const rhs = try self.allocExpr(right);
            left = .{ .binary = .{
                .span = op_tok.span,
                .op = .@"or",
                .left = lhs,
                .right = rhs,
            } };
        }
        return left;
    }

    fn parseAndExpr(self: *Parser) anyerror!ast.Expr {
        var left = try self.parseNotExpr();
        while (self.peek(0).tag == .kw_and) {
            const op_tok = self.advance();
            const right = try self.parseNotExpr();
            const lhs = try self.allocExpr(left);
            const rhs = try self.allocExpr(right);
            left = .{ .binary = .{
                .span = op_tok.span,
                .op = .@"and",
                .left = lhs,
                .right = rhs,
            } };
        }
        return left;
    }

    fn parseNotExpr(self: *Parser) anyerror!ast.Expr {
        if (self.peek(0).tag == .kw_not) {
            const tok = self.advance();
            const operand = try self.parseNotExpr();
            return .{ .unary = .{
                .span = tok.span,
                .op = .not,
                .operand = try self.allocExpr(operand),
            } };
        }
        return self.parseCmpExpr();
    }

    fn parseCmpExpr(self: *Parser) anyerror!ast.Expr {
        const left = try self.parsePostfixExpr();
        const tok = self.peek(0);
        const op: ?ast.BinaryOp = switch (tok.tag) {
            .eq => .eq,
            .ne => .ne,
            .lt => .lt,
            .le => .le,
            .gt => .gt,
            .ge => .ge,
            .kw_contains => .contains,
            .kw_matches => .matches,
            .kw_not => switch (self.peek(1).tag) {
                .kw_contains => .not_contains,
                .kw_matches => .not_matches,
                else => null,
            },
            else => null,
        };
        if (op) |bin_op| {
            _ = self.advance();
            if (bin_op == .not_contains or bin_op == .not_matches) _ = self.advance();
            const right = try self.parsePostfixExpr();
            return .{ .binary = .{
                .span = tok.span,
                .op = bin_op,
                .left = try self.allocExpr(left),
                .right = try self.allocExpr(right),
            } };
        }
        return left;
    }

    fn parsePostfixExpr(self: *Parser) anyerror!ast.Expr {
        var expr = try self.parsePrimary();
        while (true) {
            switch (self.peek(0).tag) {
                .dot => {
                    _ = self.advance();
                    const name = try self.expectTag(.ident);
                    const target = try self.allocExpr(expr);
                    expr = .{ .member = .{
                        .span = name.span,
                        .target = target,
                        .name = name.text,
                    } };
                },
                .lparen => {
                    const open = self.advance();
                    var pos_args: std.ArrayList(ast.Expr) = .empty;
                    var kw_args: std.ArrayList(ast.KwArg) = .empty;
                    var seen_kw = false;
                    while (self.peek(0).tag != .rparen) {
                        if (self.peek(0).tag == .ident and self.peek(1).tag == .assign) {
                            seen_kw = true;
                            const k = self.advance();
                            _ = self.advance();
                            const v = try self.parseExpr();
                            try kw_args.append(self.a, .{ .span = k.span, .name = k.text, .value = v });
                        } else {
                            if (seen_kw) {
                                self.setAt(self.peek(0).span);
                                return error.PositionalAfterKeyword;
                            }
                            try pos_args.append(self.a, try self.parseExpr());
                        }
                        if (self.peek(0).tag == .comma) {
                            _ = self.advance();
                            if (self.peek(0).tag == .rparen) break;
                        } else break;
                    }
                    _ = try self.expectTag(.rparen);
                    const callee = try self.allocExpr(expr);
                    expr = .{ .call = .{
                        .span = open.span,
                        .callee = callee,
                        .pos_args = pos_args.items,
                        .kw_args = kw_args.items,
                    } };
                },
                else => return expr,
            }
        }
    }

    fn parsePrimary(self: *Parser) anyerror!ast.Expr {
        const tok = self.peek(0);
        self.setAt(tok.span);
        return switch (tok.tag) {
            .string => blk: {
                _ = self.advance();
                break :blk .{ .literal = .{ .span = tok.span, .value = .{ .string = tok.payload.string } } };
            },
            .int => blk: {
                _ = self.advance();
                break :blk .{ .literal = .{ .span = tok.span, .value = .{ .int = tok.payload.int } } };
            },
            .float => blk: {
                _ = self.advance();
                break :blk .{ .literal = .{ .span = tok.span, .value = .{ .float = tok.payload.float } } };
            },
            .duration => blk: {
                _ = self.advance();
                break :blk .{ .literal = .{ .span = tok.span, .value = .{ .duration_ms = tok.payload.duration_ms } } };
            },
            .kw_true => blk: {
                _ = self.advance();
                break :blk .{ .literal = .{ .span = tok.span, .value = .{ .bool = true } } };
            },
            .kw_false => blk: {
                _ = self.advance();
                break :blk .{ .literal = .{ .span = tok.span, .value = .{ .bool = false } } };
            },
            .kw_null => blk: {
                _ = self.advance();
                break :blk .{ .literal = .{ .span = tok.span, .value = .null } };
            },
            .selector => blk: {
                _ = self.advance();
                break :blk .{ .literal = .{ .span = tok.span, .value = .{ .selector = tok.payload.selector } } };
            },
            .ident => blk: {
                _ = self.advance();
                break :blk .{ .ident = .{ .span = tok.span, .name = tok.text } };
            },
            .lbracket => blk: {
                _ = self.advance();
                var items: std.ArrayList(ast.Expr) = .empty;
                while (self.peek(0).tag != .rbracket) {
                    try items.append(self.a, try self.parseExpr());
                    if (self.peek(0).tag == .comma) {
                        _ = self.advance();
                        if (self.peek(0).tag == .rbracket) break;
                    } else break;
                }
                _ = try self.expectTag(.rbracket);
                break :blk .{ .literal = .{ .span = tok.span, .value = .{ .list = items.items } } };
            },
            .lbrace => blk: {
                _ = self.advance();
                self.skipNewlines();
                var entries: std.ArrayList(ast.MapEntry) = .empty;
                while (self.peek(0).tag != .rbrace) {
                    const key = try self.expectTag(.string);
                    _ = try self.expectTag(.colon);
                    const val = try self.parseExpr();
                    try entries.append(self.a, .{ .span = key.span, .key = key.payload.string, .value = val });
                    self.skipNewlines();
                    if (self.peek(0).tag == .comma) {
                        _ = self.advance();
                        self.skipNewlines();
                        if (self.peek(0).tag == .rbrace) break;
                    } else break;
                }
                _ = try self.expectTag(.rbrace);
                break :blk .{ .literal = .{ .span = tok.span, .value = .{ .map = entries.items } } };
            },
            .lparen => blk: {
                _ = self.advance();
                const inner = try self.parseExpr();
                _ = try self.expectTag(.rparen);
                break :blk inner;
            },
            else => error.UnexpectedToken,
        };
    }
};

pub fn parse(a: Allocator, source: ast.Str, tokens: []const Token, at: *lexer.Location) !ast.Script {
    var p = Parser{ .a = a, .source = source, .tokens = tokens, .at = at };
    return p.parseScript();
}

test "parser disambiguates expect options vs parenthesized expressions and blocks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var at: lexer.Location = .{};
    const src =
        \\app.launch("a.txt", cols=120)
        \\expect (screen(.editor) contains "a" or screen(.editor) contains "b")
        \\expect(timeout=45s) process("ts").running
        \\expect(for=2s) not process("ts").running
        \\expect(timeout=30s) {
        \\    screen(.editor) contains "a"
        \\    screen(.editor) not contains "b"
        \\}
    ;
    const toks = try lexer.tokenize(a, src, &at);
    const script = try parse(a, src, toks, &at);
    try std.testing.expectEqual(@as(usize, 5), script.stmts.len);
    try std.testing.expectEqual(@as(usize, 0), script.stmts[1].expect.opts.len);
    try std.testing.expect(script.stmts[1].expect.exprs[0] == .binary);
    try std.testing.expectEqual(ast.BinaryOp.@"or", script.stmts[1].expect.exprs[0].binary.op);
    try std.testing.expectEqual(@as(usize, 1), script.stmts[2].expect.opts.len);
    try std.testing.expectEqualStrings("timeout", script.stmts[2].expect.opts[0].name);
    try std.testing.expectEqualStrings("for", script.stmts[3].expect.opts[0].name);
    try std.testing.expectEqual(@as(usize, 2), script.stmts[4].expect.exprs.len);
}
