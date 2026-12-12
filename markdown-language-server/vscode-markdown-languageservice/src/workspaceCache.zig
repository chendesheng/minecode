// Port of `vscode-markdown-languageservice/src/workspaceCache.ts`.
//
// Native adaptations:
// - values are computed synchronously when first requested. There is no
//   `CancellationToken`: the native server serializes document commands and
//   requests on one worker thread, and invalidation drops the entry instead of
//   cancelling an in-flight promise;
// - `MdDocumentInfoCache<T>` / `MdWorkspaceInfoCache<T>` are comptime-generic
//   over the cached value. A value provider receives an owned document copy and
//   the injected workspace; a value deinitializer releases the entry;
// - workspace events are explicit methods (`onDocumentChanged`,
//   `onDocumentCreated`, `onDocumentDeleted`, `onResourceCreated`,
//   `onResourceChanged`, `invalidate`) instead of an event emitter. The
//   language server forwards its open-document lifecycle and the workbench
//   watcher bridge forwards filesystem events;
// - each entry owns a copy of the document text plus the parse-derived value,
//   so a single entry can be released on invalidation. The previous
//   request-local `WorkspaceLinkCache` allocated every document in one arena
//   that could only be freed as a whole;
// - `getAllMarkdownDocuments` returns resource identities rather than loaded
//   documents. Workspace entries therefore start pending and open the document
//   on first value access, preserving lazy loading.
//
// `WorkspaceLinkCache` is the `createWorkspaceLinkCache` side of upstream
// `documentLinks.ts` on top of `MdWorkspaceInfoCache<CachedDocument>`.
// `TableOfContentsCache` is upstream `MdTableOfContentsProvider`, which uses
// `MdDocumentInfoCache<TableOfContents>`. Both keep the provider-facing API the
// feature algorithms already use.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config_mod = @import("config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const parser_adapter = @import("../../parserAdapter.zig");
const text_document = @import("types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const toc_mod = @import("tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const document_link = @import("types/documentLink.zig");
const MdLink = document_link.MdLink;
const document_links = @import("languageFeatures/documentLinks.zig");
const LinksInfo = document_links.LinksInfo;
const uri_mod = @import("util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;

/// The fields of a document the caches need. Upstream passes the whole
/// `ITextDocument`; the native cache copies these values so entries never
/// borrow a request arena or a caller-owned buffer.
pub const DocumentInfo = struct {
    uri: []const u8,
    language_id: []const u8,
    version: i64,
    text: []const u8,

    pub fn fromDocument(document: *const TextDocument) DocumentInfo {
        return .{
            .uri = document.uri,
            .language_id = document.language_id,
            .version = document.version,
            .text = document.text,
        };
    }
};

/// Owned document copy. All storage comes from the owning cache entry's arena,
/// so invalidating an entry releases it together with the parse-derived value.
const OwnedDocument = struct {
    allocator: Allocator,
    uri: []u8,
    language_id: []u8,
    text: []u8,
    document: TextDocument,

    fn init(allocator: Allocator, info: DocumentInfo) !*OwnedDocument {
        const self = try allocator.create(OwnedDocument);
        const uri = try allocator.dupe(u8, info.uri);
        const language_id = try allocator.dupe(u8, info.language_id);
        const text = try allocator.dupe(u8, info.text);
        self.* = .{
            .allocator = allocator,
            .uri = uri,
            .language_id = language_id,
            .text = text,
            .document = try TextDocument.init(allocator, uri, language_id, info.version, text),
        };
        return self;
    }

    fn deinit(self: *OwnedDocument) void {
        // Nested allocations are released by the entry arena; only the
        // document's own line index needs its explicit deinitializer before
        // the arena is destroyed.
        self.document.deinit();
    }
};

fn CacheEntry(comptime T: type) type {
    return struct {
        /// Stable resource identity (URI text without fragment), owned by the
        /// backing allocator and also used as the cache map key.
        resource: []u8,
        /// Per-entry arena for the document copy and the computed value. It is
        /// what makes selective invalidation possible: dropping one entry
        /// releases all of its parse/link/TOC allocations.
        arena: std.heap.ArenaAllocator,
        /// Owned document copy. Missing for a workspace entry that has not been
        /// opened yet.
        document: ?*OwnedDocument = null,
        /// Lazily computed value. Missing until first access or until the
        /// provider failed.
        value: ?T = null,
    };
}

fn EntryStore(comptime T: type) type {
    return struct {
        const Self = @This();
        const EntryT = CacheEntry(T);
        const ValueFn = *const fn (allocator: Allocator, scratch_allocator: Allocator, document: *const TextDocument, workspace: IWorkspace) anyerror!T;
        const ValueDeinitFn = *const fn (allocator: Allocator, value: *T) void;

        allocator: Allocator,
        workspace: IWorkspace,
        get_value: ValueFn,
        deinit_value: ValueDeinitFn,
        entries: std.StringHashMapUnmanaged(*EntryT) = .empty,
        order: std.ArrayListUnmanaged(*EntryT) = .empty,

        fn init(allocator: Allocator, workspace: IWorkspace, get_value: ValueFn, deinit_value: ValueDeinitFn) Self {
            return .{
                .allocator = allocator,
                .workspace = workspace,
                .get_value = get_value,
                .deinit_value = deinit_value,
            };
        }

        fn deinit(self: *Self) void {
            for (self.order.items) |entry| entryDeinit(self, entry);
            self.entries.deinit(self.allocator);
            self.order.deinit(self.allocator);
            self.* = undefined;
        }

        fn entryDeinit(self: *Self, entry: *EntryT) void {
            const arena = entry.arena.allocator();
            if (entry.value) |*value| self.deinit_value(arena, value);
            if (entry.document) |document| document.deinit();
            entry.arena.deinit();
            self.allocator.free(entry.resource);
            self.allocator.destroy(entry);
        }

        fn keyForUriText(self: *Self, text: []const u8) ![]u8 {
            const resource = try uri_mod.parse(self.allocator, text);
            defer resource.deinit(self.allocator);
            return @constCast(try resource.resourceKey(self.allocator));
        }

        fn keyForResource(self: *Self, resource: URI) ![]u8 {
            return @constCast(try resource.resourceKey(self.allocator));
        }

        /// Allocates an entry and, when `hydrate` is set, computes its value.
        /// The caller owns the returned entry until it is inserted.
        fn makeEntry(self: *Self, info: DocumentInfo, hydrate: bool) !*EntryT {
            const resource = try self.keyForUriText(info.uri);
            errdefer self.allocator.free(resource);
            const entry = try self.allocator.create(EntryT);
            errdefer self.allocator.destroy(entry);
            entry.* = .{ .resource = resource, .arena = std.heap.ArenaAllocator.init(self.allocator) };
            errdefer entry.arena.deinit();
            const arena = entry.arena.allocator();
            entry.document = try OwnedDocument.init(arena, info);
            errdefer {
                entry.document.?.deinit();
                entry.document = null;
            }
            if (hydrate) {
                entry.value = try self.get_value(arena, self.allocator, &entry.document.?.document, self.workspace);
            }
            return entry;
        }

        fn makeEntryForResource(self: *Self, resource: URI, hydrate: bool) !?*EntryT {
            var scratch_state = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch_state.deinit();
            const opened = (try self.workspace.open(scratch_state.allocator(), resource)) orelse return null;
            return try self.makeEntry(.{
                .uri = opened.document.uri,
                .language_id = opened.document.language_id,
                .version = opened.document.version,
                .text = opened.document.text,
            }, hydrate);
        }

        /// Port of the lazy `Lazy<Promise<T>>` value. Opening a pending entry
        /// happens here, on first access.
        fn valueOf(self: *Self, entry: *EntryT) !?*T {
            if (entry.value) |*value| return value;
            if (entry.document == null) {
                const resource = try uri_mod.parse(self.allocator, entry.resource);
                defer resource.deinit(self.allocator);
                var scratch_state = std.heap.ArenaAllocator.init(self.allocator);
                defer scratch_state.deinit();
                const opened = (try self.workspace.open(scratch_state.allocator(), resource)) orelse return null;
                entry.document = try OwnedDocument.init(entry.arena.allocator(), .{
                    .uri = entry.resource,
                    .language_id = opened.document.language_id,
                    .version = opened.document.version,
                    .text = opened.document.text,
                });
            }
            entry.value = try self.get_value(entry.arena.allocator(), self.allocator, &entry.document.?.document, self.workspace);
            return &entry.value.?;
        }

        fn insert(self: *Self, entry: *EntryT) !void {
            try self.order.append(self.allocator, entry);
            errdefer _ = self.order.pop();
            try self.entries.put(self.allocator, entry.resource, entry);
        }

        fn evict(self: *Self, resource: URI) void {
            const key = self.keyForResource(resource) catch return;
            defer self.allocator.free(key);
            self.evictKey(key);
        }

        fn evictKey(self: *Self, key: []const u8) void {
            const removed = self.entries.fetchRemove(key) orelse return;
            const entry = removed.value;
            for (self.order.items, 0..) |candidate, index| {
                if (candidate == entry) {
                    _ = self.order.orderedRemove(index);
                    break;
                }
            }
            self.entryDeinit(entry);
        }

        /// Drop the value/document of an entry but keep its place in the
        /// workspace order. Used for create/change events so the entry is
        /// reloaded on next access without re-enumerating the workspace.
        fn resetPending(self: *Self, entry: *EntryT) void {
            const arena = entry.arena.allocator();
            if (entry.value) |*value| self.deinit_value(arena, value);
            entry.value = null;
            if (entry.document) |document| document.deinit();
            entry.document = null;
            _ = entry.arena.reset(.retain_capacity);
        }

        /// Replace `old` with an entry built from `info`, preserving the order
        /// position like the upstream insertion-ordered `ResourceMap`.
        fn replaceEntry(self: *Self, old: *EntryT, info: DocumentInfo) !*EntryT {
            const replacement = try self.makeEntry(info, false);
            errdefer self.entryDeinit(replacement);

            const entry_ptr = self.entries.getEntry(old.resource) orelse unreachable;
            std.debug.assert(entry_ptr.value_ptr.* == old);
            entry_ptr.key_ptr.* = replacement.resource;
            entry_ptr.value_ptr.* = replacement;
            for (self.order.items, 0..) |candidate, index| {
                if (candidate == old) {
                    self.order.items[index] = replacement;
                    break;
                }
            }
            self.entryDeinit(old);
            return replacement;
        }

        fn entryMatchesInfo(existing: *const EntryT, info: DocumentInfo) bool {
            const doc = existing.document orelse return false;
            return doc.document.version == info.version and std.mem.eql(u8, doc.text, info.text);
        }

        fn entryForInfo(self: *Self, info: DocumentInfo, hydrate: bool) !*EntryT {
            const key = try self.keyForUriText(info.uri);
            defer self.allocator.free(key);
            if (self.entries.get(key)) |existing| {
                const target = if (entryMatchesInfo(existing, info))
                    existing
                else
                    try self.replaceEntry(existing, info);
                if (hydrate) _ = try self.valueOf(target);
                return target;
            }
            const entry = try self.makeEntry(info, hydrate);
            errdefer self.entryDeinit(entry);
            try self.insert(entry);
            return entry;
        }

        fn getForResource(self: *Self, resource: URI) !?*T {
            if (self.entries.count() == 0 and self.workspace.open_markdown_document == null) return null;
            const key = try self.keyForResource(resource);
            defer self.allocator.free(key);
            if (self.entries.get(key)) |entry| return try self.valueOf(entry);

            const entry = (try self.makeEntryForResource(resource, true)) orelse return null;
            if (self.entries.get(entry.resource)) |existing| {
                self.entryDeinit(entry);
                return try self.valueOf(existing);
            }
            errdefer self.entryDeinit(entry);
            try self.insert(entry);
            return (try self.valueOf(entry)) orelse null;
        }

        fn getForInfo(self: *Self, info: DocumentInfo) !*T {
            const entry = try self.entryForInfo(info, true);
            return (try self.valueOf(entry)) orelse error.DocumentUnavailable;
        }

        fn onDocumentChanged(self: *Self, info: DocumentInfo) !void {
            const key = try self.keyForUriText(info.uri);
            defer self.allocator.free(key);
            const existing = self.entries.get(key) orelse return;
            _ = try self.replaceEntry(existing, info);
        }

        fn onDocumentCreated(self: *Self, info: DocumentInfo) !void {
            const key = try self.keyForUriText(info.uri);
            defer self.allocator.free(key);
            if (self.entries.get(key)) |existing| {
                _ = try self.replaceEntry(existing, info);
            } else {
                const entry = try self.makeEntry(info, false);
                errdefer self.entryDeinit(entry);
                try self.insert(entry);
            }
        }

        fn onDocumentDeleted(self: *Self, resource: URI) void {
            self.evict(resource);
        }
    };
}

/// Port of upstream `MdDocumentInfoCache<T>`: per-resource values loaded on
/// demand and reset when the document changes.
pub fn DocumentInfoCache(comptime T: type) type {
    return struct {
        const Self = @This();
        const Store = EntryStore(T);

        store: Store,

        pub fn init(
            allocator: Allocator,
            workspace: IWorkspace,
            get_value: Store.ValueFn,
            deinit_value: Store.ValueDeinitFn,
        ) Self {
            return .{ .store = Store.init(allocator, workspace, get_value, deinit_value) };
        }

        pub fn deinit(self: *Self) void {
            self.store.deinit();
        }

        pub fn get(self: *Self, resource: URI) !?*T {
            return self.store.getForResource(resource);
        }

        pub fn getForDocument(self: *Self, document: DocumentInfo) !*T {
            return self.store.getForInfo(document);
        }

        /// Upstream public `invalidate(resource)`.
        pub fn invalidate(self: *Self, resource: URI) void {
            self.store.evict(resource);
        }

        pub fn onDocumentChanged(self: *Self, document: DocumentInfo) !void {
            try self.store.onDocumentChanged(document);
        }

        pub fn onDocumentDeleted(self: *Self, resource: URI) void {
            self.store.onDocumentDeleted(resource);
        }
    };
}

/// Port of upstream `MdWorkspaceInfoCache<T>`: a lazily populated entry per
/// Markdown document in the workspace, with create/change/delete invalidation.
pub fn WorkspaceInfoCache(comptime T: type) type {
    return struct {
        const Self = @This();
        const Store = EntryStore(T);

        store: Store,
        initialized: bool = false,

        pub const View = struct {
            /// Owned resource identity (URI text without fragment).
            uri: []u8,
            value: *T,
        };

        pub fn init(
            allocator: Allocator,
            workspace: IWorkspace,
            get_value: Store.ValueFn,
            deinit_value: Store.ValueDeinitFn,
        ) Self {
            return .{ .store = Store.init(allocator, workspace, get_value, deinit_value) };
        }

        pub fn deinit(self: *Self) void {
            self.store.deinit();
        }

        /// Port of `#ensureInit` / `#populateCache`.
        pub fn ensureInitialized(self: *Self) !void {
            if (self.initialized) return;
            const documents = try self.store.workspace.getAllMarkdownDocuments(self.store.allocator);
            defer workspace_mod.deinitDocumentList(self.store.allocator, documents);
            for (documents) |document| {
                const key = try self.store.keyForUriText(document);
                if (self.store.entries.contains(key)) {
                    self.store.allocator.free(key);
                    continue;
                }
                const entry = self.store.allocator.create(Store.EntryT) catch |err| {
                    self.store.allocator.free(key);
                    return err;
                };
                entry.* = .{ .resource = key, .arena = std.heap.ArenaAllocator.init(self.store.allocator) };
                self.store.insert(entry) catch |err| {
                    self.store.entryDeinit(entry);
                    return err;
                };
            }
            self.initialized = true;
        }

        /// Port of `values()`: every document value in workspace order.
        pub fn values(self: *Self, allocator: Allocator) ![]*T {
            try self.ensureInitialized();
            var result: std.ArrayListUnmanaged(*T) = .empty;
            errdefer result.deinit(allocator);
            for (self.store.order.items) |entry| {
                const maybe = self.store.valueOf(entry) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                const value = maybe orelse continue;
                try result.append(allocator, value);
            }
            return result.toOwnedSlice(allocator);
        }

        /// Port of `entries()`: `[resource, value]` pairs in workspace order.
        pub fn entries(self: *Self, allocator: Allocator) ![]View {
            try self.ensureInitialized();
            var result: std.ArrayListUnmanaged(View) = .empty;
            errdefer {
                for (result.items) |view| allocator.free(view.uri);
                result.deinit(allocator);
            }
            for (self.store.order.items) |entry| {
                const maybe = self.store.valueOf(entry) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                const value = maybe orelse continue;
                const uri_copy = try allocator.dupe(u8, entry.resource);
                errdefer allocator.free(uri_copy);
                try result.append(allocator, .{
                    .uri = uri_copy,
                    .value = value,
                });
            }
            return result.toOwnedSlice(allocator);
        }

        /// Port of `getForDocs(docs)`: make sure the passed (open) documents
        /// are represented, then return their values in the same order.
        pub fn getForDocs(self: *Self, allocator: Allocator, documents: []const DocumentInfo) ![]*T {
            const result = try allocator.alloc(*T, documents.len);
            errdefer allocator.free(result);
            for (documents, 0..) |document, index| {
                result[index] = try self.store.getForInfo(document);
            }
            return result;
        }

        pub fn get(self: *Self, resource: URI) !?*T {
            return self.store.getForResource(resource);
        }

        pub fn getForDocument(self: *Self, document: DocumentInfo) !*T {
            return self.store.getForInfo(document);
        }

        /// Change event for an open document: reset the cached value with the
        /// exact buffer instead of re-reading the file.
        pub fn onDocumentChanged(self: *Self, document: DocumentInfo) !void {
            try self.store.onDocumentChanged(document);
        }

        /// Create event for an open document.
        pub fn onDocumentCreated(self: *Self, document: DocumentInfo) !void {
            try self.store.onDocumentCreated(document);
        }

        pub fn onDocumentDeleted(self: *Self, resource: URI) void {
            self.store.onDocumentDeleted(resource);
        }

        /// Filesystem create: keep the entry list complete without a rescan.
        /// If a cached entry already exists before full workspace init, reset
        /// it so it reloads on next access.
        pub fn onResourceCreated(self: *Self, resource: URI) !void {
            const key = try self.store.keyForResource(resource);
            if (self.store.entries.get(key)) |entry| {
                self.store.allocator.free(key);
                self.store.resetPending(entry);
                return;
            }
            if (!self.initialized) {
                self.store.allocator.free(key);
                return;
            }
            const entry = self.store.allocator.create(Store.EntryT) catch |err| {
                self.store.allocator.free(key);
                return err;
            };
            entry.* = .{ .resource = key, .arena = std.heap.ArenaAllocator.init(self.store.allocator) };
            self.store.insert(entry) catch |err| {
                self.store.entryDeinit(entry);
                return err;
            };
        }

        /// Filesystem change: drop the value and reload on next access.
        pub fn onResourceChanged(self: *Self, resource: URI) !void {
            const key = try self.store.keyForResource(resource);
            if (self.store.entries.get(key)) |entry| {
                self.store.allocator.free(key);
                self.store.resetPending(entry);
                return;
            }
            self.store.allocator.free(key);
            if (!self.initialized) return;
            try self.onResourceCreated(resource);
        }

        pub fn invalidate(self: *Self, resource: URI) void {
            self.store.evict(resource);
        }

        pub fn invalidateAll(self: *Self) void {
            for (self.store.order.items) |entry| self.store.entryDeinit(entry);
            self.store.order.clearRetainingCapacity();
            self.store.entries.clearRetainingCapacity();
            self.initialized = false;
        }
    };
}

/// Parsed document, links and lazily created tables of contents for one
/// workspace resource. Port of the `createWorkspaceLinkCache` value.
pub const CachedDocument = struct {
    allocator: Allocator,
    document: *const TextDocument,
    parsed: parser_adapter.CompactParsed,
    links: LinksInfo,
    toc: ?TableOfContents = null,
    toc_with_html_ids: ?TableOfContents = null,

    pub fn compute(
        allocator: Allocator,
        scratch_allocator: Allocator,
        document: *const TextDocument,
        workspace: IWorkspace,
    ) !CachedDocument {
        const parsed = try parser_adapter.parseCompact(allocator, scratch_allocator, document);
        const links = try document_links.compute(allocator, document, &parsed.no_link_ranges, workspace);
        return .{
            .allocator = allocator,
            .document = document,
            .parsed = parsed,
            .links = links,
        };
    }

    pub fn deinit(self: *CachedDocument, allocator: Allocator) void {
        _ = allocator;
        if (self.toc_with_html_ids) |*toc| toc.deinit();
        if (self.toc) |*toc| toc.deinit();
        self.links.deinit();
        self.* = undefined;
    }
};

fn deinitCachedDocument(allocator: Allocator, value: *CachedDocument) void {
    value.deinit(allocator);
}

pub const Entry = struct {
    uri: URI,
    cached: *CachedDocument,
};

/// Port of the `createWorkspaceLinkCache` side of `MdWorkspaceInfoCache`:
/// document links plus the table of contents accessors the references/rename
/// providers use.
pub const WorkspaceLinkCache = struct {
    cache: WorkspaceInfoCache(CachedDocument),
    config: ?*const LsConfiguration,

    pub fn init(allocator: Allocator, config: *const LsConfiguration, workspace: IWorkspace) WorkspaceLinkCache {
        return .{
            .cache = .init(allocator, workspace, CachedDocument.compute, deinitCachedDocument),
            .config = config,
        };
    }

    pub fn deinit(self: *WorkspaceLinkCache) void {
        self.cache.deinit();
        self.* = undefined;
    }

    /// `getForDocs([document])[0]`: cache the passed document text and compute
    /// its links on first use.
    pub fn getForDocument(self: *WorkspaceLinkCache, document: *const TextDocument) !*CachedDocument {
        return self.cache.getForDocument(DocumentInfo.fromDocument(document));
    }

    /// `openMarkdownDocument` + cache entry for an arbitrary resource.
    pub fn getForResource(self: *WorkspaceLinkCache, resource: URI) !?*CachedDocument {
        return self.cache.get(resource);
    }

    pub fn getForDocs(
        self: *WorkspaceLinkCache,
        allocator: Allocator,
        documents: []const *const TextDocument,
    ) ![]*CachedDocument {
        const infos = try allocator.alloc(DocumentInfo, documents.len);
        defer allocator.free(infos);
        for (documents, 0..) |document, index| infos[index] = DocumentInfo.fromDocument(document);
        return self.cache.getForDocs(allocator, infos);
    }

    /// `values()`: workspace Markdown documents in cache insertion order.
    pub fn entries(self: *WorkspaceLinkCache, allocator: Allocator) ![]Entry {
        const views = try self.cache.entries(allocator);
        defer {
            for (views) |view| allocator.free(view.uri);
            allocator.free(views);
        }
        var result = try allocator.alloc(Entry, views.len);
        var built: usize = 0;
        errdefer {
            for (result[0..built]) |entry| entry.uri.deinit(allocator);
            allocator.free(result);
        }
        for (views, 0..) |view, index| {
            result[index] = .{
                .uri = try uri_mod.parse(allocator, view.uri),
                .cached = view.value,
            };
            built = index + 1;
        }
        return result;
    }

    /// `MdTableOfContentsProvider.getForDocument` with the upstream
    /// `includeHtmlIds` option. The table is stored in the cache entry.
    pub fn getToc(
        self: *WorkspaceLinkCache,
        document: *const TextDocument,
        include_html_ids: bool,
    ) !*const TableOfContents {
        const cached = try self.getForDocument(document);
        return self.getTocFor(cached, include_html_ids);
    }

    pub fn getTocForResource(
        self: *WorkspaceLinkCache,
        resource: URI,
        include_html_ids: bool,
    ) !?*const TableOfContents {
        const cached = (try self.getForResource(resource)) orelse return null;
        return try self.getTocFor(cached, include_html_ids);
    }

    pub fn getTocFor(
        self: *WorkspaceLinkCache,
        cached: *CachedDocument,
        include_html_ids: bool,
    ) !*const TableOfContents {
        _ = self;
        if (include_html_ids) {
            if (cached.toc_with_html_ids) |*toc| return toc;
            cached.toc_with_html_ids = try toc_mod.createWithOptions(
                cached.allocator,
                cached.parsed.tokens,
                cached.document,
                .{ .include_html_ids = true, .no_link_ranges = &cached.parsed.no_link_ranges },
            );
            return &cached.toc_with_html_ids.?;
        }
        if (cached.toc) |*toc| return toc;
        cached.toc = try toc_mod.create(
            cached.allocator,
            cached.parsed.tokens,
            cached.document,
        );
        return &cached.toc.?;
    }

    pub fn invalidateResource(self: *WorkspaceLinkCache, resource: URI) void {
        self.cache.invalidate(resource);
    }

    pub fn onDocumentChanged(self: *WorkspaceLinkCache, document: DocumentInfo) !void {
        try self.cache.onDocumentChanged(document);
    }

    pub fn onDocumentCreated(self: *WorkspaceLinkCache, document: DocumentInfo) !void {
        try self.cache.onDocumentCreated(document);
    }

    pub fn onDocumentDeleted(self: *WorkspaceLinkCache, resource: URI) void {
        self.cache.onDocumentDeleted(resource);
    }

    pub fn onResourceCreated(self: *WorkspaceLinkCache, resource: URI) !void {
        try self.cache.onResourceCreated(resource);
    }

    pub fn onResourceChanged(self: *WorkspaceLinkCache, resource: URI) !void {
        try self.cache.onResourceChanged(resource);
    }
};

pub const TableOfContentsValue = struct {
    toc: TableOfContents,

    pub fn deinit(self: *TableOfContentsValue, allocator: Allocator) void {
        _ = allocator;
        self.toc.deinit();
        self.* = undefined;
    }
};

fn computeTableOfContents(
    allocator: Allocator,
    scratch_allocator: Allocator,
    document: *const TextDocument,
    workspace: IWorkspace,
) !TableOfContentsValue {
    _ = workspace;
    var parsed = try parser_adapter.parse(scratch_allocator, document);
    defer parsed.deinit();
    const toc = try toc_mod.createWithOptions(allocator, parsed.tokens, document, .{
        .include_html_ids = true,
        .no_link_ranges = &parsed.no_link_ranges,
    });
    return .{ .toc = toc };
}

fn deinitTableOfContents(allocator: Allocator, value: *TableOfContentsValue) void {
    value.deinit(allocator);
}

/// Native port of `MdTableOfContentsProvider`. The native resolver contract
/// always includes HTML ids, so the cache has a single value shape.
pub const TableOfContentsCache = struct {
    cache: DocumentInfoCache(TableOfContentsValue),

    pub fn init(allocator: Allocator, workspace: IWorkspace) TableOfContentsCache {
        return .{ .cache = .init(allocator, workspace, computeTableOfContents, deinitTableOfContents) };
    }

    pub fn deinit(self: *TableOfContentsCache) void {
        self.cache.deinit();
        self.* = undefined;
    }

    /// Resolve a cross-file table of contents. The returned TOC borrows the
    /// cached entries; its `deinit` releases only an empty arena. Callers use
    /// it within the request, before any watcher-driven invalidation.
    pub fn resolve(self: *TableOfContentsCache, allocator: Allocator, resource: URI) !?toc_mod.Resolved {
        const value = (try self.cache.get(resource)) orelse return null;
        return .{ .toc = borrowTableOfContents(allocator, &value.toc) };
    }

    pub fn getForDocument(self: *TableOfContentsCache, document: DocumentInfo) !*const TableOfContents {
        const value = try self.cache.getForDocument(document);
        return &value.toc;
    }

    pub fn invalidate(self: *TableOfContentsCache, resource: URI) void {
        self.cache.invalidate(resource);
    }

    pub fn onDocumentChanged(self: *TableOfContentsCache, document: DocumentInfo) !void {
        try self.cache.onDocumentChanged(document);
    }

    pub fn onDocumentCreated(self: *TableOfContentsCache, document: DocumentInfo) !void {
        try self.cache.onDocumentChanged(document);
    }

    pub fn onDocumentDeleted(self: *TableOfContentsCache, resource: URI) void {
        self.cache.onDocumentDeleted(resource);
    }
};

/// Return a shallow, non-owning view of a cached table of contents. The
/// native `Resolved` value owns its TOC, so callers (definitions,
/// diagnostics) can keep calling `deinit`; the empty arena makes that a no-op
/// while the entry stays in the cache.
pub fn borrowTableOfContents(allocator: Allocator, toc: *const TableOfContents) TableOfContents {
    var copy = toc.*;
    copy.allocator = allocator;
    copy.arena = std.heap.ArenaAllocator.init(allocator);
    return copy;
}

const testing = @import("std").testing;
