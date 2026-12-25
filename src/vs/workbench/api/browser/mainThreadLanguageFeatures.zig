// Port of the baseline subset of
// `src/vs/workbench/api/browser/mainThreadLanguageFeatures.ts`.
//
// Ported features: hover, completion, definition, declaration,
// implementation, type definition, references, document/workspace symbols, single- and
// multi-document highlights, folding/selection ranges, signature help, rename, semantic tokens, inlay hints, CodeLens, code actions,
// document/range/on-type formatting and document links. The actor stores providers by handle
// in `LanguageFeaturesService`, converts the extension-host DTOs into editor
// types and forwards provider calls back to `ExtHostLanguageFeatures`.
//
// Terminal adaptation: existing synchronous providers have bounded timeouts;
// Hover, CodeLens, document highlights, document links and code-action
// providers use cancellable RPC continuations. Code-action workspace edits are
// revived into typed bulk-edit operations; their raw DTOs also preserve
// extension command and public provider result conversion.

const ITextModel = @import("../../../editor/common/model.zig").ITextModel;
const editor_model_mod = @import("../../../editor/common/model.zig");
const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const protocol = @import("../common/extHost.protocol.zig");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const proxyIdentifier = @import("../../services/extensions/common/proxyIdentifier.zig");
const cancellation = @import("../../../base/common/cancellation.zig");
const CancellationToken = cancellation.CancellationToken;
const lifecycle = @import("../../../base/common/lifecycle.zig");
const IDisposable = lifecycle.IDisposable;
const TextModel = @import("../../../editor/common/model/textModel.zig").TextModel;
const Position = @import("../../../editor/common/core/position.zig").Position;
const Range = @import("../../../editor/common/core/range.zig").Range;
const languages = @import("../../../editor/common/languages.zig");
const completion = @import("../../../editor/common/languages/completion.zig");
const parseSelector = @import("../common/extHostTypeConverters.zig").parseSelector;
const std_uri = @import("../../../base/common/stdUri.zig");
const position_converter = @import("../common/positionConverter.zig");
const workspace_symbols = @import("../../contrib/search/common/search.zig");
const features_mod = @import("../../../editor/common/services/languageFeaturesService.zig");
const WorkbenchLanguageCatalog = @import("../../services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog;

pub const ProviderError = error{
    RequestFailed,
    InvalidResult,
    Timeout,
    ServerUnavailable,
};

pub const HostProxy = struct {
    context: *anyopaque,
    request: *const fn (
        context: *anyopaque,
        allocator: Allocator,
        method: []const u8,
        args: []const rpc.Arg,
        token: ?CancellationToken,
        timeout_ms: u32,
    ) anyerror!std.json.Value,
    notify: *const fn (context: *anyopaque, method: []const u8, args: []const rpc.Arg) anyerror!void,
    request_async: ?*const fn (context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) anyerror!IDisposable = null,
};

const timeout_hover_ms: u32 = 5_000;
const timeout_default_ms: u32 = 10_000;
const timeout_format_ms: u32 = 10_000;

const Registration = struct {
    owner: *MainThreadLanguageFeatures,
    handle: u32,
    arena: std.heap.ArenaAllocator,
    disposable: ?IDisposable = null,
    hover_arena: ?*std.heap.ArenaAllocator = null,
    code_lens_state: ?*CodeLensState = null,
    workspace_symbol_state: ?*WorkspaceSymbolState = null,
    folding_state: ?*FoldingState = null,
    semantic_state: ?*SemanticState = null,
    inlay_state: ?*InlayState = null,
};

const HoverState = struct {
    registration: *Registration,
    arena: *std.heap.ArenaAllocator,
};
const CompletionState = struct {
    registration: *Registration,
    trigger_characters: []const []const u8,
    supports_resolve: bool,
    extension_id: ?[]const u8,
};
const LocationState = struct { registration: *Registration };
const ReferenceState = struct { registration: *Registration };
const DocumentSymbolState = struct {
    registration: *Registration,
    display_name: []const u8,
};
const CodeLensState = struct {
    registration: *Registration,
    event_handle: ?u32 = null,
    changed: @import("../../../base/common/event.zig").Emitter(void),
};
const CodeActionState = struct {
    registration: *Registration,
    display_name: []const u8,
    extension_id: []const u8,
    provided_kinds: ?[]const []const u8,
    documentation: []const languages.CodeActionDocumentation,
    supports_resolve: bool,
};
const FormattingState = struct {
    registration: *Registration,
    extension_id: []const u8,
    display_name: []const u8,
    supports_ranges: bool = false,
    trigger_characters: []const []const u8 = &.{},
};

const code_lens_model = @import("../../../editor/contrib/codelens/browser/codelens.zig");
const EditorDocument = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const CommandRegistry = @import("../../browser/commands.zig").CommandRegistry;
const WindowDispatch = @import("../../../base/common/windowDispatch.zig");

/// Async command result ownership: the provider cache stays alive for the
/// upstream 100 ms grace period after delivering the CodeLens DTOs.
const CodeLensCommandRequest = struct {
    owner: *MainThreadLanguageFeatures,
    document: *EditorDocument,
    commands: *CommandRegistry,
    execution: code_lens_model.Execution,
    /// Provider contexts captured when the command begins. Provider
    /// unregistration only cancels commands that may still call that
    /// provider's extension-host adapter.
    provider_contexts: std.ArrayList(*anyopaque) = .empty,
    cleanup: WindowDispatch.Task,
    channel: ?*rpc.RpcProtocol = null,
    request_id: u32 = 0,

    fn start(context: *anyopaque, channel: *rpc.RpcProtocol, request_id: u32) void {
        const self: *CodeLensCommandRequest = @ptrCast(@alignCast(context));
        self.channel = channel;
        self.request_id = request_id;
        self.run() catch |err| onComplete(self, err);
    }

    fn run(self: *CodeLensCommandRequest) !void {
        const providers = try self.owner.features.code_lens_provider.ordered(self.owner.allocator, self.document.model, false);
        defer self.owner.allocator.free(providers);
        for (providers) |provider| try self.provider_contexts.append(self.owner.allocator, provider.context);
        const command = self.commands.get("_executeCodeLensProvider") orelse return error.CommandNotFound;
        const args: code_lens_model.ExecuteCodeLensProviderArgs = .{ .execution = &self.execution, .providers = providers };
        try command.executeWithArgument(@import("../../../platform/commands/common/commands.zig").CommandArgument.from(code_lens_model.ExecuteCodeLensProviderArgs, &args));
    }

    fn onComplete(context: *anyopaque, result: anyerror![]const languages.CodeLens) void {
        const self: *CodeLensCommandRequest = @ptrCast(@alignCast(context));
        if (self.channel) |channel| {
            var scratch = std.heap.ArenaAllocator.init(self.owner.allocator);
            defer scratch.deinit();
            const value = self.serialize(scratch.allocator(), result) catch |err| {
                channel.sendReply(self.request_id, .{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
                self.channel = null;
                self.cleanup.schedule(@import("../../../base/common/timeCompat.zig").milliTimestamp(self.cleanup.queue.?.io) + 100);
                return;
            };
            channel.sendReply(self.request_id, .{ .json = value });
            self.channel = null;
        }
        self.cleanup.schedule(@import("../../../base/common/timeCompat.zig").milliTimestamp(self.cleanup.queue.?.io) + 100);
    }

    fn serialize(self: *CodeLensCommandRequest, a: Allocator, result: anyerror![]const languages.CodeLens) !std.json.Value {
        var rows = std.json.Array.init(a);
        for (try result) |lens| {
            var item: std.json.ObjectMap = .empty;
            try item.put(a, "range", try rangeJson(a, self.document.model.interface(), lens.range));
            if (lens.command) |command| {
                var dto: std.json.ObjectMap = .empty;
                try dto.put(a, "id", .{ .string = command.id });
                try dto.put(a, "title", .{ .string = command.title });
                if (command.arguments) |args| try dto.put(a, "arguments", args);
                try item.put(a, "command", .{ .object = dto });
            }
            try rows.append(.{ .object = item });
        }
        return .{ .array = rows };
    }

    fn onCleanup(context: *anyopaque, _: i64, _: bool) bool {
        const self: *CodeLensCommandRequest = @ptrCast(@alignCast(context));
        self.dispose();
        return false;
    }

    fn dispose(self: *CodeLensCommandRequest) void {
        self.cleanup.schedule(null);
        for (self.owner.code_lens_commands.items, 0..) |candidate, index| {
            if (candidate != self) continue;
            _ = self.owner.code_lens_commands.swapRemove(index);
            break;
        }
        self.provider_contexts.deinit(self.owner.allocator);
        self.execution.deinit();
        self.document.release();
        self.owner.allocator.destroy(self);
    }

    fn usesProviderContext(self: *const CodeLensCommandRequest, context: *anyopaque) bool {
        for (self.provider_contexts.items) |candidate| {
            if (candidate == context) return true;
        }
        return false;
    }

    fn cancel(self: *CodeLensCommandRequest) void {
        if (self.channel) |channel| channel.sendReply(self.request_id, .{ .err = .{ .name = "Canceled", .message = "CodeLens provider disposed" } });
        self.dispose();
    }
};

pub const InlineProvider = @import("../../../editor/common/languages/inlineCompletions.zig").Provider;
pub const InlineCompletionChange = struct {
    handle: u32,
    hint: ?std.json.Value = null,
};

const hover_model = @import("../../../editor/contrib/hover/browser/getHover.zig");
const occurrence_model = @import("../../../editor/contrib/wordHighlighter/browser/wordHighlighter.zig");
const resolver = @import("../../../editor/common/services/resolverService.zig");

const location_model = @import("../../../editor/contrib/gotoSymbol/browser/goToSymbol.zig");
const Window = @import("../../../base/common/windowDispatch.zig");

pub const ModelPositionCommand = union(enum) {
    document_highlights,
    hover,
    hover_recursive,
    location: location_model.ProviderCommand,

    pub fn id(self: ModelPositionCommand) []const u8 {
        return switch (self) {
            .document_highlights => "_executeDocumentHighlights",
            .hover => "_executeHoverProvider",
            .hover_recursive => "_executeHoverProvider_recursive",
            .location => |command| command.id(),
        };
    }

    pub fn fromId(command: []const u8) ?ModelPositionCommand {
        for ([_]ModelPositionCommand{ .document_highlights, .hover, .hover_recursive }) |value| if (std.mem.eql(u8, command, value.id())) return value;
        if (location_model.ProviderCommand.fromId(command)) |value| return .{ .location = value };
        return null;
    }
};

// registerModelAndPositionCommand retains the resolved model throughout the
// asynchronous provider execution, including an unmounted resource.
const ModelPositionCommandRequest = struct {
    owner: *MainThreadLanguageFeatures,
    commands: *CommandRegistry,
    command: ModelPositionCommand,
    arena: std.heap.ArenaAllocator,
    hover_items: std.json.Array,
    hover_error: ?anyerror = null,
    pending_hover: ?IDisposable = null,
    resolver_service: resolver.ITextModelService,
    resource_string: []const u8,
    input_position: Position, // upstream UTF-16 columns
    document: ?*EditorDocument,
    reference: ?resolver.ModelReference = null,
    resolving: ?resolver.ModelReferenceRequest = null,
    pending: ?*occurrence_model.OccurrenceRequest = null,
    window: *Window.Queue,
    location_future: ?std.Io.Future(anyerror![]languages.LocationLink) = null,
    location_source: ?cancellation.CancellationTokenSource = null,
    location_listener: ?@import("../../../base/common/event.zig").SignalSubscription = null,
    location_done: Window.Task = .{},
    channel: ?*rpc.RpcProtocol = null,
    request_id: u32 = 0,
    starting: bool = false,
    finished: bool = false,

    fn start(context: *anyopaque, channel: *rpc.RpcProtocol, request_id: u32) void {
        const self: *ModelPositionCommandRequest = @ptrCast(@alignCast(context));
        self.channel = channel;
        self.request_id = request_id;
        if (self.document) |document| {
            self.run(document.model);
        } else {
            const uri = std.Uri.parse(self.resource_string) catch |err| return self.fail(err);
            self.resolving = self.resolver_service.createModelReference(uri, .{ .context = self, .complete = modelReady }) catch |err| return self.fail(err);
        }
    }

    fn modelReady(context: *anyopaque, result: resolver.ModelReferenceResult) void {
        const self: *ModelPositionCommandRequest = @ptrCast(@alignCast(context));
        self.resolving = null;
        switch (result) {
            .failure => |err| self.fail(err),
            .resolved => |reference| {
                self.reference = reference;
                self.run(reference.object.textEditorModel);
            },
        }
    }

    fn currentModel(self: *ModelPositionCommandRequest) *TextModel {
        return if (self.document) |document| document.model else self.reference.?.object.textEditorModel;
    }

    fn run(self: *ModelPositionCommandRequest, model: *TextModel) void {
        const command = self.commands.get(self.command.id()) orelse return self.fail(error.CommandNotFound);
        const position = Position.init(self.input_position.lineNumber, columnForModel(model.interface(), self.input_position.lineNumber, self.input_position.column));
        self.starting = true;
        switch (self.command) {
            .document_highlights => {
                const args: occurrence_model.ExecuteDocumentHighlightsArgs = .{
                    .allocator = self.owner.allocator,
                    .registry = &self.owner.features.document_highlight_provider,
                    .model = model,
                    .position = position,
                    .listener = .{ .context = self, .complete = ready },
                    .pending = &self.pending,
                };
                command.executeWithArgument(@import("../../../platform/commands/common/commands.zig").CommandArgument.from(occurrence_model.ExecuteDocumentHighlightsArgs, &args)) catch |err| self.fail(err);
            },
            .location => |provider_command| self.startLocations(provider_command, model, position) catch |err| self.fail(err),
            .hover, .hover_recursive => {
                const args: hover_model.ExecuteHoverProviderArgs = .{
                    .allocator = self.owner.allocator,
                    .registry = &self.owner.features.hover_provider,
                    .model = model,
                    .position = position,
                    .listener = .{ .context = self, .emit = hoverResult, .complete = hoverComplete },
                    .pending = &self.pending_hover,
                };
                command.executeWithArgument(@import("../../../platform/commands/common/commands.zig").CommandArgument.from(hover_model.ExecuteHoverProviderArgs, &args)) catch |err| self.fail(err);
            },
        }
        self.starting = false;
        if (self.finished) self.dispose();
    }

    fn cancelLocations(_: usize, self: *ModelPositionCommandRequest) !void {
        if (self.location_source) |*source| source.cancel();
    }

    fn startLocations(self: *ModelPositionCommandRequest, command: location_model.ProviderCommand, model: *TextModel, position: Position) !void {
        self.location_source = try .init(self.owner.allocator);
        self.location_listener = try command.registryChanged(self.owner.features).listenDisposable(self, cancelLocations);
        self.location_future = try self.window.io.concurrent(collectLocations, .{ self, model, position });
    }

    fn collectLocations(self: *ModelPositionCommandRequest, model: *TextModel, position: Position) anyerror![]languages.LocationLink {
        defer self.location_done.post();
        var result: []languages.LocationLink = &.{};
        const arguments: location_model.ExecuteLocationProviderArgs = .{
            .allocator = self.arena.allocator(),
            .features = self.owner.features,
            .model = model,
            .position = position,
            .token = try self.location_source.?.token(),
            .result = &result,
        };
        const command = self.commands.get(self.command.id()) orelse return error.CommandNotFound;
        try command.executeWithArgument(@import("../../../platform/commands/common/commands.zig").CommandArgument.from(location_model.ExecuteLocationProviderArgs, &arguments));
        try arguments.token.throwIfCancellationRequested();
        return result;
    }

    fn locationCompleted(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ModelPositionCommandRequest = @ptrCast(@alignCast(context));
        var future = self.location_future orelse return false;
        self.location_future = null;
        const links = future.await(self.window.io) catch |err| {
            self.fail(err);
            return false;
        };
        const result = self.locationResult(links) catch |err| {
            self.fail(err);
            return false;
        };
        self.reply(.{ .json = result });
        return true;
    }

    fn locationResult(self: *ModelPositionCommandRequest, links: []const languages.LocationLink) !std.json.Value {
        const a = self.arena.allocator();
        const model = self.currentModel();
        var locations = std.json.Array.init(a);
        for (links) |link| {
            var dto: std.json.ObjectMap = .empty;
            try dto.put(a, "uri", try std_uri.jsonComponents(a, try std.Uri.parse(link.uri)));
            try dto.put(a, "range", if (link.range_utf16) |range| try locationRangeJson(a, range) else try rangeJson(a, model.interface(), link.range));
            if (!self.command.location.referencesOnly() and link.is_location_link) {
                try dto.put(a, "targetSelectionRange", if (link.target_selection_range_utf16) |range| try locationRangeJson(a, range) else try rangeJson(a, model.interface(), link.target_selection_range));
                if (link.origin_selection_range) |range| try dto.put(a, "originSelectionRange", try rangeJson(a, model.interface(), range));
            }
            try locations.append(.{ .object = dto });
        }
        return .{ .array = locations };
    }

    fn hoverResult(context: *anyopaque, result: hover_model.HoverProviderResult) void {
        const self: *ModelPositionCommandRequest = @ptrCast(@alignCast(context));
        if (self.hover_error != null) return;
        self.appendHover(result.hover) catch |err| {
            self.hover_error = err;
        };
    }

    fn appendHover(self: *ModelPositionCommandRequest, hover: languages.Hover) !void {
        const a = self.arena.allocator();
        var dto: std.json.ObjectMap = .empty;
        if (hover.range) |range| try dto.put(a, "range", try rangeJson(a, self.currentModel().interface(), range));
        var contents = std.json.Array.init(a);
        for (hover.contents) |content| {
            var item: std.json.ObjectMap = .empty;
            try item.put(a, "value", .{ .string = try a.dupe(u8, content.value) });
            if (content.is_trusted) |flag| try item.put(a, "isTrusted", .{ .bool = flag });
            if (content.support_theme_icons) |flag| try item.put(a, "supportThemeIcons", .{ .bool = flag });
            if (content.support_html) |flag| try item.put(a, "supportHtml", .{ .bool = flag });
            try contents.append(.{ .object = item });
        }
        try dto.put(a, "contents", .{ .array = contents });
        if (hover.can_increase_verbosity) |flag| try dto.put(a, "canIncreaseVerbosity", .{ .bool = flag });
        if (hover.can_decrease_verbosity) |flag| try dto.put(a, "canDecreaseVerbosity", .{ .bool = flag });
        try self.hover_items.append(.{ .object = dto });
    }

    fn hoverComplete(context: *anyopaque) void {
        const self: *ModelPositionCommandRequest = @ptrCast(@alignCast(context));
        self.pending_hover = null;
        if (self.hover_error) |err| return self.fail(err);
        self.reply(.{ .json = .{ .array = self.hover_items } });
    }

    fn ready(context: *anyopaque, result: *occurrence_model.OccurrenceResult) void {
        const self: *ModelPositionCommandRequest = @ptrCast(@alignCast(context));
        self.pending = null;
        defer result.dispose();
        const model = self.currentModel();
        var scratch = std.heap.ArenaAllocator.init(self.owner.allocator);
        defer scratch.deinit();
        const highlights = result.get(model.uri()) orelse return self.reply(.empty);
        const a = scratch.allocator();
        var items = std.json.Array.init(a);
        for (highlights) |highlight| {
            var dto: std.json.ObjectMap = .empty;
            dto.put(a, "range", rangeJson(a, model.interface(), highlight.range) catch |err| return self.fail(err)) catch |err| return self.fail(err);
            if (highlight.kind) |kind| dto.put(a, "kind", .{ .integer = @backingInt(kind) }) catch |err| return self.fail(err);
            items.append(.{ .object = dto }) catch |err| return self.fail(err);
        }
        self.reply(.{ .json = .{ .array = items } });
    }

    fn fail(self: *ModelPositionCommandRequest, err: anyerror) void {
        self.reply(.{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
    }

    fn reply(self: *ModelPositionCommandRequest, value: rpc.HandlerReply) void {
        if (self.finished) return;
        self.finished = true;
        if (self.channel) |channel| channel.sendReply(self.request_id, value);
        self.channel = null;
        if (!self.starting) self.dispose();
    }

    fn dispose(self: *ModelPositionCommandRequest) void {
        if (self.resolving) |request| request.cancel();
        if (self.pending) |request| request.cancel();
        if (self.pending_hover) |request| request.dispose();
        if (self.location_listener) |listener| listener.dispose();
        self.location_done.detach();
        if (self.location_source) |*source| source.cancel();
        if (self.location_future) |*future| _ = future.cancel(self.window.io) catch &.{};
        if (self.location_source) |*source| source.deinit();
        self.arena.deinit();
        if (self.reference) |*reference| reference.dispose();
        if (self.document) |document| document.release();
        const owner = self.owner;
        for (owner.model_position_commands.items, 0..) |candidate, index| {
            if (candidate != self) continue;
            _ = owner.model_position_commands.swapRemove(index);
            break;
        }
        owner.allocator.free(self.resource_string);
        owner.allocator.destroy(self);
    }
};

const code_action_model = @import("../../../editor/contrib/codeAction/browser/codeAction.zig");
const Selection = @import("../../../editor/common/core/selection.zig").Selection;

/// Native RPC boundary for the registered `_executeCodeActionProvider` action.
/// Results and command caches remain valid for the upstream 100 ms grace
/// period after the public extension API response.
const CodeActionCommandRequest = struct {
    owner: *MainThreadLanguageFeatures,
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    commands: *CommandRegistry,
    resolver_service: resolver.ITextModelService,
    resource: std.Uri,
    input_range: std.json.Value,
    kind: ?[]const u8,
    resolve_count: usize,
    cleanup: WindowDispatch.Task = .{},
    document: ?*EditorDocument = null,
    reference: ?resolver.ModelReference = null,
    resolving: ?resolver.ModelReferenceRequest = null,
    pending: ?IDisposable = null,
    set: ?*code_action_model.ManagedCodeActionSet = null,
    channel: ?*rpc.RpcProtocol = null,
    request_id: u32 = 0,
    finished: bool = false,

    fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
        const self: *CodeActionCommandRequest = @ptrCast(@alignCast(context));
        self.channel = channel;
        self.request_id = id;
        if (self.document) |document| self.run(document.model) else {
            self.resolving = self.resolver_service.createModelReference(self.resource, .{ .context = self, .complete = modelReady }) catch |err| return self.fail(err);
        }
    }
    fn modelReady(context: *anyopaque, result: resolver.ModelReferenceResult) void {
        const self: *CodeActionCommandRequest = @ptrCast(@alignCast(context));
        self.resolving = null;
        switch (result) {
            .failure => |err| self.fail(err),
            .resolved => |reference| {
                self.reference = reference;
                self.run(reference.object.textEditorModel);
            },
        }
    }
    fn currentModel(self: *CodeActionCommandRequest) *TextModel {
        return if (self.document) |document| document.model else self.reference.?.object.textEditorModel;
    }
    fn run(self: *CodeActionCommandRequest, model: *TextModel) void {
        if (self.input_range != .object) return self.fail(error.InvalidArguments);
        const object = self.input_range.object;
        const selection: ?Selection = if (intField(object, "selectionStartLineNumber")) |line| blk: {
            const column = intField(object, "selectionStartColumn") orelse return self.fail(error.InvalidArguments);
            const end_line = intField(object, "positionLineNumber") orelse return self.fail(error.InvalidArguments);
            const end_column = intField(object, "positionColumn") orelse return self.fail(error.InvalidArguments);
            break :blk Selection.init(line, columnForModel(model.interface(), line, column), end_line, columnForModel(model.interface(), end_line, end_column));
        } else null;
        const range = if (selection) |value| Range.init(value.startLineNumber, value.startColumn, value.endLineNumber, value.endColumn) else rangeFromJson(model.interface(), self.input_range) orelse return self.fail(error.InvalidArguments);
        const command = self.commands.get("_executeCodeActionProvider") orelse return self.fail(error.CommandNotFound);
        const args: code_action_model.ExecuteCodeActionProviderArgs = .{ .allocator = self.allocator, .registry = &self.owner.features.code_action_provider, .model = model, .range = model.validateRange(range), .selection = selection, .kind = self.kind, .resolve_count = self.resolve_count, .listener = .{ .context = self, .complete = ready }, .pending = &self.pending };
        command.executeWithArgument(@import("../../../platform/commands/common/commands.zig").CommandArgument.from(code_action_model.ExecuteCodeActionProviderArgs, &args)) catch |err| self.fail(err);
    }
    fn ready(context: *anyopaque, outcome: anyerror!*code_action_model.ManagedCodeActionSet) void {
        const self: *CodeActionCommandRequest = @ptrCast(@alignCast(context));
        self.pending = null;
        const set = outcome catch |err| return self.fail(err);
        self.set = set;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var array = std.json.Array.init(a);
        for (set.valid_actions) |item| {
            const dto = self.serializeAction(a, item.action) catch |err| return self.fail(err);
            array.append(dto) catch |err| return self.fail(err);
        }
        self.reply(.{ .json = .{ .array = array } });
    }
    fn serializeAction(self: *CodeActionCommandRequest, a: Allocator, action: languages.CodeAction) !std.json.Value {
        var value: std.json.ObjectMap = .empty;
        try value.put(a, "title", .{ .string = action.title });
        if (action.kind) |kind| try value.put(a, "kind", .{ .string = kind });
        if (action.is_preferred) try value.put(a, "isPreferred", .{ .bool = true });
        if (action.is_ai) try value.put(a, "isAI", .{ .bool = true });
        if (action.is_synthetic) try value.put(a, "_isSynthetic", .{ .bool = true });
        if (action.command) |command| {
            var dto: std.json.ObjectMap = .empty;
            try dto.put(a, "id", .{ .string = command.id });
            try dto.put(a, "title", .{ .string = command.title });
            if (command.arguments) |arguments| try dto.put(a, "arguments", arguments);
            try value.put(a, "command", .{ .object = dto });
        }
        if (action.edit_json) |edit| try value.put(a, "edit", edit) else if (action.edit) |edit| try value.put(a, "edit", try self.serializeWorkspaceEdit(a, edit));
        return .{ .object = value };
    }
    fn serializeWorkspaceEdit(self: *CodeActionCommandRequest, a: Allocator, edit: languages.WorkspaceEdit) !std.json.Value {
        var edits = std.json.Array.init(a);
        for (edit.edits) |resource_edit| {
            var dto: std.json.ObjectMap = .empty;
            const metadata = switch (resource_edit) {
                .text => |text| blk: {
                    try dto.put(a, "resource", try std_uri.jsonComponents(a, text.resource));
                    if (text.version_id) |version| try dto.put(a, "versionId", .{ .integer = version });
                    var text_dto: std.json.ObjectMap = .empty;
                    try text_dto.put(a, "text", .{ .string = text.text });
                    if (text.eol) |eol| try text_dto.put(a, "eol", .{ .integer = @backingInt(eol) });
                    if (text.insert_as_snippet) try text_dto.put(a, "insertAsSnippet", .{ .bool = true });
                    if (text.keep_whitespace) try text_dto.put(a, "keepWhitespace", .{ .bool = true });
                    if (text.range) |range| {
                        const range_dto = if (text.column_encoding == .utf16) try rawRangeJson(a, range) else blk_range: {
                            const model = self.currentModel();
                            const key = try std_uri.resourceKey(a, text.resource);
                            const current_key = try std_uri.resourceKey(a, model.uri());
                            if (std.mem.eql(u8, key, current_key)) break :blk_range try rangeJson(a, model.interface(), range);
                            var reference = try self.resolver_service.acquireModelReference(text.resource);
                            defer reference.dispose();
                            break :blk_range try rangeJson(a, reference.object.textEditorModel.interface(), range);
                        };
                        try text_dto.put(a, "range", range_dto);
                    }
                    try dto.put(a, "textEdit", .{ .object = text_dto });
                    break :blk text.metadata;
                },
                .file => |file| blk: {
                    if (file.old_resource) |resource| try dto.put(a, "oldResource", try std_uri.jsonComponents(a, resource));
                    if (file.new_resource) |resource| try dto.put(a, "newResource", try std_uri.jsonComponents(a, resource));
                    var options: std.json.ObjectMap = .empty;
                    if (file.options.overwrite) |overwrite| try options.put(a, "overwrite", .{ .bool = overwrite });
                    inline for (.{ .{ "ignoreIfNotExists", file.options.ignore_if_not_exists }, .{ "ignoreIfExists", file.options.ignore_if_exists }, .{ "recursive", file.options.recursive }, .{ "copy", file.options.copy }, .{ "folder", file.options.folder }, .{ "skipTrashBin", file.options.skip_trash_bin } }) |pair| {
                        if (pair[1]) try options.put(a, pair[0], .{ .bool = true });
                    }
                    if (file.options.max_size) |size| try options.put(a, "maxSize", .{ .integer = @intCast(size) });
                    if (file.options.contents) |contents| {
                        const encoder = std.base64.standard.Encoder;
                        const encoded = try a.alloc(u8, encoder.calcSize(contents.len));
                        var content: std.json.ObjectMap = .empty;
                        try content.put(a, "type", .{ .string = "base64" });
                        try content.put(a, "value", .{ .string = encoder.encode(encoded, contents) });
                        try options.put(a, "contents", .{ .object = content });
                    }
                    try dto.put(a, "options", .{ .object = options });
                    break :blk file.metadata;
                },
            };
            if (metadata) |value| {
                var meta: std.json.ObjectMap = .empty;
                try meta.put(a, "label", .{ .string = value.label });
                try meta.put(a, "needsConfirmation", .{ .bool = value.needs_confirmation });
                if (value.description) |description| try meta.put(a, "description", .{ .string = description });
                try dto.put(a, "metadata", .{ .object = meta });
            }
            try edits.append(.{ .object = dto });
        }
        var object: std.json.ObjectMap = .empty;
        try object.put(a, "edits", .{ .array = edits });
        return .{ .object = object };
    }
    fn rawRangeJson(a: Allocator, range: Range) !std.json.Value {
        var result: std.json.ObjectMap = .empty;
        try result.put(a, "startLineNumber", .{ .integer = @intCast(range.startLineNumber) });
        try result.put(a, "startColumn", .{ .integer = @intCast(range.startColumn) });
        try result.put(a, "endLineNumber", .{ .integer = @intCast(range.endLineNumber) });
        try result.put(a, "endColumn", .{ .integer = @intCast(range.endColumn) });
        return .{ .object = result };
    }
    fn fail(self: *CodeActionCommandRequest, err: anyerror) void {
        self.reply(.{ .err = .{ .name = @errorName(err), .message = @errorName(err) } });
    }
    fn reply(self: *CodeActionCommandRequest, response: rpc.HandlerReply) void {
        if (self.finished) return;
        self.finished = true;
        if (self.channel) |channel| channel.sendReply(self.request_id, response);
        self.channel = null;
        self.cleanup.schedule(@import("../../../base/common/timeCompat.zig").milliTimestamp(self.cleanup.queue.?.io) + 100);
    }
    fn onCleanup(context: *anyopaque, _: i64, _: bool) bool {
        const self: *CodeActionCommandRequest = @ptrCast(@alignCast(context));
        self.dispose();
        return false;
    }
    fn dispose(self: *CodeActionCommandRequest) void {
        self.cleanup.schedule(null);
        if (self.resolving) |request| request.cancel();
        if (self.pending) |pending| pending.dispose();
        if (self.set) |set| set.dispose();
        if (self.reference) |*reference| reference.dispose();
        if (self.document) |document| document.release();
        for (self.owner.code_action_commands.items, 0..) |candidate, i| if (candidate == self) {
            _ = self.owner.code_action_commands.swapRemove(i);
            break;
        };
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};

pub const MainThreadLanguageFeatures = struct {
    allocator: Allocator,
    features: *features_mod.LanguageFeaturesService,
    proxy: HostProxy,
    completion_cache_liveness: *CompletionCacheLiveness,
    /// Synchronous lookup for already-resolved target models. Provider wire
    /// ranges use UTF-16 columns; converting against the target model keeps
    /// the editor-facing range UTF-8 when a reference points to another file.
    text_model_resolver: ?resolver.ITextModelService = null,
    workspace_symbol_registry: ?*workspace_symbols.WorkspaceSymbolProviderRegistry = null,
    language_catalog: ?*WorkbenchLanguageCatalog = null,
    catalog_listener: ?usize = null,
    language_config_handles: std.AutoHashMapUnmanaged(u32, void) = .empty,
    registrations: std.AutoHashMap(u32, *Registration),
    code_lens_events: std.AutoHashMap(u32, *CodeLensState),
    folding_events: std.AutoHashMap(u32, *FoldingState),
    semantic_events: std.AutoHashMap(u32, *SemanticState),
    inlay_events: std.AutoHashMap(u32, *InlayState),
    inline_completion_changes: @import("../../../base/common/event.zig").Emitter(InlineCompletionChange),
    inline_completions_on_did_change: std.AutoHashMap(u32, void),
    code_lens_commands: std.ArrayList(*CodeLensCommandRequest) = .empty,
    model_position_commands: std.ArrayList(*ModelPositionCommandRequest) = .empty,
    code_action_commands: std.ArrayList(*CodeActionCommandRequest) = .empty,

    pub fn init(allocator: Allocator, features: *features_mod.LanguageFeaturesService, proxy: HostProxy) !MainThreadLanguageFeatures {
        const liveness = try allocator.create(CompletionCacheLiveness);
        liveness.* = .{ .allocator = allocator };
        return .{
            .allocator = allocator,
            .features = features,
            .proxy = proxy,
            .completion_cache_liveness = liveness,
            .registrations = std.AutoHashMap(u32, *Registration).init(allocator),
            .code_lens_events = std.AutoHashMap(u32, *CodeLensState).init(allocator),
            .folding_events = .init(allocator),
            .semantic_events = .init(allocator),
            .inlay_events = .init(allocator),
            .inline_completion_changes = .init(allocator),
            .inline_completions_on_did_change = std.AutoHashMap(u32, void).init(allocator),
        };
    }

    pub fn inlineProviders(self: *MainThreadLanguageFeatures) *@import("../../../editor/common/languageFeatureRegistry.zig").LanguageFeatureRegistry(InlineProvider) {
        return &self.features.inline_completions_provider;
    }

    pub fn inlineCompletionChanges(self: *MainThreadLanguageFeatures) *@import("../../../base/common/event.zig").Emitter(InlineCompletionChange) {
        return &self.inline_completion_changes;
    }

    pub fn supportsInlineCompletionOnDidChange(self: *const MainThreadLanguageFeatures, handle: u32) bool {
        return self.inline_completions_on_did_change.contains(handle);
    }

    pub fn attachWordDefinitions(self: *MainThreadLanguageFeatures) !void {
        const catalog = self.language_catalog orelse return;
        if (self.catalog_listener == null) {
            self.catalog_listener = try catalog.on_did_change.listen(self, onLanguageCatalogChanged);
        }
        try self.pushAllWordDefinitions();
    }

    fn onLanguageCatalogChanged(_: void, self: *MainThreadLanguageFeatures) !void {
        self.pushAllWordDefinitions() catch {};
    }

    fn pushAllWordDefinitions(self: *MainThreadLanguageFeatures) !void {
        const catalog = self.language_catalog orelse return;
        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        const a = arena_instance.allocator();
        const ids = try catalog.getRegisteredLanguageIds(a);
        var dtos = std.json.Array.init(a);
        for (ids) |id| {
            const def = try catalog.getWordDefinition(a, id);
            var item: std.json.ObjectMap = .empty;
            try item.put(a, "languageId", .{ .string = id });
            try item.put(a, "regexSource", .{ .string = def.source });
            try item.put(a, "regexFlags", .{ .string = def.flags });
            try dtos.append(.{ .object = item });
        }
        try self.proxy.notify(self.proxy.context, "$setWordDefinitions", &.{.{ .json = .{ .array = dtos } }});
    }

    pub fn deinit(self: *MainThreadLanguageFeatures) void {
        if (self.catalog_listener) |id| {
            if (self.language_catalog) |catalog| catalog.on_did_change.unlisten(id);
            self.catalog_listener = null;
        }
        if (self.language_catalog) |catalog| {
            var config_it = self.language_config_handles.keyIterator();
            while (config_it.next()) |handle| catalog.removeRuntimeConfiguration(handle.*);
        }
        self.language_config_handles.deinit(self.allocator);
        while (self.model_position_commands.items.len != 0) self.model_position_commands.items[self.model_position_commands.items.len - 1].dispose();
        self.model_position_commands.deinit(self.allocator);
        while (self.code_action_commands.items.len != 0) self.code_action_commands.items[self.code_action_commands.items.len - 1].dispose();
        self.code_action_commands.deinit(self.allocator);
        while (self.code_lens_commands.items.len != 0) self.code_lens_commands.items[self.code_lens_commands.items.len - 1].dispose();
        var iterator = self.registrations.valueIterator();
        while (iterator.next()) |registration_ptr| self.destroyRegistration(registration_ptr.*);
        self.registrations.deinit();
        self.code_lens_commands.deinit(self.allocator);
        self.code_lens_events.deinit();
        self.folding_events.deinit();
        self.semantic_events.deinit();
        self.inlay_events.deinit();
        self.inline_completion_changes.deinit();
        self.inline_completions_on_did_change.deinit();
        self.completion_cache_liveness.invalidate();
    }

    pub fn executeCodeLensCommand(self: *MainThreadLanguageFeatures, document: *EditorDocument, resolve_count: ?usize, commands: *CommandRegistry, queue: *WindowDispatch.Queue) !rpc.HandlerReply {
        const request = try self.allocator.create(CodeLensCommandRequest);
        errdefer self.allocator.destroy(request);
        document.retain();
        errdefer document.release();
        request.* = .{
            .owner = self,
            .document = document,
            .commands = commands,
            .execution = .{ .allocator = self.allocator, .model = document.model, .resolve_count = resolve_count, .context = request, .complete = CodeLensCommandRequest.onComplete },
            .cleanup = .{ .queue = queue, .context = request, .run = CodeLensCommandRequest.onCleanup },
        };
        try self.code_lens_commands.append(self.allocator, request);
        return .{ .deferred = .{ .context = request, .start = CodeLensCommandRequest.start } };
    }

    pub fn executeCodeActionCommand(self: *MainThreadLanguageFeatures, resource: std.Uri, range: std.json.Value, kind: ?[]const u8, resolve_count: usize, document: ?*EditorDocument, resolver_service: resolver.ITextModelService, commands: *CommandRegistry, queue: *WindowDispatch.Queue) !rpc.HandlerReply {
        const request = try self.allocator.create(CodeActionCommandRequest);
        errdefer self.allocator.destroy(request);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned_resource = try std_uri.clone(a, resource);
        const owned_range = try rpc.cloneJsonValue(a, range);
        const owned_kind = if (kind) |value| try a.dupe(u8, value) else null;
        if (document) |loaded| loaded.retain();
        errdefer if (document) |loaded| loaded.release();
        request.* = .{ .owner = self, .allocator = self.allocator, .arena = arena, .commands = commands, .resolver_service = resolver_service, .resource = owned_resource, .input_range = owned_range, .kind = owned_kind, .resolve_count = resolve_count, .document = document };
        request.cleanup = .{ .queue = queue, .context = request, .run = CodeActionCommandRequest.onCleanup };
        try self.code_action_commands.append(self.allocator, request);
        return .{ .deferred = .{ .context = request, .start = CodeActionCommandRequest.start } };
    }

    pub fn executeModelPositionCommand(self: *MainThreadLanguageFeatures, command: ModelPositionCommand, resource: std.Uri, position: Position, document: ?*EditorDocument, resolver_service: resolver.ITextModelService, commands: *CommandRegistry, window: *Window.Queue) !rpc.HandlerReply {
        const request = try self.allocator.create(ModelPositionCommandRequest);
        errdefer self.allocator.destroy(request);
        const resource_string = try std_uri.encodedResource(self.allocator, resource);
        errdefer self.allocator.free(resource_string);
        if (document) |loaded| loaded.retain();
        errdefer if (document) |loaded| loaded.release();
        request.* = .{ .owner = self, .commands = commands, .command = command, .arena = .init(self.allocator), .hover_items = undefined, .resolver_service = resolver_service, .resource_string = resource_string, .input_position = position, .document = document, .window = window };
        request.location_done = .{ .queue = window, .context = request, .run = ModelPositionCommandRequest.locationCompleted };
        errdefer request.arena.deinit();
        request.hover_items = .init(request.arena.allocator());
        try self.model_position_commands.append(self.allocator, request);
        return .{ .deferred = .{ .context = request, .start = ModelPositionCommandRequest.start } };
    }

    fn resolveTargetRange(self: *MainThreadLanguageFeatures, source_model: ITextModel, target_uri: []const u8, raw: Range, fallback: Range) Range {
        const parsed = std.Uri.parse(target_uri) catch return fallback;
        if (editor_model_mod.uriEql(parsed, source_model.uri())) return fallback;
        // For a target file that is not currently open, do not fall back to a
        // range clamped/converted against the source model's line lengths or
        // multibyte offsets; keep the unclamped coordinates until opened.
        const service = self.text_model_resolver orelse return raw;
        var reference = service.acquireModelReference(parsed) catch return raw;
        defer reference.dispose();
        return utf16RangeToUtf8(reference.object.textEditorModel.interface(), raw);
    }

    fn destroyRegistration(self: *MainThreadLanguageFeatures, registration: *Registration) void {
        if (registration.code_lens_state) |state| {
            var index = self.code_lens_commands.items.len;
            while (index != 0) {
                index -= 1;
                const request = self.code_lens_commands.items[index];
                if (shouldCancelCodeLensCommand(request, state)) request.cancel();
            }
        }
        _ = self.inline_completions_on_did_change.remove(registration.handle);
        if (registration.disposable) |disposable| disposable.dispose();
        if (registration.workspace_symbol_state) |state| state.releaseLastResult();
        if (registration.inlay_state) |state| {
            if (state.event_handle) |handle| _ = self.inlay_events.remove(handle);
            state.changed.deinit();
        }
        if (registration.semantic_state) |state| {
            if (state.event_handle) |handle| _ = self.semantic_events.remove(handle);
            state.changed.deinit();
        }
        if (registration.folding_state) |state| {
            if (state.event_handle) |handle| _ = self.folding_events.remove(handle);
            state.changed.deinit();
        }
        if (registration.code_lens_state) |state| {
            if (state.event_handle) |handle| _ = self.code_lens_events.remove(handle);
            state.changed.deinit();
        }
        if (registration.hover_arena) |arena| {
            arena.deinit();
            self.allocator.destroy(arena);
        }
        registration.arena.deinit();
        self.allocator.destroy(registration);
    }

    fn createRegistration(self: *MainThreadLanguageFeatures, arena: Allocator, handle: u32) !*Registration {
        if (self.registrations.contains(handle)) return error.DuplicateHandle;
        const registration = try self.allocator.create(Registration);
        errdefer self.allocator.destroy(registration);
        registration.* = .{
            .owner = self,
            .handle = handle,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
        };
        errdefer registration.arena.deinit();
        _ = arena;
        try self.registrations.put(handle, registration);
        return registration;
    }

    pub fn invoke(
        self: *MainThreadLanguageFeatures,
        method: []const u8,
        args: []const rpc.Arg,
        token: ?CancellationToken,
        arena: Allocator,
    ) !rpc.HandlerReply {
        _ = token;
        if (std.mem.eql(u8, method, "$unregister")) {
            const handle = handleArg(args) orelse return error.InvalidArguments;
            if (self.registrations.fetchRemove(handle)) |entry| self.destroyRegistration(entry.value);
            if (self.language_config_handles.fetchRemove(handle) != null) {
                if (self.language_catalog) |catalog| catalog.removeRuntimeConfiguration(handle);
            }
            if (self.code_lens_events.fetchRemove(handle)) |entry| entry.value.event_handle = null;
            if (self.folding_events.fetchRemove(handle)) |entry| entry.value.event_handle = null;
            if (self.semantic_events.fetchRemove(handle)) |entry| entry.value.event_handle = null;
            if (self.inlay_events.fetchRemove(handle)) |entry| entry.value.event_handle = null;
            return .empty;
        }
        if (std.mem.eql(u8, method, "$setLanguageConfiguration")) {
            const handle = handleArg(args) orelse return error.InvalidArguments;
            const language_id = stringArg(args, 1);
            if (language_id.len == 0) return error.InvalidArguments;
            const config_json = jsonArg(args, 2) orelse return .empty;
            if (config_json != .object) return .empty;
            const catalog = self.language_catalog orelse return .empty;
            var word_source: ?[]const u8 = null;
            var word_flags: ?[]const u8 = null;
            if (config_json.object.get("wordPattern")) |wp| {
                if (wp == .object) {
                    if (wp.object.get("pattern")) |pat| if (pat == .string and pat.string.len > 0) {
                        word_source = pat.string;
                        if (wp.object.get("flags")) |fl| if (fl == .string) {
                            word_flags = fl.string;
                        };
                    };
                } else if (wp == .string and wp.string.len > 0) {
                    word_source = wp.string;
                    word_flags = "g";
                }
            }
            const serialized = try std.json.Stringify.valueAlloc(arena, config_json, .{});
            try self.language_config_handles.put(self.allocator, handle, {});
            errdefer _ = self.language_config_handles.remove(handle);
            try catalog.setRuntimeConfiguration(handle, language_id, serialized, word_source, word_flags);
            return .empty;
        }
        if (std.mem.eql(u8, method, "$registerInlineCompletionsSupport")) {
            const handle = handleArg(args) orelse return error.InvalidArguments;
            const selector = try parseSelector(arena, jsonArg(args, 1) orelse return error.InvalidArguments);
            const registration = try self.createRegistration(arena, handle);
            var provider = InlineProvider{ .handle = handle, .supports_events = boolArg(args, 2) };
            const display_name = stringArg(args, 7);
            if (display_name.len != 0) provider.display_name = try registration.arena.allocator().dupe(u8, display_name);
            if (jsonArg(args, 8)) |delay| {
                if (delay == .integer and delay.integer >= 0) provider.debounce_delay_ms = @intCast(@min(delay.integer, std.math.maxInt(u32)));
            }
            registration.disposable = try self.features.inline_completions_provider.register(selector, provider);
            // The extension host uses this flag to decide whether to emit
            // onDidChange; it is separate from supportsHandleEvents.
            if (boolArg(args, 10)) try self.inline_completions_on_did_change.put(handle, {});
            return .empty;
        }
        if (std.mem.eql(u8, method, "$emitInlineCompletionsChange")) {
            const handle = handleArg(args) orelse return error.InvalidArguments;
            if (!self.inline_completions_on_did_change.contains(handle)) return .empty;
            const hint: ?std.json.Value = if (jsonArg(args, 1)) |value| if (value == .object) value else null else null;
            try self.inline_completion_changes.fire(.{ .handle = handle, .hint = hint });
            return .empty;
        }
        if (std.mem.eql(u8, method, "$registerHoverProvider")) return self.registerHover(args, arena);
        if (std.mem.eql(u8, method, "$registerCompletionsProvider")) return self.registerCompletion(args, arena);
        if (std.mem.eql(u8, method, "$registerDefinitionSupport")) return self.registerLocationProvider(args, arena, .definition);
        if (std.mem.eql(u8, method, "$registerDeclarationSupport")) return self.registerLocationProvider(args, arena, .declaration);
        if (std.mem.eql(u8, method, "$registerImplementationSupport")) return self.registerLocationProvider(args, arena, .implementation);
        if (std.mem.eql(u8, method, "$registerTypeDefinitionSupport")) return self.registerLocationProvider(args, arena, .type_definition);
        if (std.mem.eql(u8, method, "$registerReferenceSupport")) return self.registerReference(args, arena);
        if (std.mem.eql(u8, method, "$registerInlayHintsProvider")) return self.registerInlayHints(args, arena);
        if (std.mem.eql(u8, method, "$emitInlayHintsEvent")) {
            const handle = handleArg(args) orelse return error.InvalidArguments;
            if (self.inlay_events.get(handle)) |state| try state.changed.fire({});
            return .empty;
        }
        if (std.mem.eql(u8, method, "$registerDocumentSemanticTokensProvider")) return self.registerSemanticTokens(args, arena, false);
        if (std.mem.eql(u8, method, "$registerDocumentRangeSemanticTokensProvider")) return self.registerSemanticTokens(args, arena, true);
        if (std.mem.eql(u8, method, "$emitDocumentSemanticTokensEvent") or std.mem.eql(u8, method, "$emitDocumentRangeSemanticTokensEvent")) {
            const handle = handleArg(args) orelse return error.InvalidArguments;
            if (self.semantic_events.get(handle)) |state| try state.changed.fire({});
            return .empty;
        }
        if (std.mem.eql(u8, method, "$registerRenameSupport")) return self.registerRename(args, arena);
        if (std.mem.eql(u8, method, "$registerSignatureHelpProvider")) return self.registerSignatureHelp(args, arena);
        if (std.mem.eql(u8, method, "$registerFoldingRangeProvider")) return self.registerFoldingRange(args, arena);
        if (std.mem.eql(u8, method, "$emitFoldingRangeEvent")) {
            const handle = handleArg(args) orelse return error.InvalidArguments;
            if (self.folding_events.get(handle)) |state| try state.changed.fire({});
            return .empty;
        }
        if (std.mem.eql(u8, method, "$registerSelectionRangeProvider")) return self.registerSelectionRange(args, arena);
        if (std.mem.eql(u8, method, "$registerNavigateTypeSupport")) return self.registerWorkspaceSymbol(args, arena);
        if (std.mem.eql(u8, method, "$registerDocumentSymbolProvider")) return self.registerDocumentSymbol(args, arena);
        if (std.mem.eql(u8, method, "$registerDocumentHighlightProvider")) return self.registerDocumentHighlights(args, arena, false);
        if (std.mem.eql(u8, method, "$registerMultiDocumentHighlightProvider")) return self.registerDocumentHighlights(args, arena, true);
        if (std.mem.eql(u8, method, "$registerCodeLensSupport")) return self.registerCodeLens(args, arena);
        if (std.mem.eql(u8, method, "$emitCodeLensEvent")) {
            const handle = handleArg(args) orelse return error.InvalidArguments;
            if (self.code_lens_events.get(handle)) |state| try state.changed.fire({});
            return .empty;
        }
        if (std.mem.eql(u8, method, "$registerCodeActionSupport")) return self.registerCodeAction(args, arena);
        if (std.mem.eql(u8, method, "$registerLinkedEditingRangeProvider")) return self.registerLinkedEditingRangeProvider(args, arena);
        if (std.mem.eql(u8, method, "$registerDocumentColorProvider")) return self.registerDocumentColorProvider(args, arena);
        if (std.mem.eql(u8, method, "$registerDocumentLinkProvider")) return self.registerDocumentLink(args, arena);
        if (std.mem.eql(u8, method, "$registerDocumentFormattingSupport")) return self.registerDocumentFormatting(args, arena);
        if (std.mem.eql(u8, method, "$registerRangeFormattingSupport")) return self.registerRangeFormatting(args, arena);
        if (std.mem.eql(u8, method, "$registerOnTypeFormattingSupport")) return self.registerOnTypeFormatting(args, arena);

        const kind = methodKind(method);
        if (kind == .request) return .{ .err = .{ .name = "Unsupported", .message = method } };
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadLanguageFeatures.nid, method, arena);
    }

    fn registerHover(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const parsed = try parseSelector(arena, selector_value);
        const registration = try self.createRegistration(arena, handle);
        const hover_arena = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(hover_arena);
        hover_arena.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer hover_arena.deinit();
        const state = try registration.arena.allocator().create(HoverState);
        state.* = .{ .registration = registration, .arena = hover_arena };
        registration.hover_arena = hover_arena;
        registration.disposable = try self.features.hover_provider.register(parsed, .{
            .context = state,
            .provide_hover = provideHover,
            .request_hover = requestHover,
        });
        return .empty;
    }

    fn registerCompletion(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const parsed = try parseSelector(arena, selector_value);
        const registration = try self.createRegistration(arena, handle);
        const state = try registration.arena.allocator().create(CompletionState);
        const triggers = try stringArray(registration.arena.allocator(), jsonArg(args, 2));
        const extension_id = extensionIdArg(args, 4);
        state.* = .{
            .registration = registration,
            .trigger_characters = triggers,
            .supports_resolve = boolArg(args, 3),
            .extension_id = if (extension_id.len > 0) try registration.arena.allocator().dupe(u8, extension_id) else null,
        };
        registration.disposable = try self.features.completion_provider.register(parsed, .{
            .context = state,
            .provide_completion_items = provideCompletion,
            .resolve_completion_item = if (state.supports_resolve) resolveCompletionItem else null,
            .request_resolve_completion_item = if (state.supports_resolve and self.proxy.request_async != null) requestResolveCompletionItem else null,
            .provide_completion_items_deferred = if (self.proxy.request_async != null) requestCompletion else null,
            .trigger_characters = triggers,
        });
        return .empty;
    }

    const LocationKind = enum { definition, declaration, implementation, type_definition };

    fn registerLocationProvider(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator, kind: LocationKind) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const parsed = try parseSelector(arena, selector_value);
        const registration = try self.createRegistration(arena, handle);
        const state = try registration.arena.allocator().create(LocationState);
        state.* = .{ .registration = registration };
        switch (kind) {
            .definition => registration.disposable = try self.features.definition_provider.register(parsed, .{
                .context = state,
                .requires_window_fiber = self.proxy.request_async != null,
                .provide_definition = provideDefinition,
            }),
            .declaration => registration.disposable = try self.features.declaration_provider.register(parsed, .{
                .context = state,
                .requires_window_fiber = self.proxy.request_async != null,
                .provide_declaration = provideDeclaration,
            }),
            .implementation => registration.disposable = try self.features.implementation_provider.register(parsed, .{
                .context = state,
                .requires_window_fiber = self.proxy.request_async != null,
                .provide_implementation = provideImplementation,
            }),
            .type_definition => registration.disposable = try self.features.type_definition_provider.register(parsed, .{
                .context = state,
                .requires_window_fiber = self.proxy.request_async != null,
                .provide_type_definition = provideTypeDefinition,
            }),
        }
        return .empty;
    }

    fn registerReference(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const parsed = try parseSelector(arena, selector_value);
        const registration = try self.createRegistration(arena, handle);
        const state = try registration.arena.allocator().create(ReferenceState);
        state.* = .{ .registration = registration };
        registration.disposable = try self.features.reference_provider.register(parsed, .{
            .context = state,
            .requires_window_fiber = self.proxy.request_async != null,
            .provide_references = provideReferences,
        });
        return .empty;
    }

    fn registerInlayHints(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const a = registration.arena.allocator();
        const state = try a.create(InlayState);
        state.* = .{ .registration = registration, .changed = .init(self.allocator) };
        registration.inlay_state = state;
        if (jsonArg(args, 3)) |event| if (event == .integer) {
            state.event_handle = std.math.cast(u32, event.integer);
        };
        if (state.event_handle) |event| try self.inlay_events.put(event, state);
        const selector = try parseSelector(a, selector_value);
        registration.disposable = try self.features.inlay_hints_provider.register(selector, .{
            .context = state,
            .display_name = try dupJsonString(a, jsonArg(args, 4)),
            .on_did_change = if (state.event_handle != null) &state.changed else null,
            .request_inlay_hints = InlayState.request,
            .resolve_inlay_hint = if (boolArg(args, 2)) InlayState.resolve else null,
        });
        return .empty;
    }

    fn registerSemanticTokens(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator, is_range: bool) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const legend_value = jsonArg(args, 2) orelse return error.InvalidArguments;
        if (legend_value != .object) return error.InvalidArguments;
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const a = registration.arena.allocator();
        const state = try a.create(SemanticState);
        state.* = .{ .registration = registration, .changed = .init(self.allocator) };
        registration.semantic_state = state;
        if (jsonArg(args, 3)) |event| if (event == .integer) {
            state.event_handle = std.math.cast(u32, event.integer);
        };
        if (state.event_handle) |event| try self.semantic_events.put(event, state);
        const selector = try parseSelector(a, selector_value);
        const legend: languages.SemanticTokensLegend = .{ .token_types = try signatureCharacters(a, legend_value.object.get("tokenTypes")), .token_modifiers = try signatureCharacters(a, legend_value.object.get("tokenModifiers")) };
        const emitter = if (state.event_handle != null) &state.changed else null;
        if (is_range) {
            registration.disposable = try self.features.document_range_semantic_tokens_provider.register(selector, .{ .context = state, .legend = legend, .on_did_change = emitter, .request_document_range_semantic_tokens = SemanticState.requestRange });
        } else {
            registration.disposable = try self.features.document_semantic_tokens_provider.register(selector, .{ .context = state, .legend = legend, .on_did_change = emitter, .request_document_semantic_tokens = SemanticState.requestFull, .release_document_semantic_tokens = SemanticState.release });
        }
        return .empty;
    }

    fn registerRename(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const selector = try parseSelector(registration.arena.allocator(), selector_value);
        const supports_resolve = boolArg(args, 2);
        registration.disposable = try self.features.rename_provider.register(selector, .{
            .context = registration,
            .resolve_rename_location = if (supports_resolve) RenameState.resolve else null,
            .provide_rename_edits = RenameState.provide,
            .request_rename_location = if (supports_resolve and self.proxy.request_async != null) RenameState.requestLocation else null,
            .request_rename_edits = if (self.proxy.request_async != null) RenameState.requestEdits else null,
        });
        return .empty;
    }

    fn registerSignatureHelp(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const a = registration.arena.allocator();
        const selector = try parseSelector(a, selector_value);
        const metadata = jsonArg(args, 2) orelse return error.InvalidArguments;
        if (metadata != .object) return error.InvalidArguments;
        registration.disposable = try self.features.signature_help_provider.register(selector, .{
            .context = registration,
            .trigger_characters = try signatureCharacters(a, metadata.object.get("triggerCharacters")),
            .retrigger_characters = try signatureCharacters(a, metadata.object.get("retriggerCharacters")),
            .provide_signature_help = SignatureHelpState.provide,
            .request_signature_help = if (self.proxy.request_async != null) SignatureHelpState.request else null,
        });
        return .empty;
    }

    fn registerFoldingRange(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const a = registration.arena.allocator();
        const state = try a.create(FoldingState);
        state.* = .{ .registration = registration, .changed = .init(self.allocator) };
        registration.folding_state = state;
        if (jsonArg(args, 3)) |event| {
            if (event == .integer) state.event_handle = std.math.cast(u32, event.integer);
        }
        if (state.event_handle) |event| try self.folding_events.put(event, state);
        const selector = try parseSelector(a, selector_value);
        registration.disposable = try self.features.folding_range_provider.register(selector, .{
            .context = state,
            .id = try a.dupe(u8, extensionIdArg(args, 2)),
            .on_did_change = if (state.event_handle != null) &state.changed else null,
            .provide_folding_ranges = FoldingState.provide,
            .request_folding_ranges = if (self.proxy.request_async != null) FoldingState.request else null,
        });
        return .empty;
    }

    fn registerSelectionRange(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const selector = try parseSelector(registration.arena.allocator(), selector_value);
        registration.disposable = try self.features.selection_range_provider.register(selector, .{
            .context = registration,
            .provide_selection_ranges = provideSelectionRanges,
            .request_selection_ranges = if (self.proxy.request_async != null) requestSelectionRanges else null,
        });
        return .empty;
    }

    fn selectionRangeArgs(allocator: Allocator, registration: *Registration, model: ITextModel, positions: []const Position) ![3]rpc.Arg {
        var values = std.json.Array.init(allocator);
        for (positions) |position| try values.append(try positionJson(allocator, model, position));
        return .{ .{ .json = .{ .integer = registration.handle } }, .{ .json = try std_uri.jsonComponents(allocator, model.uri()) }, .{ .json = .{ .array = values } } };
    }

    fn parseSelectionRangeReply(allocator: Allocator, model: ITextModel, value: std.json.Value) ![]const []const languages.SelectionRange {
        if (value != .array) return &.{};
        const buckets = try allocator.alloc([]const languages.SelectionRange, value.array.items.len);
        for (value.array.items, buckets) |bucket, *dest| {
            if (bucket != .array) return error.InvalidResult;
            var ranges: std.ArrayList(languages.SelectionRange) = .empty;
            for (bucket.array.items) |item| {
                if (item != .object) continue;
                const range = rangeFromJson(model, item.object.get("range") orelse continue) orelse continue;
                try ranges.append(allocator, .{ .range = range });
            }
            dest.* = ranges.items;
        }
        return buckets;
    }

    fn provideSelectionRanges(context: *anyopaque, allocator: Allocator, model: ITextModel, positions: []const Position, token: CancellationToken) ![]const []const languages.SelectionRange {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const args = try selectionRangeArgs(allocator, registration, model, positions);
        const reply = try registration.owner.call(allocator, "$provideSelectionRanges", &args, token, timeout_default_ms);
        return parseSelectionRangeReply(allocator, model, reply);
    }

    const SelectionRangeRequest = struct {
        allocator: Allocator,
        model: ITextModel,
        callback: languages.SelectionRangesCallback,

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *SelectionRangeRequest = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parseSelectionRangeReply(self.allocator, self.model, value),
                .err => error.RequestFailed,
                else => @as([]const []const languages.SelectionRange, &.{}),
            });
        }
    };

    fn requestSelectionRanges(context: *anyopaque, allocator: Allocator, model: ITextModel, positions: []const Position, callback: languages.SelectionRangesCallback) !IDisposable {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const proxy = registration.owner.proxy;
        const request = proxy.request_async orelse return error.RequestFailed;
        const pending = try allocator.create(SelectionRangeRequest);
        pending.* = .{ .allocator = allocator, .model = model, .callback = callback };
        const args = try selectionRangeArgs(allocator, registration, model, positions);
        return request(proxy.context, "$provideSelectionRanges", &args, .{ .context = pending, .callback = SelectionRangeRequest.ready });
    }

    fn registerWorkspaceSymbol(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const registry = self.workspace_symbol_registry orelse return .{ .err = .{ .name = "Unavailable", .message = "Workspace symbols" } };
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const state = try registration.arena.allocator().create(WorkspaceSymbolState);
        state.* = .{ .registration = registration };
        registration.workspace_symbol_state = state;
        registration.disposable = try registry.register(.{
            .context = state,
            .provide = WorkspaceSymbolState.provide,
            .resolve = if (boolArg(args, 1)) WorkspaceSymbolState.resolve else null,
        });
        return .empty;
    }

    fn registerDocumentSymbol(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const parsed = try parseSelector(arena, selector_value);
        const registration = try self.createRegistration(arena, handle);
        const state = try registration.arena.allocator().create(DocumentSymbolState);
        state.* = .{
            .registration = registration,
            .display_name = try dupString(registration.arena.allocator(), stringArg(args, 2)),
        };
        registration.disposable = try self.features.document_symbol_provider.register(parsed, .{
            .context = state,
            .display_name = state.display_name,
            .provide_document_symbols = provideDocumentSymbols,
            .request_document_symbols = if (self.proxy.request_async != null) requestDocumentSymbols else null,
        });
        return .empty;
    }

    fn registerDocumentHighlights(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator, multi: bool) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector = try parseSelector(arena, jsonArg(args, 1) orelse return error.InvalidArguments);
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        registration.disposable = if (multi)
            try self.features.multi_document_highlight_provider.register(selector, .{
                .context = registration,
                .provide_multi_document_highlights = provideMultiDocumentHighlights,
                .request_multi_document_highlights = requestMultiDocumentHighlights,
            })
        else
            try self.features.document_highlight_provider.register(selector, .{
                .context = registration,
                .provide_document_highlights = provideDocumentHighlights,
                .request_document_highlights = requestDocumentHighlights,
            });
        return .empty;
    }

    fn registerCodeLens(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector = try parseSelector(arena, jsonArg(args, 1) orelse return error.InvalidArguments);
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const state = try registration.arena.allocator().create(CodeLensState);
        state.* = .{ .registration = registration, .changed = @import("../../../base/common/event.zig").Emitter(void).init(self.allocator) };
        registration.code_lens_state = state;
        if (jsonArg(args, 2)) |event| if (event == .integer and event.integer >= 0 and event.integer <= std.math.maxInt(u32)) {
            const event_handle: u32 = @intCast(event.integer);
            try self.code_lens_events.put(event_handle, state);
            state.event_handle = event_handle;
        };
        registration.disposable = try self.features.code_lens_provider.register(selector, .{
            .context = state,
            .on_did_change = if (state.event_handle != null) &state.changed else null,
            .provide_code_lenses = provideCodeLenses,
            .request_code_lenses = requestCodeLenses,
            .resolve_code_lens = resolveCodeLens,
            .request_resolve_code_lens = requestResolveCodeLens,
        });
        return .empty;
    }

    fn registerCodeAction(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const parsed = try parseSelector(arena, selector_value);
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const state = try registration.arena.allocator().create(CodeActionState);
        state.* = .{
            .registration = registration,
            .display_name = try dupString(registration.arena.allocator(), stringArg(args, 3)),
            .extension_id = try dupString(registration.arena.allocator(), stringArg(args, 4)),
            .provided_kinds = if (metadataKinds(jsonArg(args, 2))) |kinds| try stringArray(registration.arena.allocator(), kinds) else null,
            .documentation = try parseCodeActionDocumentation(registration.arena.allocator(), jsonArg(args, 2)),
            .supports_resolve = boolArg(args, 5),
        };
        registration.disposable = try self.features.code_action_provider.register(parsed, .{
            .context = state,
            .display_name = state.display_name,
            .extension_id = state.extension_id,
            .provided_kinds = state.provided_kinds,
            .documentation = state.documentation,
            .provide_code_actions = provideCodeActions,
            .request_code_actions = requestCodeActions,
            .resolve_code_action = if (state.supports_resolve) resolveCodeAction else null,
            .request_resolve_code_action = if (state.supports_resolve) requestResolveCodeAction else null,
        });
        return .empty;
    }

    fn registerLinkedEditingRangeProvider(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector = try parseSelector(arena, jsonArg(args, 1) orelse return error.InvalidArguments);
        const reg = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(reg);
        }
        reg.disposable = try self.features.linked_editing_range_provider.register(selector, .{ .context = reg, .provide_linked_editing_ranges = provideLinkedEditingRanges });
        return .empty;
    }

    fn provideLinkedEditingRanges(ctx: *anyopaque, a: Allocator, model: ITextModel, position: Position, token: CancellationToken) !?languages.LinkedEditingRanges {
        const reg: *Registration = @ptrCast(@alignCast(ctx));
        const args = [_]rpc.Arg{ .{ .json = .{ .integer = reg.handle } }, .{ .json = try std_uri.jsonComponents(a, model.uri()) }, .{ .json = try positionJson(a, model, position) } };
        const reply = try reg.owner.call(a, "$provideLinkedEditingRanges", &args, token, timeout_default_ms);
        if (reply != .object) return null;
        const items = reply.object.get("ranges") orelse return null;
        if (items != .array) return null;
        var positions = ModelPositionBatch.init(a, model);
        defer positions.deinit();
        var ranges: std.ArrayList(Range) = .empty;
        for (items.array.items) |v| try ranges.append(a, positions.rangeFromJson(v) orelse continue);
        var result = languages.LinkedEditingRanges{ .ranges = ranges.items };
        if (reply.object.get("wordPattern")) |pattern| if (pattern == .object) {
            if (pattern.object.get("pattern") orelse pattern.object.get("source")) |source| if (source == .string) {
                result.word_pattern = source.string;
            };
            if (pattern.object.get("flags")) |flags| if (flags == .string) {
                result.ignore_case = std.mem.indexOfScalar(u8, flags.string, 'i') != null;
            };
        };
        return result;
    }
    fn registerDocumentColorProvider(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector = try parseSelector(arena, jsonArg(args, 1) orelse return error.InvalidArguments);
        const reg = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(reg);
        }
        reg.disposable = try self.features.color_provider.register(selector, .{ .context = reg, .provide_document_colors = provideDocumentColors, .provide_color_presentations = provideColorPresentations });
        return .empty;
    }
    fn provideDocumentColors(ctx: *anyopaque, a: Allocator, model: ITextModel, token: CancellationToken) !?[]const languages.IColorInformation {
        const reg: *Registration = @ptrCast(@alignCast(ctx));
        const args = [_]rpc.Arg{ .{ .json = .{ .integer = reg.handle } }, .{ .json = try std_uri.jsonComponents(a, model.uri()) } };
        const reply = try reg.owner.call(a, "$provideDocumentColors", &args, token, timeout_default_ms);
        if (reply != .array) return null;
        var positions = ModelPositionBatch.init(a, model);
        defer positions.deinit();
        var colors: std.ArrayList(languages.IColorInformation) = .empty;
        outer: for (reply.array.items) |item| {
            if (item != .object) continue;
            const range = positions.rangeFromJson(item.object.get("range") orelse continue) orelse continue;
            const color = item.object.get("color") orelse continue;
            if (color != .array or color.array.items.len != 4) continue;
            var channels: [4]f32 = undefined;
            for (color.array.items, &channels) |v, *channel| channel.* = switch (v) {
                .float => |n| @floatCast(n),
                .integer => |n| @floatFromInt(n),
                else => continue :outer,
            };
            try colors.append(a, .{ .range = range, .color = .{ .red = channels[0], .green = channels[1], .blue = channels[2], .alpha = channels[3] } });
        }
        return colors.items;
    }
    fn colorTextEdit(model: ITextModel, obj: std.json.Value) ?languages.TextEdit {
        if (obj != .object) return null;
        const text = obj.object.get("text") orelse return null;
        if (text != .string) return null;
        return .{ .range = rangeFromJson(model, obj.object.get("range") orelse return null) orelse return null, .text = text.string };
    }
    fn provideColorPresentations(ctx: *anyopaque, a: Allocator, model: ITextModel, info: languages.IColorInformation, token: CancellationToken) !?[]const languages.IColorPresentation {
        const reg: *Registration = @ptrCast(@alignCast(ctx));
        var dto: std.json.ObjectMap = .empty;
        var values = std.json.Array.init(a);
        for ([_]f32{ info.color.red, info.color.green, info.color.blue, info.color.alpha }) |n| try values.append(.{ .float = n });
        try dto.put(a, "color", .{ .array = values });
        try dto.put(a, "range", try rangeJson(a, model, info.range));
        const args = [_]rpc.Arg{ .{ .json = .{ .integer = reg.handle } }, .{ .json = try std_uri.jsonComponents(a, model.uri()) }, .{ .json = .{ .object = dto } } };
        const reply = try reg.owner.call(a, "$provideColorPresentations", &args, token, timeout_default_ms);
        if (reply != .array) return null;
        var results: std.ArrayList(languages.IColorPresentation) = .empty;
        for (reply.array.items) |item| {
            if (item != .object) continue;
            const label = item.object.get("label") orelse continue;
            if (label != .string) continue;
            var extra: std.ArrayList(languages.TextEdit) = .empty;
            if (item.object.get("additionalTextEdits")) |edits| if (edits == .array) {
                for (edits.array.items) |edit| try extra.append(a, colorTextEdit(model, edit) orelse continue);
            };
            try results.append(a, .{ .label = label.string, .text_edit = if (item.object.get("textEdit")) |edit| colorTextEdit(model, edit) else null, .additional_text_edits = extra.items });
        }
        return results.items;
    }

    fn registerDocumentLink(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector = try parseSelector(arena, jsonArg(args, 1) orelse return error.InvalidArguments);
        const registration = try self.createRegistration(arena, handle);
        errdefer {
            _ = self.registrations.remove(handle);
            self.destroyRegistration(registration);
        }
        const supports_resolve = boolArg(args, 2);
        registration.disposable = try self.features.link_provider.register(selector, .{
            .context = registration,
            .provide_links = provideLinks,
            .request_links = if (self.proxy.request_async != null) requestLinks else null,
            .resolve_link = if (supports_resolve) resolveLink else null,
            .request_resolve_link = if (supports_resolve and self.proxy.request_async != null) requestResolveLink else null,
        });
        return .empty;
    }

    fn registerDocumentFormatting(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        return self.registerFormatting(args, arena, .document);
    }

    fn registerRangeFormatting(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        return self.registerFormatting(args, arena, .range);
    }

    fn registerOnTypeFormatting(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator) !rpc.HandlerReply {
        return self.registerFormatting(args, arena, .on_type);
    }

    const FormattingKind = enum { document, range, on_type };

    fn registerFormatting(self: *MainThreadLanguageFeatures, args: []const rpc.Arg, arena: Allocator, kind: FormattingKind) !rpc.HandlerReply {
        const handle = handleArg(args) orelse return error.InvalidArguments;
        const selector_value = jsonArg(args, 1) orelse return error.InvalidArguments;
        const parsed = try parseSelector(arena, selector_value);
        const registration = try self.createRegistration(arena, handle);
        const state = try registration.arena.allocator().create(FormattingState);
        // Upstream `$registerOnTypeFormattingSupport` signature is
        // `(handle, selector, autoFormatTriggerCharacters, extensionId)`,
        // whereas document/range formatting take `(handle, selector, extensionId, displayName, ...)`.
        state.* = .{
            .registration = registration,
            .extension_id = try dupString(registration.arena.allocator(), extensionIdArg(args, if (kind == .on_type) 3 else 2)),
            .display_name = if (kind == .on_type) "" else try dupString(registration.arena.allocator(), stringArg(args, 3)),
            .supports_ranges = if (kind == .range) boolArg(args, 4) else false,
            .trigger_characters = if (kind == .on_type) try stringArray(registration.arena.allocator(), jsonArg(args, 2)) else &.{},
        };
        switch (kind) {
            .document => registration.disposable = try self.features.document_formatting_edit_provider.register(parsed, .{
                .context = state,
                .extension_id = state.extension_id,
                .display_name = state.display_name,
                .requires_window_fiber = self.proxy.request_async != null,
                .provide_document_formatting_edits = provideDocumentFormatting,
            }),
            .range => registration.disposable = try self.features.document_range_formatting_edit_provider.register(parsed, .{
                .context = state,
                .extension_id = state.extension_id,
                .display_name = state.display_name,
                .requires_window_fiber = self.proxy.request_async != null,
                .provide_document_range_formatting_edits = provideRangeFormatting,
            }),
            .on_type => registration.disposable = try self.features.on_type_formatting_edit_provider.register(parsed, .{
                .context = state,
                .extension_id = state.extension_id,
                .auto_format_trigger_characters = state.trigger_characters,
                .provide_on_type_formatting_edits = provideOnTypeFormatting,
            }),
        }
        return .empty;
    }

    // --- provider implementations

    fn hoverArgs(allocator: Allocator, handle: u32, model: ITextModel, position: Position, hover_context: ?*const languages.HoverContext) ![4]rpc.Arg {
        var context: std.json.ObjectMap = .empty;
        if (hover_context) |value| if (value.verbosity_request) |verbosity| {
            if (verbosity.previous_hover.id) |id| {
                var previous: std.json.ObjectMap = .empty;
                try previous.put(allocator, "id", .{ .integer = id });
                var request: std.json.ObjectMap = .empty;
                try request.put(allocator, "verbosityDelta", .{ .integer = verbosity.verbosity_delta });
                try request.put(allocator, "previousHover", .{ .object = previous });
                try context.put(allocator, "verbosityRequest", .{ .object = request });
            }
        };
        return .{
            .{ .json = .{ .integer = handle } },
            .{ .json = try std_uri.jsonComponents(allocator, model.uri()) },
            .{ .json = try positionJson(allocator, model, position) },
            .{ .json = .{ .object = context } },
        };
    }

    fn parseHoverReply(allocator: Allocator, model: ITextModel, reply: std.json.Value) !?languages.Hover {
        if (reply != .object) return null;
        const object = reply.object;
        // Match upstream: the extension host owns a bounded cache of ten
        // original Hover objects. Retain their IDs for verbosity requests;
        // upstream's FinalizationRegistry release is deliberately disabled.
        const id: ?u32 = if (object.get("id")) |value| if (value == .integer and value.integer >= 0 and value.integer <= std.math.maxInt(u32)) @intCast(value.integer) else null else null;
        const contents_value = object.get("contents") orelse return null;
        var contents: std.ArrayList(languages.IMarkdownString) = .empty;
        try appendHoverContents(&contents, allocator, contents_value);
        if (contents.items.len == 0) return null;
        return .{
            .id = id,
            .contents = try contents.toOwnedSlice(allocator),
            .range = if (object.get("range")) |range| rangeFromJson(model, range) else null,
            .can_increase_verbosity = optionalBool(object.get("canIncreaseVerbosity")),
            .can_decrease_verbosity = optionalBool(object.get("canDecreaseVerbosity")),
        };
    }

    fn provideHover(context: *anyopaque, model: ITextModel, position: Position, token: CancellationToken, hover_context: ?*const languages.HoverContext) anyerror!?languages.Hover {
        const state: *HoverState = @ptrCast(@alignCast(context));
        const self = state.registration.owner;
        _ = state.arena.reset(.retain_capacity);
        const scratch = state.arena.allocator();
        const args = try hoverArgs(scratch, state.registration.handle, model, position, hover_context);
        const reply = self.call(scratch, "$provideHover", &args, token, timeout_hover_ms) catch return null;
        return parseHoverReply(scratch, model, reply);
    }

    const HoverAsyncRequest = struct {
        allocator: Allocator,
        model: ITextModel,
        callback: languages.HoverCallback,

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *HoverAsyncRequest = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parseHoverReply(self.allocator, self.model, value),
                .err => error.RequestFailed,
                else => null,
            });
        }
    };

    fn requestHover(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, token: CancellationToken, hover_context: ?*const languages.HoverContext, callback: languages.HoverCallback) !?IDisposable {
        const state: *HoverState = @ptrCast(@alignCast(context));
        try token.throwIfCancellationRequested();
        const proxy = state.registration.owner.proxy;
        if (proxy.request_async) |request| {
            var scratch = std.heap.ArenaAllocator.init(state.registration.owner.allocator);
            defer scratch.deinit();
            const pending = try allocator.create(HoverAsyncRequest);
            pending.* = .{ .allocator = allocator, .model = model, .callback = callback };
            const args = try hoverArgs(scratch.allocator(), state.registration.handle, model, position, hover_context);
            return try request(proxy.context, "$provideHover", &args, .{ .context = pending, .callback = HoverAsyncRequest.ready });
        }
        callback.complete(callback.context, provideHover(context, model, position, token, hover_context));
        return null;
    }

    fn completionArgs(scratch: Allocator, handle: u32, model: ITextModel, position: Position, trigger: completion.CompletionContext) ![]rpc.Arg {
        var args: std.ArrayList(rpc.Arg) = .empty;
        try args.append(scratch, .{ .json = .{ .integer = handle } });
        try args.append(scratch, .{ .json = try std_uri.jsonComponents(scratch, model.uri()) });
        try args.append(scratch, .{ .json = try positionJson(scratch, model, position) });
        var context_json: std.json.ObjectMap = .empty;
        try context_json.put(scratch, "triggerKind", .{ .integer = @backingInt(trigger.trigger_kind) });
        if (trigger.trigger_character) |character| try context_json.put(scratch, "triggerCharacter", .{ .string = try scratch.dupe(u8, character) });
        try args.append(scratch, .{ .json = .{ .object = context_json } });
        return args.items;
    }

    fn provideCompletion(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, trigger: completion.CompletionContext, token: CancellationToken) anyerror!completion.CompletionList {
        const state: *CompletionState = @ptrCast(@alignCast(context));
        const self = state.registration.owner;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        const args = try completionArgs(scratch, state.registration.handle, model, position, trigger);
        const reply = self.call(scratch, "$provideCompletionItems", args, token, timeout_default_ms) catch return .{};
        return parseCompletionReply(allocator, self.allocator, self.proxy, state.registration.handle, model, reply, state.extension_id, self.completion_cache_liveness);
    }

    /// Keeps completion cache context alive across extension-host restarts and
    /// teardown: once invalidated, retained caches skip the RPC release and
    /// only release their local state.
    const CompletionCacheLiveness = struct {
        allocator: Allocator,
        references: usize = 1,
        live: bool = true,

        fn retain(self: *CompletionCacheLiveness) void {
            self.references += 1;
        }

        fn invalidate(self: *CompletionCacheLiveness) void {
            self.live = false;
            self.release();
        }

        fn release(self: *CompletionCacheLiveness) void {
            self.references -= 1;
            if (self.references == 0) self.allocator.destroy(self);
        }
    };

    /// Refcounted cache-release handle owned by the actor allocator so stale
    /// provider results disposed after host teardown/restart never dereference
    /// a destroyed `HostProxy`.
    const CachedResultRelease = struct {
        allocator: Allocator,
        liveness: *CompletionCacheLiveness,
        proxy: HostProxy,
        method: []const u8,
        handle: u32,
        id: i64,

        fn create(allocator: Allocator, liveness: *CompletionCacheLiveness, proxy: HostProxy, method: []const u8, handle: u32, id: i64) !IDisposable {
            const self = try allocator.create(CachedResultRelease);
            liveness.retain();
            self.* = .{ .allocator = allocator, .liveness = liveness, .proxy = proxy, .method = method, .handle = handle, .id = id };
            return .from(CachedResultRelease, self, release);
        }

        fn release(self: *CachedResultRelease) void {
            if (self.liveness.live) {
                const args = [_]rpc.Arg{ .{ .json = .{ .integer = self.handle } }, .{ .json = .{ .integer = self.id } } };
                self.proxy.notify(self.proxy.context, self.method, &args) catch {};
            }
            const allocator = self.allocator;
            const liveness = self.liveness;
            allocator.destroy(self);
            liveness.release();
        }
    };

    fn parseCompletionReply(allocator: Allocator, cache_allocator: Allocator, proxy: HostProxy, handle: u32, model: ITextModel, reply: std.json.Value, extension_id: ?[]const u8, liveness: *CompletionCacheLiveness) !completion.CompletionList {
        if (reply != .object) return .{};
        const object = reply.object;
        var disposable: IDisposable = .none;
        if (object.get("x")) |cache| {
            if (cache == .integer) {
                disposable = try CachedResultRelease.create(cache_allocator, liveness, proxy, "$releaseCompletionItems", handle, cache.integer);
            }
        }
        errdefer disposable.dispose();
        const items_value = object.get("b") orelse return .{ .disposable = disposable };
        if (items_value != .array) return .{ .disposable = disposable };
        const default_range = object.get("a");
        var positions = ModelPositionBatch.init(allocator, model);
        defer positions.deinit();
        var items: std.ArrayList(completion.CompletionItem) = .empty;
        for (items_value.array.items) |item_value| {
            if (item_value != .object) continue;
            try items.append(allocator, try parseCompletionItem(allocator, item_value.object, default_range, &positions, extension_id));
        }
        const owned = try items.toOwnedSlice(allocator);
        return .{
            .items = owned,
            .disposable = disposable,
            .is_incomplete = if (object.get("c")) |value| value == .bool and value.bool else false,
        };
    }

    fn resolveCompletionArgs(a: Allocator, handle: u32, id: [2]u32) ![2]rpc.Arg {
        var ids = std.json.Array.init(a);
        for (id) |part| try ids.append(.{ .integer = part });
        return .{ .{ .json = .{ .integer = handle } }, .{ .json = .{ .array = ids } } };
    }

    fn inflateResolvedCompletion(a: Allocator, model: ITextModel, original: completion.CompletionItem, reply: std.json.Value, extension_id: ?[]const u8) !completion.CompletionItem {
        if (reply != .object) return original;
        var positions = ModelPositionBatch.init(a, model);
        defer positions.deinit();
        var result = try parseCompletionItem(a, reply.object, null, &positions, extension_id);
        // CompletionItem computes editStart and both edit ends when the
        // list is created, before the user continues typing.
        result.range = original.range;
        result.insert_range = original.insert_range;
        result.provider_index = original.provider_index;
        return result;
    }

    fn resolveCompletionItem(context: *anyopaque, allocator: Allocator, model: ITextModel, item: completion.CompletionItem) !completion.CompletionItem {
        const id = item.cache_id orelse return item;
        const state: *CompletionState = @ptrCast(@alignCast(context));
        var scratch = std.heap.ArenaAllocator.init(state.registration.owner.allocator);
        defer scratch.deinit();
        const args = try resolveCompletionArgs(scratch.allocator(), state.registration.handle, id);
        const reply = try state.registration.owner.call(scratch.allocator(), "$resolveCompletionItem", &args, .None, timeout_default_ms);
        return inflateResolvedCompletion(allocator, model, item, reply, state.extension_id);
    }

    const ResolveCompletionRequest = struct {
        allocator: Allocator,
        model: ITextModel,
        item: completion.CompletionItem,
        callback: completion.ResolveCompletionCallback,
        extension_id: ?[]const u8,

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *ResolveCompletionRequest = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| inflateResolvedCompletion(self.allocator, self.model, self.item, value, self.extension_id),
                .err => error.RequestFailed,
                else => self.item,
            });
        }
    };

    fn requestResolveCompletionItem(context: *anyopaque, allocator: Allocator, model: ITextModel, item: completion.CompletionItem, token: CancellationToken, callback: completion.ResolveCompletionCallback) !?IDisposable {
        try token.throwIfCancellationRequested();
        const id = item.cache_id orelse {
            callback.complete(callback.context, item);
            return null;
        };
        const state: *CompletionState = @ptrCast(@alignCast(context));
        const proxy = state.registration.owner.proxy;
        var scratch = std.heap.ArenaAllocator.init(state.registration.owner.allocator);
        defer scratch.deinit();
        const args = try resolveCompletionArgs(scratch.allocator(), state.registration.handle, id);
        const pending = try allocator.create(ResolveCompletionRequest);
        pending.* = .{ .allocator = allocator, .model = model, .item = item, .callback = callback, .extension_id = state.extension_id };
        return try proxy.request_async.?(proxy.context, "$resolveCompletionItem", &args, .{ .context = pending, .callback = ResolveCompletionRequest.ready });
    }

    const CompletionAsyncRequest = struct {
        allocator: Allocator,
        cache_allocator: Allocator,
        liveness: *CompletionCacheLiveness,
        extension_id: ?[]const u8,
        model: ITextModel,
        proxy: HostProxy,
        handle: u32,
        pending: ?IDisposable = null,
        callback: ?completion.CompletionRequest.Callback = null,
        result: ?anyerror!completion.CompletionList = null,
        callback_context: *anyopaque = undefined,

        fn onComplete(context: *anyopaque, callback_context: *anyopaque, callback: completion.CompletionRequest.Callback) void {
            const self: *CompletionAsyncRequest = @ptrCast(@alignCast(context));
            self.callback_context = callback_context;
            self.callback = callback;
            if (self.result) |result| callback(callback_context, self, result);
        }

        fn cancel(context: *anyopaque) void {
            const self: *CompletionAsyncRequest = @ptrCast(@alignCast(context));
            if (self.pending) |pending| pending.dispose();
            self.pending = null;
        }

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *CompletionAsyncRequest = @ptrCast(@alignCast(context));
            self.pending = null;
            const result: anyerror!completion.CompletionList = switch (reply) {
                .json => |value| parseCompletionReply(self.allocator, self.cache_allocator, self.proxy, self.handle, self.model, value, self.extension_id, self.liveness),
                .err => error.RequestFailed,
                else => .{},
            };
            self.result = result;
            if (self.callback) |callback| callback(self.callback_context, self, result);
        }
    };

    fn requestCompletion(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, trigger: completion.CompletionContext, token: CancellationToken) !?completion.CompletionRequest {
        const state: *CompletionState = @ptrCast(@alignCast(context));
        try token.throwIfCancellationRequested();
        const proxy = state.registration.owner.proxy;
        const request = proxy.request_async orelse return null;
        var scratch = std.heap.ArenaAllocator.init(state.registration.owner.allocator);
        defer scratch.deinit();
        const handle = state.registration.handle;
        const args = try completionArgs(scratch.allocator(), handle, model, position, trigger);
        const pending = try allocator.create(CompletionAsyncRequest);
        pending.* = .{ .allocator = allocator, .cache_allocator = state.registration.owner.allocator, .liveness = state.registration.owner.completion_cache_liveness, .extension_id = state.extension_id, .model = model, .proxy = proxy, .handle = handle };
        pending.pending = try request(proxy.context, "$provideCompletionItems", args, .{ .context = pending, .callback = CompletionAsyncRequest.ready });
        return .{ .context = pending, .on_complete = CompletionAsyncRequest.onComplete, .cancel = CompletionAsyncRequest.cancel };
    }

    fn provideDefinition(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, token: CancellationToken) anyerror![]languages.LocationLink {
        return provideLocationLinksFor(context, allocator, model, position, token, "$provideDefinition");
    }

    fn provideDeclaration(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, token: CancellationToken) anyerror![]languages.LocationLink {
        return provideLocationLinksFor(context, allocator, model, position, token, "$provideDeclaration");
    }

    fn provideImplementation(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, token: CancellationToken) anyerror![]languages.LocationLink {
        return provideLocationLinksFor(context, allocator, model, position, token, "$provideImplementation");
    }

    fn provideTypeDefinition(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, token: CancellationToken) anyerror![]languages.LocationLink {
        return provideLocationLinksFor(context, allocator, model, position, token, "$provideTypeDefinition");
    }

    fn provideLocationLinksFor(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, token: CancellationToken, method: []const u8) anyerror![]languages.LocationLink {
        const state: *LocationState = @ptrCast(@alignCast(context));
        const self = state.registration.owner;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var args: std.ArrayList(rpc.Arg) = .empty;
        try args.append(scratch, .{ .json = .{ .integer = state.registration.handle } });
        try args.append(scratch, .{ .json = try std_uri.jsonComponents(scratch, model.uri()) });
        try args.append(scratch, .{ .json = try positionJson(scratch, model, position) });
        const reply = self.call(scratch, method, args.items, token, timeout_default_ms) catch return &.{};
        if (reply != .array) return &.{};
        var positions = ModelPositionBatch.init(scratch, model);
        defer positions.deinit();
        var result: std.ArrayList(languages.LocationLink) = .empty;
        for (reply.array.items) |item| {
            if (item != .object) continue;
            const object = item.object;
            const uri_value = object.get("uri") orelse continue;
            const range_value = object.get("range") orelse continue;
            const range_fallback = positions.rangeFromJson(range_value) orelse continue;
            const raw_range = rawRangeFromJson(range_value) orelse range_fallback;
            const selection_value = object.get("targetSelectionRange") orelse range_value;
            const selection_fallback = positions.rangeFromJson(selection_value) orelse range_fallback;
            const raw_selection = rawRangeFromJson(selection_value) orelse raw_range;
            const uri = try resourceKeyFromComponentsJson(allocator, uri_value);
            const range = self.resolveTargetRange(model, uri, raw_range, range_fallback);
            const selection_range = self.resolveTargetRange(model, uri, raw_selection, selection_fallback);
            try result.append(allocator, .{
                .origin_selection_range = if (object.get("originSelectionRange")) |value| positions.rangeFromJson(value) else null,
                .uri = uri,
                .range = range,
                .target_selection_range = selection_range,
                .range_utf16 = rawRangeFromJson(range_value),
                .target_selection_range_utf16 = if (object.get("targetSelectionRange")) |value| rawRangeFromJson(value) else rawRangeFromJson(range_value),
                .is_location_link = object.contains("targetSelectionRange") or object.contains("originSelectionRange"),
            });
        }
        return result.toOwnedSlice(allocator);
    }

    fn provideReferences(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, reference_context: languages.ReferenceContext, token: CancellationToken) anyerror![]languages.Location {
        const state: *ReferenceState = @ptrCast(@alignCast(context));
        const self = state.registration.owner;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var args: std.ArrayList(rpc.Arg) = .empty;
        try args.append(scratch, .{ .json = .{ .integer = state.registration.handle } });
        try args.append(scratch, .{ .json = try std_uri.jsonComponents(scratch, model.uri()) });
        try args.append(scratch, .{ .json = try positionJson(scratch, model, position) });
        var context_json: std.json.ObjectMap = .empty;
        try context_json.put(scratch, "includeDeclaration", .{ .bool = reference_context.include_declaration });
        try args.append(scratch, .{ .json = .{ .object = context_json } });
        const reply = self.call(scratch, "$provideReferences", args.items, token, timeout_default_ms) catch return &.{};
        if (reply != .array) return &.{};
        var positions = ModelPositionBatch.init(scratch, model);
        defer positions.deinit();
        var result: std.ArrayList(languages.Location) = .empty;
        for (reply.array.items) |item| {
            if (item != .object) continue;
            const object = item.object;
            const uri_value = object.get("uri") orelse continue;
            const range_value = object.get("range") orelse continue;
            const range_fallback = positions.rangeFromJson(range_value) orelse continue;
            const raw_range = rawRangeFromJson(range_value) orelse range_fallback;
            const uri = try resourceKeyFromComponentsJson(allocator, uri_value);
            const range = self.resolveTargetRange(model, uri, raw_range, range_fallback);
            try result.append(allocator, .{
                .uri = uri,
                .range = range,
                .range_utf16 = rawRangeFromJson(range_value),
            });
        }
        return result.toOwnedSlice(allocator);
    }

    fn provideDocumentSymbols(context: *anyopaque, allocator: Allocator, model: ITextModel, token: CancellationToken) anyerror![]languages.DocumentSymbol {
        const state: *DocumentSymbolState = @ptrCast(@alignCast(context));
        const self = state.registration.owner;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var args: std.ArrayList(rpc.Arg) = .empty;
        try args.append(scratch, .{ .json = .{ .integer = state.registration.handle } });
        try args.append(scratch, .{ .json = try std_uri.jsonComponents(scratch, model.uri()) });
        const reply = self.call(scratch, "$provideDocumentSymbols", args.items, token, timeout_format_ms) catch return &.{};
        return parseDocumentSymbolsReply(allocator, model, reply);
    }

    fn parseDocumentSymbolsReply(allocator: Allocator, model: ITextModel, reply: std.json.Value) ![]languages.DocumentSymbol {
        if (reply != .array) return &.{};
        var positions = ModelPositionBatch.init(allocator, model);
        defer positions.deinit();
        var result: std.ArrayList(languages.DocumentSymbol) = .empty;
        for (reply.array.items) |item| {
            if (item != .object) continue;
            try result.append(allocator, try parseDocumentSymbol(allocator, item.object, &positions));
        }
        return result.toOwnedSlice(allocator);
    }

    const DocumentSymbolsAsyncRequest = struct {
        allocator: Allocator,
        model: ITextModel,
        callback: languages.DocumentSymbolCallback,

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *DocumentSymbolsAsyncRequest = @ptrCast(@alignCast(context));
            const symbols = switch (reply) {
                .json => |value| parseDocumentSymbolsReply(self.allocator, self.model, value) catch &.{},
                else => &.{},
            };
            self.callback.complete(self.callback.context, symbols);
        }
    };

    fn requestDocumentSymbols(context: *anyopaque, allocator: Allocator, model: ITextModel, callback: languages.DocumentSymbolCallback) !?IDisposable {
        const state: *DocumentSymbolState = @ptrCast(@alignCast(context));
        const proxy = state.registration.owner.proxy;
        const request = proxy.request_async orelse return null;
        var scratch = std.heap.ArenaAllocator.init(state.registration.owner.allocator);
        defer scratch.deinit();
        const args = [_]rpc.Arg{
            .{ .json = .{ .integer = state.registration.handle } },
            .{ .json = try std_uri.jsonComponents(scratch.allocator(), model.uri()) },
        };
        const pending = try allocator.create(DocumentSymbolsAsyncRequest);
        pending.* = .{ .allocator = allocator, .model = model, .callback = callback };
        return try request(proxy.context, "$provideDocumentSymbols", &args, .{ .context = pending, .callback = DocumentSymbolsAsyncRequest.ready });
    }

    fn parseCodeLens(allocator: Allocator, positions: *ModelPositionBatch, value: std.json.Value) !?languages.CodeLens {
        if (value != .object) return null;
        const range = positions.rangeFromJson(value.object.get("range") orelse return null) orelse return null;
        var command: ?languages.Command = null;
        if (value.object.get("command")) |cmd| if (cmd == .object) {
            command = .{
                .id = try dupJsonString(allocator, cmd.object.get("id")),
                .title = try dupJsonString(allocator, cmd.object.get("title")),
                .arguments = if (cmd.object.get("arguments")) |arguments| try rpc.cloneJsonValue(allocator, arguments) else null,
            };
        };
        return .{ .range = range, .command = command, .provider_data = try rpc.cloneJsonValue(allocator, value) };
    }

    fn parseCodeLensList(state: *CodeLensState, allocator: Allocator, model: ITextModel, value: std.json.Value) !?languages.CodeLensList {
        if (value != .object) return null;
        const owner = state.registration.owner;
        var release: ?IDisposable = null;
        if (value.object.get("cacheId")) |cache| if (cache == .integer) {
            release = try CachedResultRelease.create(owner.allocator, owner.completion_cache_liveness, owner.proxy, "$releaseCodeLenses", state.registration.handle, cache.integer);
        };
        errdefer if (release) |disposable| disposable.dispose();
        var positions = ModelPositionBatch.init(allocator, model);
        defer positions.deinit();
        var result: std.ArrayList(languages.CodeLens) = .empty;
        const lenses = value.object.get("lenses") orelse return .{ .disposable = release };
        if (lenses != .array) return .{ .disposable = release };
        for (lenses.array.items) |item| if (try parseCodeLens(allocator, &positions, item)) |lens| try result.append(allocator, lens);
        return .{ .lenses = try result.toOwnedSlice(allocator), .disposable = release };
    }

    fn highlightArgs(arena: Allocator, handle: u32, model: ITextModel, position: Position, others: ?[]const ITextModel) ![]rpc.Arg {
        const args = try arena.alloc(rpc.Arg, if (others == null) 3 else 4);
        args[0] = .{ .json = .{ .integer = handle } };
        args[1] = .{ .json = try std_uri.jsonComponents(arena, model.uri()) };
        args[2] = .{ .json = try positionJson(arena, model, position) };
        if (others) |models| {
            var values = std.json.Array.init(arena);
            for (models) |other| try values.append(try std_uri.jsonComponents(arena, other.uri()));
            args[3] = .{ .json = .{ .array = values } };
        }
        return args;
    }

    fn parseDocumentHighlights(allocator: Allocator, model: ITextModel, value: std.json.Value) !?[]const languages.DocumentHighlight {
        if (value != .array) return null;
        var positions = ModelPositionBatch.init(allocator, model);
        defer positions.deinit();
        var highlights: std.ArrayList(languages.DocumentHighlight) = .empty;
        errdefer highlights.deinit(allocator);
        for (value.array.items) |item| {
            if (item != .object) continue;
            const range = positions.rangeFromJson(item.object.get("range") orelse continue) orelse continue;
            const kind = intField(item.object, "kind");
            try highlights.append(allocator, .{ .range = range, .kind = if (kind) |k| std.enums.fromInt(languages.DocumentHighlightKind, k) else null });
        }
        return try highlights.toOwnedSlice(allocator);
    }

    fn parseMultiDocumentHighlights(allocator: Allocator, primary: ITextModel, others: []const ITextModel, value: std.json.Value) !?[]const languages.MultiDocumentHighlight {
        if (value != .array) return null;
        const Accumulator = struct { model: ITextModel, highlights: std.ArrayList(languages.DocumentHighlight) = .empty };
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        var models: std.StringHashMapUnmanaged(ITextModel) = .empty;
        try models.put(a, try std_uri.resourceKey(a, primary.uri()), primary);
        for (others) |model| try models.put(a, try std_uri.resourceKey(a, model.uri()), model);
        var entries: std.StringArrayHashMapUnmanaged(Accumulator) = .empty;
        for (value.array.items) |item| {
            if (item != .object) continue;
            const key = resourceKeyFromComponentsJson(a, item.object.get("uri") orelse continue) catch continue;
            const model = models.get(key) orelse continue;
            const highlights = try parseDocumentHighlights(a, model, item.object.get("highlights") orelse continue) orelse continue;
            const entry = try entries.getOrPut(a, key);
            if (!entry.found_existing) entry.value_ptr.* = .{ .model = model };
            // The upstream DTO can contain repeated URIs; concatenate their
            // ranges in provider order before returning the ResourceMap.
            try entry.value_ptr.highlights.appendSlice(a, highlights);
        }
        const result = try allocator.alloc(languages.MultiDocumentHighlight, entries.count());
        for (result, entries.values()) |*entry, accumulated| entry.* = .{
            .uri = accumulated.model.uri(),
            .highlights = try allocator.dupe(languages.DocumentHighlight, accumulated.highlights.items),
        };
        return result;
    }

    const HighlightRequest = struct {
        allocator: Allocator,
        model: ITextModel,
        callback: union(enum) {
            single: languages.DocumentHighlightCallback,
            multi: struct { others: []const ITextModel, callback: languages.MultiDocumentHighlightCallback },
        },

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *HighlightRequest = @ptrCast(@alignCast(context));
            switch (self.callback) {
                .single => |cb| cb.complete(cb.context, switch (reply) {
                    .json => |value| parseDocumentHighlights(self.allocator, self.model, value),
                    .err => error.RequestFailed,
                    else => null,
                }),
                .multi => |multi| multi.callback.complete(multi.callback.context, switch (reply) {
                    .json => |value| parseMultiDocumentHighlights(self.allocator, self.model, multi.others, value),
                    .err => error.RequestFailed,
                    else => null,
                }),
            }
        }
    };

    fn provideDocumentHighlights(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, token: CancellationToken) !?[]const languages.DocumentHighlight {
        const registration: *Registration = @ptrCast(@alignCast(context));
        var scratch = std.heap.ArenaAllocator.init(registration.owner.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const args = try highlightArgs(a, registration.handle, model, position, null);
        const value = try registration.owner.call(a, "$provideDocumentHighlights", args, token, timeout_format_ms);
        return parseDocumentHighlights(allocator, model, value);
    }

    fn provideMultiDocumentHighlights(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, others: []const ITextModel, token: CancellationToken) !?[]const languages.MultiDocumentHighlight {
        const registration: *Registration = @ptrCast(@alignCast(context));
        var scratch = std.heap.ArenaAllocator.init(registration.owner.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const args = try highlightArgs(a, registration.handle, model, position, others);
        const value = try registration.owner.call(a, "$provideMultiDocumentHighlights", args, token, timeout_format_ms);
        return parseMultiDocumentHighlights(allocator, model, others, value);
    }

    fn requestDocumentHighlights(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, token: CancellationToken, callback: languages.DocumentHighlightCallback) !?IDisposable {
        const registration: *Registration = @ptrCast(@alignCast(context));
        try token.throwIfCancellationRequested();
        const proxy = registration.owner.proxy;
        if (proxy.request_async) |request| {
            var scratch = std.heap.ArenaAllocator.init(registration.owner.allocator);
            defer scratch.deinit();
            const pending = try allocator.create(HighlightRequest);
            pending.* = .{ .allocator = allocator, .model = model, .callback = .{ .single = callback } };
            const args = try highlightArgs(scratch.allocator(), registration.handle, model, position, null);
            return try request(proxy.context, "$provideDocumentHighlights", args, .{ .context = pending, .callback = HighlightRequest.ready });
        }
        callback.complete(callback.context, provideDocumentHighlights(context, allocator, model, position, token));
        return null;
    }

    fn requestMultiDocumentHighlights(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, others: []const ITextModel, token: CancellationToken, callback: languages.MultiDocumentHighlightCallback) !?IDisposable {
        const registration: *Registration = @ptrCast(@alignCast(context));
        try token.throwIfCancellationRequested();
        const proxy = registration.owner.proxy;
        if (proxy.request_async) |request| {
            var scratch = std.heap.ArenaAllocator.init(registration.owner.allocator);
            defer scratch.deinit();
            const pending = try allocator.create(HighlightRequest);
            pending.* = .{ .allocator = allocator, .model = model, .callback = .{ .multi = .{ .others = others, .callback = callback } } };
            const args = try highlightArgs(scratch.allocator(), registration.handle, model, position, others);
            return try request(proxy.context, "$provideMultiDocumentHighlights", args, .{ .context = pending, .callback = HighlightRequest.ready });
        }
        callback.complete(callback.context, provideMultiDocumentHighlights(context, allocator, model, position, others, token));
        return null;
    }

    fn provideCodeLenses(context: *anyopaque, allocator: Allocator, model: ITextModel, token: CancellationToken) !?languages.CodeLensList {
        const state: *CodeLensState = @ptrCast(@alignCast(context));
        const self = state.registration.owner;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const args = [_]rpc.Arg{ .{ .json = .{ .integer = state.registration.handle } }, .{ .json = try std_uri.jsonComponents(a, model.uri()) } };
        const value = try self.call(a, "$provideCodeLenses", &args, token, timeout_format_ms);
        return parseCodeLensList(state, allocator, model, value);
    }

    const CodeLensRequest = struct {
        state: *CodeLensState,
        allocator: Allocator,
        model: ITextModel,
        callback: union(enum) { provide: languages.CodeLensCallback, resolve: languages.CodeLensResolveCallback },

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *CodeLensRequest = @ptrCast(@alignCast(context));
            switch (self.callback) {
                .provide => |cb| cb.complete(cb.context, if (reply == .json) parseCodeLensList(self.state, self.allocator, self.model, reply.json) catch null else null),
                .resolve => |cb| {
                    var positions = ModelPositionBatch.init(self.allocator, self.model);
                    defer positions.deinit();
                    cb.complete(cb.context, if (reply == .json) parseCodeLens(self.allocator, &positions, reply.json) catch null else null);
                },
            }
        }
    };

    fn requestCodeLenses(context: *anyopaque, allocator: Allocator, model: ITextModel, callback: languages.CodeLensCallback) !?IDisposable {
        const state: *CodeLensState = @ptrCast(@alignCast(context));
        const proxy = state.registration.owner.proxy;
        if (proxy.request_async) |request| {
            var scratch = std.heap.ArenaAllocator.init(state.registration.owner.allocator);
            defer scratch.deinit();
            const pending = try allocator.create(CodeLensRequest);
            pending.* = .{ .state = state, .allocator = allocator, .model = model, .callback = .{ .provide = callback } };
            const args = [_]rpc.Arg{ .{ .json = .{ .integer = state.registration.handle } }, .{ .json = try std_uri.jsonComponents(scratch.allocator(), model.uri()) } };
            return try request(proxy.context, "$provideCodeLenses", &args, .{ .context = pending, .callback = CodeLensRequest.ready });
        }
        callback.complete(callback.context, provideCodeLenses(context, allocator, model, CancellationToken.None) catch null);
        return null;
    }

    fn resolveArgs(allocator: Allocator, state: *CodeLensState, model: ITextModel, symbol: languages.CodeLens) ![2]rpc.Arg {
        var dto = try rpc.cloneJsonValue(allocator, symbol.provider_data orelse return error.InvalidCodeLens);
        if (dto != .object) return error.InvalidCodeLens;
        try dto.object.put(allocator, "range", try rangeJson(allocator, model, symbol.range));
        return .{ .{ .json = .{ .integer = state.registration.handle } }, .{ .json = dto } };
    }

    fn resolveCodeLens(context: *anyopaque, allocator: Allocator, model: ITextModel, symbol: languages.CodeLens, token: CancellationToken) !?languages.CodeLens {
        const state: *CodeLensState = @ptrCast(@alignCast(context));
        const self = state.registration.owner;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const args = try resolveArgs(a, state, model, symbol);
        const value = try self.call(a, "$resolveCodeLens", &args, token, timeout_format_ms);
        var positions = ModelPositionBatch.init(a, model);
        defer positions.deinit();
        return parseCodeLens(allocator, &positions, value);
    }

    fn requestResolveCodeLens(context: *anyopaque, allocator: Allocator, model: ITextModel, symbol: languages.CodeLens, callback: languages.CodeLensResolveCallback) !?IDisposable {
        const state: *CodeLensState = @ptrCast(@alignCast(context));
        const proxy = state.registration.owner.proxy;
        if (proxy.request_async) |request| {
            var scratch = std.heap.ArenaAllocator.init(state.registration.owner.allocator);
            defer scratch.deinit();
            const pending = try allocator.create(CodeLensRequest);
            pending.* = .{ .state = state, .allocator = allocator, .model = model, .callback = .{ .resolve = callback } };
            const args = try resolveArgs(scratch.allocator(), state, model, symbol);
            return try request(proxy.context, "$resolveCodeLens", &args, .{ .context = pending, .callback = CodeLensRequest.ready });
        }
        callback.complete(callback.context, resolveCodeLens(context, allocator, model, symbol, CancellationToken.None) catch null);
        return null;
    }

    fn linkArgs(allocator: Allocator, handle: u32, model: ITextModel) ![2]rpc.Arg {
        return .{
            .{ .json = .{ .integer = handle } },
            .{ .json = try std_uri.jsonComponents(allocator, model.uri()) },
        };
    }

    fn parseChainedCacheId(value: std.json.Value) ?[2]u32 {
        if (value != .array or value.array.items.len < 2) return null;
        const list = value.array.items[0];
        const index = value.array.items[1];
        if (list != .integer or index != .integer) return null;
        const list_id = std.math.cast(u32, list.integer) orelse return null;
        const index_id = std.math.cast(u32, index.integer) orelse return null;
        return .{ list_id, index_id };
    }

    /// Revives an `ILinkDto`. Upstream keeps the DTO unchanged because editor
    /// ranges are UTF-16 based; the Zig editor uses byte columns, so the range
    /// is converted with the supplied model. The model is retained on the
    /// link (`data`) because `LinkProvider.resolve_link` has no model
    /// parameter and its reply also carries a UTF-16 range.
    fn parseLinkWithBatch(allocator: Allocator, positions: *ModelPositionBatch, shared_model: *ITextModel, value: std.json.Value) !?languages.ILink {
        if (value != .object) return null;
        const object = value.object;
        const range = positions.rangeFromJson(object.get("range") orelse return null) orelse return null;
        var url: ?[]const u8 = null;
        if (object.get("url")) |url_value| switch (url_value) {
            .string => |text| url = try allocator.dupe(u8, text),
            .object => url = try std_uri.encodedResourceFromJson(allocator, url_value),
            else => {},
        };
        return .{
            .range = range,
            .url = url,
            .tooltip = try optionalJsonString(allocator, object.get("tooltip")),
            .data = shared_model,
            .cache_id = if (object.get("cacheId")) |cache| parseChainedCacheId(cache) else null,
        };
    }

    fn parseLink(allocator: Allocator, model: ITextModel, value: std.json.Value) !?languages.ILink {
        var positions = ModelPositionBatch.init(allocator, model);
        defer positions.deinit();
        const source = try allocator.create(ITextModel);
        source.* = model;
        return parseLinkWithBatch(allocator, &positions, source, value);
    }

    fn parseLinksList(cache_allocator: Allocator, liveness: *CompletionCacheLiveness, proxy: HostProxy, handle: u32, allocator: Allocator, model: ITextModel, value: std.json.Value) !?languages.LinksList {
        if (value != .object) return null;
        var release: ?IDisposable = null;
        if (value.object.get("cacheId")) |cache| if (cache == .integer) {
            release = try CachedResultRelease.create(cache_allocator, liveness, proxy, "$releaseDocumentLinks", handle, cache.integer);
        };
        errdefer if (release) |disposable| disposable.dispose();
        const link_values = value.object.get("links") orelse return .{ .links = &.{}, .disposable = release };
        if (link_values != .array) return .{ .links = &.{}, .disposable = release };
        var links: std.ArrayList(languages.ILink) = .empty;
        errdefer links.deinit(allocator);
        if (link_values.array.items.len > 0) {
            var positions = ModelPositionBatch.init(allocator, model);
            defer positions.deinit();
            const source = try allocator.create(ITextModel);
            source.* = model;
            for (link_values.array.items) |item| {
                if (try parseLinkWithBatch(allocator, &positions, source, item)) |link| try links.append(allocator, link);
            }
        }
        return .{ .links = try links.toOwnedSlice(allocator), .disposable = release };
    }

    fn provideLinks(context: *anyopaque, allocator: Allocator, model: ITextModel, token: CancellationToken) anyerror!?languages.LinksList {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const owner = registration.owner;
        var scratch = std.heap.ArenaAllocator.init(owner.allocator);
        defer scratch.deinit();
        const args = try linkArgs(scratch.allocator(), registration.handle, model);
        const value = owner.call(scratch.allocator(), "$provideDocumentLinks", &args, token, timeout_format_ms) catch return null;
        return parseLinksList(owner.allocator, owner.completion_cache_liveness, owner.proxy, registration.handle, allocator, model, value);
    }

    const LinksRequest = struct {
        cache_allocator: Allocator,
        liveness: *CompletionCacheLiveness,
        proxy: HostProxy,
        handle: u32,
        allocator: Allocator,
        model: ITextModel,
        callback: languages.DocumentLinksCallback,

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *LinksRequest = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parseLinksList(self.cache_allocator, self.liveness, self.proxy, self.handle, self.allocator, self.model, value),
                .err => error.RequestFailed,
                else => null,
            });
        }
    };

    fn requestLinks(context: *anyopaque, allocator: Allocator, model: ITextModel, callback: languages.DocumentLinksCallback) anyerror!?IDisposable {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const owner = registration.owner;
        const proxy = owner.proxy;
        if (proxy.request_async) |request| {
            var scratch = std.heap.ArenaAllocator.init(owner.allocator);
            defer scratch.deinit();
            const pending = try allocator.create(LinksRequest);
            pending.* = .{ .cache_allocator = owner.allocator, .liveness = owner.completion_cache_liveness, .proxy = proxy, .handle = registration.handle, .allocator = allocator, .model = model, .callback = callback };
            const args = try linkArgs(scratch.allocator(), registration.handle, model);
            return try request(proxy.context, "$provideDocumentLinks", &args, .{ .context = pending, .callback = LinksRequest.ready });
        }
        callback.complete(callback.context, provideLinks(context, allocator, model, CancellationToken.None));
        return null;
    }

    fn resolveLinksArgs(allocator: Allocator, registration: *Registration, link: languages.ILink) ![2]rpc.Arg {
        const cache_id = link.cache_id orelse return error.InvalidDocumentLink;
        var chained = std.json.Array.init(allocator);
        try chained.append(.{ .integer = cache_id[0] });
        try chained.append(.{ .integer = cache_id[1] });
        return .{
            .{ .json = .{ .integer = registration.handle } },
            .{ .json = .{ .array = chained } },
        };
    }

    fn resolveLink(context: *anyopaque, allocator: Allocator, link: languages.ILink, token: CancellationToken) anyerror!?languages.ILink {
        // Upstream returns a link without a chained cache id unchanged.
        if (link.cache_id == null) return link;
        const registration: *Registration = @ptrCast(@alignCast(context));
        const model: *ITextModel = if (link.data) |data| @ptrCast(@alignCast(data)) else return null;
        var scratch = std.heap.ArenaAllocator.init(registration.owner.allocator);
        defer scratch.deinit();
        const args = try resolveLinksArgs(scratch.allocator(), registration, link);
        const value = registration.owner.call(scratch.allocator(), "$resolveDocumentLink", &args, token, timeout_format_ms) catch return null;
        return parseLink(allocator, model.*, value);
    }

    const ResolveLinkRequest = struct {
        allocator: Allocator,
        model: ITextModel,
        callback: languages.ResolveDocumentLinkCallback,

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *ResolveLinkRequest = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parseLink(self.allocator, self.model, value),
                .err => error.RequestFailed,
                else => null,
            });
        }
    };

    fn requestResolveLink(context: *anyopaque, allocator: Allocator, link: languages.ILink, callback: languages.ResolveDocumentLinkCallback) anyerror!?IDisposable {
        if (link.cache_id == null) {
            callback.complete(callback.context, link);
            return null;
        }
        const registration: *Registration = @ptrCast(@alignCast(context));
        const model: *ITextModel = if (link.data) |data| @ptrCast(@alignCast(data)) else {
            callback.complete(callback.context, null);
            return null;
        };
        const proxy = registration.owner.proxy;
        if (proxy.request_async) |request| {
            var scratch = std.heap.ArenaAllocator.init(registration.owner.allocator);
            defer scratch.deinit();
            const pending = try allocator.create(ResolveLinkRequest);
            pending.* = .{ .allocator = allocator, .model = model.*, .callback = callback };
            const args = try resolveLinksArgs(scratch.allocator(), registration, link);
            return try request(proxy.context, "$resolveDocumentLink", &args, .{ .context = pending, .callback = ResolveLinkRequest.ready });
        }
        callback.complete(callback.context, resolveLink(context, allocator, link, CancellationToken.None));
        return null;
    }

    fn codeActionArgs(a: Allocator, handle: u32, model: ITextModel, range: Range, action_context: languages.CodeActionContext) ![4]rpc.Arg {
        var context_json: std.json.ObjectMap = .empty;
        if (action_context.only) |only| try context_json.put(a, "only", .{ .string = only });
        try context_json.put(a, "trigger", .{ .integer = action_context.trigger_kind });
        var range_value = try rangeJson(a, model, range);
        if (action_context.selection) |selection| {
            try range_value.object.put(a, "selectionStartLineNumber", .{ .integer = @intCast(selection.selectionStartLineNumber) });
            try range_value.object.put(a, "selectionStartColumn", .{ .integer = @intCast(utf16ColumnForModel(model, selection.selectionStartLineNumber, selection.selectionStartColumn)) });
            try range_value.object.put(a, "positionLineNumber", .{ .integer = @intCast(selection.positionLineNumber) });
            try range_value.object.put(a, "positionColumn", .{ .integer = @intCast(utf16ColumnForModel(model, selection.positionLineNumber, selection.positionColumn)) });
        }
        return .{
            .{ .json = .{ .integer = handle } },
            .{ .json = try std_uri.jsonComponents(a, model.uri()) },
            .{ .json = range_value },
            .{ .json = .{ .object = context_json } },
        };
    }

    fn parseActionCommand(a: Allocator, candidate: ?std.json.Value) !?languages.Command {
        const value = candidate orelse return null;
        if (value != .object) return null;
        return .{
            .id = try dupJsonString(a, value.object.get("id")),
            .title = try dupJsonString(a, value.object.get("title")),
            .tooltip = try optionalJsonString(a, value.object.get("tooltip")),
            .arguments = if (value.object.get("arguments")) |arguments| try rpc.cloneJsonValue(a, arguments) else null,
        };
    }

    fn parseCodeActionDocumentation(a: Allocator, metadata: ?std.json.Value) ![]const languages.CodeActionDocumentation {
        const value = metadata orelse return &.{};
        if (value != .object) return &.{};
        const docs = value.object.get("documentation") orelse return &.{};
        if (docs != .array) return &.{};
        var result: std.ArrayList(languages.CodeActionDocumentation) = .empty;
        for (docs.array.items) |entry| {
            if (entry != .object) continue;
            const command = (try parseActionCommand(a, entry.object.get("command"))) orelse continue;
            try result.append(a, .{ .kind = try dupJsonString(a, entry.object.get("kind")), .command = command });
        }
        return result.items;
    }

    fn parseCodeActionList(cache_allocator: Allocator, liveness: *CompletionCacheLiveness, a: Allocator, proxy: HostProxy, handle: u32, model: ITextModel, reply: std.json.Value) !languages.CodeActionList {
        if (reply != .object) return .{};
        var release: ?IDisposable = null;
        if (reply.object.get("cacheId")) |cache| if (cache == .integer) {
            release = try CachedResultRelease.create(cache_allocator, liveness, proxy, "$releaseCodeActions", handle, cache.integer);
        };
        errdefer if (release) |disposable| disposable.dispose();
        const actions_value = reply.object.get("actions") orelse return .{ .disposable = release };
        if (actions_value != .array) return .{ .disposable = release };
        var positions = ModelPositionBatch.init(a, model);
        defer positions.deinit();
        var result: std.ArrayList(languages.CodeAction) = .empty;
        const markers = @import("../../../platform/markers/common/markers.zig");
        for (actions_value.array.items) |item| {
            if (item != .object) continue;
            const object = item.object;
            var action: languages.CodeAction = .{
                .title = try dupJsonString(a, object.get("title")),
                .kind = try optionalJsonString(a, object.get("kind")),
                .is_preferred = boolValue(object.get("isPreferred")),
                .is_ai = boolValue(object.get("isAI")),
                .is_synthetic = boolValue(object.get("_isSynthetic")),
                .disabled = try optionalJsonString(a, object.get("disabled")),
                .edit_json = if (object.get("edit")) |edit| try rpc.cloneJsonValue(a, edit) else null,
                .edit = if (object.get("edit")) |edit| try @import("mainThreadBulkEdits.zig").reviveWorkspaceEditDto(a, edit) else null,
                .command = try parseActionCommand(a, object.get("command")),
            };
            if (object.get("cacheId")) |cache| {
                if (cache == .array and cache.array.items.len == 2) {
                    const list = cache.array.items[0];
                    const index = cache.array.items[1];
                    if (list == .integer and index == .integer and list.integer >= 0 and index.integer >= 0 and list.integer <= std.math.maxInt(u32) and index.integer <= std.math.maxInt(u32)) {
                        action.cache_id = .{ .list = @intCast(list.integer), .index = @intCast(index.integer) };
                    }
                }
            }
            if (object.get("diagnostics")) |values| if (values == .array) {
                var diagnostics: std.ArrayList(markers.MarkerData) = .empty;
                for (values.array.items) |diagnostic| {
                    if (diagnostic != .object) continue;
                    const range = positions.rangeFromJson(diagnostic) orelse continue;
                    try diagnostics.append(a, .{
                        .message = try dupJsonString(a, diagnostic.object.get("message")),
                        .source = try optionalJsonString(a, diagnostic.object.get("source")),
                        .severity = @intCast(@min(intField(diagnostic.object, "severity") orelse markers.MarkerSeverity.Error, std.math.maxInt(u32))),
                        .start_line_number = @intCast(range.startLineNumber),
                        .start_column = @intCast(range.startColumn),
                        .end_line_number = @intCast(range.endLineNumber),
                        .end_column = @intCast(range.endColumn),
                    });
                }
                action.diagnostics = diagnostics.items;
            };
            if (object.get("ranges")) |values| if (values == .array) {
                var ranges: std.ArrayList(Range) = .empty;
                for (values.array.items) |value| if (positions.rangeFromJson(value)) |range| try ranges.append(a, range);
                action.ranges = ranges.items;
            };
            try result.append(a, action);
        }
        return .{ .actions = result.items, .disposable = release };
    }

    fn provideCodeActions(context: *anyopaque, allocator: Allocator, model: ITextModel, range: Range, action_context: languages.CodeActionContext, token: CancellationToken) !languages.CodeActionList {
        const state: *CodeActionState = @ptrCast(@alignCast(context));
        const self = state.registration.owner;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const args = try codeActionArgs(arena.allocator(), state.registration.handle, model, range, action_context);
        const reply = try self.call(arena.allocator(), "$provideCodeActions", &args, token, timeout_default_ms);
        return parseCodeActionList(self.allocator, self.completion_cache_liveness, allocator, self.proxy, state.registration.handle, model, reply);
    }

    const CodeActionRequest = struct {
        cache_allocator: Allocator,
        liveness: *CompletionCacheLiveness,
        allocator: Allocator,
        proxy: HostProxy,
        handle: u32,
        model: ITextModel,
        callback: languages.CodeActionCallback,
        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *CodeActionRequest = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parseCodeActionList(self.cache_allocator, self.liveness, self.allocator, self.proxy, self.handle, self.model, value),
                .err => error.RequestFailed,
                else => .{},
            });
        }
    };

    fn requestCodeActions(context: *anyopaque, allocator: Allocator, model: ITextModel, range: Range, action_context: languages.CodeActionContext, token: CancellationToken, callback: languages.CodeActionCallback) !?IDisposable {
        const state: *CodeActionState = @ptrCast(@alignCast(context));
        try token.throwIfCancellationRequested();
        const owner = state.registration.owner;
        const proxy = owner.proxy;
        if (proxy.request_async) |request| {
            var scratch = std.heap.ArenaAllocator.init(owner.allocator);
            defer scratch.deinit();
            const pending = try allocator.create(CodeActionRequest);
            pending.* = .{ .cache_allocator = owner.allocator, .liveness = owner.completion_cache_liveness, .allocator = allocator, .proxy = proxy, .handle = state.registration.handle, .model = model, .callback = callback };
            const args = try codeActionArgs(scratch.allocator(), state.registration.handle, model, range, action_context);
            return try request(proxy.context, "$provideCodeActions", &args, .{ .context = pending, .callback = CodeActionRequest.ready });
        }
        callback.complete(callback.context, provideCodeActions(context, allocator, model, range, action_context, token));
        return null;
    }

    fn codeActionResolveArgs(a: Allocator, handle: u32, action: languages.CodeAction) ![2]rpc.Arg {
        const cache = action.cache_id orelse return error.InvalidResult;
        var ids = std.json.Array.init(a);
        try ids.append(.{ .integer = cache.list });
        try ids.append(.{ .integer = cache.index });
        return .{ .{ .json = .{ .integer = handle } }, .{ .json = .{ .array = ids } } };
    }

    fn parseResolvedAction(a: Allocator, original: languages.CodeAction, reply: std.json.Value) !?languages.CodeAction {
        if (reply != .object) return null;
        var action = original;
        if (reply.object.get("edit")) |edit| {
            action.edit_json = try rpc.cloneJsonValue(a, edit);
            action.edit = try @import("mainThreadBulkEdits.zig").reviveWorkspaceEditDto(a, edit);
        }
        if (try parseActionCommand(a, reply.object.get("command"))) |command| action.command = command;
        return action;
    }

    fn resolveCodeAction(context: *anyopaque, allocator: Allocator, action: languages.CodeAction, token: CancellationToken) !?languages.CodeAction {
        const state: *CodeActionState = @ptrCast(@alignCast(context));
        const self = state.registration.owner;
        if (action.cache_id == null) return action;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        const args = try codeActionResolveArgs(a, state.registration.handle, action);
        const reply = try self.call(a, "$resolveCodeAction", &args, token, timeout_format_ms);
        return parseResolvedAction(allocator, action, reply);
    }

    const ResolveCodeActionRequest = struct {
        allocator: Allocator,
        action: languages.CodeAction,
        callback: languages.ResolveCodeActionCallback,
        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *ResolveCodeActionRequest = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parseResolvedAction(self.allocator, self.action, value),
                .err => error.RequestFailed,
                else => null,
            });
        }
    };

    fn requestResolveCodeAction(context: *anyopaque, allocator: Allocator, action: languages.CodeAction, token: CancellationToken, callback: languages.ResolveCodeActionCallback) !?IDisposable {
        const state: *CodeActionState = @ptrCast(@alignCast(context));
        try token.throwIfCancellationRequested();
        if (action.cache_id == null) {
            callback.complete(callback.context, action);
            return null;
        }
        const proxy = state.registration.owner.proxy;
        if (proxy.request_async) |request| {
            var scratch = std.heap.ArenaAllocator.init(state.registration.owner.allocator);
            defer scratch.deinit();
            const pending = try allocator.create(ResolveCodeActionRequest);
            pending.* = .{ .allocator = allocator, .action = action, .callback = callback };
            const args = try codeActionResolveArgs(scratch.allocator(), state.registration.handle, action);
            return try request(proxy.context, "$resolveCodeAction", &args, .{ .context = pending, .callback = ResolveCodeActionRequest.ready });
        }
        callback.complete(callback.context, resolveCodeAction(context, allocator, action, token));
        return null;
    }

    fn provideDocumentFormatting(context: *anyopaque, allocator: Allocator, model: ITextModel, options: languages.FormattingOptions, token: CancellationToken) anyerror![]languages.TextEdit {
        const state: *FormattingState = @ptrCast(@alignCast(context));
        return state.registration.owner.provideFormattingEdits(state.registration, allocator, model, null, null, options, token);
    }

    fn provideRangeFormatting(context: *anyopaque, allocator: Allocator, model: ITextModel, range: Range, options: languages.FormattingOptions, token: CancellationToken) anyerror![]languages.TextEdit {
        const state: *FormattingState = @ptrCast(@alignCast(context));
        return state.registration.owner.provideFormattingEdits(state.registration, allocator, model, range, null, options, token);
    }

    fn provideOnTypeFormatting(context: *anyopaque, allocator: Allocator, model: ITextModel, position: Position, ch: []const u8, options: languages.FormattingOptions, token: CancellationToken) anyerror![]languages.TextEdit {
        const state: *FormattingState = @ptrCast(@alignCast(context));
        return state.registration.owner.provideFormattingEdits(state.registration, allocator, model, null, .{ .position = position, .ch = ch }, options, token);
    }

    const OnTypeContext = struct { position: Position, ch: []const u8 };

    fn provideFormattingEdits(self: *MainThreadLanguageFeatures, registration: *Registration, allocator: Allocator, model: ITextModel, range: ?Range, on_type: ?OnTypeContext, options: languages.FormattingOptions, token: CancellationToken) anyerror![]languages.TextEdit {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const scratch = arena.allocator();
        var args: std.ArrayList(rpc.Arg) = .empty;
        try args.append(scratch, .{ .json = .{ .integer = registration.handle } });
        try args.append(scratch, .{ .json = try std_uri.jsonComponents(scratch, model.uri()) });
        const method = if (on_type != null) "$provideOnTypeFormattingEdits" else if (range != null) "$provideDocumentRangeFormattingEdits" else "$provideDocumentFormattingEdits";
        if (range) |value| try args.append(scratch, .{ .json = try rangeJson(scratch, model, value) });
        if (on_type) |value| {
            try args.append(scratch, .{ .json = try positionJson(scratch, model, value.position) });
            try args.append(scratch, .{ .json = .{ .string = try scratch.dupe(u8, value.ch) } });
        }
        var options_json: std.json.ObjectMap = .empty;
        try options_json.put(scratch, "tabSize", .{ .integer = @intCast(options.tab_size) });
        try options_json.put(scratch, "insertSpaces", .{ .bool = options.insert_spaces });
        try args.append(scratch, .{ .json = .{ .object = options_json } });
        const reply = self.call(scratch, method, args.items, token, timeout_format_ms) catch return &.{};
        if (reply != .array) return &.{};
        var positions = ModelPositionBatch.init(scratch, model);
        defer positions.deinit();
        var result: std.ArrayList(languages.TextEdit) = .empty;
        for (reply.array.items) |item| {
            if (item != .object) continue;
            const object = item.object;
            const range_value = object.get("range") orelse continue;
            const text_value = object.get("text") orelse continue;
            if (text_value != .string) continue;
            try result.append(allocator, .{
                .range = positions.rangeFromJson(range_value) orelse continue,
                .text = try allocator.dupe(u8, text_value.string),
            });
        }
        return result.toOwnedSlice(allocator);
    }

    fn call(self: *MainThreadLanguageFeatures, allocator: Allocator, method: []const u8, args: []const rpc.Arg, token: CancellationToken, timeout_ms: u32) !std.json.Value {
        return self.proxy.request(self.proxy.context, allocator, method, args, token, timeout_ms);
    }
};

fn methodKind(method: []const u8) protocol.MethodKind {
    for (protocol.MainThreadLanguageFeatures.methods) |candidate| {
        if (std.mem.eql(u8, candidate.name, method)) return candidate.kind;
    }
    return .notification;
}

fn shouldCancelCodeLensCommand(request: *const CodeLensCommandRequest, state: *CodeLensState) bool {
    return !request.execution.finished and request.usesProviderContext(@ptrCast(state));
}

fn handleArg(args: []const rpc.Arg) ?u32 {
    if (args.len == 0 or args[0] != .json or args[0].json != .integer) return null;
    if (args[0].json.integer < 0) return null;
    return @intCast(args[0].json.integer);
}

fn jsonArg(args: []const rpc.Arg, index: usize) ?std.json.Value {
    if (index >= args.len or args[index] != .json) return null;
    return args[index].json;
}

fn stringArg(args: []const rpc.Arg, index: usize) []const u8 {
    const value = jsonArg(args, index) orelse return "";
    if (value != .string) return "";
    return value.string;
}

fn boolArg(args: []const rpc.Arg, index: usize) bool {
    const value = jsonArg(args, index) orelse return false;
    return value == .bool and value.bool;
}

fn extensionIdArg(args: []const rpc.Arg, index: usize) []const u8 {
    const value = jsonArg(args, index) orelse return "";
    if (value == .string) return value.string;
    if (value == .object) {
        if (value.object.get("value")) |id| if (id == .string) return id.string;
    }
    return "";
}

fn boolValue(value: ?std.json.Value) bool {
    if (value) |item| return item == .bool and item.bool;
    return false;
}

fn dupString(allocator: Allocator, value: []const u8) ![]const u8 {
    return allocator.dupe(u8, value);
}

fn dupJsonString(allocator: Allocator, value: ?std.json.Value) ![]const u8 {
    if (value) |item| if (item == .string) return allocator.dupe(u8, item.string);
    return allocator.dupe(u8, "");
}

fn optionalJsonString(allocator: Allocator, value: ?std.json.Value) !?[]const u8 {
    if (value) |item| if (item == .string) return try allocator.dupe(u8, item.string);
    return null;
}

fn stringArray(allocator: Allocator, value: ?std.json.Value) ![]const []const u8 {
    const item = value orelse return &.{};
    if (item != .array) return &.{};
    const result = try allocator.alloc([]const u8, item.array.items.len);
    for (item.array.items, 0..) |entry, index| {
        result[index] = if (entry == .string) try allocator.dupe(u8, entry.string) else "";
    }
    return result;
}

fn metadataKinds(value: ?std.json.Value) ?std.json.Value {
    const item = value orelse return null;
    if (item != .object) return null;
    return item.object.get("providedKinds");
}

pub fn positionJson(arena: Allocator, model: ITextModel, position: Position) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "lineNumber", .{ .integer = @intCast(position.lineNumber) });
    try object.put(arena, "column", .{ .integer = @intCast(utf16ColumnForModel(model, position.lineNumber, position.column)) });
    return .{ .object = object };
}

fn rangeJson(arena: Allocator, model: ITextModel, range: Range) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "startLineNumber", .{ .integer = @intCast(range.startLineNumber) });
    try object.put(arena, "startColumn", .{ .integer = @intCast(utf16ColumnForModel(model, range.startLineNumber, range.startColumn)) });
    try object.put(arena, "endLineNumber", .{ .integer = @intCast(range.endLineNumber) });
    try object.put(arena, "endColumn", .{ .integer = @intCast(utf16ColumnForModel(model, range.endLineNumber, range.endColumn)) });
    return .{ .object = object };
}

fn locationRangeJson(arena: Allocator, range: Range) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(arena, "startLineNumber", .{ .integer = @intCast(range.startLineNumber) });
    try object.put(arena, "startColumn", .{ .integer = @intCast(range.startColumn) });
    try object.put(arena, "endLineNumber", .{ .integer = @intCast(range.endLineNumber) });
    try object.put(arena, "endColumn", .{ .integer = @intCast(range.endColumn) });
    return .{ .object = object };
}

fn rawRangeFromJson(value: std.json.Value) ?Range {
    if (value != .object) return null;
    const object = value.object;
    return Range.init(intField(object, "startLineNumber") orelse return null, intField(object, "startColumn") orelse return null, intField(object, "endLineNumber") orelse return null, intField(object, "endColumn") orelse return null);
}

pub fn rangeFromJson(model: ITextModel, value: std.json.Value) ?Range {
    if (value != .object) return null;
    const object = value.object;
    const start_line = intField(object, "startLineNumber") orelse return null;
    const start_column = intField(object, "startColumn") orelse return null;
    const end_line = intField(object, "endLineNumber") orelse return null;
    const end_column = intField(object, "endColumn") orelse return null;
    return Range.init(
        start_line,
        columnForModel(model, start_line, start_column),
        end_line,
        columnForModel(model, end_line, end_column),
    );
}

/// Batch UTF-16 -> UTF-8 position converter for one extension RPC reply.
/// Pure-ASCII models convert in O(1) without fetching line content; models
/// with non-ASCII bytes cache one `LineIndex` per referenced line number.
const ModelPositionBatch = struct {
    allocator: Allocator,
    model: ITextModel,
    line_count: usize,
    is_basic_ascii: bool,
    indices: std.AutoHashMap(usize, position_converter.LineIndex),

    fn init(allocator: Allocator, model: ITextModel) ModelPositionBatch {
        return .{
            .allocator = allocator,
            .model = model,
            .line_count = model.getLineCount(),
            .is_basic_ascii = !model.mightContainNonBasicASCII(),
            .indices = std.AutoHashMap(usize, position_converter.LineIndex).init(allocator),
        };
    }

    fn deinit(self: *ModelPositionBatch) void {
        var it = self.indices.valueIterator();
        while (it.next()) |index| index.deinit(self.allocator);
        self.indices.deinit();
    }

    fn column(self: *ModelPositionBatch, line_number: usize, offset: usize) usize {
        if (line_number < 1 or line_number > self.line_count) return offset;
        if (offset <= 1) return 1;
        if (self.is_basic_ascii) return @min(self.model.getLineMaxColumn(line_number), offset);
        if (self.indices.get(line_number)) |index| return index.columnFromOneBased(offset);
        var line = self.model.getLineContent(line_number) catch return offset;
        defer line.deinit();
        const index = position_converter.LineIndex.init(self.allocator, line.items) catch {
            return position_converter.columnForUtf16Offset(line.items, offset);
        };
        self.indices.put(line_number, index) catch {
            var tmp = index;
            const col = tmp.columnFromOneBased(offset);
            tmp.deinit(self.allocator);
            return col;
        };
        return index.columnFromOneBased(offset);
    }

    fn rangeFromJson(self: *ModelPositionBatch, value: std.json.Value) ?Range {
        if (value != .object) return null;
        const object = value.object;
        const start_line = intField(object, "startLineNumber") orelse return null;
        const start_column = intField(object, "startColumn") orelse return null;
        const end_line = intField(object, "endLineNumber") orelse return null;
        const end_column = intField(object, "endColumn") orelse return null;
        return Range.init(
            start_line,
            self.column(start_line, start_column),
            end_line,
            self.column(end_line, end_column),
        );
    }
};

fn utf16ColumnForModel(model: ITextModel, line_number: usize, column: usize) usize {
    if (line_number < 1 or line_number > model.getLineCount()) return column;
    if (column <= 1) return 1;
    if (!model.mightContainNonBasicASCII()) return @min(model.getLineMaxColumn(line_number), column);
    var line = model.getLineContent(line_number) catch return column;
    defer line.deinit();
    return position_converter.utf16OffsetForColumn(line.items, column);
}

fn columnForModel(model: ITextModel, line_number: usize, offset: usize) usize {
    if (line_number < 1 or line_number > model.getLineCount()) return offset;
    if (offset <= 1) return 1;
    if (!model.mightContainNonBasicASCII()) return @min(model.getLineMaxColumn(line_number), offset);
    var line = model.getLineContent(line_number) catch return offset;
    defer line.deinit();
    return position_converter.columnForUtf16Offset(line.items, offset);
}

fn utf16RangeToUtf8(model: ITextModel, range: Range) Range {
    return Range.init(
        range.startLineNumber,
        columnForModel(model, range.startLineNumber, range.startColumn),
        range.endLineNumber,
        columnForModel(model, range.endLineNumber, range.endColumn),
    );
}

fn intField(object: std.json.ObjectMap, name: []const u8) ?usize {
    const value = object.get(name) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return @intCast(value.integer);
}

fn resourceKeyFromComponentsJson(allocator: Allocator, value: std.json.Value) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const components = try std_uri.componentsFromJson(value, arena.allocator());
    return try std_uri.resourceKeyFromComponents(allocator, components);
}

fn optionalBool(value: ?std.json.Value) ?bool {
    const item = value orelse return null;
    return if (item == .bool) item.bool else null;
}

fn appendHoverContents(result: *std.ArrayList(languages.IMarkdownString), allocator: Allocator, value: std.json.Value) !void {
    switch (value) {
        .string => |text| try result.append(allocator, .{ .value = try allocator.dupe(u8, text) }),
        .object => |object| {
            if (object.get("value")) |content| {
                if (content == .string) try result.append(allocator, .{
                    .value = try allocator.dupe(u8, content.string),
                    .is_trusted = optionalBool(object.get("isTrusted")),
                    .support_theme_icons = optionalBool(object.get("supportThemeIcons")),
                    .support_html = optionalBool(object.get("supportHtml")),
                });
            }
        },
        .array => |array| {
            for (array.items) |item| try appendHoverContents(result, allocator, item);
        },
        else => {},
    }
}

fn parseCompletionItem(allocator: Allocator, object: std.json.ObjectMap, default_range: ?std.json.Value, positions: *ModelPositionBatch, extension_id: ?[]const u8) !completion.CompletionItem {
    const label_value = object.get("a") orelse std.json.Value{ .string = "" };
    var label: []const u8 = "";
    var detail: ?[]const u8 = null;
    var description: ?[]const u8 = null;
    if (label_value == .string) {
        label = try allocator.dupe(u8, label_value.string);
    } else if (label_value == .object) {
        label = try dupJsonString(allocator, label_value.object.get("label"));
        detail = try optionalJsonString(allocator, label_value.object.get("detail"));
        description = try optionalJsonString(allocator, label_value.object.get("description"));
    }
    const insert_text = if (object.get("h")) |value| if (value == .string) try allocator.dupe(u8, value.string) else label else label;
    const kind_value = object.get("b");
    const parsed_kind: ?completion.CompletionItemKind = if (kind_value) |value| if (value == .integer) if (std.math.cast(u32, value.integer)) |raw| std.enums.fromInt(completion.CompletionItemKind, raw) else null else null else null;
    const kind: completion.CompletionItemKind = parsed_kind orelse .Property;

    var additional: std.ArrayList(completion.TextEdit) = .empty;
    if (object.get("l")) |value| {
        if (value == .array) {
            for (value.array.items) |edit| {
                if (edit != .object) continue;
                const range_value = edit.object.get("range") orelse continue;
                const text_value = edit.object.get("text") orelse continue;
                if (text_value != .string) continue;
                try additional.append(allocator, .{
                    .range = positions.rangeFromJson(range_value) orelse continue,
                    .new_text = try allocator.dupe(u8, text_value.string),
                });
            }
        }
    }

    var commit: std.ArrayList([]const u8) = .empty;
    if (object.get("k")) |value| {
        if (value == .string) {
            // Upstream uses Array.from(commitCharacters), which splits the
            // joined string into Unicode code points, not UTF-8 bytes.
            var offset: usize = 0;
            while (offset < value.string.len) {
                const length = std.unicode.utf8ByteSequenceLength(value.string[offset]) catch 1;
                const end = @min(offset + length, value.string.len);
                try commit.append(allocator, try allocator.dupe(u8, value.string[offset..end]));
                offset = end;
            }
        }
    }

    var tags: u32 = 0;
    if (object.get("m")) |value| {
        if (value == .array) {
            for (value.array.items) |tag| {
                if (tag == .integer and tag.integer >= 0 and tag.integer < 32) {
                    tags |= @as(u32, 1) << @intCast(tag.integer);
                }
            }
        }
    }

    const edit = object.get("j") orelse default_range;
    const range = if (edit) |value| completionRange(value, positions, "replace") else null;
    const insert_range = if (edit) |value| completionRange(value, positions, "insert") else null;
    const command = try parseCompletionCommand(allocator, object);
    return .{
        .label = label,
        .extension_id = extension_id,
        .structured_label = label_value == .object,
        .cache_id = if (object.get("x")) |id| MainThreadLanguageFeatures.parseChainedCacheId(id) else null,
        .label_detail = detail,
        .label_description = description,
        .kind = kind,
        .detail = try optionalJsonString(allocator, object.get("c")),
        .documentation = try documentationText(allocator, object.get("d")),
        .documentation_is_markdown = if (object.get("d")) |d| d == .object else false,
        .deprecated = tags & (1 << @backingInt(completion.CompletionItemTag.Deprecated)) != 0,
        .sort_text = try optionalJsonString(allocator, object.get("e")),
        .filter_text = try optionalJsonString(allocator, object.get("f")),
        .insert_text = insert_text,
        .insert_text_rules = if (object.get("i")) |value| if (value == .integer) std.math.cast(u32, value.integer) orelse 0 else 0 else 0,
        .range = range orelse insert_range,
        .insert_range = insert_range,
        .additional_text_edits = try additional.toOwnedSlice(allocator),
        .commit_characters = try commit.toOwnedSlice(allocator),
        .preselect = boolValue(object.get("g")),
        .tags = tags,
        .command = command,
    };
}

/// Decodes the split command fields of `ISuggestDataDto` the same way as
/// upstream `MainThreadLanguageFeatures._inflateSuggestDto`.
fn parseCompletionCommand(allocator: Allocator, object: std.json.ObjectMap) !?completion.CompletionCommand {
    const id_value = object.get("o") orelse return null;
    if (id_value != .string or id_value.string.len == 0) return null;
    const ident_value = object.get("n");
    const ident: ?[]const u8 = if (ident_value) |value|
        if (value == .string and value.string.len > 0) try allocator.dupe(u8, value.string) else null
    else
        null;
    const arguments: ?std.json.Value = if (ident) |value| blk: {
        var args = std.json.Array.init(allocator);
        try args.append(.{ .string = value });
        break :blk .{ .array = args };
    } else if (object.get("p")) |args|
        try rpc.cloneJsonValue(allocator, args)
    else
        null;
    return .{
        .id = try allocator.dupe(u8, id_value.string),
        .arguments = arguments,
    };
}

fn documentationText(allocator: Allocator, value: ?std.json.Value) !?[]const u8 {
    if (value) |item| {
        if (item == .string) return try allocator.dupe(u8, item.string);
        if (item == .object) {
            if (item.object.get("value")) |content| if (content == .string) return try allocator.dupe(u8, content.string);
        }
    }
    return null;
}

fn completionRange(value: std.json.Value, positions: *ModelPositionBatch, part: []const u8) ?Range {
    if (value != .object) return null;
    if (value.object.get(part)) |range| return positions.rangeFromJson(range);
    return positions.rangeFromJson(value);
}

fn parseDocumentSymbol(allocator: Allocator, object: std.json.ObjectMap, positions: *ModelPositionBatch) !languages.DocumentSymbol {
    var children: std.ArrayList(languages.DocumentSymbol) = .empty;
    if (object.get("children")) |value| {
        if (value == .array) {
            for (value.array.items) |child| {
                if (child == .object) try children.append(allocator, try parseDocumentSymbol(allocator, child.object, positions));
            }
        }
    }
    var tags: std.ArrayList(u32) = .empty;
    if (object.get("tags")) |value| {
        if (value == .array) {
            for (value.array.items) |tag| if (tag == .integer) if (std.math.cast(u32, tag.integer)) |raw| try tags.append(allocator, raw);
        }
    }
    return .{
        .name = try dupJsonString(allocator, object.get("name")),
        .detail = try dupJsonString(allocator, object.get("detail")),
        .kind = if (object.get("kind")) |value| if (value == .integer) std.math.cast(u32, value.integer) orelse 0 else 0 else 0,
        .tags = try tags.toOwnedSlice(allocator),
        .container_name = try optionalJsonString(allocator, object.get("containerName")),
        .range = if (object.get("range")) |value| positions.rangeFromJson(value) orelse Range.init(1, 1, 1, 1) else Range.init(1, 1, 1, 1),
        .selection_range = if (object.get("selectionRange")) |value| positions.rangeFromJson(value) orelse Range.init(1, 1, 1, 1) else Range.init(1, 1, 1, 1),
        .children = try children.toOwnedSlice(allocator),
    };
}

const WorkspaceSymbolState = struct {
    registration: *Registration,
    last_result_id: ?i64 = null,

    fn releaseLastResult(self: *WorkspaceSymbolState) void {
        if (self.last_result_id) |id| {
            const proxy = self.registration.owner.proxy;
            proxy.notify(proxy.context, "$releaseWorkspaceSymbols", &.{
                .{ .json = .{ .integer = self.registration.handle } },
                .{ .json = .{ .integer = id } },
            }) catch {};
            self.last_result_id = null;
        }
    }

    const Request = struct {
        state: *WorkspaceSymbolState,
        allocator: Allocator,
        callback: workspace_symbols.WorkspaceSymbolsCallback,

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *Request = @ptrCast(@alignCast(context));
            const result = switch (reply) {
                .json => |value| self.parse(value),
                .err => error.RequestFailed,
                else => @as([]const workspace_symbols.IWorkspaceSymbol, &.{}),
            };
            self.callback.complete(self.callback.context, result);
        }

        fn parse(self: *Request, value: std.json.Value) ![]const workspace_symbols.IWorkspaceSymbol {
            if (value != .object) return error.InvalidResult;
            self.state.releaseLastResult();
            if (value.object.get("cacheId")) |id| if (id == .integer) {
                self.state.last_result_id = id.integer;
            };
            const symbols = value.object.get("symbols") orelse return &.{};
            if (symbols != .array) return error.InvalidResult;
            var output: std.ArrayList(workspace_symbols.IWorkspaceSymbol) = .empty;
            for (symbols.array.items) |symbol| {
                const parsed = try parseWorkspaceSymbol(self.allocator, symbol) orelse continue;
                try output.append(self.allocator, parsed);
            }
            return output.items;
        }
    };

    fn provide(context: *anyopaque, allocator: Allocator, query: []const u8, callback: workspace_symbols.WorkspaceSymbolsCallback) !IDisposable {
        const self: *WorkspaceSymbolState = @ptrCast(@alignCast(context));
        const proxy = self.registration.owner.proxy;
        const pending = try allocator.create(Request);
        pending.* = .{ .state = self, .allocator = allocator, .callback = callback };
        const args: []const rpc.Arg = &.{ .{ .json = .{ .integer = self.registration.handle } }, .{ .json = .{ .string = query } } };
        if (proxy.request_async) |request| return request(proxy.context, "$provideWorkspaceSymbols", args, .{ .context = pending, .callback = Request.ready });
        const value = try proxy.request(proxy.context, allocator, "$provideWorkspaceSymbols", args, null, timeout_default_ms);
        callback.complete(callback.context, pending.parse(value));
        return IDisposable.none;
    }

    const ResolveRequest = struct {
        allocator: Allocator,
        callback: workspace_symbols.ResolveWorkspaceSymbolCallback,

        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *ResolveRequest = @ptrCast(@alignCast(context));
            const result = switch (reply) {
                .json => |value| parseWorkspaceSymbol(self.allocator, value),
                .err => error.RequestFailed,
                else => @as(?workspace_symbols.IWorkspaceSymbol, null),
            };
            self.callback.complete(self.callback.context, result);
        }
    };

    fn resolve(context: *anyopaque, allocator: Allocator, symbol: workspace_symbols.IWorkspaceSymbol, callback: workspace_symbols.ResolveWorkspaceSymbolCallback) !IDisposable {
        const self: *WorkspaceSymbolState = @ptrCast(@alignCast(context));
        const proxy = self.registration.owner.proxy;
        const pending = try allocator.create(ResolveRequest);
        pending.* = .{ .allocator = allocator, .callback = callback };
        var location: std.json.ObjectMap = .empty;
        try location.put(allocator, "uri", try std_uri.jsonComponents(allocator, try std.Uri.parse(symbol.resource)));
        if (symbol.range) |range| {
            var object: std.json.ObjectMap = .empty;
            try object.put(allocator, "startLineNumber", .{ .integer = @intCast(range.startLineNumber) });
            try object.put(allocator, "startColumn", .{ .integer = @intCast(range.startColumn) });
            try object.put(allocator, "endLineNumber", .{ .integer = @intCast(range.endLineNumber) });
            try object.put(allocator, "endColumn", .{ .integer = @intCast(range.endColumn) });
            try location.put(allocator, "range", .{ .object = object });
        }
        var dto: std.json.ObjectMap = .empty;
        try dto.put(allocator, "name", .{ .string = symbol.name });
        try dto.put(allocator, "kind", .{ .integer = symbol.kind });
        try dto.put(allocator, "containerName", .{ .string = symbol.container_name });
        try dto.put(allocator, "location", .{ .object = location });
        if (symbol.cache_id) |cache_id| {
            var array = std.json.Array.init(allocator);
            for (cache_id) |id| try array.append(.{ .integer = id });
            try dto.put(allocator, "cacheId", .{ .array = array });
        }
        const args: []const rpc.Arg = &.{ .{ .json = .{ .integer = self.registration.handle } }, .{ .json = .{ .object = dto } } };
        if (proxy.request_async) |request| return request(proxy.context, "$resolveWorkspaceSymbol", args, .{ .context = pending, .callback = ResolveRequest.ready });
        const value = try proxy.request(proxy.context, allocator, "$resolveWorkspaceSymbol", args, null, timeout_default_ms);
        callback.complete(callback.context, parseWorkspaceSymbol(allocator, value));
        return IDisposable.none;
    }
};

fn parseWorkspaceSymbol(allocator: Allocator, value: std.json.Value) !?workspace_symbols.IWorkspaceSymbol {
    if (value != .object) return null;
    const object = value.object;
    const name = object.get("name") orelse return null;
    const kind = object.get("kind") orelse return null;
    const location = object.get("location") orelse return null;
    if (name != .string or name.string.len == 0 or kind != .integer or location != .object) return null;
    const resource = location.object.get("uri") orelse return null;
    var symbol: workspace_symbols.IWorkspaceSymbol = .{
        .name = try allocator.dupe(u8, name.string),
        .kind = kind.integer,
        .container_name = try dupJsonString(allocator, object.get("containerName")),
        .resource = try std_uri.encodedResourceFromJson(allocator, resource),
    };
    if (location.object.get("range")) |range| if (range == .object) {
        symbol.range = .init(
            intField(range.object, "startLineNumber") orelse return null,
            intField(range.object, "startColumn") orelse return null,
            intField(range.object, "endLineNumber") orelse return null,
            intField(range.object, "endColumn") orelse return null,
        );
    };
    if (object.get("cacheId")) |id| if (id == .array and id.array.items.len == 2 and id.array.items[0] == .integer and id.array.items[1] == .integer) {
        symbol.cache_id = .{ id.array.items[0].integer, id.array.items[1].integer };
    };
    return symbol;
}

const FoldingState = struct {
    registration: *Registration,
    changed: @import("../../../base/common/event.zig").Emitter(void),
    event_handle: ?u32 = null,

    fn args(self: *FoldingState, a: Allocator, model: ITextModel) ![3]rpc.Arg {
        return .{
            .{ .json = .{ .integer = self.registration.handle } },
            .{ .json = try std_uri.jsonComponents(a, model.uri()) },
            .{ .json = .{ .object = .empty } },
        };
    }

    fn parse(a: Allocator, value: std.json.Value) !?[]const languages.FoldingRange {
        if (value == .null) return null;
        if (value != .array) return error.InvalidResult;
        var result: std.ArrayList(languages.FoldingRange) = .empty;
        for (value.array.items) |item| {
            if (item != .object) continue;
            const start = intField(item.object, "start") orelse continue;
            const end = intField(item.object, "end") orelse continue;
            var kind: ?languages.FoldingRangeKind = null;
            if (item.object.get("kind")) |k| {
                const val = if (k == .object) k.object.get("value") orelse .null else k;
                if (val == .string) kind = std.meta.stringToEnum(languages.FoldingRangeKind, val.string);
            }
            try result.append(a, .{ .start = start, .end = end, .kind = kind });
        }
        return result.items;
    }

    fn provide(context: *anyopaque, a: Allocator, model: ITextModel, token: CancellationToken) !?[]const languages.FoldingRange {
        const self: *FoldingState = @ptrCast(@alignCast(context));
        const arguments = try self.args(a, model);
        const reply = try self.registration.owner.call(a, "$provideFoldingRanges", &arguments, token, timeout_default_ms);
        return parse(a, reply);
    }

    const Pending = struct {
        allocator: Allocator,
        callback: languages.FoldingRangesCallback,
        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *Pending = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parse(self.allocator, value),
                .err => error.RequestFailed,
                else => @as(?[]const languages.FoldingRange, null),
            });
        }
    };

    fn request(context: *anyopaque, a: Allocator, model: ITextModel, callback: languages.FoldingRangesCallback) !IDisposable {
        const self: *FoldingState = @ptrCast(@alignCast(context));
        const proxy = self.registration.owner.proxy;
        const send = proxy.request_async orelse return error.RequestFailed;
        const pending = try a.create(Pending);
        pending.* = .{ .allocator = a, .callback = callback };
        const arguments = try self.args(a, model);
        return send(proxy.context, "$provideFoldingRanges", &arguments, .{ .context = pending, .callback = Pending.ready });
    }
};

fn signatureCharacters(a: Allocator, value: ?std.json.Value) ![]const []const u8 {
    const array = value orelse return &.{};
    if (array != .array) return &.{};
    var chars: std.ArrayList([]const u8) = .empty;
    for (array.array.items) |item| if (item == .string) {
        try chars.append(a, try a.dupe(u8, item.string));
    };
    return chars.items;
}

const InlayState = struct {
    registration: *Registration,
    changed: @import("../../../base/common/event.zig").Emitter(void),
    event_handle: ?u32 = null,
    fn parsePart(a: Allocator, value: std.json.Value) !?languages.InlayHintLabelPart {
        if (value == .string) return .{ .label = try a.dupe(u8, value.string) };
        if (value != .object) return null;
        const label = try optionalJsonString(a, value.object.get("label")) orelse return null;
        var part: languages.InlayHintLabelPart = .{ .label = label, .tooltip = try SignatureHelpState.documentation(a, value.object.get("tooltip")), .command = try MainThreadLanguageFeatures.parseActionCommand(a, value.object.get("command")) };
        if (value.object.get("location")) |location| if (location == .object) {
            const resource = location.object.get("uri") orelse return part;
            const range = location.object.get("range") orelse return part;
            if (range == .object) part.location = .{
                .uri = try std_uri.encodedResourceFromJson(a, resource),
                .range = .init(intField(range.object, "startLineNumber") orelse return part, intField(range.object, "startColumn") orelse return part, intField(range.object, "endLineNumber") orelse return part, intField(range.object, "endColumn") orelse return part),
            };
        };
        return part;
    }
    fn parseHint(a: Allocator, positions: *ModelPositionBatch, value: std.json.Value) !?languages.InlayHint {
        if (value != .object) return null;
        const pos = value.object.get("position") orelse return null;
        if (pos != .object) return null;
        const line = intField(pos.object, "lineNumber") orelse return null;
        if (line == 0 or line > positions.line_count) return null;
        const column = intField(pos.object, "column") orelse return null;
        const label = value.object.get("label") orelse return null;
        var parts: std.ArrayList(languages.InlayHintLabelPart) = .empty;
        if (label == .array) {
            for (label.array.items) |item| if (try parsePart(a, item)) |part| try parts.append(a, part);
        } else if (try parsePart(a, label)) |part| try parts.append(a, part);
        if (parts.items.len == 0) return null;
        var edits: std.ArrayList(languages.TextEdit) = .empty;
        if (value.object.get("textEdits")) |text_edits| if (text_edits == .array) {
            for (text_edits.array.items) |item| {
                if (item != .object) continue;
                const range = positions.rangeFromJson(item.object.get("range") orelse continue) orelse continue;
                try edits.append(a, .{ .range = range, .text = try dupJsonString(a, item.object.get("text")) });
            }
        };
        var hint: languages.InlayHint = .{
            .position = Position.init(line, positions.column(line, column)),
            .label = parts.items,
            .kind = if (intField(value.object, "kind")) |kind| switch (kind) {
                1 => .Type,
                2 => .Parameter,
                else => null,
            } else null,
            .tooltip = try SignatureHelpState.documentation(a, value.object.get("tooltip")),
            .padding_left = if (value.object.get("paddingLeft")) |p| p == .bool and p.bool else false,
            .padding_right = if (value.object.get("paddingRight")) |p| p == .bool and p.bool else false,
            .text_edits = edits.items,
        };
        if (value.object.get("cacheId")) |cache| if (cache == .array and cache.array.items.len == 2) {
            const ids = cache.array.items;
            if (ids[0] == .integer and ids[1] == .integer) hint.cache_id = .{ std.math.cast(u32, ids[0].integer) orelse return hint, std.math.cast(u32, ids[1].integer) orelse return hint };
        };
        return hint;
    }
    fn parseList(cache_allocator: Allocator, liveness: *MainThreadLanguageFeatures.CompletionCacheLiveness, a: Allocator, model: ITextModel, proxy: HostProxy, handle: u32, value: std.json.Value) !?languages.InlayHintList {
        if (value != .object) return null;
        var release: IDisposable = .none;
        if (value.object.get("cacheId")) |id| if (id == .integer) {
            release = try MainThreadLanguageFeatures.CachedResultRelease.create(cache_allocator, liveness, proxy, "$releaseInlayHints", handle, id.integer);
        };
        errdefer release.dispose();
        const hints = value.object.get("hints") orelse return error.InvalidResult;
        if (hints != .array) return error.InvalidResult;
        var positions = ModelPositionBatch.init(a, model);
        defer positions.deinit();
        var result: std.ArrayList(languages.InlayHint) = .empty;
        for (hints.array.items) |item| if (try parseHint(a, &positions, item)) |hint| try result.append(a, hint);
        return .{ .hints = result.items, .release = release };
    }
    const ListPending = struct {
        cache_allocator: Allocator,
        liveness: *MainThreadLanguageFeatures.CompletionCacheLiveness,
        allocator: Allocator,
        model: ITextModel,
        proxy: HostProxy,
        handle: u32,
        callback: languages.InlayHintsCallback,
        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *ListPending = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parseList(self.cache_allocator, self.liveness, self.allocator, self.model, self.proxy, self.handle, value),
                .err => error.RequestFailed,
                else => @as(?languages.InlayHintList, null),
            });
        }
    };
    const ResolvePending = struct {
        allocator: Allocator,
        model: ITextModel,
        hint: languages.InlayHint,
        callback: languages.ResolveInlayHintCallback,
        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *ResolvePending = @ptrCast(@alignCast(context));
            if (reply == .err) return self.callback.complete(self.callback.context, error.RequestFailed);
            var hint = self.hint;
            if (reply == .json) {
                var positions = ModelPositionBatch.init(self.allocator, self.model);
                defer positions.deinit();
                const resolved = parseHint(self.allocator, &positions, reply.json) catch |err| return self.callback.complete(self.callback.context, err);
                if (resolved) |value| {
                    hint.label = value.label;
                    hint.tooltip = value.tooltip orelse hint.tooltip;
                    if (value.text_edits.len > 0) hint.text_edits = value.text_edits;
                }
            }
            self.callback.complete(self.callback.context, hint);
        }
    };
    fn request(context: *anyopaque, a: Allocator, model: ITextModel, range: Range, callback: languages.InlayHintsCallback) !IDisposable {
        const self: *InlayState = @ptrCast(@alignCast(context));
        const owner = self.registration.owner;
        const proxy = owner.proxy;
        const send = proxy.request_async orelse return error.RequestFailed;
        const pending = try a.create(ListPending);
        pending.* = .{ .cache_allocator = owner.allocator, .liveness = owner.completion_cache_liveness, .allocator = a, .model = model, .proxy = proxy, .handle = self.registration.handle, .callback = callback };
        var scratch = std.heap.ArenaAllocator.init(owner.allocator);
        defer scratch.deinit();
        const s = scratch.allocator();
        return send(proxy.context, "$provideInlayHints", &.{ .{ .json = .{ .integer = self.registration.handle } }, .{ .json = try std_uri.jsonComponents(s, model.uri()) }, .{ .json = try rangeJson(s, model, range) } }, .{ .context = pending, .callback = ListPending.ready });
    }
    fn resolve(context: *anyopaque, a: Allocator, model: ITextModel, hint: languages.InlayHint, callback: languages.ResolveInlayHintCallback) !IDisposable {
        const self: *InlayState = @ptrCast(@alignCast(context));
        const cache = hint.cache_id orelse {
            callback.complete(callback.context, hint);
            return .none;
        };
        const proxy = self.registration.owner.proxy;
        const send = proxy.request_async orelse return error.RequestFailed;
        const pending = try a.create(ResolvePending);
        pending.* = .{ .allocator = a, .model = model, .hint = hint, .callback = callback };
        var id = std.json.Array.init(a);
        try id.append(.{ .integer = cache[0] });
        try id.append(.{ .integer = cache[1] });
        return send(proxy.context, "$resolveInlayHint", &.{ .{ .json = .{ .integer = self.registration.handle } }, .{ .json = .{ .array = id } } }, .{ .context = pending, .callback = ResolvePending.ready });
    }
};

const SemanticState = struct {
    registration: *Registration,
    changed: @import("../../../base/common/event.zig").Emitter(void),
    event_handle: ?u32 = null,
    const Pending = struct {
        allocator: Allocator,
        callback: languages.SemanticTokensCallback,
        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *Pending = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .buffer => |bytes| decode(self.allocator, bytes),
                .err => error.RequestFailed,
                else => @as(?languages.SemanticTokensResult, null),
            });
        }
        fn decode(a: Allocator, bytes: []const u8) !?languages.SemanticTokensResult {
            return try @import("../../../editor/common/services/semanticTokensDto.zig").decodeSemanticTokensDto(a, bytes);
        }
    };
    fn requestFull(context: *anyopaque, a: Allocator, model: ITextModel, previous: ?u32, callback: languages.SemanticTokensCallback) !IDisposable {
        const self: *SemanticState = @ptrCast(@alignCast(context));
        const proxy = self.registration.owner.proxy;
        const send = proxy.request_async orelse return error.RequestFailed;
        const pending = try a.create(Pending);
        pending.* = .{ .allocator = a, .callback = callback };
        return send(proxy.context, "$provideDocumentSemanticTokens", &.{ .{ .json = .{ .integer = self.registration.handle } }, .{ .json = try std_uri.jsonComponents(a, model.uri()) }, .{ .json = .{ .integer = previous orelse 0 } } }, .{ .context = pending, .callback = Pending.ready });
    }
    fn requestRange(context: *anyopaque, a: Allocator, model: ITextModel, range: Range, callback: languages.SemanticTokensCallback) !IDisposable {
        const self: *SemanticState = @ptrCast(@alignCast(context));
        const proxy = self.registration.owner.proxy;
        const send = proxy.request_async orelse return error.RequestFailed;
        const pending = try a.create(Pending);
        pending.* = .{ .allocator = a, .callback = callback };
        return send(proxy.context, "$provideDocumentRangeSemanticTokens", &.{ .{ .json = .{ .integer = self.registration.handle } }, .{ .json = try std_uri.jsonComponents(a, model.uri()) }, .{ .json = try rangeJson(a, model, range) } }, .{ .context = pending, .callback = Pending.ready });
    }
    fn release(context: *anyopaque, id: u32) void {
        const self: *SemanticState = @ptrCast(@alignCast(context));
        const proxy = self.registration.owner.proxy;
        proxy.notify(proxy.context, "$releaseDocumentSemanticTokens", &.{ .{ .json = .{ .integer = self.registration.handle } }, .{ .json = .{ .integer = id } } }) catch {};
    }
};

const RenameState = struct {
    fn args(a: Allocator, registration: *Registration, model: ITextModel, position: Position) ![3]rpc.Arg {
        return .{
            .{ .json = .{ .integer = registration.handle } },
            .{ .json = try std_uri.jsonComponents(a, model.uri()) },
            .{ .json = try positionJson(a, model, position) },
        };
    }

    fn parseLocation(a: Allocator, model: ITextModel, value: std.json.Value) !?languages.RenameLocation {
        if (value != .object) return null;
        if (try optionalJsonString(a, value.object.get("rejectReason"))) |reason| return .{ .reject_reason = reason };
        const range = rangeFromJson(model, value.object.get("range") orelse return null) orelse return null;
        const label = try optionalJsonString(a, value.object.get("text")) orelse return null;
        return .{ .range = range, .text = label };
    }

    fn parseEdit(a: Allocator, value: std.json.Value) !?languages.RenameEdit {
        if (value != .object) return null;
        if (try optionalJsonString(a, value.object.get("rejectReason"))) |reason| return .{ .reject_reason = reason };
        const edit = try @import("mainThreadBulkEdits.zig").reviveWorkspaceEditDto(a, value) orelse return null;
        return .{ .edit = edit };
    }

    fn resolve(context: *anyopaque, a: Allocator, model: ITextModel, position: Position, token: CancellationToken) !?languages.RenameLocation {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const arguments = try args(a, registration, model, position);
        return parseLocation(a, model, try registration.owner.call(a, "$resolveRenameLocation", &arguments, token, timeout_default_ms));
    }

    fn provide(context: *anyopaque, a: Allocator, model: ITextModel, position: Position, new_name: []const u8, token: CancellationToken) !?languages.RenameEdit {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const arguments = (try args(a, registration, model, position)) ++ [_]rpc.Arg{.{ .json = .{ .string = new_name } }};
        return parseEdit(a, try registration.owner.call(a, "$provideRenameEdits", &arguments, token, timeout_default_ms));
    }

    const LocationPending = struct {
        allocator: Allocator,
        model: ITextModel,
        callback: languages.RenameLocationCallback,
        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *LocationPending = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parseLocation(self.allocator, self.model, value),
                .err => error.RequestFailed,
                else => @as(?languages.RenameLocation, null),
            });
        }
    };
    const EditPending = struct {
        allocator: Allocator,
        callback: languages.RenameEditCallback,
        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *EditPending = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parseEdit(self.allocator, value),
                .err => error.RequestFailed,
                else => @as(?languages.RenameEdit, null),
            });
        }
    };

    fn requestLocation(context: *anyopaque, a: Allocator, model: ITextModel, position: Position, callback: languages.RenameLocationCallback) !IDisposable {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const proxy = registration.owner.proxy;
        const send = proxy.request_async orelse return error.RequestFailed;
        const pending = try a.create(LocationPending);
        pending.* = .{ .allocator = a, .model = model, .callback = callback };
        const arguments = try args(a, registration, model, position);
        return send(proxy.context, "$resolveRenameLocation", &arguments, .{ .context = pending, .callback = LocationPending.ready });
    }

    fn requestEdits(context: *anyopaque, a: Allocator, model: ITextModel, position: Position, new_name: []const u8, callback: languages.RenameEditCallback) !IDisposable {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const proxy = registration.owner.proxy;
        const send = proxy.request_async orelse return error.RequestFailed;
        const pending = try a.create(EditPending);
        pending.* = .{ .allocator = a, .callback = callback };
        const arguments = (try args(a, registration, model, position)) ++ [_]rpc.Arg{.{ .json = .{ .string = new_name } }};
        return send(proxy.context, "$provideRenameEdits", &arguments, .{ .context = pending, .callback = EditPending.ready });
    }
};

const SignatureHelpState = struct {
    fn args(a: Allocator, registration: *Registration, model: ITextModel, position: Position, context: languages.SignatureHelpContext) ![4]rpc.Arg {
        var dto: std.json.ObjectMap = .empty;
        try dto.put(a, "triggerKind", .{ .integer = @backingInt(context.trigger_kind) });
        try dto.put(a, "isRetrigger", .{ .bool = context.is_retrigger });
        if (context.trigger_character) |char| try dto.put(a, "triggerCharacter", .{ .string = char });
        if (context.active_signature_help) |active| if (active.dto) |raw| {
            var copied = try rpc.cloneJsonValue(a, raw);
            if (copied == .object) {
                try copied.object.put(a, "activeSignature", .{ .integer = @intCast(active.active_signature) });
                try copied.object.put(a, "activeParameter", .{ .integer = @intCast(active.active_parameter) });
                try dto.put(a, "activeSignatureHelp", copied);
            }
        };
        return .{
            .{ .json = .{ .integer = registration.handle } },
            .{ .json = try std_uri.jsonComponents(a, model.uri()) },
            .{ .json = try positionJson(a, model, position) },
            .{ .json = .{ .object = dto } },
        };
    }

    fn documentation(a: Allocator, optional: ?std.json.Value) !?[]const u8 {
        const value = optional orelse return null;
        if (value == .string) return try a.dupe(u8, value.string);
        if (value == .object) return optionalJsonString(a, value.object.get("value"));
        return null;
    }

    fn parse(cache_allocator: Allocator, liveness: *MainThreadLanguageFeatures.CompletionCacheLiveness, a: Allocator, proxy: HostProxy, handle: u32, value: std.json.Value) !?languages.SignatureHelpResult {
        if (value != .object) return null;
        var release: IDisposable = .none;
        if (value.object.get("id")) |id| if (id == .integer) {
            release = try MainThreadLanguageFeatures.CachedResultRelease.create(cache_allocator, liveness, proxy, "$releaseSignatureHelp", handle, id.integer);
        };
        errdefer release.dispose();
        const signatures = value.object.get("signatures") orelse return error.InvalidResult;
        if (signatures != .array) return error.InvalidResult;
        var parsed: std.ArrayList(languages.SignatureInformation) = .empty;
        for (signatures.array.items) |signature| {
            if (signature != .object) continue;
            const label = signature.object.get("label") orelse continue;
            if (label != .string) continue;
            var parameters: std.ArrayList(languages.ParameterInformation) = .empty;
            if (signature.object.get("parameters")) |params| if (params == .array) {
                for (params.array.items) |parameter| {
                    if (parameter != .object) continue;
                    const param_label = parameter.object.get("label") orelse continue;
                    const label_value: @FieldType(languages.ParameterInformation, "label") = switch (param_label) {
                        .string => |text| .{ .text = try a.dupe(u8, text) },
                        .array => |offsets| blk: {
                            if (offsets.items.len != 2 or offsets.items[0] != .integer or offsets.items[1] != .integer) continue;
                            const start = std.math.cast(usize, offsets.items[0].integer) orelse continue;
                            const end = std.math.cast(usize, offsets.items[1].integer) orelse continue;
                            break :blk .{ .offsets = .{ position_converter.columnForUtf16Offset(label.string, start +| 1) -| 1, position_converter.columnForUtf16Offset(label.string, end +| 1) -| 1 } };
                        },
                        else => continue,
                    };
                    try parameters.append(a, .{ .label = label_value, .documentation = try documentation(a, parameter.object.get("documentation")) });
                }
            };
            try parsed.append(a, .{
                .label = try a.dupe(u8, label.string),
                .documentation = try documentation(a, signature.object.get("documentation")),
                .parameters = parameters.items,
                .active_parameter = intField(signature.object, "activeParameter"),
            });
        }
        return .{ .value = .{
            .signatures = parsed.items,
            .active_signature = intField(value.object, "activeSignature") orelse 0,
            .active_parameter = intField(value.object, "activeParameter") orelse 0,
            .dto = try rpc.cloneJsonValue(a, value),
        }, .release = release };
    }

    fn provide(context: *anyopaque, a: Allocator, model: ITextModel, position: Position, trigger: languages.SignatureHelpContext, token: CancellationToken) !?languages.SignatureHelpResult {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const owner = registration.owner;
        var scratch = std.heap.ArenaAllocator.init(owner.allocator);
        defer scratch.deinit();
        const arguments = try args(scratch.allocator(), registration, model, position, trigger);
        const reply = try owner.call(scratch.allocator(), "$provideSignatureHelp", &arguments, token, timeout_default_ms);
        return parse(owner.allocator, owner.completion_cache_liveness, a, owner.proxy, registration.handle, reply);
    }

    const Pending = struct {
        cache_allocator: Allocator,
        liveness: *MainThreadLanguageFeatures.CompletionCacheLiveness,
        allocator: Allocator,
        proxy: HostProxy,
        handle: u32,
        callback: languages.SignatureHelpCallback,
        fn ready(context: *anyopaque, reply: rpc.Reply) void {
            const self: *Pending = @ptrCast(@alignCast(context));
            self.callback.complete(self.callback.context, switch (reply) {
                .json => |value| parse(self.cache_allocator, self.liveness, self.allocator, self.proxy, self.handle, value),
                .err => error.RequestFailed,
                else => @as(?languages.SignatureHelpResult, null),
            });
        }
    };

    fn request(context: *anyopaque, a: Allocator, model: ITextModel, position: Position, trigger: languages.SignatureHelpContext, callback: languages.SignatureHelpCallback) !IDisposable {
        const registration: *Registration = @ptrCast(@alignCast(context));
        const owner = registration.owner;
        const proxy = owner.proxy;
        const send = proxy.request_async orelse return error.RequestFailed;
        const pending = try a.create(Pending);
        pending.* = .{ .cache_allocator = owner.allocator, .liveness = owner.completion_cache_liveness, .allocator = a, .proxy = proxy, .handle = registration.handle, .callback = callback };
        var scratch = std.heap.ArenaAllocator.init(owner.allocator);
        defer scratch.deinit();
        const arguments = try args(scratch.allocator(), registration, model, position, trigger);
        return send(proxy.context, "$provideSignatureHelp", &arguments, .{ .context = pending, .callback = Pending.ready });
    }
};

test "mainThreadLanguageFeatures: CodeLens command cancellation is scoped to its providers" {
    const allocator = std.testing.allocator;
    var state: CodeLensState = undefined;
    var other_state: CodeLensState = undefined;
    var request: CodeLensCommandRequest = undefined;
    request.provider_contexts = .empty;
    defer request.provider_contexts.deinit(allocator);
    try request.provider_contexts.append(allocator, @ptrCast(&other_state));
    request.execution = undefined;
    request.execution.finished = false;
    try std.testing.expect(!shouldCancelCodeLensCommand(&request, &state));
    try std.testing.expect(shouldCancelCodeLensCommand(&request, &other_state));
    request.execution.finished = true;
    try std.testing.expect(!shouldCancelCodeLensCommand(&request, &other_state));
}
