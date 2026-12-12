// Port of `vscode-markdown-languageservice/src/test/codeActions/removeLinkDefinition.test.ts`.
//
// Native adaptations:
// - the upstream fixture creates `MdLinkProvider` and `DiagnosticComputer`;
//   the native fixture parses the document and computes diagnostics through
//   `diagnostics.DiagnosticComputer` with the in-memory workspace resolver;
//   the same result's computed `MdLink` slice is passed to the provider so it
//   can resolve the native diagnostics (which omit the upstream
//   `diagnostic.data` link payload) back to their definitions;
// - `applyActionEdit` is the shared `test/codeActions/util.zig` preview helper;
// - positions are zero-based UTF-8 byte columns.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../../parserAdapter.zig");
const text_document = @import("../../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../../types/position.zig");
const range_mod = @import("../../types/range.zig");
const Range = range_mod.Range;
const diagnostics = @import("../../languageFeatures/diagnostics.zig");
const DiagnosticComputer = diagnostics.DiagnosticComputer;
const remove = @import("../../languageFeatures/codeActions/removeLinkDefinition.zig");
const MdRemoveLinkDefinitionCodeActionProvider = remove.MdRemoveLinkDefinitionCodeActionProvider;
const code_action = @import("../../languageFeatures/codeActions/codeActionTypes.zig");
const CodeAction = code_action.CodeAction;
const CodeActionContext = code_action.CodeActionContext;
const config_mod = @import("../../config.zig");
const toc_mod = @import("../../tableOfContents.zig");
const uri_mod = @import("../../util/uri.zig");
const URI = uri_mod.URI;
const test_workspace = @import("../inMemoryWorkspace.zig");
const InMemoryWorkspace = test_workspace.InMemoryWorkspace;
const InMemoryDocument = test_workspace.InMemoryDocument;
const joinLines = test_workspace.joinLines;
const test_util = @import("util.zig");

const doc_uri = test_util.test_uri;
const configuration = config_mod.LsConfiguration{};

const Fixture = struct {
    allocator: Allocator,
    arena: *std.heap.ArenaAllocator,
    doc: TextDocument,
    parsed: parser_adapter.Parsed,
    documents: []InMemoryDocument,
    roots: []URI,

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

        return .{
            .allocator = allocator,
            .arena = arena,
            .doc = doc,
            .parsed = parsed,
            .documents = documents,
            .roots = roots,
        };
    }

    fn deinit(self: *Fixture) void {
        self.parsed.deinit();
        self.doc.deinit();
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.* = undefined;
    }

    fn getActions(self: *Fixture, position: position_mod.Position) ![]CodeAction {
        return self.getActionsWithContext(position, .{});
    }

    fn getActionsWithContext(
        self: *Fixture,
        position: position_mod.Position,
        context: CodeActionContext,
    ) ![]CodeAction {
        var workspace = InMemoryWorkspace{ .documents = self.documents, .roots = self.roots };
        const resolver = toc_mod.Resolver{
            .context = &workspace,
            .get = InMemoryWorkspace.resolveToc,
        };
        const computer = DiagnosticComputer{
            .configuration = &configuration,
            .workspace = workspace.interface(),
            .toc_resolver = resolver,
        };
        var result = try computer.compute(
            self.allocator,
            &self.doc,
            self.parsed.tokens,
            &self.parsed.no_link_ranges,
            diagnostics.default_diagnostics_options,
        );
        defer result.deinit();

        var provider = MdRemoveLinkDefinitionCodeActionProvider.init(self.allocator);
        var action_context = context;
        action_context.diagnostics = result.diagnostics;
        return provider.getActions(
            &self.doc,
            result.links,
            Range.create(position.line, position.character, position.line, position.character),
            action_context,
        );
    }
};

fn expectActionContent(
    fixture: *Fixture,
    actions: []CodeAction,
    expected_lines: []const []const u8,
) !void {
    try testing.expectEqual(@as(usize, 1), actions.len);
    const edit = if (actions[0].edit) |*value| value else return error.MissingEdit;
    const new_content = try test_util.previewWorkspaceEdit(fixture.allocator, &fixture.doc, edit);
    defer fixture.allocator.free(new_content);
    const expected = try joinLines(fixture.allocator, expected_lines);
    defer fixture.allocator.free(expected);
    try testing.expectEqualStrings(expected, new_content);
}

test "Remove link definition code action: Should not return code action when not on link" {
    var fixture = try Fixture.init(testing.allocator, &.{"test"});
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try testing.expectEqual(@as(usize, 0), actions.len);
}

test "Remove link definition code action: Should not return action when not on unused definition" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "text",
        "",
        "[def]: http://example.com",
        "",
        "more text",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try testing.expectEqual(@as(usize, 0), actions.len);
}

test "Remove link definition code action: Should return when on unused definition" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "text",
        "",
        "[def]: http://example.com",
        "",
        "more text",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 2, .character = 3 });
    defer code_action.deinitActions(actions);
    try testing.expectEqual(@as(usize, 1), actions.len);
    try testing.expectEqualStrings(remove.remove_unused_definition_title, actions[0].title);
    try testing.expectEqualStrings(code_action.CodeActionKind.quick_fix, actions[0].kind);
    try testing.expect(actions[0].command == null);
    try testing.expect(!actions[0].is_preferred);

    try expectActionContent(&fixture, actions, &.{
        "text",
        "",
        "",
        "more text",
    });
}

test "Remove link definition code action: Should remove entire line instead of leaving blank line" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[a]: http://example.com \"title\"",
        "[b]: http://example.com/b \"title2\"",
        "[c]: http://example.com/c \"title3\"",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 1, .character = 3 });
    defer code_action.deinitActions(actions);
    try testing.expectEqual(@as(usize, 1), actions.len);

    try expectActionContent(&fixture, actions, &.{
        "[a]: http://example.com \"title\"",
        "[c]: http://example.com/c \"title3\"",
    });
}

test "Remove link definition code action: Should return when on unused definition with title" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "text",
        "",
        "[def]: http://example.com \"title\"",
        "",
        "more text",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 2, .character = 3 });
    defer code_action.deinitActions(actions);
    try testing.expectEqual(@as(usize, 1), actions.len);

    try expectActionContent(&fixture, actions, &.{
        "text",
        "",
        "",
        "more text",
    });
}

test "Remove link definition code action: Should return action when on duplicate definition" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "text",
        "",
        "[def]: http://example.com/first",
        "[def]: http://example.com/second",
        "",
        "more text",
    });
    defer fixture.deinit();

    {
        const actions = try fixture.getActions(.{ .line = 2, .character = 3 });
        defer code_action.deinitActions(actions);
        try testing.expectEqual(@as(usize, 1), actions.len);

        try expectActionContent(&fixture, actions, &.{
            "text",
            "",
            "[def]: http://example.com/second",
            "",
            "more text",
        });
    }
    {
        const actions = try fixture.getActions(.{ .line = 3, .character = 3 });
        defer code_action.deinitActions(actions);
        try testing.expectEqual(@as(usize, 1), actions.len);

        try expectActionContent(&fixture, actions, &.{
            "text",
            "",
            "[def]: http://example.com/first",
            "",
            "more text",
        });
    }
}

test "Remove link definition code action: Should prefer unused code action if link definition is both unused and duplicated" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "text",
        "",
        "[def]: http://example.com \"title\"",
        "[def]: http://example.com/other \"title2\"",
        "",
        "more text",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 2, .character = 3 });
    defer code_action.deinitActions(actions);
    try testing.expectEqual(@as(usize, 1), actions.len);

    try expectActionContent(&fixture, actions, &.{
        "text",
        "",
        "[def]: http://example.com/other \"title2\"",
        "",
        "more text",
    });
}

test "Remove link definition code action: Should return duplicate action when definitions are used" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "text [text][def]",
        "",
        "[def]: http://example.com/first",
        "[def]: http://example.com/second",
        "",
        "more text",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 2, .character = 3 });
    defer code_action.deinitActions(actions);
    try testing.expectEqual(@as(usize, 1), actions.len);
    try testing.expectEqualStrings(remove.remove_duplicate_definition_title, actions[0].title);

    try expectActionContent(&fixture, actions, &.{
        "text [text][def]",
        "",
        "[def]: http://example.com/second",
        "",
        "more text",
    });
}

test "Remove link definition code action: Should respect code action context kind filters" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "text",
        "",
        "[def]: http://example.com",
        "",
        "more text",
    });
    defer fixture.deinit();

    {
        // A refactor-only request cannot contain the quickfix action.
        const actions = try fixture.getActionsWithContext(
            .{ .line = 2, .character = 3 },
            .{ .only = &.{"refactor"} },
        );
        defer code_action.deinitActions(actions);
        try testing.expectEqual(@as(usize, 0), actions.len);
    }
    {
        // An exact quickfix request accepts it; a narrower unrelated child kind does not.
        const actions = try fixture.getActionsWithContext(
            .{ .line = 2, .character = 3 },
            .{ .only = &.{"quickfix"} },
        );
        defer code_action.deinitActions(actions);
        try testing.expectEqual(@as(usize, 1), actions.len);
    }
    {
        const actions = try fixture.getActionsWithContext(
            .{ .line = 2, .character = 3 },
            .{ .only = &.{"quickfix.other"} },
        );
        defer code_action.deinitActions(actions);
        try testing.expectEqual(@as(usize, 0), actions.len);
    }
}
