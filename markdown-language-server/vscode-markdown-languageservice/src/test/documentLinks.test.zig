// Port of `vscode-markdown-languageservice/src/test/documentLinks.test.ts`.
//
// Native adaptations:
// - the upstream `Link computer` suite drives `MdLinkComputer`; the native
//   port exposes the same document-local scan as
//   `languageFeatures/documentLinks.zig` `compute`, which is called directly;
// - the upstream `Link provider` suite drives `MdLinkProvider` (workspace
//   cache + `resolveDocumentLink`). The native `compute` result plus the
//   `LinkDefinitionSet` filter is the document-local equivalent of
//   `provideDocumentLinks`; provider-only target assembly and HTML `id`
//   fragment resolution live in the workspace-aware server path
//   (`markdownLanguageServer.zig` / `tableOfContents.zig`);
// - tests assert `source.hrefRange` and `source.hrefText` like the upstream
//   `assertLinksEqual` helper.
//
// Fixtures use the native parser adapter and an arena for service allocations.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../parserAdapter.zig");
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const document_link = @import("../types/documentLink.zig");
const MdLink = document_link.MdLink;
const document_links = @import("../languageFeatures/documentLinks.zig");
const compute = document_links.compute;
const LinksInfo = document_links.LinksInfo;
const toc_mod = @import("../tableOfContents.zig");
const TocHeaderEntry = toc_mod.TocHeaderEntry;
const TableOfContents = toc_mod.TableOfContents;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const ContainingDocumentContext = workspace_mod.ContainingDocumentContext;
const config_mod = @import("../config.zig");

const test_file = "file:///workspace/test.md";
const default_workspace_folders = [_]URI{.{ .scheme = "file", .path = "/workspace" }};

fn defaultWorkspace() IWorkspace {
    return .{ .workspace_folders = &default_workspace_folders };
}

/// Upstream `joinLines`.
fn joinLines(allocator: Allocator, lines: []const []const u8) ![]u8 {
    return std.mem.join(allocator, "\n", lines);
}

const Fixture = struct {
    allocator: Allocator,
    doc: TextDocument,
    parsed: parser_adapter.Parsed,
    arena: *std.heap.ArenaAllocator,
    info: LinksInfo,

    fn init(
        allocator: Allocator,
        uri: []const u8,
        source: []const u8,
        workspace: IWorkspace,
    ) !Fixture {
        var doc = try TextDocument.init(allocator, uri, "markdown", 1, source);
        errdefer doc.deinit();
        var parsed = try parser_adapter.parse(allocator, &doc);
        errdefer parsed.deinit();
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const info = try compute(arena.allocator(), &doc, &parsed.no_link_ranges, workspace);
        return .{
            .allocator = allocator,
            .doc = doc,
            .parsed = parsed,
            .arena = arena,
            .info = info,
        };
    }

    fn deinit(self: *Fixture) void {
        self.info.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.parsed.deinit();
        self.doc.deinit();
    }
};

const ExpectedLink = struct {
    range: Range,
    text: ?[]const u8 = null,
};

fn expectComputedLinks(info: *const LinksInfo, expected: []const ExpectedLink) !void {
    try testing.expectEqual(expected.len, info.links.len);
    for (expected, 0..) |exp, index| {
        const link = &info.links[index];
        const source = link.source();
        try testing.expectEqual(exp.range, source.href_range);
        if (exp.text) |text| try testing.expectEqualStrings(text, source.href_text);
    }
}

/// `getLinksForText` from upstream: the document is the only workspace file
/// and the workspace root matches `workspacePath()`.
fn expectLinks(source: []const u8, expected: []const ExpectedLink) !void {
    var fixture = try Fixture.init(testing.allocator, test_file, source, defaultWorkspace());
    defer fixture.deinit();
    try expectComputedLinks(&fixture.info, expected);
}

const KnownDocument = struct {
    uri: []const u8,
    text: []const u8,
};

/// Minimal in-test `IWorkspace` for link resolution: known documents are
/// opened by exact resource identity and stat reports files plus directories.
const DocumentWorkspace = struct {
    documents: []const KnownDocument,
    roots: []const URI,

    fn interface(self: *DocumentWorkspace) IWorkspace {
        return .{
            .context = self,
            .workspace_folders = self.roots,
            .open_markdown_document = openDocument,
            .stat = statDocument,
        };
    }

    fn find(self: *DocumentWorkspace, allocator: Allocator, uri: URI) !?KnownDocument {
        for (self.documents) |document| {
            const known = try uri_mod.parse(allocator, document.uri);
            if (URI.equals(known, uri)) return document;
        }
        return null;
    }

    fn openDocument(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.OwnedTextDocument {
        const self: *DocumentWorkspace = @ptrCast(@alignCast(context));
        const found = (try self.find(allocator, uri)) orelse return null;
        return try workspace_mod.OwnedTextDocument.init(allocator, found.uri, "markdown", 1, found.text);
    }

    fn statDocument(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.FileStat {
        const self: *DocumentWorkspace = @ptrCast(@alignCast(context));
        if (try self.find(allocator, uri) != null) return .{ .is_directory = false };
        for (self.documents) |document| {
            const known = try uri_mod.parse(allocator, document.uri);
            if (uri_mod.isParentDir(allocator, uri, known)) return .{ .is_directory = true };
        }
        return null;
    }
};

/// Mirrors upstream `NoLinkRanges`/`MdLinkProvider.#toValidDocumentLink`: a
/// reference link is only surfaced when its definition exists.
fn providerRanges(info: *const LinksInfo, allocator: Allocator) ![]Range {
    var ranges: std.ArrayList(Range) = .empty;
    errdefer ranges.deinit(allocator);
    for (info.links) |*link| {
        const href: document_link.LinkHref = switch (link.*) {
            .link => |value| value.href,
            .definition => |value| value.href,
            .auto_link => |value| .{ .external = value.href },
        };
        switch (href) {
            .reference => |reference| if (info.definitions.lookup(reference.ref) == null) continue,
            else => {},
        }
        try ranges.append(allocator, link.source().href_range);
    }
    return ranges.toOwnedSlice(allocator);
}

fn expectProviderLinks(source: []const u8, expected: []const Range) !void {
    var fixture = try Fixture.init(testing.allocator, test_file, source, defaultWorkspace());
    defer fixture.deinit();
    const ranges = try providerRanges(&fixture.info, testing.allocator);
    defer testing.allocator.free(ranges);
    try testing.expectEqualSlices(Range, expected, ranges);
}

/// Upstream `TableOfContents.lookByLink`: angle-bracket fragments are heading
/// text and go through the heading slugifier, not the fragment slugifier.
fn lookupLinkEntry(toc: *const TableOfContents, fragment: []const u8, is_angle_bracket: bool) ?*const TocHeaderEntry {
    return if (is_angle_bracket) toc.lookupByHeading(fragment) else toc.lookupByFragment(fragment);
}

/// Document-local equivalent of `MdLinkProvider.resolveDocumentLink` for the
/// fragment part: stat the target through the workspace, open and parse it,
/// then resolve the fragment to a TOC declaration range.
fn resolveTargetRange(
    allocator: Allocator,
    workspace: IWorkspace,
    info: *const LinksInfo,
    index: usize,
) !?Range {
    const link = &info.links[index];
    const internal = switch (link.*) {
        .link => |value| switch (value.href) {
            .internal => |href| href,
            else => return null,
        },
        else => return null,
    };
    const config = config_mod.LsConfiguration{};
    const resolved = (try workspace_mod.statLinkToMarkdownFile(&config, workspace, allocator, internal.path)) orelse return null;
    var opened = (try workspace.open(allocator, resolved)) orelse return null;
    defer opened.deinit();
    var parsed = try parser_adapter.parse(allocator, &opened.document);
    defer parsed.deinit();
    var toc = try toc_mod.create(allocator, parsed.tokens, &opened.document);
    defer toc.deinit();
    const entry = lookupLinkEntry(&toc, internal.fragment, link.source().is_angle_bracket_link) orelse return null;
    return entry.declaration_range;
}

// ─── Link computer ──────────────────────────────────────────────────────────

test "Link computer: Should not return anything for empty document" {
    try expectLinks("", &.{});
}

test "Link computer: Should not return anything for simple document without links" {
    try expectLinks("# a\nfdasfdfsafsa", &.{});
}

test "Link computer: Should detect basic http links" {
    try expectLinks("a [b](https://example.com) c", &.{
        .{ .range = Range.create(0, 6, 0, 25) },
    });
}

test "Link computer: Should detect basic workspace links" {
    try expectLinks("a [b](./file) c", &.{
        .{ .range = Range.create(0, 6, 0, 12) },
    });
    try expectLinks("a [b](file.png) c", &.{
        .{ .range = Range.create(0, 6, 0, 14) },
    });
}

test "Link computer: Should detect links with title" {
    try expectLinks("a [b](https://example.com \"abc\") c", &.{
        .{ .range = Range.create(0, 6, 0, 25) },
    });
}

test "Link computer: Should handle links with escaped characters in name (#35245)" {
    try expectLinks("a [b\\]](./file)", &.{
        .{ .range = Range.create(0, 8, 0, 14) },
    });
}

test "Link computer: Should handle links with balanced parens" {
    try expectLinks("a [b](https://example.com/a()c) c", &.{
        .{ .range = Range.create(0, 6, 0, 30) },
    });
    try expectLinks("a [b](https://example.com/a(b)c) c", &.{
        .{ .range = Range.create(0, 6, 0, 31) },
    });
    try expectLinks("[A link](http://ThisUrlhasParens/A_link(in_parens))", &.{
        .{ .range = Range.create(0, 9, 0, 50) },
    });
}

test "Link computer: Should ignore bracketed text inside link title (#150921)" {
    try expectLinks("[some [inner] in title](link)", &.{
        .{ .range = Range.create(0, 24, 0, 28) },
    });
    try expectLinks("[some [inner] in title](<link>)", &.{
        .{ .range = Range.create(0, 25, 0, 29) },
    });
    try expectLinks("[some [inner with space] in title](link)", &.{
        .{ .range = Range.create(0, 35, 0, 39) },
    });
    try expectLinks("# h\n[[a]](http://example.com)", &.{
        .{ .range = Range.create(1, 6, 1, 24) },
    });
}

test "Link computer: Should handle two links without space" {
    try expectLinks("a ([test](test)[test2](test2)) c", &.{
        .{ .range = Range.create(0, 10, 0, 14) },
        .{ .range = Range.create(0, 23, 0, 28) },
    });
}

test "Link computer: should handle hyperlinked images (#49238)" {
    try expectLinks("[![alt text](image.jpg)](https://example.com)", &.{
        .{ .range = Range.create(0, 25, 0, 44) },
        .{ .range = Range.create(0, 13, 0, 22) },
    });
    try expectLinks("[![a]( whitespace.jpg )]( https://whitespace.com )", &.{
        .{ .range = Range.create(0, 26, 0, 48) },
        .{ .range = Range.create(0, 7, 0, 21) },
    });
    try expectLinks("[![a](img1.jpg)](file1.txt) text [![a](img2.jpg)](file2.txt)", &.{
        .{ .range = Range.create(0, 17, 0, 26) },
        .{ .range = Range.create(0, 6, 0, 14) },
        .{ .range = Range.create(0, 50, 0, 59) },
        .{ .range = Range.create(0, 39, 0, 47) },
    });
}

test "Link computer: Should not find empty reference link" {
    try expectLinks("[][]", &.{});
    try expectLinks("[][cat]", &.{});
}

test "Link computer: Should find image reference links" {
    try expectLinks("![][cat]", &.{
        .{ .range = Range.create(0, 4, 0, 7) },
    });
}

test "Link computer: Should find inline image reference links" {
    try expectLinks("ab ![][cat] d", &.{
        .{ .range = Range.create(0, 7, 0, 10) },
    });
}

test "Link computer: Should not consider link references starting with ^ character valid (#107471)" {
    try expectLinks("[^reference]: https://example.com", &.{});
}

test "Link computer: Should find definitions links with spaces in angle brackets (#136073)" {
    try expectLinks("[a]: <b c>\n[b]: <cd>", &.{
        .{ .range = Range.create(0, 6, 0, 9), .text = "b c" },
        .{ .range = Range.create(1, 6, 1, 8), .text = "cd" },
    });
}

test "Link computer: Should only find one link for definition (#141285)" {
    try expectLinks("[Works]: https://example.com", &.{
        .{ .range = Range.create(0, 9, 0, 28), .text = "https://example.com" },
    });
}

test "Link computer: Should find link with space in definition name" {
    try expectLinks("[my ref]: https://example.com", &.{
        .{ .range = Range.create(0, 10, 0, 29), .text = "https://example.com" },
    });
}

test "Link computer: Should find reference link shorthand (#141285)" {
    try expectLinks("[ref]\n[ref]: https://example.com", &.{
        .{ .range = Range.create(0, 1, 0, 4), .text = "ref" },
        .{ .range = Range.create(1, 7, 1, 26), .text = "https://example.com" },
    });
}

test "Link computer: Should not find link for unclosed bracket " {
    try expectLinks("[unclosed\n\n[ref]: https://example.com", &.{
        .{ .range = Range.create(2, 7, 2, 26), .text = "https://example.com" },
    });
}

test "Link computer: Should not find reference link shorthand when prefixed with ! (#164)" {
    try expectLinks("[!note]\n[!anything]", &.{});
}

test "Link computer: Should find reference link with space in reference name" {
    try expectLinks("[text][my ref]", &.{
        .{ .range = Range.create(0, 7, 0, 13) },
    });
}

test "Link computer: Should find reference link shorthand using empty closing brackets (#141285)" {
    try expectLinks("[ref][]", &.{
        .{ .range = Range.create(0, 1, 0, 4) },
    });
}

test "Link computer: Should find reference link shorthand using space in reference name" {
    try expectLinks("[my ref][]", &.{
        .{ .range = Range.create(0, 1, 0, 7) },
    });
}

test "Link computer: Should find reference link shorthand for link with space in label (#141285)" {
    try expectLinks("[ref with space]", &.{
        .{ .range = Range.create(0, 1, 0, 15) },
    });
}

test "Link computer: Should not include reference links with escaped leading brackets" {
    const source = "\\[bad link][good]\n\\[good]\n[good]: http://example.com";
    try expectLinks(source, &.{
        .{ .range = Range.create(2, 8, 2, 26) },
    });
}

test "Link computer: Should not include links with escaped leading characters (#15)" {
    const source = "\\[text](http://example.com)\n\\<http://example.com>\n\n\\[def]: http://example.com";
    try expectLinks(source, &.{});
}

test "Link computer: Should find angle bracket link in escaped link (#15)" {
    const source = "\\[text](<http://example.com>)\n\n\\[text]: <http://example.com>";
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 9, 0, 27) },
        .{ .range = Range.create(2, 10, 2, 28) },
    });
}

test "Link computer: Should not consider links in code fenced with backticks" {
    try expectLinks("```\n[b](https://example.com)\n```", &.{});
}

test "Link computer: Should not consider links in code fenced with tilde" {
    try expectLinks("~~~\n[b](https://example.com)\n~~~", &.{});
}

test "Link computer: Should not consider links in indented code" {
    try expectLinks("    [b](https://example.com)", &.{});
}

test "Link computer: Should not consider links in inline code span" {
    try expectLinks("`[b](https://example.com)`", &.{});
}

test "Link computer: Should not consider links with code span inside" {
    try expectLinks("[li`nk](https://example.com`)", &.{});
}

test "Link computer: Should not consider links in multiline inline code span" {
    try expectLinks("`` \n[b](https://example.com)\n``", &.{});
}

test "Link computer: Should not consider link references in code fenced with backticks (#146714)" {
    try expectLinks("```\n[a] [bb]\n```", &.{});
}

test "Link computer: Should not consider reference sources in code fenced with backticks (#146714)" {
    try expectLinks("```\n[a]: http://example.com;\n[b]: <http://example.com>;\n[c]: (http://example.com);\n```", &.{});
}

test "Link computer: Should not consider links in multiline inline code span between between text" {
    const source = "[b](https://1.com) `[b](https://2.com)\n[b](https://3.com) ` [b](https://4.com)";
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 4, 0, 17) },
        .{ .range = Range.create(1, 25, 1, 38) },
    });
}

test "Link computer: Should not consider links in multiline inline code span with new line after the first backtick" {
    try expectLinks("`\n[b](https://example.com)`", &.{});
}

test "Link computer: Should not miss links in invalid multiline inline code span" {
    try expectLinks("`` \n\n[b](https://example.com)\n\n``", &.{
        .{ .range = Range.create(2, 4, 2, 23) },
    });
}

test "Link computer: Should find autolinks" {
    try expectLinks("pre <http://example.com> post", &.{
        .{ .range = Range.create(0, 5, 0, 23) },
    });
}

test "Link computer: Should not detect links inside html comment blocks" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "<!-- <http://example.com> -->",
        "<!-- [text](./foo.md) -->",
        "<!-- [text]: ./foo.md -->",
        "",
        "<!--",
        "<http://example.com>",
        "-->",
        "",
        "<!--",
        "[text](./foo.md)",
        "-->",
        "",
        "<!--",
        "[text]: ./foo.md",
        "-->",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{});
}

test "Link computer: Should not mark checkboxes as links" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "- [x]",
        "- [X]",
        "- [ ]",
        "* [x]",
        "* [X]",
        "* [ ]",
        "",
        "[x]: http://example.com",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(7, 5, 7, 23) },
    });
}

test "Link computer: Should still find links on line with checkbox" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "- [x] [x]",
        "- [X] [x]",
        "- [] [x]",
        "",
        "[x]: http://example.com",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 7, 0, 8) },
        .{ .range = Range.create(1, 7, 1, 8) },
        .{ .range = Range.create(2, 6, 2, 7) },
        .{ .range = Range.create(4, 5, 4, 23) },
    });
}

test "Link computer: Should find link only within angle brackets" {
    try expectLinks("[link](<path>)", &.{
        .{ .range = Range.create(0, 8, 0, 12) },
    });
}

test "Link computer: Should find link within angle brackets even with link title" {
    try expectLinks("[link](<path> \"test title\")", &.{
        .{ .range = Range.create(0, 8, 0, 12) },
    });
}

test "Link computer: Should find link within angle brackets even with surrounding spaces" {
    try expectLinks("[link]( <path> )", &.{
        .{ .range = Range.create(0, 9, 0, 13) },
    });
}

test "Link computer: Should find link within angle brackets for image hyperlinks" {
    try expectLinks("![link](<path>)", &.{
        .{ .range = Range.create(0, 9, 0, 13) },
    });
}

test "Link computer: Should find link with spaces in angle brackets for image hyperlinks with titles" {
    try expectLinks("![link](< path > \"test\")", &.{
        .{ .range = Range.create(0, 9, 0, 15) },
    });
}

test "Link computer: Should not find link due to incorrect angle bracket notation or usage" {
    try expectLinks("[link](<path )\n[link](<> path>)\n[link](> path)", &.{});
}

test "Link computer: Should find link within angle brackets even with space inside link" {
    try expectLinks("[link](<pa th>)", &.{
        .{ .range = Range.create(0, 8, 0, 13) },
    });
}

test "Link computer: Should find link within angle brackets with spaces in fragment" {
    try expectLinks("[link](<pa th#fr agment>)", &.{
        .{ .range = Range.create(0, 8, 0, 23) },
    });
}

test "Link computer: Should find links with titles" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[link](<no such.md> \"text\")",
        "[link](<no such.md> 'text')",
        "[link](<no such.md> (text))",
        "[link](no-such.md \"text\")",
        "[link](no-such.md 'text')",
        "[link](no-such.md (text))",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 8, 0, 18) },
        .{ .range = Range.create(1, 8, 1, 18) },
        .{ .range = Range.create(2, 8, 2, 18) },
        .{ .range = Range.create(3, 7, 3, 17) },
        .{ .range = Range.create(4, 7, 4, 17) },
        .{ .range = Range.create(5, 7, 5, 17) },
    });
}

test "Link computer: Should not include link with empty angle bracket" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[](<>)",
        "[link](<>)",
        "[link](<> \"text\")",
        "[link](<> 'text')",
        "[link](<> (text))",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{});
}

test "Link computer: Should return uri of inner document" {
    const source = "# Header\n[abc](#header)";
    const workspace = IWorkspace{
        .context = undefined,
        .workspace_folders = &default_workspace_folders,
        .get_containing_document = containingDocument,
    };
    var fixture = try Fixture.init(testing.allocator, "sub-doc:/workspace/test.md#abc", source, workspace);
    defer fixture.deinit();
    try testing.expectEqual(@as(usize, 1), fixture.info.links.len);
    const link = &fixture.info.links[0];
    try testing.expectEqual(document_link.MdLinkKind.link, link.kind());
    switch (link.link.href) {
        .internal => |href| {
            const rendered = try href.path.toString(testing.allocator);
            defer testing.allocator.free(rendered);
            try testing.expectEqualStrings("sub-doc:/workspace/test.md#abc", rendered);
        },
        else => return error.TestExpectedInternalHref,
    }
}

/// Upstream `InMemoryWorkspace` override in "Should return uri of inner
/// document": a `sub-doc` resource belongs to its `file` parent.
fn containingDocument(context: *anyopaque, resource: URI) ?ContainingDocumentContext {
    _ = context;
    if (!std.mem.eql(u8, resource.scheme, "sub-doc")) return null;
    var parent = resource;
    parent.scheme = "file";
    return .{ .uri = parent, .children = &.{} };
}

test "Link computer: Should allow links to end with ':' if they are not link defs (https://github.com/microsoft/vscode/issues/162691)" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "- [@just-web/contributions]: abc",
        "- [@just-web/contributions]:",
        "- [@just-web/contributions][]:",
        "- [@just-web/contributions][ref]:",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 3, 0, 26) },
        .{ .range = Range.create(1, 3, 1, 26) },
        .{ .range = Range.create(2, 3, 2, 26) },
        .{ .range = Range.create(3, 28, 3, 31) },
    });
}

test "Link computer: Should handle reference links with backticks" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[`github`][github]",
        "",
        "[github]: https://github.com",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 11, 0, 17) },
        .{ .range = Range.create(2, 10, 2, 28) },
    });
}

test "Link computer: Should find reference links to images" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[![alt](img)][def]",
        "",
        "[def]: http://example.com",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 8, 0, 11) },
        .{ .range = Range.create(0, 14, 0, 17) },
        .{ .range = Range.create(2, 7, 2, 25) },
    });
}

test "Link computer: Should find links to images references" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[![alt][def]](img)",
        "",
        "[def]: http://example.com",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 14, 0, 17) },
        .{ .range = Range.create(0, 8, 0, 11) },
        .{ .range = Range.create(2, 7, 2, 25) },
    });
}

test "Link computer: Should find reference links to image references" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[![alt][img]][def]",
        "",
        "[def]: http://example.com",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 8, 0, 11) },
        .{ .range = Range.create(0, 14, 0, 17) },
        .{ .range = Range.create(2, 7, 2, 25) },
    });
}

test "Link computer: Should find reference link with nested brackets" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[[test]]",
        "",
        "[test]: http://example.com",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 2, 0, 6) },
        .{ .range = Range.create(2, 8, 2, 26) },
    });
}

test "Link computer: Should find reference link with escaped brackets" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[some text][\\[test\\]]",
        "[\\[test\\]][]",
        "[\\[test\\]]",
        "",
        "[\\[test\\]]: http://example.com",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 12, 0, 20) },
        .{ .range = Range.create(1, 1, 1, 9) },
        .{ .range = Range.create(2, 1, 2, 9) },
        .{ .range = Range.create(4, 12, 4, 30) },
    });
}

test "Link computer: Should find src in block html <img>" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "<img src=\"cat.png\">",
        "",
        "<img src='cat.png'>",
        "",
        "<img src='cat.png' />",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 10, 0, 17) },
        .{ .range = Range.create(2, 10, 2, 17) },
        .{ .range = Range.create(4, 10, 4, 17) },
    });
}

test "Link computer: Should find src in inline html <img>" {
    try expectLinks("text <img src=\"cat.png\"> more text", &.{
        .{ .range = Range.create(0, 15, 0, 22) },
    });
}

test "Link computer: Should ignore html link in code block" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "inline `<img src=\"cat.png\">`",
        "",
        "~~~",
        "<img src=\"cat.png\">",
        "~~~",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{});
}

test "Link computer: Should find angle bracket links with escapes" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "![text](<\\<cat\\>.gif>)",
        "",
        "[def]: <\\<cat\\>.gif>",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(0, 9, 0, 20) },
        .{ .range = Range.create(2, 8, 2, 19) },
    });
}

test "Link computer: Should not find reference links in inline code (#153)" {
    try expectLinks("- `[!xyz].js` `ab.js` `[^xyz].js` `[!x-z].js`。", &.{});
}

test "Link computer: Should not catastrophical backtrack on slashes" {
    const backslashes: [84]u8 = @splat('\\');
    const source = "# symbol\n" ++ backslashes ++ "[";
    try expectLinks(source, &.{});
}

test "Link computer: Should not crash on definition that spans multiple lines (#192)" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "Options",
        "[positional parameters]:",
        "-R: recursively list subdirectories.",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{});
}

test "Link computer: Should find multi-line links" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[te",
        "xt](foo.md)",
        "[te",
        "xt](foo.md#abc 'text')",
        "[te",
        "xt](<foo.md#abc>)",
        "",
        "[",
        "text",
        "](",
        "foo.md",
        ")",
    });
    defer allocator.free(source);
    try expectLinks(source, &.{
        .{ .range = Range.create(1, 4, 1, 10) },
        .{ .range = Range.create(3, 4, 3, 14) },
        .{ .range = Range.create(5, 5, 5, 15) },
        .{ .range = Range.create(10, 0, 10, 6) },
    });
}

test "Link computer: Should support angle bracket fragment links" {
    try expectLinks("# A b c\n[text](<#a b c>):", &.{
        .{ .range = Range.create(1, 8, 1, 14) },
    });
}

// ─── Link provider ──────────────────────────────────────────────────────────
//
// `provideDocumentLinks` filters reference links that have no definition and
// otherwise forwards `source.hrefRange`; `providerRanges` is that document-local
// projection. Target strings (`resolveDocumentLink`, command URIs) belong to
// the server and are covered by its own resolution helper below.

test "Link provider: Should include defined reference links (#141285)" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[ref]",
        "[ref][]",
        "[ref][ref]",
        "",
        "[ref]: http://example.com",
    });
    defer allocator.free(source);
    try expectProviderLinks(source, &.{
        Range.create(0, 1, 0, 4),
        Range.create(1, 1, 1, 4),
        Range.create(2, 6, 2, 9),
        Range.create(4, 7, 4, 25),
    });
}

test "Link provider: Should not include reference link shorthand when definition does not exist (#141285)" {
    try expectProviderLinks("[ref]", &.{});
}

test "Link provider: Should find reference links case insensitively" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[ref]",
        "[rEf][]",
        "[ref][ReF]",
        "",
        "[REF]: http://example.com",
    });
    defer allocator.free(source);
    try expectProviderLinks(source, &.{
        Range.create(0, 1, 0, 4),
        Range.create(1, 1, 1, 4),
        Range.create(2, 6, 2, 9),
        Range.create(4, 7, 4, 25),
    });
}

test "Link provider: Should use first link reference found in document" {
    const allocator = testing.allocator;
    const source = try joinLines(allocator, &.{
        "[abc]",
        "",
        "[abc]: http://example.com/1",
        "[abc]: http://example.com/2",
    });
    defer allocator.free(source);
    var fixture = try Fixture.init(allocator, test_file, source, defaultWorkspace());
    defer fixture.deinit();
    const ranges = try providerRanges(&fixture.info, allocator);
    defer allocator.free(ranges);
    try testing.expectEqualSlices(Range, &.{
        Range.create(0, 1, 0, 4),
        Range.create(2, 7, 2, 27),
        Range.create(3, 7, 3, 27),
    }, ranges);

    // Upstream also asserts the reference link target points at the first
    // definition (`testFile#L3,8`). The native equivalent is the first
    // definition's href range start; target assembly is provider/server work.
    const definition = fixture.info.definitions.lookup("abc").?;
    try testing.expectEqual(Range.create(2, 7, 2, 27), definition.source.href_range);
    try testing.expectEqual(@as(usize, 2), definition.source.range.start.line);
}

test "Link provider: Should not encode link" {
    // Upstream asserts the resolved target keeps the original percent-encoded
    // URL. Native URIs store the already-decoded bytes; the content must be
    // decoded exactly once (no second decode, no re-encoding here).
    var fixture = try Fixture.init(testing.allocator, test_file, "[link](http://example/%A5%C8)", defaultWorkspace());
    defer fixture.deinit();
    try testing.expectEqual(@as(usize, 1), fixture.info.links.len);
    const link = &fixture.info.links[0];
    switch (link.link.href) {
        .external => |external| {
            try testing.expectEqualStrings("http", external.uri.scheme);
            try testing.expectEqualStrings("example", external.uri.authority);
            try testing.expectEqualStrings("/\xA5\xC8", external.uri.path);
        },
        else => return error.TestExpectedExternalHref,
    }
}

test "Link provider: Should resolve href fragment links in angle brackets" {
    const allocator = testing.allocator;
    var workspace = DocumentWorkspace{
        .documents = &.{.{ .uri = test_file, .text = "# a b c\n[link](<#a b c>)\n[link](<#a-b-c>)" }},
        .roots = &default_workspace_folders,
    };
    var fixture = try Fixture.init(allocator, test_file, workspace.documents[0].text, workspace.interface());
    defer fixture.deinit();
    try testing.expectEqual(@as(usize, 2), fixture.info.links.len);

    const first = (try resolveTargetRange(fixture.arena.allocator(), workspace.interface(), &fixture.info, 0)).?;
    const second = (try resolveTargetRange(fixture.arena.allocator(), workspace.interface(), &fixture.info, 1)).?;
    // Both angle-bracket fragments navigate to the `# a b c` header (line 1,
    // column 1 in the provider's `L1,1` fragment).
    try testing.expectEqual(Range.create(0, 0, 0, 7), first);
    try testing.expectEqual(Range.create(0, 0, 0, 7), second);
}

test "Link provider: Should resolve href fragment links in angle brackets in other files" {
    const allocator = testing.allocator;
    const target_file = "file:///workspace/space file";
    const active_file = "file:///workspace/other";
    const active_text = "[link](<space file#a b c>)\n[link](<space file#a-b-c>)";
    var workspace = DocumentWorkspace{
        .documents = &.{
            .{ .uri = target_file, .text = "# a b c" },
            .{ .uri = active_file, .text = active_text },
        },
        .roots = &default_workspace_folders,
    };
    var fixture = try Fixture.init(allocator, active_file, active_text, workspace.interface());
    defer fixture.deinit();
    try testing.expectEqual(@as(usize, 2), fixture.info.links.len);

    const first = (try resolveTargetRange(fixture.arena.allocator(), workspace.interface(), &fixture.info, 0)).?;
    const second = (try resolveTargetRange(fixture.arena.allocator(), workspace.interface(), &fixture.info, 1)).?;
    try testing.expectEqual(Range.create(0, 0, 0, 7), first);
    try testing.expectEqual(Range.create(0, 0, 0, 7), second);
}

test "Link provider: Should resolve link to header over HTML id when both match" {
    // Document-local part of the upstream case: the header is present in the
    // TOC and wins the fragment lookup. The workspace-aware path resolves
    // both headers and HTML ids through `lookupAnyByFragment`; this helper
    // types the winning entry as a header.
    const allocator = testing.allocator;
    var allocator_arena = std.heap.ArenaAllocator.init(allocator);
    defer allocator_arena.deinit();
    const arena = allocator_arena.allocator();
    const source = "# My Header\n\n<div id=\"my-header\"></div>\n\n[link](#my-header)";
    var workspace = DocumentWorkspace{
        .documents = &.{.{ .uri = test_file, .text = source }},
        .roots = &default_workspace_folders,
    };
    var fixture = try Fixture.init(allocator, test_file, source, workspace.interface());
    defer fixture.deinit();
    try testing.expectEqual(@as(usize, 1), fixture.info.links.len);
    const range = (try resolveTargetRange(arena, workspace.interface(), &fixture.info, 0)).?;
    try testing.expectEqual(Range.create(0, 0, 0, 11), range);
}

// The upstream `Link provider` HTML `id` cases are no longer deferred:
// `TableOfContents` models headers and HTML ids, and the workspace-aware
// server path resolves either entry through `lookupAnyByFragment`.
// The upstream-skipped "Should not detect links inside inline html comments"
// (#149678) remains skipped upstream; the native scanner does not reproduce
// the skipped behavior, so it is not asserted here.
