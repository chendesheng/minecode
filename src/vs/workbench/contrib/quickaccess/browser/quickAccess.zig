// TUI quick-open service: the terminal workbench side of
// `src/vs/workbench/browser/quickaccess.ts` and the quick-input host.
//
// The terminal host supplies window bindings for the provider descriptors.
// The controller instantiates providers on demand and owns their lifetimes.
// The host owns the symbol registry, file-search worker and terminal
// widget. Document listeners handle visible picker input. `Ctrl-P` opens
// Go to File; typing `>` switches to the command palette; `Alt-P` opens the
// command palette directly. While a picker is open, `Ctrl-N`/`Ctrl-P` select
// the next/previous item (the terminal form of the macOS quick-pick bindings;
// the widget handles them). A plain terminal sends the same byte for Ctrl-P
// and Ctrl-Shift-P, so the latter cannot be used.
//
// File search is asynchronous: `showFilePicker` starts one `rg --files`
// session in `FileSearchWorker`. Worker completion wakes the window queue,
// and the provider only copies owned results into the picker arena. An outside click
// hides the picker and is consumed instead of being replayed to the widget
// underneath.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const workspace_context = @import("../../../services/workspaces/common/workspaceContextService.zig");
const WorkspaceContextService = workspace_context.WorkspaceContextService;
const history_mod = @import("../../../services/history/browser/historyService.zig");
const HistoryService = history_mod.HistoryService;
const commands_mod = @import("../../../browser/commands.zig");
const CommandRegistry = commands_mod.CommandRegistry;
const file_search_worker_mod = @import("../../../services/search/node/fileSearchWorker.zig");
const FileSearchWorker = file_search_worker_mod.FileSearchWorker;
const search_common = @import("../../../services/search/common/search.zig");
const glob = @import("../../../../base/common/glob.zig");
const filters = @import("../../../../base/common/filters.zig");
const time_compat = @import("../../../../base/common/timeCompat.zig");
const anything = @import("../../search/browser/anythingQuickAccess.zig");
const RecentFile = anything.RecentFile;
const FileMatch = anything.FileMatch;
const commands_quick_access = @import("./commandsQuickAccess.zig");
const CommandsQuickAccessProvider = commands_quick_access.CommandsQuickAccessProvider;
const platform_commands_quick_access = @import("../../../../platform/quickinput/browser/commandsQuickAccess.zig");
const quick_access = @import("../../../../platform/quickinput/common/quickAccess.zig");
const Registry = quick_access.Registry;
const controller_mod = @import("../../../../platform/quickinput/browser/quickAccess.zig");
const QuickAccessController = controller_mod.QuickAccessController;
const quick_input_service_mod = @import("../../../../platform/quickinput/browser/quickInputService.zig");
const QuickInputService = quick_input_service_mod.QuickInputService;
const QuickPick = @import("../../../../platform/quickinput/browser/quickInput.zig").QuickPick;
const quick_input = @import("../../../../platform/quickinput/common/quickInput.zig");
const QuickPickItem = quick_input.QuickPickItem;
const widget_mod = @import("../../../../platform/quickinput/browser/quickInputList.zig");
const theme_colors_mod = @import("../../../browser/themeColors.zig");
const file_icon_mod = @import("../../../services/themes/browser/fileIconThemeData.zig");
const QuickPickWidget = widget_mod.QuickPickWidget;

fn resolveStyles(palette: ?*const theme_colors_mod.ThemeColors) widget_mod.Styles {
    var styles = widget_mod.Styles{};
    const colors = palette orelse return styles;
    styles.background = colors.colorOr("quickInput.background", styles.background);
    styles.foreground = colors.colorOr("quickInput.foreground", styles.foreground);
    styles.dim_foreground = colors.colorOr("descriptionForeground", styles.dim_foreground);
    styles.active_background = colors.colorOr("quickInputList.focusBackground", styles.active_background);
    styles.hover_background = colors.colorOr("list.hoverBackground", styles.hover_background);
    styles.focus_border = colors.colorOr("focusBorder", styles.focus_border);
    styles.widget_border = colors.colorOr("widget.border", styles.widget_border);
    styles.input_background = colors.colorOr("input.background", styles.background);
    styles.badge_background = colors.colorOr("badge.background", styles.badge_background);
    styles.badge_foreground = colors.colorOr("badge.foreground", styles.badge_foreground);
    styles.button_background = colors.colorOr("button.background", styles.button_background);
    styles.button_hover_background = colors.colorOr("button.hoverBackground", styles.button_hover_background);
    styles.button_foreground = colors.colorOr("button.foreground", styles.button_foreground);
    styles.hover_widget_background = colors.colorOr("editorHoverWidget.background", styles.hover_widget_background);
    styles.hover_widget_foreground = colors.colorOr("editorHoverWidget.foreground", styles.foreground);
    styles.picker_group_border = colors.colorOr("pickerGroup.border", styles.dim_foreground);
    styles.keybinding_background = colors.colorOr("keybindingLabel.background", styles.keybinding_background);
    styles.keybinding_foreground = colors.colorOr("keybindingLabel.foreground", styles.foreground);
    styles.progress_background = colors.colorOr("progressBar.background", styles.progress_background);
    styles.scrollbar_active_background = colors.colorOr("scrollbarSlider.activeBackground", styles.scrollbar_active_background);
    styles.scrollbar_hover_background = colors.colorOr("scrollbarSlider.hoverBackground", styles.scrollbar_hover_background);
    styles.scrollbar_background = colors.colorOr("scrollbarSlider.background", styles.scrollbar_background);
    return styles;
}

fn fileIconFor(theme: file_icon_mod.FileIconThemeData, name: []const u8) ?widget_mod.FileIcon {
    const icon = theme.forFile(name, null) orelse return null;
    return .{ .glyph = icon.glyph, .color = icon.color };
}

fn resolveFileIcon(context: *anyopaque, name: []const u8) ?widget_mod.FileIcon {
    const self: *QuickAccessService = @ptrCast(@alignCast(context));
    return fileIconFor(self.file_icons.*, name);
}

test "quick access: resolves picker styles and themed/fallback file icons" {
    const allocator = std.testing.allocator;
    const color_theme = @import("../../../services/themes/common/colorThemeData.zig");
    const color_utils = @import("../../../../platform/theme/common/colorUtils.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "vs-dark", &.{
        .{ "quickInput.background", "#101112" },
        .{ "quickInput.foreground", "#d2d3d4" },
        .{ "quickInputList.focusBackground", "#151617" },
        .{ "list.hoverBackground", "#1f2021" },
        .{ "focusBorder", "#292a2b" },
    });
    defer theme.deinit();
    const palette = theme_colors_mod.ThemeColors.init(theme);
    const styles = resolveStyles(&palette);
    try std.testing.expectEqual(ui.Color{ .r = 0x10, .g = 0x11, .b = 0x12 }, styles.background);
    try std.testing.expectEqual(ui.Color{ .r = 0xd2, .g = 0xd3, .b = 0xd4 }, styles.foreground);
    try std.testing.expectEqual(ui.Color{ .r = 0x15, .g = 0x16, .b = 0x17 }, styles.active_background);
    try std.testing.expectEqual(ui.Color{ .r = 0x1f, .g = 0x20, .b = 0x21 }, styles.hover_background);
    try std.testing.expectEqual(ui.Color{ .r = 0x29, .g = 0x2a, .b = 0x2b }, styles.focus_border);

    var icon_json = try std.json.parseFromSlice(
        std.json.Value,
        allocator,
        "{\"iconDefinitions\":{\"_c_sharp\":{\"fontColor\":\"#68217a\"}},\"fileExtensions\":{\"cs\":\"_c_sharp\"}}",
        .{},
    );
    defer icon_json.deinit();
    const themed = file_icon_mod.FileIconThemeData{ .theme = icon_json.value, .foreground = .{ .r = 200, .g = 200, .b = 200 } };
    const themed_icon = fileIconFor(themed, "Program.cs").?;
    try std.testing.expectEqual(@as(u21, 0xE648), themed_icon.glyph);
    try std.testing.expectEqual(ui.Color{ .r = 0x68, .g = 0x21, .b = 0x7a }, themed_icon.color);
    try std.testing.expectEqual(@as(u21, 0xF15B), fileIconFor(.{}, "Program.cs").?.glyph);
    try std.testing.expect(fileIconFor(.{ .disabled = true }, "Program.cs") == null);
}

fn keycaps(arena: Allocator, binding: @import("../../../../base/common/keybindings.zig").ResolvedKeybinding) ![]const []const u8 {
    const labels = @import("../../../../base/common/keybindingLabels.zig").UILabelProvider.labelsFor(@import("../../../services/keybinding/browser/keybindingService.zig").bindingOS());
    var keys: std.ArrayList([]const u8) = .empty;
    for (binding.getChords()) |chord| {
        if (chord.ctrl_key) try keys.append(arena, labels.ctrl_key);
        if (chord.shift_key) try keys.append(arena, labels.shift_key);
        if (chord.alt_key) try keys.append(arena, labels.alt_key);
        if (chord.meta_key) try keys.append(arena, labels.meta_key);
        if (chord.key_label) |key| {
            if (key.len != 0) try keys.append(arena, try arena.dupe(u8, key));
        }
    }
    return keys.items;
}

const dispatch = @import("../../../../base/common/windowDispatch.zig");

pub const Host = struct {
    workspace_symbols: ?@import("../../search/common/search.zig").WorkspaceSymbolRegistryRef = null,
    window: ?*dispatch.Queue = null,
    configuration: ?*const @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService = null,
    editor_service: ?*const @import("../../../services/editor/common/editorService.zig").IEditorService = null,
    preferences: ?*const @import("../../../services/preferences/common/preferences.zig").IPreferencesService = null,
    code_editors: ?*const @import("../../../../editor/browser/services/codeEditorService.zig").ICodeEditorService = null,
    keybindings: ?*@import("../../../services/keybinding/browser/keybindingService.zig").WindowKeybindings = null,
    context: *anyopaque,
    open_file: ?*const fn (context: *anyopaque, path: []const u8) anyerror!void = null,
    report_error: *const fn (context: *anyopaque, message: []const u8) void,
    layout_service: ?@import("../../../../platform/layout/browser/layoutService.zig").ILayoutService = null,
};

pub const Options = struct {
    /// Injectable ripgrep executable for tests.
    rg_path: []const u8 = "rg",
};

pub const QuickAccessService = struct {
    file_icons: *const file_icon_mod.FileIconThemeData = &.{},
    allocator: Allocator,
    io: Io,
    workspace: *WorkspaceContextService,
    history: *HistoryService,
    commands: *CommandRegistry,
    host: Host,
    file_search: *FileSearchWorker,
    file_results: dispatch.Task,
    animation: dispatch.Task,
    file_session_active: bool = false,
    registry: Registry,
    controller: *QuickAccessController,
    widget: *QuickPickWidget,
    command_bindings: @import("quickAccess.contribution.zig").Commands,
    search_bindings: @import("../../search/browser/searchQuickAccess.contribution.zig").Search,
    input: *QuickInputService,
    quick_input_context: ?@import("../../../services/quickinput/browser/quickInputService.zig").QuickInputContext,
    on_show: @import("../../../../base/common/event.zig").Emitter(void),
    on_hide: @import("../../../../base/common/event.zig").Emitter(void),
    ui_window: ?*ui.Window = null,
    layout_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    workspace_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    recent_history_listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,

    pub fn init(
        allocator: Allocator,
        io: Io,
        workspace: *WorkspaceContextService,
        history: *HistoryService,
        commands: *CommandRegistry,
        host: Host,
    ) !*QuickAccessService {
        return initWithOptions(allocator, io, workspace, history, commands, host, .{});
    }

    pub fn initWithOptions(
        allocator: Allocator,
        io: Io,
        workspace: *WorkspaceContextService,
        history: *HistoryService,
        commands: *CommandRegistry,
        host: Host,
        options: Options,
    ) !*QuickAccessService {
        const self = try allocator.create(QuickAccessService);
        errdefer allocator.destroy(self);
        self.* = undefined;
        self.allocator = allocator;
        self.io = io;
        self.workspace = workspace;
        self.history = history;
        self.commands = commands;
        self.host = host;
        self.file_session_active = false;
        self.ui_window = null;
        self.layout_listener = null;
        self.workspace_listener = null;
        self.recent_history_listener = null;
        self.on_show = .init(allocator);
        errdefer self.on_show.deinit();
        self.on_hide = .init(allocator);
        errdefer self.on_hide.deinit();

        self.animation = .{ .queue = host.window, .context = self, .run = animationFrame };
        self.file_results = .{ .queue = host.window, .context = self, .run = fileSearchChanged, .progress = true };
        self.file_search = try FileSearchWorker.init(allocator, .{ .rg_path = options.rg_path, .on_change = .{ .context = self, .notify = fileSearchReady } });
        errdefer self.file_search.deinit();

        self.widget = try QuickPickWidget.init(allocator);
        errdefer self.widget.deinit();
        self.widget.description_hover.bind(host.window, host.configuration);
        self.widget.on_action = triggerAction;
        self.widget.action_context = self;
        self.widget.file_icon_provider = .{ .context = self, .resolve = resolveFileIcon };

        self.registry = Registry.init(allocator);
        errdefer self.registry.deinit();

        self.search_bindings = .{ .window = host.window, .editors = host.editor_service, .symbols = host.workspace_symbols, .source = .{
            .context = self,
            .start = sourceStart,
            .request = sourceRequest,
            .has_result = sourceHasResult,
            .is_indexing = sourceIsIndexing,
            .recent = sourceRecent,
            .search = sourceSearch,
        }, .open_file = .{
            .context = self,
            .open = openFile,
            .on_error = reportError,
        } };
        try self.search_bindings.register(&self.registry);
        self.command_bindings = .{
            .source = commands.source(),
            .executor = .{
                .context = self,
                .execute = executeCommand,
                .lookup_keycaps = lookupKeycaps,
                .on_error = reportError,
            },
        };
        try self.command_bindings.register(&self.registry);

        self.controller = try QuickAccessController.init(allocator, if (host.window) |window| window.io else io, &self.registry, .{
            .context = self,
            .show = presenterShow,
            .hide = presenterHide,
        });
        errdefer self.controller.deinit();
        self.controller.error_context = self;
        self.controller.on_error = reportError;

        self.input = try QuickInputService.init(allocator, if (host.window) |window| window.io else io, .{
            .context = self,
            .show = presenterInputShow,
            .hide = presenterInputHide,
        });
        errdefer self.input.deinit();
        self.input.error_context = self;
        self.input.on_error = reportError;
        self.quick_input_context = null;
        if (commands.context_keys) |keys| {
            self.input.context_key_service = keys;
            self.quick_input_context = try @import("../../../services/quickinput/browser/quickInputService.zig").QuickInputContext.init(keys);
            try self.quick_input_context.?.registerListeners(self.interface());
        }
        self.workspace_listener = try workspace.on_did_change_workspace_folders.listenDisposable(self, onWorkspaceChanged);
        self.recent_history_listener = try history.on_did_change_recent.listenDisposable(self, onRecentHistoryChanged);
        errdefer if (self.recent_history_listener) |listener| listener.dispose();
        if (host.layout_service) |layout| {
            self.layout_listener = try layout.on_did_layout_main_container.listenDisposable(self, onLayoutChanged);
        }

        return self;
    }

    // QuickInputController owns the focused input and list while visible.
    // Document capture also receives outside clicks, after window dialogs
    // and context menus have had an opportunity to cancel the event.
    fn listeners(self: *QuickAccessService) ui.Listener {
        return .{
            .context = self,
            .capture = true,
            .key_down = onKeyDown,
            .mouse_down = onMouse,
            .mouse_up = onMouse,
            .mouse_move = onMouse,
            .click = onMouse,
            .dblclick = onMouse,
            .wheel = onMouse,
        };
    }

    fn onKeyDown(context: ?*anyopaque, event: *ui.KeyEvent) void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context.?));
        if (event.default_prevented or !self.isOpen()) return;
        event.stopImmediatePropagation();
        event.preventDefault();
        // The terminal InputBox consumes unknown chords at target. Offer the
        // configured Quit binding to the resolver once during capture. Keep
        // Ctrl+P and other picker navigation local.
        if (self.host.keybindings) |owner| if (owner.get() catch null) |bindings| {
            if (bindings.softDispatch(event.*).commandId) |id| {
                if (std.mem.eql(u8, id, "workbench.action.quit")) {
                    _ = bindings.dispatch(event.*);
                    return;
                }
            }
        };
        _ = self.handleKey(event);
    }

    fn onMouse(context: ?*anyopaque, event: *ui.MouseEvent) void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context.?));
        if (event.default_prevented or !self.isOpen()) return;
        // Scrollbar drag/track/wheel events belong to the list ScrollView.
        if (self.widget.handlesScrollbarEvent(event)) {
            if (event.kind == .move) self.widget.over_list = true;
            return;
        }
        if (self.handleMouse(event)) {
            event.stopImmediatePropagation();
            event.preventDefault();
        }
        if (self.ui_window) |window| window.pointer = self.pointerAt(event.x, event.y);
    }

    fn detachWindow(self: *QuickAccessService) void {
        if (self.ui_window) |window| _ = window.document().removeEventListener(self.listeners());
        self.animation.schedule(null);
        self.ui_window = null;
    }

    pub fn attachWindow(self: *QuickAccessService, win: *ui.Window) !void {
        self.detachWindow();
        try win.document().addEventListener(self.listeners());
        self.ui_window = win;
        errdefer self.detachWindow();
        if (self.isOpen()) self.refreshPresentation();
    }

    fn applyWidgetOptions(self: *QuickAccessService) void {
        if (self.ui_window) |win| self.widget.caps = if (win.cellBorders()) win.border_capabilities else .{};
        const groups = @import("../../../services/editor/common/editorGroupsService.zig");
        self.widget.open_to_bottom = groups.preferredSideBySideGroupDirection(if (self.host.configuration) |service| service.* else null) == .DOWN;
    }

    fn onLayoutChanged(_: @import("../../../../platform/layout/browser/layoutService.zig").Dimension, self: *QuickAccessService) !void {
        self.refreshPresentation();
    }

    fn refreshPresentation(self: *QuickAccessService) void {
        const window = self.ui_window orelse return;
        self.renderForPresentation();
        window.requestPresentation();
    }

    pub fn renderForPresentation(self: *QuickAccessService) void {
        if (self.ui_window == null) return;
        const layout = self.host.layout_service orelse return;
        const container = layout.activeContainer() orelse return;
        self.applyWidgetOptions();
        self.render(container) catch |err| {
            self.host.report_error(self.host.context, @errorName(err));
        };
    }

    pub fn deinit(self: *QuickAccessService) void {
        if (self.workspace_listener) |listener| listener.dispose();
        self.workspace_listener = null;
        if (self.recent_history_listener) |listener| listener.dispose();
        self.recent_history_listener = null;
        if (self.layout_listener) |listener| listener.dispose();
        self.layout_listener = null;
        self.detachWindow();
        if (self.quick_input_context) |*context| context.dispose();
        self.input.deinit();
        self.controller.deinit();
        self.on_show.deinit();
        self.on_hide.deinit();
        self.registry.deinit();
        self.widget.deinit();
        self.file_search.deinit();
        self.file_results.schedule(null);
        self.animation.schedule(null);
        self.allocator.destroy(self);
    }

    pub fn setThemeColors(self: *QuickAccessService, palette: ?*const theme_colors_mod.ThemeColors) void {
        self.widget.setStyles(resolveStyles(palette));
        self.widget.icon_presenter = if (palette) |value| value.icons else null;
        if (self.isOpen()) self.refreshPresentation();
    }

    /// Refresh the file-icon presentation used by the open picker.
    pub fn onFileIconThemeChanged(self: *QuickAccessService) !void {
        self.widget.dom_dirty = true;
        if (self.isOpen()) self.refreshPresentation();
    }

    pub fn setWorkspace(self: *QuickAccessService, workspace: *WorkspaceContextService) !void {
        if (self.workspace != workspace) {
            if (self.workspace_listener) |listener| listener.dispose();
            self.workspace_listener = null;
            self.workspace = workspace;
            self.workspace_listener = try workspace.on_did_change_workspace_folders.listenDisposable(self, onWorkspaceChanged);
        }
        try onWorkspaceChanged(.{}, self);
    }

    fn onWorkspaceChanged(_: workspace_context.WorkspaceFoldersChangeEvent, self: *QuickAccessService) !void {
        self.endFileSession();
        if (self.input.isVisible()) self.input.hide();
        // Picker items borrow the worker result; drop them before the next
        // session frees it.
        if (self.controller.isVisible()) self.controller.pickerRef().clearItems();
        if (self.isFilePickerActive()) self.startFileSession();
        if (self.controller.isVisible()) {
            try self.controller.refresh();
            self.refreshPresentation();
        }
    }

    fn onRecentHistoryChanged(_: void, self: *QuickAccessService) !void {
        if (!self.isFilePickerActive()) return;
        try self.controller.refresh();
        self.refreshPresentation();
    }

    /// Ends a running listing so the old workspace can be released. The
    /// workbench calls this before replacing the workspace context.
    pub fn endFileSession(self: *QuickAccessService) void {
        if (!self.file_session_active) return;
        self.file_session_active = false;
        self.file_search.endSession();
    }

    pub fn isOpen(self: *const QuickAccessService) bool {
        return self.input.isVisible() or self.controller.isVisible();
    }

    pub fn isPickOpen(self: *const QuickAccessService) bool {
        return self.input.isVisible();
    }

    pub fn inputService(self: *QuickAccessService) *QuickInputService {
        return self.input;
    }

    pub fn interface(self: *QuickAccessService) quick_input.IQuickInputService {
        return .{
            .quick_access = .{ .context = self, .show_fn = showQuickAccess, .pick_file_fn = pickFile },
            .context = self.input,
            .pick_fn = pick,
            .input_fn = promptInput,
            .show_session_fn = showSession,
            .update_session_fn = updateSession,
            .hide_session_fn = hideSession,
            .on_show = &self.on_show,
            .on_hide = &self.on_hide,
        };
    }

    fn showSession(context: *anyopaque, options: quick_input.SessionOptions, callbacks: quick_input.SessionCallbacks) !void {
        const input: *QuickInputService = @ptrCast(@alignCast(context));
        try input.showSession(options, callbacks);
    }

    fn updateSession(context: *anyopaque, owner: *anyopaque, update: quick_input.SessionUpdate) !bool {
        const input: *QuickInputService = @ptrCast(@alignCast(context));
        return input.updateSession(owner, update);
    }

    fn hideSession(context: *anyopaque, owner: *anyopaque) void {
        const input: *QuickInputService = @ptrCast(@alignCast(context));
        input.hideSession(owner);
    }

    fn promptInput(context: *anyopaque, placeholder: []const u8, handler: quick_input.InputResultHandler, handler_context: *anyopaque) !void {
        const input: *QuickInputService = @ptrCast(@alignCast(context));
        try input.input(placeholder, handler, handler_context);
    }

    fn pick(context: *anyopaque, items: []const QuickPickItem, options: quick_input.IPickOptions, handler: quick_input.PickResultHandler, handler_context: *anyopaque) anyerror!void {
        const input: *QuickInputService = @ptrCast(@alignCast(context));
        try input.pick(items, options, handler, handler_context);
    }

    fn pickFile(context: *anyopaque, callback: @import("../../../../platform/quickinput/common/quickAccess.zig").PickCallback) !void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        self.controller.hide();
        try self.showFilePicker();
        self.controller.pick_callback = callback;
        const picker = self.controller.pickerRef();
        if (picker.rows.items.len > 1) picker.setActiveIndex(picker.rows.items[1]);
    }

    fn showQuickAccess(context: *anyopaque, value: []const u8) anyerror!void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        if (value.len == 0) return self.showFilePicker();
        if (self.input.isVisible()) self.input.hide();
        try self.controller.show(value, .{});
    }

    pub fn showFilePicker(self: *QuickAccessService) !void {
        if (self.input.isVisible()) self.input.hide();
        self.startFileSession();
        self.controller.show("", .{}) catch |err| {
            self.endFileSession();
            return err;
        };
    }

    pub fn commandsProvider(self: *QuickAccessService) !*CommandsQuickAccessProvider {
        const descriptor = self.registry.getQuickAccessProvider(CommandsQuickAccessProvider.PREFIX) orelse return error.QuickAccessUnavailable;
        if (descriptor.context != @as(*anyopaque, @ptrCast(&self.command_bindings))) return error.QuickAccessUnavailable;
        const provider = try self.controller.getOrInstantiateProvider(CommandsQuickAccessProvider.PREFIX) orelse return error.QuickAccessUnavailable;
        return @ptrCast(@alignCast(provider.context));
    }

    pub fn showCommandPicker(self: *QuickAccessService) !void {
        try self.interface().quick_access.show(CommandsQuickAccessProvider.PREFIX);
    }

    pub fn handleKey(self: *QuickAccessService, event: *ui.KeyEvent) bool {
        if (self.input.isVisible()) {
            _ = self.widget.handleKey(self.input.pickerRef(), event);
            self.refreshPresentation();
            return true;
        }
        if (!self.controller.isVisible()) return false;

        const picker = self.controller.pickerRef();
        // Navigation (Ctrl-N/Ctrl-P, arrows, pages) belongs to the widget so
        // the file picker, the command palette and the one-shot pickers all
        // share it. Only swallow the alternate command-palette chord here.
        if (isCtrlShiftChar(event, 'p') or isAltChar(event, 'p')) return true;

        _ = self.widget.handleKey(picker, event);
        self.refreshPresentation();
        return true;
    }

    pub fn handleMouse(self: *QuickAccessService, event: *ui.MouseEvent) bool {
        if (self.input.isVisible()) {
            const handled = self.handlePickMouse(event, self.input.pickerRef());
            if (handled) self.refreshPresentation();
            return handled;
        }
        if (!self.controller.isVisible()) return false;
        const handled = self.handlePickMouse(event, self.controller.pickerRef());
        if (handled) self.refreshPresentation();
        return handled;
    }

    /// The pointer shape over the visible picker: text over the input row,
    /// a hand over item rows, default elsewhere.
    pub fn pointerAt(self: *const QuickAccessService, x: usize, y: usize) ui.Pointer {
        if (self.input.isVisible()) return self.widget.pointerAt(self.input.pickerRef(), x, y);
        if (!self.controller.isVisible()) return .default;
        return self.widget.pointerAt(self.controller.pickerRef(), x, y);
    }

    fn handlePickMouse(
        self: *QuickAccessService,
        event: *ui.MouseEvent,
        picker: *QuickPick,
    ) bool {
        const layout = self.widget.layout;
        const inside = event.x >= layout.x and
            event.x < layout.x + layout.width and
            event.y >= layout.y and
            event.y < layout.y + layout.height;
        if (!inside) {
            if (self.widget.drag != null) return self.widget.handleMouse(picker, event);
            self.widget.leaveList();
            if (!picker.ignore_focus_out and (event.kind == .down or event.kind == .click)) picker.hide();
            return true;
        }
        return self.widget.handleMouse(picker, event);
    }

    fn fileSearchReady(context: *anyopaque) void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        self.file_results.post();
    }

    fn fileSearchChanged(context: *anyopaque, _: i64, _: bool) bool {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        if (self.input.isVisible() or !self.isFilePickerActive()) return false;
        const picker = self.controller.pickerRef();
        const filter = std.mem.trim(u8, picker.value.items, " \t");
        const result_ready = filter.len != 0 and self.file_search.hasResult(filter);
        const was_busy = picker.busy;
        if (result_ready) {
            self.controller.refresh() catch |err| self.host.report_error(self.host.context, @errorName(err));
            self.refreshPresentation();
        }
        picker.setBusy(self.file_search.isBusy());
        self.refreshPresentation();
        return result_ready or was_busy != picker.busy;
    }

    fn visiblePicker(self: *QuickAccessService) ?*QuickPick {
        if (self.input.isVisible()) return self.input.pickerRef();
        return if (self.controller.isVisible()) self.controller.pickerRef() else null;
    }

    fn animationFrame(context: *anyopaque, _: i64, _: bool) bool {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        self.refreshPresentation();
        return self.visiblePicker() != null;
    }

    pub fn render(self: *QuickAccessService, parent: *ui.Node) !void {
        const picker = self.visiblePicker() orelse {
            self.animation.schedule(null);
            return;
        };
        const now = time_compat.milliTimestamp(if (self.animation.queue) |queue| queue.io else self.io);
        _ = try self.widget.render(parent, picker, now);
        const limit = std.math.maxInt(i32);
        const delay = self.widget.animationTimeout(picker, now, limit);
        self.animation.schedule(if (delay < limit) now + delay else null);
    }

    fn isFilePickerActive(self: *const QuickAccessService) bool {
        return self.controller.isVisible() and self.controller.active_prefix.len == 0;
    }

    fn presenterInputShow(context: *anyopaque, picker: *QuickPick) anyerror!void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        try self.showWidget(picker);
    }

    fn showWidget(self: *QuickAccessService, picker: *QuickPick) !void {
        self.widget.resetInteraction();
        self.applyWidgetOptions();
        if (self.host.layout_service) |layout| {
            if (layout.activeContainer()) |parent| {
                try self.widget.renderForShow(parent, picker, time_compat.milliTimestamp(self.io));
            }
        }
        if (self.ui_window) |window| window.requestPresentation();
        // A terminal has no browser cursor update when the overlay appears.
        // A stationary pointer must not keep highlighting the covered view.
        if (self.ui_window) |window| {
            window.pointer = .default;
            _ = window.clearHover();
        }
        try self.input.setContextKey(picker.context_key);
        try self.on_show.fire({});
        if (self.widget.controller.visible and self.visiblePicker() == picker) self.widget.updateFocus(picker, true);
    }

    fn didHide(self: *QuickAccessService) void {
        self.animation.schedule(null);
        self.widget.description_hover.hide();
        if (self.widget.controller.hide()) {
            if (self.host.layout_service) |layout| layout.focus();
        }
        self.input.resetContextKeys();
        self.on_hide.fire({}) catch {};
        if (self.ui_window) |window| window.requestPresentation();
    }

    fn presenterInputHide(context: *anyopaque) void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        if (self.visiblePicker()) |picker| {
            self.input.setContextKey(picker.context_key) catch |err| self.host.report_error(self.host.context, @errorName(err));
        } else self.didHide();
    }

    // File source callbacks -------------------------------------------------

    fn sourceStart(context: *anyopaque) void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        self.startFileSession();
    }

    fn sourceRequest(context: *anyopaque, filter: []const u8) void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        self.file_search.request(filter) catch |err| {
            self.host.report_error(self.host.context, @errorName(err));
        };
    }

    fn sourceHasResult(context: *anyopaque, filter: []const u8) bool {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        return self.file_search.hasResult(filter);
    }

    fn sourceIsIndexing(context: *anyopaque) bool {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        return self.file_search.isBusy();
    }

    fn sourceRecent(context: *anyopaque, allocator: Allocator) anyerror![]RecentFile {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        return recentFilesForWorkspace(allocator, self.workspace, self.history.getHistory());
    }

    fn sourceSearch(
        context: *anyopaque,
        filter: []const u8,
        max_results: usize,
        allocator: Allocator,
    ) anyerror![]FileMatch {
        _ = max_results;
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        var result = self.file_search.takeResultFor(filter, 0) orelse return allocator.alloc(FileMatch, 0);
        defer result.deinit();
        if (result.error_message) |message| {
            self.host.report_error(self.host.context, message);
        }
        const matches = try allocator.alloc(FileMatch, result.matches.len);
        for (result.matches, 0..) |match, index| {
            matches[index] = .{
                .path = try allocator.dupe(u8, match.path),
                .label = try allocator.dupe(u8, match.label),
                .description = try allocator.dupe(u8, match.description),
                .label_matches = try allocator.dupe(filters.Match, match.label_matches),
                .description_matches = try allocator.dupe(filters.Match, match.description_matches),
            };
        }
        return matches;
    }

    fn startFileSession(self: *QuickAccessService) void {
        if (self.file_session_active) return;

        var folders: std.ArrayList(search_common.FolderInfo) = .empty;
        defer folders.deinit(self.allocator);
        const workspace_folders = self.workspace.getWorkspace().folders.items;
        for (workspace_folders) |folder| {
            folders.append(self.allocator, .{ .resource = folder.resource, .name = folder.name }) catch {
                self.host.report_error(self.host.context, "OutOfMemory");
                return;
            };
        }

        const QueryBuilder = @import("../../../services/search/common/queryBuilder.zig").QueryBuilder;
        const config = self.host.configuration;
        const excludes: []glob.ExcludeEntry = if (config) |service|
            QueryBuilder.getExcludesForFolder(self.allocator, service.*) catch &.{}
        else
            &.{};
        defer search_common.freeExcludes(self.allocator, excludes);
        const settings = if (config) |service| QueryBuilder.fileSearchSettings(service.*) else search_common.FileSearchSettings{};

        self.file_search.beginSession(folders.items, excludes, settings) catch |err| {
            self.host.report_error(self.host.context, @errorName(err));
            return;
        };
        self.file_session_active = true;
    }

    fn openFile(context: *anyopaque, path: []const u8) anyerror!void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        if (self.host.editor_service) |service| return service.requestOpenEditor(path, .{}, .active);
        if (self.host.open_file) |open| return open(self.host.context, path);
    }

    fn lookupKeycaps(context: *anyopaque, arena: Allocator, id: []const u8) anyerror![]const []const u8 {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        const bindings = self.host.keybindings orelse return &.{};
        const binding = try bindings.lookupKeybinding(arena, id) orelse return &.{};
        return keycaps(arena, binding);
    }

    fn triggerAction(context: *anyopaque, picker: *QuickPick, index: usize, action: widget_mod.ItemAction) void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        self.runAction(picker, index, action) catch |err| self.host.report_error(self.host.context, @errorName(err));
    }

    fn runAction(self: *QuickAccessService, picker: *QuickPick, index: usize, action: widget_mod.ItemAction) !void {
        const id = picker.items.items[index].item.id;
        switch (action) {
            .remove_history => {
                if (self.isFilePickerActive()) {
                    self.history.remove(id);
                    picker.removeItem(index);
                } else {
                    (try self.commandsProvider()).base.history.remove(id);
                    try self.controller.refresh();
                }
            },
            .open_side, .configure_keybinding => {
                if (action == .open_side and self.host.editor_service == null) return;
                if (action == .configure_keybinding and self.host.preferences == null) return;
                const owned = try self.allocator.dupe(u8, id);
                defer self.allocator.free(owned);
                picker.hide();
                switch (action) {
                    .open_side => {
                        const service = self.host.editor_service orelse return;
                        try service.requestOpenEditor(owned, .{}, .side);
                    },
                    .configure_keybinding => try self.configureKeybinding(owned),
                    else => unreachable,
                }
            },
        }
    }

    /// Upstream CommandsQuickAccessProvider opens the keybindings editor
    /// with an @command query. The terminal has the textual editor only:
    /// open that editor through PreferencesService and reveal the command ID
    /// using the mounted FindController.
    fn configureKeybinding(self: *QuickAccessService, id: []const u8) !void {
        const preferences = self.host.preferences orelse return;
        try preferences.openGlobalKeybindingSettings(true);
        const code_editors = self.host.code_editors orelse return;
        const editor = code_editors.getActiveCodeEditor() orelse return;
        const FindController = @import("../../../../editor/contrib/find/browser/findController.zig").FindController;
        const find = editor.getContribution(FindController) orelse return;
        try find.startFind();
        try find.widget().find_input.setValue(id);
    }

    fn executeCommand(context: *anyopaque, command_id: []const u8) anyerror!void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        return self.commands.execute(command_id);
    }

    fn reportError(context: *anyopaque, message: []const u8) void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        self.host.report_error(self.host.context, message);
    }

    fn presenterShow(context: *anyopaque, picker: *QuickPick) anyerror!void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        try self.showWidget(picker);
    }

    fn presenterHide(context: *anyopaque) void {
        const self: *QuickAccessService = @ptrCast(@alignCast(context));
        self.endFileSession();
        if (!self.isOpen()) self.didHide();
    }
};

const DescribedPath = struct {
    label: []u8,
    description: []u8,
};

/// Label and relative description for an arbitrary path, used for recent
/// editors that may not be in the current rg listing.
fn describeFilePath(
    allocator: Allocator,
    workspace: *WorkspaceContextService,
    path: []const u8,
) !DescribedPath {
    const folder = workspace.getWorkspaceFolder(path);
    const directory = std.fs.path.dirname(path) orelse "";
    var description: []u8 = undefined;
    if (folder) |root| {
        const relative = relativeDirectory(root.resource, directory);
        if (workspace.getWorkspace().folders.items.len > 1) {
            description = if (relative.len == 0)
                try allocator.dupe(u8, root.name)
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root.name, relative });
        } else {
            description = try allocator.dupe(u8, relative);
        }
    } else {
        description = try allocator.dupe(u8, directory);
    }
    errdefer allocator.free(description);
    return .{
        .label = try allocator.dupe(u8, std.fs.path.basename(path)),
        .description = description,
    };
}

fn recentFilesForWorkspace(
    allocator: Allocator,
    workspace: *WorkspaceContextService,
    paths: []const []u8,
) ![]RecentFile {
    var result: std.ArrayList(RecentFile) = .empty;
    errdefer {
        for (result.items) |file| {
            allocator.free(file.path);
            allocator.free(file.label);
            allocator.free(file.description);
        }
        result.deinit(allocator);
    }
    for (paths) |path| {
        const described = try describeFilePath(allocator, workspace, path);
        errdefer {
            allocator.free(described.label);
            allocator.free(described.description);
        }
        const path_copy = try allocator.dupe(u8, path);
        errdefer allocator.free(path_copy);
        try result.append(allocator, .{
            .path = path_copy,
            .label = described.label,
            .description = described.description,
        });
    }
    return result.toOwnedSlice(allocator);
}

fn relativeDirectory(root: []const u8, directory: []const u8) []const u8 {
    if (directory.len == 0) return "";
    if (std.mem.eql(u8, root, directory)) return "";
    if (std.mem.startsWith(u8, directory, root)) {
        var index = root.len;
        if (index < directory.len and (directory[index] == '/' or directory[index] == '\\')) index += 1;
        return directory[index..];
    }
    return directory;
}

fn isCtrlShiftChar(event: *const ui.KeyEvent, wanted: u21) bool {
    if (!event.mods.ctrl or !event.mods.shift or event.mods.alt) return false;
    return keyCharIs(event.key, wanted);
}

fn isAltChar(event: *const ui.KeyEvent, wanted: u21) bool {
    if (!event.mods.alt or event.mods.ctrl or event.mods.shift) return false;
    return keyCharIs(event.key, wanted);
}

fn keyCharIs(key: ui.Key, wanted: u21) bool {
    return switch (key) {
        .char => |ch| ch == wanted or
            (wanted >= 'a' and wanted <= 'z' and ch == wanted - ('a' - 'A')),
        else => false,
    };
}

test "QuickAccessService: file and command pickers share one controller" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const context = try WorkspaceContextService.initEmpty(allocator, "test");
    defer context.deinit();
    var history = HistoryService.init(allocator);
    defer history.deinit();

    var keys = @import("../../../../platform/contextkey/common/contextkey.zig").ContextKeyService.init(allocator);
    defer keys.deinit();
    var commands = CommandRegistry.init(allocator);
    commands.context_keys = keys.interface();
    defer commands.deinit();

    const State = struct {
        opened: usize = 0,
        fn openFile(ctx: *anyopaque, path: []const u8) anyerror!void {
            _ = path;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.opened += 1;
        }
        fn report(_: *anyopaque, _: []const u8) void {}
    };
    var state = State{};
    const service = try QuickAccessService.init(allocator, io, context, &history, &commands, .{
        .context = &state,
        .open_file = State.openFile,
        .report_error = State.report,
    });
    defer service.deinit();

    try service.showFilePicker();
    try std.testing.expect(service.isOpen());
    try std.testing.expect(service.isFilePickerActive());
    try std.testing.expect(keys.getValue("inQuickOpen").boolean);
    try std.testing.expect(keys.getValue("inFilesPicker").boolean);

    // Typing `>` switches to the command provider.
    const picker = service.controller.pickerRef();
    var greater = ui.KeyEvent{ .key = .{ .char = '>' } };
    _ = service.handleKey(&greater);
    try std.testing.expectEqualStrings(">", service.controller.active_prefix);
    try std.testing.expectEqualStrings(">", picker.value.items);
    try std.testing.expect(!service.isFilePickerActive());
    try std.testing.expect(keys.getValue("inQuickOpen").boolean);
    try std.testing.expect(!keys.getValue("inFilesPicker").boolean);

    var escape = ui.KeyEvent{ .key = .escape };
    _ = service.handleKey(&escape);
    try std.testing.expect(!service.isOpen());
    try std.testing.expect(!keys.getValue("inQuickOpen").boolean);

    try service.showCommandPicker();
    try std.testing.expect(service.isOpen());
    try std.testing.expect(!service.isFilePickerActive());
    try std.testing.expect(keys.getValue("inQuickOpen").boolean);
    try std.testing.expect(!keys.getValue("inFilesPicker").boolean);
}

test "QuickAccessService: Ctrl-N/Ctrl-P select next/previous in every picker" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const context = try WorkspaceContextService.initEmpty(allocator, "test");
    defer context.deinit();
    var history = HistoryService.init(allocator);
    defer history.deinit();

    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();

    const items = [_]QuickPickItem{
        .{ .item = .{ .id = "a", .label = "Alpha" } },
        .{ .item = .{ .id = "b", .label = "Beta" } },
        .{ .item = .{ .id = "c", .label = "Gamma" } },
    };

    const State = struct {
        fn openFile(_: *anyopaque, _: []const u8) anyerror!void {}
        fn report(_: *anyopaque, _: []const u8) void {}
        fn pick(_: *anyopaque, _: *QuickPick) anyerror!void {}
    };
    var state = State{};
    const service = try QuickAccessService.init(allocator, io, context, &history, &commands, .{
        .context = &state,
        .open_file = State.openFile,
        .report_error = State.report,
    });
    defer service.deinit();

    var ctrl_p = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    var ctrl_n = ui.KeyEvent{ .key = .{ .char = 'n' }, .mods = .{ .ctrl = true } };

    // Go to File.
    try service.showFilePicker();
    const picker = service.controller.pickerRef();
    try picker.setItems(&items);
    try std.testing.expectEqual(@as(?usize, 0), picker.active_index);

    try std.testing.expect(service.handleKey(&ctrl_n));
    try std.testing.expectEqual(@as(?usize, 1), picker.active_index);
    try std.testing.expect(service.handleKey(&ctrl_n));
    try std.testing.expectEqual(@as(?usize, 2), picker.active_index);
    // Focus loops like the upstream quick pick.
    try std.testing.expect(service.handleKey(&ctrl_n));
    try std.testing.expectEqual(@as(?usize, 0), picker.active_index);

    // Ctrl-P is previous, not the file picker's quick-navigate-next chord.
    try std.testing.expect(service.handleKey(&ctrl_p));
    try std.testing.expectEqual(@as(?usize, 2), picker.active_index);
    try std.testing.expect(service.handleKey(&ctrl_p));
    try std.testing.expectEqual(@as(?usize, 1), picker.active_index);
    // Navigation chords never reach the filter input.
    try std.testing.expectEqualStrings("", picker.value.items);

    // The command palette keeps the same navigation.
    var greater = ui.KeyEvent{ .key = .{ .char = '>' } };
    _ = service.handleKey(&greater);
    try std.testing.expect(!service.isFilePickerActive());
    try picker.setItems(&items);
    try std.testing.expect(service.handleKey(&ctrl_n));
    try std.testing.expectEqual(@as(?usize, 1), picker.active_index);
    try std.testing.expect(service.handleKey(&ctrl_p));
    try std.testing.expectEqual(@as(?usize, 0), picker.active_index);
    try std.testing.expectEqualStrings(">", picker.value.items);

    var escape = ui.KeyEvent{ .key = .escape };
    _ = service.handleKey(&escape);
    try std.testing.expect(!service.isOpen());

    // One-shot pickers (Go to Symbol, indentation, encoding, ...) share the
    // same widget navigation.
    try service.input.showPick(&items, .{}, State.pick, &state);
    defer service.input.hide();
    try std.testing.expect(service.input.isVisible());
    const input_picker = service.input.pickerRef();
    try std.testing.expectEqual(@as(?usize, 0), input_picker.active_index);
    try std.testing.expect(service.handleKey(&ctrl_n));
    try std.testing.expectEqual(@as(?usize, 1), input_picker.active_index);
    try std.testing.expect(service.handleKey(&ctrl_p));
    try std.testing.expectEqual(@as(?usize, 0), input_picker.active_index);
    // The uppercase form (some terminals report Ctrl-Shift-N/P) navigates too.
    var ctrl_upper_p = ui.KeyEvent{ .key = .{ .char = 'P' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(service.handleKey(&ctrl_upper_p));
    try std.testing.expectEqual(@as(?usize, 2), input_picker.active_index);
}

fn writeQuickOpenScript(
    tmp: *std.testing.TmpDir,
    io: Io,
    allocator: Allocator,
    name: []const u8,
    body: []const u8,
) ![]u8 {
    const script = try std.fmt.allocPrint(allocator,
        \\#!/bin/sh
        \\{s}
    , .{body});
    defer allocator.free(script);
    var file = try tmp.dir.createFile(io, name, .{});
    try file.writeStreamingAll(io, script);
    try file.setPermissions(io, .executable_file);
    file.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    return std.fs.path.join(allocator, &.{ buffer[0..length], name });
}

test "QuickAccessService: Ctrl-P stays responsive while rg lists files" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];

    const script = try writeQuickOpenScript(&tmp, io, allocator, "slow-rg.sh",
        \\sleep 0.4
        \\printf 'alpha.txt\nbeta.txt\n'
    );
    defer allocator.free(script);

    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var history = HistoryService.init(allocator);
    defer history.deinit();
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();

    const State = struct {
        fn openFile(_: *anyopaque, _: []const u8) anyerror!void {}
        fn report(_: *anyopaque, _: []const u8) void {}
    };
    var state = State{};
    var window = dispatch.Queue{ .io = std.testing.io };
    const service = try QuickAccessService.initWithOptions(
        allocator,
        io,
        context,
        &history,
        &commands,
        .{
            .context = &state,
            .window = &window,
            .open_file = State.openFile,
            .report_error = State.report,
        },
        .{ .rg_path = script },
    );
    defer service.deinit();

    try service.showFilePicker();
    try std.testing.expect(service.isFilePickerActive());

    var typed = ui.KeyEvent{ .key = .{ .char = 'a' } };
    try std.testing.expect(service.handleKey(&typed));
    // The keystroke was handled while ripgrep is still running: the picker is
    // busy and no file result has been published yet.
    try std.testing.expect(service.file_search.isBusy());
    const picker = service.controller.pickerRef();
    try std.testing.expectEqualStrings("a", picker.value.items);
    try std.testing.expectEqual(@as(usize, 0), picker.items.items.len);

    // The worker runs on its own thread; give a loaded CI host well past the
    // usual first-result latency instead of failing on a short fixed window.
    const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
    while (picker.items.items.len == 0 and time_compat.milliTimestamp(std.testing.io) < deadline) {
        _ = window.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 2);
    }
    try std.testing.expect(picker.items.items.len > 0);
    var found_alpha = false;
    for (picker.items.items) |item| {
        switch (item) {
            .item => |value| {
                if (std.mem.eql(u8, value.label, "alpha.txt")) found_alpha = true;
            },
            .separator => {},
        }
    }
    try std.testing.expect(found_alpha);

    var escape = ui.KeyEvent{ .key = .escape };
    _ = service.handleKey(&escape);
    try std.testing.expect(!service.isOpen());
    try std.testing.expect(!service.file_search.isBusy());
}

test "QuickAccessService: hiding during a running search joins cleanly" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_length];

    const script = try writeQuickOpenScript(&tmp, io, allocator, "sleep-rg.sh",
        \\sh -c 'trap "" TERM; : > ready; exec sleep 10' &
        \\wait "$!"
        \\printf 'late.txt\n'
    );
    defer allocator.free(script);

    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root});
    defer context.deinit();
    var history = HistoryService.init(allocator);
    defer history.deinit();
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();

    const State = struct {
        fn openFile(_: *anyopaque, _: []const u8) anyerror!void {}
        fn report(_: *anyopaque, _: []const u8) void {}
    };
    var state = State{};
    const service = try QuickAccessService.initWithOptions(
        allocator,
        io,
        context,
        &history,
        &commands,
        .{
            .context = &state,
            .open_file = State.openFile,
            .report_error = State.report,
        },
        .{ .rg_path = script },
    );
    defer service.deinit();

    try service.showFilePicker();
    try std.testing.expect(service.isOpen());
    var typed = ui.KeyEvent{ .key = .{ .char = 'l' } };
    _ = service.handleKey(&typed);
    try std.testing.expect(service.file_search.isBusy());

    // The descendant inherits both pipes and ignores TERM. Wait until it is
    // ready so a surviving descendant would hold the worker in read for 10s.
    const ready_deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(10));
    while (true) {
        tmp.dir.access(io, "ready", .{}) catch |err| switch (err) {
            error.FileNotFound => {
                if (Io.Clock.awake.now(io).compare(.gte, ready_deadline)) return error.SearchDidNotStart;
                try io.sleep(.fromMilliseconds(5), .awake);
                continue;
            },
            else => return err,
        };
        break;
    }
    const cancel_deadline = Io.Clock.awake.now(io).addDuration(.fromSeconds(2));
    var escape = ui.KeyEvent{ .key = .escape };
    _ = service.handleKey(&escape);
    try std.testing.expect(Io.Clock.awake.now(io).compare(.lt, cancel_deadline));
    try std.testing.expect(!service.isOpen());
    try std.testing.expect(!service.file_search.isBusy());
}

test "QuickAccessService: direct controller hide ends the file session" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const context = try WorkspaceContextService.initEmpty(allocator, "test");
    defer context.deinit();
    var history = HistoryService.init(allocator);
    defer history.deinit();
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const State = struct {
        fn openFile(_: *anyopaque, _: []const u8) anyerror!void {}
        fn report(_: *anyopaque, _: []const u8) void {}
    };
    var state = State{};
    const service = try QuickAccessService.init(allocator, io, context, &history, &commands, .{
        .context = &state,
        .open_file = State.openFile,
        .report_error = State.report,
    });
    defer service.deinit();

    try service.showFilePicker();
    try std.testing.expect(service.file_session_active);
    service.controller.hide();
    try std.testing.expect(!service.file_session_active);
    try std.testing.expect(!service.file_search.isBusy());
}

test "QuickAccessService: refreshes the file picker when recent history prunes a deleted file" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const context = try WorkspaceContextService.initEmpty(allocator, "test");
    defer context.deinit();
    var history = HistoryService.init(allocator);
    defer history.deinit();
    try history.add("/w/gone.txt");
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const State = struct {
        fn openFile(_: *anyopaque, _: []const u8) anyerror!void {}
        fn report(_: *anyopaque, _: []const u8) void {}
    };
    var state = State{};
    const service = try QuickAccessService.init(allocator, io, context, &history, &commands, .{
        .context = &state,
        .open_file = State.openFile,
        .report_error = State.report,
    });
    defer service.deinit();

    try service.showFilePicker();
    try std.testing.expectEqual(@as(usize, 1), service.controller.pickerRef().rows.items.len);

    const files = @import("../../../../platform/files/common/files.zig");
    var event = try files.FileChangesEvent.init(allocator, &.{.{ .type = .DELETED, .resource = "file:///w/gone.txt" }}, false);
    defer event.deinit();
    try HistoryService.onDidFilesChange(event, &history);
    try std.testing.expectEqual(@as(usize, 0), history.getHistory().len);
    try std.testing.expectEqual(@as(usize, 0), service.controller.pickerRef().rows.items.len);
}

test "QuickAccessService: workspace folder changes replace the active file session" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, &root_buffer);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root_buffer[0..root_length]});
    defer context.deinit();
    var history = HistoryService.init(allocator);
    defer history.deinit();
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();
    const State = struct {
        fn openFile(_: *anyopaque, _: []const u8) anyerror!void {}
        fn report(_: *anyopaque, _: []const u8) void {}
    };
    var state = State{};
    const service = try QuickAccessService.init(allocator, io, context, &history, &commands, .{
        .context = &state,
        .open_file = State.openFile,
        .report_error = State.report,
    });
    defer service.deinit();

    try service.showFilePicker();
    try std.testing.expect(service.isOpen());
    try std.testing.expect(service.file_session_active);

    var replacement = try WorkspaceContextService.initEmpty(allocator, "test");
    defer replacement.deinit();
    context.swapWorkspace(replacement);
    try context.notifyWorkspaceFoldersChanged(replacement.getWorkspace());
    try std.testing.expect(service.isOpen());
    try std.testing.expect(service.file_session_active);
    try std.testing.expectEqual(@as(usize, 0), service.workspace.getWorkspace().folders.items.len);

    var escape = ui.KeyEvent{ .key = .escape };
    _ = service.handleKey(&escape);
    try std.testing.expect(!service.isOpen());
    try std.testing.expect(!service.file_session_active);

    var replacement2 = try WorkspaceContextService.initWithFolders(allocator, "test", &.{"/workspace/moved"});
    defer replacement2.deinit();
    context.swapWorkspace(replacement2);
    try context.notifyWorkspaceFoldersChanged(replacement2.getWorkspace());
    try std.testing.expect(!service.isOpen());
    try std.testing.expect(!service.file_session_active);
}

test "QuickAccessService: missing rg reports a picker error instead of hanging" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_length = try tmp.dir.realPath(io, &root_buffer);
    const context = try WorkspaceContextService.initWithFolders(allocator, "test", &.{root_buffer[0..root_length]});
    defer context.deinit();
    var history = HistoryService.init(allocator);
    defer history.deinit();
    var commands = CommandRegistry.init(allocator);
    defer commands.deinit();

    const State = struct {
        reported: [128]u8 = std.mem.zeroes([128]u8),
        reported_len: usize = 0,
        fn openFile(_: *anyopaque, _: []const u8) anyerror!void {}
        fn report(ctx: *anyopaque, message: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const length = @min(message.len, self.reported.len);
            @memcpy(self.reported[0..length], message[0..length]);
            self.reported_len = length;
        }
    };
    var state = State{};
    var window = dispatch.Queue{ .io = std.testing.io };
    const service = try QuickAccessService.initWithOptions(
        allocator,
        io,
        context,
        &history,
        &commands,
        .{
            .context = &state,
            .window = &window,
            .open_file = State.openFile,
            .report_error = State.report,
        },
        .{ .rg_path = "/nonexistent/ripgrep-for-quick-open-tests" },
    );
    defer service.deinit();

    try service.showFilePicker();
    var typed = ui.KeyEvent{ .key = .{ .char = 'f' } };
    _ = service.handleKey(&typed);

    // The worker runs on its own thread; give a loaded CI host well past the
    // usual first-result latency instead of failing on a short fixed window.
    const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
    while (state.reported_len == 0 and time_compat.milliTimestamp(std.testing.io) < deadline) {
        _ = window.dispatch(time_compat.milliTimestamp(std.testing.io));
        time_compat.sleepMillis(std.testing.io, 2);
    }
    try std.testing.expect(state.reported_len > 0);
    try std.testing.expect(std.mem.indexOf(u8, state.reported[0..state.reported_len], "ripgrep") != null);
    try std.testing.expect(!service.file_search.isBusy());
}

/// Default Quick Access action (the empty provider prefix).
pub const quick_open_action: @import("../../../../platform/actions/common/actions.zig").Action2 = .{
    .command = .{ .id = "workbench.action.quickOpen", .title = "Go to File...", .category = "File" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = struct {
        fn run(_: *anyopaque, accessor: @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !void {
            const service = try accessor.get(quick_input.quick_input_service_id);
            try service.quick_access.show("");
        }
    }.run,
};
