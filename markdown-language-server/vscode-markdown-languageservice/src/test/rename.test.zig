// Port of `vscode-markdown-languageservice/src/test/rename.test.ts`.
//
// Native adaptation: the upstream fixture constructs a fresh
// `MdRenameProvider` per helper call with the parser-backed TOC provider and
// workspace link cache. The native fixture does the same with the synchronous
// `InMemoryWorkspace` and a request-local `WorkspaceLinkCache`.
// Workspace edits are asserted as owned `WorkspaceEdit` data: file renames and
// per-document text edits are compared in upstream assertion order.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const references_mod = @import("../languageFeatures/references.zig");
const MdReferencesProvider = references_mod.MdReferencesProvider;
const WorkspaceLinkCache = references_mod.WorkspaceLinkCache;
const rename_mod = @import("../languageFeatures/rename.zig");
const MdRenameProvider = rename_mod.MdRenameProvider;
const PrepareRenameResult = rename_mod.PrepareRenameResult;
const edit_builder = @import("../util/editBuilder.zig");
const WorkspaceEdit = edit_builder.WorkspaceEdit;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Position = @import("../types/position.zig").Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const test_workspace = @import("inMemoryWorkspace.zig");
const InMemoryWorkspace = test_workspace.InMemoryWorkspace;
const InMemoryDocument = test_workspace.InMemoryDocument;
const joinLines = test_workspace.joinLines;
const workspacePath = test_workspace.workspacePath;

const configuration = LsConfiguration{};
const default_roots = [_]URI{.{ .scheme = "file", .path = "/workspace" }};

const DocSpec = struct {
    uri: []const u8,
    lines: []const []const u8,
};

const Fixture = struct {
    allocator: Allocator,
    arena: *std.heap.ArenaAllocator,
    workspace: *InMemoryWorkspace,
    cache: *WorkspaceLinkCache,
    references_provider: MdReferencesProvider,

    fn init(
        allocator: Allocator,
        documents: []const DocSpec,
        additional_files: []const []const u8,
    ) !Fixture {
        const arena = try allocator.create(std.heap.ArenaAllocator);
        errdefer {
            arena.deinit();
            allocator.destroy(arena);
        }
        arena.* = std.heap.ArenaAllocator.init(allocator);
        const arena_allocator = arena.allocator();

        const in_memory_documents = try arena_allocator.alloc(InMemoryDocument, documents.len);
        for (documents, 0..) |document, index| {
            in_memory_documents[index] = .{
                .uri = document.uri,
                .text = try joinLines(arena_allocator, document.lines),
            };
        }

        const workspace = try allocator.create(InMemoryWorkspace);
        errdefer allocator.destroy(workspace);
        workspace.* = .{
            .documents = in_memory_documents,
            .additional_files = additional_files,
            .roots = &default_roots,
        };

        const cache = try allocator.create(WorkspaceLinkCache);
        errdefer allocator.destroy(cache);
        cache.* = WorkspaceLinkCache.init(arena_allocator, &configuration, workspace.interface());

        return .{
            .allocator = allocator,
            .arena = arena,
            .workspace = workspace,
            .cache = cache,
            .references_provider = MdReferencesProvider.init(
                &configuration,
                workspace.interface(),
                .{ .context = workspace, .get = InMemoryWorkspace.resolveToc },
                cache,
            ),
        };
    }

    fn deinit(self: *Fixture) void {
        self.cache.deinit();
        self.allocator.destroy(self.cache);
        self.allocator.destroy(self.workspace);
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.* = undefined;
    }

    fn loadDocument(self: *Fixture, index: usize) !TextDocument {
        const source = self.workspace.documents[index];
        return TextDocument.init(self.arena.allocator(), source.uri, "markdown", 1, source.text);
    }

    fn prepareRename(
        self: *Fixture,
        document: *const TextDocument,
        position: Position,
    ) !PrepareRenameResult {
        var provider = MdRenameProvider.init(
            self.arena.allocator(),
            &configuration,
            self.workspace.interface(),
            &self.references_provider,
            .{ .context = self.workspace, .get = InMemoryWorkspace.resolveToc },
        );
        return provider.prepareRename(document, position);
    }

    fn getRenameEdits(
        self: *Fixture,
        document: *const TextDocument,
        position: Position,
        new_name: []const u8,
    ) !?WorkspaceEdit {
        var provider = MdRenameProvider.init(
            self.arena.allocator(),
            &configuration,
            self.workspace.interface(),
            &self.references_provider,
            .{ .context = self.workspace, .get = InMemoryWorkspace.resolveToc },
        );
        return provider.provideRenameEdits(document, position, new_name);
    }
};

const ExpectedTextEdit = struct {
    range: Range,
    new_text: []const u8,
};

const ExpectedDocumentEdit = struct {
    uri: []const u8,
    edits: []const ExpectedTextEdit,
};

const ExpectedFileRename = struct {
    original_uri: []const u8,
    new_uri: []const u8,
};

fn expectEdits(
    edit: *const WorkspaceEdit,
    expected_file_renames: []const ExpectedFileRename,
    expected_text_edits: []const ExpectedDocumentEdit,
) !void {
    try testing.expectEqual(expected_file_renames.len, edit.file_renames.len);
    for (expected_file_renames, 0..) |expected, index| {
        try testing.expectEqualStrings(expected.original_uri, edit.file_renames[index].old_uri);
        try testing.expectEqualStrings(expected.new_uri, edit.file_renames[index].new_uri);
    }

    try testing.expectEqual(expected_text_edits.len, edit.document_edits.len);
    for (expected_text_edits, 0..) |expected, index| {
        const actual = edit.document_edits[index];
        try testing.expectEqualStrings(expected.uri, actual.uri);
        try testing.expectEqual(expected.edits.len, actual.edits.len);
        for (expected.edits, 0..) |expected_edit, edit_index| {
            const actual_edit = actual.edits[edit_index];
            try testing.expectEqual(expected_edit.range, actual_edit.range);
            try testing.expectEqualStrings(expected_edit.new_text, actual_edit.new_text);
        }
    }
}

const doc_uri = "file:///workspace/doc.md";
const other_uri = "file:///workspace/other.md";

test "Rename: Rename on header should not include leading #" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{"# abc"} },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 0, .character = 0 });
    try testing.expectEqual(Range.create(0, 2, 0, 5), info.range);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 0 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 2, 0, 5), .new_text = "New Header" },
        } },
    });
}

test "Rename: Rename on header should include leading or trailing #s" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{"### abc ###"} },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 0, .character = 0 });
    try testing.expectEqual(Range.create(0, 4, 0, 7), info.range);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 0 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 4, 0, 7), .new_text = "New Header" },
        } },
    });
}

test "Rename: Rename on header should pick up links in doc" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "### A b C", "[text](#a-b-c)" } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 0 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 4, 0, 9), .new_text = "New Header" },
            .{ .range = Range.create(1, 8, 1, 13), .new_text = "new-header" },
        } },
    });
}

test "Rename: Rename on link should use slug for link" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "### A b C", "[text](#a-b-c)" } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 1, .character = 10 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 4, 0, 9), .new_text = "New Header" },
            .{ .range = Range.create(1, 8, 1, 13), .new_text = "new-header" },
        } },
    });
}

test "Rename: Rename on link definition should work" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "### A b C",
            "[text](#a-b-c)",
            "[ref]: #a-b-c",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 2, .character = 10 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 4, 0, 9), .new_text = "New Header" },
            .{ .range = Range.create(1, 8, 1, 13), .new_text = "new-header" },
            .{ .range = Range.create(2, 8, 2, 13), .new_text = "new-header" },
        } },
    });
}

test "Rename: Rename on header should pick up links across files" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "### A b C", "[text](#a-b-c)" } },
        .{ .uri = other_uri, .lines = &.{
            "[text](#a-b-c)",
            "[text](./doc.md#a-b-c)",
            "[text](./doc#a-b-c)",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 0 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 4, 0, 9), .new_text = "New Header" },
            .{ .range = Range.create(1, 8, 1, 13), .new_text = "new-header" },
        } },
        .{ .uri = other_uri, .edits = &.{
            .{ .range = Range.create(1, 16, 1, 21), .new_text = "new-header" },
            .{ .range = Range.create(2, 13, 2, 18), .new_text = "new-header" },
        } },
    });
}

test "Rename: Rename on link should pick up links across files" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "### A b C", "[text](#a-b-c)" } },
        .{ .uri = other_uri, .lines = &.{
            "[text](#a-b-c)",
            "[text](./doc.md#a-b-c)",
            "[text](./doc#a-b-c)",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 1, .character = 10 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 4, 0, 9), .new_text = "New Header" },
            .{ .range = Range.create(1, 8, 1, 13), .new_text = "new-header" },
        } },
        .{ .uri = other_uri, .edits = &.{
            .{ .range = Range.create(1, 16, 1, 21), .new_text = "new-header" },
            .{ .range = Range.create(2, 13, 2, 18), .new_text = "new-header" },
        } },
    });
}

test "Rename: Rename on link in other file should pick up all refs" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "### A b C", "[text](#a-b-c)" } },
        .{ .uri = other_uri, .lines = &.{
            "[text](#a-b-c)",
            "[text](./doc.md#a-b-c)",
            "[text](./doc#a-b-c)",
        } },
    }, &.{});
    defer fixture.deinit();
    const other_document = try fixture.loadDocument(1);

    const expected_text_edits = [_]ExpectedDocumentEdit{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 4, 0, 9), .new_text = "New Header" },
            .{ .range = Range.create(1, 8, 1, 13), .new_text = "new-header" },
        } },
        .{ .uri = other_uri, .edits = &.{
            .{ .range = Range.create(1, 16, 1, 21), .new_text = "new-header" },
            .{ .range = Range.create(2, 13, 2, 18), .new_text = "new-header" },
        } },
    };

    {
        // Rename on header with file extension.
        var edit = (try fixture.getRenameEdits(&other_document, .{ .line = 1, .character = 17 }, "New Header")).?;
        defer edit.deinit();
        try expectEdits(&edit, &.{}, &expected_text_edits);
    }
    {
        // Rename on header without extension.
        var edit = (try fixture.getRenameEdits(&other_document, .{ .line = 2, .character = 15 }, "New Header")).?;
        defer edit.deinit();
        try expectEdits(&edit, &.{}, &expected_text_edits);
    }
}

test "Rename: Rename on header should rename html tags" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "### A b C", "<a href=\"#a-b-c\">text</a>" } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 0 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 4, 0, 9), .new_text = "New Header" },
            .{ .range = Range.create(1, 10, 1, 15), .new_text = "new-header" },
        } },
    });
}

test "Rename: Rename should add unique id when new name duplicates existing header" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# header a",
            "# header b",
            "# header a",
            "[h1](#header-a)",
            "[h1](#header-b)",
            "[h1](#header-a-1)",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 1, .character = 0 }, "header a")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(5, 6, 5, 16), .new_text = "header-a-2" },
            .{ .range = Range.create(1, 2, 1, 10), .new_text = "header a" },
            .{ .range = Range.create(4, 6, 4, 14), .new_text = "header-a-1" },
        } },
    });
}

test "Rename: Rename should remove ids when renaming duplicated header to new name" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# header",
            "# header",
            "[h1](#header)",
            "[h1](#header-1)",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 0 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(3, 6, 3, 14), .new_text = "header" },
            .{ .range = Range.create(0, 2, 0, 8), .new_text = "New Header" },
            .{ .range = Range.create(2, 6, 2, 12), .new_text = "new-header" },
        } },
    });
}

test "Rename: Rename on reference should rename references and definition" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[text][ref]",
            "[other][ref]",
            "",
            "[ref]: https://example.com",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 8 }, "new ref")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 7, 0, 10), .new_text = "new ref" },
            .{ .range = Range.create(1, 8, 1, 11), .new_text = "new ref" },
            .{ .range = Range.create(3, 1, 3, 4), .new_text = "new ref" },
        } },
    });
}

test "Rename: Rename on definition should rename references and definitions" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[text][ref]",
            "[other][ref]",
            "",
            "[ref]: https://example.com",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 3, .character = 3 }, "new ref")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 7, 0, 10), .new_text = "new ref" },
            .{ .range = Range.create(1, 8, 1, 11), .new_text = "new ref" },
            .{ .range = Range.create(3, 1, 3, 4), .new_text = "new ref" },
        } },
    });
}

test "Rename: Rename on definition entry should rename header and references" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# a B c",
            "[ref text][ref]",
            "[direct](#a-b-c)",
            "[ref]: #a-b-c",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 3, .character = 10 });
    try testing.expectEqualStrings("a B c", info.placeholder);
    try testing.expectEqual(Range.create(3, 8, 3, 13), info.range);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 3, .character = 10 }, "x Y z")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 2, 0, 7), .new_text = "x Y z" },
            .{ .range = Range.create(2, 10, 2, 15), .new_text = "x-y-z" },
            .{ .range = Range.create(3, 8, 3, 13), .new_text = "x-y-z" },
        } },
    });
}

test "Rename: Rename should not be supported on link text" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "# Header", "[text](#header)" } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    try testing.expectError(
        error.RenameNotSupportedAtLocation,
        fixture.prepareRename(&document, .{ .line = 1, .character = 2 }),
    );
}

test "Rename: Path rename should use file path as range" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "[text](./doc.md)", "[ref]: ./doc.md" } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 0, .character = 10 });
    try testing.expectEqualStrings("./doc.md", info.placeholder);
    try testing.expectEqual(Range.create(0, 7, 0, 15), info.range);
}

test "Rename: Path rename's range should excludes fragment" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[text](./doc.md#some-header)",
            "[ref]: ./doc.md#some-header",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 0, .character = 10 });
    try testing.expectEqualStrings("./doc.md", info.placeholder);
    try testing.expectEqual(Range.create(0, 7, 0, 15), info.range);
}

test "Rename: Path rename should update file and all refs" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "[text](./doc.md)", "[ref]: ./doc.md" } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "./sub/newDoc.md")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{
        .{ .original_uri = doc_uri, .new_uri = "file:///workspace/sub/newDoc.md" },
    }, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 7, 0, 15), .new_text = "./sub/newDoc.md" },
            .{ .range = Range.create(1, 7, 1, 15), .new_text = "./sub/newDoc.md" },
        } },
    });
}

test "Rename: Path rename using absolute file path should anchor to workspace root" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/sub/doc.md", .lines = &.{
            "[text](/sub/doc.md)",
            "[ref]: /sub/doc.md",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "/newSub/newDoc.md")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{
        .{ .original_uri = "file:///workspace/sub/doc.md", .new_uri = "file:///workspace/newSub/newDoc.md" },
    }, &.{
        .{ .uri = "file:///workspace/sub/doc.md", .edits = &.{
            .{ .range = Range.create(0, 7, 0, 18), .new_text = "/newSub/newDoc.md" },
            .{ .range = Range.create(1, 7, 1, 18), .new_text = "/newSub/newDoc.md" },
        } },
    });
}

test "Rename: Path rename should use un-encoded paths as placeholder" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/sub/doc with spaces.md", .lines = &.{
            "[text](/sub/doc%20with%20spaces.md)",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 0, .character = 10 });
    try testing.expectEqualStrings("/sub/doc with spaces.md", info.placeholder);
}

test "Rename: Path rename should handle paths with spaces" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/sub/doc.md", .lines = &.{
            "[text](/sub/doc.md)",
            "[ref]: /sub/doc.md",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "/NEW sub/new DOC.md")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{
        .{ .original_uri = "file:///workspace/sub/doc.md", .new_uri = "file:///workspace/NEW sub/new DOC.md" },
    }, &.{
        .{ .uri = "file:///workspace/sub/doc.md", .edits = &.{
            .{ .range = Range.create(0, 7, 0, 18), .new_text = "</NEW sub/new DOC.md>" },
            .{ .range = Range.create(1, 7, 1, 18), .new_text = "</NEW sub/new DOC.md>" },
        } },
    });
}

test "Rename: Path rename should work with unknown files" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/doc1.md", .lines = &.{
            "![img](/images/more/image.png)",
            "",
            "[ref]: /images/more/image.png",
        } },
        .{ .uri = "file:///workspace/sub/doc2.md", .lines = &.{
            "![img](/images/more/image.png)",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "/img/test/new.png")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = "file:///workspace/doc1.md", .edits = &.{
            .{ .range = Range.create(0, 7, 0, 29), .new_text = "/img/test/new.png" },
            .{ .range = Range.create(2, 7, 2, 29), .new_text = "/img/test/new.png" },
        } },
        .{ .uri = "file:///workspace/sub/doc2.md", .edits = &.{
            .{ .range = Range.create(0, 7, 0, 29), .new_text = "/img/test/new.png" },
        } },
    });
}

test "Rename: Path rename should use .md extension on extension-less link" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[text](/doc#header)",
            "[ref]: /doc#other",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "/new File")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{
        .{ .original_uri = doc_uri, .new_uri = "file:///workspace/new File.md" },
    }, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 7, 0, 18), .new_text = "</new File#header>" },
            .{ .range = Range.create(1, 7, 1, 17), .new_text = "</new File#other>" },
        } },
    });
}

test "Rename: Path rename should resolve on links without prefix" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/sub/doc.md", .lines = &.{"![text](sub2/doc3.md)"} },
        .{ .uri = "file:///workspace/doc2.md", .lines = &.{"![text](sub/sub2/doc3.md)"} },
        .{ .uri = "file:///workspace/sub/sub2/doc3.md", .lines = &.{} },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "sub2/cat.md")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{
        .{
            .original_uri = "file:///workspace/sub/sub2/doc3.md",
            .new_uri = "file:///workspace/sub/sub2/cat.md",
        },
    }, &.{
        .{ .uri = "file:///workspace/sub/doc.md", .edits = &.{
            .{ .range = Range.create(0, 8, 0, 20), .new_text = "sub2/cat.md" },
        } },
        .{ .uri = "file:///workspace/doc2.md", .edits = &.{
            .{ .range = Range.create(0, 8, 0, 24), .new_text = "sub/sub2/cat.md" },
        } },
    });
}

test "Rename: Rename on link should use header text as placeholder" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "### a B c ###", "[text](#a-b-c)" } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 1, .character = 10 });
    try testing.expectEqualStrings("a B c", info.placeholder);
    try testing.expectEqual(Range.create(1, 8, 1, 13), info.range);
}

test "Rename: Rename on http uri should work" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[1](http://example.com)",
            "[2]: http://example.com",
            "<http://example.com>",
        } },
        .{ .uri = "file:///workspace/doc2.md", .lines = &.{"[4](http://example.com)"} },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 1, .character = 10 }, "https://example.com/sub")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 4, 0, 22), .new_text = "https://example.com/sub" },
            .{ .range = Range.create(1, 5, 1, 23), .new_text = "https://example.com/sub" },
            .{ .range = Range.create(2, 1, 2, 19), .new_text = "https://example.com/sub" },
        } },
        .{ .uri = "file:///workspace/doc2.md", .edits = &.{
            .{ .range = Range.create(0, 4, 0, 22), .new_text = "https://example.com/sub" },
        } },
    });
}

test "Rename: Rename on definition path should update all references to path" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[ref text][ref]",
            "[direct](/file)",
            "[ref]: /file",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 2, .character = 10 });
    try testing.expectEqualStrings("/file", info.placeholder);
    try testing.expectEqual(Range.create(2, 7, 2, 12), info.range);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 2, .character = 10 }, "/newFile")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(1, 9, 1, 14), .new_text = "/newFile" },
            .{ .range = Range.create(2, 7, 2, 12), .new_text = "/newFile" },
        } },
    });
}

test "Rename: Rename on definition path where file exists should also update file" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/doc.md", .lines = &.{
            "[ref text][ref]",
            "[direct](/doc2)",
            "[ref]: /doc2",
        } },
        .{ .uri = "file:///workspace/doc2.md", .lines = &.{} },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 2, .character = 10 });
    try testing.expectEqualStrings("/doc2", info.placeholder);
    try testing.expectEqual(Range.create(2, 7, 2, 12), info.range);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 2, .character = 10 }, "/new-doc")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{
        .{
            .original_uri = "file:///workspace/doc2.md",
            .new_uri = "file:///workspace/new-doc.md",
        },
    }, &.{
        .{ .uri = "file:///workspace/doc.md", .edits = &.{
            .{ .range = Range.create(1, 9, 1, 14), .new_text = "/new-doc" },
            .{ .range = Range.create(2, 7, 2, 12), .new_text = "/new-doc" },
        } },
    });
}

test "Rename: Rename on definition path header should update all references to header" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[ref text][ref]",
            "[direct](/file#header)",
            "[ref]: /file#header",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 2, .character = 16 });
    try testing.expectEqualStrings("header", info.placeholder);
    try testing.expectEqual(Range.create(2, 13, 2, 19), info.range);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 2, .character = 16 }, "New Header")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(1, 15, 1, 21), .new_text = "new-header" },
            .{ .range = Range.create(2, 13, 2, 19), .new_text = "new-header" },
        } },
    });
}

test "Rename: Path rename should rename paths in html tags" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/doc1.md", .lines = &.{
            "![img](/images/more/image.png)",
            "",
            "<img src=\"/images/more/image.png\">",
        } },
        .{ .uri = "file:///workspace/sub/doc2.md", .lines = &.{
            "<img src=\"/images/more/image.png\">",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const expected_text_edits = [_]ExpectedDocumentEdit{
        .{ .uri = "file:///workspace/doc1.md", .edits = &.{
            .{ .range = Range.create(0, 7, 0, 29), .new_text = "/img/test/new.png" },
            .{ .range = Range.create(2, 10, 2, 32), .new_text = "/img/test/new.png" },
        } },
        .{ .uri = "file:///workspace/sub/doc2.md", .edits = &.{
            .{ .range = Range.create(0, 10, 0, 32), .new_text = "/img/test/new.png" },
        } },
    };

    {
        // Trigger on image path.
        var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "/img/test/new.png")).?;
        defer edit.deinit();
        try expectEdits(&edit, &.{}, &expected_text_edits);
    }
    {
        // Trigger on html tag path.
        var edit = (try fixture.getRenameEdits(&document, .{ .line = 2, .character = 12 }, "/img/test/new.png")).?;
        defer edit.deinit();
        try expectEdits(&edit, &.{}, &expected_text_edits);
    }
}

test "Rename: Rename on angle bracket link should not add extra escapes" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "![text](<cat.gif>)",
            "",
            "[def]: <cat.gif>",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "sp ace.gif")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 9, 0, 16), .new_text = "sp ace.gif" },
            .{ .range = Range.create(2, 8, 2, 15), .new_text = "sp ace.gif" },
        } },
    });
}

test "Rename: Rename that adds unmatched parens should force angle bracket link" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "![text](cat.gif)",
            "![text](<cat.gif>)",
            "",
            "[def]: cat.gif",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    {
        // Mismatched parens should force use of `<...>` links.
        var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "open(.gif")).?;
        defer edit.deinit();
        try expectEdits(&edit, &.{}, &.{
            .{ .uri = doc_uri, .edits = &.{
                .{ .range = Range.create(0, 8, 0, 15), .new_text = "<open(.gif>" },
                .{ .range = Range.create(1, 9, 1, 16), .new_text = "open(.gif" },
                .{ .range = Range.create(3, 7, 3, 14), .new_text = "<open(.gif>" },
            } },
        });
    }
    {
        // But we don't need this if the parens are matched.
        var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "o(p)(e(n)).gif")).?;
        defer edit.deinit();
        try expectEdits(&edit, &.{}, &.{
            .{ .uri = doc_uri, .edits = &.{
                .{ .range = Range.create(0, 8, 0, 15), .new_text = "o(p)(e(n)).gif" },
                .{ .range = Range.create(1, 8, 1, 17), .new_text = "o(p)(e(n)).gif" },
                .{ .range = Range.create(3, 7, 3, 14), .new_text = "o(p)(e(n)).gif" },
            } },
        });
    }
}

test "Rename: Rename should remove angle angle brackets from link if they are not needed" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "![text](cat.gif)",
            "![text](<cat.gif>)",
            "",
            "[def]: <cat.gif>",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "n<ew>.gif")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 8, 0, 15), .new_text = "n<ew>.gif" },
            .{ .range = Range.create(1, 8, 1, 17), .new_text = "n<ew>.gif" },
            .{ .range = Range.create(3, 7, 3, 16), .new_text = "n<ew>.gif" },
        } },
    });
}

test "Rename: Rename on html id should update id and all links to it" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "<div id=\"my-section\"></div>",
            "",
            "[link](#my-section)",
            "[second](#my-section)",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 0, .character = 10 });
    try testing.expectEqual(Range.create(0, 9, 0, 19), info.range);
    try testing.expectEqualStrings("my-section", info.placeholder);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "new-section")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 9, 0, 19), .new_text = "new-section" },
            .{ .range = Range.create(2, 8, 2, 18), .new_text = "new-section" },
            .{ .range = Range.create(3, 10, 3, 20), .new_text = "new-section" },
        } },
    });
}

test "Rename: Rename on link to html id should update id and link" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "<span id=\"target\"></span>",
            "",
            "[link](#target)",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const info = try fixture.prepareRename(&document, .{ .line = 2, .character = 10 });
    try testing.expectEqual(Range.create(2, 8, 2, 14), info.range);
    try testing.expectEqualStrings("target", info.placeholder);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 2, .character = 10 }, "new-target")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 10, 0, 16), .new_text = "new-target" },
            .{ .range = Range.create(2, 8, 2, 14), .new_text = "new-target" },
        } },
    });
}

test "Rename: Rename on html id should pick up links across files" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "<div id=\"my-id\"></div>",
            "",
            "[link](#my-id)",
        } },
        .{ .uri = other_uri, .lines = &.{
            "[text](#my-id)",
            "[text](./doc.md#my-id)",
            "[text](./doc#my-id)",
        } },
    }, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    var edit = (try fixture.getRenameEdits(&document, .{ .line = 0, .character = 10 }, "new-id")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 9, 0, 14), .new_text = "new-id" },
            .{ .range = Range.create(2, 8, 2, 13), .new_text = "new-id" },
        } },
        .{ .uri = other_uri, .edits = &.{
            .{ .range = Range.create(1, 16, 1, 21), .new_text = "new-id" },
            .{ .range = Range.create(2, 13, 2, 18), .new_text = "new-id" },
        } },
    });
}

test "Rename: Rename on link to html id in other file should update id and links" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{"<span id=\"target\"></span>"} },
        .{ .uri = other_uri, .lines = &.{"[text](./doc.md#target)"} },
    }, &.{});
    defer fixture.deinit();
    const other_document = try fixture.loadDocument(1);

    var edit = (try fixture.getRenameEdits(&other_document, .{ .line = 0, .character = 18 }, "new-target")).?;
    defer edit.deinit();
    try expectEdits(&edit, &.{}, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 10, 0, 16), .new_text = "new-target" },
        } },
        .{ .uri = other_uri, .edits = &.{
            .{ .range = Range.create(0, 16, 0, 22), .new_text = "new-target" },
        } },
    });
}
