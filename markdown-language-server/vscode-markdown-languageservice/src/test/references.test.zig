// Port of `vscode-markdown-languageservice/src/test/references.test.ts`.
//
// Native adaptation: the upstream fixture builds a parser-backed
// `MdTableOfContentsProvider` and `createWorkspaceLinkCache`; the native
// fixture injects the synchronous `InMemoryWorkspace` and a request-local
// `WorkspaceLinkCache`. Results are sorted by URI and position before
// asserting, exactly like the upstream `getReferences` helper.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const references_mod = @import("../languageFeatures/references.zig");
const MdReferencesProvider = references_mod.MdReferencesProvider;
const WorkspaceLinkCache = references_mod.WorkspaceLinkCache;
const Location = references_mod.Location;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Position = @import("../types/position.zig").Position;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const test_workspace = @import("inMemoryWorkspace.zig");
const InMemoryWorkspace = test_workspace.InMemoryWorkspace;
const InMemoryDocument = test_workspace.InMemoryDocument;
const joinLines = test_workspace.joinLines;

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

    fn init(
        allocator: Allocator,
        documents: []const DocSpec,
        additional_files: []const []const u8,
        roots: []const []const u8,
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
        if (roots.len == 0) {
            workspace.* = .{
                .documents = in_memory_documents,
                .additional_files = additional_files,
                .roots = &default_roots,
            };
        } else {
            const parsed_roots = try arena_allocator.alloc(URI, roots.len);
            for (roots, 0..) |root, index| parsed_roots[index] = try uri_mod.parse(arena_allocator, root);
            workspace.* = .{
                .documents = in_memory_documents,
                .additional_files = additional_files,
                .roots = parsed_roots,
            };
        }

        const cache = try allocator.create(WorkspaceLinkCache);
        errdefer allocator.destroy(cache);
        cache.* = WorkspaceLinkCache.init(arena_allocator, &configuration, workspace.interface());

        return .{
            .allocator = allocator,
            .arena = arena,
            .workspace = workspace,
            .cache = cache,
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

    fn provider(self: *Fixture) MdReferencesProvider {
        return MdReferencesProvider.init(
            &configuration,
            self.workspace.interface(),
            .{ .context = self.workspace, .get = InMemoryWorkspace.resolveToc },
            self.cache,
        );
    }

    fn getReferences(
        self: *Fixture,
        document: *const TextDocument,
        position: Position,
    ) ![]Location {
        const references_provider = self.provider();
        const references = try references_provider.provideReferences(
            self.arena.allocator(),
            document,
            position,
            true,
        );
        std.mem.sort(Location, references, {}, locationLessThan);
        return references;
    }
};

fn locationLessThan(_: void, left: Location, right: Location) bool {
    switch (std.mem.order(u8, left.uri, right.uri)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    if (left.range.start.line != right.range.start.line) {
        return left.range.start.line < right.range.start.line;
    }
    return left.range.start.character < right.range.start.character;
}

const ExpectedReference = struct {
    uri: []const u8,
    line: usize,
    start_character: ?usize = null,
    end_character: ?usize = null,
};

fn expectReferences(actual: []const Location, expected: []const ExpectedReference) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, 0..) |reference, index| {
        const location = actual[index];
        try testing.expectEqualStrings(reference.uri, location.uri);
        try testing.expectEqual(reference.line, location.range.start.line);
        try testing.expectEqual(reference.line, location.range.end.line);
        if (reference.start_character) |character| {
            try testing.expectEqual(character, location.range.start.character);
        }
        if (reference.end_character) |character| {
            try testing.expectEqual(character, location.range.end.character);
        }
    }
}

const doc_uri = "file:///workspace/doc.md";
const other_uri = "file:///workspace/other.md";
const sub_other_uri = "file:///workspace/sub/other.md";
const z_other_uri = "file:///workspace/zOther2.md";

test "References: Should not return references when not on header or link" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "# abc", "", "[link 1](#abc)", "text" } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    {
        const references_list = try fixture.getReferences(&document, .{ .line = 1, .character = 0 });
        try testing.expectEqual(@as(usize, 0), references_list.len);
    }
    {
        const references_list = try fixture.getReferences(&document, .{ .line = 3, .character = 2 });
        try testing.expectEqual(@as(usize, 0), references_list.len);
    }
}

test "References: Should find references from header within same file" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# abc",
            "",
            "[link 1](#abc)",
            "[not link](#noabc)",
            "[link 2](#abc)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 3 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
        .{ .uri = doc_uri, .line = 4 },
    });
}

test "References: Should not return references when on link text" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[ref](#abc)",
            "[ref]: http://example.com",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 1 });
    try testing.expectEqual(@as(usize, 0), references_list.len);
}

test "References: Should find references using normalized slug" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# a B c",
            "[simple](#a-b-c)",
            "[start underscore](#a-b-c)",
            "[different case](#a-B-C)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const positions = [_]Position{
        .{ .line = 0, .character = 0 },
        .{ .line = 1, .character = 12 },
        .{ .line = 2, .character = 24 },
        .{ .line = 3, .character = 20 },
    };
    for (positions) |position| {
        const references_list = try fixture.getReferences(&document, position);
        try testing.expectEqual(@as(usize, 4), references_list.len);
    }
}

test "References: Should find references from header across files" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "# abc", "", "[link 1](#abc)" } },
        .{ .uri = sub_other_uri, .lines = &.{
            "[not link](#abc)",
            "[not link](/doc.md#abz)",
            "[link](/doc.md#abc)",
        } },
        .{ .uri = z_other_uri, .lines = &.{
            "[not link](#abc)",
            "[not link](./doc.md#abz)",
            "[link](./doc.md#abc)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 3 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
        .{ .uri = sub_other_uri, .line = 2 },
        .{ .uri = z_other_uri, .line = 2 },
    });
}

test "References: Should find references from header to link definitions" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "# abc", "", "[bla]: #abc" } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 3 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
    });
}

test "References: Should find header references from link definition" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "# A b C", "[text][bla]", "[bla]: #a-b-c" } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 2, .character = 9 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
    });
}

test "References: Should find references from link within same file" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# abc",
            "",
            "[link 1](#abc)",
            "[not link](#noabc)",
            "[link 2](#abc)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 2, .character = 10 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
        .{ .uri = doc_uri, .line = 4 },
    });
}

test "References: Should find references from link across files" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "# abc", "", "[link 1](#abc)" } },
        .{ .uri = sub_other_uri, .lines = &.{
            "[not link](#abc)",
            "[not link](/doc.md#abz)",
            "[with ext](/doc.md#abc)",
            "[without ext](/doc#abc)",
        } },
        .{ .uri = z_other_uri, .lines = &.{
            "[not link](#abc)",
            "[not link](./doc.md#abz)",
            "[link](./doc.md#abc)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 2, .character = 10 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
        .{ .uri = sub_other_uri, .line = 2 },
        .{ .uri = sub_other_uri, .line = 3 },
        .{ .uri = z_other_uri, .line = 2 },
    });
}

test "References: Should find references without requiring file extensions" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "# a B c", "", "[link 1](#a-b-c)" } },
        .{ .uri = other_uri, .lines = &.{
            "[not link](#a-b-c)",
            "[not link](/doc.md#a-b-z)",
            "[with ext](/doc.md#a-b-c)",
            "[without ext](/doc#a-b-c)",
            "[rel with ext](./doc.md#a-b-c)",
            "[rel without ext](./doc#a-b-c)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 2, .character = 10 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
        .{ .uri = other_uri, .line = 2 },
        .{ .uri = other_uri, .line = 3 },
        .{ .uri = other_uri, .line = 4 },
        .{ .uri = other_uri, .line = 5 },
    });
}

test "References: Should find references from link across files when triggered on link without file extension" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[without ext](./sub/other#header)",
            "[with ext](./sub/other.md#header)",
        } },
        .{ .uri = sub_other_uri, .lines = &.{ "pre", "# header", "post" } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 29 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 1 },
        .{ .uri = sub_other_uri, .line = 1 },
    });
}

test "References: Should find references from link across files when triggered on link without file extension that contains period" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[without ext](./sub/other.test#header)",
            "[with ext](./sub/other.test.md#header)",
        } },
        .{ .uri = "file:///workspace/sub/other.test.md", .lines = &.{"# header"} },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 33 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 1 },
        .{ .uri = "file:///workspace/sub/other.test.md", .line = 0 },
    });
}

test "References: Should include header references when triggered on file link" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[with ext](./sub/other)",
            "[with ext](./sub/other#header)",
            "[without ext](./sub/other.md#no-such-header)",
        } },
        .{ .uri = sub_other_uri, .lines = &.{ "pre", "# header", "post" } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 15 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 1 },
        .{ .uri = doc_uri, .line = 2 },
    });
}

test "References: Should not include refs from other file to own header" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{"[other](./sub/other)"} },
        .{ .uri = sub_other_uri, .lines = &.{ "# header", "[text](#header)" } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 15 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
    });
}

test "References: Should find explicit references to own file" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[bare](doc.md)",
            "[rel](./doc.md)",
            "[abs](/doc.md)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 12 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 1 },
        .{ .uri = doc_uri, .line = 2 },
    });
}

test "References: Should support finding references to http uri" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[1](http://example.com)",
            "[no](https://example.com)",
            "[2](http://example.com)",
            "[3]: http://example.com",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 13 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
        .{ .uri = doc_uri, .line = 3 },
    });
}

test "References: Should consider authority, scheme and paths when finding references to http uri" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[1](http://example.com/cat)",
            "[2](http://example.com)",
            "[3](http://example.com/dog)",
            "[4](http://example.com/cat/looong)",
            "[5](http://example.com/cat)",
            "[6](http://other.com/cat)",
            "[7](https://example.com/cat)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 13 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 4 },
    });
}

test "References: Should support finding references to http uri across files" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[1](http://example.com)",
            "[3]: http://example.com",
        } },
        .{ .uri = "file:///workspace/doc2.md", .lines = &.{"[other](http://example.com)"} },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 13 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 1 },
        .{ .uri = "file:///workspace/doc2.md", .line = 0 },
    });
}

test "References: Should support finding references to autolinked http links" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[1](http://example.com)",
            "<http://example.com>",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 13 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 1 },
    });
}

test "References: Should distinguish between references to file and to header within file" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{ "# abc", "", "[link 1](#abc)" } },
        .{ .uri = sub_other_uri, .lines = &.{
            "[link](/doc.md#abc)",
            "[link no text](/doc#abc)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const other_document = try fixture.loadDocument(1);

    {
        // Check refs to header fragment.
        const header_refs = try fixture.getReferences(&other_document, .{ .line = 0, .character = 16 });
        try expectReferences(header_refs, &.{
            .{ .uri = doc_uri, .line = 0 },
            .{ .uri = doc_uri, .line = 2 },
            .{ .uri = sub_other_uri, .line = 0 },
            .{ .uri = sub_other_uri, .line = 1 },
        });
    }
    {
        // Check refs to file itself from link with ext.
        const file_refs = try fixture.getReferences(&other_document, .{ .line = 0, .character = 9 });
        try expectReferences(file_refs, &.{
            .{ .uri = sub_other_uri, .line = 0, .end_character = 14 },
            .{ .uri = sub_other_uri, .line = 1, .end_character = 19 },
        });
    }
    {
        // Check refs to file itself from link without ext.
        const file_refs = try fixture.getReferences(&other_document, .{ .line = 1, .character = 17 });
        try expectReferences(file_refs, &.{
            .{ .uri = sub_other_uri, .line = 0 },
            .{ .uri = sub_other_uri, .line = 1 },
        });
    }
}

test "References: Should support finding references to unknown file" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = "file:///workspace/doc1.md", .lines = &.{
            "![img](/images/more/image.png)",
            "",
            "[ref]: /images/more/image.png",
        } },
        .{ .uri = "file:///workspace/sub/doc2.md", .lines = &.{
            "![img](/images/more/image.png)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 10 });
    try expectReferences(references_list, &.{
        .{ .uri = "file:///workspace/doc1.md", .line = 0 },
        .{ .uri = "file:///workspace/doc1.md", .line = 2 },
        .{ .uri = "file:///workspace/sub/doc2.md", .line = 0 },
    });
}

test "References: Should find reference links within file from link" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[link 1][abc]",
            "",
            "[abc]: https://example.com",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 12 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
    });
}

test "References: Should find reference links using shorthand" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[ref]",
            "",
            "[yes][ref]",
            "",
            "[ref]: /Hello.md",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const positions = [_]Position{
        .{ .line = 0, .character = 2 },
        .{ .line = 2, .character = 7 },
        .{ .line = 4, .character = 2 },
    };
    for (positions) |position| {
        const references_list = try fixture.getReferences(&document, position);
        try expectReferences(references_list, &.{
            .{ .uri = doc_uri, .line = 0 },
            .{ .uri = doc_uri, .line = 2 },
            .{ .uri = doc_uri, .line = 4 },
        });
    }
}

test "References: Should find reference links within file from definition" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[link 1][abc]",
            "",
            "[abc]: https://example.com",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 2, .character = 3 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
    });
}

test "References: Should not find reference links across files" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "[link 1][abc]",
            "",
            "[abc]: https://example.com",
        } },
        .{ .uri = other_uri, .lines = &.{
            "[link 1][abc]",
            "",
            "[abc]: https://example.com?bad",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 12 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
    });
}

test "References: Should not consider checkboxes as reference links" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "- [x]",
            "- [X]",
            "- [ ]",
            "",
            "[x]: https://example.com",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 4 });
    try testing.expectEqual(@as(usize, 0), references_list.len);
}

test "References: Should resolve / relative to current workspace in multi-root workspace" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{"![img](/sub/img.png)"} },
        .{ .uri = "file:///workspace/sub/doc.md", .lines = &.{"![img](/img.png)"} },
    }, &.{"file:///workspace/sub/img.png"}, &.{
        "file:///workspace",
        "file:///workspace/sub",
    });
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);
    const sub_document = try fixture.loadDocument(1);

    {
        const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 10 });
        try testing.expectEqual(@as(usize, 2), references_list.len);
    }
    {
        const references_list = try fixture.getReferences(&sub_document, .{ .line = 0, .character = 10 });
        try testing.expectEqual(@as(usize, 2), references_list.len);
    }
}

test "References: Should find references to repeated headers" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# header",
            "# header",
            "[h1](#header)",
            "[h2](#header-1)",
        } },
        .{ .uri = other_uri, .lines = &.{
            "[h1](./doc#header)",
            "[h2](./doc#header-1)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);
    const other_document = try fixture.loadDocument(1);

    {
        const first_header_locations = [_]ExpectedReference{
            .{ .uri = doc_uri, .line = 0 },
            .{ .uri = doc_uri, .line = 2 },
            .{ .uri = other_uri, .line = 0 },
        };
        try expectReferences(
            try fixture.getReferences(&document, .{ .line = 0, .character = 4 }),
            &first_header_locations,
        );
        try expectReferences(
            try fixture.getReferences(&document, .{ .line = 2, .character = 8 }),
            &first_header_locations,
        );
        try expectReferences(
            try fixture.getReferences(&other_document, .{ .line = 0, .character = 12 }),
            &first_header_locations,
        );
    }
    {
        const second_header_locations = [_]ExpectedReference{
            .{ .uri = doc_uri, .line = 1 },
            .{ .uri = doc_uri, .line = 3 },
            .{ .uri = other_uri, .line = 1 },
        };
        try expectReferences(
            try fixture.getReferences(&document, .{ .line = 1, .character = 4 }),
            &second_header_locations,
        );
        try expectReferences(
            try fixture.getReferences(&document, .{ .line = 3, .character = 10 }),
            &second_header_locations,
        );
        try expectReferences(
            try fixture.getReferences(&other_document, .{ .line = 1, .character = 12 }),
            &second_header_locations,
        );
    }
}

test "References: Should find html references to header" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# abc",
            "",
            "<a href=\"#abc\"></a>",
            "<a href=\"#aBC\"></a>",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 0, .character = 3 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 0 },
        .{ .uri = doc_uri, .line = 2 },
        .{ .uri = doc_uri, .line = 3 },
    });
}

test "References: Should find references when triggered on html id declaration" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# header",
            "",
            "<div id=\"some-id\"></div>",
            "",
            "[text](#some-id)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 2, .character = 12 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 2 },
        .{ .uri = doc_uri, .line = 4 },
    });
}

test "References: Should find references when triggered on link to html id" {
    var fixture = try Fixture.init(testing.allocator, &.{
        .{ .uri = doc_uri, .lines = &.{
            "# header",
            "",
            "<div id=\"some-id\"></div>",
            "",
            "[text](#some-id)",
        } },
    }, &.{}, &.{});
    defer fixture.deinit();
    const document = try fixture.loadDocument(0);

    const references_list = try fixture.getReferences(&document, .{ .line = 4, .character = 11 });
    try expectReferences(references_list, &.{
        .{ .uri = doc_uri, .line = 2 },
        .{ .uri = doc_uri, .line = 4 },
    });
}
