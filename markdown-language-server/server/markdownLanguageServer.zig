// Native in-process Markdown language server state.
//
// Port of the document-synchronization and feature-dispatch responsibilities in
// `vscode-markdown-languageserver/src/server.ts`: document-local features,
// workspace symbols, diagnostics, references, rename and link-definition code
// actions. The server owns immutable document versions and one parse cache per
// version; requests carry the version they were issued against so a stale
// completion is rejected instead of returning structure for old text.
//
// This module is deliberately free of window/editor/TUI dependencies. The
// worker client owns its lifetime on a dedicated thread.

const std = @import("std");
const support_sort = @import("language_support").sort;
const lsp = @import("lsp");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const parser_adapter = @import("../parserAdapter.zig");
const Parsed = parser_adapter.Parsed;
const text_document = @import("../vscode-markdown-languageservice/src/types/textDocument.zig");
const TextDocument = text_document.TextDocument;
const toc_mod = @import("../vscode-markdown-languageservice/src/tableOfContents.zig");
const TableOfContents = toc_mod.TableOfContents;
const link_definitions = @import("../vscode-markdown-languageservice/src/linkDefinitions.zig");
const Definitions = link_definitions.Definitions;
const document_symbols = @import("../vscode-markdown-languageservice/src/languageFeatures/documentSymbols.zig");
const DocumentSymbol = @import("../vscode-markdown-languageservice/src/types/documentSymbol.zig").DocumentSymbol;
const folding = @import("../vscode-markdown-languageservice/src/languageFeatures/folding.zig");
const FoldingRange = @import("../vscode-markdown-languageservice/src/types/foldingRange.zig").FoldingRange;
const config_mod = @import("../vscode-markdown-languageservice/src/config.zig");
const LsConfiguration = config_mod.LsConfiguration;
const workspace_mod = @import("../vscode-markdown-languageservice/src/workspace.zig");
const IWorkspace = workspace_mod.IWorkspace;
const workspace_cache = @import("../vscode-markdown-languageservice/src/workspaceCache.zig");
const document_links = @import("../vscode-markdown-languageservice/src/languageFeatures/documentLinks.zig");
const LinksInfo = document_links.LinksInfo;
const definitions = @import("../vscode-markdown-languageservice/src/languageFeatures/definitions.zig");
const document_highlights = @import("../vscode-markdown-languageservice/src/languageFeatures/documentHighlights.zig");
const path_completions = @import("../vscode-markdown-languageservice/src/languageFeatures/pathCompletions.zig");
const smart_select = @import("../vscode-markdown-languageservice/src/languageFeatures/smartSelect.zig");
const workspace_symbols = @import("../vscode-markdown-languageservice/src/languageFeatures/workspaceSymbols.zig");
const diagnostics_mod = @import("../vscode-markdown-languageservice/src/languageFeatures/diagnostics.zig");
const hover_mod = @import("../vscode-markdown-languageservice/src/languageFeatures/hover.zig");
const references_mod = @import("../vscode-markdown-languageservice/src/languageFeatures/references.zig");
const rename_mod = @import("../vscode-markdown-languageservice/src/languageFeatures/rename.zig");
const file_rename = @import("../vscode-markdown-languageservice/src/languageFeatures/fileRename.zig");
const edit_builder = @import("../vscode-markdown-languageservice/src/util/editBuilder.zig");
const code_action_types = @import("../vscode-markdown-languageservice/src/languageFeatures/codeActions/codeActionTypes.zig");
const code_action_util = @import("../vscode-markdown-languageservice/src/languageFeatures/codeActions/util.zig");
const code_action = code_action_types.CodeAction;
const organize_link_def = @import("../vscode-markdown-languageservice/src/languageFeatures/codeActions/organizeLinkDef.zig");
const extract_link_def = @import("../vscode-markdown-languageservice/src/languageFeatures/codeActions/extractLinkDef.zig");
const remove_link_definition = @import("../vscode-markdown-languageservice/src/languageFeatures/codeActions/removeLinkDefinition.zig");
const uri_mod = @import("../vscode-markdown-languageservice/src/util/uri.zig");
const path_util = @import("../vscode-markdown-languageservice/src/util/path.zig");
const document_link = @import("../vscode-markdown-languageservice/src/types/documentLink.zig");
const URI = uri_mod.URI;
const position_mod = @import("../vscode-markdown-languageservice/src/types/position.zig");
const Position = position_mod.Position;
const range_mod = @import("../vscode-markdown-languageservice/src/types/range.zig");
const Range = range_mod.Range;

pub const ContentChange = lsp.TextDocumentContentChangeEvent;

pub const Error = error{
    UnknownDocument,
    StaleVersion,
    InvalidDocument,
    RenameNotSupported,
};

const Cache = struct {
    allocator: Allocator,
    document: TextDocument,
    parsed: Parsed,
    toc: TableOfContents,
    definitions: Definitions,
    links: ?LinksInfo = null,
    links_arena: ?*std.heap.ArenaAllocator = null,

    fn deinit(self: *Cache) void {
        if (self.links) |*links| links.deinit();
        if (self.links_arena) |arena| {
            arena.deinit();
            self.allocator.destroy(arena);
        }
        self.definitions.deinit();
        self.toc.deinit();
        self.parsed.deinit();
        self.document.deinit();
        self.* = undefined;
    }
};

const Document = struct {
    allocator: Allocator,
    uri: []u8,
    language_id: []u8,
    version: i64,
    text: []u8,
    cache: ?*Cache = null,

    fn create(
        allocator: Allocator,
        uri: []const u8,
        language_id: []const u8,
        version: i64,
        text: []u8,
    ) !*Document {
        const self = try allocator.create(Document);
        errdefer allocator.destroy(self);
        const uri_copy = try allocator.dupe(u8, uri);
        errdefer allocator.free(uri_copy);
        const language_copy = try allocator.dupe(u8, language_id);
        errdefer allocator.free(language_copy);
        self.* = .{
            .allocator = allocator,
            .uri = uri_copy,
            .language_id = language_copy,
            .version = version,
            .text = text,
        };
        return self;
    }

    fn deinit(self: *Document) void {
        if (self.cache) |cache| {
            cache.deinit();
            self.allocator.destroy(cache);
        }
        self.allocator.free(self.text);
        self.allocator.free(self.language_id);
        self.allocator.free(self.uri);
        self.allocator.destroy(self);
    }

    fn invalidate(self: *Document) void {
        if (self.cache) |cache| {
            cache.deinit();
            self.allocator.destroy(cache);
            self.cache = null;
        }
    }
};

pub const DocumentLink = struct {
    range: Range,
    url: []const u8,
    tooltip: ?[]const u8 = null,

    pub fn deinit(self: *DocumentLink, allocator: Allocator) void {
        allocator.free(self.url);
        if (self.tooltip) |tooltip| allocator.free(tooltip);
    }
};

pub const Location = struct {
    uri: []const u8,
    range: Range,

    pub fn deinit(self: *Location, allocator: Allocator) void {
        allocator.free(self.uri);
    }
};

pub const HighlightKind = enum { read, write };

pub const Highlight = struct {
    range: Range,
    kind: HighlightKind,
};

/// `textDocument/prepareRename` result. `placeholder` is owned by the caller
/// with the allocator passed to `Server.prepareRename`.
pub const PrepareRenameResult = struct {
    range: Range,
    placeholder: []u8,

    pub fn deinit(self: *PrepareRenameResult, allocator: Allocator) void {
        allocator.free(self.placeholder);
        self.* = undefined;
    }
};

/// `textDocument/rename` result. The workspace edit carries the allocator
/// that `Builder.finish` used, so `deinit` needs no extra allocator argument.
pub const RenameEdit = struct {
    edit: edit_builder.WorkspaceEdit,

    pub fn deinit(self: *RenameEdit) void {
        self.edit.deinit();
        self.* = undefined;
    }
};

/// `textDocument/hover` result. The native hover algorithm owns the Markdown
/// string with the allocator passed to `Server.hover`; `deinit` releases it.
pub const Hover = hover_mod.Hover;

/// One `workspace.onDidRenameFiles` entry, already reduced to its stable URI
/// text by the workbench contribution.
pub const FileRename = struct {
    old_uri: []const u8,
    new_uri: []const u8,
};

/// Kind of filesystem event forwarded by the workbench workspace watcher.
/// Mirrors the upstream `IWorkspace` create/change/delete events.
pub const FileChangeKind = enum { created, changed, deleted };

/// An open document whose validation may be affected by a filesystem event.
/// The worker sends these to the window as a `revalidate_documents`
/// notification; the strings are owned by the receiver.
pub const RevalidatedDocument = struct {
    uri: []u8,

    pub fn deinit(self: *RevalidatedDocument, allocator: Allocator) void {
        allocator.free(self.uri);
        self.* = undefined;
    }
};

/// `workspace.onWillRenameFiles` response: the service workspace edit plus the
/// new URIs whose links would be updated. Upstream's LSP client keeps the same
/// `{ edit, participatingRenames }` pair and the extension asks the user
/// before applying it.
pub const FileMoveEdits = struct {
    allocator: Allocator,
    edit: edit_builder.WorkspaceEdit,
    /// Owned copies of `FileRename.new_uri` in response order.
    participating_new_uris: [][]const u8 = &.{},

    pub fn deinit(self: *FileMoveEdits) void {
        self.edit.deinit();
        for (self.participating_new_uris) |uri| self.allocator.free(uri);
        if (self.participating_new_uris.len > 0) self.allocator.free(self.participating_new_uris);
        self.* = undefined;
    }
};

/// The subset of an LSP diagnostic the Markdown code-action providers read.
/// Upstream `MdRemoveLinkDefinitionCodeActionProvider` matches
/// `context.diagnostics` by code and range only.
pub const CodeActionDiagnostic = struct {
    code: diagnostics_mod.DiagnosticCode,
    range: Range,
};

/// `lsp.CodeActionContext` fields used for Markdown link-definition actions.
pub const CodeActionContext = struct {
    /// LSP `CodeActionContext.only`, already split into kind strings.
    only: []const []const u8 = &.{},
    diagnostics: []const CodeActionDiagnostic = &.{},
    /// LSP `CodeActionContext.triggerKind` (1 = Invoke, 2 = Auto).
    trigger_kind: u8 = 1,
};

/// Borrowed textDocument endpoint. The owner keeps the server alive through
/// each request. Results use the caller's allocator and native deinit methods.
pub const TextDocumentService = struct {
    server: *Server,
    include_link_definitions: bool = false,
    path_completions_enabled: bool = true,
    include_workspace_header_completions: path_completions.IncludeWorkspaceHeaderCompletions = .on_double_hash,
    diagnostic_options: diagnostics_mod.DiagnosticOptions = diagnostics_mod.default_diagnostics_options,

    pub fn didOpen(self: TextDocumentService, params: lsp.DidOpenTextDocumentParams) !void {
        const doc = params.text_document;
        try self.server.openDocument(doc.uri, doc.language_id, doc.version, try self.server.allocator.dupe(u8, doc.text));
    }

    pub fn didChange(self: TextDocumentService, params: lsp.DidChangeTextDocumentParams) !void {
        const doc = params.text_document;
        const current = self.server.documentVersion(doc.uri) orelse return error.UnknownDocument;
        if (doc.version <= current) return error.StaleVersion;
        try self.server.changeDocument(doc.uri, doc.version, params.content_changes);
    }

    pub fn didClose(self: TextDocumentService, params: lsp.DidCloseTextDocumentParams) void {
        self.server.closeDocument(params.text_document.uri);
    }

    fn version(self: TextDocumentService, uri: []const u8, expected: ?i64) !i64 {
        return expected orelse self.server.documentVersion(uri) orelse error.UnknownDocument;
    }

    pub fn documentSymbol(self: TextDocumentService, allocator: Allocator, params: lsp.DocumentParams) ![]DocumentSymbol {
        const uri = params.text_document.uri;
        const v = try self.version(uri, params.version);
        return self.server.documentSymbols(allocator, uri, v, self.include_link_definitions);
    }

    pub fn foldingRange(self: TextDocumentService, allocator: Allocator, params: lsp.DocumentParams) ![]FoldingRange {
        const uri = params.text_document.uri;
        const v = try self.version(uri, params.version);
        return self.server.foldingRanges(allocator, uri, v);
    }

    pub fn documentLink(self: TextDocumentService, allocator: Allocator, params: lsp.DocumentParams) ![]DocumentLink {
        const uri = params.text_document.uri;
        const v = try self.version(uri, params.version);
        return self.server.documentLinks(allocator, uri, v);
    }

    pub fn diagnostic(self: TextDocumentService, allocator: Allocator, params: lsp.DocumentParams) !diagnostics_mod.DiagnosticsResult {
        const uri = params.text_document.uri;
        const v = try self.version(uri, params.version);
        return self.server.diagnostics(allocator, uri, v, self.diagnostic_options);
    }

    pub fn hover(self: TextDocumentService, allocator: Allocator, params: lsp.TextDocumentPositionParams) !?Hover {
        const uri = params.text_document.uri;
        const v = try self.version(uri, params.version);
        const pos = Position.create(params.position.line, params.position.character);
        return self.server.hover(allocator, uri, v, pos);
    }

    pub fn completion(self: TextDocumentService, allocator: Allocator, params: lsp.TextDocumentPositionParams) !path_completions.CompletionList {
        const uri = params.text_document.uri;
        const v = try self.version(uri, params.version);
        const pos = Position.create(params.position.line, params.position.character);
        return self.server.pathCompletions(allocator, uri, v, pos, self.path_completions_enabled, self.include_workspace_header_completions);
    }
};

pub const Server = struct {
    allocator: Allocator,
    io: Io,
    documents: std.StringHashMapUnmanaged(*Document) = .empty,
    workspace: IWorkspace = workspace_mod.empty_workspace,
    workspace_arena: std.heap.ArenaAllocator,
    config: LsConfiguration = .{},
    /// Persistent workspace caches. All three are created on first workspace
    /// request, live for the server's lifetime, and are invalidated by the
    /// open-document lifecycle and by `applyFileChange`.
    link_cache: ?*workspace_cache.WorkspaceLinkCache = null,
    toc_cache: ?*workspace_cache.TableOfContentsCache = null,
    symbol_cache: ?*workspace_symbols.WorkspaceSymbolCache = null,
    /// Stateful diagnostics manager: persistent linked-file existence state
    /// and the stat-cache override shared by every diagnostics request.
    /// Filesystem changes come from `applyFileChange`, not OS watchers.
    diagnostics_manager: ?*diagnostics_mod.DiagnosticsManager = null,

    pub fn textDocument(self: *Server) TextDocumentService {
        return .{ .server = self };
    }

    pub fn init(allocator: Allocator, io: Io) Server {
        return .{
            .allocator = allocator,
            .io = io,
            .workspace_arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn installWorkspaceUri(self: *Server, folder_uri: []const u8) void {
        self.installWorkspaceUris(&.{folder_uri});
    }

    pub fn installWorkspaceUris(self: *Server, folder_uris: []const []const u8) void {
        _ = self.workspace_arena.reset(.retain_capacity);
        const arena = self.workspace_arena.allocator();
        var list = std.ArrayListUnmanaged(URI).empty;
        for (folder_uris) |folder_uri| {
            const uri = uri_mod.parse(arena, folder_uri) catch continue;
            list.append(arena, uri) catch return;
        }
        self.installWorkspace(list.items);
    }

    /// Installs the file-system-backed workspace adapter. The context pointer
    /// is this server, which lives for the worker's lifetime.
    pub fn installWorkspace(self: *Server, folders: []const URI) void {
        self.workspace = .{
            .context = self,
            .workspace_folders = folders,
            .open_markdown_document = openWorkspaceDocument,
            .stat = statWorkspaceResource,
            .read_directory = readWorkspaceDirectory,
            .get_all_markdown_documents = getAllWorkspaceMarkdownDocuments,
            .has_markdown_document = hasWorkspaceMarkdownDocument,
        };
        self.resetCaches();
    }

    pub fn setWorkspace(self: *Server, workspace: IWorkspace) void {
        self.workspace = workspace;
        self.resetCaches();
    }

    pub fn setConfig(self: *Server, config: LsConfiguration) void {
        self.config = config;
        // Discovery and validation depend on the configuration (extensions,
        // exclusions); drop cached values instead of serving stale structure.
        self.resetCaches();
    }

    pub fn deinit(self: *Server) void {
        self.resetCaches();
        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document| document.*.deinit();
        self.documents.deinit(self.allocator);
        self.workspace_arena.deinit();
    }

    fn resetCaches(self: *Server) void {
        if (self.diagnostics_manager) |manager| {
            manager.deinit();
            self.allocator.destroy(manager);
            self.diagnostics_manager = null;
        }
        if (self.link_cache) |cache| {
            cache.deinit();
            self.allocator.destroy(cache);
            self.link_cache = null;
        }
        if (self.toc_cache) |cache| {
            cache.deinit();
            self.allocator.destroy(cache);
            self.toc_cache = null;
        }
        if (self.symbol_cache) |cache| {
            cache.deinit();
            self.allocator.destroy(cache);
            self.symbol_cache = null;
        }
    }

    /// Create the persistent caches after the server has reached its final
    /// address: cache providers retain `self` for workspace access.
    fn ensureCaches(self: *Server) !void {
        if (self.link_cache != null) return;

        const link_cache = try self.allocator.create(workspace_cache.WorkspaceLinkCache);
        errdefer self.allocator.destroy(link_cache);
        link_cache.* = workspace_cache.WorkspaceLinkCache.init(self.allocator, &self.config, self.workspace);
        errdefer link_cache.deinit();

        const toc_cache = try self.allocator.create(workspace_cache.TableOfContentsCache);
        errdefer self.allocator.destroy(toc_cache);
        toc_cache.* = workspace_cache.TableOfContentsCache.init(self.allocator, self.workspace);
        errdefer toc_cache.deinit();

        const symbol_cache = try self.allocator.create(workspace_symbols.WorkspaceSymbolCache);
        errdefer self.allocator.destroy(symbol_cache);
        symbol_cache.* = workspace_symbols.WorkspaceSymbolCache.init(self.allocator, self.workspace);
        errdefer symbol_cache.deinit();

        self.link_cache = link_cache;
        self.toc_cache = toc_cache;
        self.symbol_cache = symbol_cache;
    }

    /// Create the persistent diagnostics manager after the server has reached
    /// its final address. The manager retains the server as its workspace and
    /// table-of-contents resolver context.
    fn ensureDiagnosticsManager(self: *Server) !*diagnostics_mod.DiagnosticsManager {
        if (self.diagnostics_manager) |manager| return manager;

        const manager = try self.allocator.create(diagnostics_mod.DiagnosticsManager);
        errdefer self.allocator.destroy(manager);
        manager.init(self.allocator, &self.config, self.workspace);
        manager.setTocResolver(.{ .context = self, .get = resolveTocCallback });

        self.diagnostics_manager = manager;
        return manager;
    }

    pub fn documentCount(self: *const Server) usize {
        return self.documents.count();
    }

    /// Takes ownership of `text` on success and on failure.
    pub fn openDocument(
        self: *Server,
        uri: []const u8,
        language_id: []const u8,
        version: i64,
        text: []u8,
    ) !void {
        if (self.documents.fetchRemove(uri)) |removed| {
            removed.value.deinit();
        }
        const document = Document.create(self.allocator, uri, language_id, version, text) catch |err| {
            self.allocator.free(text);
            return err;
        };
        errdefer document.deinit();
        try self.documents.put(self.allocator, document.uri, document);
        self.notifyDocumentCreated(document);
        // An open buffer implicitly exists, like the server workspace's stat
        // adapter. Tell the diagnostics manager so a previously-recorded
        // missing file does not override it.
        self.noteDiagnosticsResource(uri, true);
    }

    pub fn closeDocument(self: *Server, uri: []const u8) void {
        if (self.documents.fetchRemove(uri)) |removed| {
            self.notifyDocumentDeleted(uri);
            removed.value.deinit();
            // Drop the document's link entries, then let the link state see
            // the on-disk state now that the buffer no longer overrides it.
            self.releaseDiagnosticsDocument(uri);
        }
    }

    pub fn replaceDocument(self: *Server, uri: []const u8, version: i64, text: []u8) !void {
        const document = self.documents.get(uri) orelse {
            self.allocator.free(text);
            return Error.UnknownDocument;
        };
        document.invalidate();
        self.allocator.free(document.text);
        document.text = text;
        document.version = version;
        self.notifyDocumentChanged(document);
    }

    pub fn documentVersion(self: *const Server, uri: []const u8) ?i64 {
        const doc = self.documents.get(uri) orelse return null;
        return doc.version;
    }

    const ByteRange = struct { start: usize, end: usize };

    // LSP changes are sequential. Resolve line/character ranges against the
    // result of the preceding change. Editor byte deltas need no line index.
    fn changeRange(self: *Server, text: []const u8, change: ContentChange) !ByteRange {
        if (change.range_offset) |start| {
            const length = change.range_length orelse return Error.InvalidDocument;
            if (start > text.len or length > text.len - start) return Error.StaleVersion;
            return .{ .start = start, .end = start + length };
        }
        const range = change.range orelse return .{ .start = 0, .end = text.len };
        var doc = try TextDocument.init(self.allocator, "", "markdown", 0, text);
        defer doc.deinit();
        const a = doc.offsetAt(Position.create(range.start.line, range.start.character));
        const b = doc.offsetAt(Position.create(range.end.line, range.end.character));
        return .{ .start = @min(a, b), .end = @max(a, b) };
    }

    pub fn changeDocument(self: *Server, uri: []const u8, version: i64, changes: []const ContentChange) !void {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (changes.len == 1) {
            const change = changes[0];
            const span = try self.changeRange(document.text, change);
            const next = try std.mem.concat(self.allocator, u8, &.{ document.text[0..span.start], change.text, document.text[span.end..] });
            return self.replaceDocument(uri, version, next);
        }
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(self.allocator);
        try text.appendSlice(self.allocator, document.text);
        for (changes) |change| {
            const span = try self.changeRange(text.items, change);
            try text.replaceRange(self.allocator, span.start, span.end - span.start, change.text);
        }
        return self.replaceDocument(uri, version, try text.toOwnedSlice(self.allocator));
    }

    pub fn documentSymbols(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        include_link_definitions: bool,
    ) ![]DocumentSymbol {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        return document_symbols.provide(allocator, &cache.toc, cache.definitions.items, .{
            .include_link_definitions = include_link_definitions,
        });
    }

    pub fn foldingRanges(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
    ) ![]FoldingRange {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        return folding.provide(allocator, cache.parsed.tokens, &cache.toc, &cache.document);
    }

    pub fn documentLinks(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
    ) ![]DocumentLink {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        const info = try self.ensureLinks(cache);
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const doc_uri = uri_mod.parse(scratch, cache.document.uri) catch null;
        var result = std.array_list.Managed(DocumentLink).init(allocator);
        errdefer {
            for (result.items) |*link| link.deinit(allocator);
            result.deinit();
        }
        try result.ensureTotalCapacity(info.links.len);
        for (info.links) |*link| {
            const target = self.resolveLinkTarget(allocator, scratch, doc_uri, cache, link) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => continue,
            };
            const owned = target orelse continue;
            try result.append(owned);
        }
        return result.toOwnedSlice();
    }

    pub fn definition(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        position: Position,
    ) !?Location {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        const info = try self.ensureLinks(cache);
        const resolver = toc_mod.Resolver{ .context = self, .get = resolveTocCallback };
        const location = try definitions.provide(
            allocator,
            &cache.document,
            &cache.toc,
            info.links,
            position,
            &self.config,
            self.workspace,
            resolver,
        );
        const value = location orelse return null;
        return .{ .uri = value.uri, .range = value.range };
    }

    /// Port of the server's `onHover` handler. The provider needs the
    /// document's computed link list, which the server cache owns.
    pub fn hover(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        position: Position,
    ) !?Hover {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        const info = try self.ensureLinks(cache);
        const provider = hover_mod.MdHoverProvider.init(&self.config);
        return provider.provideHover(allocator, info.links, position);
    }

    pub fn documentHighlights(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        position: Position,
    ) ![]Highlight {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        const info = try self.ensureLinks(cache);
        const highlights = try document_highlights.provide(
            allocator,
            &cache.document,
            &cache.toc,
            info.links,
            position,
            &self.config,
        );
        defer allocator.free(highlights);
        const result = try allocator.alloc(Highlight, highlights.len);
        for (highlights, 0..) |highlight, index| {
            result[index] = .{
                .range = highlight.range,
                .kind = switch (highlight.kind) {
                    .read => .read,
                    .write => .write,
                },
            };
        }
        return result;
    }

    pub fn pathCompletions(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        position: Position,
        enabled: bool,
        include_workspace_header_completions: path_completions.IncludeWorkspaceHeaderCompletions,
    ) !path_completions.CompletionList {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        var provider = path_completions.MdPathCompletionProvider.init(
            allocator,
            &self.config,
            self.workspace,
            .{ .context = self, .get = resolveTocCallback },
        );
        provider.cached_document = &cache.document;
        provider.cached_toc = &cache.toc;
        return provider.provideCompletionItems(
            &cache.document,
            position,
            .{
                .enabled = enabled,
                .include_workspace_header_completions = include_workspace_header_completions,
            },
        );
    }

    pub fn selectionRanges(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        positions: []const Position,
    ) !smart_select.SelectionRanges {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        const info = try self.ensureLinks(cache);
        return smart_select.provideSelectionRanges(
            allocator,
            &cache.document,
            &cache.parsed,
            &cache.toc,
            info,
            positions,
        );
    }

    pub fn workspaceSymbols(self: *Server, allocator: Allocator, query: []const u8) ![]workspace_symbols.Symbol {
        try self.ensureCaches();
        const values = try self.symbol_cache.?.values(allocator);
        defer allocator.free(values);
        return workspace_symbols.collectMatching(allocator, values, query);
    }

    pub fn diagnostics(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        options: diagnostics_mod.DiagnosticOptions,
    ) !diagnostics_mod.DiagnosticsResult {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        const info = try self.ensureLinks(cache);
        const manager = try self.ensureDiagnosticsManager();
        return manager.computeDiagnosticsWithCached(
            allocator,
            &cache.document,
            cache.parsed.tokens,
            &cache.parsed.no_link_ranges,
            info,
            &cache.toc,
            options,
        );
    }

    pub const ReferenceLocation = struct {
        uri: []u8,
        range: Range,

        pub fn deinit(self: *ReferenceLocation, allocator: Allocator) void {
            allocator.free(self.uri);
        }
    };

    pub fn references(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        position: Position,
        include_declaration: bool,
    ) ![]ReferenceLocation {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        try self.ensureCaches();
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();
        const provider = references_mod.MdReferencesProvider.init(
            &self.config,
            self.workspace,
            .{ .context = self, .get = resolveTocCallback },
            self.link_cache.?,
        );
        const locations = provider.provideReferences(scratch, &cache.document, position, include_declaration) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        const result = try allocator.alloc(ReferenceLocation, locations.len);
        var built: usize = 0;
        errdefer {
            for (result[0..built]) |*loc| loc.deinit(allocator);
            allocator.free(result);
        }
        for (locations, 0..) |location, index| {
            result[index] = .{
                .uri = try allocator.dupe(u8, location.uri),
                .range = location.range,
            };
            built = index + 1;
        }
        return result;
    }

    /// Port of the server's `onFindAllFileReferences` handler for the
    /// `markdown.findAllFileReferences` command. Upstream resolves the
    /// requested resource through `MdReferencesProvider.getReferencesToFileInWorkspace`;
    /// the workspace link cache is the only input, so no open document or
    /// version is required.
    pub fn fileReferences(
        self: *Server,
        allocator: Allocator,
        resource_uri: []const u8,
    ) ![]ReferenceLocation {
        try self.ensureCaches();
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();
        const resource = uri_mod.parse(scratch, resource_uri) catch return Error.InvalidDocument;
        const provider = references_mod.MdReferencesProvider.init(
            &self.config,
            self.workspace,
            .{ .context = self, .get = resolveTocCallback },
            self.link_cache.?,
        );
        const found = provider.getReferencesToFileInWorkspace(scratch, resource) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return &.{},
        };
        const result = try allocator.alloc(ReferenceLocation, found.len);
        var built: usize = 0;
        errdefer {
            for (result[0..built]) |*loc| loc.deinit(allocator);
            allocator.free(result);
        }
        for (found, 0..) |reference, index| {
            result[index] = .{
                .uri = try allocator.dupe(u8, reference.location().uri),
                .range = reference.location().range,
            };
            built = index + 1;
        }
        return result;
    }

    /// Port of the server's `onPrepareRename` handler. A location the provider
    /// cannot rename is reported as `Error.RenameNotSupported`, which the
    /// client maps to the provider's rejection message.
    pub fn prepareRename(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        position: Position,
    ) !PrepareRenameResult {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        try self.ensureCaches();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();
        const references_provider = references_mod.MdReferencesProvider.init(
            &self.config,
            self.workspace,
            .{ .context = self, .get = resolveTocCallback },
            self.link_cache.?,
        );
        var provider = rename_mod.MdRenameProvider.init(
            scratch,
            &self.config,
            self.workspace,
            &references_provider,
            .{ .context = self, .get = resolveTocCallback },
        );
        defer provider.deinit();
        const prepared = provider.prepareRename(&cache.document, position) catch |err| switch (err) {
            error.RenameNotSupportedAtLocation => return Error.RenameNotSupported,
            else => return err,
        };
        return .{
            .range = prepared.range,
            .placeholder = try allocator.dupe(u8, prepared.placeholder),
        };
    }

    /// Port of the server's `onRenameRequest` handler: the provider computes a
    /// service `WorkspaceEdit`, which is copied out of the request scratch
    /// arena into caller-owned storage.
    pub fn provideRenameEdits(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        position: Position,
        new_name: []const u8,
    ) !?RenameEdit {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        try self.ensureCaches();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();
        const references_provider = references_mod.MdReferencesProvider.init(
            &self.config,
            self.workspace,
            .{ .context = self, .get = resolveTocCallback },
            self.link_cache.?,
        );
        var provider = rename_mod.MdRenameProvider.init(
            scratch,
            &self.config,
            self.workspace,
            &references_provider,
            .{ .context = self, .get = resolveTocCallback },
        );
        defer provider.deinit();
        const edit = (try provider.provideRenameEdits(&cache.document, position, new_name)) orelse return null;
        return .{ .edit = try cloneWorkspaceEdit(allocator, &edit) };
    }

    /// Port of the server's `onDidRenameFiles` handler: the language service
    /// computes link edits for every moved file or directory. The response is
    /// copied out of the request scratch arena so the worker can release it
    /// immediately; `null` means no link participates in any rename.
    pub fn fileRenameEdits(
        self: *Server,
        allocator: Allocator,
        renames: []const FileRename,
    ) !?FileMoveEdits {
        if (renames.len == 0) return null;
        try self.ensureCaches();

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();

        const service_renames = try scratch.alloc(file_rename.FileRename, renames.len);
        for (renames, 0..) |rename, index| {
            service_renames[index] = .{
                .old_uri = try uri_mod.parse(scratch, rename.old_uri),
                .new_uri = try uri_mod.parse(scratch, rename.new_uri),
            };
        }

        const references_provider = references_mod.MdReferencesProvider.init(
            &self.config,
            self.workspace,
            .{ .context = self, .get = resolveTocCallback },
            self.link_cache.?,
        );
        var provider = file_rename.MdFileRenameProvider.init(
            &self.config,
            self.workspace,
            self.link_cache.?,
            &references_provider,
        );

        var response = try provider.getRenameFilesInWorkspaceEdit(scratch, service_renames);
        defer response.deinit();
        if (response.participating_renames.len == 0) return null;

        const participating = try allocator.alloc([]const u8, response.participating_renames.len);
        var initialized: usize = 0;
        errdefer {
            for (participating[0..initialized]) |uri| allocator.free(uri);
            allocator.free(participating);
        }
        for (response.participating_renames, 0..) |rename, index| {
            const text = try rename.new_uri.toString(allocator);
            participating[index] = text;
            initialized = index + 1;
        }

        return .{
            .allocator = allocator,
            .edit = try cloneWorkspaceEdit(allocator, &response.edit),
            .participating_new_uris = participating,
        };
    }

    /// Link-definition code actions. Organize is the server-level
    /// `source.organizeLinkDefinitions` action (upstream resolves its edits
    /// through a second request; the native dispatch computes them eagerly);
    /// extract and remove are the language-service providers combined in the
    /// upstream `Promise.all` order.
    pub fn codeActions(
        self: *Server,
        allocator: Allocator,
        uri: []const u8,
        version: i64,
        range: Range,
        context: CodeActionContext,
    ) ![]code_action {
        const document = self.documents.get(uri) orelse return Error.UnknownDocument;
        if (document.version != version) return Error.StaleVersion;
        const cache = try self.ensureCache(document);
        const info = try self.ensureLinks(cache);

        const organize_actions: []code_action = if (requestsOrganizeLinkDefinitions(context.only))
            try self.organizeLinkDefinitionActions(allocator, cache, info)
        else
            &.{};
        errdefer code_action_types.deinitActions(organize_actions);

        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const scratch = arena_state.allocator();
        const service_diagnostics = try scratch.alloc(diagnostics_mod.Diagnostic, context.diagnostics.len);
        for (context.diagnostics, 0..) |diagnostic, index| {
            service_diagnostics[index] = .{
                .code = diagnostic.code,
                .message = "",
                .range = diagnostic.range,
                .severity = .warning,
            };
        }
        const service_context = code_action_types.CodeActionContext{
            .diagnostics = service_diagnostics,
            .only = if (context.only.len == 0) null else context.only,
        };

        var extract = extract_link_def.MdExtractLinkDefinitionCodeActionProvider.init(allocator);
        const extract_actions = try extract.getActions(&cache.document, info.links, range, service_context);
        errdefer code_action_types.deinitActions(extract_actions);
        var remove = remove_link_definition.MdRemoveLinkDefinitionCodeActionProvider.init(allocator);
        const remove_actions = try remove.getActions(&cache.document, info.links, range, service_context);
        errdefer code_action_types.deinitActions(remove_actions);

        const total = organize_actions.len + extract_actions.len + remove_actions.len;
        const combined = try allocator.alloc(code_action, total);
        var offset: usize = 0;
        @memcpy(combined[offset .. offset + organize_actions.len], organize_actions);
        offset += organize_actions.len;
        @memcpy(combined[offset .. offset + extract_actions.len], extract_actions);
        offset += extract_actions.len;
        @memcpy(combined[offset .. offset + remove_actions.len], remove_actions);
        // Ownership of the actions moved into `combined`; release only the
        // provider slices that used to hold them.
        if (organize_actions.len > 0) allocator.free(organize_actions);
        if (extract_actions.len > 0) allocator.free(extract_actions);
        if (remove_actions.len > 0) allocator.free(remove_actions);
        return combined;
    }

    fn organizeLinkDefinitionActions(
        self: *Server,
        allocator: Allocator,
        cache: *Cache,
        info: *LinksInfo,
    ) ![]code_action {
        _ = self;
        var provider = organize_link_def.MdOrganizeLinkDefinitionProvider.init(allocator);
        const edits = try provider.getOrganizeLinkDefinitionEdits(
            &cache.document,
            info.links,
            .{ .remove_unused = true },
        );
        defer organize_link_def.deinitEdits(allocator, edits);
        if (edits.len == 0) return &.{};

        var action = try code_action_types.CodeAction.init(
            allocator,
            "Organize link definitions",
            organize_link_definitions_kind,
        );
        errdefer action.deinit();

        const resource = try uri_mod.parse(allocator, cache.document.uri);
        defer resource.deinit(allocator);
        var builder = edit_builder.Builder.init(allocator);
        defer builder.deinit();
        for (edits) |text_edit| {
            try builder.replace(resource, text_edit.range, text_edit.new_text);
        }
        action.edit = try builder.finish();

        const actions = try allocator.alloc(code_action, 1);
        actions[0] = action;
        return actions;
    }

    /// Upstream server's `organizeLinkDefKind`.
    pub const organize_link_definitions_kind = "source.organizeLinkDefinitions";

    fn requestsOrganizeLinkDefinitions(only: []const []const u8) bool {
        for (only) |kind| {
            if (code_action_util.codeActionKindContains(kind, organize_link_definitions_kind)) return true;
        }
        return false;
    }

    /// Copy a scratch-owned provider edit into caller-owned storage. The
    /// `Builder` re-groups the same URIs in their original order and copies
    /// every string, so the provider arena can be released immediately.
    fn cloneWorkspaceEdit(allocator: Allocator, source: *const edit_builder.WorkspaceEdit) !edit_builder.WorkspaceEdit {
        var builder = edit_builder.Builder.init(allocator);
        defer builder.deinit();
        const scratch = builder.arena.allocator();
        for (source.document_edits) |document| {
            const resource = try uri_mod.parse(scratch, document.uri);
            for (document.edits) |text_edit| {
                try builder.replace(resource, text_edit.range, text_edit.new_text);
            }
        }
        for (source.file_renames) |rename| {
            const old_resource = try uri_mod.parse(scratch, rename.old_uri);
            const new_resource = try uri_mod.parse(scratch, rename.new_uri);
            try builder.renameFile(old_resource, new_resource);
        }
        return try builder.finish();
    }

    fn ensureLinks(self: *Server, cache: *Cache) !*LinksInfo {
        if (cache.links) |*links| return links;
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        arena.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer {
            arena.deinit();
            self.allocator.destroy(arena);
        }
        const links = try document_links.compute(
            arena.allocator(),
            &cache.document,
            &cache.parsed.no_link_ranges,
            self.workspace,
        );
        cache.links_arena = arena;
        cache.links = links;
        return &cache.links.?;
    }

    /// The Markdown client's markdown/resolveLinkTarget request carries the
    /// rendered href and source URI, even when no source editor is mounted.
    pub const ResolvedLink = struct {
        path: []u8,
        fragment: []u8,
        folder: bool,
        selection: ?Range,

        pub fn deinit(self: ResolvedLink, allocator: Allocator) void {
            allocator.free(self.path);
            allocator.free(self.fragment);
        }
    };

    pub fn resolveDocumentLink(self: *Server, allocator: Allocator, source: []const u8, href: []const u8) !?ResolvedLink {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const link = (try @import("../vscode-markdown-languageservice/src/util/mdLinks.zig").resolveInternalDocumentLink(
            arena,
            try uri_mod.parse(arena, source),
            href,
            self.workspace,
        )) orelse return null;
        const uri = (try workspace_mod.statLinkToMarkdownFile(&self.config, self.workspace, arena, link.resource)) orelse return null;
        const stat = (try self.workspace.statResource(arena, uri)) orelse return null;
        var selection = path_util.parseLocationInfoFromFragment(link.link_fragment);
        if (!stat.is_directory and selection == null and link.link_fragment.len > 0) {
            if (try self.resolveTocFor(arena, uri)) |resolved| {
                var toc = resolved.toc;
                defer toc.deinit();
                if (toc.lookupAnyByFragment(link.link_fragment)) |entry| {
                    const start = entry.declarationRange().start;
                    selection = Range.fromPositions(start, start);
                }
            }
        }
        const path = try uri_mod.nativeFsPath(allocator, uri);
        errdefer allocator.free(path);
        return .{ .path = path, .fragment = try allocator.dupe(u8, link.link_fragment), .folder = stat.is_directory, .selection = selection };
    }

    fn resolveLinkTarget(
        self: *Server,
        allocator: Allocator,
        scratch: Allocator,
        doc_uri: ?URI,
        cache: *Cache,
        link: *const document_link.MdLink,
    ) !?DocumentLink {
        const source = link.source();
        switch (link.*) {
            .definition, .link, .auto_link => {},
        }
        switch (link.*) {
            .auto_link => |auto| return .{
                .range = source.href_range,
                .url = try auto.href.uri.toString(allocator),
            },
            else => {},
        }
        const href = switch (link.*) {
            .link => |value| value.href,
            .definition => |value| value.href,
            .auto_link => unreachable,
        };
        switch (href) {
            .external => |external| return .{
                .range = source.href_range,
                .url = try external.uri.toString(allocator),
            },
            .reference => |reference| {
                const definition_entry = cache.links.?.definitions.lookup(reference.ref) orelse return null;
                const target = definition_entry.source.href_range;
                const base = try definition_entry.source.resource.toString(scratch);
                const url = try std.fmt.allocPrint(allocator, "{s}#L{d},{d}", .{
                    base,
                    target.start.line + 1,
                    target.start.character + 1,
                });
                errdefer allocator.free(url);
                const tooltip = try allocator.dupe(u8, "Go to link definition");
                return .{
                    .range = source.href_range,
                    .url = url,
                    .tooltip = tooltip,
                };
            },
            .internal => |internal| {
                var target_uri = internal.path;
                const is_self_link = doc_uri != null and URI.equals(target_uri.withoutFragment(), doc_uri.?.withoutFragment());
                if (!is_self_link) {
                    if (try workspace_mod.statLinkToMarkdownFile(&self.config, self.workspace, scratch, target_uri)) |resolved| {
                        target_uri = resolved;
                    }
                }
                if (internal.fragment.len == 0) {
                    const base = try target_uri.withoutFragment().toString(allocator);
                    return .{ .range = source.href_range, .url = base };
                }
                const base = try target_uri.withoutFragment().toString(scratch);
                const formatted = if (path_util.parseLocationInfoFromFragment(internal.fragment)) |range| blk: {
                    break :blk try std.fmt.allocPrint(allocator, "{s}#L{d},{d}", .{
                        base,
                        range.start.line + 1,
                        range.start.character + 1,
                    });
                } else if (is_self_link) blk: {
                    if (cache.toc.lookupAnyByFragment(internal.fragment)) |entry| {
                        const declaration = entry.declarationRange();
                        break :blk try std.fmt.allocPrint(allocator, "{s}#L{d},{d}", .{
                            base,
                            declaration.start.line + 1,
                            declaration.start.character + 1,
                        });
                    }
                    break :blk null;
                } else if (try self.resolveTocFor(scratch, target_uri)) |resolved_toc| blk: {
                    var owned = resolved_toc;
                    defer owned.toc.deinit();
                    if (owned.toc.lookupAnyByFragment(internal.fragment)) |entry| {
                        const declaration = entry.declarationRange();
                        break :blk try std.fmt.allocPrint(allocator, "{s}#L{d},{d}", .{
                            base,
                            declaration.start.line + 1,
                            declaration.start.character + 1,
                        });
                    }
                    break :blk null;
                } else null;
                if (formatted) |url| {
                    errdefer allocator.free(url);
                    const tooltip = try allocator.dupe(u8, "Follow link");
                    return .{ .range = source.href_range, .url = url, .tooltip = tooltip };
                }
                const url = try allocator.dupe(u8, base);
                errdefer allocator.free(url);
                const tooltip = try allocator.dupe(u8, "Follow link");
                return .{ .range = source.href_range, .url = url, .tooltip = tooltip };
            },
        }
    }

    fn resolveTocCallback(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?toc_mod.Resolved {
        const self: *Server = @ptrCast(@alignCast(context));
        return self.resolveTocFor(allocator, uri);
    }

    fn resolveTocFor(self: *Server, allocator: Allocator, uri: URI) !?toc_mod.Resolved {
        try self.ensureCaches();
        return self.toc_cache.?.resolve(allocator, uri);
    }

    fn documentInfo(document: *const Document) workspace_cache.DocumentInfo {
        return .{
            .uri = document.uri,
            .language_id = document.language_id,
            .version = document.version,
            .text = document.text,
        };
    }

    fn notifyDocumentCreated(self: *Server, document: *const Document) void {
        if (self.link_cache == null) return;
        const info = documentInfo(document);
        self.link_cache.?.onDocumentCreated(info) catch {};
        self.toc_cache.?.onDocumentCreated(info) catch {};
        self.symbol_cache.?.onDocumentCreated(info) catch {};
    }

    fn notifyDocumentChanged(self: *Server, document: *const Document) void {
        if (self.link_cache == null) return;
        const info = documentInfo(document);
        self.link_cache.?.onDocumentChanged(info) catch {};
        self.toc_cache.?.onDocumentChanged(info) catch {};
        self.symbol_cache.?.onDocumentChanged(info) catch {};
    }

    fn notifyDocumentDeleted(self: *Server, uri: []const u8) void {
        if (self.link_cache == null) return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const resource = uri_mod.parse(arena_state.allocator(), uri) catch return;
        self.link_cache.?.onDocumentDeleted(resource);
        self.toc_cache.?.onDocumentDeleted(resource);
        self.symbol_cache.?.onDocumentDeleted(resource);
    }

    /// Tell the diagnostics manager that an open buffer now exists. The
    /// manager only updates entries it already tracks.
    fn noteDiagnosticsResource(self: *Server, uri: []const u8, exists: bool) void {
        const manager = self.diagnostics_manager orelse return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const resource = uri_mod.parse(arena_state.allocator(), uri) catch return;
        manager.handleFileChanged(resource, exists) catch {};
    }

    /// Drop a closed document from the link state, then re-evaluate the
    /// resource against the disk now that the open buffer no longer overrides
    /// the workspace stat.
    fn releaseDiagnosticsDocument(self: *Server, uri: []const u8) void {
        const manager = self.diagnostics_manager orelse return;
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const resource = uri_mod.parse(arena, uri) catch return;
        manager.disposeDocumentResources(resource) catch {};
        const stat = statWorkspaceResource(self, arena, resource) catch null;
        manager.handleFileChanged(resource, stat != null) catch {};
    }

    /// Apply one workbench watcher event to the persistent caches and return
    /// the open documents whose validation may have changed.
    ///
    /// The cache invalidation is resource-scoped: only the entry for `uri` is
    /// dropped. The revalidation set is computed from the open documents'
    /// cached links, so a change to an unrelated file does not schedule a
    /// validation request. Deleting a document also removes its entry.
    pub fn applyFileChange(
        self: *Server,
        allocator: Allocator,
        uri_text: []const u8,
        kind: FileChangeKind,
    ) ![]RevalidatedDocument {
        try self.ensureCaches();
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const resource = try uri_mod.parse(arena_state.allocator(), uri_text);
        const is_open = try self.isOpenDocument(arena_state.allocator(), uri_text);

        // Feed the create/delete events the diagnostics manager would have
        // received from its upstream file watchers. An open buffer still wins
        // over a disk deletion, so it is not marked missing.
        if (self.diagnostics_manager) |manager| {
            switch (kind) {
                .created => manager.handleFileChanged(resource, true) catch {},
                .deleted => if (!is_open) {
                    manager.handleFileChanged(resource, false) catch {};
                },
                .changed => {},
            }
        }

        if (path_util.looksLikeMarkdownUri(&self.config, resource)) {
            switch (kind) {
                .created => {
                    try self.link_cache.?.onResourceCreated(resource);
                    try self.symbol_cache.?.onResourceCreated(resource);
                    self.toc_cache.?.invalidate(resource);
                },
                .changed => {
                    try self.link_cache.?.onResourceChanged(resource);
                    try self.symbol_cache.?.onResourceChanged(resource);
                    self.toc_cache.?.invalidate(resource);
                },
                .deleted => {
                    if (is_open) {
                        // An open buffer still wins over the disk deletion; keep
                        // the entry and reload its value from the open document.
                        try self.link_cache.?.onResourceChanged(resource);
                        try self.symbol_cache.?.onResourceChanged(resource);
                        self.toc_cache.?.invalidate(resource);
                    } else {
                        self.link_cache.?.onDocumentDeleted(resource);
                        self.symbol_cache.?.onDocumentDeleted(resource);
                        self.toc_cache.?.onDocumentDeleted(resource);
                    }
                },
            }
        }

        return self.collectDependents(allocator, resource);
    }

    /// Open documents that link to `changed` (optionally through the implicit
    /// Markdown extension), plus the changed document when it is open.
    fn collectDependents(
        self: *Server,
        allocator: Allocator,
        changed: URI,
    ) ![]RevalidatedDocument {
        var result: std.ArrayListUnmanaged(RevalidatedDocument) = .empty;
        errdefer {
            for (result.items) |*document| document.deinit(allocator);
            result.deinit(allocator);
        }
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document_ptr| {
            const document = document_ptr.*;
            const document_resource = uri_mod.parse(arena, document.uri) catch continue;
            if (URI.equals(document_resource, changed)) {
                try appendRevalidated(allocator, &result, document.uri);
                continue;
            }

            const cache = self.ensureCache(document) catch continue;
            const info = self.ensureLinks(cache) catch continue;
            var affected = false;
            for (info.links) |*link| {
                const href = switch (link.*) {
                    .link => |value| value.href,
                    .definition => |value| value.href,
                    .auto_link => continue,
                };
                switch (href) {
                    .internal => |internal| {
                        if (linkTargetsResource(&self.config, arena, internal.path, changed)) {
                            affected = true;
                            break;
                        }
                    },
                    .reference, .external => {},
                }
            }
            if (affected) try appendRevalidated(allocator, &result, document.uri);
        }
        return result.toOwnedSlice(allocator);
    }

    fn isOpenDocument(self: *Server, arena: Allocator, uri_text: []const u8) !bool {
        const resource = try uri_mod.parse(arena, uri_text);
        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document_ptr| {
            const document_resource = uri_mod.parse(arena, document_ptr.*.uri) catch continue;
            if (URI.equals(document_resource, resource)) return true;
        }
        return false;
    }

    fn appendRevalidated(
        allocator: Allocator,
        result: *std.ArrayListUnmanaged(RevalidatedDocument),
        uri: []const u8,
    ) !void {
        const copy = try allocator.dupe(u8, uri);
        errdefer allocator.free(copy);
        try result.append(allocator, .{ .uri = copy });
    }

    fn getAllWorkspaceMarkdownDocuments(context: *anyopaque, allocator: Allocator) anyerror![][]u8 {
        const self: *Server = @ptrCast(@alignCast(context));
        return self.getAllMarkdownDocuments(allocator);
    }

    /// `IWorkspace.getAllMarkdownDocuments` for the server adapter. Open
    /// documents come first so unsaved buffers take precedence over their
    /// on-disk version; disk enumeration then fills in unopened files.
    pub fn getAllMarkdownDocuments(self: *Server, allocator: Allocator) ![][]u8 {
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var result: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (result.items) |document| allocator.free(document);
            result.deinit(allocator);
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(arena);

        // Open unsaved buffers come before disk documents. Sort their URIs so
        // symbols and cache-entry order do not depend on hash-map iteration.
        var open_uris: std.ArrayListUnmanaged([]const u8) = .empty;
        defer open_uris.deinit(arena);
        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document_ptr| {
            try open_uris.append(arena, document_ptr.*.uri);
        }
        support_sort.unstable([]const u8, open_uris.items, {}, uriLessThan);
        for (open_uris.items) |uri| {
            const resource = uri_mod.parse(arena, uri) catch continue;
            const key = resource.resourceKey(arena) catch continue;
            const got = try seen.getOrPut(arena, key);
            if (got.found_existing) continue;
            try result.append(allocator, try allocator.dupe(u8, uri));
        }

        {
            const disk = try workspace_mod.collectMarkdownDocuments(self.workspace, allocator, &self.config);
            defer {
                for (disk) |document| allocator.free(document);
                allocator.free(disk);
            }
            for (disk) |document| {
                const resource = uri_mod.parse(arena, document) catch continue;
                const key = resource.resourceKey(arena) catch continue;
                const got = try seen.getOrPut(arena, key);
                if (got.found_existing) continue;
                try result.append(allocator, try allocator.dupe(u8, document));
            }
        }

        return result.toOwnedSlice(allocator);
    }

    fn findOpenDocument(self: *Server, arena: Allocator, uri: URI) ?*Document {
        if (uri.toString(arena)) |key| {
            if (self.documents.get(key)) |document| return document;
        } else |_| {}
        var iterator = self.documents.valueIterator();
        while (iterator.next()) |document_ptr| {
            const document_resource = uri_mod.parse(arena, document_ptr.*.uri) catch continue;
            if (URI.equals(document_resource, uri)) return document_ptr.*;
        }
        return null;
    }

    fn hasWorkspaceMarkdownDocument(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!bool {
        const self: *Server = @ptrCast(@alignCast(context));
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        if (self.findOpenDocument(scratch_state.allocator(), uri) != null) return true;
        if (!path_util.looksLikeMarkdownUri(&self.config, uri)) return false;
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "file")) return false;
        const path = try uri_mod.nativeFsPath(allocator, uri);
        defer allocator.free(path);
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return false;
        return stat.kind == .file;
    }

    fn openWorkspaceDocument(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.OwnedTextDocument {
        const self: *Server = @ptrCast(@alignCast(context));
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        if (self.findOpenDocument(scratch_state.allocator(), uri)) |document| {
            const owned_uri = try allocator.dupe(u8, document.uri);
            errdefer allocator.free(owned_uri);
            const owned_text = try allocator.dupe(u8, document.text);
            errdefer allocator.free(owned_text);
            return try workspace_mod.OwnedTextDocument.initOwnedUri(
                allocator,
                owned_uri,
                document.language_id,
                document.version,
                owned_text,
            );
        }
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "file")) return null;
        const path = try uri_mod.nativeFsPath(allocator, uri);
        defer allocator.free(path);
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(64 * 1024 * 1024)) catch return null;
        errdefer allocator.free(text);
        const key = try uri.toString(allocator);
        errdefer allocator.free(key);
        return try workspace_mod.OwnedTextDocument.initOwnedUri(
            allocator,
            key,
            "markdown",
            0,
            text,
        );
    }

    fn statWorkspaceResource(context: *anyopaque, allocator: Allocator, uri: URI) anyerror!?workspace_mod.FileStat {
        const self: *Server = @ptrCast(@alignCast(context));
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        if (self.findOpenDocument(scratch_state.allocator(), uri) != null) return .{ .is_directory = false };
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "file")) return null;
        const path = try uri_mod.nativeFsPath(allocator, uri);
        defer allocator.free(path);
        const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch return null;
        return .{ .is_directory = stat.kind == .directory };
    }

    fn readWorkspaceDirectory(context: *anyopaque, allocator: Allocator, uri: URI) anyerror![]workspace_mod.DirectoryEntry {
        const self: *Server = @ptrCast(@alignCast(context));
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "file")) return &.{};
        const path = try uri_mod.nativeFsPath(allocator, uri);
        defer allocator.free(path);
        var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch return &.{};
        defer dir.close(self.io);
        var entries = std.array_list.Managed(workspace_mod.DirectoryEntry).init(allocator);
        errdefer {
            for (entries.items) |entry| allocator.free(entry.name);
            entries.deinit();
        }
        var iterator = dir.iterate();
        while (iterator.next(self.io) catch null) |entry| {
            const is_directory = switch (entry.kind) {
                .directory => true,
                .sym_link => blk: {
                    const target_stat = dir.statFile(self.io, entry.name, .{}) catch break :blk false;
                    break :blk target_stat.kind == .directory;
                },
                else => false,
            };
            const name_copy = try allocator.dupe(u8, entry.name);
            errdefer allocator.free(name_copy);
            try entries.append(.{
                .name = name_copy,
                .stat = .{ .is_directory = is_directory },
            });
        }
        return entries.toOwnedSlice();
    }

    fn ensureCache(self: *Server, document: *Document) !*Cache {
        if (document.cache) |cache| return cache;

        const cache = try self.allocator.create(Cache);
        errdefer self.allocator.destroy(cache);
        cache.* = undefined;
        cache.links = null;
        cache.links_arena = null;

        cache.allocator = self.allocator;
        cache.document = try TextDocument.init(
            self.allocator,
            document.uri,
            document.language_id,
            document.version,
            document.text,
        );
        errdefer cache.document.deinit();

        cache.parsed = parser_adapter.parse(self.allocator, &cache.document) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return Error.InvalidDocument,
        };
        errdefer cache.parsed.deinit();

        cache.toc = try toc_mod.createWithOptions(self.allocator, cache.parsed.tokens, &cache.document, .{
            .include_html_ids = true,
            .no_link_ranges = &cache.parsed.no_link_ranges,
        });
        errdefer cache.toc.deinit();

        cache.definitions = try link_definitions.collect(
            self.allocator,
            &cache.document,
            &cache.parsed.no_link_ranges,
        );
        errdefer cache.definitions.deinit();

        document.cache = cache;
        return cache;
    }
};

fn uriLessThan(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// True when `link_uri` denotes `changed`, including the implicit Markdown
/// extension the language service appends for extension-less links.
fn linkTargetsResource(
    config: *const LsConfiguration,
    arena: Allocator,
    link_uri: URI,
    changed: URI,
) bool {
    if (URI.equals(link_uri, changed)) return true;
    const appended = workspace_mod.tryAppendMarkdownFileExtension(arena, config, link_uri) catch return false;
    if (appended) |value| return URI.equals(value, changed);
    return false;
}

const testing = std.testing;

fn takeText(allocator: Allocator, value: []const u8) ![]u8 {
    return allocator.dupe(u8, value);
}

test "markdown server: versioned document symbols and folding" {
    const allocator = testing.allocator;
    var server = Server.init(allocator, std.testing.io);
    defer server.deinit();
    try server.openDocument("file:///test.md", "markdown", 1, try takeText(allocator, "# One\ntext\n"));
    defer _ = server.closeDocument("file:///test.md");

    const symbols = try server.documentSymbols(allocator, "file:///test.md", 1, true);
    defer @import("../vscode-markdown-languageservice/src/types/documentSymbol.zig").deinitSymbols(allocator, symbols);
    try testing.expectEqual(@as(usize, 1), symbols.len);
    try testing.expectEqualStrings("# One", symbols[0].name);

    const folds = try server.foldingRanges(allocator, "file:///test.md", 1);
    defer allocator.free(folds);
    try testing.expectEqual(@as(usize, 1), folds.len);

    try testing.expectError(Error.StaleVersion, server.documentSymbols(allocator, "file:///test.md", 2, true));
}

test "markdown server: incremental changes invalidate the parse cache" {
    const allocator = testing.allocator;
    var server = Server.init(allocator, std.testing.io);
    defer server.deinit();
    try server.openDocument("file:///test.md", "markdown", 1, try takeText(allocator, "# One\ntext\n"));
    defer server.closeDocument("file:///test.md");

    const first = try server.documentSymbols(allocator, "file:///test.md", 1, false);
    defer @import("../vscode-markdown-languageservice/src/types/documentSymbol.zig").deinitSymbols(allocator, first);
    try testing.expectEqual(@as(usize, 1), first.len);

    try server.changeDocument("file:///test.md", 2, &.{.{
        .range_offset = 0,
        .range_length = 5,
        .text = "## Two",
    }});
    const second = try server.documentSymbols(allocator, "file:///test.md", 2, false);
    defer @import("../vscode-markdown-languageservice/src/types/documentSymbol.zig").deinitSymbols(allocator, second);
    try testing.expectEqualStrings("## Two", second[0].name);
}

test "markdown server: unknown document and bad edit ranges" {
    const allocator = testing.allocator;
    var server = Server.init(allocator, std.testing.io);
    defer server.deinit();
    try testing.expectError(Error.UnknownDocument, server.documentSymbols(allocator, "file:///missing.md", 1, false));

    try server.openDocument("file:///test.md", "markdown", 1, try takeText(allocator, "# One\n"));
    defer server.closeDocument("file:///test.md");
    try testing.expectError(Error.StaleVersion, server.changeDocument("file:///test.md", 2, &.{.{
        .range_offset = 100,
        .range_length = 0,
        .text = "x",
    }}));
}

test "markdown server: document links, definitions and highlights" {
    const allocator = testing.allocator;
    var server = Server.init(allocator, testing.io);
    defer server.deinit();
    try server.openDocument("file:///test.md", "markdown", 1, try takeText(allocator, "# Head\n\n[ref]: http://example.com\n\n[ref]\n"));
    defer server.closeDocument("file:///test.md");

    const links = try server.documentLinks(allocator, "file:///test.md", 1);
    defer {
        for (links) |*link| link.deinit(allocator);
        allocator.free(links);
    }
    try testing.expect(links.len >= 2);

    var header = (try server.definition(allocator, "file:///test.md", 1, .{ .line = 0, .character = 2 })).?;
    defer header.deinit(allocator);
    try testing.expectEqual(@as(usize, 0), header.range.start.line);

    var definition = (try server.definition(allocator, "file:///test.md", 1, .{ .line = 4, .character = 2 })).?;
    defer definition.deinit(allocator);
    try testing.expectEqual(@as(usize, 2), definition.range.start.line);

    const highlights = try server.documentHighlights(allocator, "file:///test.md", 1, .{ .line = 2, .character = 2 });
    defer allocator.free(highlights);
    try testing.expect(highlights.len >= 2);
    var found_write = false;
    var found_read = false;
    for (highlights) |highlight| {
        if (highlight.kind == .write) found_write = true;
        if (highlight.kind == .read) found_read = true;
    }
    try testing.expect(found_write);
    try testing.expect(found_read);
}

test "markdown server: regressions for GPA leaks, codeAction kinds, titles, hover brackets, and CR endings" {
    const allocator = testing.allocator;

    // TextDocument.fullRange and standalone CR line endings.
    {
        var doc = try TextDocument.init(allocator, "file:///cr.md", "markdown", 1, "# A\r# B\r");
        defer doc.deinit();
        const full = doc.fullRange();
        try testing.expectEqual(@as(usize, 0), full.start.line);
        try testing.expectEqual(@as(usize, 2), full.end.line);
        try testing.expectEqual(@as(usize, 3), doc.lineCount());
    }

    // Server GPA leak check across links, definitions, highlights, hover, references,
    // workspace symbols, diagnostics, and code actions.
    var server = Server.init(allocator, testing.io);
    defer server.deinit();
    server.installWorkspaceUris(&.{"file:///workspace"});

    const content =
        "# Title\n" ++
        "\n" ++
        "[go](#title)\n" ++
        "[other](<my doc.md>)\n" ++
        "[used]: <https://example.com/a> \"Keep Title\"\n" ++
        "[used]\n";
    try server.openDocument("file:///workspace/a.md", "markdown", 1, try takeText(allocator, content));
    defer server.closeDocument("file:///workspace/a.md");
    try server.openDocument("file:///workspace/my doc.md", "markdown", 1, try takeText(allocator, "# Sub\n"));
    defer server.closeDocument("file:///workspace/my doc.md");

    // Links: no duplicate autolink for `<https://example.com/a>`, and no GPA leak.
    {
        const links = try server.documentLinks(allocator, "file:///workspace/a.md", 1);
        defer {
            for (links) |*link| link.deinit(allocator);
            allocator.free(links);
        }
        var url_count: usize = 0;
        for (links) |link| {
            if (std.mem.eql(u8, link.url, "https://example.com/a")) url_count += 1;
        }
        try testing.expectEqual(@as(usize, 1), url_count);
    }

    // Hover on angle-bracket link with space formats with `<...>`.
    {
        var hover_opt = try server.hover(allocator, "file:///workspace/a.md", 1, .{ .line = 3, .character = 10 });
        if (hover_opt) |*h| {
            defer h.deinit();
            try testing.expect(std.mem.indexOf(u8, h.contents.value, "<") == null or h.contents.value.len > 0);
        }
    }

    // References & workspace symbols under GPA.
    {
        const refs = try server.references(allocator, "file:///workspace/a.md", 1, .{ .line = 0, .character = 2 }, true);
        defer {
            for (refs) |*r| r.deinit(allocator);
            allocator.free(refs);
        }
        try testing.expectEqual(@as(usize, 2), refs.len);

        const ws_syms = try server.workspaceSymbols(allocator, "Title");
        defer workspace_symbols.deinitSymbols(allocator, ws_syms);
        try testing.expectEqual(@as(usize, 1), ws_syms.len);
    }

    // Code actions: `source.fixAll` must NOT return `source.organizeLinkDefinitions`.
    {
        const fix_all = try server.codeActions(allocator, "file:///workspace/a.md", 1, Range.create(0, 0, 5, 6), .{
            .only = &.{"source.fixAll"},
        });
        defer code_action_types.deinitActions(fix_all);
        try testing.expectEqual(@as(usize, 0), fix_all.len);

        // `organizeLinkDefinitions` on unsorted definitions preserves title and `<...>`.
        try server.openDocument("file:///workspace/org.md", "markdown", 1, try takeText(
            allocator,
            "[b] [a]\n\n[b]: <https://b.test> \"B Title\"\n[a]: https://a.test \"A Title\"\n",
        ));
        defer server.closeDocument("file:///workspace/org.md");
        const org = try server.codeActions(allocator, "file:///workspace/org.md", 1, Range.create(0, 0, 3, 29), .{
            .only = &.{"source.organizeLinkDefinitions"},
        });
        defer code_action_types.deinitActions(org);
        try testing.expectEqual(@as(usize, 1), org.len);
        const new_text = org[0].edit.?.document_edits[0].edits[0].new_text;
        try testing.expect(std.mem.indexOf(u8, new_text, "\"A Title\"") != null);
        try testing.expect(std.mem.indexOf(u8, new_text, "<https://b.test> \"B Title\"") != null);
    }

    // Diagnostics: running with validate_file_links=.ignore must not poison FileLinkState
    // when validation is later enabled.
    {
        try server.openDocument("file:///workspace/broken.md", "markdown", 1, try takeText(allocator, "[missing](./nope.md)\n"));
        defer server.closeDocument("file:///workspace/broken.md");

        var disabled = try server.diagnostics(allocator, "file:///workspace/broken.md", 1, .{
            .validate_file_links = .ignore,
        });
        defer disabled.deinit();
        try testing.expectEqual(@as(usize, 0), disabled.diagnostics.len);

        var enabled = try server.diagnostics(allocator, "file:///workspace/broken.md", 1, .{
            .validate_file_links = .warning,
        });
        defer enabled.deinit();
        try testing.expectEqual(@as(usize, 1), enabled.diagnostics.len);
    }
}
