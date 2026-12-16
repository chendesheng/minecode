// Terminal-only composition adapters. The portable workbench, terminal and
// extension-host owners receive explicit typed services, not a generic host
// object. These adapters bind the native window's I/O and focus boundaries.
const std = @import("std");
const TerminalWorkbench = @import("./terminalWorkbench.zig").TerminalWorkbench;
const terminal_service_mod = @import("../contrib/terminal/browser/terminalService.zig");
const LanguageFeaturesService = @import("../../editor/common/services/languageFeaturesService.zig").LanguageFeaturesService;
const ConfigurationService = @import("../services/configuration/browser/configurationService.zig").ConfigurationService;
const ContextKeyService = @import("../../platform/contextkey/common/contextkey.zig").ContextKeyService;
const EditorGroups = @import("../services/editor/common/editorGroupsService.zig");
const ExtensionServices = @import("../api/browser/extensionHostServices.zig").Services;

pub fn builtinExtensionServices(self: *TerminalWorkbench) @import("../api/browser/builtinExtensionHost.zig").Services {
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
            const service = get(context).terminal_controller.service orelse return null;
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
        fn ensureTerminalService(context: *anyopaque) !*@import("../contrib/terminal/browser/terminalService.zig").TerminalService {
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
        .task_service = host.task_host.?.service.?,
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
        .terminal_completions = &host.terminal_controller.suggest.service,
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
