// Port of `vscode-markdown-languageservice/src/test/smartSelect.test.ts`.
//
// Native adaptations:
// - the upstream fixture creates a markdown-it engine, TOC provider and link
//   provider; the native fixture parses with `parserAdapter.zig` and passes the
//   resulting `Parsed`, `TableOfContents` and `LinksInfo` to the provider;
// - assertions walk the parent chain like upstream `getLineage`; no LSP types
//   are involved. Positions are zero-based UTF-8 byte columns;
// - `CURSOR` markers stay in the document text, exactly as in the upstream
//   helper (`getCursorPositions` records positions without removing them), so
//   the expected character offsets remain identical;
// - upstream repeats four test names (one exact duplicate and the same list
//   cases once with spaces and once with tabs). Zig rejects duplicate test
//   names, so the repeated cases keep the upstream name plus a `(repeat)` or
//   `(tabs)` suffix; the assertions are unchanged.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../parserAdapter.zig");
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
const document_links = @import("../languageFeatures/documentLinks.zig");
const LinksInfo = document_links.LinksInfo;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const smart_select = @import("../languageFeatures/smartSelect.zig");
const SelectionRange = smart_select.SelectionRange;
const SelectionRanges = smart_select.SelectionRanges;
const workspace_mod = @import("../workspace.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;

const CURSOR = "$$CURSOR$$";
const test_file = "file:///workspace/test.md";
const workspace_roots = [_]URI{.{ .scheme = "file", .path = "/workspace" }};

const Fixture = struct {
    allocator: Allocator,
    document: TextDocument,
    parsed: parser_adapter.Parsed,
    toc: TableOfContents,
    arena: *std.heap.ArenaAllocator,
    links: LinksInfo,

    fn deinit(self: *Fixture) void {
        self.links.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.toc.deinit();
        self.parsed.deinit();
        self.document.deinit();
        self.* = undefined;
    }
};

const RangesFixture = struct {
    fixture: Fixture,
    result: SelectionRanges,

    fn deinit(self: *RangesFixture) void {
        self.result.deinit();
        self.fixture.deinit();
    }

    fn selection(self: *const RangesFixture, index: usize) !*const SelectionRange {
        return self.result.at(index) orelse error.MissingSelectionRange;
    }
};

fn cursorPositions(allocator: Allocator, contents: []const u8) ![]Position {
    var positions: std.ArrayList(Position) = .empty;
    errdefer positions.deinit(allocator);
    var line: usize = 0;
    var line_start: usize = 0;
    var index: usize = 0;
    while (index < contents.len) {
        if (std.mem.startsWith(u8, contents[index..], CURSOR)) {
            try positions.append(allocator, .{
                .line = line,
                .character = index - line_start,
            });
            index += CURSOR.len;
            continue;
        }
        if (contents[index] == '\n') {
            line += 1;
            line_start = index + 1;
        }
        index += 1;
    }
    return positions.toOwnedSlice(allocator);
}

fn getSelectionRangesForDocument(
    allocator: Allocator,
    contents: []const u8,
    positions: ?[]const Position,
) !RangesFixture {
    var document = try TextDocument.init(allocator, test_file, "markdown", 1, contents);
    errdefer document.deinit();

    var parsed = try parser_adapter.parse(allocator, &document);
    errdefer parsed.deinit();

    var toc = try toc_mod.create(allocator, parsed.tokens, &document);
    errdefer toc.deinit();

    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    const links = try document_links.compute(
        arena.allocator(),
        &document,
        &parsed.no_link_ranges,
        .{ .workspace_folders = &workspace_roots },
    );

    const all_positions = if (positions) |explicit| explicit else try cursorPositions(allocator, contents);
    defer if (positions == null) allocator.free(all_positions);

    const result = try smart_select.provideSelectionRanges(
        allocator,
        &document,
        &parsed,
        &toc,
        &links,
        all_positions,
    );

    return .{
        .fixture = .{
            .allocator = allocator,
            .document = document,
            .parsed = parsed,
            .toc = toc,
            .arena = arena,
            .links = links,
        },
        .result = result,
    };
}

fn expectNestedLineNumbers(
    allocator: Allocator,
    contents: []const u8,
    expected: []const [2]usize,
) !void {
    var fixture = try getSelectionRangesForDocument(allocator, contents, null);
    defer fixture.deinit();
    try assertNestedLineNumbersEqual(try fixture.selection(0), expected);
}

fn expectNestedRanges(
    allocator: Allocator,
    contents: []const u8,
    expected: []const [4]usize,
) !void {
    var fixture = try getSelectionRangesForDocument(allocator, contents, null);
    defer fixture.deinit();
    try assertNestedRangesEqual(try fixture.selection(0), expected);
}

fn assertNestedLineNumbersEqual(range: *const SelectionRange, expected: []const [2]usize) !void {
    var current: ?*const SelectionRange = range;
    var index: usize = 0;
    while (current) |entry| {
        try testing.expect(index < expected.len);
        try testing.expectEqual(expected[index][0], entry.range.start.line);
        try testing.expectEqual(expected[index][1], entry.range.end.line);
        current = entry.parent;
        index += 1;
    }
    try testing.expectEqual(expected.len, index);
}

fn assertNestedRangesEqual(range: *const SelectionRange, expected: []const [4]usize) !void {
    var current: ?*const SelectionRange = range;
    var index: usize = 0;
    while (current) |entry| {
        try testing.expect(index < expected.len);
        try testing.expectEqual(expected[index][0], entry.range.start.line);
        try testing.expectEqual(expected[index][1], entry.range.start.character);
        try testing.expectEqual(expected[index][2], entry.range.end.line);
        try testing.expectEqual(expected[index][3], entry.range.end.character);
        current = entry.parent;
        index += 1;
    }
    try testing.expectEqual(expected.len, index);
}

// ─── Upstream `Smart select` suite ──────────────────────────────────────────

test "Smart select single word" {
    try expectNestedLineNumbers(testing.allocator, "Hel" ++ CURSOR ++ "lo", &.{.{ 0, 0 }});
}

test "Smart select multi-line paragraph" {
    try expectNestedLineNumbers(
        testing.allocator,
        "Many of the core components and extensions to " ++ CURSOR ++ "VS Code live in their own repositories on GitHub. \n" ++
            "For example, the[node debug adapter](https://github.com/microsoft/vscode-node-debug) and the [mono debug adapter]\n" ++
            "(https://github.com/microsoft/vscode-mono-debug) have their own repositories. For a complete list, please visit the [Related Projects](https://github.com/microsoft/vscode/wiki/Related-Projects) page on our [wiki](https://github.com/microsoft/vscode/wiki).",
        &.{.{ 0, 2 }},
    );
}

test "Smart select paragraph" {
    try expectNestedLineNumbers(
        testing.allocator,
        "Many of the core components and extensions to " ++ CURSOR ++ "VS Code live in their own repositories on GitHub. For example, the [node debug adapter](https://github.com/microsoft/vscode-node-debug) and the [mono debug adapter](https://github.com/microsoft/vscode-mono-debug) have their own repositories. For a complete list, please visit the [Related Projects](https://github.com/microsoft/vscode/wiki/Related-Projects) page on our [wiki](https://github.com/microsoft/vscode/wiki).",
        &.{.{ 0, 0 }},
    );
}

test "Smart select html block" {
    try expectNestedLineNumbers(
        testing.allocator,
        "<p align=\"center\">\n" ++
            CURSOR ++ "<img alt=\"VS Code in action\" src=\"https://user-images.githubusercontent.com/1487073/58344409-70473b80-7e0a-11e9-8570-b2efc6f8fa44.png\">\n" ++
            "</p>",
        &.{.{ 0, 2 }},
    );
}

test "Smart select block quote" {
    try expectNestedLineNumbers(
        testing.allocator,
        "> b1\n" ++
            "b1 " ++ CURSOR ++ "\n" ++
            "\n" ++
            "> b2",
        &.{ .{ 1, 1 }, .{ 0, 1 } },
    );
}

test "Smart select table" {
    try expectNestedLineNumbers(
        testing.allocator,
        "a\n" ++
            "\n" ++
            "| a | b |\n" ++
            "|---|---|\n" ++
            "| 1 | 2" ++ CURSOR ++ " |\n" ++
            "| 3 | 4 |\n" ++
            "\n" ++
            "b",
        &.{ .{ 4, 4 }, .{ 4, 4 }, .{ 4, 4 }, .{ 4, 5 }, .{ 2, 5 } },
    );
}

test "Smart select header on header line" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# Header" ++ CURSOR ++ "\n" ++
            "Hello",
        &.{.{ 0, 1 }},
    );
}

test "Smart select single word w grandparent header on text line" {
    try expectNestedLineNumbers(
        testing.allocator,
        "## ParentHeader\n" ++
            "# Header\n" ++
            CURSOR ++ "Hello",
        &.{ .{ 2, 2 }, .{ 1, 2 } },
    );
}

test "Smart select html block w parent header" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# Header\n" ++
            CURSOR ++ "<p align=\"center\">\n" ++
            "<img alt=\"VS Code in action\" src=\"https://user-images.githubusercontent.com/1487073/58344409-70473b80-7e0a-11e9-8570-b2efc6f8fa44.png\">\n" ++
            "</p>",
        &.{ .{ 1, 1 }, .{ 1, 3 }, .{ 0, 3 } },
    );
}

test "Smart select fenced code block" {
    try expectNestedLineNumbers(
        testing.allocator,
        "~~~\n" ++
            "a" ++ CURSOR ++ "\n" ++
            "~~~",
        &.{.{ 0, 2 }},
    );
}

test "Smart select list" {
    try expectNestedLineNumbers(
        testing.allocator,
        "- item 1\n" ++
            "- " ++ CURSOR ++ "item 2\n" ++
            "- item 3\n" ++
            "- item 4",
        &.{ .{ 1, 1 }, .{ 0, 3 } },
    );
}

test "Smart select list with fenced code block" {
    try expectNestedLineNumbers(
        testing.allocator,
        "- item 1\n" ++
            "- ~~~\n" ++
            "  " ++ CURSOR ++ "a\n" ++
            "  ~~~\n" ++
            "- item 3\n" ++
            "- item 4",
        &.{ .{ 1, 3 }, .{ 0, 5 } },
    );
}

test "Smart select multi cursor" {
    var fixture = try getSelectionRangesForDocument(
        testing.allocator,
        "- " ++ CURSOR ++ "item 1\n" ++
            "- ~~~\n" ++
            "  a\n" ++
            "  ~~~\n" ++
            "- " ++ CURSOR ++ "item 3\n" ++
            "- item 4",
        null,
    );
    defer fixture.deinit();
    try assertNestedLineNumbersEqual(try fixture.selection(0), &.{ .{ 0, 0 }, .{ 0, 5 } });
    try assertNestedLineNumbersEqual(try fixture.selection(1), &.{ .{ 4, 4 }, .{ 0, 5 } });
}

test "Smart select nested block quotes" {
    try expectNestedLineNumbers(
        testing.allocator,
        "> item 1\n" ++
            "> item 2\n" ++
            ">> " ++ CURSOR ++ "item 3\n" ++
            ">> item 4",
        &.{ .{ 2, 2 }, .{ 2, 3 }, .{ 0, 3 } },
    );
}

test "Smart select multi nested block quotes" {
    try expectNestedLineNumbers(
        testing.allocator,
        "> item 1\n" ++
            ">> item 2\n" ++
            ">>> " ++ CURSOR ++ "item 3\n" ++
            ">>>> item 4",
        &.{ .{ 2, 2 }, .{ 2, 3 }, .{ 1, 3 }, .{ 0, 3 } },
    );
}

test "Smart select subheader content" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "content 1\n" ++
            "## sub header 1\n" ++
            CURSOR ++ "content 2\n" ++
            "# main header 2",
        &.{ .{ 3, 3 }, .{ 2, 3 }, .{ 1, 3 }, .{ 0, 3 } },
    );
}

test "Smart select subheader line" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "content 1\n" ++
            "## sub header 1" ++ CURSOR ++ "\n" ++
            "content 2\n" ++
            "# main header 2",
        &.{ .{ 2, 3 }, .{ 1, 3 }, .{ 0, 3 } },
    );
}

test "Smart select blank line" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "content 1\n" ++
            CURSOR ++ "             \n" ++
            "content 2\n" ++
            "# main header 2",
        &.{ .{ 1, 3 }, .{ 0, 3 } },
    );
}

test "Smart select line between paragraphs" {
    try expectNestedLineNumbers(
        testing.allocator,
        "paragraph 1\n" ++
            CURSOR ++ "\n" ++
            "paragraph 2",
        &.{.{ 0, 2 }},
    );
}

test "Smart select empty document" {
    const positions = [_]Position{.{ .line = 0, .character = 0 }};
    var fixture = try getSelectionRangesForDocument(testing.allocator, "", &positions);
    defer fixture.deinit();
    try testing.expectEqual(@as(usize, 0), fixture.result.count());
}

test "Smart select fenced code block then list then subheader content then subheader then header content then header" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "content 1\n" ++
            "## sub header 1\n" ++
            "- item 1\n" ++
            "- ~~~\n" ++
            "  " ++ CURSOR ++ "a\n" ++
            "  ~~~\n" ++
            "- item 3\n" ++
            "- item 4\n" ++
            "\n" ++
            "more content\n" ++
            "# main header 2",
        &.{ .{ 4, 6 }, .{ 3, 8 }, .{ 3, 10 }, .{ 2, 10 }, .{ 1, 10 }, .{ 0, 10 } },
    );
}

test "Smart select list with one element without selecting child subheader" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "- list " ++ CURSOR ++ "\n" ++
            "\n" ++
            "## sub header\n" ++
            "\n" ++
            "content 2\n" ++
            "# main header 2",
        &.{ .{ 2, 2 }, .{ 1, 3 }, .{ 1, 6 }, .{ 0, 6 } },
    );
}

test "Smart select content under header then subheaders and their content" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main " ++ CURSOR ++ "header 1\n" ++
            "\n" ++
            "- list\n" ++
            "paragraph\n" ++
            "## sub header\n" ++
            "\n" ++
            "content 2\n" ++
            "# main header 2",
        &.{ .{ 0, 3 }, .{ 0, 6 } },
    );
}

test "Smart select last blockquote element under header then subheaders and their content" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "> block\n" ++
            "> block\n" ++
            ">> block\n" ++
            ">> " ++ CURSOR ++ "block\n" ++
            "\n" ++
            "paragraph\n" ++
            "## sub header\n" ++
            "\n" ++
            "content 2\n" ++
            "# main header 2",
        &.{ .{ 5, 5 }, .{ 4, 5 }, .{ 2, 5 }, .{ 1, 7 }, .{ 1, 10 }, .{ 0, 10 } },
    );
}

test "Smart select content of subheader then subheader then content of main header then main header" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "> block\n" ++
            "> block\n" ++
            ">> block\n" ++
            ">> block\n" ++
            "\n" ++
            "paragraph\n" ++
            "## sub header\n" ++
            "\n" ++
            "\n" ++
            CURSOR ++ "\n" ++
            "\n" ++
            "### main header 2\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "content 2",
        &.{ .{ 11, 11 }, .{ 9, 12 }, .{ 9, 17 }, .{ 8, 17 }, .{ 1, 17 }, .{ 0, 17 } },
    );
}

test "Smart select last line content of subheader then subheader then content of main header then main header" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "> block\n" ++
            "> block\n" ++
            ">> block\n" ++
            ">> block\n" ++
            "\n" ++
            "paragraph\n" ++
            "## sub header\n" ++
            "\n" ++
            "\n" ++
            "\n" ++
            "\n" ++
            "### main header 2\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "- " ++ CURSOR ++ "content 2",
        &.{ .{ 17, 17 }, .{ 14, 17 }, .{ 13, 17 }, .{ 9, 17 }, .{ 8, 17 }, .{ 1, 17 }, .{ 0, 17 } },
    );
}

test "Smart select last line content after content of subheader then subheader then content of main header then main header" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "> block\n" ++
            "> block\n" ++
            ">> block\n" ++
            ">> block\n" ++
            "\n" ++
            "paragraph\n" ++
            "## sub header\n" ++
            "\n" ++
            "\n" ++
            "\n" ++
            "\n" ++
            "### main header 2\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "- content 2" ++ CURSOR,
        &.{ .{ 17, 17 }, .{ 14, 17 }, .{ 13, 17 }, .{ 9, 17 }, .{ 8, 17 }, .{ 1, 17 }, .{ 0, 17 } },
    );
}

test "Smart select fenced code block then list then rest of content" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "> block\n" ++
            "> block\n" ++
            ">> block\n" ++
            ">> block\n" ++
            "\n" ++
            "- paragraph\n" ++
            "- ~~~\n" ++
            "  my\n" ++
            "  " ++ CURSOR ++ "code\n" ++
            "  goes here\n" ++
            "  ~~~\n" ++
            "- content\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "- content 2",
        &.{ .{ 9, 11 }, .{ 8, 12 }, .{ 7, 17 }, .{ 1, 17 }, .{ 0, 17 } },
    );
}

test "Smart select fenced code block then list then rest of content on fenced line" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "> block\n" ++
            "> block\n" ++
            ">> block\n" ++
            ">> block\n" ++
            "\n" ++
            "- paragraph\n" ++
            "- ~~~" ++ CURSOR ++ "\n" ++
            "  my\n" ++
            "  code\n" ++
            "  goes here\n" ++
            "  ~~~\n" ++
            "- content\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "- content 2\n" ++
            "- content 2",
        &.{ .{ 8, 12 }, .{ 7, 17 }, .{ 1, 17 }, .{ 0, 17 } },
    );
}

test "Smart select without multiple ranges" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "\n" ++
            "- " ++ CURSOR ++ "paragraph\n" ++
            "- content",
        &.{ .{ 3, 3 }, .{ 3, 4 }, .{ 1, 4 }, .{ 0, 4 } },
    );
}

test "Smart select on second level of a list" {
    try expectNestedLineNumbers(
        testing.allocator,
        "* level 0\n" ++
            "   * level 1\n" ++
            "   * level 1\n" ++
            "       * level 2\n" ++
            "   * level 1\n" ++
            "   * level " ++ CURSOR ++ "1\n" ++
            "* level 0",
        &.{ .{ 5, 5 }, .{ 1, 5 }, .{ 0, 5 }, .{ 0, 6 } },
    );
}

test "Smart select on third level of a list" {
    try expectNestedLineNumbers(
        testing.allocator,
        "* level 0\n" ++
            "   * level 1\n" ++
            "   * level 1\n" ++
            "       * level " ++ CURSOR ++ "2\n" ++
            "       * level 2\n" ++
            "   * level 1\n" ++
            "   * level 1\n" ++
            "* level 0",
        &.{ .{ 3, 3 }, .{ 3, 4 }, .{ 2, 4 }, .{ 1, 6 }, .{ 0, 6 }, .{ 0, 7 } },
    );
}

test "Smart select level 2 then level 1" {
    try expectNestedLineNumbers(
        testing.allocator,
        "* level 1\n" ++
            "   * level " ++ CURSOR ++ "2\n" ++
            "   * level 2\n" ++
            "* level 1",
        &.{ .{ 1, 1 }, .{ 1, 2 }, .{ 0, 2 }, .{ 0, 3 } },
    );
}

test "Smart select last list item" {
    try expectNestedLineNumbers(
        testing.allocator,
        "- level 1\n" ++
            "- level 2\n" ++
            "- level 2\n" ++
            "- level " ++ CURSOR ++ "1",
        &.{ .{ 3, 3 }, .{ 0, 3 } },
    );
}

test "Smart select without multiple ranges (repeat)" {
    try expectNestedLineNumbers(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "\n" ++
            "- " ++ CURSOR ++ "paragraph\n" ++
            "- content",
        &.{ .{ 3, 3 }, .{ 3, 4 }, .{ 1, 4 }, .{ 0, 4 } },
    );
}

test "Smart select on second level of a list (tabs)" {
    try expectNestedLineNumbers(
        testing.allocator,
        "* level 0\n" ++
            "\t* level 1\n" ++
            "\t* level 1\n" ++
            "\t\t* level 2\n" ++
            "\t* level 1\n" ++
            "\t* level " ++ CURSOR ++ "1\n" ++
            "* level 0",
        &.{ .{ 5, 5 }, .{ 1, 5 }, .{ 0, 5 }, .{ 0, 6 } },
    );
}

test "Smart select on third level of a list (tabs)" {
    try expectNestedLineNumbers(
        testing.allocator,
        "* level 0\n" ++
            "\t* level 1\n" ++
            "\t* level 1\n" ++
            "\t\t* level " ++ CURSOR ++ "2\n" ++
            "\t\t* level 2\n" ++
            "\t* level 1\n" ++
            "\t* level 1\n" ++
            "* level 0",
        &.{ .{ 3, 3 }, .{ 3, 4 }, .{ 2, 4 }, .{ 1, 6 }, .{ 0, 6 }, .{ 0, 7 } },
    );
}

test "Smart select level 2 then level 1 (tabs)" {
    try expectNestedLineNumbers(
        testing.allocator,
        "* level 1\n" ++
            "\t* level " ++ CURSOR ++ "2\n" ++
            "\t* level 2\n" ++
            "* level 1",
        &.{ .{ 1, 1 }, .{ 1, 2 }, .{ 0, 2 }, .{ 0, 3 } },
    );
}

test "Smart select bold" {
    try expectNestedRanges(
        testing.allocator,
        "stuff here **new" ++ CURSOR ++ "item** and here",
        &.{
            .{ 0, 13, 0, 30 },
            .{ 0, 11, 0, 32 },
            .{ 0, 0, 0, 41 },
        },
    );
}

test "Smart select link inside href" {
    try expectNestedRanges(
        testing.allocator,
        "stuff here [text](https" ++ CURSOR ++ "://google.com) and here",
        &.{
            .{ 0, 18, 0, 46 },
            .{ 0, 17, 0, 47 },
            .{ 0, 11, 0, 47 },
            .{ 0, 0, 0, 56 },
        },
    );
}

test "Smart select link inside text" {
    try expectNestedRanges(
        testing.allocator,
        "stuff here [te" ++ CURSOR ++ "xt](https://google.com) and here",
        &.{
            .{ 0, 12, 0, 26 },
            .{ 0, 11, 0, 47 },
            .{ 0, 0, 0, 56 },
        },
    );
}

test "Smart select link in text under header in list" {
    try expectNestedRanges(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "- list\n" ++
            "paragraph\n" ++
            "## sub header\n" ++
            "- list\n" ++
            "- stuff here [te" ++ CURSOR ++ "xt](https://google.com) and here\n" ++
            "- list",
        &.{
            .{ 6, 14, 6, 28 },
            .{ 6, 13, 6, 49 },
            .{ 6, 0, 6, 58 },
            .{ 5, 0, 7, 6 },
            .{ 4, 0, 7, 6 },
            .{ 1, 0, 7, 6 },
            .{ 0, 0, 7, 6 },
        },
    );
}

test "Smart select link in href under header in list" {
    try expectNestedRanges(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "- list\n" ++
            "paragraph\n" ++
            "## sub header\n" ++
            "- list\n" ++
            "- stuff here [text](" ++ CURSOR ++ "https://google.com) and here\n" ++
            "- list",
        &.{
            .{ 6, 20, 6, 48 },
            .{ 6, 19, 6, 49 },
            .{ 6, 13, 6, 49 },
            .{ 6, 0, 6, 58 },
            .{ 5, 0, 7, 6 },
            .{ 4, 0, 7, 6 },
            .{ 1, 0, 7, 6 },
            .{ 0, 0, 7, 6 },
        },
    );
}

test "Smart select bold within list where multiple bold elements exists" {
    try expectNestedRanges(
        testing.allocator,
        "# main header 1\n" ++
            "\n" ++
            "- list\n" ++
            "paragraph\n" ++
            "## sub header\n" ++
            "- list\n" ++
            "- stuff here [text] **" ++ CURSOR ++ "items in here** and **here**\n" ++
            "- list",
        &.{
            .{ 6, 22, 6, 45 },
            .{ 6, 20, 6, 47 },
            .{ 6, 0, 6, 60 },
            .{ 5, 0, 7, 6 },
            .{ 4, 0, 7, 6 },
            .{ 1, 0, 7, 6 },
            .{ 0, 0, 7, 6 },
        },
    );
}

test "Smart select link in paragraph with multiple links" {
    try expectNestedRanges(
        testing.allocator,
        "This[extension](https://marketplace.visualstudio.com/items?itemName=meganrogge.template-string-converter)  addresses this [requ" ++ CURSOR ++ "est](https://github.com/microsoft/vscode/issues/56704) to convert Javascript/Typescript quotes to backticks when has been entered within a string.",
        &.{
            .{ 0, 123, 0, 140 },
            .{ 0, 122, 0, 191 },
            .{ 0, 0, 0, 283 },
        },
    );
}

test "Smart select bold link" {
    try expectNestedRanges(
        testing.allocator,
        "**[extens" ++ CURSOR ++ "ion](https://google.com)**",
        &.{
            .{ 0, 3, 0, 22 },
            .{ 0, 2, 0, 43 },
            .{ 0, 0, 0, 45 },
        },
    );
}

test "Smart select inline code block" {
    try expectNestedRanges(
        testing.allocator,
        "[`code " ++ CURSOR ++ " link`]",
        &.{
            .{ 0, 2, 0, 22 },
            .{ 0, 1, 0, 23 },
            .{ 0, 0, 0, 24 },
        },
    );
}

test "Smart select link with inline code block text" {
    try expectNestedRanges(
        testing.allocator,
        "[`code " ++ CURSOR ++ " link`](http://example.com)",
        &.{
            .{ 0, 2, 0, 22 },
            .{ 0, 1, 0, 23 },
            .{ 0, 0, 0, 44 },
        },
    );
}

test "Smart select link in checkbox list" {
    try expectNestedRanges(
        testing.allocator,
        "- [ ] [text" ++ CURSOR ++ "](https://example.com)",
        &.{
            .{ 0, 7, 0, 21 },
            .{ 0, 6, 0, 43 },
            .{ 0, 0, 0, 43 },
        },
    );
}

test "Smart select of link title" {
    try expectNestedRanges(
        testing.allocator,
        "a [text](https://example.com \"a" ++ CURSOR ++ "title\") b",
        &.{
            .{ 0, 29, 0, 47 },
            .{ 0, 9, 0, 47 },
            .{ 0, 8, 0, 48 },
            .{ 0, 2, 0, 48 },
            .{ 0, 0, 0, 50 },
        },
    );
}

test "Smart select of link with title should have extra stop with just href" {
    try expectNestedRanges(
        testing.allocator,
        "a [text](https" ++ CURSOR ++ "://example.com \"atitle\") b",
        &.{
            .{ 0, 9, 0, 38 },
            .{ 0, 9, 0, 47 },
            .{ 0, 8, 0, 48 },
            .{ 0, 2, 0, 48 },
            .{ 0, 0, 0, 50 },
        },
    );
}

test "Smart select of angle bracket link should create stops within angle bracket" {
    {
        try expectNestedRanges(
            testing.allocator,
            "a [text](<file " ++ CURSOR ++ "path>) b",
            &.{
                .{ 0, 10, 0, 29 },
                .{ 0, 9, 0, 30 },
                .{ 0, 8, 0, 31 },
                .{ 0, 2, 0, 31 },
                .{ 0, 0, 0, 33 },
            },
        );
    }
    {
        // Cursor outside of angle brackets.
        const positions = [_]Position{.{ .line = 0, .character = 9 }};
        var fixture = try getSelectionRangesForDocument(
            testing.allocator,
            "a [text](<file path>) b",
            &positions,
        );
        defer fixture.deinit();
        try assertNestedRangesEqual(try fixture.selection(0), &.{
            .{ 0, 9, 0, 20 },
            .{ 0, 8, 0, 21 },
            .{ 0, 2, 0, 21 },
            .{ 0, 0, 0, 23 },
        });
    }
    {
        // With title.
        try expectNestedRanges(
            testing.allocator,
            "a [text](<file " ++ CURSOR ++ "path> \"title\") b",
            &.{
                .{ 0, 10, 0, 29 },
                .{ 0, 9, 0, 30 },
                .{ 0, 9, 0, 38 },
                .{ 0, 8, 0, 39 },
                .{ 0, 2, 0, 39 },
                .{ 0, 0, 0, 41 },
            },
        );
    }
}

test "Smart select italic" {
    try expectNestedRanges(
        testing.allocator,
        "*some nice " ++ CURSOR ++ "text*",
        &.{
            .{ 0, 1, 0, 25 },
            .{ 0, 0, 0, 26 },
        },
    );
}

test "Smart select italic link" {
    try expectNestedRanges(
        testing.allocator,
        "*[extens" ++ CURSOR ++ "ion](https://google.com)*",
        &.{
            .{ 0, 2, 0, 21 },
            .{ 0, 1, 0, 42 },
            .{ 0, 0, 0, 43 },
        },
    );
}

test "Smart select italic on end" {
    try expectNestedRanges(
        testing.allocator,
        "*word1 word2 word3" ++ CURSOR ++ "*",
        &.{
            .{ 0, 1, 0, 28 },
            .{ 0, 0, 0, 29 },
        },
    );
}

test "Smart select italic then bold" {
    try expectNestedRanges(
        testing.allocator,
        "outer text **bold words *italic " ++ CURSOR ++ " words* bold words** outer text",
        &.{
            .{ 0, 25, 0, 48 },
            .{ 0, 24, 0, 49 },
            .{ 0, 13, 0, 60 },
            .{ 0, 11, 0, 62 },
            .{ 0, 0, 0, 73 },
        },
    );
}

test "Smart select bold then italic" {
    try expectNestedRanges(
        testing.allocator,
        "outer text *italic words **bold " ++ CURSOR ++ " words** italic words* outer text",
        &.{
            .{ 0, 27, 0, 48 },
            .{ 0, 25, 0, 50 },
            .{ 0, 12, 0, 63 },
            .{ 0, 11, 0, 64 },
            .{ 0, 0, 0, 75 },
        },
    );
}

test "Third level header from release notes" {
    try expectNestedRanges(
        testing.allocator,
        "---\n" ++
            "Order: 60\n" ++
            "TOCTitle: October 2020\n" ++
            "PageTitle: Visual Studio Code October 2020\n" ++
            "MetaDescription: Learn what is new in the Visual Studio Code October 2020 Release (1.51)\n" ++
            "MetaSocialImage: 1_51/release-highlights.png\n" ++
            "Date: 2020-11-6\n" ++
            "DownloadVersion: 1.51.1\n" ++
            "---\n" ++
            "# October 2020 (version 1.51)\n" ++
            "\n" ++
            "**Update 1.51.1**: The update addresses these [issues](https://github.com/microsoft/vscode/issues?q=is%3Aissue+milestone%3A%22October+2020+Recovery%22+is%3Aclosed+).\n" ++
            "\n" ++
            "<!-- DOWNLOAD_LINKS_PLACEHOLDER -->\n" ++
            "\n" ++
            "---\n" ++
            "\n" ++
            "Welcome to the October 2020 release of Visual Studio Code. As announced in the [October iteration plan](https://github.com/microsoft/vscode/issues/108473), we focused on housekeeping GitHub issues and pull requests as documented in our issue grooming guide.\n" ++
            "\n" ++
            "We also worked with our partners at GitHub on GitHub Codespaces, which ended up being more involved than originally anticipated. To that end, we'll continue working on housekeeping for part of the November iteration.\n" ++
            "\n" ++
            "During this housekeeping milestone, we also addressed several feature requests and community [pull requests](#thank-you). Read on to learn about new features and settings.\n" ++
            "\n" ++
            "## Workbench\n" ++
            "\n" ++
            "### More prominent pinned tabs\n" ++
            "\n" ++
            CURSOR ++ "Pinned tabs will now always show their pin icon, even while inactive, to make them easier to identify. If an editor is both pinned and contains unsaved changes, the icon reflects both states.\n" ++
            "\n" ++
            "![Inactive pinned tabs showing pin icons](images/1_51/pinned-tabs.png)",
        &.{
            .{ 27, 0, 27, 201 },
            .{ 26, 0, 29, 70 },
            .{ 25, 0, 29, 70 },
            .{ 24, 0, 29, 70 },
            .{ 23, 0, 29, 70 },
            .{ 10, 0, 29, 70 },
            .{ 9, 0, 29, 70 },
        },
    );
}

test "Smart select of link definition in ref name" {
    try expectNestedRanges(
        testing.allocator,
        "[a" ++ CURSOR ++ "]: http://example.com",
        &.{
            .{ 0, 1, 0, 12 },
            .{ 0, 0, 0, 33 },
        },
    );
}

test "Smart select of link definition in target" {
    try expectNestedRanges(
        testing.allocator,
        "[a]: http" ++ CURSOR ++ "://example.com",
        &.{
            .{ 0, 5, 0, 33 },
            .{ 0, 0, 0, 33 },
        },
    );
}

test "Smart select of autolinks " {
    try expectNestedRanges(
        testing.allocator,
        "a <http://" ++ CURSOR ++ "example.com> b",
        &.{
            .{ 0, 3, 0, 31 },
            .{ 0, 2, 0, 32 },
            .{ 0, 0, 0, 34 },
        },
    );
}

test "Smart select for image link" {
    {
        try expectNestedRanges(
            testing.allocator,
            "[![alt](http://example.com)](http://example.com" ++ CURSOR ++ ")",
            &.{
                .{ 0, 29, 0, 57 },
                .{ 0, 28, 0, 58 },
                .{ 0, 0, 0, 58 },
            },
        );
    }
    {
        try expectNestedRanges(
            testing.allocator,
            "[![alt](http://example.com/inner" ++ CURSOR ++ ")](http://example.com/outer)",
            &.{
                .{ 0, 8, 0, 42 },
                .{ 0, 7, 0, 43 },
                .{ 0, 1, 0, 43 },
                .{ 0, 0, 0, 70 },
            },
        );
    }
}

test "Smart select table cell then row" {
    try expectNestedRanges(
        testing.allocator,
        "| a | b | c |\n" ++
            "|---|---|---|\n" ++
            "| 1 | 2" ++ CURSOR ++ " | 3 |",
        &.{
            .{ 2, 5, 2, 18 },
            .{ 2, 4, 2, 19 },
            .{ 2, 0, 2, 23 },
            .{ 0, 0, 2, 23 },
        },
    );
}

test "Smart select table cell in first column" {
    try expectNestedRanges(
        testing.allocator,
        "| a | b | c |\n" ++
            "|---|---|---|\n" ++
            "| " ++ CURSOR ++ "1 | 2 | 3 |",
        &.{
            .{ 2, 1, 2, 14 },
            .{ 2, 0, 2, 15 },
            .{ 2, 0, 2, 23 },
            .{ 0, 0, 2, 23 },
        },
    );
}

test "Smart select table cell in last column" {
    try expectNestedRanges(
        testing.allocator,
        "| a | b | c |\n" ++
            "|---|---|---|\n" ++
            "| 1 | 2 | 3" ++ CURSOR ++ " |",
        &.{
            .{ 2, 9, 2, 22 },
            .{ 2, 8, 2, 23 },
            .{ 2, 0, 2, 23 },
            .{ 0, 0, 2, 23 },
        },
    );
}

test "Smart select table header cell" {
    try expectNestedRanges(
        testing.allocator,
        "| a" ++ CURSOR ++ " | b | c |\n" ++
            "|---|---|---|\n" ++
            "| 1 | 2 | 3 |",
        &.{
            .{ 0, 1, 0, 14 },
            .{ 0, 0, 0, 15 },
            .{ 0, 0, 0, 23 },
            .{ 0, 0, 2, 13 },
        },
    );
}

test "Smart select table with multiple body rows" {
    try expectNestedRanges(
        testing.allocator,
        "| a | b |\n" ++
            "|---|---|\n" ++
            "| 1 | 2 |\n" ++
            "| 3 | 4" ++ CURSOR ++ " |",
        &.{
            .{ 3, 5, 3, 18 },
            .{ 3, 4, 3, 19 },
            .{ 3, 0, 3, 19 },
            .{ 2, 0, 3, 19 },
            .{ 0, 0, 3, 19 },
        },
    );
}

test "Smart select table row then body then entire table" {
    try expectNestedRanges(
        testing.allocator,
        "# Header\n" ++
            "\n" ++
            "| col1 | col2 |\n" ++
            "|------|------|\n" ++
            "| a    | b    |\n" ++
            "| c" ++ CURSOR ++ "    | d    |\n" ++
            "| e    | f    |\n" ++
            "\n" ++
            "More text",
        &.{
            .{ 5, 1, 5, 17 },
            .{ 5, 0, 5, 18 },
            .{ 5, 0, 5, 25 },
            .{ 4, 0, 6, 15 },
            .{ 2, 0, 6, 15 },
            .{ 1, 0, 8, 9 },
            .{ 0, 0, 8, 9 },
        },
    );
}

test "Smart select indented table cell" {
    try expectNestedRanges(
        testing.allocator,
        "- list item\n" ++
            "\n" ++
            "    | a | b |\n" ++
            "    |---|---|\n" ++
            "    | 1" ++ CURSOR ++ " | 2 |",
        &.{
            .{ 4, 5, 4, 18 },
            .{ 4, 4, 4, 19 },
            .{ 4, 4, 4, 23 },
            .{ 2, 0, 4, 23 },
            .{ 0, 0, 4, 23 },
        },
    );
}

test "Smart select table cell with bold content" {
    try expectNestedRanges(
        testing.allocator,
        "| a | **bold" ++ CURSOR ++ "** |\n" ++
            "|---|---|\n" ++
            "| 1 | 2 |",
        &.{
            .{ 0, 8, 0, 22 },
            .{ 0, 6, 0, 24 },
            .{ 0, 5, 0, 25 },
            .{ 0, 4, 0, 26 },
            .{ 0, 0, 0, 26 },
            .{ 0, 0, 2, 9 },
        },
    );
}

test "Smart select table cell with inline code" {
    try expectNestedRanges(
        testing.allocator,
        "| a | `code" ++ CURSOR ++ "` |\n" ++
            "|---|---|\n" ++
            "| 1 | 2 |",
        &.{
            .{ 0, 7, 0, 21 },
            .{ 0, 6, 0, 22 },
            .{ 0, 5, 0, 23 },
            .{ 0, 4, 0, 24 },
            .{ 0, 0, 0, 24 },
            .{ 0, 0, 2, 9 },
        },
    );
}
