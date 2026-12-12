// Port of `vscode-markdown-languageservice/src/test/organizeLinkDef.test.ts`.
//
// Native adaptations:
// - the upstream fixture constructs an `MdLinkProvider`; the native service
//   has no stateful link provider, so the fixture parses the document and
//   computes the `MdLink` slice with `documentLinks.compute`, then passes it
//   to `MdOrganizeLinkDefinitionProvider`;
// - upstream previews edits through `InMemoryDocument.previewEdits`; the
//   shared `test/codeActions/util.zig` helper applies the same sorted
//   non-overlapping edits to the original text;
// - positions are zero-based UTF-8 byte columns.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../../parserAdapter.zig");
const text_document = @import("../../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const document_links = @import("../../languageFeatures/documentLinks.zig");
const LinksInfo = document_links.LinksInfo;
const organize = @import("../../languageFeatures/codeActions/organizeLinkDef.zig");
const MdOrganizeLinkDefinitionProvider = organize.MdOrganizeLinkDefinitionProvider;
const edit_builder = @import("../../util/editBuilder.zig");
const TextEdit = edit_builder.TextEdit;
const uri_mod = @import("../../util/uri.zig");
const URI = uri_mod.URI;
const test_workspace = @import("../inMemoryWorkspace.zig");
const InMemoryWorkspace = test_workspace.InMemoryWorkspace;
const InMemoryDocument = test_workspace.InMemoryDocument;
const joinLines = test_workspace.joinLines;
const test_util = @import("util.zig");

const doc_uri = test_util.test_uri;

const Fixture = struct {
    allocator: Allocator,
    arena: *std.heap.ArenaAllocator,
    doc: TextDocument,
    parsed: parser_adapter.Parsed,
    links: LinksInfo,

    fn init(allocator: Allocator, lines: []const []const u8) !Fixture {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const arena_allocator = arena.allocator();

        const source = try joinLines(arena_allocator, lines);
        var doc = try TextDocument.init(allocator, doc_uri, "markdown", 1, source);
        errdefer doc.deinit();
        var parsed = try parser_adapter.parse(allocator, &doc);
        errdefer parsed.deinit();

        const documents = try arena_allocator.alloc(InMemoryDocument, 1);
        documents[0] = .{ .uri = doc_uri, .text = source };
        const roots = try arena_allocator.alloc(URI, 1);
        roots[0] = .{ .scheme = "file", .path = "/workspace" };
        var workspace = InMemoryWorkspace{ .documents = documents, .roots = roots };
        const links = try document_links.compute(arena_allocator, &doc, &parsed.no_link_ranges, workspace.interface());

        return .{
            .allocator = allocator,
            .arena = arena,
            .doc = doc,
            .parsed = parsed,
            .links = links,
        };
    }

    fn deinit(self: *Fixture) void {
        self.links.deinit();
        self.parsed.deinit();
        self.doc.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.* = undefined;
    }

    fn getEdits(self: *Fixture, remove_unused: bool) ![]TextEdit {
        var provider = MdOrganizeLinkDefinitionProvider.init(self.allocator);
        return provider.getOrganizeLinkDefinitionEdits(&self.doc, self.links.links, .{
            .remove_unused = remove_unused,
        });
    }

    fn preview(self: *Fixture, edits: []const TextEdit) ![]u8 {
        return test_util.previewTextEdits(self.allocator, &self.doc, edits);
    }
};

fn expectOrganized(
    fixture: *Fixture,
    remove_unused: bool,
    expected_lines: []const []const u8,
) !void {
    const edits = try fixture.getEdits(remove_unused);
    defer organize.deinitEdits(fixture.allocator, edits);

    const new_content = try fixture.preview(edits);
    defer fixture.allocator.free(new_content);
    const expected = try joinLines(fixture.allocator, expected_lines);
    defer fixture.allocator.free(expected);
    try testing.expectEqualStrings(expected, new_content);
}

test "Organize link definitions: Should return empty edit for file without links" {
    var fixture = try Fixture.init(testing.allocator, &.{"# h1"});
    defer fixture.deinit();

    const edits = try fixture.getEdits(false);
    defer organize.deinitEdits(fixture.allocator, edits);
    try testing.expectEqual(@as(usize, 0), edits.len);
}

test "Organize link definitions: Should return empty if definitions are already sorted" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[a]: http://example.com",
        "[b]: http://example.com",
    });
    defer fixture.deinit();

    const edits = try fixture.getEdits(false);
    defer organize.deinitEdits(fixture.allocator, edits);
    try testing.expectEqual(@as(usize, 0), edits.len);
}

test "Organize link definitions: Should sort basic link definitions" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[b]: http://example.com",
        "[a]: http://example.com",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, false, &.{
        "[a]: http://example.com",
        "[b]: http://example.com",
    });
}

test "Organize link definitions: Should move link definition to bottom of file" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "x",
        "[a]: http://example.com",
        "y",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, false, &.{
        "x",
        "",
        "y",
        "",
        "[a]: http://example.com",
    });
}

test "Organize link definitions: Should not add extra new line if one already exists" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "x",
        "[a]: http://example.com",
        "y",
        "",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, false, &.{
        "x",
        "",
        "y",
        "",
        "[a]: http://example.com",
    });
}

test "Organize link definitions: Should group link definitions to bottom of file" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "x",
        "[b]: http://example.com",
        "y",
        "[a]: http://example.com",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, false, &.{
        "x",
        "",
        "y",
        "",
        "[a]: http://example.com",
        "[b]: http://example.com",
    });
}

test "Organize link definitions: Should sort existing definition block" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "* [SQL Server documentation]",
        "* [SQL Server on Linux documentation]",
        "* [SQL Server Blog]",
        "",
        "[Transact-SQL]: https://docs.microsoft.com/sql/t-sql/language-reference",
        "[mssql]: https://aka.ms/mssql-marketplace",
        "[Download VS Code]: https://code.visualstudio.com/download",
        "[SQL Server 2017 Developer Edition]: https://www.microsoft.com/sql-server/sql-server-downloads",
        "[Build an app]: https://aka.ms/sqldev",
        "[SQL Server documentation]: https://docs.microsoft.com/sql/sql-server/sql-server-technical-documentation",
        "[SQL Server on Linux documentation]: https://docs.microsoft.com/sql/linux/",
        "[SQL Server Blog]: https://blogs.technet.microsoft.com/dataplatforminsider/",
        "[GitHub]: https://github.com/microsoft/vscode-mssql",
        "[GitHub Issue Tracker]: https://github.com/microsoft/vscode-mssql/issues",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, false, &.{
        "* [SQL Server documentation]",
        "* [SQL Server on Linux documentation]",
        "* [SQL Server Blog]",
        "",
        "[Build an app]: https://aka.ms/sqldev",
        "[Download VS Code]: https://code.visualstudio.com/download",
        "[GitHub]: https://github.com/microsoft/vscode-mssql",
        "[GitHub Issue Tracker]: https://github.com/microsoft/vscode-mssql/issues",
        "[mssql]: https://aka.ms/mssql-marketplace",
        "[SQL Server 2017 Developer Edition]: https://www.microsoft.com/sql-server/sql-server-downloads",
        "[SQL Server Blog]: https://blogs.technet.microsoft.com/dataplatforminsider/",
        "[SQL Server documentation]: https://docs.microsoft.com/sql/sql-server/sql-server-technical-documentation",
        "[SQL Server on Linux documentation]: https://docs.microsoft.com/sql/linux/",
        "[Transact-SQL]: https://docs.microsoft.com/sql/t-sql/language-reference",
    });
}

test "Organize link definitions: Should preserved trailing newline" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "x",
        "[b]: http://example.com",
        "y",
        "",
        "[a]: http://example.com",
        "",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, false, &.{
        "x",
        "",
        "y",
        "",
        "[a]: http://example.com",
        "[b]: http://example.com",
        "",
    });
}

test "Organize link definitions: Should leave behind single newline after moving definition" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[z]: http://example.com?z",
        "a",
        "[x]: http://example.com?x",
        "[x2]: http://example.com?x2",
        "b",
        "[y]: http://example.com?y",
        "c",
        "",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, false, &.{
        "",
        "a",
        "",
        "b",
        "",
        "c",
        "",
        "[x]: http://example.com?x",
        "[x2]: http://example.com?x2",
        "[y]: http://example.com?y",
        "[z]: http://example.com?z",
    });
}

test "Organize link definitions: Should not move links within code blocks" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[z]: http://example.com?z",
        "a",
        "~~~",
        "[x]: http://example.com?x",
        "~~~",
        "",
        "",
        "    [x2]: http://example.com?x2",
        "",
        "b",
        "[y]: http://example.com?y",
        "c",
        "",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, false, &.{
        "",
        "a",
        "~~~",
        "[x]: http://example.com?x",
        "~~~",
        "",
        "",
        "    [x2]: http://example.com?x2",
        "",
        "b",
        "",
        "c",
        "",
        "[y]: http://example.com?y",
        "[z]: http://example.com?z",
    });
}

test "Organize link definitions: Should preserve order of duplicate link definitions" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "x",
        "[def]: http://example.com?1",
        "y",
        "[def]: http://example.com?2",
        "z",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, false, &.{
        "x",
        "",
        "y",
        "",
        "z",
        "",
        "[def]: http://example.com?1",
        "[def]: http://example.com?2",
    });
}

test "Organize link definitions: Should remove unused definitions when enabled" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "text [b] text",
        "",
        "[a]: http://example.com",
        "[b]: http://example.com",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, true, &.{
        "text [b] text",
        "",
        "[b]: http://example.com",
    });
}

test "Organize link definitions: Should sort and remove unused definitions when enabled" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "text [a] text [link][c]",
        "",
        "[c]: http://example.com?c",
        "[b]: http://example.com?b",
        "[a]: http://example.com?a",
    });
    defer fixture.deinit();

    try expectOrganized(&fixture, true, &.{
        "text [a] text [link][c]",
        "",
        "[a]: http://example.com?a",
        "[c]: http://example.com?c",
    });
}
