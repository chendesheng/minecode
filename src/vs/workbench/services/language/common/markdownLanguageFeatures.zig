// Workbench-owned native Markdown language features.
//
// Port of the client/provider wiring in
// `extensions/markdown-language-features/src/languageFeatures/` and the
// document-synchronization responsibilities of
// `vscode-markdown-languageserver/src/server.ts`, adapted to the in-process
// `markdownLanguageClient.zig` (no LSP connection, no Node).
//
// The workbench owns the client lifecycle, document synchronization, native
// type conversion and provider registration. The editor only exposes its model
// and applies results through the shared registries.
//
// Terminal adaptations:
// - documents are synchronized from `TextModel` events instead of VS Code's
//   workspace document events;
// - the async continuation is delivered by the client's window dispatcher;
// - the client starts lazily on the first attached Markdown document;
// - rename and link-definition code actions use the same async request
//   contract as the structural providers; rename edits and code-action
//   workspace edits are converted from service ranges (zero-based UTF-8 byte
//   columns) to editor ranges (one-based).

const ITextModel = @import("../../../../editor/common/model.zig").ITextModel;
const Editor = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const markdown_language = @import("markdownLanguageClient.zig");
const editor_mod = @import("../../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig");
const EditorDocument = editor_mod.EditorDocument;
const Range = @import("../../../../editor/common/core/range.zig").Range;
const Position = @import("../../../../editor/common/core/position.zig").Position;
const languages = @import("../../../../editor/common/languages.zig");
const completion = @import("../../../../editor/common/languages/completion.zig");
const selector_mod = @import("../../../../editor/common/languageSelector.zig");
const LanguageFeaturesService = @import("../../../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const CancellationToken = @import("../../../../base/common/cancellation.zig").CancellationToken;
const IDisposable = @import("../../../../base/common/lifecycle.zig").IDisposable;
const std_uri = @import("../../../../base/common/stdUri.zig");
const Window = @import("../../../../base/common/windowDispatch.zig");
const time_compat = @import("../../../../base/common/timeCompat.zig");
const diagnostics_mod = @import("markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/diagnostics.zig");
const service_rename = @import("markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/rename.zig");
const service_workspace_edit = @import("markdownLanguageService/vscode-markdown-languageservice/src/util/editBuilder.zig");
const service_uri = @import("markdownLanguageService/vscode-markdown-languageservice/src/util/uri.zig");
const service_workspace_mod = @import("markdownLanguageService/vscode-markdown-languageservice/src/workspace.zig");
const code_action_types = @import("markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/codeActions/codeActionTypes.zig");
const ServicePosition = @import("markdownLanguageService/vscode-markdown-languageservice/src/types/position.zig").Position;
const ServiceRange = @import("markdownLanguageService/vscode-markdown-languageservice/src/types/range.zig").Range;
const service_document_symbol = @import("markdownLanguageService/vscode-markdown-languageservice/src/types/documentSymbol.zig");
const ServiceDocumentSymbol = service_document_symbol.DocumentSymbol;
const paste_drop_providers = @import("../../../../../extensions/markdown-language-features/src/languageFeatures/pasteDropProviders.zig");
const service_path_completions = @import("markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/pathCompletions.zig");
const service_folding = @import("markdownLanguageService/vscode-markdown-languageservice/src/types/foldingRange.zig");
const ServiceFoldingRange = service_folding.FoldingRange;
const ServiceFoldingRangeKind = service_folding.FoldingRangeKind;

pub fn isMarkdownLanguage(language_id: []const u8) bool {
    for ([_][]const u8{ "markdown", "prompt", "instructions", "chatagent", "skill" }) |language| {
        if (std.mem.eql(u8, language_id, language)) return true;
    }
    return false;
}

const markdown_selector: selector_mod.Selector = .{ .list = &.{
    .{ .filter = .{ .language = "markdown" } },
    .{ .filter = .{ .language = "prompt" } },
    .{ .filter = .{ .language = "instructions" } },
    .{ .filter = .{ .language = "chatagent" } },
    .{ .filter = .{ .language = "skill" } },
} };

fn serviceRangeToEditor(range: @import("markdownLanguageService/vscode-markdown-languageservice/src/types/range.zig").Range) Range {
    return Range.init(
        range.start.line + 1,
        range.start.character + 1,
        range.end.line + 1,
        range.end.character + 1,
    );
}

fn editorRangeToService(range: Range) ServiceRange {
    return .{
        .start = .{ .line = range.startLineNumber - 1, .character = range.startColumn - 1 },
        .end = .{ .line = range.endLineNumber - 1, .character = range.endColumn - 1 },
    };
}

fn editorPositionToService(position: Position) ServicePosition {
    return .{ .line = position.lineNumber - 1, .character = position.column - 1 };
}

/// Parse a URI string for a `languages.WorkspaceEdit` resource. `std.Uri`
/// borrows its components, so the text is copied into the same arena that
/// owns the converted edit.
fn parseEditorUri(arena: Allocator, text: []const u8) !std.Uri {
    const copy = try arena.dupe(u8, text);
    return std.Uri.parse(copy) catch error.InvalidUri;
}

/// Convert the service-owned `WorkspaceEdit` into the editor contract. Text
/// columns are the same zero-based UTF-8 byte columns the service uses, so the
/// only translation is line/column + 1.
fn convertWorkspaceEdit(arena: Allocator, source: service_workspace_edit.WorkspaceEdit) !languages.WorkspaceEdit {
    var edits = std.array_list.Managed(languages.WorkspaceResourceEdit).init(arena);
    errdefer edits.deinit();
    for (source.document_edits) |document| {
        const resource = try parseEditorUri(arena, document.uri);
        for (document.edits) |text_edit| {
            try edits.append(.{ .text = .{
                .resource = resource,
                .range = serviceRangeToEditor(text_edit.range),
                .text = try arena.dupe(u8, text_edit.new_text),
                .column_encoding = .utf8,
            } });
        }
    }
    for (source.file_renames) |rename| {
        try edits.append(.{ .file = .{
            .old_resource = try parseEditorUri(arena, rename.old_uri),
            .new_resource = try parseEditorUri(arena, rename.new_uri),
        } });
    }
    return .{ .edits = try edits.toOwnedSlice() };
}

fn convertCommand(arena: Allocator, source: code_action_types.Command) !languages.Command {
    var arguments = std.json.Array.init(arena);
    for (source.arguments) |argument| {
        switch (argument) {
            .uri => |uri| try arguments.append(.{ .string = try arena.dupe(u8, uri) }),
            .position => |position| {
                var object: std.json.ObjectMap = .empty;
                try object.put(arena, "line", .{ .integer = @intCast(position.line) });
                try object.put(arena, "character", .{ .integer = @intCast(position.character) });
                try arguments.append(.{ .object = object });
            },
        }
    }
    return .{
        .id = try arena.dupe(u8, source.command),
        .title = try arena.dupe(u8, source.title),
        .arguments = if (source.arguments.len > 0) .{ .array = arguments } else null,
    };
}

fn convertCodeAction(arena: Allocator, source: code_action_types.CodeAction) !languages.CodeAction {
    var action = languages.CodeAction{
        .title = try arena.dupe(u8, source.title),
        .kind = try arena.dupe(u8, source.kind),
        .is_preferred = source.is_preferred,
    };
    if (source.disabled) |disabled| action.disabled = try arena.dupe(u8, disabled.reason);
    if (source.edit) |edit| action.edit = try convertWorkspaceEdit(arena, edit);
    if (source.command) |command| action.command = try convertCommand(arena, command);
    return action;
}

fn freePrepareRename(result: anyerror!?markdown_language.PrepareRenameResult, allocator: Allocator) void {
    if (result) |maybe| {
        if (maybe) |value| {
            var owned = value;
            owned.deinit(allocator);
        }
    } else |_| {}
}

fn freeRenameEdit(result: anyerror!?markdown_language.RenameEdit) void {
    if (result) |maybe| {
        if (maybe) |value| {
            var owned = value;
            owned.deinit();
        }
    } else |_| {}
}

fn freeCodeActions(result: anyerror!?[]const code_action_types.CodeAction) void {
    if (result) |maybe| {
        if (maybe) |actions| code_action_types.deinitActions(@constCast(actions));
    } else |_| {}
}

/// Upstream `Diagnostic.code` is the LSP string value (`link.unused-definition`
/// and friends); the native code-action context accepts the same strings from
/// a JSON context or from the injected marker lookup.
pub fn diagnosticCodeFromString(text: []const u8) ?diagnostics_mod.DiagnosticCode {
    inline for (std.meta.tags(diagnostics_mod.DiagnosticCode)) |code| {
        if (std.mem.eql(u8, text, code.value())) return code;
    }
    return null;
}

fn parseCodeActionDiagnostics(
    arena: Allocator,
    value: std.json.Value,
) ![]const markdown_language.CodeActionDiagnostic {
    if (value != .array) return &.{};
    var result = std.array_list.Managed(markdown_language.CodeActionDiagnostic).init(arena);
    for (value.array.items) |item| {
        if (item != .object) continue;
        const code_value = item.object.get("code") orelse continue;
        const code_text = switch (code_value) {
            .string => |text| text,
            else => continue,
        };
        const code = diagnosticCodeFromString(code_text) orelse continue;
        const range_value = item.object.get("range") orelse continue;
        const range = parseCodeActionDiagnosticRange(range_value) orelse continue;
        try result.append(.{ .code = code, .range = range });
    }
    return result.toOwnedSlice();
}

fn parseCodeActionDiagnosticRange(value: std.json.Value) ?ServiceRange {
    if (value != .object) return null;
    const start = parseCodeActionDiagnosticPosition(value.object.get("start") orelse return null) orelse return null;
    const end = parseCodeActionDiagnosticPosition(value.object.get("end") orelse return null) orelse return null;
    return .{ .start = start, .end = end };
}

fn parseCodeActionDiagnosticPosition(value: std.json.Value) ?ServicePosition {
    if (value != .object) return null;
    const line = jsonIndex(value.object.get("line") orelse return null) orelse return null;
    const character = jsonIndex(value.object.get("character") orelse return null) orelse return null;
    return .{ .line = line, .character = character };
}

fn jsonIndex(value: std.json.Value) ?usize {
    return switch (value) {
        .integer => |integer| if (integer >= 0) @intCast(integer) else null,
        else => null,
    };
}

fn convertSymbol(arena: Allocator, symbol: ServiceDocumentSymbol) !languages.DocumentSymbol {
    const name = try arena.dupe(u8, symbol.name);
    errdefer arena.free(name);
    const detail = try arena.dupe(u8, symbol.detail);
    errdefer arena.free(detail);
    const tags = try arena.alloc(u32, 0);
    errdefer arena.free(tags);

    const children = try arena.alloc(languages.DocumentSymbol, symbol.children.len);
    var converted: usize = 0;
    errdefer {
        for (children[0..converted]) |child| freeConvertedSymbol(arena, child);
        arena.free(children);
    }
    for (symbol.children, 0..) |child, index| {
        children[index] = try convertSymbol(arena, child);
        converted = index + 1;
    }

    return .{
        .name = name,
        .detail = detail,
        // LSP SymbolKind is 1-based; VS Code editor SymbolKind is 0-based.
        .kind = @backingInt(symbol.kind) - 1,
        .tags = tags,
        .range = serviceRangeToEditor(symbol.range),
        .selection_range = serviceRangeToEditor(symbol.selection_range),
        .children = children,
    };
}

fn freeConvertedSymbol(arena: Allocator, symbol: languages.DocumentSymbol) void {
    arena.free(symbol.name);
    arena.free(symbol.detail);
    arena.free(symbol.tags);
    for (symbol.children) |child| freeConvertedSymbol(arena, child);
    arena.free(symbol.children);
}

fn convertSymbols(arena: Allocator, symbols: []const ServiceDocumentSymbol) ![]languages.DocumentSymbol {
    const result = try arena.alloc(languages.DocumentSymbol, symbols.len);
    var converted: usize = 0;
    errdefer {
        for (result[0..converted]) |symbol| freeConvertedSymbol(arena, symbol);
        arena.free(result);
    }
    for (symbols, 0..) |symbol, index| {
        result[index] = try convertSymbol(arena, symbol);
        converted = index + 1;
    }
    return result;
}

fn convertFoldingKind(kind: ?ServiceFoldingRangeKind) ?languages.FoldingRangeKind {
    return switch (kind orelse return null) {
        .comment => .comment,
        .imports => .imports,
        .region => .region,
    };
}

/// One open Markdown document tracked by the service. Owns only its URI and
/// request state; the shared editor document and model are borrowed while the
/// listeners are registered.
const Document = struct {
    owner: *MarkdownLanguageFeatures,
    shared: *EditorDocument,
    uri: ?[]u8 = null,
    version: i64 = 0,
    content_listener: ?usize = null,
    language_listener: ?usize = null,
    dispose_listener: ?usize = null,
    diagnostics_task: Window.Task = .{},
    diagnostics_request: ?IDisposable = null,

    fn open(self: *Document) void {
        const owner = self.owner;
        if (self.uri != null) return;
        const model = self.shared.model;
        if (!isMarkdownLanguage(model.getLanguageId())) return;
        const client = owner.client orelse {
            owner.ensureClient() catch return;
            return self.open();
        };
        const uri = std_uri.resourceKey(owner.allocator, model.uri()) catch return;
        const version: i64 = @intCast(model.getVersionId());
        var text = model.getValue(.TextDefined, false) catch {
            owner.allocator.free(uri);
            return;
        };
        defer text.deinit();
        const owned = markdown_language.OwnedTextBuffer.fromString(owner.allocator, &text) catch {
            owner.allocator.free(uri);
            return;
        };
        client.openDocumentOwned(uri, model.getLanguageId(), version, owned) catch {
            owner.allocator.free(uri);
            return;
        };
        self.uri = uri;
        self.version = version;
        // Register only after the document has a URI and the open command is
        // queued: provider registration wakes existing outline/breadcrumb
        // consumers, which must see a live document and a FIFO open request.
        owner.ensureProviders() catch {};
        self.scheduleDiagnostics();
    }

    fn close(self: *Document) void {
        self.diagnostics_task.cancel();
        if (self.diagnostics_request) |request| {
            request.dispose();
            self.diagnostics_request = null;
        }
        if (self.uri) |uri| self.owner.publishEmptyDiagnostics(uri);
        const uri = self.uri orelse return;
        if (self.owner.client) |client| client.didClose(uri) catch {};
        self.owner.allocator.free(uri);
        self.uri = null;
        self.version = 0;
    }

    fn syncFull(self: *Document) void {
        const client = self.owner.client orelse return;
        const uri = self.uri orelse return;
        const model = self.shared.model;
        var text = model.getValue(.TextDefined, false) catch return;
        defer text.deinit();
        const owned = markdown_language.OwnedTextBuffer.fromString(self.owner.allocator, &text) catch return;
        const version: i64 = @intCast(model.getVersionId());
        client.replaceDocumentOwned(uri, version, owned) catch return;
        self.version = version;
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
        if (change.isEolChange or change.isFlush or self.version + 1 != @as(i64, @intCast(change.versionId))) {
            self.syncFull();
            self.scheduleDiagnostics();
            return;
        }
        var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
        defer arena.deinit();
        const edits = try arena.allocator().alloc(markdown_language.ContentChange, change.changes.items.len);
        for (change.changes.items, 0..) |item, index| {
            edits[index] = .{
                .range_offset = item.rangeOffset,
                .range_length = item.rangeLength,
                .text = item.text.items,
            };
        }
        const version: i64 = @intCast(model.getVersionId());
        client.didChangeContent(uri, version, edits) catch return;
        self.version = version;
        self.scheduleDiagnostics();
    }

    fn scheduleDiagnostics(self: *Document) void {
        const owner = self.owner;
        if (owner.window == null) return;
        self.diagnostics_task.cancel();
        self.diagnostics_task = .{
            .queue = owner.window,
            .context = self,
            .run = runDiagnosticsTask,
            .progress = false,
        };
        self.diagnostics_task.schedule(time_compat.milliTimestamp(owner.worker_io) + 500);
    }

    fn runDiagnosticsTask(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Document = @ptrCast(@alignCast(context));
        self.owner.startDiagnostics(self);
        return false;
    }

    fn languageChanged(_: @import("../../../../editor/common/textModelEvents.zig").ModelLanguageChangedEvent, self: *Document) anyerror!void {
        if (isMarkdownLanguage(self.shared.model.getLanguageId())) {
            self.open();
        } else {
            self.close();
        }
    }

    fn willDispose(_: void, self: *Document) anyerror!void {
        self.owner.detachDocumentState(self);
    }

    fn deinit(self: *Document) void {
        self.close();
        self.diagnostics_task.cancel();
        const model = self.shared.model;
        if (self.content_listener) |id| model.removeDidChangeContentListener(id);
        if (self.language_listener) |id| model.removeDidChangeLanguageListener(id);
        if (self.dispose_listener) |id| self.shared.on_will_dispose.unlisten(id);
        self.owner.allocator.destroy(self);
    }
};

const SymbolRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    /// Retained until delivery or cancellation so a closing editor cannot free
    /// the model/URI while the worker reply references them.
    document: *EditorDocument,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.DocumentSymbolCallback,

    fn cancel(context: *anyopaque) void {
        const self: *SymbolRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn ready(context: *anyopaque, symbols_opt: ?[]const ServiceDocumentSymbol) void {
        const self: *SymbolRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        // The consumer may dispose the outline arena that owns this request
        // from inside the completion callback. Only stack-local state and the
        // retained document may be used after invoking it.
        const document = self.document;
        const arena = self.allocator;
        const version = self.version;
        const callback = self.callback;
        const model = document.model;
        const valid = symbols_opt != null and
            model.getVersionId() == version and
            isMarkdownLanguage(model.getLanguageId());
        const converted = if (valid)
            convertSymbols(arena, symbols_opt.?) catch &.{}
        else
            &.{};
        callback.complete(callback.context, converted);
        document.release();
    }
};

const FoldingRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.FoldingRangesCallback,

    fn cancel(context: *anyopaque) void {
        const self: *FoldingRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn ready(context: *anyopaque, ranges_opt: ?[]const ServiceFoldingRange) void {
        const self: *FoldingRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        // As with `SymbolRequest.ready`, the callback may release the arena
        // that owns this request.
        const document = self.document;
        const allocator = self.allocator;
        const version = self.version;
        const callback = self.callback;
        const model = document.model;
        const valid = ranges_opt != null and
            model.getVersionId() == version and
            isMarkdownLanguage(model.getLanguageId());
        if (!valid) {
            callback.complete(callback.context, null);
            document.release();
            return;
        }
        const input = ranges_opt.?;
        const converted = allocator.alloc(languages.FoldingRange, input.len) catch {
            callback.complete(callback.context, error.OutOfMemory);
            document.release();
            return;
        };
        for (input, 0..) |range, index| {
            converted[index] = .{
                .start = range.start_line + 1,
                .end = range.end_line + 1,
                .kind = convertFoldingKind(range.kind),
            };
        }
        callback.complete(callback.context, converted);
        document.release();
    }
};

const HighlightRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.DocumentHighlightCallback,

    fn cancel(context: *anyopaque) void {
        const self: *HighlightRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn ready(context: *anyopaque, highlights_opt: ?[]const markdown_language.Highlight) void {
        const self: *HighlightRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        const allocator = self.allocator;
        const version = self.version;
        const callback = self.callback;
        const valid = highlights_opt != null and
            document.model.getVersionId() == version and
            isMarkdownLanguage(document.model.getLanguageId());
        if (!valid) {
            callback.complete(callback.context, null);
            document.release();
            return;
        }
        const input = highlights_opt.?;
        const converted = allocator.alloc(languages.DocumentHighlight, input.len) catch {
            callback.complete(callback.context, error.OutOfMemory);
            document.release();
            return;
        };
        for (input, 0..) |highlight, index| {
            converted[index] = .{
                .range = Range.init(
                    highlight.range.start.line + 1,
                    highlight.range.start.character + 1,
                    highlight.range.end.line + 1,
                    highlight.range.end.character + 1,
                ),
                .kind = switch (highlight.kind) {
                    .read => .Read,
                    .write => .Write,
                },
            };
        }
        callback.complete(callback.context, converted);
        document.release();
    }
};

const LinksRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.DocumentLinksCallback,

    fn cancel(context: *anyopaque) void {
        const self: *LinksRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn ready(context: *anyopaque, links_opt: ?[]const markdown_language.DocumentLink) void {
        const self: *LinksRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        const allocator = self.allocator;
        const version = self.version;
        const callback = self.callback;
        const valid = links_opt != null and
            document.model.getVersionId() == version and
            isMarkdownLanguage(document.model.getLanguageId());
        if (!valid) {
            callback.complete(callback.context, null);
            document.release();
            return;
        }
        const input = links_opt.?;
        const converted = allocator.alloc(languages.ILink, input.len) catch {
            callback.complete(callback.context, error.OutOfMemory);
            document.release();
            return;
        };
        var built: usize = 0;
        for (input, 0..) |link, index| {
            const url = allocator.dupe(u8, link.url) catch {
                for (converted[0..built]) |owned| {
                    if (owned.url) |u| allocator.free(u);
                    if (owned.tooltip) |t| allocator.free(t);
                }
                allocator.free(converted);
                callback.complete(callback.context, error.OutOfMemory);
                document.release();
                return;
            };
            const tooltip: ?[]const u8 = if (link.tooltip) |t| allocator.dupe(u8, t) catch {
                allocator.free(url);
                for (converted[0..built]) |owned| {
                    if (owned.url) |u| allocator.free(u);
                    if (owned.tooltip) |tt| allocator.free(tt);
                }
                allocator.free(converted);
                callback.complete(callback.context, error.OutOfMemory);
                document.release();
                return;
            } else null;
            converted[index] = .{
                .range = Range.init(
                    link.range.start.line + 1,
                    link.range.start.character + 1,
                    link.range.end.line + 1,
                    link.range.end.character + 1,
                ),
                .url = url,
                .tooltip = tooltip,
            };
            built = index + 1;
        }
        callback.complete(callback.context, .{ .links = converted });
        document.release();
    }
};

/// Converts the service hover into the editor's markdown-string contract.
/// The service-owned hover is released by the caller after conversion.
fn convertHover(allocator: Allocator, source: markdown_language.Hover) !?languages.Hover {
    if (source.contents.value.len == 0) return null;
    const contents = try allocator.alloc(languages.IMarkdownString, 1);
    errdefer allocator.free(contents);
    contents[0] = .{ .value = try allocator.dupe(u8, source.contents.value) };
    return .{ .contents = contents, .range = serviceRangeToEditor(source.range) };
}

const HoverRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.HoverCallback,

    fn cancel(context: *anyopaque) void {
        const self: *HoverRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn ready(context: *anyopaque, result: anyerror!?markdown_language.Hover) void {
        const self: *HoverRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            if (result) |maybe| {
                if (maybe) |value| {
                    var owned = value;
                    owned.deinit();
                }
            } else |_| {}
            return;
        }
        self.active = false;
        const document = self.document;
        const allocator = self.allocator;
        const version = self.version;
        const callback = self.callback;
        const valid = document.model.getVersionId() == version and
            isMarkdownLanguage(document.model.getLanguageId());
        var converted: ?languages.Hover = null;
        if (result) |maybe| {
            if (maybe) |value| {
                var owned = value;
                if (valid) converted = convertHover(allocator, owned) catch null;
                owned.deinit();
            }
        } else |_| {}
        callback.complete(callback.context, converted);
        document.release();
    }
};

/// Workbench-side request for Markdown link updates after a file move. Unlike
/// the editor providers this request is not tied to an open document/model; it
/// only needs the worker client and its workspace configuration.
const FileMoveRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    id: u32 = undefined,
    active: bool = true,
    callback: markdown_language.FileRenameEditsCallback,

    fn cancel(context: *anyopaque) void {
        const self: *FileMoveRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        self.client.cancel(self.id);
        self.allocator.destroy(self);
    }

    fn ready(context: *anyopaque, result: anyerror!?markdown_language.FileMoveEdits) void {
        const self: *FileMoveRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            if (result) |maybe| {
                if (maybe) |value| {
                    var owned = value;
                    owned.deinit();
                }
            } else |_| {}
            return;
        }
        self.active = false;
        const allocator = self.allocator;
        const callback = self.callback;
        callback.complete(callback.context, result);
        allocator.destroy(self);
    }
};

const PathCompletionRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback_context: ?*anyopaque = null,
    callback: ?completion.CompletionRequest.Callback = null,

    fn cancel(context: *anyopaque) void {
        const self: *PathCompletionRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn onComplete(context: *anyopaque, callback_context: *anyopaque, callback: completion.CompletionRequest.Callback) void {
        const self: *PathCompletionRequest = @ptrCast(@alignCast(context));
        self.callback_context = callback_context;
        self.callback = callback;
    }

    fn ready(context: *anyopaque, result: anyerror!?markdown_language.PathCompletionList) void {
        const self: *PathCompletionRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            if (result) |maybe| {
                var owned = maybe;
                if (owned) |*list| list.deinit();
            } else |_| {}
            return;
        }
        self.active = false;
        const document = self.document;
        const callback_context = self.callback_context;
        const callback = self.callback;
        const allocator = self.allocator;

        const list = result catch {
            if (callback) |cb| if (callback_context) |ctx| cb(ctx, self, .{});
            document.release();
            return;
        };
        if (list == null) {
            if (callback) |cb| if (callback_context) |ctx| cb(ctx, self, .{});
            document.release();
            return;
        }
        var owned_list = list.?;
        defer owned_list.deinit();
        const valid = document.model.getVersionId() == self.version and
            isMarkdownLanguage(document.model.getLanguageId());
        if (!valid) {
            if (callback) |cb| if (callback_context) |ctx| cb(ctx, self, .{});
            document.release();
            return;
        }
        const items = convertPathCompletionItems(allocator, owned_list.items) catch {
            if (callback) |cb| if (callback_context) |ctx| cb(ctx, self, error.OutOfMemory);
            document.release();
            return;
        };
        if (callback) |cb| if (callback_context) |ctx| cb(ctx, self, .{ .items = items });
        document.release();
    }

    fn convertPathCompletionItems(allocator: Allocator, items: []const @import("markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/pathCompletions.zig").CompletionItem) ![]completion.CompletionItem {
        const converted = try allocator.alloc(completion.CompletionItem, items.len);
        for (items, 0..) |item, index| {
            converted[index] = .{
                .label = try allocator.dupe(u8, item.label),
                .label_detail = if (item.detail) |value| try allocator.dupe(u8, value) else null,
                .label_description = if (item.label_description) |value| try allocator.dupe(u8, value) else null,
                .kind = switch (item.kind) {
                    .reference => .Reference,
                    .value => .Value,
                    .folder => .Folder,
                    .file => .File,
                },
                .detail = if (item.detail) |value| try allocator.dupe(u8, value) else null,
                .documentation = if (item.documentation) |value| try allocator.dupe(u8, value) else null,
                .sort_text = if (item.sort_text) |value| try allocator.dupe(u8, value) else null,
                .filter_text = if (item.filter_text) |value| try allocator.dupe(u8, value) else null,
                .insert_text = try allocator.dupe(u8, item.text_edit.new_text),
                .range = Range.init(
                    item.text_edit.replace.start.line + 1,
                    item.text_edit.replace.start.character + 1,
                    item.text_edit.replace.end.line + 1,
                    item.text_edit.replace.end.character + 1,
                ),
            };
        }
        return converted;
    }
};

const SelectionRangeRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    version: u32,
    positions: []const Position,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.SelectionRangesCallback,

    fn cancel(context: *anyopaque) void {
        const self: *SelectionRangeRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn ready(context: *anyopaque, result: anyerror!?markdown_language.SelectionRanges) void {
        const self: *SelectionRangeRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            if (result) |maybe| {
                var owned = maybe;
                if (owned) |*list| list.deinit();
            } else |_| {}
            return;
        }
        self.active = false;
        const document = self.document;
        const callback = self.callback;
        const allocator = self.allocator;
        if (result) |maybe| {
            if (maybe) |ranges_value| {
                var ranges = ranges_value;
                defer ranges.deinit();
                const valid = document.model.getVersionId() == self.version and
                    isMarkdownLanguage(document.model.getLanguageId());
                if (!valid) {
                    callback.complete(callback.context, error.ServerUnavailable);
                    document.release();
                    return;
                }
                const converted = convertSelectionRanges(allocator, ranges, self.positions.len) catch {
                    callback.complete(callback.context, error.OutOfMemory);
                    document.release();
                    return;
                };
                callback.complete(callback.context, converted);
                document.release();
                return;
            }
        } else |_| {}
        callback.complete(callback.context, error.ServerUnavailable);
        document.release();
    }

    fn convertSelectionRanges(allocator: Allocator, ranges: markdown_language.SelectionRanges, position_count: usize) ![]const []const languages.SelectionRange {
        const buckets = try allocator.alloc([]languages.SelectionRange, position_count);
        for (buckets, 0..) |*bucket, index| {
            const node = ranges.at(index) orelse {
                bucket.* = &.{};
                continue;
            };
            var depth: usize = 0;
            var cursor: ?*const @import("markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/smartSelect.zig").SelectionRange = node;
            while (cursor) |value| {
                depth += 1;
                cursor = value.parent;
            }
            const converted = try allocator.alloc(languages.SelectionRange, depth);
            cursor = node;
            var out_index: usize = 0;
            while (cursor) |value| : (out_index += 1) {
                converted[out_index] = .{ .range = Range.init(
                    value.range.start.line + 1,
                    value.range.start.character + 1,
                    value.range.end.line + 1,
                    value.range.end.character + 1,
                ) };
                cursor = value.parent;
            }
            bucket.* = converted;
        }
        return buckets;
    }
};

const WorkspaceSymbolsRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    id: u32 = undefined,
    active: bool = true,
    callback: markdown_language.WorkspaceSymbolsCallback,

    fn cancel(context: *anyopaque) void {
        const self: *WorkspaceSymbolsRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        self.client.cancel(self.id);
        self.allocator.destroy(self);
    }

    fn ready(context: *anyopaque, result: anyerror!?[]markdown_language.WorkspaceSymbol) void {
        const self: *WorkspaceSymbolsRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            if (result) |maybe| {
                const owned = maybe;
                if (owned) |symbols| @import("markdownLanguageService/vscode-markdown-languageservice/src/languageFeatures/workspaceSymbols.zig").deinitSymbols(self.client.allocator, symbols);
            } else |_| {}
            return;
        }
        self.active = false;
        const allocator = self.allocator;
        const callback = self.callback;
        callback.complete(callback.context, result);
        allocator.destroy(self);
    }
};

const FileReferencesRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    id: u32 = undefined,
    active: bool = true,
    callback: markdown_language.FileReferencesCallback,

    fn freeLocations(allocator: Allocator, locations: []markdown_language.ReferenceLocation) void {
        for (locations) |*location| location.deinit(allocator);
        allocator.free(locations);
    }

    fn cancel(context: *anyopaque) void {
        const self: *FileReferencesRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        self.client.cancel(self.id);
        self.allocator.destroy(self);
    }

    fn ready(context: *anyopaque, result: anyerror!?[]markdown_language.ReferenceLocation) void {
        const self: *FileReferencesRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            if (result) |maybe| {
                const owned = maybe;
                if (owned) |locations| freeLocations(self.client.allocator, locations);
            } else |_| {}
            return;
        }
        self.active = false;
        const allocator = self.allocator;
        const callback = self.callback;
        callback.complete(callback.context, result);
        allocator.destroy(self);
    }
};

const DiagnosticsRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    owner: *MarkdownLanguageFeatures,
    resource: []u8,
    version: u32,
    id: u32 = undefined,
    active: bool = true,

    fn dispose(context: *anyopaque) void {
        const self: *DiagnosticsRequest = @ptrCast(@alignCast(context));
        self.cancel();
        self.allocator.free(self.resource);
        self.allocator.destroy(self);
    }

    fn cancel(self: *DiagnosticsRequest) void {
        if (!self.active) return;
        self.active = false;
        self.client.cancel(self.id);
        self.document.release();
    }

    fn ready(context: *anyopaque, result: anyerror!?markdown_language.DiagnosticsResult) void {
        const self: *DiagnosticsRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            if (result) |maybe| {
                const owned = maybe;
                if (owned) |value| {
                    var list = value;
                    list.deinit();
                }
            } else |_| {}
            return;
        }
        self.active = false;
        const document = self.document;
        defer document.release();
        const version = self.version;
        const valid = document.model.getVersionId() == version and isMarkdownLanguage(document.model.getLanguageId());
        if (!valid) {
            if (result) |maybe| {
                const owned = maybe;
                if (owned) |value| {
                    var list = value;
                    list.deinit();
                }
            } else |_| {}
            return;
        }
        if (result) |maybe| {
            if (maybe) |value| {
                var list = value;
                defer list.deinit();
                self.owner.publishDiagnostics(self.resource, version, list.diagnostics);
                return;
            }
        } else |_| {}
        self.owner.publishDiagnostics(self.resource, version, &.{});
    }
};

const RenameLocationRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.RenameLocationCallback,

    fn cancel(context: *anyopaque) void {
        const self: *RenameLocationRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn ready(context: *anyopaque, result: anyerror!?markdown_language.PrepareRenameResult) void {
        const self: *RenameLocationRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            freePrepareRename(result, self.client.allocator);
            return;
        }
        self.active = false;
        const document = self.document;
        const client = self.client;
        const allocator = self.allocator;
        const callback = self.callback;
        const model = document.model;
        const valid = model.getVersionId() == self.version and isMarkdownLanguage(model.getLanguageId());
        if (!valid) {
            freePrepareRename(result, client.allocator);
            callback.complete(callback.context, null);
            document.release();
            return;
        }
        if (result) |maybe| {
            if (maybe) |value| {
                var prepared = value;
                defer prepared.deinit(client.allocator);
                const text = allocator.dupe(u8, prepared.placeholder) catch {
                    callback.complete(callback.context, error.OutOfMemory);
                    document.release();
                    return;
                };
                callback.complete(callback.context, .{
                    .range = serviceRangeToEditor(prepared.range),
                    .text = text,
                });
                document.release();
                return;
            }
        } else |err| {
            if (err == error.RenameNotSupported) {
                callback.complete(callback.context, .{
                    .reject_reason = service_rename.rename_not_supported_message,
                });
                document.release();
                return;
            }
        }
        callback.complete(callback.context, null);
        document.release();
    }
};

const RenameEditsRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.RenameEditCallback,

    fn cancel(context: *anyopaque) void {
        const self: *RenameEditsRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn ready(context: *anyopaque, result: anyerror!?markdown_language.RenameEdit) void {
        const self: *RenameEditsRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            freeRenameEdit(result);
            return;
        }
        self.active = false;
        const document = self.document;
        const allocator = self.allocator;
        const callback = self.callback;
        const model = document.model;
        const valid = model.getVersionId() == self.version and isMarkdownLanguage(model.getLanguageId());
        if (!valid) {
            freeRenameEdit(result);
            callback.complete(callback.context, null);
            document.release();
            return;
        }
        if (result) |maybe| {
            if (maybe) |value| {
                var source = value;
                defer source.deinit();
                const converted = convertWorkspaceEdit(allocator, source.edit) catch {
                    callback.complete(callback.context, error.OutOfMemory);
                    document.release();
                    return;
                };
                callback.complete(callback.context, .{ .edit = converted });
                document.release();
                return;
            }
        } else |_| {}
        callback.complete(callback.context, null);
        document.release();
    }
};

const CodeActionsRequest = struct {
    allocator: Allocator,
    client: *markdown_language.Client,
    document: *EditorDocument,
    version: u32,
    id: u32 = undefined,
    active: bool = true,
    callback: languages.CodeActionCallback,

    fn cancel(context: *anyopaque) void {
        const self: *CodeActionsRequest = @ptrCast(@alignCast(context));
        if (!self.active) return;
        self.active = false;
        const document = self.document;
        self.client.cancel(self.id);
        document.release();
    }

    fn ready(context: *anyopaque, result: anyerror!?[]const code_action_types.CodeAction) void {
        const self: *CodeActionsRequest = @ptrCast(@alignCast(context));
        if (!self.active) {
            freeCodeActions(result);
            return;
        }
        self.active = false;
        const document = self.document;
        const allocator = self.allocator;
        const callback = self.callback;
        const model = document.model;
        const valid = model.getVersionId() == self.version and isMarkdownLanguage(model.getLanguageId());
        const actions: []const code_action_types.CodeAction = if (result) |maybe| (maybe orelse &.{}) else |_| &.{};
        if (!valid) {
            code_action_types.deinitActions(@constCast(actions));
            callback.complete(callback.context, .{});
            document.release();
            return;
        }
        const converted = allocator.alloc(languages.CodeAction, actions.len) catch {
            code_action_types.deinitActions(@constCast(actions));
            callback.complete(callback.context, error.OutOfMemory);
            document.release();
            return;
        };
        for (actions, 0..) |action, index| {
            converted[index] = convertCodeAction(allocator, action) catch |err| {
                code_action_types.deinitActions(@constCast(actions));
                callback.complete(callback.context, err);
                document.release();
                return;
            };
        }
        callback.complete(callback.context, .{ .actions = converted });
        code_action_types.deinitActions(@constCast(actions));
        document.release();
    }
};

/// Resource-scoped path-completion settings. The callback receives the
/// document URI (or null when no resource is available) so the workbench can
/// evaluate `markdown.suggest.paths.*` with the document's configuration
/// overrides, like upstream's `getConfiguration('markdown', document)`.
pub const PathCompletionSettings = struct {
    enabled: bool = true,
    include_workspace_header_completions: service_path_completions.IncludeWorkspaceHeaderCompletions = .on_double_hash,
};

pub const MarkdownLanguageFeatures = struct {
    allocator: Allocator,
    features: ?*LanguageFeaturesService,
    worker_io: Io,
    window: ?*Window.Queue,
    client: ?*markdown_language.Client = null,
    path_completions_settings: ?*const fn (*anyopaque, ?[]const u8) PathCompletionSettings = null,
    path_completions_context: *anyopaque = undefined,
    occurrences_highlight_enabled: ?*const fn (*anyopaque, ?[]const u8) bool = null,
    occurrences_highlight_context: *anyopaque = undefined,
    workspace_folders: [][]u8 = &.{},
    preferred_md_path_extension_style: markdown_language.PreferredMdPathExtensionStyle = .include_extension,
    diagnostics_options: ?*const fn (*anyopaque, Allocator, ?[]const u8) diagnostics_mod.DiagnosticOptions = null,
    diagnostics_options_context: *anyopaque = undefined,
    diagnostics_publisher: ?*const fn (*anyopaque, []const u8, u32, []const diagnostics_mod.Diagnostic) void = null,
    diagnostics_publisher_context: *anyopaque = undefined,
    code_action_diagnostics: ?*const fn (*anyopaque, Allocator, ITextModel, Range) anyerror![]const markdown_language.CodeActionDiagnostic = null,
    code_action_diagnostics_context: *anyopaque = undefined,
    documents: std.array_list.Managed(*Document),
    symbol_registration: ?IDisposable = null,
    folding_registration: ?IDisposable = null,
    definition_registration: ?IDisposable = null,
    highlight_registration: ?IDisposable = null,
    link_registration: ?IDisposable = null,
    completion_registration: ?IDisposable = null,
    selection_range_registration: ?IDisposable = null,
    reference_registration: ?IDisposable = null,
    rename_registration: ?IDisposable = null,
    hover_registration: ?IDisposable = null,
    code_action_registration: ?IDisposable = null,
    /// Paste/drop providers from the Markdown extension. The bundle owns the
    /// provider contexts and parser; the registrations own their registry
    /// entries. Both live for the feature service's lifetime.
    paste_drop_bundle: ?*paste_drop_providers.Bundle = null,
    paste_drop_settings: paste_drop_providers.Settings = .{},
    paste_drop_workspace: paste_drop_providers.Workspace = .{},
    update_links_registration: ?IDisposable = null,
    paste_url_registration: ?IDisposable = null,
    resource_paste_registration: ?IDisposable = null,
    drop_registration: ?IDisposable = null,

    pub fn create(
        allocator: Allocator,
        features: ?*LanguageFeaturesService,
        worker_io: Io,
        window: ?*Window.Queue,
    ) !*MarkdownLanguageFeatures {
        const self = try allocator.create(MarkdownLanguageFeatures);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .features = features,
            .worker_io = worker_io,
            .window = window,
            .documents = std.array_list.Managed(*Document).init(allocator),
        };
        return self;
    }

    /// Detach all providers and open-document listeners while keeping the
    /// worker client alive until editor teardown has canceled pending requests.
    pub fn detach(self: *MarkdownLanguageFeatures) void {
        self.unregisterProviders();
        if (self.paste_drop_bundle) |bundle| {
            bundle.destroy();
            self.paste_drop_bundle = null;
        }
        while (self.documents.items.len > 0) {
            self.detachDocumentState(self.documents.items[self.documents.items.len - 1]);
        }
    }

    pub fn deinit(self: *MarkdownLanguageFeatures) void {
        self.detach();
        self.documents.deinit();
        self.freeWorkspaceFolders();
        if (self.client) |client| client.deinit();
        self.client = null;
        self.allocator.destroy(self);
    }

    fn freeWorkspaceFolders(self: *MarkdownLanguageFeatures) void {
        for (self.workspace_folders) |folder| self.allocator.free(folder);
        if (self.workspace_folders.len > 0) self.allocator.free(self.workspace_folders);
        self.workspace_folders = &.{};
    }

    pub fn ensureClient(self: *MarkdownLanguageFeatures) !void {
        if (self.client != null) return;
        const client = try markdown_language.Client.start(self.allocator, self.worker_io);
        client.attachWindow(self.window);
        client.setRevalidationCallback(.{ .context = self, .complete = onRevalidateDocuments });
        self.client = client;
        if (self.workspace_folders.len > 0) {
            client.setWorkspaceFolders(self.workspace_folders) catch {};
        }
        client.setPreferredMdPathExtensionStyle(self.preferred_md_path_extension_style) catch {};
    }

    /// Worker notification: one or more open Markdown documents depend on a
    /// file or heading changed on disk. Schedule a validation refresh; the
    /// debounced task coalesces with edits and configuration refreshes.
    fn onRevalidateDocuments(context: *anyopaque, documents: []const markdown_language.RevalidatedDocument) void {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        for (self.documents.items) |document| {
            const uri = document.uri orelse continue;
            for (documents) |changed| {
                if (!std.mem.eql(u8, uri, changed.uri)) continue;
                document.diagnostics_task.cancel();
                document.scheduleDiagnostics();
                break;
            }
        }
    }

    /// Forward one workspace watcher event to the worker cache. Called by the
    /// TUI file-change bridge; ignored when the Markdown client was never
    /// started (there is no cache to invalidate).
    pub fn notifyFileChange(self: *MarkdownLanguageFeatures, uri: []const u8, kind: markdown_language.FileChangeKind) void {
        const client = self.client orelse return;
        client.notifyFileChange(uri, kind) catch {};
    }

    pub fn ensureProviders(self: *MarkdownLanguageFeatures) !void {
        if (self.symbol_registration != null) return;
        try self.registerProviders();
    }

    pub fn dispatchResponses(self: *MarkdownLanguageFeatures, wait: bool) bool {
        const client = self.client orelse return false;
        return client.dispatchResponses(wait);
    }

    /// Resolved `markdown.editor.*` paste/drop settings. The callbacks read the
    /// workbench configuration; defaults match the upstream `package.json`.
    pub fn setPasteDropSettings(self: *MarkdownLanguageFeatures, settings: paste_drop_providers.Settings) void {
        self.paste_drop_settings = settings;
        if (self.paste_drop_bundle) |bundle| bundle.settings = settings;
    }

    /// Installs the workspace/file/configuration callbacks the paste/drop
    /// providers use. The workbench supplies them from its workspace context,
    /// file service and configuration service.
    pub fn setPasteDropWorkspace(self: *MarkdownLanguageFeatures, workspace: paste_drop_providers.Workspace) void {
        self.paste_drop_workspace = workspace;
        if (self.paste_drop_bundle) |bundle| bundle.workspace = workspace;
    }

    /// The open-document half of `vscode.workspace.openTextDocument` for the
    /// update-pasted-links provider. The returned document owns the text copy
    /// allocated from `allocator`.
    pub fn openDocumentText(
        self: *MarkdownLanguageFeatures,
        allocator: Allocator,
        uri: service_uri.URI,
    ) !?service_workspace_mod.OwnedTextDocument {
        var scratch_state = std.heap.ArenaAllocator.init(allocator);
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();
        const rendered = try uri.toString(scratch);
        for (self.documents.items) |document| {
            const document_uri = document.uri orelse continue;
            const matched = std.mem.eql(u8, document_uri, rendered) or blk: {
                const parsed = service_uri.parse(scratch, document_uri) catch break :blk false;
                break :blk service_uri.URI.equals(parsed, uri);
            };
            if (!matched) continue;
            var text = try document.shared.model.getValue(.TextDefined, false);
            defer text.deinit();
            return try service_workspace_mod.OwnedTextDocument.init(
                allocator,
                document_uri,
                document.shared.model.getLanguageId(),
                document.version,
                text.items,
            );
        }
        return null;
    }

    pub fn setWorkspaceFolder(self: *MarkdownLanguageFeatures, folder: ?[]const u8) void {
        if (folder) |path| {
            self.setWorkspaceFolders(&.{path});
        } else {
            self.setWorkspaceFolders(&.{});
        }
    }

    pub fn setWorkspaceFolders(self: *MarkdownLanguageFeatures, folders: []const []const u8) void {
        var owned: [][]u8 = &.{};
        if (folders.len > 0) {
            owned = self.allocator.alloc([]u8, folders.len) catch return;
            var built: usize = 0;
            for (folders, 0..) |folder, index| {
                owned[index] = self.allocator.dupe(u8, folder) catch {
                    for (owned[0..built]) |item| self.allocator.free(item);
                    self.allocator.free(owned);
                    return;
                };
                built = index + 1;
            }
        }
        self.freeWorkspaceFolders();
        self.workspace_folders = owned;
        if (self.client) |client| {
            client.setWorkspaceFolders(self.workspace_folders) catch {};
        }
    }

    pub fn setPreferredMdPathExtensionStyle(self: *MarkdownLanguageFeatures, style: markdown_language.PreferredMdPathExtensionStyle) void {
        self.preferred_md_path_extension_style = style;
        if (self.client) |client| {
            client.setPreferredMdPathExtensionStyle(style) catch {};
        }
    }

    pub fn setPathCompletionsSettings(
        self: *MarkdownLanguageFeatures,
        context: *anyopaque,
        callback: *const fn (*anyopaque, ?[]const u8) PathCompletionSettings,
    ) void {
        self.path_completions_context = context;
        self.path_completions_settings = callback;
    }

    fn pathCompletionSettings(self: *const MarkdownLanguageFeatures, document_uri: ?[]const u8) PathCompletionSettings {
        const callback = self.path_completions_settings orelse return .{};
        return callback(self.path_completions_context, document_uri);
    }

    pub fn setOccurrencesHighlightEnabled(self: *MarkdownLanguageFeatures, context: *anyopaque, callback: *const fn (*anyopaque, ?[]const u8) bool) void {
        self.occurrences_highlight_context = context;
        self.occurrences_highlight_enabled = callback;
    }

    fn occurrencesHighlightEnabled(self: *const MarkdownLanguageFeatures, document_uri: ?[]const u8) bool {
        const callback = self.occurrences_highlight_enabled orelse return true;
        return callback(self.occurrences_highlight_context, document_uri);
    }

    pub fn setDiagnosticsOptions(self: *MarkdownLanguageFeatures, context: *anyopaque, callback: *const fn (*anyopaque, Allocator, ?[]const u8) diagnostics_mod.DiagnosticOptions) void {
        self.diagnostics_options_context = context;
        self.diagnostics_options = callback;
    }

    pub fn setDiagnosticsPublisher(self: *MarkdownLanguageFeatures, context: *anyopaque, callback: *const fn (*anyopaque, []const u8, u32, []const diagnostics_mod.Diagnostic) void) void {
        self.diagnostics_publisher_context = context;
        self.diagnostics_publisher = callback;
    }

    /// Native equivalent of the diagnostics VS Code's LSP client puts in
    /// `CodeActionContext.diagnostics`: the workbench marker service supplies
    /// the Markdown markers around the requested range.
    pub fn setCodeActionDiagnostics(
        self: *MarkdownLanguageFeatures,
        context: *anyopaque,
        callback: *const fn (*anyopaque, Allocator, ITextModel, Range) anyerror![]const markdown_language.CodeActionDiagnostic,
    ) void {
        self.code_action_diagnostics_context = context;
        self.code_action_diagnostics = callback;
    }

    fn collectCodeActionDiagnostics(
        self: *MarkdownLanguageFeatures,
        arena: Allocator,
        model: ITextModel,
        range: Range,
        json: ?std.json.Value,
    ) ![]const markdown_language.CodeActionDiagnostic {
        if (json) |value| {
            const parsed = try parseCodeActionDiagnostics(arena, value);
            if (parsed.len > 0) return parsed;
        }
        const callback = self.code_action_diagnostics orelse return &.{};
        return callback(self.code_action_diagnostics_context, arena, model, range);
    }

    pub fn refreshDiagnostics(self: *MarkdownLanguageFeatures) void {
        for (self.documents.items) |document| {
            document.diagnostics_task.cancel();
            document.scheduleDiagnostics();
        }
    }

    fn publishEmptyDiagnostics(self: *MarkdownLanguageFeatures, resource: []const u8) void {
        self.publishDiagnostics(resource, 0, &.{});
    }

    fn publishDiagnostics(self: *MarkdownLanguageFeatures, resource: []const u8, version: u32, value: []const diagnostics_mod.Diagnostic) void {
        const publisher = self.diagnostics_publisher orelse return;
        publisher(self.diagnostics_publisher_context, resource, version, value);
    }

    fn startDiagnostics(self: *MarkdownLanguageFeatures, document: *Document) void {
        const options_callback = self.diagnostics_options orelse return;
        const client = self.client orelse return;
        const uri = document.uri orelse return;
        var options_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer options_arena.deinit();
        const options = options_callback(self.diagnostics_options_context, options_arena.allocator(), uri);
        if (document.diagnostics_request) |request| {
            request.dispose();
            document.diagnostics_request = null;
        }
        const resource = self.allocator.dupe(u8, uri) catch return;
        errdefer self.allocator.free(resource);
        const request = self.allocator.create(DiagnosticsRequest) catch {
            self.allocator.free(resource);
            return;
        };
        document.shared.retain();
        request.* = .{
            .allocator = self.allocator,
            .client = client,
            .document = document.shared,
            .owner = self,
            .resource = resource,
            .version = document.shared.model.getVersionId(),
        };
        request.id = client.requestDiagnostics(
            uri,
            document.version,
            options,
            .{ .context = request, .complete = DiagnosticsRequest.ready },
        ) catch {
            document.shared.release();
            self.allocator.free(resource);
            self.allocator.destroy(request);
            return;
        };
        document.diagnostics_request = .{ .context = request, .disposeFn = DiagnosticsRequest.dispose };
    }

    /// Link request entry point for the terminal link action. A null return
    /// means no callback will fire (no Markdown document for the model).
    pub fn requestLinksForModel(
        self: *MarkdownLanguageFeatures,
        allocator: Allocator,
        model: ITextModel,
        callback: languages.DocumentLinksCallback,
    ) !?IDisposable {
        return requestLinks(self, allocator, model, callback);
    }

    /// Computes the link edits a file move or rename should apply. This is the
    /// native equivalent of the Markdown language client's
    /// `getEditForFileRenames`; the returned disposable cancels the request.
    /// The edits are owned by the caller; the callback receives them once and
    /// must release them with `FileMoveEdits.deinit`.
    pub fn requestFileMoveEdits(
        self: *MarkdownLanguageFeatures,
        allocator: Allocator,
        renames: []const markdown_language.FileRename,
        callback: markdown_language.FileRenameEditsCallback,
    ) !?IDisposable {
        try self.ensureClient();
        const client = self.client orelse return null;
        const request = try allocator.create(FileMoveRequest);
        request.* = .{ .allocator = allocator, .client = client, .callback = callback };
        request.id = client.requestFileRenameEdits(renames, .{ .context = request, .complete = FileMoveRequest.ready }) catch {
            allocator.destroy(request);
            return null;
        };
        return .{ .context = request, .disposeFn = FileMoveRequest.cancel };
    }

    pub fn requestWorkspaceSymbols(
        self: *MarkdownLanguageFeatures,
        allocator: Allocator,
        query: []const u8,
        callback: markdown_language.WorkspaceSymbolsCallback,
    ) !?IDisposable {
        try self.ensureClient();
        const client = self.client orelse return null;
        const request = try allocator.create(WorkspaceSymbolsRequest);
        request.* = .{ .allocator = allocator, .client = client, .callback = callback };
        request.id = client.requestWorkspaceSymbols(query, .{ .context = request, .complete = WorkspaceSymbolsRequest.ready }) catch {
            allocator.destroy(request);
            return null;
        };
        return .{ .context = request, .disposeFn = WorkspaceSymbolsRequest.cancel };
    }

    /// Finds every workspace link to `resource`. Native equivalent of the
    /// Markdown client's `getReferencesToFileInWorkspace`. The callback owns
    /// the delivered `ReferenceLocation` slice and must release it with the
    /// supplied allocator. The returned disposable cancels the pending request
    /// without invoking the callback.
    pub fn requestFileReferences(
        self: *MarkdownLanguageFeatures,
        allocator: Allocator,
        resource: []const u8,
        callback: markdown_language.FileReferencesCallback,
    ) !?IDisposable {
        try self.ensureClient();
        const client = self.client orelse return null;
        const request = try allocator.create(FileReferencesRequest);
        request.* = .{ .allocator = allocator, .client = client, .callback = callback };
        request.id = client.requestFileReferences(resource, .{ .context = request, .complete = FileReferencesRequest.ready }) catch {
            allocator.destroy(request);
            return null;
        };
        return .{ .context = request, .disposeFn = FileReferencesRequest.cancel };
    }

    /// Tracks a shared editor document. Idempotent for split views of the same
    /// document.
    pub fn attachDocument(self: *MarkdownLanguageFeatures, shared: *EditorDocument) void {
        for (self.documents.items) |existing| {
            if (existing.shared == shared) return;
        }
        const document = self.allocator.create(Document) catch return;
        document.* = .{
            .owner = self,
            .shared = shared,
            .diagnostics_task = .{ .queue = self.window, .context = document, .run = Document.runDiagnosticsTask },
        };
        document.content_listener = shared.model.onDidChangeContentWithContextId(document, Document.contentChanged) catch null;
        document.language_listener = shared.model.listenDidChangeLanguage(document, Document.languageChanged) catch null;
        document.dispose_listener = shared.on_will_dispose.listen(document, Document.willDispose) catch null;
        self.documents.append(document) catch {
            document.deinit();
            return;
        };
        document.open();
    }

    fn detachDocumentState(self: *MarkdownLanguageFeatures, document: *Document) void {
        for (self.documents.items, 0..) |candidate, index| {
            if (candidate != document) continue;
            _ = self.documents.orderedRemove(index);
            break;
        }
        document.deinit();
    }

    fn documentForModel(self: *MarkdownLanguageFeatures, model: ITextModel) ?*Document {
        for (self.documents.items) |document| {
            if (document.shared.model.interface().eql(model)) return document;
        }
        return null;
    }

    fn registerProviders(self: *MarkdownLanguageFeatures) !void {
        const features = self.features orelse return;
        self.symbol_registration = try features.document_symbol_provider.register(markdown_selector, .{
            .context = self,
            .display_name = "Markdown",
            .provide_document_symbols = provideDocumentSymbols,
            .request_document_symbols = requestDocumentSymbols,
        });
        errdefer {
            self.symbol_registration.?.dispose();
            self.symbol_registration = null;
        }
        self.folding_registration = try features.folding_range_provider.register(markdown_selector, .{
            .context = self,
            .id = "markdown",
            .provide_folding_ranges = provideFoldingRanges,
            .request_folding_ranges = requestFoldingRanges,
        });
        errdefer {
            self.folding_registration.?.dispose();
            self.folding_registration = null;
        }
        self.definition_registration = try features.definition_provider.register(markdown_selector, .{
            .context = self,
            .requires_window_fiber = true,
            .provide_definition = provideDefinition,
        });
        errdefer {
            self.definition_registration.?.dispose();
            self.definition_registration = null;
        }
        self.highlight_registration = try features.document_highlight_provider.register(markdown_selector, .{
            .context = self,
            .provide_document_highlights = provideDocumentHighlightsFallback,
            .request_document_highlights = requestDocumentHighlights,
        });
        errdefer {
            self.highlight_registration.?.dispose();
            self.highlight_registration = null;
        }
        self.link_registration = try features.link_provider.register(markdown_selector, .{
            .context = self,
            .provide_links = provideLinksFallback,
            .request_links = requestLinks,
        });
        errdefer {
            self.link_registration.?.dispose();
            self.link_registration = null;
        }
        self.completion_registration = try features.completion_provider.register(markdown_selector, .{
            .context = self,
            .provide_completion_items = providePathCompletionsFallback,
            .provide_completion_items_deferred = providePathCompletionsDeferred,
            .trigger_characters = &.{ ".", "/", "#" },
        });
        errdefer {
            self.completion_registration.?.dispose();
            self.completion_registration = null;
        }
        self.selection_range_registration = try features.selection_range_provider.register(markdown_selector, .{
            .context = self,
            .provide_selection_ranges = provideSelectionRangesFallback,
            .request_selection_ranges = requestSelectionRanges,
        });
        errdefer {
            self.selection_range_registration.?.dispose();
            self.selection_range_registration = null;
        }
        self.reference_registration = try features.reference_provider.register(markdown_selector, .{
            .context = self,
            .requires_window_fiber = true,
            .provide_references = provideReferences,
        });
        errdefer {
            self.reference_registration.?.dispose();
            self.reference_registration = null;
        }
        self.rename_registration = try features.rename_provider.register(markdown_selector, .{
            .context = self,
            // The rename skeleton requires a synchronous resolver to consider
            // the provider before it prefers the async request callback.
            .resolve_rename_location = resolveRenameLocationFallback,
            .provide_rename_edits = provideRenameEditsFallback,
            .request_rename_location = requestRenameLocation,
            .request_rename_edits = requestRenameEdits,
        });
        errdefer {
            self.rename_registration.?.dispose();
            self.rename_registration = null;
        }
        self.hover_registration = try features.hover_provider.register(markdown_selector, .{
            .context = self,
            .provide_hover = provideHoverFallback,
            .request_hover = requestHover,
        });
        errdefer {
            self.hover_registration.?.dispose();
            self.hover_registration = null;
        }
        self.code_action_registration = try features.code_action_provider.register(markdown_selector, .{
            .context = self,
            .display_name = "Markdown",
            .provided_kinds = &.{
                code_action_types.CodeActionKind.quick_fix,
                code_action_types.CodeActionKind.refactor,
                code_action_types.CodeActionKind.refactor_extract,
                "source.organizeLinkDefinitions",
            },
            .provide_code_actions = provideCodeActionsFallback,
            .request_code_actions = requestCodeActions,
        });
        errdefer {
            self.code_action_registration.?.dispose();
            self.code_action_registration = null;
        }
        const bundle = self.paste_drop_bundle orelse blk: {
            const created = try paste_drop_providers.Bundle.create(self.allocator, self.paste_drop_settings);
            created.workspace = self.paste_drop_workspace;
            self.paste_drop_bundle = created;
            break :blk created;
        };
        var feature_api = features.interface();
        const paste_drop = try paste_drop_providers.register(bundle, &feature_api, markdown_selector);
        self.update_links_registration = paste_drop.update_links;
        self.paste_url_registration = paste_drop.paste_url;
        self.resource_paste_registration = paste_drop.resource_paste;
        self.drop_registration = paste_drop.drop;
    }

    fn unregisterProviders(self: *MarkdownLanguageFeatures) void {
        if (self.drop_registration) |registration| registration.dispose();
        self.drop_registration = null;
        if (self.resource_paste_registration) |registration| registration.dispose();
        self.resource_paste_registration = null;
        if (self.paste_url_registration) |registration| registration.dispose();
        self.paste_url_registration = null;
        if (self.update_links_registration) |registration| registration.dispose();
        self.update_links_registration = null;
        if (self.code_action_registration) |registration| registration.dispose();
        self.code_action_registration = null;
        if (self.rename_registration) |registration| registration.dispose();
        self.rename_registration = null;
        if (self.hover_registration) |registration| registration.dispose();
        self.hover_registration = null;
        if (self.reference_registration) |registration| registration.dispose();
        self.reference_registration = null;
        if (self.selection_range_registration) |registration| registration.dispose();
        self.selection_range_registration = null;
        if (self.completion_registration) |registration| registration.dispose();
        self.completion_registration = null;
        if (self.link_registration) |registration| registration.dispose();
        self.link_registration = null;
        if (self.highlight_registration) |registration| registration.dispose();
        self.highlight_registration = null;
        if (self.definition_registration) |registration| registration.dispose();
        self.definition_registration = null;
        if (self.folding_registration) |registration| registration.dispose();
        self.folding_registration = null;
        if (self.symbol_registration) |registration| registration.dispose();
        self.symbol_registration = null;
    }

    fn openDocumentFor(self: *MarkdownLanguageFeatures, model: ITextModel) ?struct { document: *Document, client: *markdown_language.Client } {
        const document = self.documentForModel(model) orelse return null;
        if (document.uri == null) return null;
        const client = self.client orelse return null;
        return .{ .document = document, .client = client };
    }

    fn provideDocumentSymbols(_: *anyopaque, _: Allocator, _: ITextModel, _: CancellationToken) anyerror![]languages.DocumentSymbol {
        // The structural provider is asynchronous; synchronous consumers get
        // an empty outline instead of blocking the window.
        return &.{};
    }

    fn provideFoldingRanges(_: *anyopaque, _: Allocator, _: ITextModel, _: CancellationToken) anyerror!?[]const languages.FoldingRange {
        return null;
    }

    fn provideHoverFallback(
        _: *anyopaque,
        _: ITextModel,
        _: Position,
        _: CancellationToken,
        _: ?*const languages.HoverContext,
    ) anyerror!?languages.Hover {
        // Upstream hover is a request/response LSP call; the synchronous
        // contract only exists for immediate providers.
        return null;
    }

    fn requestHover(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        position: Position,
        token: CancellationToken,
        hover_context: ?*const languages.HoverContext,
        callback: languages.HoverCallback,
    ) anyerror!?IDisposable {
        _ = hover_context;
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        try token.throwIfCancellationRequested();
        const found = self.openDocumentFor(model) orelse {
            callback.complete(callback.context, null);
            return null;
        };
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) {
                callback.complete(callback.context, null);
                return null;
            }
        }
        const request = try arena.create(HoverRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
            .callback = callback,
        };
        found.document.shared.retain();
        request.id = found.client.requestHover(
            found.document.uri.?,
            found.document.version,
            editorPositionToService(position),
            .{ .context = request, .complete = HoverRequest.ready },
        ) catch {
            callback.complete(callback.context, null);
            found.document.shared.release();
            return null;
        };
        return .{ .context = request, .disposeFn = HoverRequest.cancel };
    }

    fn provideDefinition(
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        token: CancellationToken,
    ) anyerror![]languages.LocationLink {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return &.{};
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) return &.{};
        }
        const location = found.client.definition(
            found.document.uri.?,
            found.document.version,
            .{ .line = position.lineNumber - 1, .character = position.column - 1 },
            token,
        ) catch return &.{};
        const value = location orelse return &.{};
        var owned = value;
        defer owned.deinit(found.client.allocator);
        const links = try allocator.alloc(languages.LocationLink, 1);
        errdefer allocator.free(links);
        const range = Range.init(
            value.range.start.line + 1,
            value.range.start.character + 1,
            value.range.end.line + 1,
            value.range.end.character + 1,
        );
        links[0] = .{
            .uri = try allocator.dupe(u8, value.uri),
            .range = Range.init(range.startLineNumber, range.startColumn, range.endLineNumber, range.endColumn),
            .target_selection_range = range,
        };
        return links;
    }

    fn provideDocumentHighlightsFallback(_: *anyopaque, allocator: Allocator, _: ITextModel, _: Position, _: CancellationToken) anyerror!?[]const languages.DocumentHighlight {
        _ = allocator;
        return null;
    }

    fn requestDocumentHighlights(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        position: Position,
        _: CancellationToken,
        callback: languages.DocumentHighlightCallback,
    ) anyerror!?IDisposable {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse {
            callback.complete(callback.context, null);
            return null;
        };
        if (!self.occurrencesHighlightEnabled(found.document.uri)) {
            callback.complete(callback.context, null);
            return null;
        }
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) {
                callback.complete(callback.context, null);
                return null;
            }
        }
        const request = try arena.create(HighlightRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
            .callback = callback,
        };
        found.document.shared.retain();
        request.id = found.client.requestDocumentHighlights(
            found.document.uri.?,
            found.document.version,
            .{ .line = position.lineNumber - 1, .character = position.column - 1 },
            .{ .context = request, .complete = HighlightRequest.ready },
        ) catch {
            callback.complete(callback.context, null);
            found.document.shared.release();
            return null;
        };
        return .{ .context = request, .disposeFn = HighlightRequest.cancel };
    }

    fn provideLinksFallback(_: *anyopaque, _: Allocator, _: ITextModel, _: CancellationToken) anyerror!?languages.LinksList {
        return null;
    }

    fn requestLinks(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        callback: languages.DocumentLinksCallback,
    ) anyerror!?IDisposable {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return null;
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) return null;
        }
        const request = try arena.create(LinksRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
            .callback = callback,
        };
        found.document.shared.retain();
        request.id = found.client.requestDocumentLinks(
            found.document.uri.?,
            found.document.version,
            .{ .context = request, .complete = LinksRequest.ready },
        ) catch {
            callback.complete(callback.context, null);
            found.document.shared.release();
            return null;
        };
        return .{ .context = request, .disposeFn = LinksRequest.cancel };
    }

    fn disposeNoop(_: *anyopaque) void {}

    fn provideReferences(
        context: *anyopaque,
        allocator: Allocator,
        model: ITextModel,
        position: Position,
        reference_context: languages.ReferenceContext,
        token: CancellationToken,
    ) anyerror![]languages.Location {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return &.{};
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) return &.{};
        }
        const locations = found.client.references(
            found.document.uri.?,
            found.document.version,
            .{ .line = position.lineNumber - 1, .character = position.column - 1 },
            reference_context.include_declaration,
            token,
        ) catch return &.{};
        defer {
            for (locations) |*location| location.deinit(found.client.allocator);
            found.client.allocator.free(locations);
        }
        const result = try allocator.alloc(languages.Location, locations.len);
        var initialized: usize = 0;
        errdefer {
            for (result[0..initialized]) |location| allocator.free(location.uri);
            allocator.free(result);
        }
        for (locations, 0..) |location, index| {
            result[index] = .{
                .uri = try allocator.dupe(u8, location.uri),
                .range = Range.init(
                    location.range.start.line + 1,
                    location.range.start.character + 1,
                    location.range.end.line + 1,
                    location.range.end.character + 1,
                ),
            };
            initialized = index + 1;
        }
        return result;
    }

    fn provideSelectionRangesFallback(
        _: *anyopaque,
        allocator: Allocator,
        _: ITextModel,
        positions: []const Position,
        _: CancellationToken,
    ) anyerror![]const []const languages.SelectionRange {
        const buckets = try allocator.alloc([]languages.SelectionRange, positions.len);
        for (buckets) |*bucket| bucket.* = &.{};
        return buckets;
    }

    fn requestSelectionRanges(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        positions: []const Position,
        callback: languages.SelectionRangesCallback,
    ) anyerror!IDisposable {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse {
            callback.complete(callback.context, error.ServerUnavailable);
            return .{ .context = self, .disposeFn = disposeNoop };
        };
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) {
                callback.complete(callback.context, error.ServerUnavailable);
                return .{ .context = self, .disposeFn = disposeNoop };
            }
        }
        const positions_copy = try arena.dupe(Position, positions);
        const request = try arena.create(SelectionRangeRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
            .positions = positions_copy,
            .callback = callback,
        };
        var service_positions = try arena.alloc(@import("markdownLanguageService/vscode-markdown-languageservice/src/types/position.zig").Position, positions.len);
        for (positions, 0..) |position, index| {
            service_positions[index] = .{ .line = position.lineNumber - 1, .character = position.column - 1 };
        }
        found.document.shared.retain();
        request.id = found.client.requestSelectionRanges(
            found.document.uri.?,
            found.document.version,
            service_positions,
            .{ .context = request, .complete = SelectionRangeRequest.ready },
        ) catch {
            found.document.shared.release();
            callback.complete(callback.context, error.ServerUnavailable);
            return .{ .context = self, .disposeFn = disposeNoop };
        };
        return .{ .context = request, .disposeFn = SelectionRangeRequest.cancel };
    }

    fn providePathCompletionsFallback(_: *anyopaque, _: Allocator, _: ITextModel, _: Position, _: completion.CompletionContext, _: CancellationToken) anyerror!completion.CompletionList {
        return .{};
    }

    fn providePathCompletionsDeferred(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        position: Position,
        _: completion.CompletionContext,
        _: CancellationToken,
    ) anyerror!?completion.CompletionRequest {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return null;
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) return null;
        }
        const request = try arena.create(PathCompletionRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
        };
        found.document.shared.retain();
        const settings = self.pathCompletionSettings(found.document.uri);
        request.id = found.client.requestPathCompletions(
            found.document.uri.?,
            found.document.version,
            .{ .line = position.lineNumber - 1, .character = position.column - 1 },
            settings.enabled,
            settings.include_workspace_header_completions,
            .{ .context = request, .complete = PathCompletionRequest.ready },
        ) catch {
            found.document.shared.release();
            return null;
        };
        return .{
            .context = request,
            .on_complete = PathCompletionRequest.onComplete,
            .cancel = PathCompletionRequest.cancel,
        };
    }

    fn requestDocumentSymbols(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        callback: languages.DocumentSymbolCallback,
    ) anyerror!?IDisposable {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse return null;
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) return null;
        }
        const request = try arena.create(SymbolRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
            .callback = callback,
        };
        found.document.shared.retain();
        request.id = found.client.requestDocumentSymbols(
            found.document.uri.?,
            found.document.version,
            true,
            .{ .context = request, .complete = SymbolRequest.ready },
        ) catch {
            found.document.shared.release();
            return null;
        };
        return .{ .context = request, .disposeFn = SymbolRequest.cancel };
    }

    fn requestFoldingRanges(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        callback: languages.FoldingRangesCallback,
    ) anyerror!IDisposable {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse {
            callback.complete(callback.context, null);
            return .none;
        };
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) {
                callback.complete(callback.context, null);
                return .none;
            }
        }
        const request = try arena.create(FoldingRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
            .callback = callback,
        };
        found.document.shared.retain();
        request.id = found.client.requestFoldingRanges(
            found.document.uri.?,
            found.document.version,
            .{ .context = request, .complete = FoldingRequest.ready },
        ) catch {
            callback.complete(callback.context, null);
            found.document.shared.release();
            return .none;
        };
        return .{ .context = request, .disposeFn = FoldingRequest.cancel };
    }

    fn resolveRenameLocationFallback(
        _: *anyopaque,
        _: Allocator,
        _: ITextModel,
        _: Position,
        _: CancellationToken,
    ) anyerror!?languages.RenameLocation {
        // Reached only through the synchronous contract; the async request
        // path is the one the rename skeleton invokes on the window queue.
        return error.ServerUnavailable;
    }

    fn provideRenameEditsFallback(
        _: *anyopaque,
        _: Allocator,
        _: ITextModel,
        _: Position,
        _: []const u8,
        _: CancellationToken,
    ) anyerror!?languages.RenameEdit {
        // The async request path is the one the rename skeleton uses; the
        // synchronous fallback cannot reach the worker without blocking.
        return error.ServerUnavailable;
    }

    fn requestRenameLocation(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        position: Position,
        callback: languages.RenameLocationCallback,
    ) anyerror!IDisposable {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse {
            callback.complete(callback.context, null);
            return .none;
        };
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) {
                callback.complete(callback.context, null);
                return .none;
            }
        }
        const request = try arena.create(RenameLocationRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
            .callback = callback,
        };
        found.document.shared.retain();
        request.id = found.client.requestPrepareRename(
            found.document.uri.?,
            found.document.version,
            editorPositionToService(position),
            .{ .context = request, .complete = RenameLocationRequest.ready },
        ) catch {
            callback.complete(callback.context, null);
            found.document.shared.release();
            return .none;
        };
        return .{ .context = request, .disposeFn = RenameLocationRequest.cancel };
    }

    fn requestRenameEdits(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        position: Position,
        new_name: []const u8,
        callback: languages.RenameEditCallback,
    ) anyerror!IDisposable {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse {
            callback.complete(callback.context, null);
            return .none;
        };
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) {
                callback.complete(callback.context, null);
                return .none;
            }
        }
        const request = try arena.create(RenameEditsRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
            .callback = callback,
        };
        found.document.shared.retain();
        request.id = found.client.requestRenameEdits(
            found.document.uri.?,
            found.document.version,
            editorPositionToService(position),
            new_name,
            .{ .context = request, .complete = RenameEditsRequest.ready },
        ) catch {
            callback.complete(callback.context, null);
            found.document.shared.release();
            return .none;
        };
        return .{ .context = request, .disposeFn = RenameEditsRequest.cancel };
    }

    fn provideCodeActionsFallback(
        _: *anyopaque,
        _: Allocator,
        _: ITextModel,
        _: Range,
        _: languages.CodeActionContext,
        _: CancellationToken,
    ) anyerror!languages.CodeActionList {
        // Code action requests are asynchronous so the window thread never
        // waits on the worker.
        return .{};
    }

    fn requestCodeActions(
        context: *anyopaque,
        arena: Allocator,
        model: ITextModel,
        range: Range,
        action_context: languages.CodeActionContext,
        _: CancellationToken,
        callback: languages.CodeActionCallback,
    ) anyerror!?IDisposable {
        const self: *MarkdownLanguageFeatures = @ptrCast(@alignCast(context));
        const found = self.openDocumentFor(model) orelse {
            callback.complete(callback.context, .{});
            return null;
        };
        if (found.document.version != @as(i64, @intCast(model.getVersionId()))) {
            found.document.syncFull();
            if (found.document.uri == null) {
                callback.complete(callback.context, .{});
                return null;
            }
        }
        const only = try convertOnly(arena, action_context.only);
        const diagnostics = try self.collectCodeActionDiagnostics(arena, model, range, action_context.diagnostics);
        const request = try arena.create(CodeActionsRequest);
        request.* = .{
            .allocator = arena,
            .client = found.client,
            .document = found.document.shared,
            .version = model.getVersionId(),
            .callback = callback,
        };
        found.document.shared.retain();
        request.id = found.client.requestCodeActions(
            found.document.uri.?,
            found.document.version,
            editorRangeToService(range),
            .{
                .only = only,
                .diagnostics = diagnostics,
                .trigger_kind = action_context.trigger_kind,
            },
            .{ .context = request, .complete = CodeActionsRequest.ready },
        ) catch {
            callback.complete(callback.context, .{});
            found.document.shared.release();
            return null;
        };
        return .{ .context = request, .disposeFn = CodeActionsRequest.cancel };
    }

    fn convertOnly(arena: Allocator, only: ?[]const u8) ![]const []const u8 {
        const kind = only orelse return &.{};
        const list = try arena.alloc([]const u8, 1);
        list[0] = try arena.dupe(u8, kind);
        return list;
    }
};

test "markdown features: image link hover and non-link null" {
    const testing = std.testing;
    const allocator = testing.allocator;
    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var service = LanguageFeaturesService.init(allocator);
    defer service.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &service, testing.io, null);
    defer markdown.deinit();

    const editor = try Editor.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "![img](./cat.png)",
        "test.md",
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const providers = try service.hover_provider.ordered(allocator, editor.model, false);
    defer allocator.free(providers);
    try testing.expectEqual(@as(usize, 1), providers.len);
    try testing.expect(providers[0].request_hover != null);

    const Harness = struct {
        value: anyerror!?languages.Hover = null,
        fn ready(context: *anyopaque, hover: anyerror!?languages.Hover) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.value = hover;
        }
    };
    var harness = Harness{};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    // `![img](./cat.png)`: the href occupies zero-based columns 7..16, so the
    // editor position is line 1, column 11.
    const request = try providers[0].request_hover.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        Position.init(1, 11),
        .None,
        null,
        .{ .context = &harness, .complete = Harness.ready },
    );
    defer if (request) |value| value.dispose();
    _ = markdown.dispatchResponses(true);

    const hover = (try harness.value) orelse return error.TestExpectedHover;
    try testing.expectEqual(@as(usize, 1), hover.contents.len);
    try testing.expect(std.mem.indexOf(u8, hover.contents[0].value, "cat.png") != null);
    try testing.expect(std.mem.indexOf(u8, hover.contents[0].value, "|width=300") != null);
    try testing.expect(hover.range != null);
    try testing.expectEqual(Range.init(1, 8, 1, 17), hover.range.?);

    // A position outside the link href has no hover.
    const outside = try providers[0].request_hover.?(
        providers[0].context,
        arena.allocator(),
        editor.model.interface(),
        Position.init(1, 1),
        .None,
        null,
        .{ .context = &harness, .complete = Harness.ready },
    );
    defer if (outside) |value| value.dispose();
    _ = markdown.dispatchResponses(true);
    try testing.expect((try harness.value) == null);
}

test "markdown features: file move edits are computed for workspace links" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "notes.md",
        .data = "[target](./target.md)\n",
    });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "target.md",
        .data = "# Target\n",
    });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(testing.io, &root_buffer);
    const root = root_buffer[0..root_len];

    var old_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const old_len = try tmp.dir.realPathFile(testing.io, "target.md", &old_buffer);
    const old_path = old_buffer[0..old_len];
    const new_path = try std.fs.path.join(allocator, &.{ root, "renamed.md" });
    defer allocator.free(new_path);

    // Move the file exactly as the workbench file operation would.
    try std.Io.Dir.cwd().rename(old_path, std.Io.Dir.cwd(), new_path, testing.io);

    const old_uri = try std_uri.resourceKey(allocator, .{ .scheme = "file", .path = .{ .raw = old_path } });
    defer allocator.free(old_uri);
    const new_uri = try std_uri.resourceKey(allocator, .{ .scheme = "file", .path = .{ .raw = new_path } });
    defer allocator.free(new_uri);

    const catalog = try @import("languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, testing.io);
    defer catalog.deinit();
    var service = LanguageFeaturesService.init(allocator);
    defer service.deinit();
    const markdown = try MarkdownLanguageFeatures.create(allocator, &service, testing.io, null);
    defer markdown.deinit();
    markdown.setWorkspaceFolder(root);

    const notes_path = try std.fs.path.join(allocator, &.{ root, "notes.md" });
    defer allocator.free(notes_path);
    const editor = try Editor.createFromTextWithLanguageCatalog(
        allocator,
        testing.io,
        "[target](./target.md)\n",
        notes_path,
        80,
        24,
        catalog.interface(),
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    markdown.attachDocument(editor.document);

    const Harness = struct {
        value: anyerror!?markdown_language.FileMoveEdits = null,
        fn ready(context: *anyopaque, edits: anyerror!?markdown_language.FileMoveEdits) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.value = edits;
        }
    };
    var harness = Harness{};
    const renames = [_]markdown_language.FileRename{.{ .old_uri = old_uri, .new_uri = new_uri }};
    const request = try markdown.requestFileMoveEdits(
        allocator,
        &renames,
        .{ .context = &harness, .complete = Harness.ready },
    );
    try testing.expect(request != null);
    _ = markdown.dispatchResponses(true);

    const edits = (try harness.value) orelse return error.TestExpectedEdits;
    var owned = edits;
    defer owned.deinit();
    try testing.expectEqual(@as(usize, 1), owned.edit.document_edits.len);
    const document_edit = owned.edit.document_edits[0];
    try testing.expect(std.mem.endsWith(u8, document_edit.uri, "/notes.md"));
    try testing.expectEqual(@as(usize, 1), document_edit.edits.len);
    try testing.expectEqualStrings("./renamed.md", document_edit.edits[0].new_text);
    try testing.expectEqual(@as(usize, 1), owned.participating_new_uris.len);
    try testing.expectEqualStrings(new_uri, owned.participating_new_uris[0]);
}
