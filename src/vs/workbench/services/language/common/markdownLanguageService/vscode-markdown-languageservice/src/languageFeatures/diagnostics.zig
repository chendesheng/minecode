// Port of `vscode-markdown-languageservice/src/languageFeatures/diagnostics.ts`.
//
// Native adaptations:
// - `DiagnosticComputer`, `FileLinkState` and `DiagnosticsManager` are ported.
//   The upstream manager watches linked-to files through
//   `IWorkspaceWithWatching.watchFile`, which the native workspace does not
//   expose. The native manager therefore has no OS watchers: the server's
//   existing watcher bridge calls `handleFileChanged` with the create/delete
//   state, exactly the events `FileLinkState.#startWatching` would subscribe
//   to (`ignoreChange: true`, so changed events are ignored);
// - `DiagnosticsManager.onLinkedToFileChanged` is an injectable callback
//   instead of an LSP event emitter, and the manager has no logger;
// - the stat-cached workspace adapter forwards every other workspace member
//   to the underlying workspace, like the upstream `Proxy`;
// - the document-local links and definitions are supplied by
//   `documentLinks.zig`; the active document's table of contents is built here
//   and cross-file tables of contents come from the injected
//   `tableOfContents.Resolver` (which must include HTML ids, mirroring
//   upstream `get(..., { includeHtmlIds: true })`);
// - the native `IWorkspace` has no `hasMarkdownDocument`; when a resolved
//   target does not look like a Markdown path, document presence is probed
//   through `openMarkdownDocument`, the native workspace's document lookup;
// - ignored-link patterns use the shared `glob.Expression` matcher instead of
//   `picomatch`; it preserves the upstream "any pattern matches the link"
//   rule;
// - diagnostics own an arena. `DiagnosticsResult.deinit` releases the
//   diagnostics slice, messages, related information, the computed links and
//   the per-request stat cache;
// - `ReferenceLinkMap` normalization keeps the shared trim + ASCII lowercase
//   reference normalization; `String.prototype.normalize()` is not ported;
// - positions are zero-based UTF-8 byte columns, not LSP UTF-16 columns, and
//   `l10n` is not wired so messages use the upstream English fallbacks.

const std = @import("std");
const Allocator = std.mem.Allocator;

const config_mod = @import("../config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const parser_mod = @import("../parser.zig");
const Token = parser_mod.Token;
const text_document = @import("../types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const document_link = @import("../types/documentLink.zig");
const LinkHref = document_link.LinkHref;
const MdLink = document_link.MdLink;
const MdLinkDefinition = document_link.MdLinkDefinition;
const MdLinkSource = document_link.MdLinkSource;
const LinkDefinitionSet = document_link.LinkDefinitionSet;
const normalizeReference = document_link.normalizeReference;
const position_mod = @import("../types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("../types/range.zig");
const Range = range_mod.Range;
const modifyRange = range_mod.modifyRange;
const toc_mod = @import("../tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const Resolver = toc_mod.Resolver;
const document_links = @import("documentLinks.zig");
const no_link_mod = @import("../util/noLinkRanges.zig");
const NoLinkRanges = no_link_mod.NoLinkRanges;
const path_util = @import("../util/path.zig");
const uri_mod = @import("../util/uri.zig");
const URI = uri_mod.URI;
const workspace_mod = @import("../workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const glob = @import("../../../../../../../../base/common/glob.zig");
const slugify_mod = @import("../../../../../../../../editor/common/markdown/slugify.zig");

/// The severity at which diagnostics are reported.
pub const DiagnosticLevel = enum {
    /// Don't report this diagnostic.
    ignore,
    /// Report the diagnostic at a hint level. Hints are usually shown as
    /// unused spans rather than as problems.
    hint,
    /// Report the diagnostic as a warning.
    warning,
    /// Report the diagnostic as an error.
    @"error",
};

/// LSP `DiagnosticSeverity` values. Only `error`, `warning` and `hint` are
/// produced by the Markdown validators.
pub const DiagnosticSeverity = enum(u8) {
    @"error" = 1,
    warning = 2,
    information = 3,
    hint = 4,
};

/// Error codes of Markdown diagnostics.
pub const DiagnosticCode = enum {
    /// The linked to reference does not exist.
    link_no_such_references,
    /// The linked to heading does not exist in the current file.
    link_no_such_header_in_own_file,
    /// The linked to local file does not exist.
    link_no_such_file,
    /// The linked to heading does not exist in another file.
    link_no_such_header_in_file,
    /// The link definition is not used anywhere.
    link_unused_definition,
    /// The link definition is defined more than once.
    link_duplicate_definition,

    /// Upstream `DiagnosticCode` string value.
    pub fn value(self: DiagnosticCode) []const u8 {
        return switch (self) {
            .link_no_such_references => "link.no-such-reference",
            .link_no_such_header_in_own_file => "link.no-such-header-in-own-file",
            .link_no_such_file => "link.no-such-file",
            .link_no_such_header_in_file => "link.no-such-header-in-file",
            .link_unused_definition => "link.unused-definition",
            .link_duplicate_definition => "link.duplicate-definition",
        };
    }
};

/// Subset of LSP `DiagnosticTag` used by the Markdown diagnostics.
pub const DiagnosticTags = packed struct {
    unnecessary: bool = false,
};

/// Diagnostic payloads the upstream service attaches to `data`.
///
/// Upstream also attaches the whole `MdLink`/`MdLinkDefinition` object for the
/// unused and duplicate diagnostics. Those objects live in the link provider's
/// cache; the native link set is freed with the diagnostics result, so the
/// object payloads are omitted.
pub const DiagnosticData = union(enum) {
    none,
    /// Upstream `data.hrefText` for own-file fragment diagnostics.
    href_text: []const u8,
    /// Upstream `data.ref` for missing reference diagnostics.
    reference: []const u8,
    /// Upstream `data.fsPath`/`hrefText` for missing file diagnostics.
    file: struct {
        fs_path: []const u8,
        href_text: []const u8,
    },
    /// Upstream `data.fragment`/`hrefText` for other-file fragment
    /// diagnostics.
    fragment: struct {
        fragment: []const u8,
        href_text: []const u8,
    },
};

/// Upstream `lsp.DiagnosticRelatedInformation`.
pub const RelatedInformation = struct {
    uri: []const u8,
    range: Range,
    message: []const u8,
};

/// One computed diagnostic. All slices are owned by the enclosing
/// `DiagnosticsResult` arena.
pub const Diagnostic = struct {
    code: DiagnosticCode,
    message: []const u8,
    range: Range,
    severity: DiagnosticSeverity,
    data: DiagnosticData = .none,
    tags: DiagnosticTags = .{},
    related_information: []const RelatedInformation = &.{},

    /// Upstream `diagnostic.code` string value.
    pub fn codeString(self: Diagnostic) []const u8 {
        return self.code.value();
    }
};

/// Configure how diagnostics are computed.
pub const DiagnosticOptions = struct {
    /// Diagnostic level for invalid reference links, e.g.
    /// `[text][no-such-ref]`.
    validate_references: ?DiagnosticLevel = null,

    /// Diagnostic level for fragments links to headers in the current file
    /// that don't exist, e.g. `[text](#no-such-header)`.
    validate_fragment_links: ?DiagnosticLevel = null,

    /// Diagnostic level for links to local files that don't exist, e.g.
    /// `[text](./no-such-file.png)`.
    validate_file_links: ?DiagnosticLevel = null,

    /// Diagnostic level for the fragment part of links to other local
    /// Markdown files, e.g. `[text](./file.md#no-such-header)`.
    ///
    /// `null` means "use `validate_fragment_links`", matching upstream's
    /// `undefined` fallback. `.ignore` explicitly disables the check.
    validate_markdown_file_link_fragments: ?DiagnosticLevel = null,

    /// Diagnostic level for link definitions that aren't used anywhere.
    validate_unused_link_definitions: ?DiagnosticLevel = null,

    /// Diagnostic level for duplicate link definitions.
    validate_duplicate_link_definitions: ?DiagnosticLevel = null,

    /// Globs of links that should not be validated.
    ignore_links: []const []const u8 = &.{},
};

/// Upstream test/util `defaultDiagnosticsOptions`.
pub const default_diagnostics_options: DiagnosticOptions = .{
    .validate_file_links = .warning,
    .validate_fragment_links = .warning,
    .validate_references = .warning,
    .validate_unused_link_definitions = .warning,
    .validate_duplicate_link_definitions = .warning,
};

/// Port of upstream's per-request
/// `ResourceMap<{ readonly exists: boolean }>`.
///
/// Entries are keyed by resource identity. The allocator passed to `set` also
/// owns the keys: the result arena in `DiagnosticComputer.compute`, so the map
/// is released together with the diagnostics. It records the active document's
/// implicit existence, plus every file stat the link validation performed.
pub const StatCache = struct {
    entries: std.StringArrayHashMapUnmanaged(bool) = .empty,

    pub fn count(self: *const StatCache) usize {
        return self.entries.count();
    }

    /// `ResourceMap.get`: null when the resource was never statted.
    pub fn get(self: *const StatCache, allocator: Allocator, resource: URI) !?bool {
        const key = try resource.resourceKey(allocator);
        defer allocator.free(key);
        return self.entries.get(key);
    }

    /// `ResourceMap.set` with the resource key allocated from `allocator`.
    pub fn set(self: *StatCache, allocator: Allocator, resource: URI, exists: bool) !void {
        const key = try resource.resourceKey(allocator);
        errdefer allocator.free(key);
        const entry = try self.entries.getOrPut(allocator, key);
        if (entry.found_existing) allocator.free(key);
        entry.value_ptr.* = exists;
    }

    fn record(context: *anyopaque, allocator: Allocator, resource: URI, exists: bool) anyerror!void {
        const self: *StatCache = @ptrCast(@alignCast(context));
        try self.set(allocator, resource, exists);
    }

    /// Sink passed to `workspace.statLinkToMarkdownFileWithCache`.
    pub fn sink(self: *StatCache) workspace_mod.StatCacheSink {
        return .{ .context = self, .record = record };
    }
};

/// Result of `DiagnosticComputer.compute`.
pub const DiagnosticsResult = struct {
    arena: std.heap.ArenaAllocator,
    diagnostics: []Diagnostic,
    /// The document's links, like upstream `compute().links`. Borrowed from
    /// the result arena.
    links: []const MdLink,
    /// The per-request stat cache, like upstream `compute().statCache`. Keys
    /// and values live in `arena`.
    stat_cache: StatCache = .{},

    pub fn deinit(self: *DiagnosticsResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Port of `DiagnosticComputer`.
///
/// Dependencies are injected as a narrow workspace value and a table-of-
/// contents resolver; the type owns no global state.
pub const DiagnosticComputer = struct {
    configuration: *const LsConfiguration,
    workspace: IWorkspace,
    toc_resolver: Resolver = .{},

    /// Port of `DiagnosticComputer.compute`.
    ///
    /// `tokens`/`no_link_ranges` are the parsed form of `document`; the
    /// workspace resolver parses other Markdown documents on demand.
    pub fn compute(
        self: DiagnosticComputer,
        allocator: Allocator,
        document: *const TextDocument,
        tokens: []const Token,
        no_link_ranges: *const NoLinkRanges,
        options: DiagnosticOptions,
    ) !DiagnosticsResult {
        return self.computeWithCached(allocator, document, tokens, no_link_ranges, null, null, options);
    }

    pub fn computeWithCached(
        self: DiagnosticComputer,
        allocator: Allocator,
        document: *const TextDocument,
        tokens: []const Token,
        no_link_ranges: *const NoLinkRanges,
        cached_links: ?*const document_links.LinksInfo,
        cached_toc: ?*const TableOfContents,
        options: DiagnosticOptions,
    ) !DiagnosticsResult {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        const document_uri = try uri_mod.parse(arena, document.uri);
        const computed_links = if (cached_links == null)
            try document_links.compute(arena, document, no_link_ranges, self.workspace)
        else
            null;
        const links: []const MdLink = if (cached_links) |info| info.links else computed_links.?.links;
        const definitions: *const LinkDefinitionSet = if (cached_links) |info| &info.definitions else &computed_links.?.definitions;

        var diagnostics = std.array_list.Managed(Diagnostic).init(arena);
        const ignore_expression = try glob.Expression.init(arena, options.ignore_links, .{});

        // Upstream creates the stat cache after computing the links and seeds
        // the active document as implicitly existing.
        var stat_cache = StatCache{};
        try stat_cache.set(arena, document_uri, true);

        var own_toc = OwnToc{
            .arena = arena,
            .tokens = tokens,
            .document = document,
            .no_link_ranges = no_link_ranges,
            .precomputed = cached_toc,
        };
        defer own_toc.deinit();

        // Upstream `Promise.all` order: file links, own-file fragments,
        // references, unused definitions, duplicate definitions.
        try self.validateFileLinks(
            arena,
            document_uri,
            links,
            options,
            &own_toc,
            ignore_expression,
            &stat_cache,
            &diagnostics,
        );
        try self.validateFragmentLinks(
            arena,
            document_uri,
            links,
            options,
            &own_toc,
            ignore_expression,
            &diagnostics,
        );
        try validateReferenceLinks(arena, links, definitions, options, &diagnostics);
        try validateUnusedLinkDefinitions(arena, links, options, &diagnostics);
        try validateDuplicateLinkDefinitions(arena, links, options, &diagnostics);

        return .{
            .arena = arena_state,
            .diagnostics = try diagnostics.toOwnedSlice(),
            .links = links,
            .stat_cache = stat_cache,
        };
    }

    /// Port of `#validateFileLinks`.
    fn validateFileLinks(
        self: DiagnosticComputer,
        arena: Allocator,
        document_uri: URI,
        links: []const MdLink,
        options: DiagnosticOptions,
        own_toc: *OwnToc,
        ignore_expression: glob.Expression,
        stat_cache: *StatCache,
        output: *std.array_list.Managed(Diagnostic),
    ) !void {
        const path_severity = toSeverity(options.validate_file_links) orelse return;
        const fragment_severity = toSeverity(
            options.validate_markdown_file_link_fragments orelse options.validate_fragment_links,
        );

        // Own fragment links are validated by `validateFragmentLinks`.
        var file_links = try FileLinkMap.build(arena, links);
        if (file_links.count() == 0) return;

        var iterator = file_links.entries.iterator();
        while (iterator.next()) |entry| {
            const path = entry.value_ptr.path;
            const outgoing = entry.value_ptr.outgoing.items;

            const resolved = try workspace_mod.statLinkToMarkdownFileWithCache(
                self.configuration,
                self.workspace,
                arena,
                path,
                stat_cache.sink(),
            );
            if (resolved == null) {
                const fs_path = try uri_mod.fsPath(arena, path);
                const message = try std.fmt.allocPrint(arena, "File does not exist at path: {s}", .{fs_path});
                for (outgoing) |link| {
                    if (isIgnoredLink(ignore_expression, link.source.href_path_text)) continue;
                    if (isIgnoredLink(ignore_expression, link.source.href_text)) continue;
                    try output.append(.{
                        .code = .link_no_such_file,
                        .message = message,
                        .range = link.source.href_range,
                        .severity = path_severity,
                        .data = .{ .file = .{
                            .fs_path = fs_path,
                            .href_text = try arena.dupe(u8, link.source.href_path_text),
                        } },
                    });
                }
                continue;
            }

            const resolved_uri = resolved.?;
            if (fragment_severity == null or !try self.isMarkdownPath(arena, resolved_uri)) continue;
            if (!hasFragmentLinks(outgoing)) continue;

            // The active document is validated against the table of
            // contents built from the request's tokens. This also keeps
            // file-path links to the current document working when the
            // injected resolver only covers other documents.
            if (path_util.isSameResource(resolved_uri, document_uri)) {
                const toc = try own_toc.get();
                try validateFileFragments(
                    arena,
                    toc,
                    outgoing,
                    fragment_severity.?,
                    ignore_expression,
                    output,
                );
                continue;
            }

            var resolved_toc = try self.toc_resolver.resolve(arena, resolved_uri);
            if (resolved_toc) |*value| {
                defer value.toc.deinit();
                try validateFileFragments(
                    arena,
                    &value.toc,
                    outgoing,
                    fragment_severity.?,
                    ignore_expression,
                    output,
                );
            } else {
                // Upstream still reports missing headers when the target
                // Markdown document could not be opened.
                try validateFileFragments(
                    arena,
                    null,
                    outgoing,
                    fragment_severity.?,
                    ignore_expression,
                    output,
                );
            }
        }
    }

    /// Port of `#validateFragmentLinks`.
    fn validateFragmentLinks(
        self: DiagnosticComputer,
        arena: Allocator,
        document_uri: URI,
        links: []const MdLink,
        options: DiagnosticOptions,
        own_toc: *OwnToc,
        ignore_expression: glob.Expression,
        output: *std.array_list.Managed(Diagnostic),
    ) !void {
        _ = self;
        const severity = toSeverity(options.validate_fragment_links) orelse return;
        const toc = try own_toc.get();

        for (links) |*link| {
            const internal = switch (linkHref(link)) {
                .internal => |value| value,
                else => continue,
            };
            const source = link.source();
            if (source.href_text.len == 0 or source.href_text[0] != '#') continue;
            if (!path_util.isSameResource(internal.path, document_uri)) continue;
            if (internal.fragment.len == 0) continue;
            if (try lookByLink(arena, toc, source.is_angle_bracket_link, internal.fragment)) continue;

            // Don't validate line number links.
            if (path_util.parseLocationInfoFromFragment(internal.fragment) != null) continue;

            if (isIgnoredLink(ignore_expression, source.href_text)) continue;

            const message = try std.fmt.allocPrint(arena, "No header found: '{s}'", .{internal.fragment});
            try output.append(.{
                .code = .link_no_such_header_in_own_file,
                .message = message,
                .range = source.href_range,
                .severity = severity,
                .data = .{ .href_text = try arena.dupe(u8, source.href_text) },
            });
        }
    }

    /// Port of `#isMarkdownPath`.
    fn isMarkdownPath(self: DiagnosticComputer, arena: Allocator, resolved: URI) !bool {
        if (path_util.looksLikeMarkdownUri(self.configuration, resolved)) return true;
        return self.workspace.hasMarkdownDocument(arena, resolved);
    }
};

// ─── File link state and diagnostics manager ────────────────────────────────

/// Upstream `FileLinkState` `onDidChangeLinkedToFile` payload. The resource
/// and document identities are borrowed for the duration of the callback.
pub const LinkedFileChange = struct {
    changed_resource: URI,
    /// Resource identities of the documents that link to `changed_resource`.
    linking_files: []const []const u8,
    exists: bool,
};

pub const LinkedFileChangeCallback = struct {
    context: *anyopaque,
    fire: *const fn (*anyopaque, LinkedFileChange) void,
};

/// Port of upstream `FileLinkState`.
///
/// OS watchers are replaced by `handleFileChanged`, which the server calls
/// from its watcher bridge for create/delete events. `updateLinksForDocument`
/// mirrors upstream: drop the document from every previous entry, add/update
/// entries for its current internal links, then dispose entries no document
/// references any more. `exists` is seeded from the request's stat cache, so
/// a later request can answer a link stat without touching the workspace.
pub const FileLinkState = struct {
    allocator: Allocator,
    linked_to_file: std.StringArrayHashMapUnmanaged(*LinkedFile) = .empty,
    on_did_change_linked_to_file: ?LinkedFileChangeCallback = null,

    const LinkedFile = struct {
        /// Resource identity without fragment; also the map key.
        resource: []const u8,
        /// Resource identities of the linking documents, insertion ordered.
        documents: std.StringArrayHashMapUnmanaged(void) = .empty,
        exists: bool,
    };

    pub fn init(allocator: Allocator) FileLinkState {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *FileLinkState) void {
        for (self.linked_to_file.values()) |entry| self.deinitEntry(entry);
        self.linked_to_file.deinit(self.allocator);
        self.* = undefined;
    }

    fn deinitDocuments(self: *FileLinkState, entry: *LinkedFile) void {
        for (entry.documents.keys()) |document| self.allocator.free(document);
        entry.documents.deinit(self.allocator);
    }

    fn deinitEntry(self: *FileLinkState, entry: *LinkedFile) void {
        self.deinitDocuments(entry);
        self.allocator.free(entry.resource);
        self.allocator.destroy(entry);
    }

    fn addDocument(self: *FileLinkState, entry: *LinkedFile, document: []const u8) !void {
        if (entry.documents.contains(document)) return;
        const copy = try self.allocator.dupe(u8, document);
        errdefer self.allocator.free(copy);
        try entry.documents.put(self.allocator, copy, {});
    }

    /// Port of `updateLinksForDocument`.
    pub fn updateLinksForDocument(
        self: *FileLinkState,
        document: URI,
        links: []const MdLink,
        stat_cache: *const StatCache,
    ) !void {
        const document_key = try document.resourceKey(self.allocator);
        defer self.allocator.free(document_key);

        // First decrement the reference count for the previous document state.
        for (self.linked_to_file.values()) |entry| {
            if (entry.documents.getIndex(document_key)) |index| {
                self.allocator.free(entry.documents.keys()[index]);
                entry.documents.orderedRemoveAt(index);
            }
        }

        // Then create/update entries for every actually-statted target in
        // `stat_cache` (including implicit `.md` targets resolved by
        // `statLinkToMarkdownFileWithCache`). Targets that were never statted
        // (e.g. when `validate_file_links` is disabled) are not inserted so we
        // never poison the cache with bogus `exists = false` entries. Include
        // the document itself when it contains an internal/fragment link to self.
        var has_self_link = false;
        for (links) |*link| {
            switch (linkHref(link)) {
                .internal => |value| if (path_util.isSameResource(value.path, document)) {
                    has_self_link = true;
                    break;
                },
                else => {},
            }
        }
        for (stat_cache.entries.keys(), stat_cache.entries.values()) |cached_key, exists| {
            if (!has_self_link and std.mem.eql(u8, cached_key, document_key)) continue;
            try self.trackLinkedResource(cached_key, exists, document_key);
        }

        // Finally clean up entries that no longer have any linking documents.
        var index: usize = 0;
        while (index < self.linked_to_file.count()) {
            const key = self.linked_to_file.keys()[index];
            const entry = self.linked_to_file.values()[index];
            if (entry.documents.count() == 0) {
                _ = self.linked_to_file.orderedRemove(key);
                self.deinitEntry(entry);
                continue;
            }
            index += 1;
        }
    }

    fn trackLinkedResource(self: *FileLinkState, resource_key: []const u8, exists: bool, document_key: []const u8) !void {
        if (self.linked_to_file.get(resource_key)) |entry| {
            entry.exists = exists;
            try self.addDocument(entry, document_key);
            return;
        }
        const key = try self.allocator.dupe(u8, resource_key);
        errdefer self.allocator.free(key);
        const entry = try self.allocator.create(LinkedFile);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .resource = key, .exists = exists };
        errdefer self.deinitDocuments(entry);
        try self.addDocument(entry, document_key);
        try self.linked_to_file.put(self.allocator, key, entry);
    }

    /// Port of `deleteDocument`.
    pub fn deleteDocument(self: *FileLinkState, document: URI) !void {
        const empty = StatCache{};
        try self.updateLinksForDocument(document, &.{}, &empty);
    }

    /// Port of `tryStatFileLink`: null when the resource is not tracked.
    pub fn tryStatFileLink(self: *FileLinkState, resource: URI) !?bool {
        const key = try resource.resourceKey(self.allocator);
        defer self.allocator.free(key);
        const entry = self.linked_to_file.get(key) orelse return null;
        return entry.exists;
    }

    /// Port of `#onLinkedResourceChanged`. `exists` is the new create/delete
    /// state; upstream starts watching with `ignoreChange: true`, so plain
    /// change events never reach this method.
    pub fn handleFileChanged(self: *FileLinkState, resource: URI, exists: bool) !void {
        const key = try resource.resourceKey(self.allocator);
        defer self.allocator.free(key);
        const entry = self.linked_to_file.get(key) orelse return;
        entry.exists = exists;

        const callback = self.on_did_change_linked_to_file orelse return;
        var documents: std.ArrayList([]const u8) = .empty;
        defer documents.deinit(self.allocator);
        for (entry.documents.keys()) |document| try documents.append(self.allocator, document);
        callback.fire(callback.context, .{
            .changed_resource = resource,
            .linking_files = documents.items,
            .exists = exists,
        });
    }
};

/// Port of the stat-cached `Proxy` workspace from `DiagnosticsManager`.
///
/// `stat` answers from `FileLinkState` first; every other member is forwarded
/// to the underlying workspace with its original context, matching the
/// upstream proxy that binds non-`stat` members to the target workspace.
pub const StateCachedWorkspace = struct {
    workspace: IWorkspace,
    link_state: *FileLinkState,

    pub fn interface(self: *StateCachedWorkspace) IWorkspace {
        return .{
            .context = self,
            .workspace_folders = self.workspace.workspace_folders,
            .open_markdown_document = openMarkdownDocument,
            .stat = statResource,
            .read_directory = readDirectory,
            .get_containing_document = getContainingDocument,
            .get_all_markdown_documents = getAllMarkdownDocuments,
            .has_markdown_document = hasMarkdownDocument,
        };
    }

    fn openMarkdownDocument(
        context: *anyopaque,
        allocator: Allocator,
        resource: URI,
    ) anyerror!?workspace_mod.OwnedTextDocument {
        const self: *StateCachedWorkspace = @ptrCast(@alignCast(context));
        return self.workspace.open(allocator, resource);
    }

    /// Upstream returns a synthetic non-directory file stat from the link
    /// state before asking the real workspace.
    fn statResource(
        context: *anyopaque,
        allocator: Allocator,
        resource: URI,
    ) anyerror!?workspace_mod.FileStat {
        const self: *StateCachedWorkspace = @ptrCast(@alignCast(context));
        if (try self.link_state.tryStatFileLink(resource)) |exists| {
            return if (exists) .{ .is_directory = false } else null;
        }
        return self.workspace.statResource(allocator, resource);
    }

    fn readDirectory(
        context: *anyopaque,
        allocator: Allocator,
        resource: URI,
    ) anyerror![]workspace_mod.DirectoryEntry {
        const self: *StateCachedWorkspace = @ptrCast(@alignCast(context));
        return self.workspace.readDirectory(allocator, resource);
    }

    fn getContainingDocument(
        context: *anyopaque,
        resource: URI,
    ) ?workspace_mod.ContainingDocumentContext {
        const self: *StateCachedWorkspace = @ptrCast(@alignCast(context));
        return self.workspace.containingDocument(resource);
    }

    fn getAllMarkdownDocuments(
        context: *anyopaque,
        allocator: Allocator,
    ) anyerror![][]u8 {
        const self: *StateCachedWorkspace = @ptrCast(@alignCast(context));
        return self.workspace.getAllMarkdownDocuments(allocator);
    }

    fn hasMarkdownDocument(
        context: *anyopaque,
        allocator: Allocator,
        resource: URI,
    ) anyerror!bool {
        const self: *StateCachedWorkspace = @ptrCast(@alignCast(context));
        return self.workspace.hasMarkdownDocument(allocator, resource);
    }
};

/// Upstream `DiagnosticsManager.onLinkedToFileChanged` payload.
pub const LinkedToFileChanged = struct {
    changed_resource: URI,
    /// Resource identities of the documents that link to the changed file.
    linking_resources: []const []const u8,
};

pub const LinkedToFileChangedCallback = struct {
    context: *anyopaque,
    fire: *const fn (*anyopaque, LinkedToFileChanged) void,
};

/// Port of `DiagnosticsManager`.
///
/// The manager owns the state-cached workspace and the persistent link state,
/// so repeated `computeDiagnostics` requests share stat results. It has no
/// logger and no LSP emitter; `on_linked_to_file_changed` is an injected
/// callback and file changes arrive through `handleFileChanged`.
///
/// `init` must be called on storage whose address will not change: the
/// diagnostic computer and the workspace adapter retain pointers into `self`.
pub const DiagnosticsManager = struct {
    allocator: Allocator,
    configuration: *const LsConfiguration,
    workspace: IWorkspace,
    link_state: FileLinkState,
    state_cached_workspace: StateCachedWorkspace,
    computer: DiagnosticComputer,
    on_linked_to_file_changed: ?LinkedToFileChangedCallback = null,

    pub fn init(
        self: *DiagnosticsManager,
        allocator: Allocator,
        configuration: *const LsConfiguration,
        workspace: IWorkspace,
    ) void {
        self.* = .{
            .allocator = allocator,
            .configuration = configuration,
            .workspace = workspace,
            .link_state = FileLinkState.init(allocator),
            .state_cached_workspace = undefined,
            .computer = undefined,
        };
        self.link_state.on_did_change_linked_to_file = .{ .context = self, .fire = forwardLinkedFileChange };
        self.state_cached_workspace = .{ .workspace = workspace, .link_state = &self.link_state };
        self.computer = .{
            .configuration = configuration,
            .workspace = self.state_cached_workspace.interface(),
        };
    }

    pub fn deinit(self: *DiagnosticsManager) void {
        self.link_state.deinit();
        self.* = undefined;
    }

    pub fn setTocResolver(self: *DiagnosticsManager, resolver: Resolver) void {
        self.computer.toc_resolver = resolver;
    }

    /// Port of `computeDiagnostics`. The link state is updated only after a
    /// successful computation, using the request's stat cache.
    pub fn computeDiagnostics(
        self: *DiagnosticsManager,
        allocator: Allocator,
        document: *const TextDocument,
        tokens: []const Token,
        no_link_ranges: *const NoLinkRanges,
        options: DiagnosticOptions,
    ) !DiagnosticsResult {
        return self.computeDiagnosticsWithCached(allocator, document, tokens, no_link_ranges, null, null, options);
    }

    pub fn computeDiagnosticsWithCached(
        self: *DiagnosticsManager,
        allocator: Allocator,
        document: *const TextDocument,
        tokens: []const Token,
        no_link_ranges: *const NoLinkRanges,
        cached_links: ?*const document_links.LinksInfo,
        cached_toc: ?*const TableOfContents,
        options: DiagnosticOptions,
    ) !DiagnosticsResult {
        var result = try self.computer.computeWithCached(
            allocator,
            document,
            tokens,
            no_link_ranges,
            cached_links,
            cached_toc,
            options,
        );
        errdefer result.deinit();
        const document_uri = try uri_mod.parse(allocator, document.uri);
        defer document_uri.deinit(allocator);
        try self.link_state.updateLinksForDocument(document_uri, result.links, &result.stat_cache);
        if (cached_links != null) result.links = &.{};
        return result;
    }

    /// Port of `disposeDocumentResources`.
    pub fn disposeDocumentResources(self: *DiagnosticsManager, document: URI) !void {
        try self.link_state.deleteDocument(document);
    }

    /// Native source for the upstream `watchFile` create/delete events.
    pub fn handleFileChanged(self: *DiagnosticsManager, resource: URI, exists: bool) !void {
        try self.link_state.handleFileChanged(resource, exists);
    }

    fn forwardLinkedFileChange(context: *anyopaque, change: LinkedFileChange) void {
        const self: *DiagnosticsManager = @ptrCast(@alignCast(context));
        const callback = self.on_linked_to_file_changed orelse return;
        callback.fire(callback.context, .{
            .changed_resource = change.changed_resource,
            .linking_resources = change.linking_files,
        });
    }
};

/// Port of `#validateReferenceLinks`.
fn validateReferenceLinks(
    arena: Allocator,
    links: []const MdLink,
    definitions: *const LinkDefinitionSet,
    options: DiagnosticOptions,
    output: *std.array_list.Managed(Diagnostic),
) !void {
    const severity = toSeverity(options.validate_references) orelse return;

    for (links) |*link| {
        const reference = switch (linkHref(link)) {
            .reference => |value| value,
            else => continue,
        };
        if (definitions.lookup(reference.ref) != null) continue;

        const message = try std.fmt.allocPrint(arena, "No link definition found: '{s}'", .{reference.ref});
        try output.append(.{
            .code = .link_no_such_references,
            .message = message,
            .range = link.source().href_range,
            .severity = severity,
            .data = .{ .reference = try arena.dupe(u8, reference.ref) },
        });
    }
}

/// Port of `#validateUnusedLinkDefinitions`.
fn validateUnusedLinkDefinitions(
    arena: Allocator,
    links: []const MdLink,
    options: DiagnosticOptions,
    output: *std.array_list.Managed(Diagnostic),
) !void {
    const severity = toSeverity(options.validate_unused_link_definitions) orelse return;

    var used = std.StringHashMapUnmanaged(void).empty;
    for (links) |*link| {
        switch (link.*) {
            .link => |value| switch (value.href) {
                .reference => |reference| try used.put(arena, try normalizeReference(arena, reference.ref), {}),
                else => {},
            },
            else => {},
        }
    }

    for (links) |*link| {
        const definition = switch (link.*) {
            .definition => |*value| value,
            else => continue,
        };
        if (used.contains(try normalizeReference(arena, definition.ref_text))) continue;

        try output.append(.{
            .code = .link_unused_definition,
            .message = "Link definition is unused",
            .range = definition.source.range,
            .severity = severity,
            .tags = .{ .unnecessary = true },
        });
    }
}

/// Port of `#validateDuplicateLinkDefinitions`.
fn validateDuplicateLinkDefinitions(
    arena: Allocator,
    links: []const MdLink,
    options: DiagnosticOptions,
    output: *std.array_list.Managed(Diagnostic),
) !void {
    const severity = toSeverity(options.validate_duplicate_link_definitions) orelse return;

    var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(*const MdLinkDefinition)) = .empty;
    for (links) |*link| {
        const definition = switch (link.*) {
            .definition => |*value| value,
            else => continue,
        };
        const normalized = try normalizeReference(arena, definition.ref_text);
        const entry = try groups.getOrPut(arena, normalized);
        if (!entry.found_existing) {
            entry.value_ptr.* = .empty;
        }
        try entry.value_ptr.append(arena, definition);
    }

    var iterator = groups.iterator();
    while (iterator.next()) |entry| {
        const definitions = entry.value_ptr.items;
        if (definitions.len <= 1) continue;

        for (definitions, 0..) |definition, index| {
            var related = try arena.alloc(RelatedInformation, definitions.len - 1);
            var related_index: usize = 0;
            for (definitions, 0..) |other, other_index| {
                if (other_index == index) continue;
                related[related_index] = .{
                    .uri = try other.source.resource.toString(arena),
                    .range = other.ref_range,
                    .message = "Link is also defined here",
                };
                related_index += 1;
            }

            const message = try std.fmt.allocPrint(arena, "Link definition for '{s}' already exists", .{definition.ref_text});
            try output.append(.{
                .code = .link_duplicate_definition,
                .message = message,
                .range = definition.ref_range,
                .severity = severity,
                .related_information = related,
            });
        }
    }
}

fn hasFragmentLinks(outgoing: []const OutgoingLink) bool {
    for (outgoing) |link| {
        if (link.fragment.len > 0) return true;
    }
    return false;
}

/// Upstream `validateFileLinks` fragment branch.
fn validateFileFragments(
    arena: Allocator,
    toc: ?*const TableOfContents,
    outgoing: []const OutgoingLink,
    severity: DiagnosticSeverity,
    ignore_expression: glob.Expression,
    output: *std.array_list.Managed(Diagnostic),
) !void {
    for (outgoing) |link| {
        if (link.fragment.len == 0) continue;

        // Don't validate line number links.
        if (path_util.parseLocationInfoFromFragment(link.fragment) != null) continue;

        const found = if (toc) |table|
            try lookByLink(arena, table, link.source.is_angle_bracket_link, link.fragment)
        else
            false;
        if (found) continue;

        if (isIgnoredLink(ignore_expression, link.source.href_path_text)) continue;
        if (isIgnoredLink(ignore_expression, link.source.href_text)) continue;

        // Upstream highlights the fragment including its leading `#`.
        const range = if (link.source.href_fragment_range) |fragment_range|
            modifyRange(fragment_range, shiftLeft(fragment_range.start), null)
        else
            link.source.href_range;

        const message = try std.fmt.allocPrint(arena, "Header does not exist in file: {s}", .{link.fragment});
        try output.append(.{
            .code = .link_no_such_header_in_file,
            .message = message,
            .range = range,
            .severity = severity,
            .data = .{ .fragment = .{
                .fragment = try arena.dupe(u8, link.fragment),
                .href_text = try arena.dupe(u8, link.source.href_text),
            } },
        });
    }
}

/// Upstream `TableOfContents.lookByLink`: angle bracket links are resolved
/// against heading text, other links against the (lowercased) fragment.
fn lookByLink(
    arena: Allocator,
    toc: *const TableOfContents,
    is_angle_bracket_link: bool,
    fragment: []const u8,
) !bool {
    if (!is_angle_bracket_link) {
        return toc.lookupAnyByFragment(fragment) != null;
    }
    const slug = try slugify_mod.slugify(arena, fragment);
    return toc.lookupAnyByFragment(slug) != null;
}

/// Upstream `toSeverity`.
fn toSeverity(level: ?DiagnosticLevel) ?DiagnosticSeverity {
    const value = level orelse return null;
    return switch (value) {
        .ignore => null,
        .hint => .hint,
        .warning => .warning,
        .@"error" => .@"error",
    };
}

/// Upstream reads `link.href` uniformly for inline links, definitions and auto
/// links. The native union stores the href inside each variant; auto links are
/// always external.
fn linkHref(link: *const MdLink) LinkHref {
    return switch (link.*) {
        .link => |value| value.href,
        .definition => |value| value.href,
        .auto_link => |value| .{ .external = value.href },
    };
}

/// Upstream `#isIgnoredLink`: any configured glob may match the link.
fn isIgnoredLink(expression: glob.Expression, link: []const u8) bool {
    return expression.matches(link);
}

fn shiftLeft(position: Position) Position {
    return .{ .line = position.line, .character = position.character -| 1 };
}

// ─── File link map ──────────────────────────────────────────────────────────

const OutgoingLink = struct {
    source: MdLinkSource,
    fragment: []const u8,
};

const FileLinks = struct {
    path: URI,
    outgoing: std.array_list.Managed(OutgoingLink),
};

/// Port of `FileLinkMap`: insertion-ordered map of resolved file paths to the
/// links that target them.
const FileLinkMap = struct {
    entries: std.StringArrayHashMapUnmanaged(FileLinks) = .empty,

    fn build(arena: Allocator, links: []const MdLink) !FileLinkMap {
        var result = FileLinkMap{};
        for (links) |*link| {
            const source = link.source();
            // Own fragment links are validated by `validateFragmentLinks`.
            if (source.href_text.len > 0 and source.href_text[0] == '#') continue;

            const internal = switch (linkHref(link)) {
                .internal => |value| value,
                else => continue,
            };
            const key = try internal.path.resourceKey(arena);
            const entry = try result.entries.getOrPut(arena, key);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{
                    .path = internal.path.withoutFragment(),
                    .outgoing = std.array_list.Managed(OutgoingLink).init(arena),
                };
            }
            try entry.value_ptr.outgoing.append(.{
                .source = source.*,
                .fragment = internal.fragment,
            });
        }
        return result;
    }

    fn count(self: *const FileLinkMap) usize {
        return self.entries.count();
    }
};

// ─── Own-document table of contents ─────────────────────────────────────────

/// Lazily builds the active document's table of contents from the request's
/// tokens, mirroring upstream `tocProvider.getForDocument(doc,
/// { includeHtmlIds: true })`.
const OwnToc = struct {
    arena: Allocator,
    tokens: []const Token,
    document: *const TextDocument,
    no_link_ranges: *const NoLinkRanges,
    precomputed: ?*const TableOfContents = null,
    toc: ?TableOfContents = null,

    fn get(self: *OwnToc) !*const TableOfContents {
        if (self.precomputed) |cached| return cached;
        if (self.toc == null) {
            self.toc = try toc_mod.createWithOptions(self.arena, self.tokens, self.document, .{
                .include_html_ids = true,
                .no_link_ranges = self.no_link_ranges,
            });
        }
        return &self.toc.?;
    }

    fn deinit(self: *OwnToc) void {
        if (self.toc) |*toc| toc.deinit();
        self.* = undefined;
    }
};

const testing = std.testing;

test "diagnostics: severity mapping" {
    try testing.expect(toSeverity(null) == null);
    try testing.expect(toSeverity(.ignore) == null);
    try testing.expectEqual(DiagnosticSeverity.hint, toSeverity(.hint).?);
    try testing.expectEqual(DiagnosticSeverity.warning, toSeverity(.warning).?);
    try testing.expectEqual(DiagnosticSeverity.@"error", toSeverity(.@"error").?);
}

test "diagnostics: diagnostic code strings" {
    try testing.expectEqualStrings("link.no-such-reference", DiagnosticCode.link_no_such_references.value());
    try testing.expectEqualStrings("link.no-such-header-in-own-file", DiagnosticCode.link_no_such_header_in_own_file.value());
    try testing.expectEqualStrings("link.no-such-file", DiagnosticCode.link_no_such_file.value());
    try testing.expectEqualStrings("link.no-such-header-in-file", DiagnosticCode.link_no_such_header_in_file.value());
    try testing.expectEqualStrings("link.unused-definition", DiagnosticCode.link_unused_definition.value());
    try testing.expectEqualStrings("link.duplicate-definition", DiagnosticCode.link_duplicate_definition.value());
}
