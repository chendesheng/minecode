// Port of `vscode-markdown-languageservice/src/test/workspaceCache.test.ts`
// plus native invalidation cases for the create/change/delete watcher events.
//
// The native caches are synchronous and event delivery is an explicit method
// call, so the upstream "workspace.updateDocument() then await entries()" shape
// becomes "update the fixture and call the cache event method".

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const workspace_cache = @import("../workspaceCache.zig");
const workspace_mod = @import("../workspace.zig");
const OwnedTextDocument = workspace_mod.OwnedTextDocument;
const IWorkspace = workspace_mod.IWorkspace;
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;

const DocumentInfoCache = workspace_cache.DocumentInfoCache;
const WorkspaceInfoCache = workspace_cache.WorkspaceInfoCache;
const WorkspaceLinkCache = workspace_cache.WorkspaceLinkCache;
const TableOfContentsCache = workspace_cache.TableOfContentsCache;
const DocumentInfo = workspace_cache.DocumentInfo;

const Value = struct {
    allocator: Allocator,
    text: []u8,

    fn deinit(self: *Value, allocator: Allocator) void {
        _ = allocator;
        self.allocator.free(self.text);
        self.* = undefined;
    }
};

fn getValue(allocator: Allocator, _: Allocator, document: *const TextDocument, _: IWorkspace) !Value {
    return .{ .allocator = allocator, .text = try allocator.dupe(u8, document.text) };
}

fn deinitValue(allocator: Allocator, value: *Value) void {
    value.deinit(allocator);
}

const Document = struct {
    text: []u8,
};

/// Mutable native workspace fixture: documents can be created, changed and
/// deleted between cache calls, and `openMarkdownDocument` can return an
/// unsaved override for one resource to model open-document precedence.
const Workspace = struct {
    allocator: Allocator,
    folders: []const URI,
    documents: std.StringArrayHashMapUnmanaged(Document) = .empty,
    open_overrides: std.StringHashMapUnmanaged([]u8) = .empty,
    open_calls: usize = 0,

    fn init(allocator: Allocator, folders: []const URI) Workspace {
        return .{ .allocator = allocator, .folders = folders };
    }

    fn deinit(self: *Workspace) void {
        for (self.documents.values()) |document| self.allocator.free(document.text);
        const keys = self.documents.keys();
        for (keys) |key| self.allocator.free(key);
        self.documents.deinit(self.allocator);
        var override_iterator = self.open_overrides.iterator();
        while (override_iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.*);
        }
        self.open_overrides.deinit(self.allocator);
    }

    fn setDocument(self: *Workspace, uri: []const u8, text: []const u8) !void {
        const key = try self.allocator.dupe(u8, uri);
        if (self.documents.getPtr(key)) |existing| {
            self.allocator.free(key);
            self.allocator.free(existing.text);
            existing.text = try self.allocator.dupe(u8, text);
            return;
        }
        errdefer self.allocator.free(key);
        try self.documents.put(self.allocator, key, .{ .text = try self.allocator.dupe(u8, text) });
    }

    fn removeDocument(self: *Workspace, uri: []const u8) void {
        if (self.documents.fetchOrderedRemove(uri)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value.text);
        }
    }

    fn setOpenOverride(self: *Workspace, uri: []const u8, text: []const u8) !void {
        const key = try self.allocator.dupe(u8, uri);
        if (self.open_overrides.fetchRemove(key)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value);
        }
        try self.open_overrides.put(self.allocator, key, try self.allocator.dupe(u8, text));
    }

    fn interface(self: *Workspace) IWorkspace {
        return .{
            .context = self,
            .workspace_folders = self.folders,
            .open_markdown_document = openDocument,
            .get_all_markdown_documents = getAllMarkdownDocuments,
        };
    }

    fn openDocument(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?OwnedTextDocument {
        const self: *Workspace = @ptrCast(@alignCast(context));
        self.open_calls += 1;
        const key = try uri.toString(allocator);
        if (self.open_overrides.get(key)) |text| {
            return try OwnedTextDocument.init(allocator, key, "markdown", 1, text);
        }
        const document = self.documents.get(key) orelse return null;
        return try OwnedTextDocument.init(allocator, key, "markdown", 1, document.text);
    }

    fn getAllMarkdownDocuments(context: *anyopaque, allocator: Allocator) anyerror![][]u8 {
        const self: *Workspace = @ptrCast(@alignCast(context));
        const documents = try allocator.alloc([]u8, self.documents.count());
        for (self.documents.keys(), 0..) |key, index| {
            documents[index] = try allocator.dupe(u8, key);
        }
        return documents;
    }
};

fn documentInfo(uri: []const u8, text: []const u8) DocumentInfo {
    return .{ .uri = uri, .language_id = "markdown", .version = 1, .text = text };
}

test "Workspace Cache: entries return the basic value" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try uri_mod.parse(arena, "file:///workspace");
    const document_uri = "file:///workspace/doc.md";
    const contents = "# hello!";

    var workspace = Workspace.init(allocator, &.{root});
    defer workspace.deinit();
    try workspace.setDocument(document_uri, contents);

    var cache = WorkspaceInfoCache(Value).init(allocator, workspace.interface(), getValue, deinitValue);
    defer cache.deinit();

    const entries = try cache.entries(allocator);
    defer {
        for (entries) |entry| allocator.free(entry.uri);
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings(document_uri, entries[0].uri);
    try testing.expectEqualStrings(contents, entries[0].value.text);
}

test "Workspace Cache: entries update when the document changes" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try uri_mod.parse(arena, "file:///workspace");
    const document_uri = "file:///workspace/doc.md";

    var workspace = Workspace.init(allocator, &.{root});
    defer workspace.deinit();
    try workspace.setDocument(document_uri, "# hello!");

    var cache = WorkspaceInfoCache(Value).init(allocator, workspace.interface(), getValue, deinitValue);
    defer cache.deinit();

    {
        const entries = try cache.entries(allocator);
        defer {
            for (entries) |entry| allocator.free(entry.uri);
            allocator.free(entries);
        }
        try testing.expectEqual(@as(usize, 1), entries.len);
        try testing.expectEqualStrings("# hello!", entries[0].value.text);
    }

    const new_contents = "new";
    try workspace.setDocument(document_uri, new_contents);
    try cache.onDocumentChanged(documentInfo(document_uri, new_contents));

    {
        const entries = try cache.entries(allocator);
        defer {
            for (entries) |entry| allocator.free(entry.uri);
            allocator.free(entries);
        }
        try testing.expectEqual(@as(usize, 1), entries.len);
        try testing.expectEqualStrings(new_contents, entries[0].value.text);
    }
}

test "Workspace Cache: create and delete invalidate only the affected entry" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try uri_mod.parse(arena, "file:///workspace");
    const first_uri = "file:///workspace/first.md";
    const second_uri = "file:///workspace/second.md";
    const created_uri = "file:///workspace/created.md";

    var workspace = Workspace.init(allocator, &.{root});
    defer workspace.deinit();
    try workspace.setDocument(first_uri, "# First");
    try workspace.setDocument(second_uri, "# Second");

    var cache = WorkspaceInfoCache(Value).init(allocator, workspace.interface(), getValue, deinitValue);
    defer cache.deinit();

    {
        const values = try cache.values(allocator);
        defer allocator.free(values);
        try testing.expectEqual(@as(usize, 2), values.len);
    }
    const opens_before = workspace.open_calls;

    try workspace.setDocument(created_uri, "# Created");
    try cache.onResourceCreated(try uri_mod.parse(arena, created_uri));
    {
        const entries = try cache.entries(allocator);
        defer {
            for (entries) |entry| allocator.free(entry.uri);
            allocator.free(entries);
        }
        try testing.expectEqual(@as(usize, 3), entries.len);
        try testing.expectEqualStrings(created_uri, entries[2].uri);
        try testing.expectEqualStrings("# Created", entries[2].value.text);
    }
    // Only the new entry is opened; the existing values stay cached.
    try testing.expectEqual(opens_before + 1, workspace.open_calls);

    try workspace.setDocument(first_uri, "# First changed");
    try cache.onResourceChanged(try uri_mod.parse(arena, first_uri));
    {
        const entries = try cache.entries(allocator);
        defer {
            for (entries) |entry| allocator.free(entry.uri);
            allocator.free(entries);
        }
        try testing.expectEqual(@as(usize, 3), entries.len);
        try testing.expectEqualStrings("# First changed", entries[0].value.text);
        try testing.expectEqualStrings(second_uri, entries[1].uri);
    }

    workspace.removeDocument(second_uri);
    cache.onDocumentDeleted(try uri_mod.parse(arena, second_uri));
    {
        const values = try cache.values(allocator);
        defer allocator.free(values);
        try testing.expectEqual(@as(usize, 2), values.len);
    }
}

test "Workspace Cache: open document takes precedence over the disk text" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try uri_mod.parse(arena, "file:///workspace");
    const document_uri = "file:///workspace/doc.md";
    const other_uri = "file:///workspace/other.md";

    var workspace = Workspace.init(allocator, &.{root});
    defer workspace.deinit();
    try workspace.setDocument(document_uri, "# disk");
    try workspace.setDocument(other_uri, "# other");
    try workspace.setOpenOverride(document_uri, "# unsaved");

    var cache = WorkspaceInfoCache(Value).init(allocator, workspace.interface(), getValue, deinitValue);
    defer cache.deinit();

    // `getForDocs([openDoc])` uses the passed open buffer immediately.
    const values = try cache.getForDocs(allocator, &.{documentInfo(document_uri, "# unsaved")});
    defer allocator.free(values);
    try testing.expectEqual(@as(usize, 1), values.len);
    try testing.expectEqualStrings("# unsaved", values[0].text);
    try testing.expectEqual(@as(usize, 0), workspace.open_calls);

    // The cached open buffer is served without re-opening the document.
    const loaded = (try cache.get(try uri_mod.parse(arena, document_uri))).?;
    try testing.expectEqualStrings("# unsaved", loaded.text);
    try testing.expectEqual(@as(usize, 0), workspace.open_calls);

    // Another document is loaded lazily through `openMarkdownDocument`.
    const other = (try cache.get(try uri_mod.parse(arena, other_uri))).?;
    try testing.expectEqualStrings("# other", other.text);
    try testing.expectEqual(@as(usize, 1), workspace.open_calls);

    const all_values = try cache.values(allocator);
    defer allocator.free(all_values);
    try testing.expectEqual(@as(usize, 2), all_values.len);
}

test "Workspace Cache: document info cache reloads after invalidation" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try uri_mod.parse(arena, "file:///workspace");
    const document_uri = "file:///workspace/doc.md";

    var workspace = Workspace.init(allocator, &.{root});
    defer workspace.deinit();
    try workspace.setDocument(document_uri, "# one");

    var cache = DocumentInfoCache(Value).init(allocator, workspace.interface(), getValue, deinitValue);
    defer cache.deinit();
    const resource = try uri_mod.parse(arena, document_uri);

    try testing.expectEqualStrings("# one", (try cache.get(resource)).?.text);

    try workspace.setDocument(document_uri, "# two");
    cache.invalidate(resource);
    try testing.expectEqualStrings("# two", (try cache.get(resource)).?.text);

    workspace.removeDocument(document_uri);
    cache.invalidate(resource);
    try testing.expect((try cache.get(resource)) == null);
}

test "Workspace Cache: open-document change resets a document info entry" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try uri_mod.parse(arena, "file:///workspace");
    const document_uri = "file:///workspace/doc.md";

    var workspace = Workspace.init(allocator, &.{root});
    defer workspace.deinit();
    try workspace.setDocument(document_uri, "# disk");

    var cache = DocumentInfoCache(Value).init(allocator, workspace.interface(), getValue, deinitValue);
    defer cache.deinit();
    const resource = try uri_mod.parse(arena, document_uri);

    try testing.expectEqualStrings("# disk", (try cache.get(resource)).?.text);
    try cache.onDocumentChanged(documentInfo(document_uri, "# buffer"));
    try testing.expectEqualStrings("# buffer", (try cache.getForDocument(documentInfo(document_uri, "# buffer"))).text);
}

test "Workspace Cache: table of contents cache invalidates on a watched change" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try uri_mod.parse(arena, "file:///workspace");
    const document_uri = "file:///workspace/doc.md";

    var workspace = Workspace.init(allocator, &.{root});
    defer workspace.deinit();
    try workspace.setDocument(document_uri, "# Alpha\n");

    var cache = TableOfContentsCache.init(allocator, workspace.interface());
    defer cache.deinit();
    const resource = try uri_mod.parse(arena, document_uri);

    {
        var resolved = (try cache.resolve(allocator, resource)).?;
        defer resolved.toc.deinit();
        try testing.expect(resolved.toc.lookupByFragment("alpha") != null);
    }

    try workspace.setDocument(document_uri, "## Beta\n");
    cache.invalidate(resource);
    {
        var resolved = (try cache.resolve(allocator, resource)).?;
        defer resolved.toc.deinit();
        try testing.expect(resolved.toc.lookupByFragment("alpha") == null);
        try testing.expect(resolved.toc.lookupByFragment("beta") != null);
    }
}

test "Workspace Cache: link cache serves the open document text" {
    const allocator = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try uri_mod.parse(arena, "file:///workspace");
    const document_uri = "file:///workspace/doc.md";

    var workspace = Workspace.init(allocator, &.{root});
    defer workspace.deinit();
    try workspace.setDocument(document_uri, "[disk](./target.md)");
    try workspace.setOpenOverride(document_uri, "[buffer](./target.md)");

    const config = @import("../config.zig").LsConfiguration{};
    var cache = WorkspaceLinkCache.init(allocator, &config, workspace.interface());
    defer cache.deinit();

    var open_document = try OwnedTextDocument.init(allocator, document_uri, "markdown", 2, "[buffer](./target.md)");
    defer open_document.deinit();
    const cached = try cache.getForDocument(&open_document.document);
    try testing.expectEqualStrings("[buffer](./target.md)", cached.document.text);
    try testing.expectEqual(@as(usize, 1), cached.links.links.len);

    const entries = try cache.entries(allocator);
    defer {
        for (entries) |entry| entry.uri.deinit(allocator);
        allocator.free(entries);
    }
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings("[buffer](./target.md)", entries[0].cached.document.text);
}
