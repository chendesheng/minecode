// Port of `vscode-markdown-languageservice/src/test/updatePastedLinks.test.ts`.
//
// Native adaptations:
// - the upstream fixture builds `MdTableOfContentsProvider`/`MdLinkProvider`
//   and an `InMemoryDocument`; the native provider computes links itself and
//   the fixture uses the synchronous `InMemoryWorkspace` plus `TextDocument`;
// - `docs.pasteTo.previewEdits(rewriteEdits)` is the shared
//   `previewTextEdits` helper from `codeActions/util.zig`;
// - `prepareDocumentPaste` returns owned JSON metadata instead of a promise;
// - every upstream assertion and document/range set is retained; positions are
//   zero-based UTF-8 byte columns, not UTF-16 LSP columns.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Range = @import("../types/range.zig").Range;
const edit_builder = @import("../util/editBuilder.zig");
const TextEdit = edit_builder.TextEdit;
const update_pasted = @import("../languageFeatures/updatePastedLinks.zig");
const MdUpdatePastedLinksProvider = update_pasted.MdUpdatePastedLinksProvider;
const test_workspace = @import("inMemoryWorkspace.zig");
const InMemoryWorkspace = test_workspace.InMemoryWorkspace;
const InMemoryDocument = test_workspace.InMemoryDocument;
const workspacePath = test_workspace.workspacePath;
const joinLines = test_workspace.joinLines;
const previewTextEdits = @import("codeActions/util.zig").previewTextEdits;

const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;

const default_roots = [_]URI{.{ .scheme = "file", .path = "/workspace" }};

/// Upstream `InMemoryDocument` for the test fixture.
const Doc = struct {
    uri: []const u8,
    document: TextDocument,
};

fn makeDoc(arena: Allocator, segments: []const []const u8, text: []const u8) !Doc {
    const resource = try workspacePath(arena, segments);
    const uri = try resource.toString(arena);
    const document = try TextDocument.init(arena, uri, "markdown", 1, text);
    return .{ .uri = uri, .document = document };
}

fn makeWorkspace(arena: Allocator, docs: []const *const Doc) !InMemoryWorkspace {
    const entries = try arena.alloc(InMemoryDocument, docs.len);
    for (docs, 0..) |doc, index| {
        entries[index] = .{ .uri = doc.uri, .text = doc.document.text };
    }
    return .{ .documents = entries, .roots = &default_roots };
}

fn replace(
    start_line: usize,
    start_character: usize,
    end_line: usize,
    end_character: usize,
    new_text: []const u8,
) TextEdit {
    return .{
        .range = Range.create(start_line, start_character, end_line, end_character),
        .new_text = new_text,
    };
}

/// Port of the upstream `applyUpdateLinksEdits` helper.
fn applyUpdateLinksEdits(
    allocator: Allocator,
    copy_from: *const Doc,
    paste_to: *const Doc,
    edits: []const TextEdit,
    workspace: *InMemoryWorkspace,
    config: *const LsConfiguration,
) !?[]u8 {
    const provider = MdUpdatePastedLinksProvider.init(config, workspace.interface());
    const metadata = try provider.prepareDocumentPaste(allocator, &copy_from.document);
    defer allocator.free(metadata);

    const rewrite_edits = (try provider.provideDocumentPasteEdits(
        allocator,
        &paste_to.document,
        edits,
        metadata,
    )) orelse return null;
    defer update_pasted.deinitEdits(allocator, rewrite_edits);

    return try previewTextEdits(allocator, &paste_to.document, rewrite_edits);
}

fn expectText(allocator: Allocator, result: ?[]u8, lines: []const []const u8) !void {
    const actual = result orelse return error.TestExpectedResult;
    defer allocator.free(actual);
    const expected = try joinLines(allocator, lines);
    defer allocator.free(expected);
    try testing.expectEqualStrings(expected, actual);
}

test "Update pasted links: Should noop for empty edit" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{}));
    const copy_from = try makeDoc(arena, &.{"other.md"}, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &.{}, &workspace, &config);
    try testing.expect(result == null);
}

test "Update pasted links: Should noop for non link paste" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{}));
    const copy_from = try makeDoc(arena, &.{"other.md"}, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 0, 0, 0, "file.md")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try testing.expect(result == null);
}

test "Update pasted links: Should noop for http link" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{}));
    const copy_from = try makeDoc(arena, &.{"other.md"}, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 0, 0, 0, "[link](http://example.com)")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try testing.expect(result == null);
}

test "Update pasted links: Should noop for absolute links" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{}));
    const copy_from = try makeDoc(arena, &.{"other.md"}, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 0, 0, 0, "[link](/other.md)")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try testing.expect(result == null);
}

test "Update pasted links: resolves a workspace-rooted link definition" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A definition whose href is rooted at `/` resolves against the workspace
    // folder, so the copy metadata carries the absolute workspace path.
    const copy_from = try makeDoc(arena, &.{"source.md"}, try joinLines(arena, &.{"[root]: /root/file.md"}));
    var workspace = try makeWorkspace(arena, &.{&copy_from});
    const provider = MdUpdatePastedLinksProvider.init(&.{}, workspace.interface());
    const metadata = try provider.prepareDocumentPaste(allocator, &copy_from.document);
    defer allocator.free(metadata);
    try testing.expect(std.mem.indexOf(u8, metadata, "/workspace/root/file.md") != null);
}

test "Update pasted links: Should rewrite basic link" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{}));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 0, 0, 0, "![](img.png \"title\")")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{"![](sub/img.png \"title\")"});
}

test "Update pasted links: Should noop if relative link isn't actually rewritten" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{}));
    const copy_from = try makeDoc(arena, &.{"other.md"}, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 0, 0, 0, "![](img.png \"title\")")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try testing.expect(result == null);
}

test "Update pasted links: Should noop when pasting into code block" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{ "```", "xxx", "```" }));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(1, 0, 1, 3, "![](img.png \"title\")")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try testing.expect(result == null);
}

test "Update pasted links: Should rewrite multiple pasted links" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{ "abc", "efg" }));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{
        replace(0, 0, 0, 3, "![](img.png \"title\") ![alt](../img2.png)"),
        replace(1, 0, 1, 3, "![](img3.png \"title\") ![alt](../img4.png)"),
    };
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{
        "![](sub/img.png \"title\") ![alt](img2.png)",
        "![](sub/img3.png \"title\") ![alt](img4.png)",
    });
}

test "Update pasted links: Should handle mix of link and non-link pastes" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{ "abc", "efg", "hij" }));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{
        replace(0, 0, 0, 3, "![](img.png \"title\") ![alt](../img2.png)"),
        replace(1, 0, 1, 3, "some text"),
        replace(2, 0, 2, 3, "![](img3.png \"title\") ![alt](../img4.png)"),
    };
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{
        "![](sub/img.png \"title\") ![alt](img2.png)",
        "some text",
        "![](sub/img3.png \"title\") ![alt](img4.png)",
    });
}

test "Update pasted links: Should rewrite basic link inline" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{ "abc xxx def", "123 xxx 456" }));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{
        replace(0, 4, 0, 7, "![](img.png \"title\")"),
        replace(1, 4, 1, 7, "![](img.png \"title\")"),
    };
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{
        "abc ![](sub/img.png \"title\") def",
        "123 ![](sub/img.png \"title\") 456",
    });
}

test "Update pasted links: Should rewrite with multiple pastes on same line" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{"123456789"}));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{
        replace(0, 1, 0, 1, "[text1](x.md \"title\")"),
        replace(0, 5, 0, 8, "[text2](y.md \"title\")"),
    };
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{"1[text1](sub/x.md \"title\")2345[text2](sub/y.md \"title\")9"});
}

test "Update pasted links: Should rewrite a multi-line paste" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{"abc"}));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 1, 0, 1, "![](img.png)\n![](img2.png)")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{"a![](sub/img.png)\n![](sub/img2.png)bc"});
}

test "Update pasted links: Should rewrite definitions" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{"abcdef"}));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 0, 0, 10, "[ref]: ./file.md")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{"[ref]: sub/file.md"});
}

test "Update pasted links: Should rewrite <img> src" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{"abcdef"}));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 1, 0, 3, "<img src=\"./cat.png\">")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{"a<img src=\"sub/cat.png\">def"});
}

test "Update pasted links: Should not apply when paste creates a new link from incomplete text" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{"a [text"}));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 7, 0, 7, "](./file.md)")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try testing.expect(result == null);
}

test "Update pasted links: Should rewrite definitions (second case)" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{"abcdef"}));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 0, 0, 10, "[ref]: ./file.md")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{"[ref]: sub/file.md"});
}

test "Update pasted links: Should noop pasting fragment back to same file" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{ "# header", "" }));
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(1, 0, 1, 3, "[a](#header)")};
    const result = try applyUpdateLinksEdits(allocator, &paste_to, &paste_to, &edits, &workspace, &config);
    try testing.expect(result == null);
}

test "Update pasted links: Should rewrite fragment link" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{"abcdef"}));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 1, 0, 3, "[text](#header)")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{"a[text](sub/other.md#header)def"});
}

test "Update pasted links: Should remove file name when copying fragment link back to own file" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{ "# header", "abcdef" }));
    const copy_from = try makeDoc(arena, &.{"other.md"}, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(1, 1, 1, 3, "[text](./doc.md#header)")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{ "# header", "a[text](#header)def" });
}

test "Update pasted links: Should respect file ending config" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const paste_to = try makeDoc(arena, &.{"doc.md"}, try joinLines(arena, &.{"abcdef"}));
    const copy_from = try makeDoc(arena, &.{ "sub", "other.md" }, "");
    var workspace = try makeWorkspace(arena, &.{&paste_to});
    const config = LsConfiguration{ .preferred_md_path_extension_style = .remove_extension };

    const edits = [_]TextEdit{replace(0, 0, 0, 10, "[ref]: ./file.md")};
    const result = try applyUpdateLinksEdits(allocator, &copy_from, &paste_to, &edits, &workspace, &config);
    try expectText(allocator, result, &.{"[ref]: sub/file"});
}

test "Update pasted links: Rewrite reference links - Should add definition when pasting reference link" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc1 = try makeDoc(arena, &.{"doc1.md"}, try joinLines(arena, &.{"abcdef"}));
    const doc2 = try makeDoc(arena, &.{"doc2.md"}, try joinLines(arena, &.{ "[ref]", "", "[ref]: http://example.com" }));
    var workspace = try makeWorkspace(arena, &.{ &doc1, &doc2 });
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(0, 3, 0, 3, "[ref]")};
    const result = try applyUpdateLinksEdits(allocator, &doc2, &doc1, &edits, &workspace, &config);
    try expectText(allocator, result, &.{ "abc[ref]def", "", "[ref]: http://example.com" });
}

test "Update pasted links: Rewrite reference links - Should not remove existing link definition" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc1 = try makeDoc(arena, &.{"doc1.md"}, try joinLines(arena, &.{
        "[ref]",
        "abc",
        "",
        "[ref]: http://example.com/1",
    }));
    const doc2 = try makeDoc(arena, &.{"doc2.md"}, try joinLines(arena, &.{
        "[ref2]",
        "",
        "[ref2]: http://example.com/2",
    }));
    var workspace = try makeWorkspace(arena, &.{ &doc1, &doc2 });
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(1, 0, 1, 3, "[ref2]")};
    const result = try applyUpdateLinksEdits(allocator, &doc2, &doc1, &edits, &workspace, &config);
    try expectText(allocator, result, &.{
        "[ref]",
        "[ref2]",
        "",
        "[ref]: http://example.com/1",
        "[ref2]: http://example.com/2",
    });
}

test "Update pasted links: Rewrite reference links - Should skip adding definition if ref exactly matches one is existing doc" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc1 = try makeDoc(arena, &.{"doc1.md"}, try joinLines(arena, &.{
        "[ref]",
        "abc",
        "",
        "[ref]: http://example.com",
    }));
    const doc2 = try makeDoc(arena, &.{"doc2.md"}, try joinLines(arena, &.{"[ref]: http://example.com"}));
    var workspace = try makeWorkspace(arena, &.{ &doc1, &doc2 });
    const config = LsConfiguration{};

    const edits = [_]TextEdit{replace(1, 0, 1, 3, "[ref]")};
    const result = try applyUpdateLinksEdits(allocator, &doc2, &doc1, &edits, &workspace, &config);
    try testing.expect(result == null);
}

test "Update pasted links: Rewrite reference links - Should add one definition per ref" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const doc1 = try makeDoc(arena, &.{"doc1.md"}, try joinLines(arena, &.{ "abcdef", "123456" }));
    const doc2 = try makeDoc(arena, &.{"doc2.md"}, try joinLines(arena, &.{
        "[ref1]: http://example.com/1",
        "[ref2]: http://example.com/2",
    }));
    var workspace = try makeWorkspace(arena, &.{ &doc1, &doc2 });
    const config = LsConfiguration{};

    const edits = [_]TextEdit{
        replace(0, 3, 0, 3, "[ref1] [ref2] [ref1]"),
        replace(1, 3, 1, 3, "[ref1] [ref2] [ref1]"),
    };
    const result = try applyUpdateLinksEdits(allocator, &doc2, &doc1, &edits, &workspace, &config);
    try expectText(allocator, result, &.{
        "abc[ref1] [ref2] [ref1]def",
        "123[ref1] [ref2] [ref1]456",
        "",
        "[ref1]: http://example.com/1",
        "[ref2]: http://example.com/2",
    });
}
