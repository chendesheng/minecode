// Native equivalent of the markdown-it token stream consumed by
// `vscode-markdown-languageservice/src/parser.ts`.
//
// The upstream algorithms only inspect a small, stable subset of markdown-it
// tokens. `parserAdapter.zig` recreates that subset from the `markdown-zig`
// AST, including the line maps the folding and table-of-contents algorithms
// rely on. Token maps use markdown-it's half-open `[start, end)` line
// convention.

const std = @import("std");

pub const TokenType = enum {
    heading_open,
    heading_close,
    inline_,
    text,
    code_inline,
    fence,
    code_block,
    html_block,
    list_item_open,
    list_item_close,
    table_open,
    table_close,
    blockquote_open,
    blockquote_close,
};

pub const Token = struct {
    type: TokenType,
    markup: []const u8 = "",
    content: []const u8 = "",
    map: ?[2]usize = null,
    children: []const Token = &.{},
};

const testing = std.testing;

test "parser tokens: region markup is carried on html_block tokens" {
    const token = Token{ .type = .html_block, .content = "<!-- #region -->", .map = .{ 2, 3 } };
    try testing.expectEqual(TokenType.html_block, token.type);
    try testing.expectEqual(@as(usize, 2), token.map.?[0]);
}
