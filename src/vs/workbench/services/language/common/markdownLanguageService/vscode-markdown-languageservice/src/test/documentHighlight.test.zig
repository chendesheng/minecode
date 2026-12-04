// Port of `vscode-markdown-languageservice/src/test/documentHighlights.test.ts`.
//
// Native adaptation: the upstream fixture builds a link provider and TOC
// provider; the native provider takes the document, its table of contents and
// the computed `MdLink[]` directly. Tests assert both the upstream ranges and
// the read/write highlight kind.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../parserAdapter.zig");
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Position = @import("../types/position.zig").Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const document_links = @import("../languageFeatures/documentLinks.zig");
const LinksInfo = document_links.LinksInfo;
const document_highlights = @import("../languageFeatures/documentHighlights.zig");
const Highlight = document_highlights.Highlight;
const HighlightKind = document_highlights.HighlightKind;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const config_mod = @import("../config.zig");

const configuration = config_mod.LsConfiguration{};
const doc_uri = "file:///workspace/doc.md";
const workspace_roots = [_]URI{.{ .scheme = "file", .path = "/workspace" }};

const Fixture = struct {
    allocator: Allocator,
    doc: TextDocument,
    parsed: parser_adapter.Parsed,
    toc: TableOfContents,
    arena: *std.heap.ArenaAllocator,
    info: LinksInfo,

    fn init(allocator: Allocator, uri: []const u8, source: []const u8) !Fixture {
        var doc = try TextDocument.init(allocator, uri, "markdown", 1, source);
        errdefer doc.deinit();
        var parsed = try parser_adapter.parse(allocator, &doc);
        errdefer parsed.deinit();
        var toc = try toc_mod.create(allocator, parsed.tokens, &doc);
        errdefer toc.deinit();
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const info = try document_links.compute(
            arena.allocator(),
            &doc,
            &parsed.no_link_ranges,
            .{ .workspace_folders = &workspace_roots },
        );
        return .{
            .allocator = allocator,
            .doc = doc,
            .parsed = parsed,
            .toc = toc,
            .arena = arena,
            .info = info,
        };
    }

    fn deinit(self: *Fixture) void {
        self.info.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.toc.deinit();
        self.parsed.deinit();
        self.doc.deinit();
    }

    fn highlights(self: *Fixture, position: Position) ![]Highlight {
        return document_highlights.provide(
            self.arena.allocator(),
            &self.doc,
            &self.toc,
            self.info.links,
            position,
            &configuration,
        );
    }
};

const ExpectedHighlight = struct {
    range: Range,
    kind: HighlightKind,
};

fn expectHighlights(highlights: []const Highlight, expected: []const ExpectedHighlight) !void {
    try testing.expectEqual(expected.len, highlights.len);
    for (expected, 0..) |exp, index| {
        try testing.expectEqual(exp.range, highlights[index].range);
        try testing.expectEqual(exp.kind, highlights[index].kind);
    }
}

fn expectDocumentHighlights(source: []const u8, position: Position, expected: []const ExpectedHighlight) !void {
    var fixture = try Fixture.init(testing.allocator, doc_uri, source);
    defer fixture.deinit();
    const highlights = try fixture.highlights(position);
    try expectHighlights(highlights, expected);
}

/// Upstream `joinLines`.
fn joinLines(allocator: Allocator, lines: []const []const u8) ![]u8 {
    return std.mem.join(allocator, "\n", lines);
}

test "Document highlights: Should highlight fragment when on header" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "# A b C",
        "",
        "text [link](#a-b-c)",
        "text [link](#a-B-c \"title\")",
        "text [link](doc.md#a-B-c \"title\")",
        "",
        "[ref]: #a-B-c \"title\"",
    });
    defer allocator.free(source);
    try expectDocumentHighlights(source, Position.create(0, 1), &.{
        .{ .range = Range.create(0, 0, 0, 7), .kind = .write },
        .{ .range = Range.create(2, 12, 2, 18), .kind = .read },
        .{ .range = Range.create(3, 12, 3, 18), .kind = .read },
        .{ .range = Range.create(4, 18, 4, 24), .kind = .read },
        .{ .range = Range.create(6, 7, 6, 13), .kind = .read },
    });
}

test "Document highlights: Should highlight links and header when on link fragment" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "# A b C",
        "",
        "text [link](#a-b-c)",
        "text [link](#a-B-c \"title\")",
        "text [link](doc.md#a-B-c \"title\")",
        "",
        "[ref]: #a-B-c \"title\"",
    });
    defer allocator.free(source);
    const expected = [_]ExpectedHighlight{
        .{ .range = Range.create(0, 0, 0, 7), .kind = .write },
        .{ .range = Range.create(2, 12, 2, 18), .kind = .read },
        .{ .range = Range.create(3, 12, 3, 18), .kind = .read },
        .{ .range = Range.create(4, 18, 4, 24), .kind = .read },
        .{ .range = Range.create(6, 7, 6, 13), .kind = .read },
    };
    try expectDocumentHighlights(source, Position.create(2, 14), &expected);
    try expectDocumentHighlights(source, Position.create(4, 20), &expected);
    try expectDocumentHighlights(source, Position.create(6, 10), &expected);
}

test "Document highlights: Should highlight links when on link path" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "# A b C",
        "",
        "text [link](other.md)",
        "text [link](./other.md)",
        "text [link](/other.md)",
        "text [link](other.md#frag)",
        "",
        "[ref]: other.md",
    });
    defer allocator.free(source);
    const expected = [_]ExpectedHighlight{
        .{ .range = Range.create(2, 12, 2, 20), .kind = .read },
        .{ .range = Range.create(3, 12, 3, 22), .kind = .read },
        .{ .range = Range.create(4, 12, 4, 21), .kind = .read },
        .{ .range = Range.create(5, 12, 5, 20), .kind = .read },
        .{ .range = Range.create(7, 7, 7, 15), .kind = .read },
    };
    try expectDocumentHighlights(source, Position.create(2, 14), &expected);
    try expectDocumentHighlights(source, Position.create(3, 14), &expected);
    try expectDocumentHighlights(source, Position.create(4, 14), &expected);
    try expectDocumentHighlights(source, Position.create(5, 14), &expected);
    try expectDocumentHighlights(source, Position.create(7, 8), &expected);
}

test "Document highlights: Should highlight fragment when on fragment part of link to other files" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "# a b c",
        "text [link](other#a-b-c)",
        "text [link](other.md#a-B-c \"title\")",
        "text [link](./other.md#a-B-c \"title\")",
    });
    defer allocator.free(source);
    try expectDocumentHighlights(source, Position.create(1, 20), &.{
        .{ .range = Range.create(1, 17, 1, 23), .kind = .read },
        .{ .range = Range.create(2, 20, 2, 26), .kind = .read },
        .{ .range = Range.create(3, 22, 3, 28), .kind = .read },
    });
}

test "Document highlights: Should highlight links to images" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "![](./cat.gif)",
        "![](cat.gif)",
        "[cat](./cat.gif)",
        "[cat](cat.gif)",
        "",
        "[ref]: cat.gif",
        "[ref]: ./cat.gif",
    });
    defer allocator.free(source);
    const expected = [_]ExpectedHighlight{
        .{ .range = Range.create(0, 4, 0, 13), .kind = .read },
        .{ .range = Range.create(1, 4, 1, 11), .kind = .read },
        .{ .range = Range.create(2, 6, 2, 15), .kind = .read },
        .{ .range = Range.create(3, 6, 3, 13), .kind = .read },
        .{ .range = Range.create(5, 7, 5, 14), .kind = .read },
        .{ .range = Range.create(6, 7, 6, 16), .kind = .read },
    };
    try expectDocumentHighlights(source, Position.create(1, 9), &expected);
    try expectDocumentHighlights(source, Position.create(5, 9), &expected);
}

test "Document highlights: Should highlight file when on file part of link to other files" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "# a b c",
        "text [link](other#a-b-c)",
        "text [link](other.md#a-B-c \"title\")",
        "text [link](./other.md#a-B-c \"title\")",
        "text [link](other#x-y-z)",
        "text [link](other.md#x-y-z \"title\")",
        "text [link](./other.md#x-y-z \"title\")",
    });
    defer allocator.free(source);
    try expectDocumentHighlights(source, Position.create(1, 15), &.{
        .{ .range = Range.create(1, 12, 1, 17), .kind = .read },
        .{ .range = Range.create(2, 12, 2, 20), .kind = .read },
        .{ .range = Range.create(3, 12, 3, 22), .kind = .read },
        .{ .range = Range.create(4, 12, 4, 17), .kind = .read },
        .{ .range = Range.create(5, 12, 5, 20), .kind = .read },
        .{ .range = Range.create(6, 12, 6, 22), .kind = .read },
    });
}

test "Document highlights: Should highlight reference links when on link reference or definition" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[text][def]",
        "[def]",
        "[def][]",
        "[def][def]",
        "",
        "[def]: http://example.com",
    });
    defer allocator.free(source);
    const expected = [_]ExpectedHighlight{
        .{ .range = Range.create(0, 7, 0, 10), .kind = .read },
        .{ .range = Range.create(1, 1, 1, 4), .kind = .read },
        .{ .range = Range.create(2, 1, 2, 4), .kind = .read },
        .{ .range = Range.create(3, 6, 3, 9), .kind = .read },
        .{ .range = Range.create(5, 1, 5, 4), .kind = .write },
    };
    try expectDocumentHighlights(source, Position.create(0, 8), &expected);
    try expectDocumentHighlights(source, Position.create(5, 1), &expected);
}

test "Document highlights: Should highlight external links" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "text [link](http://example.com/a)",
        "text [link](http://example.com)",
        "text [link](http://example.com/a)",
        "text [link](http://example.com/b)",
        "",
        "[ref]: http://example.com/a",
        "[ref]: http://example.com/b",
    });
    defer allocator.free(source);
    const expected = [_]ExpectedHighlight{
        .{ .range = Range.create(0, 12, 0, 32), .kind = .read },
        .{ .range = Range.create(2, 12, 2, 32), .kind = .read },
        .{ .range = Range.create(5, 7, 5, 27), .kind = .read },
    };
    try expectDocumentHighlights(source, Position.create(2, 14), &expected);
    try expectDocumentHighlights(source, Position.create(5, 8), &expected);
}

test "Document highlights: Should highlight auto links" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "text [link](http://example.com)",
        "text <http://example.com>",
    });
    defer allocator.free(source);
    const expected = [_]ExpectedHighlight{
        .{ .range = Range.create(0, 12, 0, 30), .kind = .read },
        .{ .range = Range.create(1, 6, 1, 24), .kind = .read },
    };
    try expectDocumentHighlights(source, Position.create(0, 20), &expected);
    try expectDocumentHighlights(source, Position.create(1, 20), &expected);
}
