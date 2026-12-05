// Shared in-memory workspace for the native Markdown language service tests.
// Port of `vscode-markdown-languageservice/src/test/inMemoryWorkspace.ts`
// adapted to the synchronous native `IWorkspace`:
// - documents are read through `openMarkdownDocument` and duplicated into the
//   caller's arena by `OwnedTextDocument.init`;
// - `stat` derives directories from known document/additional-file paths,
//   like upstream `InMemoryWorkspace.stat`;
// - `readDirectory` groups the known paths below a resource into first path
//   segments, like upstream's `Map<string, FileStat>`;
// - `resolveToc` is the `tableOfContents.Resolver` used by cross-file
//   features and includes HTML ids, mirroring upstream
//   `get(..., { includeHtmlIds: true })`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const parser_adapter = @import("../../../parserAdapter.zig");
const text_document = @import("../types/textDocument.zig");
const OwnedTextDocument = @import("../workspace.zig").OwnedTextDocument;
const FileStat = @import("../workspace.zig").FileStat;
const DirectoryEntry = @import("../workspace.zig").DirectoryEntry;
const IWorkspace = @import("../workspace.zig").IWorkspace;
const toc_mod = @import("../tableOfContents.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;

pub const workspace_root = "file:///workspace";

pub const InMemoryDocument = struct {
    uri: []const u8,
    text: []const u8,
};

pub const InMemoryWorkspace = struct {
    documents: []const InMemoryDocument,
    additional_files: []const []const u8 = &.{},
    roots: []const URI,

    pub fn interface(self: *InMemoryWorkspace) IWorkspace {
        return .{
            .context = self,
            .workspace_folders = self.roots,
            .open_markdown_document = openDocument,
            .stat = statResource,
            .read_directory = readDirectory,
        };
    }

    pub fn resolveToc(
        context: *anyopaque,
        allocator: Allocator,
        uri: URI,
    ) anyerror!?toc_mod.Resolved {
        const self: *InMemoryWorkspace = @ptrCast(@alignCast(context));
        const found = (try findDocument(self, allocator, uri)) orelse return null;
        var document = try OwnedTextDocument.init(allocator, found.uri, "markdown", 1, found.text);
        var parsed = try parser_adapter.parse(allocator, &document.document);
        const toc = try toc_mod.createWithOptions(allocator, parsed.tokens, &document.document, .{
            .include_html_ids = true,
            .no_link_ranges = &parsed.no_link_ranges,
        });
        return .{ .toc = toc };
    }

    pub fn documentsOf(self: *const InMemoryWorkspace) []const InMemoryDocument {
        return self.documents;
    }

    fn findDocument(self: *const InMemoryWorkspace, allocator: Allocator, uri: URI) !?InMemoryDocument {
        for (self.documents) |document| {
            const document_uri = try uri_mod.parse(allocator, document.uri);
            if (URI.equals(document_uri, uri)) return document;
        }
        return null;
    }

    fn findAdditional(self: *const InMemoryWorkspace, allocator: Allocator, uri: URI) !bool {
        for (self.additional_files) |file| {
            const file_uri = try uri_mod.parse(allocator, file);
            if (URI.equals(file_uri, uri)) return true;
        }
        return false;
    }

    fn openDocument(
        context: *anyopaque,
        allocator: Allocator,
        uri: URI,
    ) anyerror!?OwnedTextDocument {
        const self: *InMemoryWorkspace = @ptrCast(@alignCast(context));
        const found = (try findDocument(self, allocator, uri)) orelse return null;
        return try OwnedTextDocument.init(allocator, found.uri, "markdown", 1, found.text);
    }

    fn statResource(
        context: *anyopaque,
        allocator: Allocator,
        uri: URI,
    ) anyerror!?FileStat {
        const self: *InMemoryWorkspace = @ptrCast(@alignCast(context));
        if (try findDocument(self, allocator, uri) != null) return .{ .is_directory = false };
        if (try findAdditional(self, allocator, uri)) return .{ .is_directory = false };

        for (self.documents) |document| {
            const document_uri = try uri_mod.parse(allocator, document.uri);
            if (!URI.equals(document_uri, uri) and uri_mod.isParentDir(allocator, uri, document_uri)) {
                return .{ .is_directory = true };
            }
        }
        for (self.additional_files) |file| {
            const file_uri = try uri_mod.parse(allocator, file);
            if (!URI.equals(file_uri, uri) and uri_mod.isParentDir(allocator, uri, file_uri)) {
                return .{ .is_directory = true };
            }
        }
        return null;
    }

    fn readDirectory(
        context: *anyopaque,
        allocator: Allocator,
        uri: URI,
    ) anyerror![]DirectoryEntry {
        const self: *InMemoryWorkspace = @ptrCast(@alignCast(context));
        var names: std.StringArrayHashMapUnmanaged(bool) = .empty;
        const prefix = if (std.mem.endsWith(u8, uri.path, "/"))
            uri.path
        else
            try std.fmt.allocPrint(allocator, "{s}/", .{uri.path});

        for (self.documents) |document| {
            const document_uri = try uri_mod.parse(allocator, document.uri);
            try addDirectoryName(allocator, &names, prefix, document_uri.path);
        }
        for (self.additional_files) |file| {
            const file_uri = try uri_mod.parse(allocator, file);
            try addDirectoryName(allocator, &names, prefix, file_uri.path);
        }

        const entries = try allocator.alloc(DirectoryEntry, names.count());
        const keys = names.keys();
        const values = names.values();
        for (keys, values, 0..) |name, is_directory, index| {
            entries[index] = .{ .name = name, .stat = .{ .is_directory = is_directory } };
        }
        return entries;
    }

    fn addDirectoryName(
        allocator: Allocator,
        names: *std.StringArrayHashMapUnmanaged(bool),
        prefix: []const u8,
        path: []const u8,
    ) !void {
        if (!std.mem.startsWith(u8, path, prefix)) return;
        const rest = path[prefix.len..];
        if (rest.len == 0) return;
        const slash = std.mem.indexOfScalar(u8, rest, '/');
        const name = if (slash) |index| rest[0..index] else rest;
        const entry = try names.getOrPut(allocator, name);
        entry.value_ptr.* = slash != null;
    }
};

pub fn workspacePath(allocator: Allocator, segments: []const []const u8) !URI {
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(allocator, workspace_root);
    for (segments) |segment| {
        try text.append(allocator, '/');
        try text.appendSlice(allocator, segment);
    }
    return uri_mod.parse(allocator, text.items);
}

pub fn joinLines(allocator: Allocator, lines: []const []const u8) ![]const u8 {
    return std.mem.join(allocator, "\n", lines);
}

pub fn assertRangeEqual(expected: Range, actual: Range) !void {
    try std.testing.expectEqual(expected.start.line, actual.start.line);
    try std.testing.expectEqual(expected.start.character, actual.start.character);
    try std.testing.expectEqual(expected.end.line, actual.end.line);
    try std.testing.expectEqual(expected.end.character, actual.end.character);
}
