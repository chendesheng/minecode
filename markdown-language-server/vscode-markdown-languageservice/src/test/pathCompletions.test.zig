// Port of `vscode-markdown-languageservice/src/test/pathCompletion.test.ts`.
//
// Native adaptations:
// - the async LSP provider is synchronous and returns an owned
//   `CompletionList`; the fixture sorts a copy in place like the upstream
//   `getCompletionsAtCursor` helper;
// - `InMemoryWorkspace` below implements `openMarkdownDocument`, `stat`,
//   `readDirectory` and a `tableOfContents.Resolver` over the same known
//   documents. Workspace header completions enumerate it, matching upstream
//   `MdWorkspaceInfoCache.entries()` order for these fixtures;
// - cursor positions are UTF-8 byte columns and URI paths are decoded, so the
//   fixtures spell paths with literal spaces while insert text is encoded.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../parserAdapter.zig");
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const Position = @import("../types/position.zig").Position;
const toc_mod = @import("../tableOfContents.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const config_mod = @import("../config.zig");
const path_completions = @import("../languageFeatures/pathCompletions.zig");
const CompletionItem = path_completions.CompletionItem;
const CompletionList = path_completions.CompletionList;

const cursor_marker = "$$CURSOR$$";
const workspace_root = URI{ .scheme = "file", .path = "/workspace" };
const default_roots = [_]URI{workspace_root};

const KnownDocument = struct {
    uri: []const u8,
    text: []const u8,
};

/// Minimal `InMemoryWorkspace` equivalent.
const InMemoryWorkspace = struct {
    documents: []const KnownDocument,
    roots: []const URI = &default_roots,

    fn interface(self: *InMemoryWorkspace) IWorkspace {
        return .{
            .context = self,
            .workspace_folders = self.roots,
            .open_markdown_document = openDocument,
            .stat = statResource,
            .read_directory = readDirectory,
        };
    }

    fn resolver(self: *InMemoryWorkspace) toc_mod.Resolver {
        return .{ .context = self, .get = resolveToc };
    }

    fn find(self: *InMemoryWorkspace, allocator: Allocator, uri: URI) !?KnownDocument {
        for (self.documents) |document| {
            const known = try uri_mod.parse(allocator, document.uri);
            if (URI.equals(known, uri)) return document;
        }
        return null;
    }

    fn openDocument(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.OwnedTextDocument {
        const self: *InMemoryWorkspace = @ptrCast(@alignCast(context));
        const found = (try self.find(allocator, uri)) orelse return null;
        return try workspace_mod.OwnedTextDocument.init(allocator, found.uri, "markdown", 1, found.text);
    }

    fn statResource(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.FileStat {
        const self: *InMemoryWorkspace = @ptrCast(@alignCast(context));
        if (try self.find(allocator, uri) != null) return .{ .is_directory = false };
        for (self.documents) |document| {
            const known = try uri_mod.parse(allocator, document.uri);
            if (uri_mod.isParentDir(allocator, uri, known)) return .{ .is_directory = true };
        }
        return null;
    }

    fn readDirectory(context: *anyopaque, allocator: Allocator, uri: URI) anyerror![]workspace_mod.DirectoryEntry {
        const self: *InMemoryWorkspace = @ptrCast(@alignCast(context));
        var entries: std.ArrayList(workspace_mod.DirectoryEntry) = .empty;
        var directory_path = uri.path;
        while (directory_path.len > 1 and directory_path[directory_path.len - 1] == '/') {
            directory_path = directory_path[0 .. directory_path.len - 1];
        }

        for (self.documents) |document| {
            const known = try uri_mod.parse(allocator, document.uri);
            if (!std.ascii.eqlIgnoreCase(known.scheme, uri.scheme)) continue;
            if (!std.mem.eql(u8, known.authority, uri.authority)) continue;
            if (!std.mem.startsWith(u8, known.path, directory_path)) continue;

            var rest = known.path[directory_path.len..];
            if (rest.len > 0 and rest[0] == '/') rest = rest[1..];
            if (rest.len == 0) continue;
            const slash = std.mem.indexOfScalar(u8, rest, '/');
            const name = if (slash) |index| rest[0..index] else rest;
            const is_directory = slash != null;

            var found = false;
            for (entries.items) |*entry| {
                if (!std.mem.eql(u8, entry.name, name)) continue;
                entry.stat.is_directory = entry.stat.is_directory or is_directory;
                found = true;
                break;
            }
            if (!found) {
                try entries.append(allocator, .{
                    .name = name,
                    .stat = .{ .is_directory = is_directory },
                });
            }
        }
        return entries.toOwnedSlice(allocator);
    }

    fn resolveToc(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?toc_mod.Resolved {
        const self: *InMemoryWorkspace = @ptrCast(@alignCast(context));
        const found = (try self.find(allocator, uri)) orelse return null;
        var document = try workspace_mod.OwnedTextDocument.init(allocator, found.uri, "markdown", 1, found.text);
        defer document.deinit();
        var parsed = try parser_adapter.parse(allocator, &document.document);
        defer parsed.deinit();
        const toc = try toc_mod.create(allocator, parsed.tokens, &document.document);
        return .{ .toc = toc };
    }
};

const ConfigOverrides = struct {
    exclude_paths: ?[]const []const u8 = null,
    preferred_md_path_extension_style: ?config_mod.PreferredMdPathExtensionStyle = null,
};

const default_configuration = config_mod.LsConfiguration{};

const ExpectedCompletion = struct {
    label: []const u8,
    insert_text: ?[]const u8 = null,
    insert_start: ?Position = null,
};

fn prepareContent(allocator: Allocator, contents: []const u8) !struct { text: []u8, position: Position } {
    const marker_index = std.mem.indexOf(u8, contents, cursor_marker) orelse return error.MissingCursor;
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(allocator, contents[0..marker_index]);
    try text.appendSlice(allocator, contents[marker_index + cursor_marker.len ..]);

    var line: usize = 0;
    var line_start: usize = 0;
    for (contents[0..marker_index], 0..) |byte, index| {
        if (byte == '\n') {
            line += 1;
            line_start = index + 1;
        }
    }
    return .{
        .text = try text.toOwnedSlice(allocator),
        .position = .{ .line = line, .character = marker_index - line_start },
    };
}

fn completionSortKey(item: *const CompletionItem) []const u8 {
    return item.sort_text orelse item.label;
}

/// Stable `(sortText ?? label).localeCompare` equivalent for these fixtures.
fn sortCompletions(items: []CompletionItem) void {
    var index: usize = 1;
    while (index < items.len) : (index += 1) {
        var current = index;
        while (current > 0 and
            std.mem.order(u8, completionSortKey(&items[current]), completionSortKey(&items[current - 1])) == .lt)
        {
            std.mem.swap(CompletionItem, &items[current], &items[current - 1]);
            current -= 1;
        }
    }
}

fn completionsFor(
    arena: Allocator,
    uri: []const u8,
    lines: []const []const u8,
    workspace_documents: ?[]const KnownDocument,
    overrides: ConfigOverrides,
    options: path_completions.PathCompletionOptions,
) !CompletionList {
    const contents = try std.mem.join(arena, "\n", lines);
    defer arena.free(contents);

    const prepared = try prepareContent(arena, contents);
    defer arena.free(prepared.text);

    var document = try TextDocument.init(arena, uri, "markdown", 1, prepared.text);
    defer document.deinit();

    const single_document = [_]KnownDocument{.{ .uri = uri, .text = prepared.text }};
    const documents: []const KnownDocument = workspace_documents orelse &single_document;
    var workspace = InMemoryWorkspace{ .documents = documents };

    const config = config_mod.LsConfiguration{
        .exclude_paths = overrides.exclude_paths orelse default_configuration.exclude_paths,
        .preferred_md_path_extension_style = overrides.preferred_md_path_extension_style orelse .auto,
    };

    var provider = path_completions.MdPathCompletionProvider.init(
        arena,
        &config,
        workspace.interface(),
        workspace.resolver(),
    );
    const list = try provider.provideCompletionItems(&document, prepared.position, options);
    sortCompletions(list.items);
    return list;
}

fn expectCompletionsAt(
    uri: []const u8,
    lines: []const []const u8,
    workspace_documents: ?[]const KnownDocument,
    overrides: ConfigOverrides,
    options: path_completions.PathCompletionOptions,
    expected: []const ExpectedCompletion,
) !void {
    var list = try completionsFor(testing.allocator, uri, lines, workspace_documents, overrides, options);
    defer list.deinit();
    try expectCompletions(&list, expected);
}

fn expectCompletions(list: *const CompletionList, expected: []const ExpectedCompletion) !void {
    try testing.expectEqual(expected.len, list.items.len);
    for (expected, 0..) |exp, index| {
        const actual = &list.items[index];
        try testing.expectEqualStrings(exp.label, actual.label);
        try testing.expectEqualStrings(
            exp.insert_text orelse exp.label,
            actual.text_edit.new_text,
        );
        if (exp.insert_start) |start| {
            try testing.expectEqual(start, actual.text_edit.insert.start);
        }
    }
}

// ─── Upstream `Path completions` suite ──────────────────────────────────────

test "Should not return anything when triggered in empty doc" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{cursor_marker},
        null,
        .{},
        .{},
        &.{},
    );
}

test "Should return anchor completions" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](#$$CURSOR$$", "", "# A b C", "# x y Z" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#a-b-c" },
            .{ .label = "#x-y-z" },
        },
    );
}

test "Should return anchor for header with emoji" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](#$$CURSOR$$", "", "# 😀 a 😀 b 😀" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#-a--b-" },
        },
    );
}

test "Should support completions for multibyte character header" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "# 생뚱 This is a title", "", "[text](#생$$CURSOR$$)" },
        &.{},
        .{},
        .{},
        &.{
            .{ .label = "#생뚱-this-is-a-title" },
        },
    );
}

test "Should not return suggestions for http links" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](http:$$CURSOR$$", "", "# http", "# http:", "# https:" },
        null,
        .{},
        .{},
        &.{},
    );
}

test "Should return relative path suggestions" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
        .{ .uri = "file:///workspace/sub/foo.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[]($$CURSOR$$", "", "# A b C" },
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "#a-b-c" },
            .{ .label = "a.md" },
            .{ .label = "b.md" },
            .{ .label = "sub/" },
        },
    );
}

test "Should return relative path suggestions using ./" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
        .{ .uri = "file:///workspace/sub/foo.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](./$$CURSOR$$", "", "# A b C" },
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "a.md" },
            .{ .label = "b.md" },
            .{ .label = "sub/" },
        },
    );
}

test "Should return absolute path suggestions using /" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
        .{ .uri = "file:///workspace/sub/c.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/sub/new.md",
        &.{ "[](/$$CURSOR$$", "", "# A b C" },
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "a.md" },
            .{ .label = "b.md" },
            .{ .label = "sub/" },
        },
    );
}

test "Should return anchor suggestions in other file" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/b.md", .text = "# b\n\n[./a](./a)\n\n# header1" },
    };
    try expectCompletionsAt(
        "file:///workspace/sub/new.md",
        &.{"[](/b.md#$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "#b" },
            .{ .label = "#header1" },
        },
    );
}

test "Should complete reference links for current file" {
    try expectCompletionsAt(
        "file:///workspace/readme.md",
        &.{ "[][$$CURSOR$$", "", "[ref-1]: bla", "[ref-2]: bla" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "ref-1" },
            .{ .label = "ref-2" },
        },
    );
}

test "Should complete reference link shorthand" {
    {
        try expectCompletionsAt(
            "file:///workspace/readme.md",
            &.{ "[$$CURSOR$$][]", "", "[ref-1]: bla", "[ref-2]: bla" },
            null,
            .{},
            .{},
            &.{
                .{ .label = "ref-1" },
                .{ .label = "ref-2" },
            },
        );
    }
    {
        try expectCompletionsAt(
            "file:///workspace/readme.md",
            &.{ "[ref$$CURSOR$$", "", "[ref-1]: bla", "[ref-2]: bla" },
            null,
            .{},
            .{},
            &.{
                .{ .label = "ref-1" },
                .{ .label = "ref-2" },
            },
        );
    }
}

test "Should complete reference links with slash character" {
    try expectCompletionsAt(
        "file:///workspace/readme.md",
        &.{ "[$$CURSOR$$]", "", "[ref1/2]: https://example.com" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "ref1/2" },
        },
    );
}

test "Should complete paths in link definition with unicode" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/other.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/readme.md",
        &.{ "[😀]", "", "[😀]: $$CURSOR$$" },
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "other.md" },
        },
    );
}

test "Should complete paths in link definition with slash character" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/other.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/readme.md",
        &.{ "[ref1/2]", "", "[ref1/2]: $$CURSOR$$" },
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "other.md" },
        },
    );
}

test "Should complete headers in link definitions" {
    try expectCompletionsAt(
        "file:///workspace/sub/new.md",
        &.{ "# a B c", "# x y    Z", "[ref-1]: $$CURSOR$$" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#a-b-c" },
            .{ .label = "#x-y----z" },
            .{ .label = "new.md" },
        },
    );
}

test "Should complete relative paths in link definitions" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
        .{ .uri = "file:///workspace/sub/c.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "# a B c", "[ref-1]: $$CURSOR$$" },
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "#a-b-c" },
            .{ .label = "a.md" },
            .{ .label = "b.md" },
            .{ .label = "sub/" },
        },
    );
}

test "Should escape spaces in path names" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
        .{ .uri = "file:///workspace/sub/file with space.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](./sub/$$CURSOR$$)"},
        &documents,
        .{},
        .{},
        &.{
            .{
                .label = "file with space.md",
                .insert_text = "file%20with%20space.md",
                .insert_start = .{ .line = 0, .character = 9 },
            },
        },
    );
}

test "Should support path completions on angle bracket path with spaces" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/sub with space/a.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](</sub with space/$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{
            .{
                .label = "a.md",
                .insert_text = "a.md",
                .insert_start = .{ .line = 0, .character = 20 },
            },
        },
    );
}

test "Should support header completions on angle bracket path with spaces" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/file with space.md", .text = "# a B c" },
    };
    {
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{"[text](<file with space.md#$$CURSOR$$"},
            &documents,
            .{},
            .{},
            &.{
                .{ .label = "#a-b-c" },
            },
        );
    }
    {
        // Make sure no completions returned if file doesn't exist.
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{"[text](<file with space/other.md#$$CURSOR$$"},
            &documents,
            .{},
            .{},
            &.{},
        );
    }
}

test "Should not escape spaces in path names that use angle brackets" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/sub/file with space.md", .text = "" },
    };
    {
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{"[](<./sub/$$CURSOR$$"},
            &documents,
            .{},
            .{},
            &.{
                .{
                    .label = "file with space.md",
                    .insert_text = "file with space.md",
                    .insert_start = .{ .line = 0, .character = 10 },
                },
            },
        );
    }
    {
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{"[](<./sub/$$CURSOR$$>"},
            &documents,
            .{},
            .{},
            &.{
                .{
                    .label = "file with space.md",
                    .insert_text = "file with space.md",
                    .insert_start = .{ .line = 0, .character = 10 },
                },
            },
        );
    }
}

test "Should complete paths for path with encoded spaces" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/file with space.md", .text = "" },
        .{ .uri = "file:///workspace/sub with space/file.md", .text = "" },
    };
    {
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{"[](./file%20$$CURSOR$$)"},
            &documents,
            .{},
            .{},
            &.{
                .{ .label = "a.md", .insert_text = "a.md", .insert_start = .{ .line = 0, .character = 5 } },
                .{ .label = "file with space.md", .insert_text = "file%20with%20space.md", .insert_start = .{ .line = 0, .character = 5 } },
                .{ .label = "sub with space/", .insert_text = "sub%20with%20space/", .insert_start = .{ .line = 0, .character = 5 } },
            },
        );
    }
    {
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{"[](./sub%20with%20space/$$CURSOR$$)"},
            &documents,
            .{},
            .{},
            &.{
                .{
                    .label = "file.md",
                    .insert_text = "file.md",
                    .insert_start = .{ .line = 0, .character = 24 },
                },
            },
        );
    }
}

test "Should complete definition path for path with encoded spaces" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
        .{ .uri = "file:///workspace/sub with space/file.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[def]: ./sub%20with%20space/$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{
            .{
                .label = "file.md",
                .insert_text = "file.md",
                .insert_start = .{ .line = 0, .character = 28 },
            },
        },
    );
}

test "Should support definition path with angle brackets" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
        .{ .uri = "file:///workspace/sub with space/file.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[def]: <./$$CURSOR$$>"},
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "a.md", .insert_text = "a.md" },
            .{ .label = "b.md", .insert_text = "b.md" },
            .{ .label = "sub with space/", .insert_text = "sub with space/" },
        },
    );
}

test "Should return completions for links with square brackets" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[x [y] z](#$$CURSOR$$", "", "# A b C" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#a-b-c" },
        },
    );
}

test "Should exclude completions for excluded paths" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/.other.md", .text = "" },
        .{ .uri = "file:///workspace/sub/file.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[def]: ./$$CURSOR$$"},
        &documents,
        .{ .exclude_paths = &.{ "**/sub/**", "**/.*" } },
        .{},
        &.{
            .{ .label = "a.md", .insert_text = "a.md" },
            .{ .label = "b.md", .insert_text = "b.md" },
        },
    );
}

test "Should allowing configuring if md file suggestions include .md file extension" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/b.md", .text = "" },
        .{ .uri = "file:///workspace/sub/foo.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](./$$CURSOR$$", "", "# A b C" },
        &documents,
        .{ .preferred_md_path_extension_style = .remove_extension },
        .{},
        &.{
            .{ .label = "a" },
            .{ .label = "b" },
            .{ .label = "sub/" },
        },
    );
}

test "Should support multibyte character paths" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/テスト1.md", .text = "" },
        .{ .uri = "file:///workspace/テスト/テスト2.md", .text = "" },
        .{ .uri = "file:///workspace/テ ス ト3.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](./$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "テ ス ト3.md", .insert_text = "テ%20ス%20ト3.md" },
            .{ .label = "テスト/" },
            .{ .label = "テスト1.md" },
        },
    );
}

test "Should escape angle brackets if in angle bracket link" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/<a>.md", .text = "" },
        .{ .uri = "file:///workspace/a<b>c.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](<./$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "<a>.md", .insert_text = "\\<a\\>.md" },
            .{ .label = "a<b>c.md", .insert_text = "a\\<b\\>c.md" },
        },
    );
}

test "Should escape mismatched parens" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/(a).md", .text = "" },
        .{ .uri = "file:///workspace/a(b.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](./$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "(a).md", .insert_text = "(a).md" },
            .{ .label = "a(b.md", .insert_text = "a\\(b.md" },
        },
    );
}

test "Should escape '%' used in file name" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a%b.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](./$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "a%b.md", .insert_text = "a%25b.md" },
        },
    );
}

// ─── Upstream `Cross file header completions` suite ─────────────────────────

test "Cross file header completions: Should return completions for headers in current doc" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](##$$CURSOR$$", "", "# A b C", "# x y Z" },
        null,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#a-b-c" },
            .{ .label = "#x-y-z" },
        },
    );
}

test "Cross file header completions: Should return completions for headers across files in workspace" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "# A b C" },
        .{ .uri = "file:///workspace/sub/b.md", .text = "# x Y z" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](##$$CURSOR$$"},
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#a-b-c", .insert_text = "a.md#a-b-c" },
            .{ .label = "#x-y-z", .insert_text = "sub/b.md#x-y-z" },
        },
    );
}

test "Cross file header completions: Should use .. to access parent folders" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "# A b C" },
        .{ .uri = "file:///workspace/sub/b.md", .text = "# x Y z" },
    };
    try expectCompletionsAt(
        "file:///workspace/sub/new.md",
        &.{"[](##$$CURSOR$$"},
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#a-b-c", .insert_text = "../a.md#a-b-c" },
            .{ .label = "#x-y-z", .insert_text = "b.md#x-y-z" },
        },
    );
}

test "Cross file header completions: Should encode spaces in folder paths" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a b.md", .text = "# A b C" },
        .{ .uri = "file:///workspace/sub space/other sub/c d.md", .text = "# x Y z" },
    };
    try expectCompletionsAt(
        "file:///workspace/other/new.md",
        &.{"[](##$$CURSOR$$"},
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#a-b-c", .insert_text = "../a%20b.md#a-b-c" },
            .{ .label = "#x-y-z", .insert_text = "../sub%20space/other%20sub/c%20d.md#x-y-z" },
        },
    );
}

test "Cross file header completions: Should not be enabled by default" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a b.md", .text = "# A b C" },
        .{ .uri = "file:///workspace/sub space/other sub/c d.md", .text = "# x Y z" },
    };
    try expectCompletionsAt(
        "file:///workspace/other/new.md",
        &.{"[](##$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{},
    );
}

test "Cross file header completions: Should not return completions on single hash if configured to only trigger on double hash" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/other/new.md", .text = "# header\n\n[](#$$CURSOR$$" },
        .{ .uri = "file:///workspace/a b.md", .text = "# A b C" },
        .{ .uri = "file:///workspace/sub space/other sub/c d.md", .text = "# x Y z" },
    };
    try expectCompletionsAt(
        "file:///workspace/other/new.md",
        &.{ "# header", "", "[](#$$CURSOR$$" },
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#header" },
        },
    );
}

test "Cross file header completions: Should return completions on single hash if configured to" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/other/new.md", .text = "# header\n\n[](#$$CURSOR$$" },
        .{ .uri = "file:///workspace/a.md", .text = "# A b C" },
        .{ .uri = "file:///workspace/sub/c.md", .text = "# x Y z" },
    };
    try expectCompletionsAt(
        "file:///workspace/other/new.md",
        &.{ "# header", "", "[](#$$CURSOR$$" },
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_single_or_double_hash },
        &.{
            .{ .label = "#header" },
            .{ .label = "#a-b-c", .insert_text = "../a.md#a-b-c" },
            .{ .label = "#x-y-z", .insert_text = "../sub/c.md#x-y-z" },
        },
    );
}

test "Cross file header completions: Should work in link definitions" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "# A b C" },
        .{ .uri = "file:///workspace/sub/b.md", .text = "# x Y z" },
    };
    try expectCompletionsAt(
        "file:///workspace/sub/new.md",
        &.{"[ref]: ##$$CURSOR$$"},
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#a-b-c", .insert_text = "../a.md#a-b-c" },
            .{ .label = "#x-y-z", .insert_text = "b.md#x-y-z" },
        },
    );
}

test "Cross file header completions: Should skip encoding for angle bracket paths" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a b.md", .text = "# A b C" },
        .{ .uri = "file:///workspace/sub space/other sub/c d.md", .text = "# x Y z" },
    };
    try expectCompletionsAt(
        "file:///workspace/other/new.md",
        &.{"[text](<##$$CURSOR$$"},
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#a-b-c", .insert_text = "../a b.md#a-b-c" },
            .{ .label = "#x-y-z", .insert_text = "../sub space/other sub/c d.md#x-y-z" },
        },
    );
}

test "Cross file header completions: Should allowing configuring if md file suggestions include .md file extension" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "# A b C" },
        .{ .uri = "file:///workspace/sub/b.md", .text = "# x Y z" },
    };
    try expectCompletionsAt(
        "file:///workspace/sub/new.md",
        &.{"[](##$$CURSOR$$"},
        &documents,
        .{ .preferred_md_path_extension_style = .remove_extension },
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#a-b-c", .insert_text = "../a#a-b-c" },
            .{ .label = "#x-y-z", .insert_text = "b#x-y-z" },
        },
    );
}

test "Cross file header completions: Should support multibyte character paths" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/テ ス ト.md", .text = "# Header" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](##$$CURSOR$$"},
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#header", .insert_text = "テ%20ス%20ト.md#header" },
        },
    );
}

test "Cross file header completions: Should escape '%' used in file name" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a%b.md", .text = "# Header" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](##$$CURSOR$$"},
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#header", .insert_text = "a%25b.md#header" },
        },
    );
}

test "Cross file header completions: Should include html id completions for current doc in workspace header mode" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/new.md", .text = "# My Header\n\n<div id=\"html-target\"></div>\n\n[](##$$CURSOR$$" },
        .{ .uri = "file:///workspace/other.md", .text = "# Other Header" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "# My Header", "", "<div id=\"html-target\"></div>", "", "[](##$$CURSOR$$" },
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{
            .{ .label = "#my-header" },
            .{ .label = "#html-target" },
            .{ .label = "#other-header", .insert_text = "other.md#other-header" },
        },
    );
}

// ─── Upstream `Html attribute path completions` suite ───────────────────────

test "Html attribute path completions: Should return completions for headers in current doc" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "# a B c", "", "<img src=\"$$CURSOR$$" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#a-b-c" },
            .{ .label = "new.md" },
        },
    );
}

test "Html attribute path completions: Should not return completions on unknown tags or attributes" {
    {
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{ "# a B c", "", "<img source=\"$$CURSOR$$" },
            null,
            .{},
            .{},
            &.{},
        );
    }
    {
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{ "# a B c", "", "<image src=\"$$CURSOR$$" },
            null,
            .{},
            .{},
            &.{},
        );
    }
}

test "Html attribute path completions: Should not return completions for links with scheme" {
    {
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{ "# a B c", "", "<img src=\"http://$$CURSOR$$" },
            null,
            .{},
            .{},
            &.{},
        );
    }
    {
        try expectCompletionsAt(
            "file:///workspace/new.md",
            &.{ "# a B c", "", "<img src=\"mailto:$$CURSOR$$" },
            null,
            .{},
            .{},
            &.{},
        );
    }
}

test "Html attribute path completions: Should return completions when other attributes are present" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"<img style=\"color: red\" src=\"$$CURSOR$$\" height=\"10px\">"},
        null,
        .{},
        .{},
        &.{
            .{ .label = "new.md" },
        },
    );
}

test "Html attribute path completions: Should return completions for inline html" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"some text <img src=\"./$$CURSOR$$\"> more text"},
        null,
        .{},
        .{},
        &.{
            .{ .label = "new.md" },
        },
    );
}

test "Html attribute path completions: Should escape quotes in html" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/double qu\"ot\"e.md", .text = "" },
        .{ .uri = "file:///workspace/single qu'ot'e.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"some text <img src=\"./$$CURSOR$$\"> more text"},
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "double qu\"ot\"e.md", .insert_text = "double qu&quot;ot&quot;e.md" },
            .{ .label = "single qu'ot'e.md", .insert_text = "single qu&apos;ot&apos;e.md" },
        },
    );
}

// ─── Upstream `HTML id anchor completions` suite ────────────────────────────

test "HTML id anchor completions: Should return completions for html id attributes in current doc" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](#$$CURSOR$$", "", "# A b C", "", "<div id=\"my-section\"></div>" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#a-b-c" },
            .{ .label = "#my-section" },
        },
    );
}

test "HTML id anchor completions: Should return completions for html id with single quotes" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](#$$CURSOR$$", "", "<span id='custom-id'></span>" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#custom-id" },
        },
    );
}

test "HTML id anchor completions: Should not return html id completions from inside code blocks" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](#$$CURSOR$$", "", "```html", "<div id=\"code-id\"></div>", "```" },
        null,
        .{},
        .{},
        &.{},
    );
}

test "HTML id anchor completions: Should not return html id completions from inside inline code" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](#$$CURSOR$$", "", "`<div id=\"inline-id\"></div>`" },
        null,
        .{},
        .{},
        &.{},
    );
}

test "HTML id anchor completions: Should return html id alongside headers" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{
            "[](#$$CURSOR$$",
            "",
            "# Header One",
            "",
            "<div id=\"html-anchor\"></div>",
            "",
            "# Header Two",
        },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#header-one" },
            .{ .label = "#header-two" },
            .{ .label = "#html-anchor" },
        },
    );
}

test "HTML id anchor completions: Should not duplicate html id that matches a header slug" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[](#$$CURSOR$$", "", "# My Header", "", "<div id=\"my-header\"></div>" },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#my-header" },
        },
    );
}

test "HTML id anchor completions: Should return html ids from various tag types" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{
            "[](#$$CURSOR$$",
            "",
            "<section id=\"sec-1\"></section>",
            "<a id=\"anchor-1\"></a>",
        },
        null,
        .{},
        .{},
        &.{
            .{ .label = "#anchor-1" },
            .{ .label = "#sec-1" },
        },
    );
}

test "HTML id anchor completions: Should not return html id completions for links to other files" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/other.md", .text = "# Other Header\n<div id=\"other-id\"></div>" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"[](/other.md#$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "#other-header" },
        },
    );
}

// ─── Upstream `Image link completions` suite ────────────────────────────────

test "Image link completions: Should not return header suggestions for image link with anchor" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "![img](#$$CURSOR$$", "", "# Some Header" },
        null,
        .{},
        .{},
        &.{},
    );
}

test "Image link completions: Should not return header suggestions for image link to other file anchor" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/other.md", .text = "# Other Header" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"![img](other.md#$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{},
    );
}

test "Image link completions: Should not return workspace header suggestions for image link" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/other.md", .text = "# Other Header" },
    };
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{"![img](##$$CURSOR$$"},
        &documents,
        .{},
        .{ .include_workspace_header_completions = .on_double_hash },
        &.{},
    );
}

test "Image link completions: Should return path suggestions for image link" {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/img.png", .text = "" },
        .{ .uri = "file:///workspace/other.md", .text = "" },
    };
    var list = try completionsFor(
        testing.allocator,
        "file:///workspace/new.md",
        &.{"![img](./$$CURSOR$$"},
        &documents,
        .{},
        .{},
    );
    defer list.deinit();

    try testing.expect(list.items.len > 0);
    var found_image = false;
    for (list.items) |*item| {
        if (std.mem.eql(u8, item.label, "img.png")) found_image = true;
    }
    try testing.expect(found_image);
}

test "Should not return completions when path suggestions are disabled" {
    try expectCompletionsAt(
        "file:///workspace/new.md",
        &.{ "[]($$CURSOR$$", "", "# A b C" },
        null,
        .{},
        .{ .enabled = false },
        &.{},
    );
}

test "Should resolve absolute paths against the longest containing workspace folder" {
    const roots = [_]URI{
        .{ .scheme = "file", .path = "/workspace" },
        .{ .scheme = "file", .path = "/workspace/sub" },
    };
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/sub/a.md", .text = "" },
        .{ .uri = "file:///workspace/root.md", .text = "" },
    };
    var workspace = InMemoryWorkspace{ .documents = &documents, .roots = &roots };

    const prepared = try prepareContent(testing.allocator, "[](/$$CURSOR$$");
    defer testing.allocator.free(prepared.text);
    var document = try TextDocument.init(
        testing.allocator,
        "file:///workspace/sub/new.md",
        "markdown",
        1,
        prepared.text,
    );
    defer document.deinit();

    const config = config_mod.LsConfiguration{};
    var provider = path_completions.MdPathCompletionProvider.init(
        testing.allocator,
        &config,
        workspace.interface(),
        workspace.resolver(),
    );
    var list = try provider.provideCompletionItems(&document, prepared.position, .{});
    defer list.deinit();
    sortCompletions(list.items);
    try expectCompletions(&list, &.{.{ .label = "a.md" }});
}

test "Should return path suggestions for parent folders using .." {
    const documents = [_]KnownDocument{
        .{ .uri = "file:///workspace/a.md", .text = "" },
        .{ .uri = "file:///workspace/sub/foo.md", .text = "" },
    };
    try expectCompletionsAt(
        "file:///workspace/sub/new.md",
        &.{"[](../$$CURSOR$$"},
        &documents,
        .{},
        .{},
        &.{
            .{ .label = "a.md" },
            .{ .label = "sub/" },
        },
    );
}
