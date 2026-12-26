// Port of `src/vs/editor/contrib/suggest/browser/suggestController.ts`.
// The editor constructs the controller before native widget attachment.
//
// Upstream `suggestController.ts` wires a large editor contribution and
// actions. The terminal forwards keys through the editor and adapts timers
// and provider promise settlement to the shared window dispatcher.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ViewBinding = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").ViewBinding;
const View = @import("../../../browser/widget/codeEditor/terminalEditorView.zig").IEditorView;
const IColorTheme = @import("../../../../platform/theme/common/themeService.zig").IColorTheme;
const Position = @import("../../../common/core/position.zig").Position;
const completion = @import("../../../common/languages/completion.zig");
const SuggestModel = @import("./suggestModel.zig").SuggestModel;
const SuggestWidget = @import("./suggestWidget.zig").SuggestWidget;
const SnippetController2 = @import("../../snippet/browser/snippetController2.zig").SnippetController2;
const OvertypingCapturer = @import("./suggestOvertypingCapturer.zig").OvertypingCapturer;
const suggestWidget = @import("./suggestWidget.zig");

/// Upstream `TriggerSuggestAction.id`.
pub const trigger_suggest_action_id = "editor.action.triggerSuggest";

pub const SuggestControllerHost = struct {
    context: *anyopaque,
    text_height: *const fn (context: *anyopaque) usize,
    visible_row_of: *const fn (context: *anyopaque, position: Position) ?usize,
    /// Standalone controller fixtures can supply a presenter without a view.
    request_frame: ?*const fn (context: *anyopaque) void = null,
    focus_editor: *const fn (context: *anyopaque) void,
    has_editor_focus: *const fn (context: *anyopaque) bool,
    /// Computed `editor.quickSuggestions*`, `suggestOnTriggerCharacters` and
    /// accept-on-enter/commit-character getters. Null keeps the upstream
    /// defaults for tests and hosts that do not expose options.
    quick_suggestions: ?*const fn (context: *anyopaque) @import("../../../common/config/editorOptions.zig").QuickSuggestionsOptions = null,
    quick_suggestions_delay: ?*const fn (context: *anyopaque) i32 = null,
    suggest_on_trigger_characters: ?*const fn (context: *anyopaque) bool = null,
    accept_suggestion_on_enter: ?*const fn (context: *anyopaque) bool = null,
    accept_suggestion_on_commit_character: ?*const fn (context: *anyopaque) bool = null,
    suggest_insert_mode_replace: ?*const fn (context: *anyopaque) bool = null,
    show_deprecated: ?*const fn (context: *anyopaque) bool = null,
    suggest_filters: ?*const fn (context: *anyopaque) @import("../../../browser/config/terminalEditorConfiguration.zig").SuggestFilters = null,
    suggest_selection: ?*const fn (context: *anyopaque) @import("../../../browser/config/terminalEditorConfiguration.zig").SuggestSelection = null,
    suggest_show_status_bar: ?*const fn (context: *anyopaque) bool = null,
    snippet_suggestions: ?*const fn (context: *anyopaque) @import("../../../common/config/editorOptions.zig").SnippetSuggestions = null,
    commands: ?@import("../../../common/languages.zig").CommandHost = null,
};

pub const SuggestController = struct {
    pub const ID = "editor.contrib.suggestController";

    allocator: Allocator,
    editor: *Editor,
    model: SuggestModel,
    widget: *SuggestWidget,
    view_listeners: ?ViewBinding.Listeners = null,
    choice_active: bool = false,
    overtyping_capturer: OvertypingCapturer,
    host: ?SuggestControllerHost,
    will_type_listener: ?usize = null,
    will_change_listener: ?usize = null,
    did_change_listener: ?usize = null,
    model_attached: bool = false,
    mounted_view: ?*View = null,
    theme_listener: ?usize = null,
    config_listener: ?usize = null,
    word_provider: @import("wordBasedSuggestions.zig").WordBasedCompletionProvider = .{},
    fallback_providers: [1]completion.CompletionItemProvider = undefined,
    command_tasks: std.ArrayList(*CompletionCommandTask) = .empty,

    pub fn init(
        allocator: Allocator,
        editor: *Editor,
        providers: []const completion.CompletionItemProvider,
        host: ?SuggestControllerHost,
    ) !*SuggestController {
        return initWithRegistry(allocator, editor, providers, host, null);
    }

    fn initWithRegistry(
        allocator: Allocator,
        editor: *Editor,
        providers: []const completion.CompletionItemProvider,
        host: ?SuggestControllerHost,
        registry: ?*@import("../../../common/languageFeatureRegistry.zig").LanguageFeatureRegistry(completion.CompletionItemProvider),
    ) !*SuggestController {
        const self = try allocator.create(SuggestController);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .editor = editor,
            .model = SuggestModel.initWithRegistry(allocator, editor, providers, registry),
            .widget = undefined,
            .overtyping_capturer = OvertypingCapturer.init(allocator),
            .host = host,
        };
        errdefer self.model.deinit();
        self.widget = try SuggestWidget.init(allocator, &self.model, .{
            .context = self,
            .text_height = widgetTextHeight,
            .visible_row_of = widgetVisibleRowOf,
            .request_frame = widgetRequestFrame,
            .accept = widgetAccept,
            .focus_editor = widgetFocusEditor,
            .io = editor.clockIo(),
        });
        errdefer self.widget.deinit();
        self.model.overtyping_capturer = self.overtyping_capturer.interface();
        self.model.listener = .{ .context = self, .on_change = onModelChanged };
        self.will_change_listener = try editor.on_will_change_model.listen(self, onWillChangeModel);
        errdefer editor.on_will_change_model.unlisten(self.will_change_listener.?);
        self.did_change_listener = try editor.on_did_change_model.listen(self, onDidChangeModel);
        errdefer editor.on_did_change_model.unlisten(self.did_change_listener.?);
        try self.attachModel();
        return self;
    }

    pub fn create(editor: *Editor) !*SuggestController {
        const self = try initWithRegistry(editor.allocator, editor, &.{}, null, null);
        errdefer self.deinit();
        self.view_listeners = try (try ViewBinding.ensure(editor)).listen(self, onView);
        return self;
    }

    pub const dispose = deinit;

    fn commandHost(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !@import("../../../common/languages.zig").CommandHost {
        return (try accessor.get(@import("../../../common/languages.zig").provider_command_host_id)).*;
    }
    fn configureWidget(accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor, widget: *SuggestWidget) void {
        if (accessor.get(@import("../../../../platform/storage/common/storage.zig").storage_service_id)) |storage| widget.storage_service = storage.* else |_| {}
        widget.status.service = accessor.get(@import("../../../../platform/actions/common/menuService.zig").menu_service_id) catch null;
    }

    fn onView(self: *SuggestController) !void {
        const editor = self.editor;
        const view = ViewBinding.currentView(editor) orelse return self.unmountView();
        if (self.mounted_view != view) self.unmountView();
        const commands = if (editor.contribution_services) |services| services.invokeFunction(commandHost, .{}) catch null else null;
        const registry = if (editor.language_features) |service| &service.completion_provider else null;
        self.host = viewHost(view, commands);
        self.fallback_providers[0] = self.word_provider.interface();
        self.model.providers = if (registry == null) &self.fallback_providers else &.{};
        try self.model.setRegistry(registry);
        if (self.mounted_view == null) {
            errdefer self.unbindHost();
            self.model.active_providers = self.model.providers;
            if (editor.contribution_services) |services| try services.invokeFunction(configureWidget, .{self.widget});
            try view.addContentWidget(self.widgetInterface());
            errdefer view.removeContentWidget("editor.contrib.suggestWidget") catch {};
            try view.addOverlayWidget(self.widget.details.interface());
            errdefer view.removeOverlayWidget("editor.contrib.suggestWidgetDetails") catch {};
            self.mounted_view = view;
            errdefer self.mounted_view = null;
            try self.attachModel();
            if (self.config_listener == null) self.config_listener = try editor.on_did_change_configuration.listen(self, onConfigurationChanged);
            if (self.theme_listener == null) self.theme_listener = try editor.on_did_change_color_theme.listen(self, onTheme);
            try onTheme(view.themeColors(), self);
        }
        if (editor.window_queue) |window| self.attachWindow(window);
    }

    pub fn unmountView(self: *SuggestController) void {
        const view = self.mounted_view orelse return;
        self.mounted_view = null;
        const widget = self.widgetInterface();
        const overlay = self.widget.details.interface();
        view.removeOverlayWidget(overlay.get_id(overlay.context)) catch {};
        view.removeContentWidget(widget.get_id(widget.context)) catch {};
        self.unbindHost();
    }

    fn onConfigurationChanged(event: @import("../../../common/config/editorOptions.zig").ConfigurationChangedEvent, self: *SuggestController) !void {
        if (self.mounted_view == null or !event.hasChanged(.suggest)) return;
        self.syncOptions();
        if (self.model.isOpen()) self.showWidget();
    }

    fn onTheme(palette: ?IColorTheme, self: *SuggestController) !void {
        const theme = palette orelse return self.setTheme(.{});
        const resolveColor = @import("../../../common/editorTheme.zig").resolveColor;
        self.setTheme(.{
            .icons = theme.iconPresenter(),
            .color_theme = theme,
            .background = resolveColor(theme, "editorSuggestWidget.background", .{ 30, 31, 38 }),
            .foreground = resolveColor(theme, "editorSuggestWidget.foreground", .{ 220, 220, 220 }),
            .dim_foreground = resolveColor(theme, "editorSuggestWidget.highlightForeground", .{ 140, 142, 150 }),
            .selected_background = resolveColor(theme, "editorSuggestWidget.selectedBackground", .{ 58, 62, 82 }),
            .selected_foreground = resolveColor(theme, "editorSuggestWidget.selectedForeground", .{ 255, 255, 255 }),
            .scrollbar_foreground = resolveColor(theme, "scrollbarSlider.background", .{ 160, 160, 170 }),
            .border = resolveColor(theme, "editorSuggestWidget.border", .{ 69, 69, 69 }),
            .focus_border = resolveColor(theme, "editorSuggestWidget.focusBorder", .{ 0, 122, 204 }),
            .selected_icon = resolveColor(theme, "editorSuggestWidget.selectedIconForeground", .{ 255, 255, 255 }),
            .status_foreground = resolveColor(theme, "editorSuggestWidgetStatus.foreground", .{ 204, 204, 204 }),
            .highlight = resolveColor(theme, "editorSuggestWidget.highlightForeground", .{ 140, 142, 150 }),
            .focus_highlight = resolveColor(theme, "editorSuggestWidget.focusHighlightForeground", .{ 140, 142, 150 }),
        });
    }

    fn onWillChangeModel(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *SuggestController) !void {
        self.detachModel();
    }

    fn onDidChangeModel(_: @import("../../../common/editorCommon.zig").IModelChangedEvent, self: *SuggestController) !void {
        try self.attachModel();
    }

    fn attachModel(self: *SuggestController) !void {
        if (self.host == null or !self.editor.hasModel() or self.model_attached) return;
        try self.model.registerListeners();
        errdefer self.model.unregisterListeners();
        self.will_type_listener = try self.editor.on_will_type.listen(self, onWillType);
        errdefer self.editor.on_will_type.unlisten(self.will_type_listener.?);
        self.model_attached = true;
        self.syncOptions();
        if (self.editor.snippet_state.in_snippet_choice) try self.maybeShowChoice();
    }

    fn detachModel(self: *SuggestController) void {
        if (!self.model_attached) return;
        if (self.will_type_listener) |id| self.editor.on_will_type.unlisten(id);
        self.will_type_listener = null;
        self.model.unregisterListeners();
        self.model.cancel();
        self.model.clear();
        self.choice_active = false;
        self.overtyping_capturer.reset();
        self.hideWidget();
        self.model.active_providers = self.model.providers;
        self.model_attached = false;
    }

    pub fn unbindHost(self: *SuggestController) void {
        self.detachModel();
        self.host = null;
        self.model.providers = &.{};
        self.model.active_providers = &.{};
        self.model.registry = null;
    }

    pub fn deinit(self: *SuggestController) void {
        for (self.command_tasks.items) |task| task.controller = null;
        self.command_tasks.deinit(self.allocator);
        if (self.view_listeners) |listeners| listeners.dispose(self.editor);
        self.unmountView();
        if (self.config_listener) |id| self.editor.on_did_change_configuration.unlisten(id);
        if (self.theme_listener) |id| self.editor.on_did_change_color_theme.unlisten(id);
        if (self.will_change_listener) |id| self.editor.on_will_change_model.unlisten(id);
        if (self.did_change_listener) |id| self.editor.on_did_change_model.unlisten(id);
        self.detachModel();
        self.overtyping_capturer.deinit();
        self.widget.deinit();
        self.model.deinit();
        self.allocator.destroy(self);
    }

    fn layoutWidgets(self: *SuggestController) void {
        if (self.mounted_view) |view| {
            view.layoutContentWidget(self.widgetInterface());
            view.layoutOverlayWidget(self.widget.details.interface());
        } else if (self.host) |host| {
            if (host.request_frame) |request| request(host.context);
        }
    }

    pub fn widgetInterface(self: *SuggestController) @import("../../../browser/editorBrowser.zig").IContentWidget {
        return self.widget.interface();
    }

    pub fn hasSnippetSession(self: *const SuggestController) bool {
        return if (self.snippetController()) |snippet| snippet.isInSnippet() else false;
    }

    fn snippetController(self: *const SuggestController) ?*SnippetController2 {
        return self.editor.getInstantiatedContribution(SnippetController2);
    }

    pub fn onSnippetChoiceChanged(self: *SuggestController) !void {
        if (!self.model_attached or self.model.suspend_events) return;
        try self.maybeShowChoice();
        self.layoutWidgets();
    }

    pub fn nextSnippetPlaceholder(self: *SuggestController) !bool {
        const snippet = self.snippetController() orelse return false;
        return snippet.next();
    }

    pub fn previousSnippetPlaceholder(self: *SuggestController) !bool {
        const snippet = self.snippetController() orelse return false;
        return snippet.previous();
    }

    pub fn cancelSnippetSession(self: *SuggestController) void {
        if (self.snippetController()) |snippet| snippet.cancel(false);
        self.choice_active = false;
    }

    pub fn setTheme(self: *SuggestController, theme: suggestWidget.Theme) void {
        self.widget.setTheme(theme);
    }

    pub fn isOpen(self: *const SuggestController) bool {
        return self.model.isOpen();
    }

    pub fn attachWindow(self: *SuggestController, window: *@import("../../../../base/common/windowDispatch.zig").Queue) void {
        self.model.attachWindow(window, self, onDeadline);
        self.widget.attachWindow(window);
    }

    fn onDeadline(context: *anyopaque, now: i64, _: bool) bool {
        const self: *SuggestController = @ptrCast(@alignCast(context));
        return self.onTick(now) catch false;
    }

    fn onModelChanged(context: *anyopaque) void {
        const self: *SuggestController = @ptrCast(@alignCast(context));
        if (!self.model_attached) return;
        if (!self.host.?.has_editor_focus(self.host.?.context)) {
            self.cancel();
        } else if (self.model.isOpen()) {
            self.showWidget();
        } else {
            self.hideWidget();
        }
    }

    pub fn onTick(self: *SuggestController, now_ms: i64) !bool {
        if (!self.model_attached or !self.model.hasPendingTrigger()) return false;
        if (!self.host.?.has_editor_focus(self.host.?.context)) {
            self.cancel();
            return false;
        }
        const changed = try self.model.onTick(now_ms);
        if (self.model.isOpen()) self.showWidget() else self.hideWidget();
        return changed;
    }

    /// Allows isolated controller tests to deliver typed line context.
    fn syncOptions(self: *SuggestController) void {
        const host = self.host orelse return;
        if (host.quick_suggestions) |get| self.model.quick_suggestions = get(host.context);
        if (host.quick_suggestions_delay) |get| self.model.quick_suggestions_delay_ms = @max(0, get(host.context));
        if (host.suggest_on_trigger_characters) |get| self.model.suggest_on_trigger_characters = get(host.context);
        if (host.suggest_insert_mode_replace) |get| self.model.insert_mode_replace = get(host.context);
        if (host.show_deprecated) |get| self.model.show_deprecated = get(host.context);
        if (host.suggest_filters) |get| self.model.suggest_filters = get(host.context);
        if (host.suggest_selection) |get| self.model.selection_mode = get(host.context);
        if (host.suggest_show_status_bar) |get| self.widget.setShowStatusBar(get(host.context));
        if (self.mounted_view) |view| {
            const options = view.terminal_view_host;
            self.widget.show_inline_details = options.suggest_show_inline_details;
            self.widget.show_icons = options.suggest_show_icons;
            self.widget.fit_width_to_details = options.suggest_fit_width_to_details;
            self.model.remember_selection = options.suggest_remember_selection;
        }
        if (host.snippet_suggestions) |get| self.model.snippet_policy = get(host.context);
    }

    fn acceptsOnEnter(self: *const SuggestController) bool {
        return if (self.host.?.accept_suggestion_on_enter) |get| get(self.host.?.context) else true;
    }

    fn acceptsOnCommitCharacter(self: *const SuggestController) bool {
        return if (self.host.?.accept_suggestion_on_commit_character) |get| get(self.host.?.context) else true;
    }

    pub fn onTypedCharacter(self: *SuggestController, ch: u8, now_ms: i64) !bool {
        if (!self.model_attached) return false;
        self.syncOptions();
        if (!self.host.?.has_editor_focus(self.host.?.context)) {
            self.cancel();
            return false;
        }
        const changed = try self.model.onTypedCharacter(ch, now_ms);
        if (self.model.isOpen()) self.showWidget() else self.hideWidget();
        return changed;
    }

    fn onWillType(_: []const u8, self: *SuggestController) !void {
        self.syncOptions();
        self.overtyping_capturer.capture(self.editor);
    }

    pub fn onCursorMoved(self: *SuggestController) void {
        if (!self.model_attached) return;
        if (self.model.onCursorMoved()) self.hideWidget();
    }

    /// Returns true when suggest consumed the key.
    pub fn handleKey(self: *SuggestController, event: *ui.KeyEvent, now_ms: i64) !bool {
        const host = self.host orelse return false;
        if (!self.model_attached) return false;
        if (self.choice_active and self.model.isOpen()) {
            switch (event.key) {
                .up => {
                    _ = self.model.move(-1);
                    self.showWidget();
                    return true;
                },
                .down => {
                    _ = self.model.move(1);
                    self.showWidget();
                    return true;
                },
                .enter, .tab => {
                    _ = try self.acceptSelected(false);
                    return true;
                },
                .escape => {
                    self.choice_active = false;
                    self.cancel();
                    return true;
                },
                else => {},
            }
        }
        if (self.hasSnippetSession()) {
            switch (event.key) {
                .tab => {
                    _ = try self.nextSnippetPlaceholder();
                    if (!self.hasSnippetSession()) {
                        self.choice_active = false;
                        self.hideWidget();
                    }
                    host.focus_editor(host.context);
                    self.layoutWidgets();
                    return true;
                },
                .backtab => {
                    _ = try self.previousSnippetPlaceholder();
                    host.focus_editor(host.context);
                    self.layoutWidgets();
                    return true;
                },
                .escape => {
                    if (self.snippetController()) |snippet| snippet.cancel(true);
                    self.choice_active = false;
                    self.hideWidget();
                    self.layoutWidgets();
                    return true;
                },
                else => {},
            }
        }
        if (isCtrlSpace(event)) {
            if (!self.widget.isVisible() and !host.has_editor_focus(host.context)) return false;
            host.focus_editor(host.context);
            if (self.widget.isVisible()) {
                self.widget.toggleDetails();
            } else {
                try self.triggerSuggest(now_ms);
            }
            return true;
        }

        if (!self.model.isOpen()) return false;

        switch (event.key) {
            .escape => {
                self.cancel();
                return true;
            },
            .up => {
                _ = self.model.move(-1);
                self.showWidget();
                return true;
            },
            .down => {
                _ = self.model.move(1);
                self.showWidget();
                return true;
            },
            .page_up => {
                _ = self.model.page(self.widget.visibleRows(), false);
                self.showWidget();
                return true;
            },
            .page_down => {
                _ = self.model.page(self.widget.visibleRows(), true);
                self.showWidget();
                return true;
            },
            .enter => {
                if (!event.mods.shift and !self.acceptsOnEnter()) return false;
                _ = try self.acceptSelected(event.mods.shift);
                return true;
            },
            .tab, .backtab => {
                _ = try self.acceptSelected(event.key == .backtab or event.mods.shift);
                return true;
            },
            .char, .text => {
                if (!event.mods.ctrl and !event.mods.alt and self.acceptsOnCommitCharacter()) {
                    if (keyChar(event)) |ch| {
                        if (ch <= 0x7f and self.model.hasCommitCharacter(@intCast(ch))) {
                            _ = try self.acceptSelected(false);
                            return true;
                        }
                    }
                }
                if (event.mods.ctrl) {
                    const ch = keyChar(event) orelse return false;
                    if (ch == 'n' or ch == 'j') {
                        _ = self.model.move(1);
                        self.showWidget();
                        return true;
                    }
                    if (ch == 'p' or ch == 'k') {
                        _ = self.model.move(-1);
                        self.showWidget();
                        return true;
                    }
                }
                // Typing continues to edit the document and refilter. Return
                // the keyboard to the editor if a mouse click focused the row.
                self.widget.details.widget.focused = false;
                host.focus_editor(host.context);
                return false;
            },
            .left, .right, .home, .end => {
                self.onCursorMoved();
                return false;
            },
            else => {
                self.widget.details.widget.focused = false;
                host.focus_editor(host.context);
                return false;
            },
        }
    }

    pub fn triggerSuggest(self: *SuggestController, now_ms: i64) !void {
        if (!self.model_attached or self.editor.isReadOnly()) return;
        self.syncOptions();
        self.host.?.focus_editor(self.host.?.context);
        _ = try self.model.triggerExplicit(now_ms);
        if (self.model.isOpen()) self.showWidget();
    }

    pub fn selectSuggestion(self: *SuggestController, delta: isize, page: bool) void {
        if (!self.model.isOpen()) return;
        if (page) {
            _ = self.model.page(self.widget.visibleRows(), delta > 0);
        } else {
            _ = self.model.move(delta);
        }
        self.showWidget();
    }

    pub fn cancel(self: *SuggestController) void {
        if (!self.model_attached) return;
        self.overtyping_capturer.unlock();
        self.model.cancel();
        self.model.clear();
        self.hideWidget();
        self.layoutWidgets();
    }

    fn acceptSelected(self: *SuggestController, toggle_mode: bool) !bool {
        const host = self.host orelse return false;
        const selected_item = self.model.selectedItem();
        // Terminal adaptation: accepting resets the suggest session arena,
        // while upstream's JS CompletionItem keeps these strings alive until
        // the command task settles.
        var command_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer command_arena.deinit();
        const completion_command = if (selected_item) |item|
            if (item.command) |command| try cloneCompletionCommand(command_arena.allocator(), command) else null
        else
            null;
        const completion_extension_id = if (selected_item) |item|
            if (item.extension_id) |id| try command_arena.allocator().dupe(u8, id) else null
        else
            null;
        const old_suspend = self.model.suspend_events;
        self.model.suspend_events = true;
        defer self.model.suspend_events = old_suspend;
        const was_choice = self.choice_active;
        if (!was_choice and self.hasSnippetSession()) {
            if (self.model.selectedItem()) |item| {
                if (item.insert_text_rules & @backingInt(completion.CompletionItemInsertTextRule.InsertAsSnippet) != 0) {
                    self.editor.pushUndoStop();
                    try self.snippetController().?.insert(item.insert_text, .{});
                    self.editor.pushUndoStop();
                    self.model.cancel();
                    self.hideWidget();
                    host.focus_editor(host.context);
                    const pending = self.runCompletionCommand(completion_command, completion_extension_id);
                    if (!pending) self.model.clear();
                    try self.maybeShowChoice();
                    self.layoutWidgets();
                    return true;
                }
            }
        }
        if (try self.model.acceptWithMode(toggle_mode)) |_| {
            self.overtyping_capturer.unlock();
            self.hideWidget();
            host.focus_editor(host.context);
            const pending = self.runCompletionCommand(completion_command, completion_extension_id);
            if (!pending) self.model.clear();
            if (was_choice) {
                self.choice_active = false;
                if (self.hasSnippetSession()) _ = try self.nextSnippetPlaceholder();
                try self.maybeShowChoice();
            } else if (self.hasSnippetSession()) {
                try self.maybeShowChoice();
            }
            self.layoutWidgets();
            return true;
        }
        self.cancel();
        return false;
    }

    /// Executes the accepted item's completion command. Returns true when an
    /// asynchronous command task owns the eventual `model.clear()` call.
    fn runCompletionCommand(self: *SuggestController, command: ?completion.CompletionCommand, extension_id: ?[]const u8) bool {
        const value = command orelse return false;
        if (std.mem.eql(u8, value.id, trigger_suggest_action_id)) {
            // Upstream SuggestController._insertSuggestion retriggers the
            // model directly instead of going through the command service.
            _ = self.model.triggerAutoRetrigger(0) catch |err| {
                self.reportCommandError(value.id, extension_id, err);
                return false;
            };
            if (self.model.isOpen() and !self.model.isLoading()) self.showWidget();
            return false;
        }
        const commands = self.host.?.commands orelse return false;
        const command_value = @import("../../../common/languages.zig").Command{
            .id = value.id,
            .title = value.title,
            .arguments = value.arguments,
        };
        if (commands.execute_with_completion) |execute| {
            const task = self.allocator.create(CompletionCommandTask) catch |err| {
                self.reportCommandError(value.id, extension_id, err);
                return false;
            };
            const command_id = self.allocator.dupe(u8, value.id) catch |err| {
                self.allocator.destroy(task);
                self.reportCommandError(value.id, extension_id, err);
                return false;
            };
            const extension_copy: ?[]u8 = if (extension_id) |id| blk: {
                break :blk self.allocator.dupe(u8, id) catch |err| {
                    self.allocator.free(command_id);
                    self.allocator.destroy(task);
                    self.reportCommandError(value.id, extension_id, err);
                    return false;
                };
            } else null;
            task.* = .{
                .controller = self,
                .allocator = self.allocator,
                .command_id = command_id,
                .extension_id = extension_copy,
            };
            self.command_tasks.append(self.allocator, task) catch |err| {
                self.allocator.free(command_id);
                if (extension_copy) |id| self.allocator.free(id);
                self.allocator.destroy(task);
                self.reportCommandError(value.id, extension_id, err);
                return false;
            };
            execute(commands.context, command_value, .{ .context = task, .finish = CompletionCommandTask.complete }) catch |err| {
                // A handler returning an error must not complete the callback.
                if (std.mem.indexOfScalar(*CompletionCommandTask, self.command_tasks.items, task)) |index| {
                    _ = self.command_tasks.orderedRemove(index);
                    self.allocator.free(task.command_id);
                    if (task.extension_id) |id| self.allocator.free(id);
                    self.allocator.destroy(task);
                }
                self.reportCommandError(value.id, extension_id, err);
                return false;
            };
            return true;
        }
        commands.execute(commands.context, command_value) catch |err| {
            self.reportCommandError(value.id, extension_id, err);
            return false;
        };
        return false;
    }

    fn reportCommandError(self: *SuggestController, command_id: []const u8, extension_id: ?[]const u8, err: anyerror) void {
        _ = self;
        if (extension_id) |id| {
            std.log.scoped(.suggest).err("Extension command {s} from {s} failed: {s}", .{ command_id, id, @errorName(err) });
        } else {
            std.log.scoped(.suggest).err("Completion command {s} failed: {s}", .{ command_id, @errorName(err) });
        }
    }

    fn maybeShowChoice(self: *SuggestController) !void {
        self.choice_active = false;
        if (self.snippetController()) |snippet| if (snippet.session) |session| {
            if (session.activeChoice()) |active| {
                var options: std.ArrayList([]const u8) = .empty;
                defer options.deinit(self.allocator);
                for (active.choice.options.items) |option| try options.append(self.allocator, option.value);
                try self.model.showChoice(options.items, active.range);
                self.choice_active = true;
                self.showWidget();
                return;
            }
        };
        if (self.model.isOpen()) {
            self.model.cancel();
            self.hideWidget();
        }
    }

    fn showWidget(self: *SuggestController) void {
        self.overtyping_capturer.lock();
        const anchor = self.model.anchor orelse self.editor.modelCursorPosition();
        self.widget.show(anchor);
        self.editor.setSuggestWidgetVisible(true);
        self.layoutWidgets();
    }

    fn hideWidget(self: *SuggestController) void {
        if (!self.model.isOpen()) self.overtyping_capturer.unlock();
        self.widget.hide();
        self.editor.setSuggestWidgetVisible(false);
        self.layoutWidgets();
    }
};

/// Owns the deferred clear of `SuggestModel._completionDisposables` after an
/// asynchronous completion command settles, mirroring upstream
/// `Promise.all(tasks).finally(() => this.model.clear())`.
const CompletionCommandTask = struct {
    controller: ?*SuggestController,
    allocator: Allocator,
    command_id: []u8,
    extension_id: ?[]u8,

    fn complete(context: *anyopaque, result: ?anyerror) void {
        const self: *CompletionCommandTask = @ptrCast(@alignCast(context));
        const allocator = self.allocator;
        const controller = self.controller;
        self.controller = null;
        if (controller) |owner| {
            if (std.mem.indexOfScalar(*CompletionCommandTask, owner.command_tasks.items, self)) |index| {
                _ = owner.command_tasks.orderedRemove(index);
            }
            if (result) |err| owner.reportCommandError(self.command_id, self.extension_id, err);
            owner.model.clear();
        } else if (result) |err| {
            std.log.scoped(.suggest).warn("Completion command {s} failed after controller disposal: {s}", .{ self.command_id, @errorName(err) });
        }
        allocator.free(self.command_id);
        if (self.extension_id) |id| allocator.free(id);
        allocator.destroy(self);
    }
};

fn cloneCompletionCommand(allocator: Allocator, command: completion.CompletionCommand) Allocator.Error!completion.CompletionCommand {
    return .{
        .id = try allocator.dupe(u8, command.id),
        .title = try allocator.dupe(u8, command.title),
        .arguments = if (command.arguments) |arguments| try cloneCommandValue(allocator, arguments) else null,
    };
}

fn cloneCommandValue(allocator: Allocator, value: std.json.Value) Allocator.Error!std.json.Value {
    return switch (value) {
        .null, .bool, .integer, .float => value,
        .number_string => |text| .{ .number_string = try allocator.dupe(u8, text) },
        .string => |text| .{ .string = try allocator.dupe(u8, text) },
        .array => |array| blk: {
            var copy = std.json.Array.init(allocator);
            try copy.ensureTotalCapacity(array.items.len);
            for (array.items) |item| copy.appendAssumeCapacity(try cloneCommandValue(allocator, item));
            break :blk .{ .array = copy };
        },
        .object => |object| blk: {
            var copy: std.json.ObjectMap = .empty;
            try copy.ensureUnusedCapacity(allocator, object.count());
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                copy.putAssumeCapacity(key, try cloneCommandValue(allocator, entry.value_ptr.*));
            }
            break :blk .{ .object = copy };
        },
    };
}

fn isCtrlSpace(event: *const ui.KeyEvent) bool {
    if (!event.mods.ctrl or event.mods.alt or event.mods.shift) return false;
    return keyChar(event) != null and (keyChar(event).? == ' ' or keyChar(event).? == '@');
}

fn keyChar(event: *const ui.KeyEvent) ?u21 {
    return switch (event.key) {
        .char => |ch| ch,
        .text => |text| if (text.len == 1) text[0] else null,
        else => null,
    };
}

fn widgetTextHeight(context: *anyopaque) usize {
    const self: *SuggestController = @ptrCast(@alignCast(context));
    return self.host.?.text_height(self.host.?.context);
}

fn widgetVisibleRowOf(context: *anyopaque, position: Position) ?usize {
    const self: *SuggestController = @ptrCast(@alignCast(context));
    return self.host.?.visible_row_of(self.host.?.context, position);
}

fn widgetAccept(context: *anyopaque) void {
    const controller: *SuggestController = @ptrCast(@alignCast(context));
    _ = controller.acceptSelected(false) catch false;
}

fn widgetFocusEditor(context: *anyopaque) void {
    const controller: *SuggestController = @ptrCast(@alignCast(context));
    controller.host.?.focus_editor(controller.host.?.context);
}

fn widgetRequestFrame(context: *anyopaque) void {
    const self: *SuggestController = @ptrCast(@alignCast(context));
    self.layoutWidgets();
}

const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const actions = @import("../../../../platform/actions/common/actions.zig");
const clock = @import("../../../../base/common/timeCompat.zig");

const Command = enum { trigger, accept, accept_alternative, cancel, next, previous, next_page, previous_page, toggle_details, toggle_focus };

fn suggestAction(comptime id: []const u8, comptime title: []const u8, comptime operation: Command) actions.Action2 {
    var action = EditorCommand.action(.{ .id = id, .title = title, .precondition = if (operation == .trigger or operation == .accept) &EditorCommand.writable else null }, operation == .trigger or operation == .accept, struct {
        fn run(editor: @import("../../../browser/editorBrowser.zig").ICodeEditor) !void {
            const controller = editor.getContribution(SuggestController) orelse return;
            if (!controller.model_attached) return;
            if (operation != .trigger and !controller.isOpen()) return;
            switch (operation) {
                .trigger => try controller.triggerSuggest(clock.milliTimestamp(controller.editor.clockIo())),
                .accept, .accept_alternative => if (controller.model.selectedItem() != null) {
                    _ = try controller.acceptSelected(operation == .accept_alternative);
                },
                .cancel => controller.cancel(),
                .next => controller.selectSuggestion(1, false),
                .previous => controller.selectSuggestion(-1, false),
                .next_page => controller.selectSuggestion(1, true),
                .previous_page => controller.selectSuggestion(-1, true),
                .toggle_details => controller.widget.toggleDetails(),
                .toggle_focus => {
                    controller.widget.toggleDetailsFocus();
                    if (!controller.widget.details.widget.focused) controller.host.?.focus_editor(controller.host.?.context);
                },
            }
        }
    }.run);
    // Focused suggestion widget already receives Tab/Enter/Escape/arrow keys.
    // Keep these context-dependent commands out of the global palette.
    action.f1 = operation == .trigger;
    return action;
}

pub const editor_actions = [_]actions.Action2{
    suggestAction(trigger_suggest_action_id, "Trigger Suggest", .trigger),
    suggestAction("acceptSelectedSuggestion", "Accept Selected Suggestion", .accept),
    suggestAction("acceptAlternativeSelectedSuggestion", "Accept Alternative Selected Suggestion", .accept_alternative),
    suggestAction("hideSuggestWidget", "Hide Suggest Widget", .cancel),
    suggestAction("selectNextSuggestion", "Select Next Suggestion", .next),
    suggestAction("selectPrevSuggestion", "Select Previous Suggestion", .previous),
    suggestAction("selectNextPageSuggestion", "Select Next Page Suggestion", .next_page),
    suggestAction("selectPrevPageSuggestion", "Select Previous Page Suggestion", .previous_page),
    suggestAction("toggleSuggestionDetails", "Toggle Suggestion Details", .toggle_details),
    suggestAction("toggleSuggestionFocus", "Toggle Suggestion Focus", .toggle_focus),
};

fn viewHost(view: *View, commands: ?@import("../../../common/languages.zig").CommandHost) SuggestControllerHost {
    return .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .focus_editor = viewFocusEditor,
        .has_editor_focus = viewHasEditorFocus,
        .quick_suggestions = viewQuickSuggestions,
        .quick_suggestions_delay = viewQuickSuggestionsDelay,
        .suggest_on_trigger_characters = viewSuggestOnTriggerCharacters,
        .accept_suggestion_on_enter = viewAcceptSuggestionOnEnter,
        .accept_suggestion_on_commit_character = viewAcceptSuggestionOnCommitCharacter,
        .suggest_insert_mode_replace = viewSuggestInsertModeReplace,
        .show_deprecated = viewShowDeprecated,
        .suggest_filters = viewSuggestFilters,
        .suggest_selection = viewSuggestSelection,
        .suggest_show_status_bar = viewSuggestShowStatusBar,
        .snippet_suggestions = viewSnippetSuggestions,
        .commands = commands,
    };
}

fn viewQuickSuggestions(context: *anyopaque) @import("../../../common/config/editorOptions.zig").QuickSuggestionsOptions {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.options.get(.quickSuggestions);
}
fn viewQuickSuggestionsDelay(context: *anyopaque) i32 {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.options.get(.quickSuggestionsDelay);
}
fn viewSuggestOnTriggerCharacters(context: *anyopaque) bool {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.options.get(.suggestOnTriggerCharacters);
}
fn viewAcceptSuggestionOnEnter(context: *anyopaque) bool {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.options.get(.acceptSuggestionOnEnter);
}
fn viewAcceptSuggestionOnCommitCharacter(context: *anyopaque) bool {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.options.get(.acceptSuggestionOnCommitCharacter);
}
fn viewSuggestInsertModeReplace(context: *anyopaque) bool {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.suggestInsertModeReplace();
}
fn viewShowDeprecated(context: *anyopaque) bool {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.options.get(.showDeprecated);
}
fn viewSuggestFilters(context: *anyopaque) @import("../../../browser/config/terminalEditorConfiguration.zig").SuggestFilters {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.suggestFilters();
}
fn viewSuggestSelection(context: *anyopaque) @import("../../../browser/config/terminalEditorConfiguration.zig").SuggestSelection {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.suggestSelection();
}
fn viewSuggestShowStatusBar(context: *anyopaque) bool {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.suggestShowStatusBar();
}
fn viewSnippetSuggestions(context: *anyopaque) @import("../../../common/config/editorOptions.zig").SnippetSuggestions {
    const view: *View = @ptrCast(@alignCast(context));
    return view.terminal_view_host.snippetSuggestions();
}

fn viewTextHeight(context: *anyopaque) usize {
    const view: *View = @ptrCast(@alignCast(context));
    return view.editor.textHeight();
}
fn viewVisibleRowOf(context: *anyopaque, position: Position) ?usize {
    const view: *View = @ptrCast(@alignCast(context));
    return view.visibleRowOf(position);
}
fn viewFocusEditor(context: *anyopaque) void {
    const view: *View = @ptrCast(@alignCast(context));
    view.focusEditor();
}
fn viewHasEditorFocus(context: *anyopaque) bool {
    const view: *View = @ptrCast(@alignCast(context));
    return view.hasEditorFocus();
}

pub fn registerMenus(registry: *actions.MenuRegistry) !void {
    const menu = @import("suggestWidgetStatus.zig").status_bar_menu;
    const Expr = @import("../../../../platform/contextkey/common/contextkey.zig").Expr;
    const Conditions = struct {
        const focused = Expr{ .Defined = "suggestWidgetHasFocusedSuggestion" };
        const unfocused = Expr{ .Not = "suggestWidgetHasFocusedSuggestion" };
        const same_range = Expr{ .Not = "suggestionHasInsertAndReplaceRange" };
        const dual_range = Expr{ .Defined = "suggestionHasInsertAndReplaceRange" };
        const insert_mode = Expr{ .Equals = .{ .key = "suggestionInsertMode", .value = .{ .string = "insert" } } };
        const replace_mode = Expr{ .Equals = .{ .key = "suggestionInsertMode", .value = .{ .string = "replace" } } };
        const simple = Expr{ .And = @constCast(&[_]*const Expr{ &focused, &same_range }) };
        const insert = Expr{ .And = @constCast(&[_]*const Expr{ &focused, &dual_range, &insert_mode }) };
        const replace = Expr{ .And = @constCast(&[_]*const Expr{ &focused, &dual_range, &replace_mode }) };
        const visible = Expr{ .Defined = "suggestWidgetDetailsVisible" };
        const hidden = Expr{ .Not = "suggestWidgetDetailsVisible" };
        const can_resolve = Expr{ .Defined = "suggestionCanResolve" };
        const more = Expr{ .And = @constCast(&[_]*const Expr{ &hidden, &can_resolve }) };
        const less = Expr{ .And = @constCast(&[_]*const Expr{ &visible, &can_resolve }) };
    };
    try registry.appendMenuItem(menu, .{ .command = .{ .id = "selectNextSuggestion", .title = "Select" }, .when = &Conditions.unfocused, .group = "left" });
    try registry.appendMenuItem(menu, .{ .command = .{ .id = "acceptSelectedSuggestion", .title = "Insert" }, .when = &Conditions.simple, .group = "left", .order = 1 });
    try registry.appendMenuItem(menu, .{ .command = .{ .id = "acceptSelectedSuggestion", .title = "Insert" }, .when = &Conditions.insert, .group = "left", .order = 1 });
    try registry.appendMenuItem(menu, .{ .command = .{ .id = "acceptSelectedSuggestion", .title = "Replace" }, .when = &Conditions.replace, .group = "left", .order = 1 });
    try registry.appendMenuItem(menu, .{ .command = .{ .id = "acceptAlternativeSelectedSuggestion", .title = "Replace" }, .when = &Conditions.insert, .group = "left", .order = 2 });
    try registry.appendMenuItem(menu, .{ .command = .{ .id = "acceptAlternativeSelectedSuggestion", .title = "Insert" }, .when = &Conditions.replace, .group = "left", .order = 2 });
    try registry.appendMenuItem(menu, .{ .command = .{ .id = "toggleSuggestionDetails", .title = "Show More" }, .when = &Conditions.more, .group = "right", .order = 1 });
    try registry.appendMenuItem(menu, .{ .command = .{ .id = "toggleSuggestionDetails", .title = "Show Less" }, .when = &Conditions.less, .group = "right", .order = 1 });
}
