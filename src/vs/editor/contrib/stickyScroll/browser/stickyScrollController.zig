// Port of
// `src/vs/editor/contrib/stickyScroll/browser/stickyScrollController.ts`.
//
// Terminal adaptations:
// - candidate-model requests are debounced with the existing
//   window scheduler from `base/common/async.zig`;
// - the editor can receive a populated language feature service after mount.
//   Rebinding it triggers the same update as a provider registry change;
// - the widget is always registered as a top-left overlay and hides itself by
//   reporting zero height, instead of being added/removed from the editor;
// - the 25% viewport cap is recomputed from the current text height, so there
//   is no separate layout-change listener;
// - focus/keyboard is forwarded through the terminal widget, which owns the
//   focusable `ui` node.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ViewBinding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const Position = @import("../../../common/core/position.zig").Position;
const view_events = @import("../../../common/viewEvents.zig");
const view_event_handler = @import("../../../common/viewEventHandler.zig");
const async_mod = @import("../../../../base/common/async.zig");
const time_compat = @import("../../../../base/common/timeCompat.zig");
const sticky_element = @import("./stickyScrollElement.zig");
const StickyRange = sticky_element.StickyRange;
const sticky_provider = @import("./stickyScrollProvider.zig");
const StickyLineCandidateProvider = sticky_provider.StickyLineCandidateProvider;
const sticky_widget = @import("./stickyScrollWidget.zig");
const StickyScrollWidget = sticky_widget.StickyScrollWidget;
const StickyScrollWidgetState = sticky_widget.StickyScrollWidgetState;
const StickyHost = sticky_widget.Host;
const FoldingModel = @import("../../folding/browser/foldingModel.zig").FoldingModel;

const EventHandlerCallbacks = view_event_handler.EventHandlerCallbacks;
const ViewEventHandler = view_event_handler.ViewEventHandler;

const update_delay_ms: i64 = 300;

/// Port of `IStickyScrollController`.
pub const IStickyScrollController = struct {
    context: *anyopaque,
    get_sticky_scroll_candidate_provider: *const fn (context: *anyopaque) *StickyLineCandidateProvider,
    get_sticky_scroll_widget_state: *const fn (context: *anyopaque) ?*const StickyScrollWidgetState,
    get_sticky_scroll_widget_height: *const fn (context: *anyopaque) usize,
    is_focused: *const fn (context: *anyopaque) bool,
    focus: *const fn (context: *anyopaque) void,
    focus_next: *const fn (context: *anyopaque) void,
    focus_previous: *const fn (context: *anyopaque) void,
    go_to_focused: *const fn (context: *anyopaque) void,
    select_editor: *const fn (context: *anyopaque) void,
    find_scroll_widget_state: *const fn (context: *anyopaque) anyerror!StickyScrollWidgetState,
    dispose: *const fn (context: *anyopaque) void,
};

/// Port of `StickyScrollController`.
pub const StickyScrollController = struct {
    pub const ID = "store.contrib.stickyScrollController";
    allocator: Allocator,
    editor: *Editor,
    view_listeners: ?ViewBinding.Listeners = null,
    widget: *StickyScrollWidget,
    provider: *StickyLineCandidateProvider,
    handler: ViewEventHandler = .{},
    scheduler: async_mod.RunOnceScheduler(*StickyScrollController),
    state: ?*StickyScrollWidgetState = null,
    folding_model: ?*FoldingModel = null,
    enabled: bool = false,
    show_end_for_line: ?usize = null,
    symbol_features: ?*@import("../../../common/services/languageFeaturesService.zig").LanguageFeaturesService = null,
    document_symbol_listener: ?usize = null,
    definition_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    pending_definition: ?*DefinitionRequest = null,
    projected_position: ?Position = null,
    candidate_count: usize = 0,
    folding_listener: ?usize = null,
    content_listener: ?usize = null,
    mounted_view: ?*@import("../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView = null,
    view_handler_attached: bool = false,
    will_change_listener: usize = undefined,
    did_change_listener: usize = undefined,

    pub fn init(allocator: Allocator, editor: *Editor, host: ?StickyHost) !*StickyScrollController {
        const self = try allocator.create(StickyScrollController);
        errdefer allocator.destroy(self);

        const widget = try StickyScrollWidget.init(allocator, host);
        errdefer widget.deinit();

        const provider = try allocator.create(StickyLineCandidateProvider);
        errdefer allocator.destroy(provider);
        provider.* = StickyLineCandidateProvider.init(allocator, editor);

        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .widget = widget,
            .provider = provider,
            .scheduler = async_mod.RunOnceScheduler(*StickyScrollController).init(
                self,
                onSchedulerDue,
                update_delay_ms,
            ),
        };
        errdefer provider.dispose();

        self.handler = ViewEventHandler.init(self, callbacks());
        self.provider.setUpdateScheduler(.{ .context = self, .schedule = scheduleUpdateFromProvider });
        self.will_change_listener = try editor.on_will_change_model.listen(self, onWillChangeModel);
        errdefer editor.on_will_change_model.unlisten(self.will_change_listener);
        self.did_change_listener = try editor.on_did_change_model.listen(self, onDidChangeModel);
        errdefer editor.on_did_change_model.unlisten(self.did_change_listener);
        _ = provider.on_did_change.listen(self, onProviderChanged) catch {};
        self.attachModel();
        return self;
    }

    pub fn create(editor: *Editor) !*StickyScrollController {
        const self = try init(editor.allocator, editor, null);
        errdefer self.deinit();
        self.view_listeners = try (try ViewBinding.ensure(editor)).listen(self, onView);
        return self;
    }

    pub const dispose = deinit;

    fn onView(self: *StickyScrollController) !void {
        if (self.editor.window_queue) |window| self.attachWindow(window);
        const view = ViewBinding.currentView(self.editor) orelse return self.unmount();
        if (self.mounted_view == view) {
            self.bindSymbolFeatures();
            return;
        }
        self.unmount();
        const host: *@import("stickyScrollHost.zig").StickyScrollHost = @ptrCast(@alignCast(view.stickyScrollHost()));
        self.bindHost(host.interface());
        errdefer self.unbindHost();
        host.attach(self);
        errdefer host.controller = null;
        try view.addConfigurationListener(.{ .context = self, .notify = configurationChanged });
        errdefer view.removeConfigurationListener(.{ .context = self, .notify = configurationChanged });
        try view.addOverlayWidget(self.widget.interface());
        self.mounted_view = view;
    }

    fn configurationChanged(context: *anyopaque, _: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent) void {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.onConfigurationChanged();
    }

    fn bindSymbolFeatures(self: *StickyScrollController) void {
        if (self.symbol_features == self.editor.language_features) return;
        if (self.document_symbol_listener) |id| {
            if (self.symbol_features) |features| features.document_symbol_provider.on_did_change.unlisten(id);
        }
        if (self.folding_listener) |id| {
            if (self.symbol_features) |features| features.folding_range_provider.on_did_change.unlisten(id);
        }
        self.clearDefinition();
        if (self.definition_listener) |listener| listener.dispose();
        self.definition_listener = null;
        self.document_symbol_listener = null;
        self.folding_listener = null;
        self.symbol_features = self.editor.language_features;
        if (self.symbol_features) |features| {
            self.definition_listener = features.definition_provider.on_did_change.listenSignal(self, onDefinitionsChanged) catch null;
            self.document_symbol_listener = features.document_symbol_provider.on_did_change.listen(self, onProviderRegistryChanged) catch null;
            // Upstream `StickyModelFromCandidateSyntaxFoldingProvider` listens
            // to the folding provider registry and schedules an update when
            // providers are added, removed or changed.
            self.folding_listener = features.folding_range_provider.on_did_change.listen(self, onProviderRegistryChanged) catch null;
        }
        self.providersChanged();
    }

    fn attachModel(self: *StickyScrollController) void {
        if (self.widget.host == null or !self.editor.hasModel()) return;
        if (!self.view_handler_attached) {
            self.editor.addViewEventHandler(&self.handler);
            self.view_handler_attached = true;
        }
        self.bindSymbolFeatures();
        // Upstream `StickyLineCandidateProvider.readConfiguration` listens to
        // `editor.onDidChangeModelContent` and debounces an update. View-line
        // events alone miss edits outside the rendered window.
        if (self.content_listener == null) {
            self.content_listener = self.editor.model.onDidChangeContentWithContextId(self, onModelContentChanged) catch null;
        }
        self.readConfiguration() catch {};
    }

    fn removeViewHandler(self: *StickyScrollController) void {
        if (!self.view_handler_attached) return;
        self.editor.removeViewEventHandler(&self.handler);
        self.view_handler_attached = false;
    }

    fn detachModel(self: *StickyScrollController) void {
        self.clearDefinition();
        self.removeViewHandler();
        self.scheduler.cancel();
        if (self.content_listener) |id| {
            if (self.editor.hasModel()) self.editor.model.removeDidChangeContentListener(id);
            self.content_listener = null;
        }
        self.provider.reset();
        self.clearState();
        self.folding_model = null;
    }

    fn onWillChangeModel(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *StickyScrollController) !void {
        self.detachModel();
    }

    fn onDidChangeModel(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *StickyScrollController) !void {
        self.attachModel();
    }

    pub fn bindHost(self: *StickyScrollController, host: StickyHost) void {
        self.widget.host = host;
        self.attachModel();
        if (self.editor.hasModel()) self.refreshState();
    }

    pub fn unbindHost(self: *StickyScrollController) void {
        self.clearDefinition();
        self.removeViewHandler();
        self.scheduler.cancel();
        self.widget.host = null;
        self.widget.focused = false;
        self.widget.focused_index = null;
        self.widget.resetRenderedRows();
    }

    pub fn attachWindow(self: *StickyScrollController, window: *@import("../../../../base/common/windowDispatch.zig").Queue) void {
        self.scheduler.attachWindow(window);
    }

    pub fn unmount(self: *StickyScrollController) void {
        const view = self.mounted_view orelse return;
        self.mounted_view = null;
        const widget = self.widget.interface();
        view.removeOverlayWidget(widget.get_id(widget.context)) catch {};
        view.removeConfigurationListener(.{ .context = self, .notify = configurationChanged });
        const host: *@import("stickyScrollHost.zig").StickyScrollHost = @ptrCast(@alignCast(self.widget.host.?.context));
        host.controller = null;
        self.unbindHost();
    }

    pub fn deinit(self: *StickyScrollController) void {
        if (self.view_listeners) |listeners| listeners.dispose(self.editor);
        self.unmount();
        self.editor.on_will_change_model.unlisten(self.will_change_listener);
        self.editor.on_did_change_model.unlisten(self.did_change_listener);
        self.detachModel();
        if (self.document_symbol_listener) |id| {
            if (self.symbol_features) |features| features.document_symbol_provider.on_did_change.unlisten(id);
        }
        if (self.folding_listener) |id| {
            if (self.symbol_features) |features| features.folding_range_provider.on_did_change.unlisten(id);
        }
        if (self.definition_listener) |listener| listener.dispose();
        self.provider.setUpdateScheduler(null);
        self.provider.dispose();
        self.allocator.destroy(self.provider);
        if (self.widget.host) |host| host.remove_widget(host.context);
        self.widget.deinit();
        self.allocator.destroy(self);
    }

    pub fn interface(self: *StickyScrollController) IStickyScrollController {
        return .{
            .context = self,
            .get_sticky_scroll_candidate_provider = getProviderInterface,
            .get_sticky_scroll_widget_state = getStateInterface,
            .get_sticky_scroll_widget_height = getHeightInterface,
            .is_focused = isFocusedInterface,
            .focus = focusInterface,
            .focus_next = focusNextInterface,
            .focus_previous = focusPreviousInterface,
            .go_to_focused = goToFocusedInterface,
            .select_editor = selectEditorInterface,
            .find_scroll_widget_state = findStateInterface,
            .dispose = disposeInterface,
        };
    }

    fn getProviderInterface(context: *anyopaque) *StickyLineCandidateProvider {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        return self.provider;
    }

    fn getStateInterface(context: *anyopaque) ?*const StickyScrollWidgetState {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        return self.state;
    }

    fn getHeightInterface(context: *anyopaque) usize {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        return self.widget.height_cells;
    }

    fn isFocusedInterface(context: *anyopaque) bool {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        return self.isFocused();
    }

    fn focusInterface(context: *anyopaque) void {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.focus();
    }

    fn focusNextInterface(context: *anyopaque) void {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.focusNext();
    }

    fn focusPreviousInterface(context: *anyopaque) void {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.focusPrevious();
    }

    fn goToFocusedInterface(context: *anyopaque) void {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.goToFocused();
    }

    fn selectEditorInterface(context: *anyopaque) void {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.selectEditor();
    }

    fn findStateInterface(context: *anyopaque) anyerror!StickyScrollWidgetState {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        return self.findScrollWidgetState();
    }

    fn disposeInterface(context: *anyopaque) void {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.deinit();
    }

    pub fn getStickyScrollCandidateProvider(self: *StickyScrollController) *StickyLineCandidateProvider {
        return self.provider;
    }

    pub fn getStickyScrollWidgetState(self: *StickyScrollController) ?*const StickyScrollWidgetState {
        return self.state;
    }

    pub fn getStickyScrollWidgetHeight(self: *StickyScrollController) usize {
        return self.widget.height_cells;
    }

    pub fn isFocused(self: *const StickyScrollController) bool {
        return self.widget.focused;
    }

    pub fn focus(self: *StickyScrollController) void {
        if (self.widget.host == null or self.widget.lineNumberCount() == 0) return;
        self.widget.focus();
    }

    pub fn focusNext(self: *StickyScrollController) void {
        if (!self.widget.focused) return;
        const next = if (self.widget.focused_index) |index| index + 1 else 0;
        if (next < self.widget.lineNumberCount()) self.widget.focusLineWithIndex(next);
    }

    pub fn focusPrevious(self: *StickyScrollController) void {
        if (!self.widget.focused) return;
        const index = self.widget.focused_index orelse return;
        if (index > 0) self.widget.focusLineWithIndex(index - 1);
    }

    pub fn selectEditor(self: *StickyScrollController) void {
        const host = self.widget.host orelse return;
        self.widget.clearFocus();
        host.focus_editor(host.context);
    }

    const commands = @import("../../gotoSymbol/browser/goToCommands.zig");
    const dispatch = @import("../../../../base/common/windowDispatch.zig");
    const Cancellation = @import("../../../../base/common/cancellation.zig").CancellationTokenSource;

    fn goToDefinition(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, editor: *Editor, position: Position, side: bool) !void {
        const navigation = try accessor.get(commands.SymbolNavigationActionHost.service_id);
        const action = @import("../../inlayHints/browser/inlayHintsLocations.zig").definitionAction(editor, side);
        _ = try navigation.runAtPosition(editor, &action, position);
    }

    fn onDefinitionsChanged(self: *StickyScrollController) !void {
        self.clearDefinition();
    }

    fn clearDefinition(self: *StickyScrollController) void {
        if (self.pending_definition) |request| {
            self.pending_definition = null;
            request.task.detach();
            request.source.cancel();
            _ = request.future.cancel(request.window.io) catch 0;
            request.dispose();
        }
        self.projected_position = null;
        self.candidate_count = 0;
        if (self.widget.candidate_index) |index| {
            self.widget.candidate_index = null;
            self.widget.invalidateRowsFrom(index);
            if (self.widget.host) |host| host.request_frame(host.context);
        }
    }

    pub fn onDefinitionHover(self: *StickyScrollController, index: usize, position: ?Position, mods: @import("ui").Modifiers) void {
        const trigger = if (self.editor.contribution_options.multi_cursor_modifier == .alt_key) mods.ctrl else mods.alt;
        if (!trigger or !self.editor.hasModel()) return self.clearDefinition();
        const start = position orelse return self.clearDefinition();
        if (self.projected_position) |current| if (current.equals(start) and
            (self.pending_definition != null or self.widget.candidate_index == index)) return;
        self.clearDefinition();
        const features = self.editor.language_features orelse return;
        if (!features.definition_provider.has(self.editor.model)) return;
        self.projected_position = start;
        // The browser probes one character inside the projected span. Use
        // the next complete UTF-8 character boundary in a terminal model.
        const text = self.editor.model.getLineContent(start.lineNumber) catch return;
        defer text.deinit();
        const offset = start.column -| 1;
        const width = if (offset < text.items.len) std.unicode.utf8ByteSequenceLength(text.items[offset]) catch 1 else 0;
        const probe = Position.init(start.lineNumber, start.column + width);
        if (self.editor.window_queue) |window| {
            if (window.scheduler != null) {
                self.startDefinition(window, index, probe) catch self.clearDefinition();
                return;
            }
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const links = commands.definition.getLocationLinks(arena.allocator(), features, self.editor.model, probe) catch return;
        self.showCandidate(index, links.len);
    }

    fn showCandidate(self: *StickyScrollController, index: usize, count: usize) void {
        if (count == 0 or index >= self.widget.line_numbers.items.len or
            self.widget.line_numbers.items[index] != self.projected_position.?.lineNumber) return self.clearDefinition();
        self.candidate_count = count;
        self.widget.candidate_index = index;
        self.widget.invalidateRowsFrom(index);
        if (self.widget.host) |host| host.request_frame(host.context);
    }

    fn startDefinition(self: *StickyScrollController, window: *dispatch.Queue, index: usize, position: Position) !void {
        const request = try self.allocator.create(DefinitionRequest);
        errdefer self.allocator.destroy(request);
        request.* = .{
            .owner = self,
            .window = window,
            .index = index,
            .position = position,
            .source = try Cancellation.init(self.allocator),
            .future = undefined,
            .task = .{ .queue = window, .context = request, .run = DefinitionRequest.complete, .progress = true },
        };
        errdefer request.source.deinit();
        request.future = try window.io.concurrent(DefinitionRequest.run, .{request});
        self.pending_definition = request;
    }

    const DefinitionRequest = struct {
        owner: *StickyScrollController,
        window: *dispatch.Queue,
        position: Position,
        index: usize,
        source: Cancellation,
        future: std.Io.Future(anyerror!usize),
        task: dispatch.Task,

        fn run(self: *DefinitionRequest) anyerror!usize {
            defer self.task.post();
            const editor = self.owner.editor;
            const token = try self.source.token();
            try token.throwIfCancellationRequested();
            var arena = std.heap.ArenaAllocator.init(self.owner.allocator);
            defer arena.deinit();
            const links = try commands.definition.getLocationLinksWithToken(arena.allocator(), editor.language_features orelse return error.Canceled, editor.model, self.position, token);
            return links.len;
        }

        fn complete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *DefinitionRequest = @ptrCast(@alignCast(context));
            self.owner.pending_definition = null;
            defer self.dispose();
            self.owner.showCandidate(self.index, self.future.await(self.window.io) catch 0);
            return true;
        }

        fn dispose(self: *DefinitionRequest) void {
            self.task.schedule(null);
            self.source.deinit();
            self.owner.allocator.destroy(self);
        }
    };

    /// Port of the CLICK listener in _registerMouseListeners.
    pub fn onMouseClick(self: *StickyScrollController, click: sticky_widget.StickyClick) void {
        if (self.widget.host == null or click.button != .left) return;
        const alt = self.editor.contribution_options.multi_cursor_modifier == .alt_key;
        if (if (alt) click.mods.ctrl else click.mods.alt) {
            const position = click.position orelse return;
            const services = self.editor.contribution_services orelse return;
            self.widget.clearFocus();
            if (self.candidate_count > 1) {
                self.widget.host.?.reveal_position(self.widget.host.?.context, .init(position.lineNumber, 1));
            }
            self.clearDefinition();
            services.invokeFunction(goToDefinition, .{ self.editor, position, if (alt) click.mods.alt else click.mods.ctrl }) catch {};
            return;
        }
        if (click.mods.alt or click.mods.ctrl) return;
        // The terminal has no key-up event to clear the shift preview. The
        // widget has already captured the actual rendered row and scope end.
        self.setShowEndForLine(null);
        if (click.mods.shift) {
            self.widget.clearFocus();
            self.widget.host.?.reveal_line_centered(self.widget.host.?.context, click.end_line);
            return;
        }
        if (click.folding_icon) {
            self.widget.host.?.toggle_fold(self.widget.host.?.context, click.model_line);
            return;
        }
        const position = click.position orelse return;
        self.widget.clearFocus();
        self.widget.host.?.reveal_position(self.widget.host.?.context, position);
    }

    pub fn goToFocused(self: *StickyScrollController) void {
        const host = self.widget.host orelse return;
        const index = self.widget.focused_index orelse return;
        const line = self.widget.getLineNumberAt(index) orelse return;
        self.widget.clearFocus();
        host.reveal_position(host.context, Position.init(line, 1));
        host.focus_editor(host.context);
    }

    /// Port of `_readConfiguration`.
    pub fn readConfiguration(self: *StickyScrollController) !void {
        const host = self.widget.host orelse return;
        if (!self.editor.hasModel()) return;
        const options = host.options(host.context);
        self.provider.default_model = options.default_model;
        const effective_enabled = self.editor.sticky_scroll_override orelse options.enabled;
        if (!effective_enabled) {
            self.enabled = false;
            self.scheduler.cancel();
            self.clearState();
            return;
        }

        if (!self.enabled) self.enabled = true;
        // Never build the outline synchronously while opening a tab: the
        // upstream model provider is delayed as well.
        self.scheduleUpdate();
    }

    /// Re-read options after `View.applyEditorSettings` fanned out the change.
    pub fn onConfigurationChanged(self: *StickyScrollController) void {
        self.readConfiguration() catch {};
    }

    /// Session-only toggle for the workbench command. The TUI has no settings
    /// write service, so this overrides the computed option until the next
    /// process start/settings reset rather than editing settings JSON.
    pub fn onContextMenu(self: *StickyScrollController, x: usize, y: usize) !void {
        const services = self.editor.contribution_services orelse return;
        const view = self.mounted_view orelse return;
        const surface = view.surfaceContext();
        try services.invokeFunction(showContextMenu, .{ self, surface.x + x, surface.y + y });
    }

    fn showContextMenu(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, self: *StickyScrollController, x: usize, y: usize) !void {
        const service = try accessor.get(@import("../../../../platform/contextview/browser/contextMenuService.zig").context_menu_service_id);
        const menus = try accessor.get(@import("../../../../platform/actions/common/menuService.zig").menu_service_id);
        const keys = try accessor.get(@import("../../../../platform/contextkey/common/contextkey.zig").context_key_service_id);
        const Menu = @import("../../../../platform/contextview/browser/contextMenuHandler.zig").Menu;
        const Empty = struct {};
        const menu = try Menu.init(self.allocator, Empty{}, struct {
            fn run(_: *Empty, _: []const u8) !void {}
        }.run);
        errdefer menu.deinit();
        try menu.appendMenuActionsWithOptions(menus, @import("../../../../platform/actions/common/actions.zig").menu_ids.StickyScrollContext, keys.getContext(), false, .{ .render_short_title = true });
        try service.showContextMenu(menu, .{ .x = x, .y = y, .opening_press = true });
    }

    pub fn onTick(self: *StickyScrollController, now_ms: i64) bool {
        if (self.widget.host == null or !self.enabled or !self.editor.hasModel()) return false;
        return self.scheduler.poll(now_ms);
    }

    fn scheduleUpdate(self: *StickyScrollController) void {
        if (self.widget.host == null or !self.enabled or !self.editor.hasModel()) return;
        self.scheduler.schedule(time_compat.milliTimestamp(self.editor.clockIo()), null);
    }

    fn onSchedulerDue(context: *StickyScrollController) void {
        context.updateNow() catch {};
    }

    fn updateNow(self: *StickyScrollController) !void {
        if (self.widget.host == null or !self.editor.hasModel()) return;
        self.provider.update() catch {
            self.clearState();
            return;
        };
        self.refreshState();
    }

    /// Port of `_renderStickyScroll`'s version gate and state update.
    pub fn refreshState(self: *StickyScrollController) void {
        if (self.widget.host == null or !self.editor.hasModel()) return;
        if (!self.enabled) {
            self.clearState();
            return;
        }
        const provider_version = self.provider.getVersionId() orelse {
            self.clearState();
            return;
        };
        if (provider_version != self.editor.model.getVersionId()) return;

        self.folding_model = if (FoldingController.get(self.editor)) |contribution| contribution.foldingModel() else null;
        var next = self.findScrollWidgetState() catch {
            self.clearState();
            return;
        };
        if (self.state) |current| {
            if (current.equals(&next)) {
                next.deinit();
                self.widget.setState(current, self.folding_model, null);
                if (self.widget.host) |host| host.request_frame(host.context);
                return;
            }
        }

        const next_ptr = self.allocator.create(StickyScrollWidgetState) catch {
            next.deinit();
            return;
        };
        next_ptr.* = next;
        const previous = self.state;
        self.state = next_ptr;
        self.widget.setState(next_ptr, self.folding_model, null);
        if (previous) |old| {
            old.deinit();
            self.allocator.destroy(old);
        }
        if (self.widget.host) |host| host.request_frame(host.context);
    }

    fn clearState(self: *StickyScrollController) void {
        self.clearDefinition();
        self.show_end_for_line = null;
        self.widget.setState(null, null, null);
        if (self.state) |state| {
            state.deinit();
            self.allocator.destroy(state);
        }
        self.state = null;
        if (self.widget.host) |host| host.request_frame(host.context);
    }

    pub fn setShowEndForLine(self: *StickyScrollController, index: ?usize) void {
        if (self.widget.host == null or self.show_end_for_line == index) return;
        self.show_end_for_line = index;
        if (self.state) |state| {
            state.show_end_for_line = index;
            self.widget.setState(state, self.folding_model, null);
        }
        if (self.widget.host) |host| host.request_frame(host.context);
    }

    /// Port of `findScrollWidgetState` with one-cell line geometry.
    pub fn findScrollWidgetState(self: *StickyScrollController) !StickyScrollWidgetState {
        const host = self.widget.host orelse return StickyScrollWidgetState.init(self.allocator, &.{}, &.{}, 0, null);
        if (!self.editor.hasModel()) return StickyScrollWidgetState.init(self.allocator, &.{}, &.{}, 0, null);
        const options = host.options(host.context);
        const max_by_option: usize = blk: {
            const value = @as(i64, @intFromFloat(@round(options.max_line_count)));
            break :blk @intCast(std.math.clamp(value, 1, 20));
        };
        const max_lines = @min(self.maxStickyLines(), max_by_option);
        if (max_lines == 0) {
            return StickyScrollWidgetState.init(self.allocator, &.{}, &.{}, 0, null);
        }

        const top = self.editor.topViewLine();
        const text_height = self.editor.textHeight();
        const view_line_count = self.editor.viewLineCount();
        if (view_line_count == 0 or top > view_line_count) {
            return StickyScrollWidgetState.init(self.allocator, &.{}, &.{}, 0, null);
        }
        const end_visible = @min(view_line_count, top + text_height -| 1);

        var starts: std.ArrayList(usize) = .empty;
        defer starts.deinit(self.allocator);
        var ends: std.ArrayList(usize) = .empty;
        defer ends.deinit(self.allocator);

        var last_line_relative_position: isize = 0;
        // Candidate ranges are model-line ranges (like upstream
        // `getVisibleRanges`), not projected view lines. With word wrapping the
        // two differ, so convert the viewport before querying the provider.
        const visible_model_start = self.editor.modelLineNumber(top);
        const visible_model_end = self.editor.modelLineNumber(end_visible);
        const candidates = try self.provider.getCandidateStickyLinesIntersecting(
            self.allocator,
            StickyRange.init(visible_model_start, visible_model_end),
        );
        defer self.allocator.free(candidates);

        for (candidates) |candidate| {
            const start_view = self.editor.viewPositionOfModelPosition(
                Position.init(candidate.start_line_number, 1),
            ).lineNumber;
            const end_view = self.editor.viewPositionOfModelPosition(
                Position.init(candidate.end_line_number, 1),
            ).lineNumber;
            if (end_view < top or candidate.top > end_view - top) continue;
            const sticky_view_line = top + candidate.top;
            if (sticky_view_line <= start_view) continue;

            try starts.append(self.allocator, candidate.start_line_number);
            try ends.append(self.allocator, candidate.end_line_number + 1);
            const available_height = end_view - sticky_view_line + 1;
            if (candidate.height > available_height) {
                last_line_relative_position = -@as(isize, @intCast(candidate.height - available_height));
            }
            if (starts.items.len == max_lines) break;
        }

        return StickyScrollWidgetState.init(
            self.allocator,
            starts.items,
            ends.items,
            last_line_relative_position,
            self.show_end_for_line,
        );
    }

    fn maxStickyLines(self: *const StickyScrollController) usize {
        const theoretical: f64 = @floatFromInt(self.editor.textHeight());
        const value = @round(theoretical * 0.25);
        if (value <= 0) return 0;
        return @intFromFloat(value);
    }

    fn onProviderRegistryChanged(_: usize, context: *StickyScrollController) !void {
        context.providersChanged();
    }

    fn providersChanged(self: *StickyScrollController) void {
        self.provider.onProvidersChanged();
        self.scheduleUpdate();
    }

    fn onModelContentChanged(_: @import("../../../common/textModelEvents.zig").InternalModelContentChangeEvent, context: *StickyScrollController) !void {
        context.clearDefinition();
        context.scheduleUpdate();
    }

    fn onProviderChanged(_: void, context: *StickyScrollController) !void {
        context.refreshState();
    }

    fn scheduleUpdateFromProvider(context: *anyopaque) void {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.scheduleUpdate();
    }

    fn callbacks() EventHandlerCallbacks {
        return .{
            .onScrollChanged = onScrollChanged,
            .onLineMappingChanged = onLineMappingChanged,
            .onLinesChanged = onLinesChanged,
            .onThemeChanged = onThemeChanged,
            .onTokensChanged = onTokensChanged,
            .onCursorStateChanged = onCursorStateChanged,
            .onConfigurationChanged = onConfigurationChangedEvent,
        };
    }

    fn onScrollChanged(context: *anyopaque, event: *const view_events.ViewScrollChangedEvent) bool {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        if (event.scrollTopChanged) {
            self.show_end_for_line = null;
            self.refreshState();
        }
        return false;
    }

    fn onLineMappingChanged(context: *anyopaque, _: *const view_events.ViewLineMappingChangedEvent) bool {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.widget.invalidateRowsFrom(0);
        self.refreshState();
        return false;
    }

    fn onLinesChanged(context: *anyopaque, _: *const view_events.ViewLinesChangedEvent) bool {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.widget.invalidateRowsFrom(0);
        if (self.widget.host) |host| host.request_frame(host.context);
        self.scheduleUpdate();
        return false;
    }

    fn onThemeChanged(context: *anyopaque, _: *const view_events.ViewThemeChangedEvent) bool {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.widget.invalidateRowsFrom(0);
        if (self.widget.host) |host| host.request_frame(host.context);
        return false;
    }

    fn onTokensChanged(context: *anyopaque, event: *const view_events.ViewTokensChangedEvent) bool {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        if (self.state) |state| {
            for (state.start_line_numbers, 0..) |line, index| {
                for (event.ranges) |range| {
                    if (line >= range.fromLineNumber and line <= range.toLineNumber) {
                        self.widget.invalidateRowsFrom(index);
                        if (self.widget.host) |host| host.request_frame(host.context);
                        return false;
                    }
                }
            }
        }
        return false;
    }

    fn onCursorStateChanged(context: *anyopaque, _: *const view_events.ViewCursorStateChangedEvent) bool {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        if (self.state != null and self.provider.getVersionId() != null) {
            if (self.widget.host) |host| host.request_frame(host.context);
        }
        return false;
    }

    fn onConfigurationChangedEvent(context: *anyopaque, _: *const view_events.ViewConfigurationChangedEvent) bool {
        const self: *StickyScrollController = @ptrCast(@alignCast(context));
        self.widget.invalidateRowsFrom(0);
        self.onConfigurationChanged();
        return false;
    }
};

const testing = std.testing;

var test_allocator: Allocator = testing.allocator;

test "sticky controller state equality helper is owned" {
    var first = try StickyScrollWidgetState.init(test_allocator, &.{1}, &.{2}, 0, null);
    defer first.deinit();
    var second = try StickyScrollWidgetState.init(test_allocator, &.{1}, &.{2}, 0, null);
    defer second.deinit();
    try testing.expect(first.equals(&second));
}

const FoldingController = @import("../../folding/browser/folding.zig").FoldingController;
