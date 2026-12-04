// Port of `vscode-markdown-languageservice/src/test/tableOfContents.test.ts`.
//
// Native adaptations: assertions use the service's zero-based UTF-8 ranges
// instead of LSP locations. The two upstream Cyrillic-slug tests are recorded
// as a documented Phase 2 gap in `docs/markdown-language-service-port.md`;
// heading structure, section ranges, duplicates and inline-markup stripping
// are covered here.

const std = @import("std");
const testing = std.testing;
const parser_adapter = @import("../../../parserAdapter.zig");
const TextDocument = @import("../types/textDocument.zig").TextDocument;
const table = @import("../tableOfContents.zig");

const create = table.create;

test "table of contents: empty and headerless documents" {
    const allocator = testing.allocator;
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, "");
    defer document.deinit();
    var toc = try create(allocator, &.{}, &document);
    defer toc.deinit();
    try testing.expectEqual(@as(usize, 0), toc.entries.len);
    try testing.expect(toc.lookupByFragment("foo") == null);
}

test "table of contents: basic headings, case-insensitive fragments and sections" {
    const allocator = testing.allocator;
    const text = "# a\nx\n# c\n\n## d\ntext\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try create(allocator, parsed.tokens, &document);
    defer toc.deinit();

    try testing.expectEqual(@as(usize, 3), toc.entries.len);
    try testing.expectEqual(@as(usize, 0), toc.entries[0].declaration_range.start.line);
    try testing.expectEqual(@as(usize, 2), toc.entries[1].declaration_range.start.line);
    try testing.expectEqual(@as(usize, 4), toc.entries[2].declaration_range.start.line);
    try testing.expectEqualStrings("a", toc.entries[0].text);
    try testing.expect(toc.lookupByFragment("A") != null);
    try testing.expect(toc.lookupByFragment("missing") == null);
    try testing.expectEqual(@as(usize, 0), toc.lookupByFragment("a").?.section_range.start.line);
    try testing.expectEqual(@as(usize, 1), toc.lookupByFragment("a").?.section_range.end.line);
    try testing.expectEqual(@as(usize, 2), toc.lookupByFragment("c").?.section_range.start.line);
    try testing.expectEqual(@as(usize, 6), toc.lookupByFragment("c").?.section_range.end.line);
    try testing.expectEqual(@as(usize, 6), toc.lookupByFragment("d").?.section_range.end.line);
}

test "table of contents: CRLF declarations and section ranges" {
    const allocator = testing.allocator;
    const text = "# A\r\nprose\r\n## B\r\nmore\r\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try create(allocator, parsed.tokens, &document);
    defer toc.deinit();

    try testing.expectEqual(@as(usize, 2), toc.entries.len);
    try testing.expectEqual(@as(usize, 3), toc.entries[0].declaration_range.end.character);
    try testing.expectEqual(@as(usize, 0), toc.entries[0].section_range.start.line);
    try testing.expectEqual(@as(usize, 4), toc.entries[0].section_range.end.line);
    try testing.expectEqual(@as(usize, 2), toc.entries[1].section_range.start.line);
    try testing.expectEqual(@as(usize, 4), toc.entries[1].section_range.end.line);
}

test "table of contents: duplicate headings get numeric suffixes" {
    const allocator = testing.allocator;
    const text = "# a\n# a\n## a\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try create(allocator, parsed.tokens, &document);
    defer toc.deinit();

    try testing.expectEqualStrings("a", toc.entries[0].slug);
    try testing.expectEqualStrings("a-1", toc.entries[1].slug);
    try testing.expectEqualStrings("a-2", toc.entries[2].slug);
    try testing.expectEqual(@as(usize, 2), toc.lookupByFragment("a-2").?.declaration_range.start.line);
}

test "table of contents: inline markup is stripped from heading text" {
    const allocator = testing.allocator;
    const text = "# _A_B_ `c` [d](http://example.com)\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try create(allocator, parsed.tokens, &document);
    defer toc.deinit();

    try testing.expectEqualStrings("A_B c d", toc.entries[0].text);
    try testing.expectEqualStrings("a_b-c-d", toc.entries[0].slug);
}

test "table of contents: setext headings and code fences" {
    const allocator = testing.allocator;
    const text = "Title\n===\n\n```md\n# not a heading\n```\n\n## Real\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try create(allocator, parsed.tokens, &document);
    defer toc.deinit();

    try testing.expectEqual(@as(usize, 2), toc.entries.len);
    try testing.expectEqual(@as(usize, 1), toc.entries[0].level);
    try testing.expectEqualStrings("Title", toc.entries[0].text);
    try testing.expectEqual(@as(usize, 0), toc.entries[0].declaration_range.start.line);
    try testing.expectEqual(@as(usize, 0), toc.entries[0].declaration_range.end.line);
    try testing.expectEqual(@as(usize, 7), toc.entries[1].declaration_range.start.line);
}

test "table of contents: unicode slugs lowercase like GitHub" {
    const allocator = testing.allocator;
    const text = "# Заголовок\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try create(allocator, parsed.tokens, &document);
    defer toc.deinit();

    try testing.expectEqualStrings("заголовок", toc.entries[0].slug);
    try testing.expect(toc.lookupByFragment("Заголовок") != null);
    try testing.expect(toc.lookupByFragment("заголовок") != null);
}

test "table of contents: should handle special characters #44779" {
    const allocator = testing.allocator;
    const text = "# Indentação\n\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try create(allocator, parsed.tokens, &document);
    defer toc.deinit();

    try testing.expect(toc.lookupByFragment("indentação") != null);
}

test "table of contents: should handle special characters 2, #48482" {
    const allocator = testing.allocator;
    const text = "# Инструкция - Делай Раз, Делай Два\n\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try create(allocator, parsed.tokens, &document);
    defer toc.deinit();

    try testing.expect(toc.lookupByFragment("инструкция---делай-раз-делай-два") != null);
}

test "table of contents: should handle special characters 3, #37079" {
    const allocator = testing.allocator;
    const text =
        "## Header 2\n" ++
        "### Header 3\n" ++
        "## Заголовок 2\n" ++
        "### Заголовок 3\n" ++
        "### Заголовок Header 3\n" ++
        "## Заголовок\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try create(allocator, parsed.tokens, &document);
    defer toc.deinit();

    try testing.expectEqual(@as(usize, 0), toc.lookupByFragment("header-2").?.declaration_range.start.line);
    try testing.expectEqual(@as(usize, 1), toc.lookupByFragment("header-3").?.declaration_range.start.line);
    try testing.expectEqual(@as(usize, 2), toc.lookupByFragment("Заголовок-2").?.declaration_range.start.line);
    try testing.expectEqual(@as(usize, 3), toc.lookupByFragment("Заголовок-3").?.declaration_range.start.line);
    try testing.expectEqual(@as(usize, 4), toc.lookupByFragment("Заголовок-header-3").?.declaration_range.start.line);
    try testing.expectEqual(@as(usize, 5), toc.lookupByFragment("Заголовок").?.declaration_range.start.line);
}

test "table of contents: html ids are a separate entry kind after headers" {
    const allocator = testing.allocator;
    const text = "# My Header\n\n<div id=\"html-target\"></div>\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();

    var plain = try create(allocator, parsed.tokens, &document);
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 1), plain.entries.len);
    try testing.expectEqual(@as(usize, 0), plain.html_id_entries.len);

    var toc = try table.createWithOptions(allocator, parsed.tokens, &document, .{
        .include_html_ids = true,
        .no_link_ranges = &parsed.no_link_ranges,
    });
    defer toc.deinit();

    try testing.expectEqual(@as(usize, 1), toc.entries.len);
    try testing.expectEqual(@as(usize, 1), toc.html_id_entries.len);
    try testing.expectEqual(@as(usize, 2), toc.entryCount());
    try testing.expectEqualStrings("my-header", toc.entries[0].slug);
    try testing.expectEqualStrings("html-target", toc.html_id_entries[0].slug);
    try testing.expectEqualStrings("html-target", toc.html_id_entries[0].text);
    try testing.expectEqual(@as(usize, 2), toc.html_id_entries[0].declaration_range.start.line);
    try testing.expectEqual(@as(usize, 9), toc.html_id_entries[0].declaration_range.start.character);
    try testing.expectEqual(@as(usize, 20), toc.html_id_entries[0].declaration_range.end.character);

    switch (toc.entryAt(0).?) {
        .header => |entry| try testing.expectEqualStrings("my-header", entry.slug),
        .html_id => return error.TestUnexpectedResult,
    }
    switch (toc.entryAt(1).?) {
        .html_id => |entry| try testing.expectEqualStrings("html-target", entry.slug),
        .header => return error.TestUnexpectedResult,
    }
    try testing.expect(toc.entryAt(2) == null);
}

test "table of contents: html ids dedupe header slugs and repeated ids" {
    const allocator = testing.allocator;
    const text =
        "# My Header\n\n" ++
        "<div id=\"my-header\"></div>\n" ++
        "<span id='custom-id'></span>\n" ++
        "<section id=\"custom-id\"></section>\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try table.createWithOptions(allocator, parsed.tokens, &document, .{
        .include_html_ids = true,
        .no_link_ranges = &parsed.no_link_ranges,
    });
    defer toc.deinit();

    try testing.expectEqual(@as(usize, 1), toc.entries.len);
    try testing.expectEqual(@as(usize, 1), toc.html_id_entries.len);
    try testing.expectEqualStrings("custom-id", toc.html_id_entries[0].slug);
}

test "table of contents: html ids ignore code blocks and inline code" {
    const allocator = testing.allocator;
    const text =
        "```html\n" ++
        "<div id=\"code-id\"></div>\n" ++
        "```\n\n" ++
        "`<div id=\"inline-id\"></div>`\n\n" ++
        "<div id=\"real-id\"></div>\n";
    var document = try TextDocument.init(allocator, "file:///test.md", "markdown", 1, text);
    defer document.deinit();
    var parsed = try parser_adapter.parse(allocator, &document);
    defer parsed.deinit();
    var toc = try table.createWithOptions(allocator, parsed.tokens, &document, .{
        .include_html_ids = true,
        .no_link_ranges = &parsed.no_link_ranges,
    });
    defer toc.deinit();

    try testing.expectEqual(@as(usize, 1), toc.html_id_entries.len);
    try testing.expectEqualStrings("real-id", toc.html_id_entries[0].slug);
    try testing.expectEqual(@as(usize, 6), toc.html_id_entries[0].declaration_range.start.line);
}

test "table of contents: html id lookup prefers header entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const arena_allocator = arena.allocator();
    const header_slug = try arena_allocator.dupe(u8, "same");
    const html_slug = try arena_allocator.dupe(u8, "same");
    var toc = table.TableOfContents{
        .allocator = arena_allocator,
        .arena = std.heap.ArenaAllocator.init(arena_allocator),
        .entries = try arena_allocator.dupe(table.TocHeaderEntry, &.{.{
            .slug = header_slug,
            .text = "Header",
            .level = 1,
            .declaration_range = @import("../types/range.zig").Range.create(0, 0, 0, 8),
            .id_declaration_range = @import("../types/range.zig").Range.create(0, 2, 0, 8),
            .section_range = @import("../types/range.zig").Range.create(0, 0, 0, 8),
        }}),
        .html_id_entries = try arena_allocator.dupe(table.TocHtmlIdEntry, &.{.{
            .slug = html_slug,
            .text = "same",
            .declaration_range = @import("../types/range.zig").Range.create(2, 9, 2, 13),
        }}),
    };
    // The outer arena owns the table above; only the inner arena is owned by
    // the value itself.
    defer toc.arena.deinit();

    switch (toc.lookupAnyByFragment("SAME").?) {
        .header => {},
        .html_id => return error.TestUnexpectedResult,
    }
}
