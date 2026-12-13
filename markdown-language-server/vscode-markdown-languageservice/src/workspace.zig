// Port of `vscode-markdown-languageservice/src/workspace.ts`.
//
// Native adaptation: workspace I/O is synchronous and owned by the worker's
// request fiber. `OwnedTextDocument` carries the text allocation together with
// the borrowed `TextDocument` view so callers can free both together. The
// observing workspace contract is native: the Markdown diagnostics manager
// supplies the stat-result sink for `statLinkToMarkdownFileWithCache`, and the
// language server forwards filesystem create/delete events instead of
// exposing `IWorkspaceWithWatching.watchFile`.

const std = @import("std");
const support_sort = @import("language_support").sort;
const Allocator = std.mem.Allocator;
const config_mod = @import("config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const text_document = @import("types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const uri_mod = @import("util/uri.zig");
const URI = uri_mod.URI;
const path_util = @import("util/path.zig");

pub const OwnedTextDocument = struct {
    allocator: Allocator,
    text: []u8,
    document: TextDocument,
    owned_uri: ?[]const u8 = null,

    pub fn init(allocator: Allocator, uri: []const u8, language_id: []const u8, version: i64, text: []const u8) !OwnedTextDocument {
        const owned = try allocator.dupe(u8, text);
        errdefer allocator.free(owned);
        const document = try TextDocument.init(allocator, uri, language_id, version, owned);
        return .{ .allocator = allocator, .text = owned, .document = document };
    }

    pub fn initOwned(allocator: Allocator, uri: []const u8, language_id: []const u8, version: i64, text: []u8) !OwnedTextDocument {
        const document = try TextDocument.init(allocator, uri, language_id, version, text);
        return .{ .allocator = allocator, .text = text, .document = document };
    }

    pub fn initOwnedUri(allocator: Allocator, uri: []const u8, language_id: []const u8, version: i64, text: []u8) !OwnedTextDocument {
        const document = try TextDocument.init(allocator, uri, language_id, version, text);
        return .{ .allocator = allocator, .text = text, .document = document, .owned_uri = uri };
    }

    pub fn deinit(self: *OwnedTextDocument) void {
        self.document.deinit();
        if (self.owned_uri) |uri| self.allocator.free(uri);
        self.allocator.free(self.text);
        self.* = undefined;
    }
};

pub const FileStat = struct {
    is_directory: bool,
};

pub const DirectoryEntry = struct {
    name: []const u8,
    stat: FileStat,
};

pub const ContainingDocumentContext = struct {
    uri: URI,
    children: []const URI,
};

/// Synchronous workspace abstraction injected into the language service.
pub const IWorkspace = struct {
    context: *anyopaque = undefined,
    workspace_folders: []const URI = &.{},
    open_markdown_document: ?*const fn (*anyopaque, Allocator, URI) anyerror!?OwnedTextDocument = null,
    stat: ?*const fn (*anyopaque, Allocator, URI) anyerror!?FileStat = null,
    read_directory: ?*const fn (*anyopaque, Allocator, URI) anyerror![]DirectoryEntry = null,
    get_containing_document: ?*const fn (*anyopaque, URI) ?ContainingDocumentContext = null,
    /// Native `getAllMarkdownDocuments`: returns the identities of every
    /// Markdown resource in the workspace. Upstream returns
    /// `Iterable<ITextDocument>`; returning resource identities keeps
    /// enumeration lazy so documents are only opened when their cached value
    /// is first requested. The returned strings and slice are owned by the
    /// caller. When the callback is absent, `getAllMarkdownDocuments` walks the
    /// workspace folders through `readDirectory` with the default
    /// configuration.
    get_all_markdown_documents: ?*const fn (*anyopaque, Allocator) anyerror![][]u8 = null,
    has_markdown_document: ?*const fn (*anyopaque, Allocator, URI) anyerror!bool = null,

    pub fn open(self: IWorkspace, allocator: Allocator, uri: URI) !?OwnedTextDocument {
        const callback = self.open_markdown_document orelse return null;
        return callback(self.context, allocator, uri);
    }

    pub fn statResource(self: IWorkspace, allocator: Allocator, uri: URI) !?FileStat {
        const callback = self.stat orelse return null;
        return callback(self.context, allocator, uri);
    }

    pub fn readDirectory(self: IWorkspace, allocator: Allocator, uri: URI) ![]DirectoryEntry {
        const callback = self.read_directory orelse return &.{};
        return callback(self.context, allocator, uri);
    }

    pub fn containingDocument(self: IWorkspace, uri: URI) ?ContainingDocumentContext {
        const callback = self.get_containing_document orelse return null;
        return callback(self.context, uri);
    }

    /// Port of `IWorkspace.getAllMarkdownDocuments`. The fallback walk is the
    /// native adapter for workspaces that do not provide the callback.
    pub fn getAllMarkdownDocuments(self: IWorkspace, allocator: Allocator) ![][]u8 {
        if (self.get_all_markdown_documents) |callback| {
            return callback(self.context, allocator);
        }
        const default_config = config_mod.LsConfiguration{};
        return collectMarkdownDocuments(self, allocator, &default_config);
    }

    pub fn hasMarkdownDocument(self: IWorkspace, allocator: Allocator, uri: URI) !bool {
        if (self.has_markdown_document) |callback| {
            return callback(self.context, allocator, uri);
        }
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        var opened = (try self.open(arena_state.allocator(), uri)) orelse return false;
        opened.deinit();
        return true;
    }
};

pub fn deinitDocumentList(allocator: Allocator, documents: [][]u8) void {
    for (documents) |document| allocator.free(document);
    allocator.free(documents);
}

/// `getAllMarkdownDocuments` fallback: recursively enumerate the workspace
/// folders, skipping dot entries and configuration exclusions. Directory
/// listings and synthetic child URIs live in a scratch arena so implementations
/// that allocate per-listing entries do not need a matching free.
pub fn collectMarkdownDocuments(
    workspace: IWorkspace,
    allocator: Allocator,
    config: *const config_mod.LsConfiguration,
) ![][]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const scratch = arena_state.allocator();

    var result: std.ArrayListUnmanaged([]u8) = .empty;
    errdefer {
        for (result.items) |document| allocator.free(document);
        result.deinit(allocator);
    }

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(scratch);
    const exclude_matcher = config_mod.ExcludeMatcher.init(scratch, config);

    for (workspace.workspace_folders) |folder| {
        try collectDirectoryMarkdownDocuments(workspace, allocator, scratch, config, &exclude_matcher, folder, 0, &seen, &result);
    }
    return result.toOwnedSlice(allocator);
}

fn collectDirectoryMarkdownDocuments(
    workspace: IWorkspace,
    allocator: Allocator,
    scratch: Allocator,
    config: *const config_mod.LsConfiguration,
    exclude_matcher: *const config_mod.ExcludeMatcher,
    directory: URI,
    depth: usize,
    seen: *std.StringHashMapUnmanaged(void),
    result: *std.ArrayListUnmanaged([]u8),
) !void {
    // Same recursion guard as the upstream recursive workspace scan.
    if (depth > 32) return;
    const entries = workspace.readDirectory(scratch, directory) catch return;
    support_sort.stable(DirectoryEntry, entries, {}, directoryEntryLessThan);
    for (entries) |entry| {
        if (entry.name.len == 0) continue;
        const child = uri_mod.joinPath(scratch, directory, entry.name) catch continue;
        if (exclude_matcher.isExcluded(child)) continue;
        if (entry.stat.is_directory) {
            try collectDirectoryMarkdownDocuments(workspace, allocator, scratch, config, exclude_matcher, child, depth + 1, seen, result);
            continue;
        }
        if (!path_util.looksLikeMarkdownFilePath(config, entry.name)) continue;

        const key = child.resourceKey(scratch) catch continue;
        const got = try seen.getOrPut(scratch, key);
        if (got.found_existing) continue;
        const uri_copy: []u8 = @constCast(try child.toString(allocator));
        errdefer allocator.free(uri_copy);
        try result.append(allocator, uri_copy);
    }
}

fn directoryEntryLessThan(_: void, left: DirectoryEntry, right: DirectoryEntry) bool {
    return std.mem.lessThan(u8, left.name, right.name);
}

pub const empty_workspace: IWorkspace = .{};

pub fn getWorkspaceFolder(arena: Allocator, workspace: IWorkspace, doc_uri: URI) ?URI {
    if (workspace.workspace_folders.len == 0) return null;
    var best: ?URI = null;
    for (workspace.workspace_folders) |folder| {
        if (!std.ascii.eqlIgnoreCase(folder.scheme, doc_uri.scheme)) continue;
        if (!uri_mod.authoritiesEql(folder.authority, doc_uri.authority)) continue;
        var prefix = folder.path;
        while (prefix.len > 1 and (prefix[prefix.len - 1] == '/' or prefix[prefix.len - 1] == '\\')) {
            prefix = prefix[0 .. prefix.len - 1];
        }
        const candidate = doc_uri.path;
        const matches = if (std.mem.eql(u8, prefix, "/"))
            candidate.len > 0 and candidate[0] == '/'
        else
            candidate.len >= prefix.len and
                uri_mod.pathsEql(candidate[0..prefix.len], prefix) and
                (candidate.len == prefix.len or candidate[prefix.len] == '/' or candidate[prefix.len] == '\\');
        if (matches) {
            if (best == null or prefix.len > best.?.path.len) best = folder;
        }
    }
    _ = arena;
    return best orelse workspace.workspace_folders[0];
}

pub fn openLinkToMarkdownFile(
    config: *const LsConfiguration,
    workspace: IWorkspace,
    allocator: Allocator,
    resource: URI,
) !?OwnedTextDocument {
    if (try workspace.open(allocator, resource)) |doc| return doc;
    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    if (try tryAppendMarkdownFileExtension(scratch_state.allocator(), config, resource)) |dot_md| {
        if (dot_md.path.ptr == resource.path.ptr) return null;
        return workspace.open(allocator, dot_md);
    }
    return null;
}

/// Sink for the upstream `statLinkToMarkdownFile(..., out_statCache)`
/// parameter. The Markdown diagnostics manager owns the concrete per-request
/// cache; `workspace.zig` only needs to record every stat result (including
/// the implicit `.md` lookup) without depending on `diagnostics.zig`.
pub const StatCacheSink = struct {
    context: *anyopaque,
    record: *const fn (*anyopaque, Allocator, URI, bool) anyerror!void,

    pub fn set(self: StatCacheSink, allocator: Allocator, resource: URI, exists: bool) !void {
        return self.record(self.context, allocator, resource, exists);
    }
};

pub fn statLinkToMarkdownFile(
    config: *const LsConfiguration,
    workspace: IWorkspace,
    allocator: Allocator,
    link_uri: URI,
) !?URI {
    return statLinkToMarkdownFileWithCache(config, workspace, allocator, link_uri, null);
}

/// Port of upstream `statLinkToMarkdownFile` with the optional stat cache
/// output. Each successful or failed stat is recorded before it is used, so
/// callers can reuse the result for later link validation.
pub fn statLinkToMarkdownFileWithCache(
    config: *const LsConfiguration,
    workspace: IWorkspace,
    allocator: Allocator,
    link_uri: URI,
    out_stat_cache: ?StatCacheSink,
) !?URI {
    if (try statExists(workspace, allocator, link_uri, out_stat_cache)) return link_uri;
    if (try tryAppendMarkdownFileExtension(allocator, config, link_uri)) |dot_md| {
        if (dot_md.path.ptr == link_uri.path.ptr) return null;
        if (try statExists(workspace, allocator, dot_md, out_stat_cache)) return dot_md;
        allocator.free(dot_md.path);
    }
    return null;
}

fn statExists(
    workspace: IWorkspace,
    allocator: Allocator,
    resource: URI,
    out_stat_cache: ?StatCacheSink,
) !bool {
    const stat = try workspace.statResource(allocator, resource);
    const exists = stat != null;
    if (out_stat_cache) |cache| try cache.set(allocator, resource, exists);
    return exists;
}

pub fn tryAppendMarkdownFileExtension(allocator: Allocator, config: *const LsConfiguration, link_uri: URI) !?URI {
    const extension = uri_mod.extname(link_uri);
    var ext = extension;
    if (ext.len > 0 and ext[0] == '.') ext = ext[1..];
    if (config_mod.looksLikeMarkdownExtension(config, ext)) return link_uri;
    if (ext.len == 0 or !config_mod.knownLinkedToExtension(config, ext)) {
        const default_ext = if (config.markdown_file_extensions.len > 0)
            config.markdown_file_extensions[0]
        else
            config_mod.default_markdown_file_extension;
        const path = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ link_uri.path, default_ext });
        return link_uri.withPath(path);
    }
    return null;
}

const testing = @import("std").testing;

test "workspace: markdown extension appending" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const config = LsConfiguration{};
    const plain = try uri_mod.parse(arena, "file:///a/b/c");
    const appended = (try tryAppendMarkdownFileExtension(arena, &config, plain)).?;
    try testing.expectEqualStrings("/a/b/c.md", appended.path);
    const image = try uri_mod.parse(arena, "file:///a/b.png");
    try testing.expect((try tryAppendMarkdownFileExtension(arena, &config, image)) == null);
}
