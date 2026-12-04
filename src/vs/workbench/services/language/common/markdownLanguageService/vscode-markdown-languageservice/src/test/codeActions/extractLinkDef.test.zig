// Port of `vscode-markdown-languageservice/src/test/codeActions/extractLinkDef.test.ts`.
//
// Native adaptations:
// - the upstream fixture constructs an `MdLinkProvider`; the native service
//   has no stateful link provider, so the fixture parses the document and
//   computes the `MdLink` slice with `documentLinks.compute`, then passes it
//   to `MdExtractLinkDefinitionCodeActionProvider`;
// - `applyActionEdit` is the shared `test/codeActions/util.zig` preview helper;
// - action titles/kinds/commands and the rename command arguments are asserted
//   as native owned data;
// - positions are zero-based UTF-8 byte columns.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../../parserAdapter.zig");
const text_document = @import("../../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const position_mod = @import("../../types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("../../types/range.zig");
const Range = range_mod.Range;
const document_links = @import("../../languageFeatures/documentLinks.zig");
const LinksInfo = document_links.LinksInfo;
const extract = @import("../../languageFeatures/codeActions/extractLinkDef.zig");
const MdExtractLinkDefinitionCodeActionProvider = extract.MdExtractLinkDefinitionCodeActionProvider;
const code_action = @import("../../languageFeatures/codeActions/codeActionTypes.zig");
const CodeAction = code_action.CodeAction;
const CodeActionContext = code_action.CodeActionContext;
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

    fn getActions(self: *Fixture, position: Position) ![]CodeAction {
        return self.getActionsWithContext(position, .{});
    }

    fn getActionsWithContext(self: *Fixture, position: Position, context: CodeActionContext) ![]CodeAction {
        var provider = MdExtractLinkDefinitionCodeActionProvider.init(self.allocator);
        return provider.getActions(
            &self.doc,
            self.links.links,
            Range.create(position.line, position.character, position.line, position.character),
            context,
        );
    }
};

fn assertActiveActionCount(actions: []const CodeAction, expected_count: usize) !void {
    var count: usize = 0;
    for (actions) |action| {
        if (action.disabled == null) count += 1;
    }
    try testing.expectEqual(expected_count, count);
}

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

test "Extract link definition code action: Should return disabled code action when not on link" {
    var fixture = try Fixture.init(testing.allocator, &.{"test"});
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);

    try testing.expectEqual(@as(usize, 1), actions.len);
    try testing.expectEqualStrings(
        MdExtractLinkDefinitionCodeActionProvider.not_on_link_reason,
        actions[0].disabled.?.reason,
    );
}

test "Extract link definition code action: Should return disabled code action when already on reference link" {
    var fixture = try Fixture.init(testing.allocator, &.{"[text][ref]"});
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);

    try testing.expectEqual(@as(usize, 1), actions.len);
    try testing.expectEqualStrings(
        MdExtractLinkDefinitionCodeActionProvider.already_ref_link_reason,
        actions[0].disabled.?.reason,
    );
}

test "Extract link definition code action: Should return action for simple internal link" {
    var fixture = try Fixture.init(testing.allocator, &.{"[text](./img.png)"});
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);

    try testing.expectEqual(@as(usize, 1), actions.len);
    try testing.expect(actions[0].disabled == null);
    try testing.expectEqualStrings(MdExtractLinkDefinitionCodeActionProvider.generic_title, actions[0].title);
    try testing.expectEqualStrings(MdExtractLinkDefinitionCodeActionProvider.action_kind, actions[0].kind);
    try testing.expect(!actions[0].is_preferred);

    // Upstream command: `vscodeMarkdownLanguageservice.rename` with
    // `[docUri, targetRange.start + 1]`.
    const command = actions[0].command orelse return error.MissingCommand;
    try testing.expectEqualStrings("Rename", command.title);
    try testing.expectEqualStrings("vscodeMarkdownLanguageservice.rename", command.command);
    try testing.expectEqual(@as(usize, 2), command.arguments.len);
    try testing.expectEqualStrings(doc_uri, command.arguments[0].uri);
    try testing.expectEqual(Position.create(0, 7), command.arguments[1].position);

    try expectActionContent(&fixture, actions, &.{
        "[text][def]",
        "",
        "[def]: ./img.png",
    });
}

test "Extract link definition code action: Should be triggerable on link text or title" {
    var fixture = try Fixture.init(testing.allocator, &.{"a [text](./img.png) b"});
    defer fixture.deinit();

    const expected_new_content = [_][]const u8{
        "a [text][def] b",
        "",
        "[def]: ./img.png",
    };

    {
        // Before link.
        const actions = try fixture.getActions(.{ .line = 0, .character = 1 });
        defer code_action.deinitActions(actions);
        try testing.expectEqual(@as(usize, 1), actions.len);
        try testing.expectEqualStrings(
            MdExtractLinkDefinitionCodeActionProvider.not_on_link_reason,
            actions[0].disabled.?.reason,
        );
    }
    {
        // On opening `[`.
        const actions = try fixture.getActions(.{ .line = 0, .character = 2 });
        defer code_action.deinitActions(actions);
        try assertActiveActionCount(actions, 1);
        try expectActionContent(&fixture, actions, &expected_new_content);
    }
    {
        // On opening link text.
        const actions = try fixture.getActions(.{ .line = 0, .character = 5 });
        defer code_action.deinitActions(actions);
        try assertActiveActionCount(actions, 1);
        try expectActionContent(&fixture, actions, &expected_new_content);
    }
    {
        // On link target.
        const actions = try fixture.getActions(.{ .line = 0, .character = 14 });
        defer code_action.deinitActions(actions);
        try assertActiveActionCount(actions, 1);
        try expectActionContent(&fixture, actions, &expected_new_content);
    }
    {
        // On closing `)`.
        const actions = try fixture.getActions(.{ .line = 0, .character = 19 });
        defer code_action.deinitActions(actions);
        try assertActiveActionCount(actions, 1);
        try expectActionContent(&fixture, actions, &expected_new_content);
    }
    {
        // After link.
        const actions = try fixture.getActions(.{ .line = 0, .character = 20 });
        defer code_action.deinitActions(actions);
        try testing.expectEqual(@as(usize, 1), actions.len);
        try testing.expectEqualStrings(
            MdExtractLinkDefinitionCodeActionProvider.not_on_link_reason,
            actions[0].disabled.?.reason,
        );
    }
}

test "Extract link definition code action: Should add to existing link block" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[text](./img.png)",
        "",
        "[abc]: http:://example.com",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "[text][def]",
        "",
        "[abc]: http:://example.com",
        "[def]: ./img.png",
    });
}

test "Extract link definition code action: Should use new placeholder if existing is already taken" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[text](http://example.com?3)",
        "",
        "[def]: http:://example.com?1",
        "[def2]: http:://example.com?2",
        "[def4]: http:://example.com?4",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "[text][def3]",
        "",
        "[def]: http:://example.com?1",
        "[def2]: http:://example.com?2",
        "[def4]: http:://example.com?4",
        "[def3]: http://example.com?3",
    });
}

test "Extract link definition code action: Should preserve title" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[text](http://example.com \"some title\")",
        "",
        "[abc]: http:://example.com",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "[text][def]",
        "",
        "[abc]: http:://example.com",
        "[def]: http://example.com \"some title\"",
    });
}

test "Extract link definition code action: Should work for link with leading and trailing whitespace" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[text](    http://example.com \"some title\"   )",
        "",
        "[abc]: http:://example.com",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "[text][def]",
        "",
        "[abc]: http:://example.com",
        "[def]: http://example.com \"some title\"",
    });
}

test "Extract link definition code action: Should work for bracketed link paths" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[text](<path to img.png> \"title text\")",
        "",
        "[abc]: http:://example.com",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "[text][def]",
        "",
        "[abc]: http:://example.com",
        "[def]: <path to img.png> \"title text\"",
    });
}

test "Extract link definition code action: Should preserve trailing newlines" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "[text](/path/to/img.png)",
        "",
        "[abc]: http:://example.com?abc",
        "[xyz]: http:://example.com?xyz",
        "",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "[text][def]",
        "",
        "[abc]: http:://example.com?abc",
        "[xyz]: http:://example.com?xyz",
        "[def]: /path/to/img.png",
        "",
    });
}

test "Extract link definition code action: Should replace all occurrences of link" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "a [text](/img.png) b",
        "",
        "# c [text](/img.png)",
        "",
        "[abc]: http:://example.com?abc",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "a [text][def] b",
        "",
        "# c [text][def]",
        "",
        "[abc]: http:://example.com?abc",
        "[def]: /img.png",
    });
}

test "Extract link definition code action: Should not extract occurrences where fragments differ" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "a [text](http://example.com#a)",
        "b [text](http://example.com#b)",
        "a [text](http://example.com#a)",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 3 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "a [text][def]",
        "b [text](http://example.com#b)",
        "a [text][def]",
        "",
        "[def]: http://example.com#a",
    });
}

test "Extract link definition code action: Extract should take inner link when dealing with nested links" {
    var fixture = try Fixture.init(testing.allocator, &.{"[![asset_name](http://example.com)](link)"});
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 20 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "[![asset_name][def]](link)",
        "",
        "[def]: http://example.com",
    });
}

test "Extract link definition code action: Extract should be triggerable with cursor on ! for image links" {
    var fixture = try Fixture.init(testing.allocator, &.{"![alt](http://example.com)"});
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 0 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "![alt][def]",
        "",
        "[def]: http://example.com",
    });
}

test "Extract link definition code action: Extract should extract entire autolink" {
    var fixture = try Fixture.init(testing.allocator, &.{
        "Lorem <https://daringfireball.net/projects/markdown> dolor",
    });
    defer fixture.deinit();

    const actions = try fixture.getActions(.{ .line = 0, .character = 20 });
    defer code_action.deinitActions(actions);
    try assertActiveActionCount(actions, 1);
    try expectActionContent(&fixture, actions, &.{
        "Lorem [def] dolor",
        "",
        "[def]: https://daringfireball.net/projects/markdown",
    });
}

test "Extract link definition code action: Should respect code action context kind filters" {
    var fixture = try Fixture.init(testing.allocator, &.{"[text](./img.png)"});
    defer fixture.deinit();

    {
        // A quickfix-only request cannot contain the refactor-extract action.
        const actions = try fixture.getActionsWithContext(
            .{ .line = 0, .character = 3 },
            .{ .only = &.{"quickfix"} },
        );
        defer code_action.deinitActions(actions);
        try testing.expectEqual(@as(usize, 0), actions.len);
    }
    {
        // A refactor request accepts `refactor.extract` and its children.
        const actions = try fixture.getActionsWithContext(
            .{ .line = 0, .character = 3 },
            .{ .only = &.{ "refactor.extract", "quickfix" } },
        );
        defer code_action.deinitActions(actions);
        try assertActiveActionCount(actions, 1);
    }
}
