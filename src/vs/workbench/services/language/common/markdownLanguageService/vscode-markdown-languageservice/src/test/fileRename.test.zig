// Port of `vscode-markdown-languageservice/src/test/fileRename.test.ts`.
//
// Native adaptation: the upstream fixture creates the TOC provider, workspace
// link cache, references provider and `MdFileRenameProvider` per helper call.
// The native fixture uses the synchronous `InMemoryWorkspace` and a
// request-local `WorkspaceLinkCache`, then asserts the returned
// `WorkspaceEdit` as owned data. No file is renamed on disk.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const PreferredMdPathExtensionStyle = config_mod.PreferredMdPathExtensionStyle;
const references_mod = @import("../languageFeatures/references.zig");
const MdReferencesProvider = references_mod.MdReferencesProvider;
const WorkspaceLinkCache = references_mod.WorkspaceLinkCache;
const file_rename = @import("../languageFeatures/fileRename.zig");
const FileRename = file_rename.FileRename;
const FileRenameResponse = file_rename.FileRenameResponse;
const MdFileRenameProvider = file_rename.MdFileRenameProvider;
const edit_builder = @import("../util/editBuilder.zig");
const WorkspaceEdit = edit_builder.WorkspaceEdit;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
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
    config: *LsConfiguration,
    workspace: *InMemoryWorkspace,
    cache: *WorkspaceLinkCache,
    references_provider: MdReferencesProvider,

    fn init(
        allocator: Allocator,
        documents: []const DocSpec,
        additional_files: []const []const u8,
        config: LsConfiguration,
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

        const config_copy = try allocator.create(LsConfiguration);
        errdefer allocator.destroy(config_copy);
        config_copy.* = config;

        const workspace = try allocator.create(InMemoryWorkspace);
        errdefer allocator.destroy(workspace);
        workspace.* = .{
            .documents = in_memory_documents,
            .additional_files = additional_files,
            .roots = &default_roots,
        };

        const cache = try allocator.create(WorkspaceLinkCache);
        errdefer allocator.destroy(cache);
        cache.* = WorkspaceLinkCache.init(arena_allocator, config_copy, workspace.interface());

        return .{
            .allocator = allocator,
            .arena = arena,
            .config = config_copy,
            .workspace = workspace,
            .cache = cache,
            .references_provider = MdReferencesProvider.init(
                config_copy,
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
        self.allocator.destroy(self.config);
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.* = undefined;
    }

    fn path(self: *Fixture, segments: []const []const u8) !URI {
        return workspacePath(self.arena.allocator(), segments);
    }

    fn getFileRenameEdits(self: *Fixture, edits: []const FileRename) !FileRenameResponse {
        var provider = MdFileRenameProvider.init(
            self.config,
            self.workspace.interface(),
            self.cache,
            &self.references_provider,
        );
        return provider.getRenameFilesInWorkspaceEdit(self.arena.allocator(), edits);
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

fn expectTextEdits(edit: *const WorkspaceEdit, expected_documents: []const ExpectedDocumentEdit) !void {
    try testing.expectEqual(expected_documents.len, edit.document_edits.len);
    for (expected_documents, 0..) |expected, index| {
        const actual = edit.document_edits[index];
        try testing.expectEqualStrings(expected.uri, actual.uri);
        try testing.expectEqual(expected.edits.len, actual.edits.len);
        for (expected.edits, 0..) |expected_edit, edit_index| {
            const actual_edit = actual.edits[edit_index];
            try testing.expectEqual(expected_edit.range, actual_edit.range);
            try testing.expectEqualStrings(expected_edit.new_text, actual_edit.new_text);
        }
    }
    try testing.expectEqual(@as(usize, 0), edit.file_renames.len);
}

const doc_uri = "file:///workspace/doc.md";

test "File Rename: Rename file should update links" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[abc](/old.md)",
            "[abc](old.md)",
            "[abc](./old.md)",
            "[xyz]: ./old.md",
            "[abc](/other.md)",
            "[xyz1]: ./other.md",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    const old_uri = try fixture.path(&.{"old.md"});
    const new_uri = try fixture.path(&.{"new.md"});
    var response = try fixture.getFileRenameEdits(&.{.{ .old_uri = old_uri, .new_uri = new_uri }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 6, 0, 13), .new_text = "/new.md" },
            .{ .range = Range.create(1, 6, 1, 12), .new_text = "new.md" },
            .{ .range = Range.create(2, 6, 2, 14), .new_text = "./new.md" },
            .{ .range = Range.create(3, 7, 3, 15), .new_text = "./new.md" },
        } },
    });
}

test "File Rename: Rename file should preserve fragments" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[abc](/old.md#frag)",
            "[abc](old.md#frag)",
            "[abc](./old.md#frag)",
            "[xyz]: ./old.md#frag",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    const old_uri = try fixture.path(&.{"old.md"});
    const new_uri = try fixture.path(&.{"new.md"});
    var response = try fixture.getFileRenameEdits(&.{.{ .old_uri = old_uri, .new_uri = new_uri }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 6, 0, 18), .new_text = "/new.md#frag" },
            .{ .range = Range.create(1, 6, 1, 17), .new_text = "new.md#frag" },
            .{ .range = Range.create(2, 6, 2, 19), .new_text = "./new.md#frag" },
            .{ .range = Range.create(3, 7, 3, 20), .new_text = "./new.md#frag" },
        } },
    });
}

test "File Rename: Rename file should drop file extensions if it has been configured to" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[abc](/old.md#frag)",
            "[abc](old.md#frag)",
            "[abc](./old.md#frag)",
            "[xyz]: ./old.md#frag",
        } },
    }, &.{}, .{ .preferred_md_path_extension_style = .remove_extension });
    defer fixture.deinit();

    const old_uri = try fixture.path(&.{"old.md"});
    const new_uri = try fixture.path(&.{"new.md"});
    var response = try fixture.getFileRenameEdits(&.{.{ .old_uri = old_uri, .new_uri = new_uri }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 6, 0, 18), .new_text = "/new#frag" },
            .{ .range = Range.create(1, 6, 1, 17), .new_text = "new#frag" },
            .{ .range = Range.create(2, 6, 2, 19), .new_text = "./new#frag" },
            .{ .range = Range.create(3, 7, 3, 20), .new_text = "./new#frag" },
        } },
    });
}

test "File Rename: Rename file should preserve usage of file extensions by default" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[abc](/old#frag)",
            "[abc](old#frag)",
            "[abc](./old#frag)",
            "[xyz]: ./old#frag",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    const old_uri = try fixture.path(&.{"old.md"});
    const new_uri = try fixture.path(&.{"new.md"});
    var response = try fixture.getFileRenameEdits(&.{.{ .old_uri = old_uri, .new_uri = new_uri }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 6, 0, 15), .new_text = "/new#frag" },
            .{ .range = Range.create(1, 6, 1, 14), .new_text = "new#frag" },
            .{ .range = Range.create(2, 6, 2, 16), .new_text = "./new#frag" },
            .{ .range = Range.create(3, 7, 3, 17), .new_text = "./new#frag" },
        } },
    });
}

test "File Rename: Rename file should handle links with spaces" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[abc](/old.md)",
            "[abc](old.md)",
            "[abc](./old.md)",
            "[xyz]: ./old.md",
            "[abc](/other.md)",
            "[xyz1]: ./other.md",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    const old_uri = try fixture.path(&.{"old.md"});
    const new_uri = try fixture.path(&.{"new with space.md"});
    var response = try fixture.getFileRenameEdits(&.{.{ .old_uri = old_uri, .new_uri = new_uri }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 6, 0, 13), .new_text = "</new with space.md>" },
            .{ .range = Range.create(1, 6, 1, 12), .new_text = "<new with space.md>" },
            .{ .range = Range.create(2, 6, 2, 14), .new_text = "<./new with space.md>" },
            .{ .range = Range.create(3, 7, 3, 15), .new_text = "<./new with space.md>" },
        } },
    });
}

test "File Rename: Should support multiple file renames" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[cat](/cat.png)",
            "[dog](/dog.png)",
            "",
            "[cat](cat.png)",
            "[dog](dog.png)",
            "",
            "[cat](./cat.png)",
            "[dog](./dog.png)",
            "",
            "[cat]: ./cat.png",
            "[dog]: ./dog.png",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    const edits = [_]FileRename{
        .{ .old_uri = try fixture.path(&.{"cat.png"}), .new_uri = try fixture.path(&.{"kitty.png"}) },
        .{ .old_uri = try fixture.path(&.{"dog.png"}), .new_uri = try fixture.path(&.{ "hot", "doggo.png" }) },
    };
    var response = try fixture.getFileRenameEdits(&edits);
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 6, 0, 14), .new_text = "/kitty.png" },
            .{ .range = Range.create(3, 6, 3, 13), .new_text = "kitty.png" },
            .{ .range = Range.create(6, 6, 6, 15), .new_text = "./kitty.png" },
            .{ .range = Range.create(9, 7, 9, 16), .new_text = "./kitty.png" },
            .{ .range = Range.create(1, 6, 1, 14), .new_text = "/hot/doggo.png" },
            .{ .range = Range.create(4, 6, 4, 13), .new_text = "hot/doggo.png" },
            .{ .range = Range.create(7, 6, 7, 15), .new_text = "./hot/doggo.png" },
            .{ .range = Range.create(10, 7, 10, 16), .new_text = "./hot/doggo.png" },
        } },
    });
}

test "File Rename: Move of markdown file should update links within that file" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/sub/new.md", .lines = &.{
            "[abc](/other.md#frag)",
            "[abc](other.md#frag)",
            "[abc](./other.md#frag)",
            "[xyz]: ./other.md#frag",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"doc.md"}),
        .new_uri = try fixture.path(&.{ "sub", "new.md" }),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/sub/new.md", .edits = &.{
            .{ .range = Range.create(1, 6, 1, 19), .new_text = "../other.md#frag" },
            .{ .range = Range.create(2, 6, 2, 21), .new_text = "../other.md#frag" },
            .{ .range = Range.create(3, 7, 3, 22), .new_text = "../other.md#frag" },
        } },
    });
}

test "File Rename: Rename within moved file should preserve file extensions" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/sub/new.md", .lines = &.{
            "[abc](/other#frag)",
            "[abc](other#frag)",
            "[abc](./other#frag)",
            "[xyz]: ./other#frag",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"doc.md"}),
        .new_uri = try fixture.path(&.{ "sub", "new.md" }),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/sub/new.md", .edits = &.{
            .{ .range = Range.create(1, 6, 1, 16), .new_text = "../other#frag" },
            .{ .range = Range.create(2, 6, 2, 18), .new_text = "../other#frag" },
            .{ .range = Range.create(3, 7, 3, 19), .new_text = "../other#frag" },
        } },
    });
}

test "File Rename: Rename directory should update links to md files in that dir" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[abc](/old/a.md)",
            "[abc](/old/b.md)",
            "[abc](old/a.md)",
            "[abc](old/b.md)",
            "[abc](./old/a.md)",
            "[abc](./old/b.md)",
            "[xyz]: ./old/a.md",
            "[xyz]: ./old/b.md",
            "[abc](/other.md)",
            "[xyz1]: ./other.md",
        } },
    }, &.{ "file:///workspace/new/a.md", "file:///workspace/new/b.md" }, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"old"}),
        .new_uri = try fixture.path(&.{"new"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 6, 0, 15), .new_text = "/new/a.md" },
            .{ .range = Range.create(1, 6, 1, 15), .new_text = "/new/b.md" },
            .{ .range = Range.create(2, 6, 2, 14), .new_text = "new/a.md" },
            .{ .range = Range.create(3, 6, 3, 14), .new_text = "new/b.md" },
            .{ .range = Range.create(4, 6, 4, 16), .new_text = "./new/a.md" },
            .{ .range = Range.create(5, 6, 5, 16), .new_text = "./new/b.md" },
            .{ .range = Range.create(6, 7, 6, 17), .new_text = "./new/a.md" },
            .{ .range = Range.create(7, 7, 7, 17), .new_text = "./new/b.md" },
        } },
    });
}

test "File Rename: Rename within moved file on directory move should update links within dir" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/new/doc.md", .lines = &.{
            "[abc](/old/a.md)",
            "[abc](/old/b.md)",
            "[abc](a.md)",
            "[abc](b.md)",
            "[abc](./a.md)",
            "[abc](./b.md)",
            "[xyz]: ./a.md",
            "[xyz]: ./b.md",
            "[xyz]: ../old/a.md",
            "[xyz]: ../old/b.md",
            "[abc](/other.md)",
            "[xyz1]: ./other.md",
        } },
    }, &.{ "file:///workspace/new/a.md", "file:///workspace/new/b.md" }, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"old"}),
        .new_uri = try fixture.path(&.{"new"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/new/doc.md", .edits = &.{
            .{ .range = Range.create(0, 6, 0, 15), .new_text = "/new/a.md" },
            .{ .range = Range.create(1, 6, 1, 15), .new_text = "/new/b.md" },
            .{ .range = Range.create(8, 7, 8, 18), .new_text = "./a.md" },
            .{ .range = Range.create(9, 7, 9, 18), .new_text = "./b.md" },
        } },
    });
}

test "File Rename: Rename within moved file on directory move should update links to files outside of dir" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/new/sub/doc.md", .lines = &.{
            "[abc](/a.md)",
            "[abc](/b.md)",
            "[abc](../a.md)",
            "[abc](../b.md)",
        } },
    }, &.{ "file:///workspace/a.md", "file:///workspace/b.md" }, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"old"}),
        .new_uri = try fixture.path(&.{ "new", "sub" }),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/new/sub/doc.md", .edits = &.{
            .{ .range = Range.create(2, 6, 2, 13), .new_text = "../../a.md" },
            .{ .range = Range.create(3, 6, 3, 13), .new_text = "../../b.md" },
        } },
    });
}

test "File Rename: Renaming directory containing file should use updated file name in edit" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/newSub/doc.md", .lines = &.{
            "[abc](../sub/other.md)",
            "[abc](/sub/other.md)",
        } },
    }, &.{"file:///workspace/newSub/other.md"}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"sub"}),
        .new_uri = try fixture.path(&.{"newSub"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/newSub/doc.md", .edits = &.{
            .{ .range = Range.create(0, 6, 0, 21), .new_text = "./other.md" },
            .{ .range = Range.create(1, 6, 1, 19), .new_text = "/newSub/other.md" },
        } },
    });
}

test "File Rename: Should update links when renaming multiple files" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[abc](/old1.md)",
            "[abc](old2.md)",
            "[abc](./old1.md)",
            "[xyz]: ./old2.md",
            "[abc](/other1.md)",
            "[xyz1]: ./other1.md",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    const old1_uri = try fixture.path(&.{"old1.md"});
    const new1_uri = try fixture.path(&.{"new1.md"});
    const old2_uri = try fixture.path(&.{"old2.md"});
    const new2_uri = try fixture.path(&.{"new2.md"});
    const edits = [_]FileRename{
        .{ .old_uri = old1_uri, .new_uri = new1_uri },
        .{ .old_uri = old2_uri, .new_uri = new2_uri },
        // And create an edit that does not affect the result.
        .{
            .old_uri = try fixture.path(&.{"uninvolved.md"}),
            .new_uri = try fixture.path(&.{"uninvolved-new.md"}),
        },
    };
    var response = try fixture.getFileRenameEdits(&edits);
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 6, 0, 14), .new_text = "/new1.md" },
            .{ .range = Range.create(2, 6, 2, 15), .new_text = "./new1.md" },
            .{ .range = Range.create(1, 6, 1, 13), .new_text = "new2.md" },
            .{ .range = Range.create(3, 7, 3, 16), .new_text = "./new2.md" },
        } },
    });

    try testing.expectEqual(@as(usize, 2), response.participating_renames.len);
    try testing.expectEqualStrings("/workspace/old1.md", response.participating_renames[0].old_uri.path);
    try testing.expectEqualStrings("/workspace/old2.md", response.participating_renames[1].old_uri.path);
}

test "File Rename: Should not use ./../ when updating relative path" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/sub/doc.md", .lines = &.{
            "[abc](./other.md)",
            "[abc](other.md)",
            "[abc](other)",
            "[abc](/sub/other.md)",
        } },
    }, &.{"file:///workspace/sub/other.md"}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{ "sub", "other.md" }),
        .new_uri = try fixture.path(&.{"other.md"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/sub/doc.md", .edits = &.{
            .{ .range = Range.create(0, 6, 0, 16), .new_text = "../other.md" },
            .{ .range = Range.create(1, 6, 1, 14), .new_text = "../other.md" },
            .{ .range = Range.create(2, 6, 2, 11), .new_text = "../other" },
            .{ .range = Range.create(3, 6, 3, 19), .new_text = "/other.md" },
        } },
    });
}

test "File Rename: Should update paths when both referenced file and doc are moved" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/newSub/newDoc.md", .lines = &.{
            "[abc](images/cat.gif)",
            "[abc](./images/cat.gif)",
        } },
    }, &.{ "file:///workspace/newSub/kitty.gif", "file:///workspace/newSub/kitty.gif" }, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{
        .{ .old_uri = try fixture.path(&.{"doc.md"}), .new_uri = try fixture.path(&.{ "newSub", "newDoc.md" }) },
        .{
            .old_uri = try fixture.path(&.{ "images", "cat.gif" }),
            .new_uri = try fixture.path(&.{ "newSub", "kitty.gif" }),
        },
    });
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/newSub/newDoc.md", .edits = &.{
            .{ .range = Range.create(0, 6, 0, 20), .new_text = "kitty.gif" },
            .{ .range = Range.create(1, 6, 1, 22), .new_text = "./kitty.gif" },
        } },
    });
}

test "File Rename: Should update paths when containing folder is moved" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/new/old/readme.md", .lines = &.{
            "[abc](/top.md)",
            "[abc](/old/sibling.md)",
            "[abc](../top.md)",
            "[abc](../old/sibling.md)",
            "[abc](../old/)",
            "[abc](../old)",
            "[abc](/old)",
            "[abc](/old/)",
            "",
            "# header",
            "[text](#header)",
        } },
    }, &.{
        "file:///workspace/new/old/sibling.md",
        "file:///workspace/top.md",
    }, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"old"}),
        .new_uri = try fixture.path(&.{ "new", "old" }),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/new/old/readme.md", .edits = &.{
            .{ .range = Range.create(1, 6, 1, 21), .new_text = "/new/old/sibling.md" },
            .{ .range = Range.create(2, 6, 2, 15), .new_text = "../../top.md" },
            .{ .range = Range.create(3, 6, 3, 23), .new_text = "./sibling.md" },
            .{ .range = Range.create(4, 6, 4, 13), .new_text = "./" },
            .{ .range = Range.create(5, 6, 5, 12), .new_text = "./" },
            .{ .range = Range.create(6, 6, 6, 10), .new_text = "/new/old" },
            .{ .range = Range.create(7, 6, 7, 11), .new_text = "/new/old" },
        } },
    });
}

test "File Rename: Should not rewrite fragment links to self" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/sub/newReadme.md", .lines = &.{
            "# Header",
            "[abc](#header)",
            "[abc](oldReadme.md#header)",
            "[abc](./oldReadme.md#header)",
            "",
            "[def1]: #header",
            "[def2]: oldReadme.md#header",
            "[def3]: ./oldReadme.md#header",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"oldReadme.md"}),
        .new_uri = try fixture.path(&.{ "sub", "newReadme.md" }),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/sub/newReadme.md", .edits = &.{
            .{ .range = Range.create(2, 6, 2, 25), .new_text = "newReadme.md#header" },
            .{ .range = Range.create(3, 6, 3, 27), .new_text = "./newReadme.md#header" },
            .{ .range = Range.create(6, 8, 6, 27), .new_text = "newReadme.md#header" },
            .{ .range = Range.create(7, 8, 7, 29), .new_text = "./newReadme.md#header" },
        } },
    });
}

test "File Rename: Rename file with angle bracket links should not add extra escapes" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[abc](</old.md>)",
            "[abc](<old.md>)",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"old.md"}),
        .new_uri = try fixture.path(&.{"sp ace.md"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 7, 0, 14), .new_text = "/sp ace.md" },
            .{ .range = Range.create(1, 7, 1, 13), .new_text = "sp ace.md" },
        } },
    });
}

test "File Rename: Rename file should escape angle brackets in angle bracket links" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[abc](</old.md>)",
            "[abc](<old.md>)",
            "[abc](old.md)",
            "",
            "[def]: </old.md>",
            "[def]: <old.md>",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"old.md"}),
        .new_uri = try fixture.path(&.{"<a>.md"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 6, 0, 15), .new_text = "/<a>.md" },
            .{ .range = Range.create(1, 7, 1, 13), .new_text = "\\<a\\>.md" },
            .{ .range = Range.create(2, 6, 2, 12), .new_text = "<\\<a\\>.md>" },
            .{ .range = Range.create(4, 7, 4, 16), .new_text = "/<a>.md" },
            .{ .range = Range.create(5, 8, 5, 14), .new_text = "\\<a\\>.md" },
        } },
    });
}

test "File Rename: Rename should remove angle angle brackets from link if they are not needed" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "![text](cat.gif)",
            "![text](<cat.gif>)",
            "",
            "[def]: <cat.gif>",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"cat.gif"}),
        .new_uri = try fixture.path(&.{"n<ew>.gif"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 8, 0, 15), .new_text = "n<ew>.gif" },
            .{ .range = Range.create(1, 8, 1, 17), .new_text = "n<ew>.gif" },
            .{ .range = Range.create(3, 7, 3, 16), .new_text = "n<ew>.gif" },
        } },
    });
}

test "File Rename: Should add angle brackets when parent dir is moved" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/par(en/readme.md", .lines = &.{
            "[abc](/top.md)",
            "[abc](/old/sibling.md)",
            "[abc](../top.md)",
            "[abc](../old/sibling.md)",
            "[abc](../old/)",
            "[abc](../old)",
            "[abc](/old)",
            "[abc](/old/)",
            "",
            "# header",
            "[text](#header)",
        } },
    }, &.{
        "file:///workspace/par(en/sibling.md",
        "file:///workspace/top.md",
    }, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"old"}),
        .new_uri = try fixture.path(&.{"par(en"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = "file:///workspace/par(en/readme.md", .edits = &.{
            .{ .range = Range.create(1, 6, 1, 21), .new_text = "</par(en/sibling.md>" },
            .{ .range = Range.create(3, 6, 3, 23), .new_text = "./sibling.md" },
            .{ .range = Range.create(4, 6, 4, 13), .new_text = "./" },
            .{ .range = Range.create(5, 6, 5, 12), .new_text = "./" },
            .{ .range = Range.create(6, 6, 6, 10), .new_text = "</par(en>" },
            .{ .range = Range.create(7, 6, 7, 11), .new_text = "</par(en>" },
        } },
    });
}

test "File Rename: Should handle renames for angle bracket link with fragment when angle brackets are removed (#150)" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[text](foo.md#abc 'text')",
            "[text](<foo.md#abc>)",
            "",
            "[def1]: foo.md#abc",
            "[def2]: <foo.md#abc> 'text'",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"foo.md"}),
        .new_uri = try fixture.path(&.{"bar.md"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 7, 0, 17), .new_text = "bar.md#abc" },
            .{ .range = Range.create(1, 7, 1, 19), .new_text = "bar.md#abc" },
            .{ .range = Range.create(3, 8, 3, 18), .new_text = "bar.md#abc" },
            .{ .range = Range.create(4, 8, 4, 20), .new_text = "bar.md#abc" },
        } },
    });
}

test "File Rename: Should handle renames for angle bracket link with fragment when angle brackets are added (#150)" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[text](foo.md#abc 'text')",
            "[text](<foo.md#abc>)",
            "",
            "[def1]: foo.md#abc 'text'",
            "[def2]: <foo.md#abc>",
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"foo.md"}),
        .new_uri = try fixture.path(&.{"foo space.md"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(0, 7, 0, 17), .new_text = "<foo space.md#abc>" },
            .{ .range = Range.create(1, 8, 1, 18), .new_text = "foo space.md#abc" },
            .{ .range = Range.create(3, 8, 3, 18), .new_text = "<foo space.md#abc>" },
            .{ .range = Range.create(4, 9, 4, 19), .new_text = "foo space.md#abc" },
        } },
    });
}

test "File Rename: Should handle renames for multi-line links (#202)" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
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
        } },
    }, &.{}, configuration);
    defer fixture.deinit();

    var response = try fixture.getFileRenameEdits(&.{.{
        .old_uri = try fixture.path(&.{"foo.md"}),
        .new_uri = try fixture.path(&.{"new foo.md"}),
    }});
    defer response.deinit();

    try expectTextEdits(&response.edit, &.{
        .{ .uri = doc_uri, .edits = &.{
            .{ .range = Range.create(1, 4, 1, 10), .new_text = "<new foo.md>" },
            .{ .range = Range.create(3, 4, 3, 14), .new_text = "<new foo.md#abc>" },
            .{ .range = Range.create(5, 5, 5, 15), .new_text = "new foo.md#abc" },
            .{ .range = Range.create(10, 0, 10, 6), .new_text = "<new foo.md>" },
        } },
    });
}
