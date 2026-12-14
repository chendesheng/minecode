// Terminal-only composition adapters. The portable workbench, terminal and
// extension-host owners receive explicit typed services, not a generic host
// object. These adapters bind the native window's I/O and focus boundaries.
const std = @import("std");
const ui = @import("ui");
const TerminalWorkbench = @import("workbenchWindow.zig").TerminalWorkbench;
const terminal_service_mod = @import("../vs/workbench/contrib/terminal/browser/terminalService.zig");
const TerminalService = terminal_service_mod.TerminalService;
const TerminalInstance = terminal_service_mod.TerminalInstance;
const terminal_actions = @import("../vs/workbench/contrib/terminal/browser/terminalActions.zig");
const LanguageFeaturesService = @import("../vs/editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const ConfigurationService = @import("../vs/workbench/services/configuration/browser/configurationService.zig").ConfigurationService;
const ContextKeyService = @import("../vs/platform/contextkey/common/contextkey.zig").ContextKeyService;
const EditorGroups = @import("../vs/workbench/services/editor/common/editorGroupsService.zig");
const ExtensionServices = @import("../vs/workbench/api/browser/extensionHostServices.zig").Services;
const themes_contribution = @import("../vs/workbench/contrib/themes/browser/themes.contribution.zig");
const ThemeService = @import("../vs/workbench/services/themes/browser/workbenchThemeService.zig").ThemeService;
const ExtensionsViewPaneContainer = @import("../vs/workbench/contrib/extensions/browser/extensionsViewlet.zig").ExtensionsViewPaneContainer;
const theme_colors_mod = @import("../vs/workbench/browser/themeColors.zig");
const RuntimeHost = @import("../vs/workbench/electron-browser/extensionHostRuntime.zig").RuntimeHost;

/// Binds the installed-theme pickers to the native window: the theme service is
/// created lazily after configuration startup, and "Install Additional ..."
/// entries open the Extensions view search.
pub fn themesContributionHost(host: *TerminalWorkbench) themes_contribution.Host {
    const Adapter = struct {
        fn get(context: *anyopaque) *TerminalWorkbench {
            return @ptrCast(@alignCast(context));
        }
        fn ensureThemeService(context: *anyopaque) anyerror!*ThemeService {
            return get(context).ensureThemesForPicker();
        }
        fn openExtensionSearch(context: *anyopaque, query: []const u8) anyerror!void {
            const service = get(context).extensions_service orelse return;
            try service.openSearch(query);
        }
    };
    return .{
        .context = host,
        .ensure_theme_service = Adapter.ensureThemeService,
        .open_extension_search = Adapter.openExtensionSearch,
    };
}

pub fn terminalActionServices(host: *TerminalWorkbench) terminal_actions.TerminalActionServices {
    const Host = TerminalWorkbench;
    const Adapter = struct {
        fn get(context: *anyopaque) *Host {
            return @ptrCast(@alignCast(context));
        }
        fn ensureService(context: *anyopaque) !*TerminalService {
            return get(context).ensureTerminalService();
        }
        fn revealPanel(context: *anyopaque) !void {
            try get(context).showTerminal();
        }
        fn revealEditor(context: *anyopaque, moved: bool) !void {
            try get(context).revealTerminalEditorMoved(moved);
        }
        fn hidePanel(context: *anyopaque) void {
            get(context).hidePanel();
        }
        fn panelActive(context: *anyopaque) bool {
            return get(context).terminalPanelActive();
        }
        fn panelRect(context: *anyopaque) ui.Rect {
            return get(context).geometry().panelRect();
        }
        fn panelFocused(context: *anyopaque) bool {
            return get(context).focus == .terminal;
        }
        fn editorFocused(context: *anyopaque) bool {
            return get(context).focus == .editor;
        }
        fn focusedTerminal(context: *anyopaque) ?*terminal_service_mod.TerminalInstance {
            return get(context).focusedTerminal();
        }
        fn focusPanel(context: *anyopaque) void {
            get(context).setFocus(.terminal);
        }
        fn layout(context: *anyopaque) void {
            get(context).layoutAll();
        }
        fn panelInstancesRemoved(context: *anyopaque, service: *TerminalService) !void {
            try get(context).onPanelTerminalsRemoved(service);
        }
    };
    return .{
        .context = host,
        .slot = &host.terminal_service,
        .configuration = &host.configuration,
        .configuration_api = host.configuration_api,
        .part = host.part,
        .tabbed_view = &host.terminal_tabbed_view,
        .input = host.quick_access.inputService(),
        .dialogs = host.dialog_api,
        .close_host = host.closeEditorHost(),
        .ensure_service = Adapter.ensureService,
        .reveal_panel = Adapter.revealPanel,
        .reveal_editor = Adapter.revealEditor,
        .hide_panel = Adapter.hidePanel,
        .panel_active = Adapter.panelActive,
        .panel_rect = Adapter.panelRect,
        .panel_focused = Adapter.panelFocused,
        .editor_focused = Adapter.editorFocused,
        .focused_terminal = Adapter.focusedTerminal,
        .focus_panel = Adapter.focusPanel,
        .layout = Adapter.layout,
        .layout_service = host.layout_api,
        .panel_instances_removed = Adapter.panelInstancesRemoved,
    };
}

pub fn builtinExtensionServices(self: *TerminalWorkbench) @import("../vs/workbench/api/browser/builtinExtensionHost.zig").Services {
    const Host = struct {
        fn get(context: *anyopaque) *TerminalWorkbench {
            return @ptrCast(@alignCast(context));
        }
        fn languageFeatures(context: *anyopaque) ?*LanguageFeaturesService {
            return get(context).language_features;
        }
        fn configuration(context: *anyopaque) ?*ConfigurationService {
            return get(context).configuration;
        }
        fn launchTerminal(context: *anyopaque, name: []const u8, executable: []const u8, args: []const []const u8, cwd: ?[]const u8) !*terminal_service_mod.TerminalInstance {
            return get(context).launchTerminalProcess(name, executable, args, cwd);
        }
        fn terminalInstance(context: *anyopaque, id: usize) ?*terminal_service_mod.TerminalInstance {
            const service = get(context).terminal_service orelse return null;
            return service.getInstanceFromId(id);
        }
        fn updateConfiguration(context: *anyopaque, key: []const u8, value: ?std.json.Value) !void {
            const host = get(context);
            host.ensureConfigurationReady();
            try host.configuration_api.requestUpdateValue(key, value, .USER);
        }
        fn statusHint(context: *anyopaque, message: []const u8) void {
            get(context).setStatusHint("{s}", .{message});
        }
        fn closeActive(context: *anyopaque) !void {
            try get(context).forceCloseActive();
        }
        fn closeActiveGroup(context: *anyopaque) !void {
            try get(context).forceCloseActiveGroup();
        }
        fn openPath(context: *anyopaque, path: []const u8) !void {
            try get(context).openPath(path);
        }
        fn switchTab(context: *anyopaque, delta: isize) !void {
            try get(context).switchTab(delta);
        }
        fn startWordHints(context: *anyopaque) !void {
            try get(context).startWordHints();
        }
        fn historyBack(context: *anyopaque) !bool {
            return get(context).goBackInHistory();
        }
        fn historyForward(context: *anyopaque) !bool {
            return get(context).goForwardInHistory();
        }
        fn recordNavigation(context: *anyopaque) void {
            get(context).recordNavigationWithReason(.NAVIGATION);
        }
    };
    return .{
        .context = self,
        .io = self.io,
        .window = &self.window_events,
        .editors = .{ .part = self.part },
        .commands = &self.commands,
        .statusbar = &self.statusbar,
        .editor_status = self.editor_status.?,
        .quick_input = self.quick_access.inputService(),
        .language_features = Host.languageFeatures,
        .configuration = Host.configuration,
        .launch_terminal = Host.launchTerminal,
        .terminal_instance = Host.terminalInstance,
        .update_configuration = Host.updateConfiguration,
        .status_hint = Host.statusHint,
        .force_close_active = Host.closeActive,
        .force_close_active_group = Host.closeActiveGroup,
        .open_path = Host.openPath,
        .switch_tab = Host.switchTab,
        .start_word_hints = Host.startWordHints,
        .history_back = Host.historyBack,
        .history_forward = Host.historyForward,
        .record_navigation = Host.recordNavigation,
        .clipboard = self.clipboard_api,
    };
}

pub fn extensionHostServices(host: *TerminalWorkbench) ExtensionServices {
    const Host = TerminalWorkbench;
    const Adapter = struct {
        fn get(context: *anyopaque) *Host {
            return @ptrCast(@alignCast(context));
        }
        fn ensureConfigurationReady(context: *anyopaque) void {
            get(context).ensureConfigurationReady();
        }
        fn contextKeys(context: *anyopaque) !*ContextKeyService {
            return get(context).ensureContextKeys();
        }
        fn configurationData(context: *anyopaque, allocator: std.mem.Allocator) !std.json.Value {
            return get(context).configurationData(allocator);
        }
        fn workspaceFolderPath(context: *anyopaque) ?[]const u8 {
            return get(context).workspaceFolderPath();
        }
        fn ensureTerminalService(context: *anyopaque) !*@import("../vs/workbench/contrib/terminal/browser/terminalService.zig").TerminalService {
            return get(context).ensureTerminalService();
        }
        fn showTerminal(context: *anyopaque, id: usize, preserve_focus: bool) !void {
            try get(context).showExtensionTerminal(id, preserve_focus);
        }
        fn hideTerminal(context: *anyopaque, id: usize) void {
            get(context).hideExtensionTerminal(id);
        }
        fn disposeTerminal(context: *anyopaque, id: usize) !void {
            try get(context).disposeExtensionTerminal(id);
        }
        fn focusedTerminal(context: *anyopaque) ?*TerminalInstance {
            return get(context).focusedTerminal();
        }
        fn hasEditorFocus(context: *anyopaque) bool {
            return get(context).focus == .editor;
        }
        fn closePath(context: *anyopaque, path: []const u8) !bool {
            return get(context).closePath(path);
        }
        fn closeActive(context: *anyopaque) !bool {
            return get(context).closeActive();
        }
        fn splitActive(context: *anyopaque, direction: EditorGroups.GroupDirection) !void {
            try get(context).splitActiveInDirection(direction);
        }
        fn moveActiveEditor(context: *anyopaque, to: []const u8, by: []const u8, value: usize) !void {
            try get(context).moveActiveEditor(to, by, value);
        }
        fn activateIndex(context: *anyopaque, index: usize) !void {
            try get(context).activateIndex(index);
        }
        fn showHover(context: *anyopaque) !bool {
            return get(context).showHover();
        }
        fn gotoSymbol(context: *anyopaque) !bool {
            return get(context).gotoSymbolInEditor();
        }
        fn runLspAction(context: *anyopaque, id: []const u8) !bool {
            return get(context).runLspAction(id);
        }
    };
    var common = host.builtinExtensionServices();
    // The Node host starts after the workbench service registrations, unlike
    // the compiled extensions that are constructed during window startup.
    common.editors = host.editors;
    return .{
        .common = common,
        .window = &host.window_events,
        .file_service = host.file_service_api,
        .progress_service = &host.progress_service,
        .logger_service = &host.extension_logger_service,
        .output_service = &host.output_service,
        .task_service = host.task_service.?,
        .testing_service = &host.testing_service,
        .debug_service = &host.debug_service,
        .scm_service = host.scm.service_api.?.*,
        .git_model = &host.git_model,
        .scm_view_service = host.scm.view_service_api.?.*,
        .language_status = host.language_status_api,
        .text_files = &host.text_file_service,
        .quick_access = host.quick_access,
        .notification = host.notification_api,
        .dialog = host.dialog_api,
        .views = host.views_api,
        .view_registration_service = &host.window_views,
        .marker_service = host.marker_service,
        .quick_diff = host.scm.quick_diff_api.?.*,
        .quick_diff_models = host.scm.quick_diff_model_api.?.*,
        .text_model_service = host.text_model_api,
        .code_editor_service = host.code_editor_api,
        .bulk_edit = host.bulk_edit_api,
        .model_service = host.model_service_api,
        .simple_browser = &host.simple_browser,
        .extension_points = &host.extension_points,
        .ensure_configuration_ready = Adapter.ensureConfigurationReady,
        .context_keys = Adapter.contextKeys,
        .configuration = host.configuration_api,
        .configuration_data = Adapter.configurationData,
        .workspace = host.workspace,
        .workspace_folder_path = Adapter.workspaceFolderPath,
        .ensure_terminal_service = Adapter.ensureTerminalService,
        .show_terminal = Adapter.showTerminal,
        .hide_terminal = Adapter.hideTerminal,
        .dispose_terminal = Adapter.disposeTerminal,
        .trust_requests = host.trust_request_api,
        .focused_terminal = Adapter.focusedTerminal,
        .has_editor_focus = Adapter.hasEditorFocus,
        .close_path = Adapter.closePath,
        .close_active = Adapter.closeActive,
        .split_active = Adapter.splitActive,
        .move_active_editor = Adapter.moveActiveEditor,
        .activate_index = Adapter.activateIndex,
        .show_hover = Adapter.showHover,
        .goto_symbol = Adapter.gotoSymbol,
        .run_lsp_action = Adapter.runLspAction,
        .secrets = host.secrets_service,
        .storage = host.storage_api,
    };
}

pub fn extensionHostRuntimeHost(host: *TerminalWorkbench) RuntimeHost {
    const Adapter = struct {
        fn get(context: *anyopaque) *TerminalWorkbench {
            return @ptrCast(@alignCast(context));
        }
        fn services(context: *anyopaque) ExtensionServices {
            return get(context).extensionHostServices();
        }
        fn requestFrame(context: *anyopaque) void {
            get(context).requestFrame();
        }
        fn reloadConfiguration(context: *anyopaque) anyerror!void {
            if (get(context).configuration) |configuration| try configuration.reload();
        }
    };
    return .{
        .context = host,
        .allocator = host.allocator,
        .io = host.io,
        .window_events = &host.window_events,
        .services = &host.services,
        .extension_points = &host.extension_points,
        .notifications = host.notification_api,
        .extension_host_services = Adapter.services,
        .request_frame = Adapter.requestFrame,
        .reload_configuration = Adapter.reloadConfiguration,
    };
}

pub fn attachExtensionsView(workbench: *TerminalWorkbench) !void {
    if (workbench.extensions_view != null) return;
    if (workbench.extensions_service) |service| {
        service.attachWindow(&workbench.window_events);
        try service.attachWorkspace(workbench.workspace);
        service.quick_input = workbench.quick_input_api;
        service.pane_service = workbench.pane_composite_api;
        service.dialog_service = workbench.dialog_api;
    }
    const Adapter = struct {
        fn get(context: *anyopaque) *TerminalWorkbench {
            return @ptrCast(@alignCast(context));
        }
        fn requestFrame(context: *anyopaque) void {
            get(context).requestFrame();
        }
        fn showStatus(context: *anyopaque, message: []const u8) void {
            get(context).setStatusHint("{s}", .{message});
        }
        fn themePalette(context: *anyopaque) ?*const theme_colors_mod.ThemeColors {
            return get(context).theme_palette;
        }
    };
    const contribution = try ExtensionsViewPaneContainer.attach(
        workbench.allocator,
        &workbench.sidebar_part,
        &workbench.view_descriptor_service,
        .{
            .service = workbench.extensions_service,
            .host = .{
                .context = workbench,
                .copy_support = &workbench.copy_support,
                .open_extension = openExtensionEditor,
                .request_frame = Adapter.requestFrame,
                .status = Adapter.showStatus,
                .context_menu = workbench.context_menu_api,
                .notifications = workbench.notification_api,
                .theme = .{ .context = workbench, .get = Adapter.themePalette },
                .window = &workbench.window_events,
            },
        },
    );
    workbench.extensions_view = contribution;
    workbench.extensions_list = contribution.list();
}

pub fn detachExtensionsView(workbench: *TerminalWorkbench) void {
    if (workbench.extensions_service) |service| service.detachWindow();
    if (workbench.extensions_view) |contribution| {
        contribution.deinit();
        workbench.extensions_view = null;
    }
    workbench.extensions_list = null;
}

pub fn openExtensionEditor(context: *anyopaque, identifier: []const u8) anyerror!void {
    const workbench: *TerminalWorkbench = @ptrCast(@alignCast(context));
    const service = workbench.extensions_service orelse return;
    try @import("../vs/workbench/contrib/extensions/browser/extensionEditor.zig").openExtension(&workbench.editor_opening, service, identifier);
    if (workbench.activeTab()) |tab| tab.setThemeColors(workbench.theme_palette);
    workbench.requestFrame();
}
