// Port of `extensions/markdown-language-features/src/languageFeatures/copyFiles/smartDropOrPaste.ts`.
//
// Upstream queries the injected Markdown-it engine for a token stream and runs
// a fixed set of regular expressions over the selected line. This port keeps
// the same decisions, but:
// - the parser is a narrow `IMdParser` callback returning only the block token
//   kinds and line maps the smart-paste check reads;
// - the regular expressions are hand-written scanners (the terminal has no
//   regex engine), preserving the upstream match spans and whole-line rules.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uri_mod = @import("../../util/uri.zig");
const schemes = @import("../../util/schemes.zig");
const cancellation = @import("../../util/cancellation.zig");
const text_document = @import("../../types/textDocument.zig");
const ITextDocument = text_document.ITextDocument;
const Range = text_document.Range;

pub const InsertMarkdownLink = enum {
    always,
    smartWithSelection,
    smart,
    never,
};

/// markdown-it token types whose range may contain the cursor without
/// disabling smart paste. The native parser adapter emits the same subset via
/// `collectSmartSelect`; other block tokens (`fence`, `code_block`,
/// `html_block`, frontmatter, math) are not textual.
pub const TokenType = enum {
    paragraph_open,
    inline_,
    heading_open,
    ordered_list_open,
    bullet_list_open,
    list_item_open,
    blockquote_open,
    code_block,
    fence,
    html_block,
    yaml_frontmatter,
    toml_frontmatter,
    math_block,
    other,
};

pub const Token = struct {
    type: TokenType,
    /// markdown-it's half-open `[start, end)` line map.
    map: ?[2]usize = null,
};

pub const TokenizeFn = *const fn (
    context: *const anyopaque,
    arena: Allocator,
    doc: *const ITextDocument,
) anyerror![]const Token;

pub const IMdParser = struct {
    context: *const anyopaque,
    tokenize_fn: TokenizeFn,

    pub fn tokenize(self: IMdParser, arena: Allocator, doc: *const ITextDocument) anyerror![]const Token {
        return self.tokenize_fn(self.context, arena, doc);
    }
};

fn isTextToken(token_type: TokenType) bool {
    return switch (token_type) {
        .paragraph_open, .inline_, .heading_open, .ordered_list_open, .bullet_list_open, .list_item_open, .blockquote_open => true,
        else => false,
    };
}

pub fn shouldInsertMarkdownLinkByDefault(
    arena: Allocator,
    parser: IMdParser,
    doc: *const ITextDocument,
    paste_url_setting: InsertMarkdownLink,
    ranges: []const Range,
    token: cancellation.CancellationToken,
) anyerror!bool {
    switch (paste_url_setting) {
        .always => return true,
        .smart => return checkSmart(arena, parser, doc, ranges, token),
        .smartWithSelection => {
            var has_non_empty = false;
            for (ranges) |range| {
                if (hasNonWhitespace(doc.getText(range))) {
                    has_non_empty = true;
                    break;
                }
            }
            if (!has_non_empty) return false;
            return checkSmart(arena, parser, doc, ranges, token);
        },
        .never => return false,
    }
}

fn checkSmart(
    arena: Allocator,
    parser: IMdParser,
    doc: *const ITextDocument,
    ranges: []const Range,
    token: cancellation.CancellationToken,
) anyerror!bool {
    for (ranges) |range| {
        if (!try shouldSmartPasteForSelection(arena, parser, doc, range, token)) return false;
    }
    return true;
}

fn hasNonWhitespace(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n\x0b\x0c").len > 0;
}

fn shouldSmartPasteForSelection(
    arena: Allocator,
    parser: IMdParser,
    doc: *const ITextDocument,
    selected_range: Range,
    token: cancellation.CancellationToken,
) anyerror!bool {
    if (selected_range.start.line != selected_range.end.line) return false;

    const range_text = doc.getText(selected_range);
    if (try findValidUriInText(arena, range_text)) |_| return false;
    if (containsMarkdownLink(range_text)) return false;
    if (token.cancelled) return false;

    const tokens = try parser.tokenize(arena, doc);
    if (token.cancelled) return false;

    for (tokens, 0..) |current, index| {
        const map = current.map orelse continue;
        if (map[0] <= selected_range.start.line and map[1] > selected_range.start.line) {
            if (!isTextToken(current.type)) return false;
        }

        // Special case for HTML such as:
        //
        // <p>
        // |
        // </p>
        //
        // The HTML block would be created by the paste even though the cursor
        // is not currently inside a block.
        if (current.type == .html_block and map[1] == selected_range.start.line) {
            if (index + 1 < tokens.len) {
                if (tokens[index + 1].map) |next_map| {
                    if (next_map[0] == selected_range.end.line + 1) return false;
                }
            }
        }
    }

    const line = doc.getLine(selected_range.start.line);
    if (linePatternContains(line, selected_range.start.character)) return false;

    return true;
}

// --- hand-written equivalents of `smartPasteLineRegexes` -----------------

fn containsMarkdownLink(text: []const u8) bool {
    var cursor: usize = 0;
    while (std.mem.indexOfPos(u8, text, cursor, "](")) |close| {
        if (std.mem.indexOfScalar(u8, text[0..close], '[') != null and
            std.mem.indexOfScalar(u8, text[close + 2 ..], ')') != null)
        {
            return true;
        }
        cursor = close + 2;
    }
    return false;
}

fn isWhitespace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\r' or ch == '\n' or ch == 0x0b or ch == 0x0c;
}

const Span = struct { start: usize, end: usize };

fn spanContains(span: Span, character: usize) bool {
    return character > span.start and character < span.end;
}

fn linePatternContains(line: []const u8, character: usize) bool {
    if (isBlockLinkDefinition(line)) return true;

    var search: usize = 0;
    while (std.mem.indexOfScalarPos(u8, line, search, '[')) |open| {
        if (markdownLinkAt(line, open)) |span| {
            if (spanContains(span, character)) return true;
            search = span.end;
            continue;
        }
        search = open + 1;
    }

    search = 0;
    while (std.mem.indexOfPos(u8, line, search, "$$")) |open| {
        const close = std.mem.indexOfPos(u8, line, open + 2, "$$") orelse break;
        const span = Span{ .start = open, .end = close + 2 };
        if (spanContains(span, character)) return true;
        search = close + 2;
    }

    search = 0;
    while (std.mem.indexOfScalarPos(u8, line, search, '`')) |open| {
        const close = std.mem.indexOfScalarPos(u8, line, open + 1, '`') orelse break;
        const span = Span{ .start = open, .end = close + 1 };
        if (spanContains(span, character)) return true;
        search = close + 1;
    }

    search = 0;
    while (std.mem.indexOfScalarPos(u8, line, search, '$')) |open| {
        const close = std.mem.indexOfScalarPos(u8, line, open + 1, '$') orelse break;
        const span = Span{ .start = open, .end = close + 1 };
        if (spanContains(span, character)) return true;
        search = close + 1;
    }

    search = 0;
    while (std.mem.indexOfScalarPos(u8, line, search, '<')) |open| {
        var index = open + 1;
        while (index < line.len) : (index += 1) {
            const ch = line[index];
            if (ch == '<' or ch == '>' or isWhitespace(ch)) break;
        }
        if (index < line.len and line[index] == '>') {
            const span = Span{ .start = open, .end = index + 1 };
            if (spanContains(span, character)) return true;
            search = index + 1;
        } else {
            search = open + 1;
        }
    }

    return false;
}

/// `(\[[^\[\]]*](?:\([^\(\)]*\)|\[[^\[\]]*]))`.
fn markdownLinkAt(line: []const u8, open: usize) ?Span {
    var index = open + 1;
    while (index < line.len and line[index] != '[' and line[index] != ']') index += 1;
    if (index >= line.len or line[index] != ']') return null;

    if (index + 1 < line.len and line[index + 1] == '(') {
        var close = index + 2;
        while (close < line.len and line[close] != '(' and line[close] != ')') close += 1;
        if (close < line.len and line[close] == ')') return .{ .start = open, .end = close + 1 };
        return null;
    }
    if (index + 1 < line.len and line[index + 1] == '[') {
        var close = index + 2;
        while (close < line.len and line[close] != '[' and line[close] != ']') close += 1;
        if (close < line.len and line[close] == ']') return .{ .start = open, .end = close + 1 };
        return null;
    }
    return null;
}

/// `^[ ]{0,3}\[\w+\]:\s.*$` (whole line).
fn isBlockLinkDefinition(line: []const u8) bool {
    var index: usize = 0;
    var spaces: usize = 0;
    while (index < line.len and line[index] == ' ' and spaces < 3) : (index += 1) spaces += 1;
    if (index >= line.len or line[index] != '[') return false;
    index += 1;

    const word_start = index;
    while (index < line.len) : (index += 1) {
        const ch = line[index];
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') break;
    }
    if (index == word_start) return false;
    if (index >= line.len or line[index] != ']') return false;
    index += 1;
    if (index >= line.len or line[index] != ':') return false;
    index += 1;
    if (index >= line.len or !isWhitespace(line[index])) return false;
    return true;
}

// --- URI validation -------------------------------------------------------

const external_uri_schemes = [_][]const u8{
    schemes.Schemes.http,
    schemes.Schemes.https,
    schemes.Schemes.mailto,
    schemes.Schemes.file,
};

pub fn findValidUriInText(arena: Allocator, text: []const u8) !?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
    if (trimmed.len == 0) return null;

    // Uri must consist of a single sequence of characters without spaces, and
    // must contain a colon for the scheme (verified again below).
    for (trimmed) |ch| {
        if (isWhitespace(ch)) return null;
    }
    if (std.mem.indexOfScalar(u8, trimmed, ':') == null) return null;

    const uri = try uri_mod.parse(arena, trimmed);

    // `Uri.parse` is lenient and will return a `file:` uri even for non-uri
    // text such as `abc`; require the scheme to start the original text.
    if (uri.scheme.len == 0) return null;
    if (!std.ascii.startsWithIgnoreCase(trimmed, uri.scheme)) return null;
    if (trimmed.len <= uri.scheme.len or trimmed[uri.scheme.len] != ':') return null;

    var allowed = false;
    for (external_uri_schemes) |scheme| {
        if (std.ascii.eqlIgnoreCase(uri.scheme, scheme)) {
            allowed = true;
            break;
        }
    }
    if (!allowed) return null;

    // Some part of the uri must not be empty; this disables `http:`.
    if (uri.authority.len == 0 and uri.path.len < 2 and uri.query.len == 0 and uri.fragment.len == 0) {
        return null;
    }

    return trimmed;
}

const testing = std.testing;

test "smart paste: URI validation" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("https://www.microsoft.com/", (try findValidUriInText(arena, "\r\nhttps://www.microsoft.com/\r\n")).?);
    try testing.expect((try findValidUriInText(arena, "hello world!")) == null);
    try testing.expect((try findValidUriInText(arena, "invalid:www.microsoft.com")) == null);
    try testing.expect((try findValidUriInText(arena, "https://")) == null);
}

test "smart paste: line scanners" {
    try testing.expect(linePatternContains("[ref]: http://example.com", 4));
    try testing.expect(linePatternContains("[a](bcdef)", 4));
    try testing.expect(linePatternContains("!`x`", 2));
    try testing.expect(linePatternContains("`xyz`", 1));
    try testing.expect(linePatternContains("<>", 1));
    try testing.expect(linePatternContains("$x$", 1));
}
