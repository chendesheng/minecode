// Explicit native-adapted service contract for the main-thread extension host. Its runtime
// dependencies are the existing command, editor, configuration, notification,
// quick input, status and terminal services. The remaining cross-part actions
// are explicit, typed callbacks until those services own their implementation.
// The terminal composition adapter constructs this service contract; portable
// code does not depend on the concrete native window type.
const std = @import("std");
const common = @import("builtinExtensionHost.zig");
const EditorGroups = @import("../../services/editor/common/editorGroupsService.zig");
const ContextKeyService = @import("../../../platform/contextkey/common/contextkey.zig").ContextKeyService;
const MarkerService = @import("../../../platform/markers/common/markerService.zig").MarkerService;
const TerminalInstance = @import("../../contrib/terminal/browser/terminalInstance.zig").TerminalInstance;
const SimpleBrowserManager = @import("../../../../extensions/simple-browser/src/simpleBrowserManager.zig").SimpleBrowserManager;
const INotificationService = @import("../../../platform/notification/common/notification.zig").INotificationService;
const QuickAccessService = @import("../../contrib/quickaccess/browser/quickAccess.zig").QuickAccessService;
const IViewsService = @import("../../services/views/common/viewsService.zig").IViewsService;
const WindowQueue = @import("../../../base/common/windowDispatch.zig").Queue;
const secrets = @import("../../../platform/secrets/common/secrets.zig");
const storage = @import("../../../platform/storage/common/storage.zig");
const log = @import("../../../platform/log/common/log.zig");

pub const Services = struct {
    common: common.Services,
    window: *WindowQueue,
    output_service: *@import("../../contrib/output/browser/outputServices.zig").OutputService,
    // Extension hooks attach on the window thread when the host is ready.
    // Preparing the extension host does not instantiate the task service.
    tasks: struct {
        context: *anyopaque,
        resolve: *const fn (*anyopaque) anyerror!*@import("../../contrib/tasks/browser/abstractTaskService.zig").AbstractTaskService,
    },
    debug_service: *@import("../../contrib/debug/browser/debugService.zig").DebugService,
    testing_service: *@import("../../contrib/testing/common/testServiceImpl.zig").TestService,
    git_model: ?*@import("mainThreadGitExtensionService.zig").Model = null,
    scm_service: @import("../../contrib/scm/common/scm.zig").ISCMService,
    scm_view_service: @import("../../contrib/scm/common/scm.zig").ISCMViewService,
    log_level: log.LogLevel = log.DEFAULT_LOG_LEVEL,
    logger_service: *@import("../../../platform/log/common/fileLog.zig").FileLoggerService,
    progress_service: *@import("../../services/progress/browser/progressService.zig").ProgressService,
    file_service: @import("../../../platform/files/common/files.zig").IFileService,
    language_status: @import("../../services/languageStatus/common/languageStatusService.zig").ILanguageStatusService,
    text_files: *@import("../../services/textfile/common/textFileService.zig").TextFileService,
    quick_access: *QuickAccessService,
    notification: INotificationService,
    dialog: @import("../../../platform/dialogs/common/dialogs.zig").IDialogService,
    views: IViewsService,
    view_registration_service: *@import("../../services/views/browser/viewsService.zig").ViewsService,
    marker_service: ?*MarkerService,
    quick_diff: @import("../../contrib/scm/common/quickDiff.zig").IQuickDiffService,
    quick_diff_models: @import("../../contrib/scm/browser/quickDiffModel.zig").IQuickDiffModelService,
    text_model_service: @import("../../../editor/common/services/resolverService.zig").ITextModelService,
    code_editor_service: @import("../../../editor/browser/services/codeEditorService.zig").ICodeEditorService,
    bulk_edit: @import("../../../editor/browser/services/bulkEditService.zig").IBulkEditService,
    model_service: @import("../../../editor/common/services/modelService.zig").IModelService,
    simple_browser: *SimpleBrowserManager,
    extension_points: *@import("../../services/extensions/common/extensionsRegistry.zig").ExtensionsRegistry,
    ensure_configuration_ready: *const fn (*anyopaque) void,
    context_keys: *const fn (*anyopaque) anyerror!*ContextKeyService,
    configuration: @import("../../../platform/configuration/common/configuration.zig").IConfigurationService,
    workspace: *@import("../../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService,
    trust_requests: @import("../../../platform/workspace/common/workspaceTrust.zig").IWorkspaceTrustRequestService,
    terminal_completions: *@import("../../contrib/terminalContrib/suggest/browser/terminalCompletionService.zig").TerminalCompletionService,
    has_editor_focus: *const fn (*anyopaque) bool,
    close_path: *const fn (*anyopaque, []const u8) anyerror!bool,
    close_active: *const fn (*anyopaque) anyerror!bool,
    split_active: *const fn (*anyopaque, EditorGroups.GroupDirection) anyerror!void,
    move_active_editor: *const fn (*anyopaque, []const u8, []const u8, usize) anyerror!void,
    activate_index: *const fn (*anyopaque, usize) anyerror!void,
    show_hover: *const fn (*anyopaque) anyerror!bool,
    goto_symbol: *const fn (*anyopaque) anyerror!bool,
    run_lsp_action: *const fn (*anyopaque, []const u8) anyerror!bool,
    /// Platform secret store used by `context.secrets` and the authentication
    /// service. Null keeps the extension host usable in narrow unit fixtures.
    secrets: ?*secrets.SecretStorageService = null,
    storage: storage.IStorageService,

    pub fn preferredSideBySideDirection(self: Services) EditorGroups.GroupDirection {
        const configuration = self.common.configuration.*;
        return EditorGroups.preferredSideBySideGroupDirection(if (configuration) |config| config.interface() else null);
    }

    pub fn workspaceFolderPath(self: Services) ?[]const u8 {
        const folders = self.workspace.getWorkspace().folders.items;
        if (folders.len == 0) return null;
        return folders[0].resource;
    }

    pub fn configurationData(self: Services, arena: std.mem.Allocator) !std.json.Value {
        self.ensure_configuration_ready(self.common.context);
        const config = self.common.configuration.* orelse return .null;
        return config.getConfigurationData(arena);
    }
};
