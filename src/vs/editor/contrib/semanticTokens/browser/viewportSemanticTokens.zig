// Port of `src/vs/editor/contrib/semanticTokens/browser/viewportSemanticTokens.ts`.
// Editor scroll/model events schedule cancellable queries for the viewport
// and nearby view lines, preserving wrap columns and skipping folded lines.
// While complete document coloring is unavailable the shared sparse token store
// merges the result and emits the normal token-view events.
const std = @import("std");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const TextModel = @import("../../../common/model/textModel.zig").TextModel;
const Range = @import("../../../common/core/range.zig").Range;
const languages = @import("../../../common/languages.zig");
const Registry = @import("../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(languages.DocumentRangeSemanticTokensProvider);
const DocumentFeature = @import("documentSemanticTokens.zig").DocumentSemanticTokensFeature;
const config = @import("../common/semanticTokensConfig.zig");
const styling = @import("../../../common/services/semanticTokensProviderStyling.zig");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const time = @import("../../../../base/common/timeCompat.zig");
const events = @import("../../../common/textModelEvents.zig");
const editor_common = @import("../../../common/editorCommon.zig");
const ScrollEvent = @import("../../../../base/common/scrollable.zig").ScrollEvent;
const RangeRequest = @import("../common/getSemanticTokens.zig").RangeRequest;
const debounce = @import("../../../common/services/languageFeatureDebounce.zig");
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const Services = struct { registry: *Registry, document: *DocumentFeature, window: *dispatch.Queue };
pub const ViewportSemanticTokensContribution = struct {
    pub const ID = "editor.contrib.viewportSemanticTokens";
    editor: *Editor,
    services: ?Services = null,
    model: ?*TextModel = null,
    timer: dispatch.Task = .{},
    scroll_listener: ?usize = null,
    registry_listener: ?usize = null,
    theme_listener: ?usize = null,
    content_listener: ?usize = null,
    language_listener: ?usize = null,
    will_change_listener: ?usize = null,
    did_change_listener: ?usize = null,
    provider_listeners: std.ArrayList(ProviderListener) = .empty,
    outstanding: std.ArrayList(Request) = .empty,
    debounce_service: debounce.LanguageFeatureDebounceService,
    debounce_info: debounce.IFeatureDebounceInformation = undefined,
    provider_hashes: []u32 = &.{},

    contribution_listener: ?usize = null,
    features_listener: ?usize = null,

    const Request = struct { handle: *RangeRequest, range: Range, version: u32, started: i64 };
    const ProviderListener = struct { emitter: *Emitter(void), id: usize };

    pub fn create(editor: *Editor) !*ViewportSemanticTokensContribution {
        const self = try editor.allocator.create(ViewportSemanticTokensContribution);
        self.* = .{ .editor = editor, .debounce_service = .init(editor.allocator, false) };
        errdefer self.dispose();
        self.contribution_listener = try editor.on_did_change_contribution_services.listen(self, onServices);
        self.features_listener = try editor.on_did_change_language_features.listen(self, onFeatures);
        try self.updateServices();
        return self;
    }
    fn onServices(_: void, self: *ViewportSemanticTokensContribution) !void {
        try self.updateServices();
    }
    fn onFeatures(_: ?*@import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService, self: *ViewportSemanticTokensContribution) !void {
        try self.updateServices();
    }
    fn updateServices(self: *ViewportSemanticTokensContribution) !void {
        const instantiation = self.editor.contribution_services orelse return self.unbind();
        if (self.editor.language_features == null) return self.unbind();
        const services = instantiation.invokeFunction(resolveServices, .{}) catch |err| switch (err) {
            error.UnknownService => return self.unbind(),
            else => return err,
        };
        if (self.services) |current| if (current.registry == services.registry and current.document == services.document and current.window == services.window) return;
        try self.bind(services);
    }
    fn resolveServices(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !Services {
        const features = try accessor.get(@import("../../../common/services/languageFeatures.zig").language_features_service_id);
        const document = try accessor.get(@import("documentSemanticTokens.zig").document_semantic_tokens_id);
        return .{ .registry = features.document_range_semantic_tokens_provider, .document = document, .window = document.window };
    }
    fn bind(self: *ViewportSemanticTokensContribution, services: Services) !void {
        self.unbind();
        self.services = services;
        errdefer self.unbind();
        self.debounce_info = try self.debounce_service.for_(@intFromPtr(services.registry), "DocumentRangeSemanticTokens", .{ .min = 100, .max = 500 });
        self.timer = .{ .queue = services.window, .context = self, .run = onDeadline };
        self.registry_listener = try services.registry.on_did_change.listen(self, onRegistry);
        self.theme_listener = try services.document.on_changed.listen(self, onTheme);
        self.will_change_listener = try self.editor.on_will_change_model.listen(self, onWillChange);
        self.did_change_listener = try self.editor.on_did_change_model.listen(self, onDidChange);
        try self.attachModel();
    }
    pub fn unbind(self: *ViewportSemanticTokensContribution) void {
        self.detachModel();
        if (self.registry_listener) |id| self.services.?.registry.on_did_change.unlisten(id);
        if (self.theme_listener) |id| self.services.?.document.on_changed.unlisten(id);
        if (self.will_change_listener) |id| self.editor.on_will_change_model.unlisten(id);
        if (self.did_change_listener) |id| self.editor.on_did_change_model.unlisten(id);
        self.registry_listener = null;
        self.theme_listener = null;
        self.will_change_listener = null;
        self.did_change_listener = null;
        self.timer.queue = null;
        self.services = null;
    }
    pub fn dispose(self: *ViewportSemanticTokensContribution) void {
        if (self.contribution_listener) |id| self.editor.on_did_change_contribution_services.unlisten(id);
        if (self.features_listener) |id| self.editor.on_did_change_language_features.unlisten(id);
        self.unbind();
        self.debounce_service.deinit();
        self.outstanding.deinit(self.editor.allocator);
        self.editor.allocator.destroy(self);
    }
    fn attachModel(self: *ViewportSemanticTokensContribution) !void {
        if (!self.editor.hasModel()) return;
        self.model = self.editor.model;
        self.scroll_listener = try self.editor.view_layout.onDidScroll().listen(self, onScroll);
        self.content_listener = try self.model.?.onDidChangeContentWithContextId(self, onContent);
        self.language_listener = try self.model.?.listenDidChangeLanguage(self, onLanguage);
        try self.rebindProviders();
    }
    fn detachModel(self: *ViewportSemanticTokensContribution) void {
        self.cancel();
        self.unbindProviders();
        if (self.scroll_listener) |id| self.editor.view_layout.onDidScroll().unlisten(id);
        self.scroll_listener = null;
        if (self.model) |model| {
            if (self.content_listener) |id| model.removeDidChangeContentListener(id);
            if (self.language_listener) |id| model.removeDidChangeLanguageListener(id);
        }
        self.content_listener = null;
        self.language_listener = null;
        self.model = null;
    }
    fn unbindProviders(self: *ViewportSemanticTokensContribution) void {
        for (self.provider_listeners.items) |listener| listener.emitter.unlisten(listener.id);
        self.provider_listeners.deinit(self.editor.allocator);
        self.provider_listeners = .empty;
        self.editor.allocator.free(self.provider_hashes);
        self.provider_hashes = &.{};
    }
    fn rebindProviders(self: *ViewportSemanticTokensContribution) !void {
        self.cancel();
        self.unbindProviders();
        const model = self.model orelse return;
        const svc = self.services orelse return;
        const providers = try svc.registry.ordered(self.editor.allocator, model, false);
        defer self.editor.allocator.free(providers);
        self.provider_hashes = try self.editor.allocator.alloc(u32, providers.len);
        for (providers, self.provider_hashes) |provider, *hash| hash.* = @truncate(@intFromPtr(provider.context));
        for (providers) |provider| if (provider.on_did_change) |event| {
            const id = try event.listen(self, onProviderChanged);
            errdefer event.unlisten(id);
            try self.provider_listeners.append(self.editor.allocator, .{ .emitter = event, .id = id });
        };
        self.schedule();
    }
    fn onWillChange(_: editor_common.IModelChangedEvent, self: *ViewportSemanticTokensContribution) !void {
        self.detachModel();
    }
    fn onDidChange(_: editor_common.IModelChangedEvent, self: *ViewportSemanticTokensContribution) !void {
        try self.attachModel();
    }
    fn onRegistry(_: usize, self: *ViewportSemanticTokensContribution) !void {
        try self.rebindProviders();
    }
    fn onLanguage(_: events.ModelLanguageChangedEvent, self: *ViewportSemanticTokensContribution) !void {
        try self.rebindProviders();
    }
    fn onTheme(_: void, self: *ViewportSemanticTokensContribution) !void {
        self.cancel();
        self.schedule();
    }
    fn onProviderChanged(_: void, self: *ViewportSemanticTokensContribution) !void {
        self.cancel();
        self.schedule();
    }
    fn onContent(_: events.InternalModelContentChangeEvent, self: *ViewportSemanticTokensContribution) !void {
        self.cancel();
        self.schedule();
    }
    fn onScroll(_: ScrollEvent, self: *ViewportSemanticTokensContribution) !void {
        self.schedule();
    }
    fn cancel(self: *ViewportSemanticTokensContribution) void {
        self.timer.schedule(null);
        while (self.outstanding.pop()) |request| request.handle.deinit();
    }
    fn debounceModel(self: *ViewportSemanticTokensContribution, model: *TextModel) debounce.ModelRef {
        return .{ .id = @intFromPtr(model), .feature_hashes = self.provider_hashes };
    }
    fn schedule(self: *ViewportSemanticTokensContribution) void {
        const model = self.model orelse return;
        const delay: i64 = @intFromFloat(self.debounce_info.get(self.debounceModel(model)));
        self.timer.schedule(time.milliTimestamp(self.editor.clockIo()) + delay);
    }
    fn onDeadline(context: *anyopaque, _: i64, _: bool) bool {
        const self: *ViewportSemanticTokensContribution = @ptrCast(@alignCast(context));
        self.begin() catch self.cancel();
        return true;
    }
    fn begin(self: *ViewportSemanticTokensContribution) !void {
        const model = self.model orelse return;
        if (model.hasCompleteSemanticTokens()) return;
        const svc = self.services orelse return;
        const theme = svc.document.styling_service.currentTheme();
        if (!config.isSemanticColoringEnabled(model, theme, svc.document.configuration)) {
            if (model.hasSomeSemanticTokens()) try model.setSemanticTokens(null, false);
            return;
        }
        if (!svc.registry.has(model)) {
            if (model.hasSomeSemanticTokens()) try model.setSemanticTokens(null, false);
            return;
        }
        if (theme == null) return;
        const ranges = try self.editor.getVisibleRangesPlusViewportAboveBelow(self.editor.allocator);
        defer self.editor.allocator.free(ranges);
        for (ranges) |range| try self.requestRange(model, svc.registry, range);
    }
    fn requestRange(self: *ViewportSemanticTokensContribution, model: *TextModel, registry: *Registry, range: Range) !void {
        try self.outstanding.ensureUnusedCapacity(self.editor.allocator, 1);
        const request = try RangeRequest.create(self.editor.allocator, registry, model, .{ .context = self, .complete = ready });
        self.outstanding.appendAssumeCapacity(.{ .handle = request, .range = range, .version = model.getVersionId(), .started = time.milliTimestamp(self.editor.clockIo()) });
        request.start(model, range);
    }
    fn ready(context: *anyopaque, request: *RangeRequest) void {
        const self: *ViewportSemanticTokensContribution = @ptrCast(@alignCast(context));
        const completed = for (self.outstanding.items, 0..) |pending, i| {
            if (pending.handle == request) break self.outstanding.orderedRemove(i);
        } else unreachable;
        defer request.deinit();
        const model = self.model orelse return;
        _ = self.debounce_info.update(self.debounceModel(model), @floatFromInt(@max(0, time.milliTimestamp(self.editor.clockIo()) - completed.started))) catch {};
        if (model.getVersionId() != completed.version) return;
        const selected = request.selected() orelse return;
        self.install(completed.range, selected.provider.legend, selected.result.payload.full) catch {};
    }
    fn install(self: *ViewportSemanticTokensContribution, range: Range, legend: languages.SemanticTokensLegend, data: []const u32) !void {
        const a = self.editor.allocator;
        const model = self.model.?;
        var style = self.services.?.document.styling_service.interface().getStyling(a, legend, model.getLanguageId()) orelse return;
        defer style.deinit();
        const pieces = try styling.toMultilineTokens2(a, data, &style, model);
        defer a.free(pieces);
        errdefer for (pieces) |*piece| piece.deinit();
        try model.setPartialSemanticTokens(range, pieces);
    }
};
