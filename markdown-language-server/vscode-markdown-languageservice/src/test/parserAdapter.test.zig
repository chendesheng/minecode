// Native parser-adapter tests. The upstream service accepts an injected
// parser, so these cases verify the markdown-it-shaped token subset and line
// maps the ported algorithms consume rather than porting a markdown-it test.

const std = @import("std");
const testing = std.testing;
const parser_adapter = @import("../../../parserAdapter.zig");
const parse = parser_adapter.parse;
const TextDocument = @import("../types/textDocument.zig").TextDocument;
const parser = @import("../parser.zig");
const Token = parser.Token;
const TokenType = parser.TokenType;

fn findToken(tokens: []const Token, token_type: TokenType) ?*const Token {
    for (tokens) |*token| if (token.type == token_type) return token;
    return null;
}

test "parser adapter: ATX and setext headings carry markdown-it-shaped maps" {
    const source =
        "# One\n" ++
        "text\n\n" ++
        "Two\n" ++
        "---\n";
    var document = try TextDocument.init(testing.allocator, "file:///test.md", "markdown", 1, source);
    defer document.deinit();
    var parsed = try parse(testing.allocator, &document);
    defer parsed.deinit();

    var heading_count: usize = 0;
    for (parsed.tokens) |token| {
        if (token.type != .heading_open) continue;
        heading_count += 1;
        if (heading_count == 1) {
            try testing.expectEqualStrings("#", token.markup);
            try testing.expectEqual(@as(usize, 0), token.map.?[0]);
            try testing.expectEqual(@as(usize, 1), token.map.?[1]);
        } else {
            try testing.expectEqualStrings("-", token.markup);
            try testing.expectEqual(@as(usize, 3), token.map.?[0]);
            try testing.expectEqual(@as(usize, 5), token.map.?[1]);
        }
    }
    try testing.expectEqual(@as(usize, 2), heading_count);
}

test "parser adapter: CRLF lines keep maps and strip line endings" {
    const source = "# One\r\n\r\ntext\r\n## Two\r\n";
    var document = try TextDocument.init(testing.allocator, "file:///test.md", "markdown", 1, source);
    defer document.deinit();
    var parsed = try parse(testing.allocator, &document);
    defer parsed.deinit();

    var heading_lines: [2]usize = undefined;
    var count: usize = 0;
    for (parsed.tokens) |token| {
        if (token.type != .heading_open) continue;
        heading_lines[count] = token.map.?[0];
        count += 1;
    }
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqual(@as(usize, 0), heading_lines[0]);
    try testing.expectEqual(@as(usize, 3), heading_lines[1]);
    try testing.expectEqualStrings("# One", document.getLine(0));
    try testing.expectEqualStrings("## Two", document.getLine(3));
}

test "parser adapter: code fences, indented code and block containers" {
    const source =
        "> quote\n" ++
        "> more\n\n" ++
        "    indented\n" ++
        "    code\n\n" ++
        "- item\n" ++
        "- item 2\n\n" ++
        "| a | b |\n" ++
        "|---|---|\n" ++
        "| c | d |\n";
    var document = try TextDocument.init(testing.allocator, "file:///test.md", "markdown", 1, source);
    defer document.deinit();
    var parsed = try parse(testing.allocator, &document);
    defer parsed.deinit();

    const blockquote = findToken(parsed.tokens, .blockquote_open).?;
    try testing.expectEqual(@as(usize, 0), blockquote.map.?[0]);
    try testing.expectEqual(@as(usize, 2), blockquote.map.?[1]);

    const indented = findToken(parsed.tokens, .code_block).?;
    try testing.expectEqual(@as(usize, 3), indented.map.?[0]);
    try testing.expectEqual(@as(usize, 5), indented.map.?[1]);

    const item = findToken(parsed.tokens, .list_item_open).?;
    try testing.expectEqual(@as(usize, 6), item.map.?[0]);

    const table = findToken(parsed.tokens, .table_open).?;
    try testing.expectEqual(@as(usize, 9), table.map.?[0]);
    try testing.expectEqual(@as(usize, 12), table.map.?[1]);
}

test "parser adapter: fenced code inside a container and region markers" {
    const source =
        "> ~~~ts\n" ++
        "> a\n" ++
        "> ~~~\n\n" ++
        "<!-- #region -->\n" ++
        "text\n" ++
        "<!-- #endregion -->\n";
    var document = try TextDocument.init(testing.allocator, "file:///test.md", "markdown", 1, source);
    defer document.deinit();
    var parsed = try parse(testing.allocator, &document);
    defer parsed.deinit();

    const fence = findToken(parsed.tokens, .fence).?;
    try testing.expectEqual(@as(usize, 0), fence.map.?[0]);
    try testing.expectEqual(@as(usize, 3), fence.map.?[1]);

    var regions: usize = 0;
    for (parsed.tokens) |token| {
        if (token.type == .html_block and std.mem.startsWith(u8, std.mem.trimStart(u8, token.content, " \t"), "<!--")) {
            regions += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), regions);
}

test "parser adapter: no-link ranges exclude fenced blocks and inline code" {
    const source =
        "```md\n" ++
        "[inside]: http://example.com\n" ++
        "```\n\n" ++
        "`[inline]: http://example.com`\n";
    var document = try TextDocument.init(testing.allocator, "file:///test.md", "markdown", 1, source);
    defer document.deinit();
    var parsed = try parse(testing.allocator, &document);
    defer parsed.deinit();

    try testing.expect(parsed.no_link_ranges.contains(.{ .line = 1, .character = 0 }));
    try testing.expect(parsed.no_link_ranges.contains(.{ .line = 4, .character = 1 }));
    try testing.expect(!parsed.no_link_ranges.contains(.{ .line = 3, .character = 0 }));
}
