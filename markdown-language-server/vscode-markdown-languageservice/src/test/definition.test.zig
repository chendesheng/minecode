// Port of `vscode-markdown-languageservice/src/test/definition.test.ts`.
//
// Native adaptation: the upstream fixture builds `MdTableOfContentsProvider`,
// `createWorkspaceLinkCache` and `MdDefinitionProvider`; the native provider
// takes an already computed table of contents and `MdLink[]` directly. Tests
// use a small in-test `IWorkspace` that serves known documents through
// `openMarkdownDocument`/`stat` and a `tableOfContents.Resolver` backed by the
// native parser.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../parserAdapter.zig");
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Position = @import("../types/position.zig").Position;
const document_link = @import("../types/documentLink.zig");
const document_links = @import("../languageFeatures/documentLinks.zig");
const LinksInfo = document_links.LinksInfo;
const definitions = @import("../languageFeatures/definitions.zig");
const Location = definitions.Location;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const config_mod = @import("../config.zig");

const configuration = config_mod.LsConfiguration{};
const default_roots = [_]URI{.{ .scheme = "file", .path = "/workspace" }};

const KnownDocument = struct {
    uri: []const u8,
    text: []const u8,
};

/// `InMemoryWorkspace` equivalent: open/stat known documents and report a
/// directory when a known document lives below the requested resource.
const TestWorkspace = struct {
    documents: []const KnownDocument,

    fn interface(self: *TestWorkspace) IWorkspace {
        return .{
            .context = self,
            .workspace_folders = &default_roots,
            .open_markdown_document = openDocument,
            .stat = statDocument,
        };
    }

    fn find(self: *TestWorkspace, allocator: Allocator, uri: URI) !?KnownDocument {
        for (self.documents) |document| {
            const known = try uri_mod.parse(allocator, document.uri);
            if (URI.equals(known, uri)) return document;
        }
        return null;
    }

    fn openDocument(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.OwnedTextDocument {
        const self: *TestWorkspace = @ptrCast(@alignCast(context));
        const found = (try self.find(allocator, uri)) orelse return null;
        return try workspace_mod.OwnedTextDocument.init(allocator, found.uri, "markdown", 1, found.text);
    }

    fn statDocument(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.FileStat {
        const self: *TestWorkspace = @ptrCast(@alignCast(context));
        if (try self.find(allocator, uri) != null) return .{ .is_directory = false };
        for (self.documents) |document| {
            const known = try uri_mod.parse(allocator, document.uri);
            if (uri_mod.isParentDir(allocator, uri, known)) return .{ .is_directory = true };
        }
        return null;
    }

    /// `MdTableOfContentsProvider.get` for cross-file navigation.
    fn resolveToc(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?toc_mod.Resolved {
        const self: *TestWorkspace = @ptrCast(@alignCast(context));
        const workspace = self.interface();
        var document = (try workspace.open(allocator, uri)) orelse return null;
        defer document.deinit();
        var parsed = try parser_adapter.parse(allocator, &document.document);
        defer parsed.deinit();
        const toc = try toc_mod.create(allocator, parsed.tokens, &document.document);
        return .{ .toc = toc };
    }
};

const Fixture = struct {
    allocator: Allocator,
    doc: TextDocument,
    parsed: parser_adapter.Parsed,
    toc: TableOfContents,
    arena: *std.heap.ArenaAllocator,
    info: LinksInfo,

    fn init(
        allocator: Allocator,
        workspace: *TestWorkspace,
        uri: []const u8,
        source: []const u8,
    ) !Fixture {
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
        const info = try document_links.compute(arena.allocator(), &doc, &parsed.no_link_ranges, workspace.interface());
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

    fn provide(self: *Fixture, workspace: *TestWorkspace, position: Position) !?Location {
        const resolver = toc_mod.Resolver{ .context = workspace, .get = TestWorkspace.resolveToc };
        return definitions.provide(
            self.arena.allocator(),
            &self.doc,
            &self.toc,
            self.info.links,
            position,
            &configuration,
            workspace.interface(),
            resolver,
        );
    }
};

/// One upstream document set with the active document as the fixture.
const Case = struct {
    docs: []const KnownDocument,
    active: usize,
    fixture: Fixture,

    fn init(allocator: Allocator, docs: []const KnownDocument, active: usize) !Case {
        var workspace = TestWorkspace{ .documents = docs };
        var fixture = try Fixture.init(allocator, &workspace, docs[active].uri, docs[active].text);
        errdefer fixture.deinit();
        return .{ .docs = docs, .active = active, .fixture = fixture };
    }

    fn deinit(self: *Case) void {
        self.fixture.deinit();
    }

    fn definition(self: *Case, line: usize, character: usize) !?Location {
        var workspace = TestWorkspace{ .documents = self.docs };
        return self.fixture.provide(&workspace, Position.create(line, character));
    }
};

fn expectLocation(location: ?Location, uri: []const u8, line: usize) !void {
    const value = location orelse return error.TestExpectedDefinition;
    try testing.expectEqualStrings(uri, value.uri);
    try testing.expectEqual(line, value.range.start.line);
    try testing.expectEqual(line, value.range.end.line);
}

test "Definitions: Should not return definition when on link text" {
    const allocator = testing.allocator;
    var case = try Case.init(allocator, &.{.{
        .uri = "file:///workspace/doc.md",
        .text = "[ref](#abc)\n[ref]: http://example.com",
    }}, 0);
    defer case.deinit();

    try testing.expect((try case.definition(0, 1)) == null);
}

test "Definitions: Should find definition links within file from link" {
    const allocator = testing.allocator;
    var case = try Case.init(allocator, &.{.{
        .uri = "file:///workspace/doc.md",
        .text = "[link 1][abc]\n\n[abc]: https://example.com",
    }}, 0);
    defer case.deinit();

    try expectLocation(try case.definition(0, 12), "file:///workspace/doc.md", 2);
}

test "Definitions: Should find definition links using shorthand" {
    const allocator = testing.allocator;
    const document = KnownDocument{
        .uri = "file:///workspace/doc.md",
        .text = "[ref]\n\n[yes][ref]\n\n[ref]: /Hello.md",
    };
    var case = try Case.init(allocator, &.{document}, 0);
    defer case.deinit();

    try expectLocation(try case.definition(0, 2), "file:///workspace/doc.md", 4);
    try expectLocation(try case.definition(2, 7), "file:///workspace/doc.md", 4);
    try expectLocation(try case.definition(4, 2), "file:///workspace/doc.md", 4);
}

test "Definitions: Should find definition links within file from definition" {
    const allocator = testing.allocator;
    var case = try Case.init(allocator, &.{.{
        .uri = "file:///workspace/doc.md",
        .text = "[link 1][abc]\n\n[abc]: https://example.com",
    }}, 0);
    defer case.deinit();

    try expectLocation(try case.definition(2, 3), "file:///workspace/doc.md", 2);
}

test "Definitions: Should not find definition links across files" {
    const allocator = testing.allocator;
    var case = try Case.init(allocator, &.{
        .{
            .uri = "file:///workspace/doc.md",
            .text = "[link 1][abc]\n\n[abc]: https://example.com",
        },
        .{
            .uri = "file:///workspace/other.md",
            .text = "[link 1][abc]\n\n[abc]: https://example.com?bad",
        },
    }, 0);
    defer case.deinit();

    try expectLocation(try case.definition(0, 12), "file:///workspace/doc.md", 2);
}

test "Definitions: Should support going to header from link" {
    const allocator = testing.allocator;
    const document = KnownDocument{
        .uri = "file:///workspace/doc.md",
        .text = "# Header\n[text](#header)\n[ref]: #header",
    };
    var case = try Case.init(allocator, &.{document}, 0);
    defer case.deinit();

    try expectLocation(try case.definition(1, 8), "file:///workspace/doc.md", 0);
    try expectLocation(try case.definition(2, 8), "file:///workspace/doc.md", 0);
}

test "Definitions: Should support going to header across files" {
    const allocator = testing.allocator;
    const doc1 = KnownDocument{
        .uri = "file:///workspace/doc.md",
        .text = "# Header",
    };
    const doc2 = KnownDocument{
        .uri = "file:///workspace/doc2.md",
        .text = "[text](doc#header)\n[ref]: doc.md#header",
    };
    var case = try Case.init(allocator, &.{ doc1, doc2 }, 1);
    defer case.deinit();

    try expectLocation(try case.definition(0, 15), doc1.uri, 0);
    try expectLocation(try case.definition(1, 15), doc1.uri, 0);
}

test "Definitions: Should not find link definitions across files" {
    const allocator = testing.allocator;
    var case = try Case.init(allocator, &.{
        .{
            .uri = "file:///workspace/doc.md",
            .text = "[ref]",
        },
        .{
            .uri = "file:///workspace/doc2.md",
            .text = "[ref]: http://example.com",
        },
    }, 0);
    defer case.deinit();

    try testing.expect((try case.definition(0, 2)) == null);
}
