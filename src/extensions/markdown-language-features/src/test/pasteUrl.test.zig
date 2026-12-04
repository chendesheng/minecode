// Port of
// `extensions/markdown-language-features/src/test/pasteUrl.test.ts`.
//
// All 46 upstream cases are kept: the top-level end-to-end check, 13
// `validateLink` cases, 8 `createInsertUriListEdit` cases and 24
// `shouldInsertMarkdownLinkByDefault` cases.

const std = @import("std");
const testing = std.testing;
const uri_mod = @import("../util/uri.zig");
const uri_list = @import("../util/uriList.zig");
const cancellation = @import("../util/cancellation.zig");
const text_document = @import("../types/textDocument.zig");
const ITextDocument = text_document.ITextDocument;
const Range = text_document.Range;
const shared = @import("../languageFeatures/copyFiles/shared.zig");
const smart = @import("../languageFeatures/copyFiles/smartDropOrPaste.zig");
const engine_module = @import("engine.zig");
const test_util = @import("util.zig");
const InMemoryDocument = @import("../client/inMemoryDocument.zig").InMemoryDocument;
const paste_url_provider = @import("../languageFeatures/copyFiles/pasteUrlProvider.zig");

fn makeTestDoc(arena: std.mem.Allocator, contents: []const u8) !InMemoryDocument {
    const uri = try uri_mod.parse(arena, "file:///test.md");
    return InMemoryDocument.create(arena, uri, contents);
}

fn createInsertUriListEdit(
    arena: std.mem.Allocator,
    doc: *const ITextDocument,
    ranges: []const Range,
    uri_text: []const u8,
    options: shared.UriListSnippetOptions,
) !?shared.UriListEdit {
    var list = try uri_list.UriList.from(arena, uri_text);
    return shared.createInsertUriListEdit(testing.allocator, doc, ranges, &list, options);
}

/// Creates the edit, copies the first snippet into the test arena and releases
/// the edit's own arena.
fn insertedSnippet(
    arena: std.mem.Allocator,
    doc: *const ITextDocument,
    ranges: []const Range,
    uri_text: []const u8,
    options: shared.UriListSnippetOptions,
) !?[]const u8 {
    var edit = (try createInsertUriListEdit(arena, doc, ranges, uri_text, options)) orelse return null;
    defer edit.deinit();
    if (edit.edits.len == 0) return null;
    return try arena.dupe(u8, edit.edits[0].snippet.value);
}

fn shouldInsert(
    doc_text: []const u8,
    setting: smart.InsertMarkdownLink,
    ranges: []const Range,
    with_math: bool,
) !bool {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, doc_text);
    var engine = engine_module.createNewMarkdownEngine();
    engine.math = with_math;
    return smart.shouldInsertMarkdownLinkByDefault(arena, engine.parser(), &doc, setting, ranges, cancellation.noopToken);
}

fn expectSmart(doc_text: []const u8, setting: smart.InsertMarkdownLink, ranges: []const Range, expected: bool) !void {
    try testing.expectEqual(expected, try shouldInsert(doc_text, setting, ranges, false));
}

test "createEditAddingLinksForUriList: Markdown Link Pasting should occur for a valid link (end to end)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "hello world!");
    const ranges = [_]Range{Range.create(0, 0, 0, 12)};
    var edit = (try createInsertUriListEdit(arena, &doc, &ranges, "https://www.microsoft.com/", .{})).?;
    defer edit.deinit();
    try testing.expectEqualStrings("Insert Markdown Link", edit.label);
}

test "validateLink: Markdown pasting should occur for a valid link" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "https://www.microsoft.com/",
        (try smart.findValidUriInText(arena_state.allocator(), "https://www.microsoft.com/")).?,
    );
}

test "validateLink: Markdown pasting should occur for a valid link preceded by a new line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "https://www.microsoft.com/",
        (try smart.findValidUriInText(arena_state.allocator(), "\r\nhttps://www.microsoft.com/")).?,
    );
}

test "validateLink: Markdown pasting should occur for a valid link followed by a new line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "https://www.microsoft.com/",
        (try smart.findValidUriInText(arena_state.allocator(), "https://www.microsoft.com/\r\n")).?,
    );
}

test "validateLink: Markdown pasting should not occur for a valid hostname and invalid protool" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try smart.findValidUriInText(arena_state.allocator(), "invalid:www.microsoft.com")) == null);
}

test "validateLink: Markdown pasting should not occur for plain text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try smart.findValidUriInText(arena_state.allocator(), "hello world!")) == null);
}

test "validateLink: Markdown pasting should not occur for plain text including a colon" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try smart.findValidUriInText(arena_state.allocator(), "hello: world!")) == null);
}

test "validateLink: Markdown pasting should not occur for plain text including a slashes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try smart.findValidUriInText(arena_state.allocator(), "helloworld!")) == null);
}

test "validateLink: Markdown pasting should not occur for a link followed by text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try smart.findValidUriInText(arena_state.allocator(), "https://www.microsoft.com/ hello world!")) == null);
}

test "validateLink: Markdown pasting should occur for a link preceded or followed by spaces" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "https://www.microsoft.com/",
        (try smart.findValidUriInText(arena_state.allocator(), "     https://www.microsoft.com/     ")).?,
    );
}

test "validateLink: Markdown pasting should not occur for a link with an invalid scheme" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try smart.findValidUriInText(arena_state.allocator(), "hello:www.microsoft.com")) == null);
}

test "validateLink: Markdown pasting should not occur for multiple links being pasted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try smart.findValidUriInText(arena_state.allocator(), "https://www.microsoft.com/\r\nhttps://www.microsoft.com/\r\nhttps://www.microsoft.com/\r\nhttps://www.microsoft.com/")) == null);
}

test "validateLink: Markdown pasting should not occur for multiple links with spaces being pasted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try smart.findValidUriInText(arena_state.allocator(), "https://www.microsoft.com/    \r\nhttps://www.microsoft.com/\r\nhttps://www.microsoft.com/\r\n hello \r\nhttps://www.microsoft.com/")) == null);
}

test "validateLink: Markdown pasting should not occur for just a valid uri scheme" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect((try smart.findValidUriInText(arena_state.allocator(), "https://")) == null);
}

test "createInsertUriListEdit: Should create snippet with < > when pasted link has an mismatched parentheses" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "");
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    const value = (try insertedSnippet(arena, &doc, &ranges, "https://www.mic(rosoft.com", .{})).?;
    try testing.expectEqualStrings("[${1:text}](<https://www.mic(rosoft.com>)", value);
}

test "createInsertUriListEdit: Should create Markdown link snippet when pasteAsMarkdownLink is true" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "");
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    const value = (try insertedSnippet(arena, &doc, &ranges, "https://www.microsoft.com", .{})).?;
    try testing.expectEqualStrings("[${1:text}](https://www.microsoft.com)", value);
}

test "createInsertUriListEdit: Should use an unencoded URI string in Markdown link when passing in an external browser link" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "");
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    const value = (try insertedSnippet(arena, &doc, &ranges, "https://www.microsoft.com", .{})).?;
    try testing.expectEqualStrings("[${1:text}](https://www.microsoft.com)", value);
}

test "createInsertUriListEdit: Should not decode an encoded URI string when passing in an external browser link" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "");
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    const value = (try insertedSnippet(arena, &doc, &ranges, "https://www.microsoft.com/%20", .{})).?;
    try testing.expectEqualStrings("[${1:text}](https://www.microsoft.com/%20)", value);
}

test "createInsertUriListEdit: Should not encode an unencoded URI string when passing in an external browser link" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "");
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    const value = (try insertedSnippet(arena, &doc, &ranges, "https://www.example.com/path?query=value&another=value#fragment", .{})).?;
    try testing.expectEqualStrings("[${1:text}](https://www.example.com/path?query=value&another=value#fragment)", value);
}

test "createInsertUriListEdit: Should add image for image file by default" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "");
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    const value = (try insertedSnippet(arena, &doc, &ranges, "https://www.example.com/cat.png", .{})).?;
    try testing.expectEqualStrings("![${1:alt text}](https://www.example.com/cat.png)", value);
}

test "createInsertUriListEdit: Should be able to override insert style to use link" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "");
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    const value = (try insertedSnippet(arena, &doc, &ranges, "https://www.example.com/cat.png", .{
        .link_kind_hint = .{ .kind = .link },
    })).?;
    try testing.expectEqualStrings("[${1:text}](https://www.example.com/cat.png)", value);
}

test "createInsertUriListEdit: Should be able to override insert style to use images" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "");
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    const value = (try insertedSnippet(arena, &doc, &ranges, "https://www.example.com/", .{
        .link_kind_hint = .{ .kind = .image },
    })).?;
    try testing.expectEqualStrings("![${1:alt text}](https://www.example.com/)", value);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be enabled for selected plain text" {
    const ranges = [_]Range{Range.create(0, 0, 0, 12)};
    try expectSmart("hello world", .smartWithSelection, &ranges, true);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be enabled in headers" {
    const ranges = [_]Range{Range.create(0, 2, 0, 2)};
    try expectSmart("# title", .smart, &ranges, true);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be enabled in lists" {
    const ranges = [_]Range{Range.create(0, 3, 0, 3)};
    try expectSmart("1. text", .smart, &ranges, true);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be enabled in blockquotes" {
    const ranges = [_]Range{Range.create(0, 3, 0, 3)};
    try expectSmart("> text", .smart, &ranges, true);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in indented code blocks" {
    const ranges = [_]Range{Range.create(0, 4, 0, 4)};
    try expectSmart("    code", .smart, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in fenced code blocks" {
    const ranges = [_]Range{Range.create(0, 5, 0, 5)};
    try expectSmart("```\r\n\r\n```", .smart, &ranges, false);
    try expectSmart("~~~\r\n\r\n~~~", .smart, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in math blocks" {
    const ranges = [_]Range{Range.create(0, 5, 0, 5)};
    try testing.expectEqual(false, try shouldInsert("$$\r\n\r\n$$", .smart, &ranges, true));
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in link definitions" {
    {
        const ranges = [_]Range{Range.create(0, 4, 0, 6)};
        try expectSmart("[ref]: http://example.com", .smart, &ranges, false);
    }
    {
        const ranges = [_]Range{Range.create(0, 7, 0, 7)};
        try expectSmart("[ref]: ", .smart, &ranges, false);
    }
    {
        const ranges = [_]Range{Range.create(0, 0, 0, 0)};
        try expectSmart("[ref]: ", .smart, &ranges, false);
    }
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in html blocks" {
    const ranges = [_]Range{Range.create(1, 0, 1, 0)};
    try expectSmart("<p>\na\n</p>", .smart, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in html blocks where paste creates the block" {
    {
        const ranges = [_]Range{Range.create(1, 0, 1, 0)};
        try expectSmart("<p>\n\n</p>", .smart, &ranges, false);
    }
    {
        const ranges = [_]Range{Range.create(1, 0, 1, 0)};
        try expectSmart("<p>\n\ntext", .smart, &ranges, false);
    }
    {
        const ranges = [_]Range{Range.create(1, 0, 1, 0)};
        try expectSmart("<p>\n\n\n</p>", .smart, &ranges, true);
    }
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in Markdown links" {
    const ranges = [_]Range{Range.create(0, 4, 0, 6)};
    try expectSmart("[a](bcdef)", .smart, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in Markdown images" {
    const ranges = [_]Range{Range.create(0, 5, 0, 10)};
    try expectSmart("![a](bcdef)", .smart, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in inline code" {
    {
        const ranges = [_]Range{Range.create(0, 1, 0, 1)};
        try expectSmart("``", .smart, &ranges, false);
    }
    {
        const ranges = [_]Range{Range.create(0, 0, 0, 0)};
        try expectSmart("``", .smart, &ranges, true);
    }
    {
        const ranges = [_]Range{Range.create(0, 3, 0, 3)};
        try expectSmart("`a`", .smart, &ranges, true);
    }
}

test "shouldInsertMarkdownLinkByDefault: Smart should be enabled when pasting over inline code" {
    const ranges = [_]Range{Range.create(0, 0, 0, 5)};
    try expectSmart("`xyz`", .smart, &ranges, true);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in inline math" {
    const ranges = [_]Range{Range.create(0, 1, 0, 1)};
    try expectSmart("$$", .smartWithSelection, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be enabled for empty selection" {
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    try expectSmart("xyz", .smart, &ranges, true);
}

test "shouldInsertMarkdownLinkByDefault: SmartWithSelection should disable for empty selection" {
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    try expectSmart("xyz", .smartWithSelection, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should disable for selected link" {
    const ranges = [_]Range{Range.create(0, 0, 0, 25)};
    try expectSmart("https://www.microsoft.com", .smartWithSelection, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should disable for selected link with trailing whitespace" {
    const ranges = [_]Range{Range.create(0, 0, 0, 30)};
    try expectSmart("   https://www.microsoft.com  ", .smartWithSelection, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Should evaluate pasteAsMarkdownLink as true for a link pasted in square brackets" {
    const ranges = [_]Range{Range.create(0, 1, 0, 4)};
    try expectSmart("[abc]", .smartWithSelection, &ranges, true);
}

test "shouldInsertMarkdownLinkByDefault: Should evaluate pasteAsMarkdownLink as false for selected whitespace and new lines" {
    const ranges = [_]Range{Range.create(0, 0, 0, 7)};
    try expectSmart("   \r\n\r\n", .smartWithSelection, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled inside of autolinks" {
    const ranges = [_]Range{Range.create(0, 1, 0, 1)};
    try expectSmart("<>", .smart, &ranges, false);
}

test "shouldInsertMarkdownLinkByDefault: Smart should be disabled in frontmatter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try test_util.joinLines(arena, &.{
        "---",
        "layout: post",
        "title: Blogging Like a Hacker",
        "---",
        "",
        "Link Text",
    });
    {
        const ranges = [_]Range{Range.create(0, 0, 0, 0)};
        try expectSmart(text, .smart, &ranges, false);
    }
    {
        const ranges = [_]Range{Range.create(1, 0, 1, 0)};
        try expectSmart(text, .smart, &ranges, false);
    }
}

test "shouldInsertMarkdownLinkByDefault: Smart should enabled after frontmatter" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try test_util.joinLines(arena, &.{
        "---",
        "layout: post",
        "title: Blogging Like a Hacker",
        "---",
        "",
        "Link Text",
    });
    const ranges = [_]Range{Range.create(5, 0, 5, 0)};
    try expectSmart(text, .smart, &ranges, true);
}

test "pasteUrlProvider: pasted uri text becomes an owned link edit" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var doc = try makeTestDoc(arena, "");
    const ranges = [_]Range{Range.create(0, 0, 0, 0)};
    var engine = engine_module.createNewMarkdownEngine();
    const parser = engine.parser();

    {
        var edit = (try paste_url_provider.provideDocumentPasteEdits(
            testing.allocator,
            parser,
            &doc,
            &ranges,
            "https://www.microsoft.com",
            null,
            .smart,
            null,
            null,
        )).?;
        defer edit.deinit();
        try testing.expectEqualStrings("Insert Markdown Link", edit.label());
        try testing.expectEqualStrings("[${1:text}](https://www.microsoft.com)", edit.edits()[0].snippet.value);
        try testing.expectEqual(@as(usize, 0), edit.yield_to.len);
    }

    {
        var edit = (try paste_url_provider.provideDocumentPasteEdits(
            testing.allocator,
            parser,
            &doc,
            &ranges,
            "https://www.microsoft.com",
            null,
            .smartWithSelection,
            null,
            null,
        )).?;
        defer edit.deinit();
        try testing.expectEqual(@as(usize, 2), edit.yield_to.len);
        try testing.expectEqual(shared.EditKind.text, edit.yield_to[0]);
        try testing.expectEqual(shared.EditKind.uri, edit.yield_to[1]);
    }

    try testing.expect((try paste_url_provider.provideDocumentPasteEdits(
        testing.allocator,
        parser,
        &doc,
        &ranges,
        "not a uri",
        null,
        .smart,
        null,
        null,
    )) == null);
}
