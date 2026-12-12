// Port of `vscode-markdown-languageservice/src/test/documentSymbols.test.ts`.
//
// Native adaptation: the fixture parses with `parserAdapter.zig`, builds the
// native table of contents plus link definitions, and calls the native symbol
// provider directly instead of constructing an LSP workspace.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const parser_adapter = @import("../../../parserAdapter.zig");
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const link_definitions = @import("../linkDefinitions.zig");
const document_symbol = @import("../types/documentSymbol.zig");
const DocumentSymbol = document_symbol.DocumentSymbol;
const document_symbols = @import("../languageFeatures/documentSymbols.zig");
const provide = document_symbols.provide;

const Fixture = struct {
    doc: @import("../types/textDocument.zig").TextDocument,
    parsed: @import("../../../parserAdapter.zig").Parsed,
    toc: TableOfContents,
    defs: link_definitions.Definitions,

    fn init(allocator: Allocator, source: []const u8) !Fixture {
        var doc = try @import("../types/textDocument.zig").TextDocument.init(
            allocator,
            "file:///test.md",
            "markdown",
            1,
            source,
        );
        errdefer doc.deinit();
        var parsed = try @import("../../../parserAdapter.zig").parse(allocator, &doc);
        errdefer parsed.deinit();
        var toc = try toc_mod.create(allocator, parsed.tokens, &doc);
        errdefer toc.deinit();
        const defs = try link_definitions.collect(allocator, &doc, &parsed.no_link_ranges);
        return .{ .doc = doc, .parsed = parsed, .toc = toc, .defs = defs };
    }

    fn deinit(self: *Fixture) void {
        self.defs.deinit();
        self.toc.deinit();
        self.parsed.deinit();
        self.doc.deinit();
    }

    fn symbols(self: *Fixture, allocator: Allocator, include_definitions: bool) ![]DocumentSymbol {
        return provide(allocator, &self.toc, self.defs.items, .{
            .include_link_definitions = include_definitions,
        });
    }
};

fn freeSymbols(allocator: Allocator, symbols: []DocumentSymbol) void {
    document_symbol.deinitSymbols(allocator, symbols);
}

test "document symbols: empty and headerless documents" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(allocator, "");
    defer fixture.deinit();
    const symbols = try fixture.symbols(allocator, false);
    defer freeSymbols(allocator, symbols);
    try testing.expectEqual(@as(usize, 0), symbols.len);

    var second = try Fixture.init(allocator, "a\na\n");
    defer second.deinit();
    const second_symbols = try second.symbols(allocator, false);
    defer freeSymbols(allocator, second_symbols);
    try testing.expectEqual(@as(usize, 0), second_symbols.len);
}

test "document symbols: hash characters without a real heading are ignored" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "a#a\n" ++
            "a#\n",
    );
    defer fixture.deinit();
    const symbols = try fixture.symbols(allocator, false);
    defer freeSymbols(allocator, symbols);
    try testing.expectEqual(@as(usize, 0), symbols.len);
}

test "document symbols: sections separated by blank lines stay distinct (#63749)" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "# A\n" ++
            "- foo\n" ++
            "\n" ++
            "# B\n" ++
            "- bar\n",
    );
    defer fixture.deinit();
    const symbols = try fixture.symbols(allocator, false);
    defer freeSymbols(allocator, symbols);
    try testing.expectEqual(@as(usize, 2), symbols.len);
    try testing.expectEqualStrings("# A", symbols[0].name);
    try testing.expectEqualStrings("# B", symbols[1].name);
}

test "document symbols: heading nesting and levels" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "# h\n" ++
            "## h2\n" ++
            "## h3\n" ++
            "### h4\n" ++
            "# second\n",
    );
    defer fixture.deinit();
    const symbols = try fixture.symbols(allocator, false);
    defer freeSymbols(allocator, symbols);

    try testing.expectEqual(@as(usize, 2), symbols.len);
    try testing.expectEqualStrings("# h", symbols[0].name);
    try testing.expectEqual(@as(usize, 2), symbols[0].children.len);
    try testing.expectEqualStrings("## h2", symbols[0].children[0].name);
    try testing.expectEqualStrings("## h3", symbols[0].children[1].name);
    try testing.expectEqual(@as(usize, 1), symbols[0].children[1].children.len);
    try testing.expectEqualStrings("### h4", symbols[0].children[1].children[0].name);
    try testing.expectEqualStrings("# second", symbols[1].name);
}

test "document symbols: single, same-level and skipped-level headings" {
    const allocator = testing.allocator;
    var single = try Fixture.init(allocator, "### h\n");
    defer single.deinit();
    const single_symbols = try single.symbols(allocator, false);
    defer freeSymbols(allocator, single_symbols);
    try testing.expectEqual(@as(usize, 1), single_symbols.len);
    try testing.expectEqualStrings("### h", single_symbols[0].name);

    var fixture = try Fixture.init(
        allocator,
        "## h\n" ++
            "## h2\n" ++
            "### deep\n" ++
            "#### deeper\n" ++
            "# root\n" ++
            "### skipped\n",
    );
    defer fixture.deinit();
    const symbols = try fixture.symbols(allocator, false);
    defer freeSymbols(allocator, symbols);
    try testing.expectEqual(@as(usize, 3), symbols.len);
    try testing.expectEqualStrings("## h", symbols[0].name);
    try testing.expectEqual(@as(usize, 0), symbols[0].children.len);
    try testing.expectEqualStrings("## h2", symbols[1].name);
    try testing.expectEqualStrings("### deep", symbols[1].children[0].name);
    try testing.expectEqualStrings("#### deeper", symbols[1].children[0].children[0].name);
    try testing.expectEqualStrings("# root", symbols[2].name);
    try testing.expectEqualStrings("### skipped", symbols[2].children[0].name);
}

test "document symbols: markup and html are stripped from names" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "## a `b` **c**\n" ++
            "## <b>a</b> `b` **c**\n",
    );
    defer fixture.deinit();
    const symbols = try fixture.symbols(allocator, false);
    defer freeSymbols(allocator, symbols);
    try testing.expectEqualStrings("## a b c", symbols[0].name);
    try testing.expectEqualStrings("## a b c", symbols[1].name);
}

test "document symbols: link definitions are optional and nest by source range" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "[def 1]: http://example.com\n" ++
            "# h1\n" ++
            "[def 2]: http://example.com\n" ++
            "#### h2\n" ++
            "[def 3]: http://example.com\n" ++
            "## h3\n" ++
            "[def 4]: http://example.com\n",
    );
    defer fixture.deinit();

    const without = try fixture.symbols(allocator, false);
    defer freeSymbols(allocator, without);
    try testing.expectEqual(@as(usize, 1), without.len);
    try testing.expectEqualStrings("# h1", without[0].name);
    try testing.expectEqual(@as(usize, 2), without[0].children.len);
    try testing.expectEqualStrings("#### h2", without[0].children[0].name);
    try testing.expectEqualStrings("## h3", without[0].children[1].name);

    const symbols = try fixture.symbols(allocator, true);
    defer freeSymbols(allocator, symbols);
    try testing.expectEqual(@as(usize, 3), symbols.len);
    try testing.expectEqualStrings("[def 1]", symbols[0].name);
    try testing.expectEqualStrings("# h1", symbols[1].name);
    try testing.expectEqualStrings("[def 4]", symbols[2].name);
    try testing.expectEqual(@as(usize, 3), symbols[1].children.len);
    try testing.expectEqualStrings("[def 2]", symbols[1].children[0].name);
    try testing.expectEqualStrings("#### h2", symbols[1].children[1].name);
    try testing.expectEqualStrings("[def 3]", symbols[1].children[1].children[0].name);
    try testing.expectEqualStrings("## h3", symbols[1].children[2].name);
    try testing.expectEqual(@as(usize, 0), symbols[1].children[2].children.len);
}

test "document symbols: definitions carry source and label ranges" {
    const allocator = testing.allocator;
    var fixture = try Fixture.init(
        allocator,
        "[def]: http://example.com\n" ++
            "\n" ++
            "[def 2]: http://example.com\n",
    );
    defer fixture.deinit();
    const symbols = try fixture.symbols(allocator, true);
    defer freeSymbols(allocator, symbols);

    try testing.expectEqual(@as(usize, 2), symbols.len);
    try testing.expectEqualStrings("[def]", symbols[0].name);
    try testing.expectEqual(@as(usize, 0), symbols[0].range.start.line);
    try testing.expectEqual(@as(usize, 25), symbols[0].range.end.character);
    try testing.expectEqual(@as(usize, 1), symbols[0].selection_range.start.character);
    try testing.expectEqual(@as(usize, 4), symbols[0].selection_range.end.character);
    try testing.expectEqual(@as(usize, 2), symbols[1].range.start.line);
    try testing.expectEqual(@as(usize, 27), symbols[1].range.end.character);
}
