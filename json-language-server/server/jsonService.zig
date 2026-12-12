// Port of `vscode/extensions/json-language-features/server/src/jsonServer.ts`.
//
// Native in-process adaptation: direct Zig methods with native UTF-8 types,
// refcounted immutable `DocumentSnapshot` and `ServiceInstance` so cooperative
// fibers suspended in schema I/O never see freed memory when edits or
// configuration changes arrive. Contains no I/O, no LSP framing, and no
// process/socket code; schema loading is injected via `SchemaRequestService`.

const std = @import("std");
const lsp = @import("lsp");
const Allocator = std.mem.Allocator;
const jsonc = @import("../jsonc-parser/src/main.zig");
pub const ls_mod = @import("../vscode-json-languageservice/src/jsonLanguageService.zig");
const cache_mod = @import("languageModelCache.zig");

pub const DocumentSnapshot = cache_mod.DocumentSnapshot;
pub const LanguageModelCache = cache_mod.LanguageModelCache;
pub const TextDocument = ls_mod.TextDocument;
pub const ContentChange = ls_mod.text_document.ContentChange;
pub const JSONDocument = ls_mod.JSONDocument;
pub const LanguageService = ls_mod.LanguageService;
pub const Position = ls_mod.Position;
pub const Range = ls_mod.Range;
pub const Diagnostic = ls_mod.Diagnostic;
pub const CompletionList = ls_mod.CompletionList;
pub const Hover = ls_mod.Hover;
pub const DocumentSymbol = ls_mod.DocumentSymbol;
pub const SymbolInformation = ls_mod.SymbolInformation;
pub const Color = ls_mod.Color;
pub const ColorInformation = ls_mod.ColorInformation;
pub const ColorPresentation = ls_mod.ColorPresentation;
pub const FoldingRange = ls_mod.FoldingRange;
pub const SelectionRange = ls_mod.SelectionRange;
pub const DocumentLink = ls_mod.DocumentLink;
pub const CodeAction = ls_mod.types.CodeAction;
pub const TextEdit = ls_mod.TextEdit;
pub const FormattingOptions = ls_mod.FormattingOptions;
pub const SortOptions = ls_mod.SortOptions;
pub const JSONLanguageStatus = ls_mod.JSONLanguageStatus;
pub const SchemaConfiguration = ls_mod.types.SchemaConfiguration;
pub const SchemaRequestService = ls_mod.SchemaRequestService;
pub const WorkspaceContextService = ls_mod.WorkspaceContextService;
pub const SeverityLevel = ls_mod.types.SeverityLevel;
pub const DocumentLanguageSettings = ls_mod.DocumentLanguageSettings;
pub const ClientCapabilities = ls_mod.ClientCapabilities;

pub const JsonServiceOptions = struct {
    snippet_support: bool = true,
    hierarchical_document_symbols: bool = true,
    validate_enable: bool = true,
    format_enable: bool = true,
    format_keep_lines: bool = false,
    comments_severity: ?SeverityLevel = null,
    trailing_commas_severity: ?SeverityLevel = null,
    schema_validation_severity: ?SeverityLevel = null,
    schema_request_severity: ?SeverityLevel = null,
    result_limit: usize = 5001,
    json_folding_limit: usize = 5001,
    jsonc_folding_limit: usize = 5001,
    json_color_decorator_limit: usize = 5001,
    jsonc_color_decorator_limit: usize = 5001,
    formatter_max_edits: usize = 10000,
};

pub const JsonSchemaSetting = struct {
    url: ?[]const u8 = null,
    file_match: ?[]const []const u8 = null,
    schema: ?jsonc.JsonValue = null,
    folder_uri: ?[]const u8 = null,
};

pub const SchemaAssociation = struct {
    uri: []const u8,
    file_match: []const []const u8,
    folder_uri: ?[]const u8 = null,
};

const OwnedSchemaSetting = struct {
    url: ?[]u8 = null,
    file_match: ?[][]u8 = null,
    schema: ?jsonc.JsonValue = null,
    folder_uri: ?[]u8 = null,

    fn deinit(self: *OwnedSchemaSetting, allocator: Allocator) void {
        if (self.url) |u| allocator.free(u);
        if (self.file_match) |fm| {
            for (fm) |p| allocator.free(p);
            allocator.free(fm);
        }
        if (self.schema) |*s| s.deinit(allocator);
        if (self.folder_uri) |fu| allocator.free(fu);
    }

    fn cloneFrom(allocator: Allocator, src: JsonSchemaSetting) Allocator.Error!OwnedSchemaSetting {
        const url = if (src.url) |u| try allocator.dupe(u8, u) else null;
        errdefer if (url) |u| allocator.free(u);
        const folder_uri = if (src.folder_uri) |fu| try allocator.dupe(u8, fu) else null;
        errdefer if (folder_uri) |fu| allocator.free(fu);
        var file_match: ?[][]u8 = null;
        errdefer if (file_match) |fm| {
            for (fm) |p| allocator.free(p);
            allocator.free(fm);
        };
        if (src.file_match) |fm| {
            const list = try allocator.alloc([]u8, fm.len);
            var built: usize = 0;
            errdefer {
                for (list[0..built]) |p| allocator.free(p);
                allocator.free(list);
            }
            for (fm, 0..) |p, i| {
                list[i] = try allocator.dupe(u8, p);
                built = i + 1;
            }
            file_match = list;
        }
        const schema_copy: ?jsonc.JsonValue = if (src.schema) |s| try cloneJsonValue(allocator, s) else null;
        return .{
            .url = url,
            .file_match = file_match,
            .schema = schema_copy,
            .folder_uri = folder_uri,
        };
    }
};

const OwnedAssociation = struct {
    uri: []u8,
    file_match: [][]u8,
    folder_uri: ?[]u8 = null,

    fn deinit(self: *OwnedAssociation, allocator: Allocator) void {
        allocator.free(self.uri);
        for (self.file_match) |p| allocator.free(p);
        allocator.free(self.file_match);
        if (self.folder_uri) |fu| allocator.free(fu);
    }
};

/// Refcounted `LanguageService` instance so cooperative fibers suspended in
/// `SchemaRequestService` keep a stable schema service while configuration or
/// schema resets swap in a fresh instance for subsequent requests.
pub const ServiceInstance = struct {
    allocator: Allocator,
    refs: usize = 1,
    ls: LanguageService,

    pub fn create(allocator: Allocator, params: ls_mod.LanguageServiceParams) !*ServiceInstance {
        const inst = try allocator.create(ServiceInstance);
        errdefer allocator.destroy(inst);
        inst.* = .{
            .allocator = allocator,
            .refs = 1,
            .ls = try ls_mod.getLanguageService(allocator, params),
        };
        return inst;
    }

    pub fn retain(self: *ServiceInstance) *ServiceInstance {
        self.refs += 1;
        return self;
    }

    pub fn release(self: *ServiceInstance) void {
        std.debug.assert(self.refs > 0);
        self.refs -= 1;
        if (self.refs == 0) {
            self.ls.deinit();
            self.allocator.destroy(self);
        }
    }
};

const DefaultWorkspaceContext = struct {
    fn resolve(_: *anyopaque, allocator: Allocator, relative_path: []const u8, resource: []const u8) Allocator.Error![]u8 {
        return ls_mod.uri.resolveRelativePath(allocator, relative_path, resource);
    }

    fn interface(self: *@This()) WorkspaceContextService {
        return .{
            .context = self,
            .resolveRelativePathFn = resolve,
        };
    }
};

/// Borrowed textDocument endpoint. The owner keeps the server alive through
/// each request. Results use the caller's allocator and native deinit methods.
pub const TextDocumentService = struct {
    server: *JsonService,
    /// Monotonic timestamp supplied by the worker for model cache expiry.
    now_ms: i64 = 0,

    pub fn didOpen(self: TextDocumentService, params: lsp.DidOpenTextDocumentParams) !void {
        const doc = params.text_document;
        try self.server.openDocumentCopy(doc.uri, doc.language_id, doc.version, doc.text);
    }

    pub fn didChange(self: TextDocumentService, params: lsp.DidChangeTextDocumentParams) !void {
        const doc = params.text_document;
        const current = self.server.documentVersion(doc.uri) orelse return error.UnknownDocument;
        if (doc.version <= current) return error.StaleVersion;
        _ = try self.server.changeDocument(doc.uri, doc.version, params.content_changes);
    }

    pub fn didClose(self: TextDocumentService, params: lsp.DidCloseTextDocumentParams) void {
        self.server.closeDocument(params.text_document.uri);
    }

    fn checkVersion(self: TextDocumentService, uri: []const u8, version: ?i64) !void {
        const expected = version orelse return;
        const current = self.server.documentVersion(uri) orelse return error.UnknownDocument;
        if (current != expected) return error.StaleVersion;
    }

    pub fn documentSymbol(self: TextDocumentService, allocator: Allocator, params: lsp.DocumentParams) ![]DocumentSymbol {
        const uri = params.text_document.uri;
        try self.checkVersion(uri, params.version);
        return self.server.findDocumentSymbols(allocator, uri, self.now_ms);
    }

    pub fn foldingRange(self: TextDocumentService, allocator: Allocator, params: lsp.DocumentParams) ![]FoldingRange {
        const uri = params.text_document.uri;
        try self.checkVersion(uri, params.version);
        return self.server.getFoldingRanges(allocator, uri);
    }

    pub fn documentLink(self: TextDocumentService, allocator: Allocator, params: lsp.DocumentParams) ![]DocumentLink {
        const uri = params.text_document.uri;
        try self.checkVersion(uri, params.version);
        return self.server.findLinks(allocator, uri, self.now_ms);
    }

    pub fn diagnostic(self: TextDocumentService, allocator: Allocator, params: lsp.DocumentParams) ![]Diagnostic {
        const uri = params.text_document.uri;
        try self.checkVersion(uri, params.version);
        return self.server.validateDocument(allocator, uri, self.now_ms);
    }

    pub fn hover(self: TextDocumentService, allocator: Allocator, params: lsp.TextDocumentPositionParams) !?Hover {
        const uri = params.text_document.uri;
        try self.checkVersion(uri, params.version);
        return self.server.doHover(allocator, uri, params.position, self.now_ms);
    }

    pub fn completion(self: TextDocumentService, allocator: Allocator, params: lsp.TextDocumentPositionParams) !CompletionList {
        const uri = params.text_document.uri;
        try self.checkVersion(uri, params.version);
        return self.server.doComplete(allocator, uri, params.position, self.now_ms);
    }
};

pub const JsonService = struct {
    allocator: Allocator,
    request_service: ?SchemaRequestService,
    workspace_context_storage: DefaultWorkspaceContext = .{},
    options: JsonServiceOptions,
    ls_instance: *ServiceInstance,
    documents: std.StringHashMapUnmanaged(*DocumentSnapshot) = .empty,
    model_cache: LanguageModelCache,
    schema_settings: std.ArrayListUnmanaged(OwnedSchemaSetting) = .empty,
    schema_associations: std.ArrayListUnmanaged(OwnedAssociation) = .empty,
    validate_content_counter: u64 = 0,

    pub fn textDocument(self: *JsonService) TextDocumentService {
        return .{ .server = self };
    }

    pub fn init(allocator: Allocator, request_service: ?SchemaRequestService, options: JsonServiceOptions) !*JsonService {
        const self = try allocator.create(JsonService);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .request_service = request_service,
            .options = options,
            .ls_instance = undefined,
            .model_cache = LanguageModelCache.init(allocator, 10, 60),
        };
        errdefer self.model_cache.deinit();
        self.ls_instance = try self.createServiceInstance();
        errdefer self.ls_instance.release();
        try self.applyConfigurationTo(self.ls_instance, null);
        return self;
    }

    pub fn deinit(self: *JsonService) void {
        var it = self.documents.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.*.release();
        }
        self.documents.deinit(self.allocator);
        self.model_cache.deinit();
        for (self.schema_settings.items) |*s| s.deinit(self.allocator);
        self.schema_settings.deinit(self.allocator);
        for (self.schema_associations.items) |*a| a.deinit(self.allocator);
        self.schema_associations.deinit(self.allocator);
        self.ls_instance.release();
        self.allocator.destroy(self);
    }

    pub fn setRequestService(self: *JsonService, request_service: ?SchemaRequestService) void {
        self.request_service = request_service;
        self.ls_instance.ls.json_schema_service.setRequestService(request_service);
    }

    fn createServiceInstance(self: *JsonService) !*ServiceInstance {
        return ServiceInstance.create(self.allocator, .{
            .schema_request_service = self.request_service,
            .workspace_context = self.workspace_context_storage.interface(),
            .contributions = &.{},
            .client_capabilities = .{
                .completion_documentation_markdown = true,
                .completion_commit_characters_support = true,
                .completion_label_details_support = true,
                .completion_snippet_support = self.options.snippet_support,
                .hover_markdown = true,
            },
        });
    }

    pub fn retainLanguageService(self: *JsonService) *ServiceInstance {
        return self.ls_instance.retain();
    }

    pub fn openDocument(
        self: *JsonService,
        uri: []const u8,
        language_id: []const u8,
        version: i64,
        content_allocator: Allocator,
        owned_buffer: std.ArrayListUnmanaged(u8),
    ) !void {
        var doc = try TextDocument.fromOwnedBuffer(self.allocator, uri, language_id, version, content_allocator, owned_buffer);
        errdefer doc.deinit();
        const snap = try DocumentSnapshot.create(self.allocator, doc);
        errdefer snap.release();
        try self.putDocument(uri, snap);
    }

    pub fn openDocumentCopy(self: *JsonService, uri: []const u8, language_id: []const u8, version: i64, text: []const u8) !void {
        var doc = try TextDocument.create(self.allocator, uri, language_id, version, text);
        errdefer doc.deinit();
        const snap = try DocumentSnapshot.create(self.allocator, doc);
        errdefer snap.release();
        try self.putDocument(uri, snap);
    }

    fn putDocument(self: *JsonService, uri: []const u8, snap: *DocumentSnapshot) !void {
        if (self.documents.getPtr(uri)) |existing| {
            existing.*.release();
            existing.* = snap;
        } else {
            const key = try self.allocator.dupe(u8, uri);
            errdefer self.allocator.free(key);
            try self.documents.put(self.allocator, key, snap);
        }
    }

    pub fn changeDocument(self: *JsonService, uri: []const u8, version: i64, changes: []const ContentChange) !bool {
        const slot = self.documents.getPtr(uri) orelse return false;
        const current = slot.*;
        // If the only other reference is the model cache entry for this URI, no
        // in-flight fiber holds `current`; drop the about-to-be-stale cache entry
        // so we can apply the incremental delta in place without cloning the buffer.
        if (current.refs == 2 and self.model_cache.holdsSnapshot(uri, current)) {
            self.model_cache.onDocumentRemoved(uri);
        }
        if (current.refs == 1) {
            // Fast path: no in-flight fibers reference this snapshot.
            current.invalidateParsed();
            try current.text_doc.update(changes, version);
            return true;
        }
        // Copy-on-write so suspended fibers keep reading the immutable previous version.
        var cloned_doc = try current.text_doc.clone(self.allocator);
        errdefer cloned_doc.deinit();
        try cloned_doc.update(changes, version);
        const new_snap = try DocumentSnapshot.create(self.allocator, cloned_doc);
        slot.* = new_snap;
        current.release();
        return true;
    }

    pub fn replaceDocument(
        self: *JsonService,
        uri: []const u8,
        version: i64,
        content_allocator: Allocator,
        owned_buffer: std.ArrayListUnmanaged(u8),
    ) !bool {
        const slot = self.documents.getPtr(uri) orelse {
            var buf = owned_buffer;
            buf.deinit(content_allocator);
            return false;
        };
        const current = slot.*;
        if (current.refs == 2 and self.model_cache.holdsSnapshot(uri, current)) {
            self.model_cache.onDocumentRemoved(uri);
        }
        if (current.refs == 1) {
            current.invalidateParsed();
            current.text_doc.replaceOwnedBuffer(version, content_allocator, owned_buffer);
            return true;
        }
        var new_doc = try TextDocument.fromOwnedBuffer(self.allocator, current.text_doc.uri, current.text_doc.language_id, version, content_allocator, owned_buffer);
        errdefer new_doc.deinit();
        const new_snap = try DocumentSnapshot.create(self.allocator, new_doc);
        slot.* = new_snap;
        current.release();
        return true;
    }

    pub fn closeDocument(self: *JsonService, uri: []const u8) void {
        self.model_cache.onDocumentRemoved(uri);
        if (self.documents.fetchRemove(uri)) |removed| {
            self.allocator.free(removed.key);
            removed.value.release();
        }
    }

    pub fn retainDocument(self: *JsonService, uri: []const u8) ?*DocumentSnapshot {
        const snap = self.documents.get(uri) orelse return null;
        return snap.retain();
    }

    pub fn documentVersion(self: *const JsonService, uri: []const u8) ?i64 {
        const snap = self.documents.get(uri) orelse return null;
        return snap.text_doc.version;
    }

    pub fn openDocumentUris(self: *const JsonService, allocator: Allocator) ![][]u8 {
        var out: std.ArrayListUnmanaged([]u8) = .empty;
        errdefer {
            for (out.items) |u| allocator.free(u);
            out.deinit(allocator);
        }
        var it = self.documents.keyIterator();
        while (it.next()) |k| {
            try out.append(allocator, try allocator.dupe(u8, k.*));
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn configure(self: *JsonService, options: JsonServiceOptions, schemas: ?[]const JsonSchemaSetting) !void {
        self.options = options;
        if (schemas) |list| {
            for (self.schema_settings.items) |*s| s.deinit(self.allocator);
            self.schema_settings.clearRetainingCapacity();
            for (list) |item| {
                try self.schema_settings.append(self.allocator, try OwnedSchemaSetting.cloneFrom(self.allocator, item));
            }
        }
        try self.rebuildOrConfigureService();
    }

    pub fn setSchemaAssociations(self: *JsonService, associations: []const SchemaAssociation) !void {
        for (self.schema_associations.items) |*a| a.deinit(self.allocator);
        self.schema_associations.clearRetainingCapacity();
        for (associations) |assoc| {
            const uri_copy = try self.allocator.dupe(u8, assoc.uri);
            errdefer self.allocator.free(uri_copy);
            const fm = try self.allocator.alloc([]u8, assoc.file_match.len);
            var built: usize = 0;
            errdefer {
                for (fm[0..built]) |p| self.allocator.free(p);
                self.allocator.free(fm);
            }
            for (assoc.file_match, 0..) |p, i| {
                fm[i] = try self.allocator.dupe(u8, p);
                built = i + 1;
            }
            const folder_uri = if (assoc.folder_uri) |fu| try self.allocator.dupe(u8, fu) else null;
            errdefer if (folder_uri) |fu| self.allocator.free(fu);
            try self.schema_associations.append(self.allocator, .{
                .uri = uri_copy,
                .file_match = fm,
                .folder_uri = folder_uri,
            });
        }
        try self.rebuildOrConfigureService();
    }

    pub fn resetSchemas(self: *JsonService, uris: []const []const u8) !bool {
        if (self.ls_instance.refs > 1) {
            // Another fiber is suspended in schema I/O: swap in a fresh instance
            // so we never mutate the active arena under the suspended fiber.
            const next = try self.createServiceInstance();
            errdefer next.release();
            try self.applyConfigurationTo(next, null);
            self.ls_instance.release();
            self.ls_instance = next;
            return true;
        }
        var changed = false;
        for (uris) |u| {
            if (self.ls_instance.ls.resetSchema(u)) changed = true;
        }
        return changed;
    }

    pub fn onWatchedFilesChanged(self: *JsonService, uris: []const []const u8) !bool {
        return self.resetSchemas(uris);
    }

    pub fn pruneModelCache(self: *JsonService, now_ms: i64) void {
        self.model_cache.pruneExpired(now_ms);
    }

    fn rebuildOrConfigureService(self: *JsonService) !void {
        if (self.ls_instance.refs == 1 and
            self.ls_instance.ls.json_completion.client_capabilities.completion_snippet_support == self.options.snippet_support)
        {
            try self.applyConfigurationTo(self.ls_instance, null);
            return;
        }
        const next = try self.createServiceInstance();
        errdefer next.release();
        try self.applyConfigurationTo(next, null);
        self.ls_instance.release();
        self.ls_instance = next;
    }

    fn applyConfigurationTo(self: *const JsonService, inst: *ServiceInstance, extra: ?SchemaConfiguration) !void {
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        var list: std.ArrayListUnmanaged(SchemaConfiguration) = .empty;
        for (self.schema_associations.items) |assoc| {
            try list.append(sa, .{
                .uri = assoc.uri,
                .file_match = assoc.file_match,
                .folder_uri = assoc.folder_uri,
            });
        }
        for (self.schema_settings.items, 0..) |setting, index| {
            var uri_opt: ?[]const u8 = setting.url;
            if (uri_opt == null and setting.schema != null) {
                if (setting.schema.? == .object) {
                    if (setting.schema.?.object.get("id")) |id_val| {
                        if (id_val == .string) uri_opt = id_val.string;
                    }
                }
                if (uri_opt == null) {
                    uri_opt = try std.fmt.allocPrint(sa, "vscode://schemas/custom/{d}", .{index});
                }
            }
            if (uri_opt) |u| {
                try list.append(sa, .{
                    .uri = u,
                    .file_match = if (setting.file_match) |fm| fm else null,
                    .schema = setting.schema,
                    .folder_uri = setting.folder_uri,
                });
            }
        }
        if (extra) |e| {
            try list.append(sa, e);
        }

        try inst.ls.configure(.{
            .validate = self.options.validate_enable,
            .allow_comments = true,
            .schemas = list.items,
        });
    }

    fn isCommentsAllowedLanguage(language_id: []const u8) bool {
        return std.mem.eql(u8, language_id, "jsonc") or std.mem.eql(u8, language_id, "snippets");
    }

    pub fn validateSnapshot(self: *JsonService, allocator: Allocator, snap: *DocumentSnapshot, inst: *ServiceInstance, now_ms: i64) ![]Diagnostic {
        if (!self.options.validate_enable or snap.text_doc.getText().len == 0) {
            return allocator.alloc(Diagnostic, 0);
        }
        const json_doc = try self.model_cache.get(&inst.ls, snap, now_ms);
        const allow_jsonc = isCommentsAllowedLanguage(snap.text_doc.language_id);
        const doc_settings = DocumentLanguageSettings{
            .comments = self.options.comments_severity orelse if (allow_jsonc) .ignore else .@"error",
            .trailing_commas = self.options.trailing_commas_severity orelse if (allow_jsonc) .warning else .@"error",
            .schema_validation = self.options.schema_validation_severity,
            .schema_request = self.options.schema_request_severity,
        };
        return inst.ls.doValidation(allocator, &snap.text_doc, json_doc, doc_settings, null);
    }

    pub fn validateDocument(self: *JsonService, allocator: Allocator, uri: []const u8, now_ms: i64) ![]Diagnostic {
        const snap = self.retainDocument(uri) orelse return allocator.alloc(Diagnostic, 0);
        defer snap.release();
        const inst = self.retainLanguageService();
        defer inst.release();
        return self.validateSnapshot(allocator, snap, inst, now_ms);
    }

    /// Validates arbitrary content against `schema_uri` using a service-owned
    /// monotonic temporary URI and an isolated temporary `ServiceInstance` so
    /// the active configuration is never mutated.
    pub fn validateContent(self: *JsonService, allocator: Allocator, schema_uri: []const u8, content: []const u8) ![]Diagnostic {
        if (!self.options.validate_enable or content.len == 0) {
            return allocator.alloc(Diagnostic, 0);
        }
        const id = self.validate_content_counter;
        self.validate_content_counter += 1;
        const doc_uri = try std.fmt.allocPrint(allocator, "vscode://schemas/temp/{d}", .{id});
        defer allocator.free(doc_uri);

        var temp_doc = try TextDocument.create(allocator, doc_uri, "json", 1, content);
        defer temp_doc.deinit();

        const temp_inst = try self.createServiceInstance();
        defer temp_inst.release();
        const match_arr = [_][]const u8{doc_uri};
        try self.applyConfigurationTo(temp_inst, .{
            .uri = schema_uri,
            .file_match = &match_arr,
        });

        var json_doc = try temp_inst.ls.parseJSONDocument(&temp_doc);
        defer json_doc.deinit();

        const doc_settings = DocumentLanguageSettings{
            .comments = self.options.comments_severity orelse .@"error",
            .trailing_commas = self.options.trailing_commas_severity orelse .@"error",
            .schema_validation = self.options.schema_validation_severity,
            .schema_request = self.options.schema_request_severity,
        };
        return temp_inst.ls.doValidation(allocator, &temp_doc, &json_doc, doc_settings, null);
    }

    pub fn doCompleteSnapshot(self: *JsonService, allocator: Allocator, snap: *DocumentSnapshot, inst: *ServiceInstance, position: Position, now_ms: i64) !CompletionList {
        const json_doc = try self.model_cache.get(&inst.ls, snap, now_ms);
        return inst.ls.doComplete(allocator, &snap.text_doc, position, json_doc);
    }

    pub fn doComplete(self: *JsonService, allocator: Allocator, uri: []const u8, position: Position, now_ms: i64) !CompletionList {
        const snap = self.retainDocument(uri) orelse return .{};
        defer snap.release();
        const inst = self.retainLanguageService();
        defer inst.release();
        return self.doCompleteSnapshot(allocator, snap, inst, position, now_ms);
    }

    pub fn doHoverSnapshot(self: *JsonService, allocator: Allocator, snap: *DocumentSnapshot, inst: *ServiceInstance, position: Position, now_ms: i64) !?Hover {
        const json_doc = try self.model_cache.get(&inst.ls, snap, now_ms);
        return inst.ls.doHover(allocator, &snap.text_doc, position, json_doc);
    }

    pub fn doHover(self: *JsonService, allocator: Allocator, uri: []const u8, position: Position, now_ms: i64) !?Hover {
        const snap = self.retainDocument(uri) orelse return null;
        defer snap.release();
        const inst = self.retainLanguageService();
        defer inst.release();
        return self.doHoverSnapshot(allocator, snap, inst, position, now_ms);
    }

    pub fn findDocumentSymbolsSnapshot(self: *JsonService, allocator: Allocator, snap: *DocumentSnapshot, inst: *ServiceInstance, now_ms: i64) ![]DocumentSymbol {
        const json_doc = try self.model_cache.get(&inst.ls, snap, now_ms);
        return inst.ls.findDocumentSymbols2(allocator, &snap.text_doc, json_doc, .{ .result_limit = self.options.result_limit });
    }

    pub fn findDocumentSymbols(self: *JsonService, allocator: Allocator, uri: []const u8, now_ms: i64) ![]DocumentSymbol {
        const snap = self.retainDocument(uri) orelse return allocator.alloc(DocumentSymbol, 0);
        defer snap.release();
        const inst = self.retainLanguageService();
        defer inst.release();
        return self.findDocumentSymbolsSnapshot(allocator, snap, inst, now_ms);
    }

    pub fn findDocumentSymbolsFlat(self: *JsonService, allocator: Allocator, uri: []const u8, now_ms: i64) ![]SymbolInformation {
        const snap = self.retainDocument(uri) orelse return allocator.alloc(SymbolInformation, 0);
        defer snap.release();
        const inst = self.retainLanguageService();
        defer inst.release();
        const json_doc = try self.model_cache.get(&inst.ls, snap, now_ms);
        return inst.ls.findDocumentSymbols(allocator, &snap.text_doc, json_doc, .{ .result_limit = self.options.result_limit });
    }

    pub fn getCodeActions(self: *JsonService, allocator: Allocator, uri: []const u8) ![]CodeAction {
        if (!self.documents.contains(uri)) return allocator.alloc(CodeAction, 0);
        const out = try allocator.alloc(CodeAction, 1);
        errdefer allocator.free(out);
        out[0] = .{
            .title = try allocator.dupe(u8, "Sort JSON"),
            .kind = .source_sort,
            .edits = &.{},
        };
        return out;
    }

    pub fn formatSnapshot(self: *const JsonService, allocator: Allocator, snap: *DocumentSnapshot, range: ?Range, options_in: FormattingOptions) ![]TextEdit {
        if (!self.options.format_enable) return allocator.alloc(TextEdit, 0);
        var opts = options_in;
        opts.keep_lines = self.options.format_keep_lines;
        const full_range = Range.create(Position.create(0, 0), snap.text_doc.positionAt(snap.text_doc.getText().len));
        const edits = try LanguageService.format(allocator, &snap.text_doc, range orelse full_range, opts);
        if (edits.len > self.options.formatter_max_edits) {
            defer {
                for (edits) |*e| e.deinit(allocator);
                allocator.free(edits);
            }
            const new_text = try TextDocument.applyEdits(allocator, &snap.text_doc, edits);
            errdefer allocator.free(new_text);
            const collapsed = try allocator.alloc(TextEdit, 1);
            collapsed[0] = TextEdit.replace(full_range, new_text);
            return collapsed;
        }
        return edits;
    }

    pub fn format(self: *JsonService, allocator: Allocator, uri: []const u8, range: ?Range, options_in: FormattingOptions) ![]TextEdit {
        const snap = self.retainDocument(uri) orelse return allocator.alloc(TextEdit, 0);
        defer snap.release();
        return self.formatSnapshot(allocator, snap, range, options_in);
    }

    pub fn findDocumentColorsSnapshot(self: *JsonService, allocator: Allocator, snap: *DocumentSnapshot, inst: *ServiceInstance, now_ms: i64) ![]ColorInformation {
        const json_doc = try self.model_cache.get(&inst.ls, snap, now_ms);
        const limit = if (isCommentsAllowedLanguage(snap.text_doc.language_id))
            self.options.jsonc_color_decorator_limit
        else
            self.options.json_color_decorator_limit;
        return inst.ls.findDocumentColors(allocator, &snap.text_doc, json_doc, .{ .result_limit = limit });
    }

    pub fn findDocumentColors(self: *JsonService, allocator: Allocator, uri: []const u8, now_ms: i64) ![]ColorInformation {
        const snap = self.retainDocument(uri) orelse return allocator.alloc(ColorInformation, 0);
        defer snap.release();
        const inst = self.retainLanguageService();
        defer inst.release();
        return self.findDocumentColorsSnapshot(allocator, snap, inst, now_ms);
    }

    pub fn getColorPresentations(allocator: Allocator, color: Color, range: Range) ![]ColorPresentation {
        return LanguageService.getColorPresentations(allocator, color, range);
    }

    pub fn getFoldingRanges(self: *JsonService, allocator: Allocator, uri: []const u8) ![]FoldingRange {
        const snap = self.retainDocument(uri) orelse return allocator.alloc(FoldingRange, 0);
        defer snap.release();
        const limit = if (isCommentsAllowedLanguage(snap.text_doc.language_id))
            self.options.jsonc_folding_limit
        else
            self.options.json_folding_limit;
        return LanguageService.getFoldingRanges(allocator, &snap.text_doc, .{ .range_limit = limit });
    }

    pub fn getSelectionRanges(self: *JsonService, allocator: Allocator, uri: []const u8, positions: []const Position, now_ms: i64) ![]SelectionRange {
        const snap = self.retainDocument(uri) orelse return allocator.alloc(SelectionRange, 0);
        defer snap.release();
        const inst = self.retainLanguageService();
        defer inst.release();
        const json_doc = try self.model_cache.get(&inst.ls, snap, now_ms);
        return LanguageService.getSelectionRanges(allocator, &snap.text_doc, positions, json_doc);
    }

    pub fn findLinks(self: *JsonService, allocator: Allocator, uri: []const u8, now_ms: i64) ![]DocumentLink {
        const snap = self.retainDocument(uri) orelse return allocator.alloc(DocumentLink, 0);
        defer snap.release();
        const inst = self.retainLanguageService();
        defer inst.release();
        const json_doc = try self.model_cache.get(&inst.ls, snap, now_ms);
        return LanguageService.findLinks(allocator, &snap.text_doc, json_doc);
    }

    pub fn getLanguageStatus(self: *JsonService, allocator: Allocator, uri: []const u8, now_ms: i64) !JSONLanguageStatus {
        const snap = self.retainDocument(uri) orelse return .{};
        defer snap.release();
        const inst = self.retainLanguageService();
        defer inst.release();
        const json_doc = try self.model_cache.get(&inst.ls, snap, now_ms);
        return inst.ls.getLanguageStatus(allocator, &snap.text_doc, json_doc);
    }

    pub fn sort(self: *JsonService, allocator: Allocator, uri: []const u8, options: SortOptions) ![]TextEdit {
        const snap = self.retainDocument(uri) orelse return allocator.alloc(TextEdit, 0);
        defer snap.release();
        return LanguageService.sort(allocator, &snap.text_doc, options);
    }
};

pub fn cloneJsonValue(allocator: Allocator, value: jsonc.JsonValue) Allocator.Error!jsonc.JsonValue {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .number => |n| .{ .number = n },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |arr| blk: {
            const items = try allocator.alloc(jsonc.JsonValue, arr.len);
            var built: usize = 0;
            errdefer {
                for (items[0..built]) |*it| it.deinit(allocator);
                allocator.free(items);
            }
            for (arr, 0..) |item, i| {
                items[i] = try cloneJsonValue(allocator, item);
                built = i + 1;
            }
            break :blk .{ .array = items };
        },
        .object => |obj| blk: {
            var map: std.StringArrayHashMapUnmanaged(jsonc.JsonValue) = .empty;
            errdefer {
                var it = map.iterator();
                while (it.next()) |e| {
                    allocator.free(e.key_ptr.*);
                    e.value_ptr.deinit(allocator);
                }
                map.deinit(allocator);
            }
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(k);
                var v = try cloneJsonValue(allocator, entry.value_ptr.*);
                errdefer v.deinit(allocator);
                try map.put(allocator, k, v);
            }
            break :blk .{ .object = map };
        },
    };
}

/// Converts a `std.json.Value` (from existing workbench configuration settings)
/// into a `jsonc.JsonValue` for inline schemas in `json.schemas`.
pub fn jsonValueFromStdJson(allocator: Allocator, value: std.json.Value) Allocator.Error!jsonc.JsonValue {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .number = @floatFromInt(i) },
        .float => |f| .{ .number = f },
        .number_string => |s| .{ .number = std.fmt.parseFloat(f64, s) catch 0.0 },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array => |arr| blk: {
            const items = try allocator.alloc(jsonc.JsonValue, arr.items.len);
            var built: usize = 0;
            errdefer {
                for (items[0..built]) |*it| it.deinit(allocator);
                allocator.free(items);
            }
            for (arr.items, 0..) |item, i| {
                items[i] = try jsonValueFromStdJson(allocator, item);
                built = i + 1;
            }
            break :blk .{ .array = items };
        },
        .object => |obj| blk: {
            var map: std.StringArrayHashMapUnmanaged(jsonc.JsonValue) = .empty;
            errdefer {
                var it = map.iterator();
                while (it.next()) |e| {
                    allocator.free(e.key_ptr.*);
                    e.value_ptr.deinit(allocator);
                }
                map.deinit(allocator);
            }
            var it = obj.iterator();
            while (it.next()) |entry| {
                const k = try allocator.dupe(u8, entry.key_ptr.*);
                errdefer allocator.free(k);
                var v = try jsonValueFromStdJson(allocator, entry.value_ptr.*);
                errdefer v.deinit(allocator);
                try map.put(allocator, k, v);
            }
            break :blk .{ .object = map };
        },
    };
}
