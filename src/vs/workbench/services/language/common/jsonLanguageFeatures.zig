// Workbench-owned JSON language features.
//
// Port of the client/provider wiring in
// `extensions/json-language-features/client/src/jsonClient.ts`, adapted to the
// terminal's in-process `jsonLanguageClient.zig` (no LSP connection, no
// vscode API). The workbench owns the client lifecycle, document
// synchronization, protocol conversion, language-feature provider
// registration and marker publication; the editor only exposes its model and
// applies edits returned through the registries.
//
// Terminal adaptations:
// - documents are synchronized from `TextModel` events instead of VS Code's
//   `workspace.onDidOpenTextDocument`/`onDidChangeTextDocument`;
// - the async continuation is delivered by the client's window dispatcher;
// - formatting providers are synchronous entry points like the other ported
//   `DocumentFormattingEditProvider`s and declare `requires_window_fiber` when
//   the client can block a request fiber.
//
// Document open/change/close ordering follows the old editor implementation:
// open on JSON-like language, incremental delta when the version advances by
// one, full replacement on flush/EOL change/version gap, close on language
// change away from JSON or document disposal.
const ITextModel = @import("../../../../editor/common/model.zig").ITextModel;
const std = @import("std");
const Allocator = std.mem.Allocator;

const json_language = @import("jsonLanguageClient.zig");
const editor_mod = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const EditorDocument = editor_mod.EditorDocument;
const Position = @import("../../../../editor/common/core/position.zig").Position;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const languages = @import("../../../../editor/common/languages.zig");
const completion = @import("../../../../editor/common/languages/completion.zig");
const selector_mod = @import("../../../../editor/common/languageSelector.zig");
const LanguageFeaturesService = @import("../../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
const markers = @import("../../../../platform/markers/common/markers.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;

pub fn isJsonLanguage(language_id: []const u8) bool {
    return std.mem.eql(u8, language_id, "json") or
        std.mem.eql(u8, language_id, "jsonc") or
        std.mem.eql(u8, language_id, "snippets");
}

const json_selector: selector_mod.Selector = .{ .list = &.{
    .{ .filter = .{ .language = "json" } },
    .{ .filter = .{ .language = "jsonc" } },
    .{ .filter = .{ .language = "snippets" } },
} };

fn jsonRangeToEditorRange(r: json_language.Range) Range {
    return Range.init(
        @as(usize, r.start.line) + 1,
        @as(usize, r.start.character) + 1,
        @as(usize, r.end.line) + 1,
        @as(usize, r.end.character) + 1,
    );
}

fn editorRangeToJsonRange(range: Range) json_language.Range {
    return json_language.Range.createCoords(
        @intCast(range.startLineNumber - 1),
        @intCast(range.startColumn - 1),
        @intCast(range.endLineNumber - 1),
        @intCast(range.endColumn - 1),
    );
}

fn convertDocumentSymbol(allocator: Allocator, symbol: json_language.DocumentSymbol) !languages.DocumentSymbol {
    const name = try allocator.dupe(u8, symbol.name);
    errdefer allocator.free(name);
    const detail = try allocator.dupe(u8, symbol.detail orelse "");
    errdefer allocator.free(detail);
    const tags = try allocator.alloc(u32, 0);
    errdefer allocator.free(tags);

    const children = try allocator.alloc(languages.DocumentSymbol, symbol.children.len);
    var converted: usize = 0;
    errdefer {
        for (children[0..converted]) |child| freeDocumentSymbolContents(allocator, child);
        allocator.free(children);
    }
    for (symbol.children, 0..) |child, index| {
        children[index] = try convertDocumentSymbol(allocator, child);
        converted += 1;
    }

    return .{
        .name = name,
        .detail = detail,
        // LSP SymbolKind is 1-based; VS Code editor SymbolKind is 0-based.
        .kind = @backingInt(symbol.kind) - 1,
        .tags = tags,
        .container_name = null,
        .range = jsonRangeToEditorRange(symbol.range),
        .selection_range = jsonRangeToEditorRange(symbol.selection_range),
        .children = children,
    };
}

fn convertDocumentSymbols(allocator: Allocator, symbols: []const json_language.DocumentSymbol) ![]languages.DocumentSymbol {
    const result = try allocator.alloc(languages.DocumentSymbol, symbols.len);
    var converted: usize = 0;
    errdefer {
        for (result[0..converted]) |symbol| freeDocumentSymbolContents(allocator, symbol);
        allocator.free(result);
    }
    for (symbols, 0..) |symbol, index| {
        result[index] = try convertDocumentSymbol(allocator, symbol);
        converted += 1;
    }
    return result;
}

fn freeDocumentSymbolContents(allocator: Allocator, symbol: languages.DocumentSymbol) void {
    allocator.free(symbol.name);
    allocator.free(symbol.detail);
    allocator.free(symbol.tags);
    if (symbol.container_name) |name| allocator.free(name);
    for (symbol.children) |child| freeDocumentSymbolContents(allocator, child);
    allocator.free(symbol.children);
}

fn mapCompletionKind(kind: ?json_language.CompletionItemKind) completion.CompletionItemKind {
    const k = kind orelse return .Text;
    return switch (k) {
        .Method => .Method,
        .Function => .Function,
        .Constructor => .Constructor,
        .Field => .Field,
        .Variable => .Variable,
        .Class => .Class,
        .Interface => .Interface,
        .Module => .Module,
        .Property => .Property,
        .Unit => .Unit,
        .Value => .Value,
        .Enum => .Enum,
        .Keyword => .Keyword,
        .Snippet => .Snippet,
        .Color => .Color,
        .File => .File,
        .Reference => .Reference,
        .Folder => .Folder,
        .EnumMember => .EnumMember,
        .Constant => .Constant,
        .Struct => .Struct,
        .Event => .Event,
        .Operator => .Operator,
        .TypeParameter => .TypeParameter,
        .Text => .Text,
    };
}

fn convertCompletion(allocator: Allocator, list: *const json_language.CompletionList) !completion.CompletionList {
    if (list.items.len == 0) return .{ .is_incomplete = list.is_incomplete };
    const result = try allocator.alloc(completion.CompletionItem, list.items.len);
    for (list.items, 0..) |item, index| {
        const label = try allocator.dupe(u8, item.label);
        const edit_text = if (item.text_edit) |te| te.new_text else (item.insert_text orelse item.label);
        const insert_text = try allocator.dupe(u8, edit_text);
        const range = if (item.text_edit) |te| jsonRangeToEditorRange(te.range) else null;
        const detail = if (item.detail) |d| try allocator.dupe(u8, d) else null;
        const documentation = if (item.documentation) |doc| try allocator.dupe(u8, doc.value) else null;
        const sort_text = if (item.sort_text) |s| try allocator.dupe(u8, s) else null;
        const filter_text = if (item.filter_text) |f| try allocator.dupe(u8, f) else null;
        const label_detail = if (item.label_details) |ld| if (ld.detail) |d| try allocator.dupe(u8, d) else null else null;
        const label_desc = if (item.label_details) |ld| if (ld.description) |d| try allocator.dupe(u8, d) else null else null;
        const rules: u32 = if (item.insert_text_format == .Snippet) @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet) else 0;
        result[index] = .{
            .label = label,
            .label_detail = label_detail,
            .label_description = label_desc,
            .insert_text = insert_text,
            .insert_text_rules = rules,
            .range = range,
            .kind = mapCompletionKind(item.kind),
            .detail = detail,
            .documentation = documentation,
            .sort_text = sort_text,
            .filter_text = filter_text,
        };
    }
    return .{ .items = result, .is_incomplete = list.is_incomplete };
}

fn convertTextEdits(allocator: Allocator, edits: []const json_language.TextEdit) ![]languages.TextEdit {
    const result = try allocator.alloc(languages.TextEdit, edits.len);
    var initialized: usize = 0;
    errdefer {
        for (result[0..initialized]) |edit| allocator.free(edit.text);
        allocator.free(result);
    }
    for (edits, 0..) |edit, index| {
        result[index] = .{
            .range = jsonRangeToEditorRange(edit.range),
            .text = try allocator.dupe(u8, edit.new_text),
        };
        initialized += 1;
    }
    return result;
}

fn convertHover(allocator: Allocator, model: ITextModel, position: Position, result: *const json_language.Hover) !?languages.Hover {
    if (result.contents.len == 0) return null;
    var text_buf: std.ArrayList(u8) = .empty;
    errdefer text_buf.deinit(allocator);
    for (result.contents) |content| {
        if (content.value.len == 0) continue;
        if (text_buf.items.len > 0) try text_buf.appendSlice(allocator, "\n\n");
        try text_buf.appendSlice(allocator, content.value);
    }
    if (text_buf.items.len == 0) {
        text_buf.deinit(allocator);
        return null;
    }
    const range = if (result.range) |value|
        jsonRangeToEditorRange(value)
    else if (model.getWordAtPosition(position)) |word_value| blk: {
        var word = word_value;
        defer word.deinit();
        break :blk Range.init(position.lineNumber, word.startColumn, position.lineNumber, word.endColumn);
    } else null;
    const contents = try allocator.alloc(languages.IMarkdownString, 1);
    contents[0] = .{ .value = try text_buf.toOwnedSlice(allocator) };
    return .{ .contents = contents, .range = range };
}

const HoverRequest = struct {
    allocator: Allocator,
    model: ITextModel,
    position: Position,
    client: *json_language.Client,
    id: u32 = 0,
    callback: languages.HoverCallback,

    fn ready(context: *anyopaque, result: ?*const json_language.Hover) void {
        const self: *HoverRequest = @ptrCast(@alignCast(context));
        if (result) |hover| {
            if (convertHover(self.allocator, self.model, self.position, hover) catch null) |converted| {
                self.callback.complete(self.callback.context, converted);
                return;
            }
        }
        self.callback.complete(self.callback.context, null);
    }

    fn cancel(context: *anyopaque) void {
        const self: *HoverRequest = @ptrCast(@alignCast(context));
        self.client.cancel(self.id);
    }
};

/// One open JSON document tracked by the service. Owns only its URI and
/// request state; the shared editor document and model are borrowed for the
/// time the listeners are registered.
const Document = struct {
    owner: *JsonLanguageFeatures,
    shared: *EditorDocument,
    uri: ?[]u8 = null,
    version: u32 = 0,
    diagnostic_request: ?u32 = null,
    content_listener: ?usize = null,
    language_listener: ?usize = null,
    dispose_listener: ?usize = null,
    error_count: usize = 0,
    warning_count: usize = 0,

    fn open(self: *Document) void {
        const owner = self.owner;
        const client = owner.client orelse return;
        if (self.uri != null) return;
        const model = self.shared.model;
        const language = model.getLanguageId();
        if (!isJsonLanguage(language)) return;
        const uri = std_uri.resourceKey(owner.allocator, model.uri()) catch return;
        const version = model.getVersionId();
        var text = model.getValue(.TextDefined, false) catch {
            owner.allocator.free(uri);
            return;
        };
        defer text.deinit();
        const owned = json_language.OwnedTextBuffer.fromString(client.allocator, &text) catch {
            owner.allocator.free(uri);
            return;
        };
        client.openDocumentOwned(uri, language, version, owned) catch {
            owner.allocator.free(uri);
            return;
        };
        self.uri = uri;
        self.version = version;
        self.requestDiagnostics();
    }

    fn close(self: *Document) void {
        const uri = self.uri orelse return;
        if (self.diagnostic_request) |id| if (self.owner.client) |client| client.cancel(id);
        self.diagnostic_request = null;
        if (self.owner.client) |client| client.didClose(uri) catch |err| std.log.warn("JSON close failed: {s}", .{@errorName(err)});
        self.publishDiagnostics(&.{});
        self.owner.allocator.free(uri);
        self.uri = null;
        self.error_count = 0;
        self.warning_count = 0;
        self.clearMessages();
    }

    fn syncFull(self: *Document) void {
        const client = self.owner.client orelse return;
        const uri = self.uri orelse return;
        const model = self.shared.model;
        const version = model.getVersionId();
        var text = model.getValue(.TextDefined, false) catch return;
        defer text.deinit();
        const owned = json_language.OwnedTextBuffer.fromString(client.allocator, &text) catch return;
        client.replaceDocumentOwned(uri, version, owned) catch return;
        self.version = version;
        self.requestDiagnostics();
    }

    fn contentChanged(event: @import("../../../../editor/common/textModelEvents.zig").InternalModelContentChangeEvent, self: *Document) anyerror!void {
        if (self.uri == null) {
            self.open();
            return;
        }
        const client = self.owner.client orelse return;
        const uri = self.uri.?;
        const model = self.shared.model;
        const change = event.contentChangedEvent;
        if (change.isEolChange or change.isFlush or @as(i64, self.version) + 1 != change.versionId) {
            self.syncFull();
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
        defer arena.deinit();
        const edits = try arena.allocator().alloc(json_language.ContentChange, change.changes.items.len);
        for (change.changes.items, 0..) |item, index| {
            const range = item.range;
            edits[index] = .{
                .range = json_language.Range.createCoords(
                    @intCast(range.startLineNumber - 1),
                    @intCast(range.startColumn - 1),
                    @intCast(range.endLineNumber - 1),
                    @intCast(range.endColumn - 1),
                ),
                .range_offset = item.rangeOffset,
                .range_length = item.rangeLength,
                .text = item.text.items,
            };
        }
        try client.didChangeContent(uri, model.getVersionId(), edits);
        self.version = model.getVersionId();
        self.requestDiagnostics();
    }

    fn languageChanged(_: @import("../../../../editor/common/textModelEvents.zig").ModelLanguageChangedEvent, self: *Document) anyerror!void {
        if (isJsonLanguage(self.shared.model.getLanguageId())) {
            self.open();
        } else {
            self.close();
        }
    }

    fn willDispose(_: void, self: *Document) anyerror!void {
        self.owner.detachDocumentState(self);
    }

    fn requestDiagnostics(self: *Document) void {
        const client = self.owner.client orelse return;
        const uri = self.uri orelse return;
        if (self.diagnostic_request) |id| client.cancel(id);
        self.diagnostic_request = client.requestDiagnostics(uri, .{
            .context = self,
            .complete = diagnosticsReady,
        }) catch null;
    }

    fn diagnosticsReady(context: *anyopaque, diagnostics_opt: ?[]const json_language.Diagnostic) void {
        const self: *Document = @ptrCast(@alignCast(context));
        self.diagnostic_request = null;
        const diagnostics = diagnostics_opt orelse return;
        if (self.uri == null or self.version != self.shared.model.getVersionId()) return;
        self.error_count = 0;
        self.warning_count = 0;
        var first_message: ?[]const u8 = null;
        for (diagnostics) |diagnostic| {
            if (diagnostic.severity == .Error) {
                self.error_count += 1;
                if (first_message == null) first_message = diagnostic.message;
            } else if (diagnostic.severity == .Warning) {
                self.warning_count += 1;
                if (first_message == null) first_message = diagnostic.message;
            }
        }
        self.publishDiagnostics(diagnostics);
        if (first_message) |message_text| {
            var buf: [512]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "JSON {d} error(s), {d} warning(s): {s}", .{ self.error_count, self.warning_count, message_text }) catch "";
            self.shared.notifyViews(.{ .message = text });
        } else self.clearMessages();
    }

    fn publishDiagnostics(self: *Document, diagnostics: []const json_language.Diagnostic) void {
        const service = self.owner.markers orelse return;
        const uri_text = self.uri orelse return;
        const uri = std.Uri.parse(uri_text) catch return;
        var resource = markers.Resource.fromUri(self.owner.allocator, uri) catch return;
        defer resource.deinit(self.owner.allocator);

        var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
        defer arena.deinit();
        var data = std.array_list.Managed(markers.MarkerData).init(arena.allocator());
        for (diagnostics) |diagnostic| {
            const severity = switch (diagnostic.severity) {
                .Error => markers.MarkerSeverity.Error,
                .Warning => markers.MarkerSeverity.Warning,
                .Information => markers.MarkerSeverity.Info,
                .Hint => markers.MarkerSeverity.Hint,
            };
            data.append(.{
                .severity = severity,
                .message = diagnostic.message,
                .source = "json",
                .start_line_number = @intCast(diagnostic.range.start.line + 1),
                .start_column = @intCast(diagnostic.range.start.character + 1),
                .end_line_number = @intCast(diagnostic.range.end.line + 1),
                .end_column = @intCast(diagnostic.range.end.character + 1),
                .model_version_id = self.shared.model.getVersionId(),
                .origin = "json",
            }) catch continue;
        }
        service.changeOne("json", resource, data.items, null) catch {};
    }

    fn clearMessages(self: *Document) void {
        self.shared.notifyViews(.{ .clear_message_prefix = "JSON " });
    }

    fn deinit(self: *Document) void {
        self.close();
        const model = self.shared.model;
        if (self.content_listener) |id| model.removeDidChangeContentListener(id);
        if (self.language_listener) |id| model.removeDidChangeLanguageListener(id);
        if (self.dispose_listener) |id| self.shared.on_will_dispose.unlisten(id);
        self.owner.allocator.destroy(self);
    }
};

const CompletionRequest = struct {
    allocator: Allocator,
    client: *json_language.Client,
    id: u32 = undefined,
    callback: ?completion.CompletionRequest.Callback = null,
    callback_context: *anyopaque = undefined,
    result: ?anyerror!completion.CompletionList = null,

    fn ready(context: *anyopaque, list_opt: ?*const json_language.CompletionList) void {
        const self: *CompletionRequest = @ptrCast(@alignCast(context));
        self.result = if (list_opt) |list|
            convertCompletion(self.allocator, list)
        else
            completion.CompletionList{};
        if (self.callback) |callback| callback(self.callback_context, self, self.result.?);
    }

    fn subscribe(context: *anyopaque, callback_context: *anyopaque, callback: completion.CompletionRequest.Callback) void {
        const self: *CompletionRequest = @ptrCast(@alignCast(context));
        self.callback = callback;
        self.callback_context = callback_context;
        if (self.result) |result| callback(callback_context, self, result);
    }

    fn cancel(context: *anyopaque) void {
        const self: *CompletionRequest = @ptrCast(@alignCast(context));
        self.client.cancel(self.id);
    }
};

const SymbolRequest = struct {
    allocator: Allocator,
    /// The shared document is retained until the reply is delivered or the
    /// request is cancelled, so closing the editor cannot free the model or
    /// the URI while the client still references them.
    document: *EditorDocument,
    uri: []const u8,
    client: *json_language.Client,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.DocumentSymbolCallback,

    fn cancel(context: *anyopaque) void {
        const self: *SymbolRequest = @ptrCast(@alignCast(context));
        self.client.cancel(self.id);
        if (self.active) {
            self.active = false;
            self.document.release();
        }
    }

    fn ready(context: *anyopaque, symbols_opt: ?[]const json_language.DocumentSymbol) void {
        const self: *SymbolRequest = @ptrCast(@alignCast(context));
        const doc = self.document;
        // The consumer may dispose the outline arena that owns this request
        // from inside the completion callback, so clear the active flag before
        // invoking it and only keep stack-local state afterwards.
        const release = self.active;
        self.active = false;
        const symbols = if (symbols_opt != null and
            doc.model.getVersionId() == self.version and
            isJsonLanguage(doc.model.getLanguageId()))
            symbols_opt.?
        else
            &.{};
        const converted = convertDocumentSymbols(self.allocator, symbols) catch &.{};
        self.callback.complete(self.callback.context, converted);
        if (release) doc.release();
    }
};

pub const JsonLanguageFeatures = struct {
    allocator: Allocator,
    features: ?*LanguageFeaturesService,
    markers: ?*MarkerService,
    client: ?*json_language.Client = null,
    documents: std.array_list.Managed(*Document),
    model_added: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    /// Payload arena for synchronous hover results, matching the former
    /// editor-local provider's retained scratch space.
    scratch: std.heap.ArenaAllocator,
    completion_registration: ?IDisposable = null,
    hover_registration: ?IDisposable = null,
    symbol_registration: ?IDisposable = null,
    formatting_registration: ?IDisposable = null,
    range_formatting_registration: ?IDisposable = null,

    pub fn create(allocator: Allocator, features: ?*LanguageFeaturesService, marker_service: ?*MarkerService) !*JsonLanguageFeatures {
        const self = try allocator.create(JsonLanguageFeatures);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .features = features,
            .markers = marker_service,
            .documents = std.array_list.Managed(*Document).init(allocator),
            .scratch = std.heap.ArenaAllocator.init(allocator),
        };
        self.registerProviders();
        return self;
    }

    pub fn deinit(self: *JsonLanguageFeatures) void {
        if (self.model_added) |listener| listener.dispose();
        self.model_added = null;
        self.unregisterProviders();
        while (self.documents.items.len > 0) {
            self.detachDocumentState(self.documents.items[self.documents.items.len - 1]);
        }
        self.documents.deinit();
        self.scratch.deinit();
        self.allocator.destroy(self);
    }

    /// Attaches the shared in-process client. Open documents are re-opened
    /// with the new client; provider flags that depend on the window fiber are
    /// re-registered.
    pub fn setClient(self: *JsonLanguageFeatures, client: ?*json_language.Client) void {
        if (self.client == client) return;
        for (self.documents.items) |doc| doc.close();
        self.client = client;
        self.unregisterProviders();
        // Provider registration synchronously notifies outline consumers, which
        // may immediately request symbols. Open the tracked documents first so
        // that the new provider can answer that initial request.
        for (self.documents.items) |doc| doc.open();
        self.registerProviders();
    }

    pub fn dispatchResponses(self: *JsonLanguageFeatures, wait: bool) bool {
        const client = self.client orelse return false;
        return client.dispatchResponses(wait);
    }

    pub fn setMarkerService(self: *JsonLanguageFeatures, marker_service: ?*MarkerService) void {
        self.markers = marker_service;
        for (self.documents.items) |doc| if (doc.uri != null) doc.requestDiagnostics();
    }

    /// Tracks a shared editor document. Idempotent for split views of the same
    /// document.
    pub fn attachDocument(self: *JsonLanguageFeatures, shared: *EditorDocument) void {
        for (self.documents.items) |existing| {
            if (existing.shared == shared) return;
        }
        const doc = self.allocator.create(Document) catch return;
        doc.* = .{ .owner = self, .shared = shared };
        doc.content_listener = shared.model.onDidChangeContentWithContextId(doc, Document.contentChanged) catch null;
        doc.language_listener = shared.model.listenDidChangeLanguage(doc, Document.languageChanged) catch null;
        doc.dispose_listener = shared.on_will_dispose.listen(doc, Document.willDispose) catch null;
        self.documents.append(doc) catch {
            doc.deinit();
            return;
        };
        doc.open();
    }

    fn detachDocumentState(self: *JsonLanguageFeatures, doc: *Document) void {
        for (self.documents.items, 0..) |candidate, index| {
            if (candidate != doc) continue;
            _ = self.documents.orderedRemove(index);
            break;
        }
        doc.deinit();
    }

    pub fn refreshDiagnostics(self: *JsonLanguageFeatures) void {
        for (self.documents.items) |doc| {
            if (doc.uri != null) doc.requestDiagnostics();
        }
    }

    pub fn errorCount(self: *const JsonLanguageFeatures, shared: *EditorDocument) usize {
        for (self.documents.items) |doc| {
            if (doc.shared == shared) return doc.error_count;
        }
        return 0;
    }

    pub fn warningCount(self: *const JsonLanguageFeatures, shared: *EditorDocument) usize {
        for (self.documents.items) |doc| {
            if (doc.shared == shared) return doc.warning_count;
        }
        return 0;
    }

    fn documentForModel(self: *JsonLanguageFeatures, model: ITextModel) ?*Document {
        for (self.documents.items) |doc| {
            if (doc.shared.model.interface().eql(model)) return doc;
        }
        return null;
    }

    fn registerProviders(self: *JsonLanguageFeatures) void {
        const features = self.features orelse return;
        const interactive = self.client != null and self.client.?.hasWindow();
        if (self.client != null) {
            self.hover_registration = features.hover_provider.register(.{ .list = &.{
                .{ .filter = .{ .language = "json" } },
                .{ .filter = .{ .language = "jsonc" } },
                .{ .filter = .{ .language = "snippets" } },
            } }, .{
                .context = self,
                .provide_hover = provideHover,
                .request_hover = requestHover,
            }) catch null;
        }
        self.completion_registration = features.completion_provider.register(json_selector, .{
            .context = self,
            .provide_completion_items = provideCompletion,
            .provide_completion_items_deferred = if (interactive) provideCompletionDeferred else null,
            .trigger_characters = &.{ "\"", ":" },
        }) catch null;
        self.symbol_registration = features.document_symbol_provider.register(json_selector, .{
            .context = self,
            .display_name = "JSON",
            .provide_document_symbols = provideDocumentSymbols,
            .request_document_symbols = requestDocumentSymbols,
        }) catch null;
        self.formatting_registration = features.document_formatting_edit_provider.register(json_selector, .{
            .context = self,
            .display_name = "JSON",
            .requires_window_fiber = interactive,
            .provide_document_formatting_edits = provideFormattingEdits,
        }) catch null;
        self.range_formatting_registration = features.document_range_formatting_edit_provider.register(json_selector, .{
            .context = self,
            .display_name = "JSON",
            .requires_window_fiber = interactive,
            .provide_document_range_formatting_edits = provideRangeFormattingEdits,
        }) catch null;
    }

    fn unregisterProviders(self: *JsonLanguageFeatures) void {
        inline for ([_]*?IDisposable{
            &self.completion_registration,
            &self.hover_registration,
            &self.symbol_registration,
            &self.formatting_registration,
            &self.range_formatting_registration,
        }) |slot| {
            if (slot.*) |registration| registration.dispose();
            slot.* = null;
        }
    }

    fn openDocumentFor(self: *JsonLanguageFeatures, model: ITextModel) ?struct { doc: *Document, client: *json_language.Client } {
        const doc = self.documentForModel(model) orelse return null;
        if (doc.uri == null) return null;
        const client = self.client orelse return null;
        return .{ .doc = doc, .client = client };
    }

    fn provideHover(context: *anyopaque, model: ITextModel, position: Position, _: CancellationToken, _: ?*const languages.HoverContext) anyerror!?languages.Hover {
        const self: *JsonLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return null;
        if (found.doc.version != model.getVersionId()) {
            found.doc.syncFull();
            if (found.doc.uri == null) return null;
        }
        _ = self.scratch.reset(.retain_capacity);
        const result = found.client.hover(found.doc.uri.?, @intCast(position.lineNumber - 1), @intCast(position.column -| 1)) catch return null;
        const hover = result orelse return null;
        defer {
            var owned = hover;
            owned.deinit(found.client.allocator);
        }
        return convertHover(self.scratch.allocator(), model, position, &hover);
    }

    fn requestHover(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, token: CancellationToken, _: ?*const languages.HoverContext, callback: languages.HoverCallback) anyerror!?IDisposable {
        const self: *JsonLanguageFeatures = @ptrCast(@alignCast(context));
        try token.throwIfCancellationRequested();
        const found = self.openDocumentFor(model) orelse {
            callback.complete(callback.context, null);
            return null;
        };
        if (found.doc.version != model.getVersionId()) {
            found.doc.syncFull();
            if (found.doc.uri == null) {
                callback.complete(callback.context, null);
                return null;
            }
        }
        const request = try allocator.create(HoverRequest);
        request.* = .{ .allocator = allocator, .model = model, .position = position, .client = found.client, .callback = callback };
        request.id = found.client.requestHover(
            found.doc.uri.?,
            @intCast(position.lineNumber - 1),
            @intCast(position.column -| 1),
            .{ .context = request, .complete = HoverRequest.ready },
        ) catch {
            callback.complete(callback.context, null);
            return null;
        };
        return .{ .context = request, .disposeFn = HoverRequest.cancel };
    }

    fn provideCompletion(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, _: completion.CompletionContext, token: CancellationToken) anyerror!completion.CompletionList {
        const self: *JsonLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return .{};
        try token.throwIfCancellationRequested();
        if (found.doc.version != model.getVersionId()) {
            found.doc.syncFull();
            if (found.doc.uri == null) return .{};
        }
        var list = try found.client.completion(found.doc.uri.?, @intCast(position.lineNumber - 1), @intCast(position.column -| 1));
        defer list.deinit(found.client.allocator);
        return convertCompletion(allocator, &list);
    }

    fn provideCompletionDeferred(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, _: completion.CompletionContext, token: CancellationToken) anyerror!?completion.CompletionRequest {
        const self: *JsonLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return null;
        try token.throwIfCancellationRequested();
        if (found.doc.version != model.getVersionId()) {
            found.doc.syncFull();
            if (found.doc.uri == null) return null;
        }
        const request = try allocator.create(CompletionRequest);
        request.* = .{ .allocator = allocator, .client = found.client };
        request.id = try found.client.requestCompletion(
            found.doc.uri.?,
            @intCast(position.lineNumber - 1),
            @intCast(position.column -| 1),
            .{ .context = request, .complete = CompletionRequest.ready },
        );
        return .{ .context = request, .on_complete = CompletionRequest.subscribe, .cancel = CompletionRequest.cancel };
    }

    fn provideDocumentSymbols(context: *anyopaque, allocator: Allocator, model: ITextModel, _: CancellationToken) anyerror![]languages.DocumentSymbol {
        const self: *JsonLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return &.{};
        if (found.doc.version != model.getVersionId()) {
            found.doc.syncFull();
            if (found.doc.uri == null) return &.{};
        }
        const symbols = found.client.documentSymbols(found.doc.uri.?) catch return &.{};
        defer {
            for (symbols) |*symbol| symbol.deinit(found.client.allocator);
            found.client.allocator.free(symbols);
        }
        return convertDocumentSymbols(allocator, symbols);
    }

    fn requestDocumentSymbols(context: *anyopaque, arena: Allocator, model: ITextModel, callback: languages.DocumentSymbolCallback) anyerror!?IDisposable {
        const self: *JsonLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return null;
        if (found.doc.version != model.getVersionId()) {
            found.doc.syncFull();
            if (found.doc.uri == null) return null;
        }
        const uri = try arena.dupe(u8, found.doc.uri.?);
        const request = try arena.create(SymbolRequest);
        request.* = .{
            .allocator = arena,
            .document = found.doc.shared,
            .uri = uri,
            .client = found.client,
            .version = model.getVersionId(),
            .callback = callback,
        };
        request.id = try found.client.requestDocumentSymbols(uri, .{ .context = request, .complete = SymbolRequest.ready });
        found.doc.shared.retain();
        return .{ .context = request, .disposeFn = SymbolRequest.cancel };
    }

    fn provideFormattingEdits(context: *anyopaque, allocator: Allocator, model: ITextModel, options: languages.FormattingOptions, token: CancellationToken) anyerror![]languages.TextEdit {
        const self: *JsonLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return &.{};
        try token.throwIfCancellationRequested();
        if (found.doc.version != model.getVersionId()) {
            found.doc.syncFull();
            if (found.doc.uri == null) return &.{};
        }
        const edits = found.client.formattingWithToken(found.doc.uri.?, options.tab_size, options.insert_spaces, token) catch return &.{};
        defer {
            for (edits) |*edit| edit.deinit(found.client.allocator);
            found.client.allocator.free(edits);
        }
        return convertTextEdits(allocator, edits);
    }

    fn provideRangeFormattingEdits(context: *anyopaque, allocator: Allocator, model: ITextModel, range: Range, options: languages.FormattingOptions, token: CancellationToken) anyerror![]languages.TextEdit {
        const self: *JsonLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return &.{};
        try token.throwIfCancellationRequested();
        if (found.doc.version != model.getVersionId()) {
            found.doc.syncFull();
            if (found.doc.uri == null) return &.{};
        }
        const edits = found.client.rangeFormatting(found.doc.uri.?, editorRangeToJsonRange(range), .{ .tab_size = options.tab_size, .insert_spaces = options.insert_spaces, .insert_final_newline = false, .keep_lines = false }, token) catch return &.{};
        defer {
            for (edits) |*edit| edit.deinit(found.client.allocator);
            found.client.allocator.free(edits);
        }
        return convertTextEdits(allocator, edits);
    }
};
