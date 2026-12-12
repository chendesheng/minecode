// Port of `vscode-markdown-languageservice/src/test/hover.test.ts`.
//
// Native adaptations:
// - the upstream fixture builds `MdTableOfContentsProvider` and `MdLinkProvider`;
//   the native service has no stateful link provider, so the fixture computes
//   `LinksInfo` once from the parsed document and passes its `MdLink` slice to
//   `MdHoverProvider` (the same adaptation as `definition.test.zig`);
// - `flatTokenizeContents`/`findMdImageSrc` tokenize the hover Markdown through
//   markdown-it. The native parser token subset has no image token, so the
//   helper extracts the image destination from the generated preview link
//   instead; the asserted URI and range are identical to upstream;
// - the workspace is the shared synchronous `InMemoryWorkspace`;
// - positions are zero-based UTF-8 byte columns, not UTF-16 LSP columns.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../parserAdapter.zig");
const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Position = @import("../types/position.zig").Position;
const document_links = @import("../languageFeatures/documentLinks.zig");
const hover_mod = @import("../languageFeatures/hover.zig");
const Hover = hover_mod.Hover;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const test_workspace = @import("inMemoryWorkspace.zig");
const InMemoryWorkspace = test_workspace.InMemoryWorkspace;
const InMemoryDocument = test_workspace.InMemoryDocument;
const workspacePath = test_workspace.workspacePath;
const joinLines = test_workspace.joinLines;
const assertRangeEqual = test_workspace.assertRangeEqual;

const configuration = LsConfiguration{};
const default_roots = [_]URI{.{ .scheme = "file", .path = "/workspace" }};

fn getHover(arena: Allocator, text: []const u8, line: usize, character: usize) !?Hover {
    const document_uri = try workspacePath(arena, &.{"doc.md"});
    const document_uri_text = try document_uri.toString(arena);

    var document = try TextDocument.init(arena, document_uri_text, "markdown", 1, text);
    const documents = try arena.alloc(InMemoryDocument, 1);
    documents[0] = .{ .uri = document_uri_text, .text = text };
    var workspace = InMemoryWorkspace{ .documents = documents, .roots = &default_roots };

    var parsed = try parser_adapter.parse(arena, &document);
    defer parsed.deinit();
    var info = try document_links.compute(arena, &document, &parsed.no_link_ranges, workspace.interface());
    defer info.deinit();

    const provider = hover_mod.MdHoverProvider.init(&configuration);
    return provider.provideHover(arena, info.links, Position.create(line, character));
}

/// Port of upstream `findMdImageSrc`: locate the generated preview image and
/// return its source URI with the `|width=...` suffix removed.
fn findMdImageSrc(arena: Allocator, contents: []const u8) !?URI {
    const marker = "![](";
    const marker_start = std.mem.indexOf(u8, contents, marker) orelse return null;
    const start = marker_start + marker.len;
    const end = std.mem.indexOfScalarPos(u8, contents, start, ')') orelse return null;
    var src = contents[start..end];
    if (src.len >= 2 and src[0] == '<' and src[src.len - 1] == '>') {
        src = src[1 .. src.len - 1];
    }

    var parsed = try uri_mod.parse(arena, src);
    if (std.mem.indexOfScalar(u8, parsed.path, '|')) |width_index| {
        parsed.path = parsed.path[0..width_index];
    }
    return parsed;
}

fn expectImageSrc(hover: *const Hover, expected: URI) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const src = (try findMdImageSrc(arena, hover.contents.value)) orelse return error.TestExpectedImage;
    try testing.expectEqualStrings(try expected.toString(arena), try src.toString(arena));
}

test "Hover: Should return nothing if not on path" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try joinLines(arena, &.{"![img](./cat.png \"title\")"});

    try testing.expect((try getHover(arena, text, 0, 0)) == null);
    try testing.expect((try getHover(arena, text, 0, 3)) == null);
    try testing.expect((try getHover(arena, text, 0, 19)) == null);
}

test "Hover: Should return image hover on MD image path" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try joinLines(arena, &.{"![img](./cat.png)"});
    const hover = (try getHover(arena, text, 0, 10)) orelse return error.TestExpectedHover;

    try expectImageSrc(&hover, try workspacePath(arena, &.{"cat.png"}));
    try assertRangeEqual(.{ .start = .{ .line = 0, .character = 7 }, .end = .{ .line = 0, .character = 16 } }, hover.range);
}

test "Hover: Should handle MD images with spaces" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try joinLines(arena, &.{"![img](<./s p a c e.png>)"});
    const hover = (try getHover(arena, text, 0, 10)) orelse return error.TestExpectedHover;

    try expectImageSrc(&hover, try workspacePath(arena, &.{"s p a c e.png"}));
    try assertRangeEqual(.{ .start = .{ .line = 0, .character = 8 }, .end = .{ .line = 0, .character = 23 } }, hover.range);
}

test "Hover: Should provide hover on <img> src" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try joinLines(arena, &.{"<img src=\"cat.png\">"});
    const hover = (try getHover(arena, text, 0, 12)) orelse return error.TestExpectedHover;

    try expectImageSrc(&hover, try workspacePath(arena, &.{"cat.png"}));
    try assertRangeEqual(.{ .start = .{ .line = 0, .character = 10 }, .end = .{ .line = 0, .character = 17 } }, hover.range);
}

test "Hover: Should return exact markdown image preview" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try joinLines(arena, &.{"![img](./cat.png)"});
    const hover = (try getHover(arena, text, 0, 10)) orelse return error.TestExpectedHover;

    try testing.expectEqual(@as(hover_mod.MarkupKind, .markdown), hover.contents.kind);
    try testing.expectEqualStrings(
        "[![](file:///workspace/cat.png|width=300)](file:///workspace/cat.png)",
        hover.contents.value,
    );
}

test "Hover: Should provide video hover for mp4 paths" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try joinLines(arena, &.{"![vid](./movie.mp4)"});
    const hover = (try getHover(arena, text, 0, 10)) orelse return error.TestExpectedHover;

    try testing.expectEqualStrings(
        "<video width=\"300\" src=\"file:///workspace/movie.mp4\" autoplay loop controls muted></video>",
        hover.contents.value,
    );
    try assertRangeEqual(.{ .start = .{ .line = 0, .character = 7 }, .end = .{ .line = 0, .character = 18 } }, hover.range);
}

test "Hover: Should not provide hover on non-media links" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try joinLines(arena, &.{"[doc](./other.md)"});
    try testing.expect((try getHover(arena, text, 0, 8)) == null);
}

test "Hover: Should return nothing for reference links" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try joinLines(arena, &.{ "[ref]", "", "[ref]: ./cat.png" });
    try testing.expect((try getHover(arena, text, 0, 2)) == null);
}

test "Hover: Should provide image hover on definition href" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try joinLines(arena, &.{"[ref]: ./cat.png"});
    const hover = (try getHover(arena, text, 0, 10)) orelse return error.TestExpectedHover;

    try expectImageSrc(&hover, try workspacePath(arena, &.{"cat.png"}));
    try assertRangeEqual(.{ .start = .{ .line = 0, .character = 7 }, .end = .{ .line = 0, .character = 16 } }, hover.range);
}
