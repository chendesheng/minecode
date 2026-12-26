// TUI adapter for the pinned VS Code extension host.
//
// The portable pieces (transport, RPC, generated protocol table, host boot)
// live under `src/vs/workbench/services/extensions/`. This file owns only the
// terminal-specific state: the editor-group model lifecycle and focused editor mirror, the command
// surface Node extensions call back into, and the typed-text path
// through the `type` command.

const smart_selection = @import("../../../editor/contrib/smartSelect/browser/smartSelect.zig");
const std = @import("std");
const builtin = @import("builtin");
const ext_host_proxy = @import("../common/extHostProxy.zig");
const api_coverage = @import("../common/extHostApiCoverage.zig");
const product_mod = @import("../../../platform/product/common/product.zig");
const telemetry_mod = @import("../../../platform/telemetry/node/telemetryUtils.zig");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const manager = @import("../../services/extensions/common/extensionHostManager.zig");
const extension_service = @import("../../services/extensions/common/abstractExtensionService.zig");
const rpc = @import("../../services/extensions/common/rpcProtocol.zig");
const proxyIdentifier = @import("../../services/extensions/common/proxyIdentifier.zig");
const protocol = @import("../common/extHost.protocol.zig");
const time_compat = @import("../../../base/common/timeCompat.zig");
const std_uri = @import("../../../base/common/stdUri.zig");
const Editor = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorDocument = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").EditorDocument;
const LastContentChange = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").LastContentChange;
const ChangeListener = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").ChangeListener;
const TextEdit = @import("../../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").TextEdit;
const extension_status = @import("../../services/extensions/common/extensions.zig");
const StatusEmitter = @import("../../../base/common/event.zig").Emitter(void);
pub const Services = @import("extensionHostServices.zig").Services;
const GroupPane = @import("../../browser/parts/editor/editorGroupView.zig").EditorGroupView(*Tab);
const Tab = @import("../../browser/parts/editor/editorPane.zig").Tab;
const EditorInput = @import("../../common/editor/editorInput.zig").EditorInput;
const EditorService = @import("../../services/editor/browser/editorService.zig").EditorService;
const groups_service = @import("../../services/editor/common/editorGroupsService.zig");
const EditorGroup = groups_service.EditorGroup;
const EditorsChangeEvent = groups_service.EditorsChangeEvent;
const FileEditorInput = @import("../../contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const TextResourceEditorInput = @import("../../common/editor/textResourceEditorInput.zig").TextResourceEditorInput;
const diff_input_mod = @import("../../common/editor/diffEditorInput.zig");
const MultiDiffEditorInput = @import("../../contrib/multiDiffEditor/browser/multiDiffEditorInput.zig").MultiDiffEditorInput;
const Task = @import("../../../base/common/windowDispatch.zig").Task;
const ModelLanguageChangedEvent = @import("../../../editor/common/textModelEvents.zig").ModelLanguageChangedEvent;
const statusbar = @import("../../services/statusbar/browser/statusbar.zig");
const statusbar_part = @import("../../browser/parts/statusbar/statusbarPart.zig");
const configuration = @import("../../../platform/configuration/common/configuration.zig");
const Range = @import("../../../editor/common/core/range.zig").Range;
const view_events = @import("../../../editor/common/viewEvents.zig");
const Selection = @import("../../../editor/common/core/selection.zig").Selection;
const Position = @import("../../../editor/common/core/position.zig").Position;
const CursorColumns = @import("../../../editor/common/core/cursorColumns.zig").CursorColumns;
const ui = @import("ui");
const MainThreadLanguageFeatures = @import("./mainThreadLanguageFeatures.zig").MainThreadLanguageFeatures;
const MainThreadTerminalService = @import("mainThreadTerminalService.zig").MainThreadTerminalService;
const MainThreadTreeViews = @import("mainThreadTreeViews.zig").MainThreadTreeViews;
const ViewsExtensionPoint = @import("viewsExtensionPoint.zig").ViewsExtensionPoint;
const MainThreadQuickOpen = @import("./mainThreadQuickOpen.zig").MainThreadQuickOpen;
const MainThreadQuickDiff = @import("./mainThreadQuickDiff.zig").MainThreadQuickDiff;
const MainThreadDocumentContentProviders = @import("./mainThreadDocumentContentProviders.zig").MainThreadDocumentContentProviders;
const MainThreadDiagnostics = @import("./mainThreadDiagnostics.zig").MainThreadDiagnostics;
const MainThreadStorage = @import("./mainThreadStorage.zig").MainThreadStorage;
const MainThreadStatusBar = @import("./mainThreadStatusBar.zig").MainThreadStatusBar;
const MainThreadClipboard = @import("./mainThreadClipboard.zig").MainThreadClipboard;
const MainThreadLoggerService = @import("./mainThreadLogService.zig").MainThreadLoggerService;
const MainThreadTheming = @import("./mainThreadTheming.zig").MainThreadTheming;
const MainThreadConsole = @import("./mainThreadConsole.zig").MainThreadConsole;
const MainThreadTelemetry = @import("./mainThreadTelemetry.zig").MainThreadTelemetry;
const MainThreadDecorations = @import("./mainThreadDecorations.zig").MainThreadDecorations;
const MainThreadLocalization = @import("./mainThreadLocalization.zig").MainThreadLocalization;
const MainThreadUrls = @import("./mainThreadUrls.zig").MainThreadUrls;
const MainThreadDialogs = @import("./mainThreadDialogs.zig").MainThreadDialogs;

const TerminalInstance = @import("../../contrib/terminal/browser/terminalInstance.zig").TerminalInstance;
const MainThreadCommands = @import("./mainThreadCommands.zig").MainThreadCommands;
const MainThreadConfiguration = @import("./mainThreadConfiguration.zig").MainThreadConfiguration;
const documents_and_editors = @import("./mainThreadDocumentsAndEditors.zig");
const MainThreadDocuments = @import("./mainThreadDocuments.zig").MainThreadDocuments;
const MainThreadTextEditors = @import("./mainThreadTextEditors.zig").MainThreadTextEditors;
const EditSpec = @import("./mainThreadTextEditors.zig").EditSpec;
const editor_tabs = @import("./mainThreadEditorTabs.zig");
const MainThreadEditorTabs = editor_tabs.MainThreadEditorTabs;
const MainThreadWindow = @import("./mainThreadWindow.zig").MainThreadWindow;
const MainThreadExtensionService = @import("./mainThreadExtensionService.zig").MainThreadExtensionService;
const markers_mod = @import("../../../platform/markers/common/markers.zig");
const TextModel = @import("../../../editor/common/model/textModel.zig").TextModel;
const position_converter = @import("../common/positionConverter.zig");
const go_to_commands = @import("../../../editor/contrib/gotoSymbol/browser/goToCommands.zig");
const folding = @import("../../../editor/contrib/folding/browser/folding.zig");
const RevealSpec = @import("./mainThreadTextEditors.zig").RevealSpec;
const TextEditorRevealType = @import("./mainThreadTextEditors.zig").TextEditorRevealType;

const EntryAccessor = statusbar_part.EntryAccessor;

const ActiveDocument = struct {
    owner: *Extensions,
    tab: *Tab,
    dispose_listener: ?usize = null,
    editor_dispose_listener: ?usize = null,
    editor_model_listener: ?usize = null,
    selection_listener: ?usize = null,
    language_listener: ?usize = null,
    editor: *Editor,
    uri: []u8,
    id: []u8,
    language_id: []u8,
    last_visible_range: ?Range = null,
};

const VisibleEditor = struct {
    tab: *Tab,
    editor: *Editor,
    position: usize,
};

/// Source of a cursor-selection change, using upstream's
/// `ICursorSelectionChangedEvent.source` strings. The extension host maps
/// `"mouse"`/`"keyboard"` to `TextEditorSelectionChangeKind` so an extension can
/// tell a user-initiated selection change from its own edit.
pub const SelectionSource = enum {
    keyboard,
    mouse,
    command,

    fn wireName(self: SelectionSource) []const u8 {
        return switch (self) {
            .keyboard => "keyboard",
            .mouse => "mouse",
            .command => "command",
        };
    }
};

pub const Extensions = struct {
    allocator: Allocator,
    io: Io,
    services: Services,
    host: *manager.HostManager,
    /// Loadable Node extensions. The host receives all of them in one
    /// init-data payload; activation events select which one runs.
    descriptions: []manager.ExtensionDescription,
    extension_ptrs: []const *const manager.ExtensionDescription,
    user_data_dir: []u8,
    proposal_policy: manager.ProposalPolicy,
    product_config: ?std.json.Parsed(std.json.Value) = null,
    active: ?*ActiveDocument = null,
    /// All text editors currently exposed through `window.visibleTextEditors`.
    /// Records keep their id for as long as the underlying editor exists;
    /// focus changes only send `newActiveEditor`, never remove/re-add it.
    visible_editors: std.ArrayList(*ActiveDocument) = .empty,
    next_editor_id: usize = 0,
    decoration_count: usize = 0,
    activated: bool = false,
    eager_start_request: ?u32 = null,
    activation_tracker: extension_service.ActivationTracker,
    activation_started: std.StringHashMapUnmanaged(void) = .empty,
    activation_times: std.StringHashMapUnmanaged(extension_status.ActivationTimes) = .empty,
    on_did_change_extensions_status: StatusEmitter,

    runtime_version: u32 = 1,
    pending_delta: ?*PendingDescriptionDelta = null,
    terminal_point_handler: @import("../../../base/common/lifecycle.zig").IDisposable = .none,
    needs_render: bool = false,
    editor_service: EditorService,
    active_editor_listener: ?usize = null,
    workspace_listener: ?usize = null,
    model_added_listener: ?@import("../../../base/common/event.zig").SignalSubscription = null,
    model_removed_listener: ?usize = null,
    visible_editors_listener: ?usize = null,
    group_model_listener: ?usize = null,
    input_resources_listener: ?usize = null,
    add_group_listener: ?usize = null,
    remove_group_listener: ?usize = null,
    move_group_listener: ?usize = null,
    tabs_task: Task = .{},
    models_task: Task = .{},
    rpc_task: Task = .{},
    responsive_task: Task = .{},
    on_unexpected_exit: ?struct {
        context: *anyopaque,
        callback: *const fn (*anyopaque) void,
    } = null,
    unexpected_exit_notified: bool = false,
    active_pumps: usize = 0,
    pump_idle: std.Io.Event = .is_set,
    pump_requested: bool = false,
    restart_command_task: Task = .{},
    models: documents_and_editors.ModelCollection,
    visible_ranges_task: Task = .{},
    /// The active editor whose scroll events are mirrored to the host.
    scroll_listener_editor: ?*Editor = null,
    inline_completions: @import("inlineCompletionSession.zig").Session = undefined,
    language_features_actor: ?MainThreadLanguageFeatures = null,
    progress_actor: ?@import("mainThreadProgress.zig").MainThreadProgress = null,
    file_events_actor: ?@import("mainThreadFileSystemEventService.zig").MainThreadFileSystemEventService = null,
    file_system_actor: @import("mainThreadFileSystem.zig").MainThreadFileSystem,
    output_actor: ?@import("mainThreadOutputService.zig").MainThreadOutputService = null,
    logger_actor: ?MainThreadLoggerService = null,
    clipboard_actor: ?MainThreadClipboard = null,
    theming_actor: ?MainThreadTheming = null,
    telemetry_actor: ?MainThreadTelemetry = null,
    decorations_actor: ?MainThreadDecorations = null,
    localization_actor: ?MainThreadLocalization = null,
    urls_actor: ?MainThreadUrls = null,
    dialogs_actor: ?MainThreadDialogs = null,
    languages_actor: ?@import("mainThreadLanguages.zig").MainThreadLanguages = null,
    quick_diff_actor: ?MainThreadQuickDiff = null,
    quick_open_actor: ?MainThreadQuickOpen = null,
    views_extension_point: ?ViewsExtensionPoint = null,
    tree_views_actor: ?MainThreadTreeViews = null,
    terminal_actor: ?MainThreadTerminalService = null,
    debug_actor: ?@import("mainThreadDebugService.zig").MainThreadDebugService = null,
    testing_actor: ?@import("mainThreadTesting.zig").MainThreadTesting = null,
    git_actor: ?@import("mainThreadGitExtensionService.zig").MainThreadGitExtensionService = null,
    scm_actor: ?@import("mainThreadSCM.zig").MainThreadSCM = null,
    document_content_actor: ?MainThreadDocumentContentProviders = null,
    bulk_edit_actor: ?@import("mainThreadBulkEdits.zig").MainThreadBulkEdits = null,
    diagnostics_actor: ?*MainThreadDiagnostics = null,
    storage_actor: ?MainThreadStorage = null,
    statusbar_actor: ?MainThreadStatusBar = null,
    terminal_completion_provider: @import("../../../base/common/lifecycle.zig").IDisposable = .none,
    secret_state: @import("mainThreadSecretState.zig").SecretState = .{},
    accounts: @import("mainThreadAuthentication.zig").Accounts = undefined,
    task_service: *@import("../../contrib/tasks/browser/abstractTaskService.zig").AbstractTaskService,
    task_actor: @import("mainThreadTask.zig").MainThreadTask = undefined,
    message_service: @import("mainThreadMessageService.zig").MainThreadMessageService = undefined,
    commands_actor: ?MainThreadCommands = null,
    configuration_actor: ?MainThreadConfiguration = null,
    documents_actor: ?MainThreadDocuments = null,
    save_participant: @import("mainThreadSaveParticipant.zig").MainThreadSaveParticipant = undefined,
    save_participant_registered: bool = false,
    pending_document_saves: std.ArrayList(*DocumentSaveRequest) = .empty,
    pending_workspace_saves: std.ArrayList(*WorkspaceSaveRequest) = .empty,
    trust_requests: @import("mainThreadWorkspace.zig").ResourceTrustRequests = undefined,
    workspace_save_all: ?@import("mainThreadWorkspace.zig").SaveAll = null,
    workspace_queries: ?@import("mainThreadWorkspace.zig").WorkspaceQueries = null,
    activation_queries: std.Io.Group = .init,
    disposing: bool = false,
    text_editors_actor: ?MainThreadTextEditors = null,
    editor_tabs_actor: ?MainThreadEditorTabs = null,
    pending_tab_closes: std.ArrayList(*TabCloseRequest) = .empty,
    window_actor: ?MainThreadWindow = null,
    extension_service_actor: ?MainThreadExtensionService = null,
    /// The selections the extension host already knows about. Upstream's
    /// `MainThreadTextEditor` keeps the same mirror and sends a properties
    /// delta only when the selection differs; here it also swallows the echo
    /// of `$trySetSelections`, which the host applied itself.
    last_selections: std.ArrayList(Selection),
    fn selectionSource(self: *Extensions) SelectionSource {
        const source = self.services.window.inputContext().source orelse return .keyboard;
        return switch (source) {
            .keyboard => .keyboard,
            .mouse => .mouse,
        };
    }

    pub const ExtensionPath = extension_service.ExtensionPath;

    pub fn init(
        allocator: Allocator,
        io: Io,
        services: Services,
        extension_paths: []const ExtensionPath,
        user_data_dir: []const u8,
        runtime_dir: []const u8,
    ) !*Extensions {
        return initWithProposalPolicy(allocator, io, services, extension_paths, user_data_dir, runtime_dir, .{});
    }

    pub fn initWithProposalPolicy(allocator: Allocator, io: Io, services: Services, extension_paths: []const ExtensionPath, user_data_dir: []const u8, runtime_dir: []const u8, policy: manager.ProposalPolicy) !*Extensions {
        // Once all actors exist, a failed handshake must follow the very
        // same teardown as a normal host shutdown: bootstrap can already
        // receive provider registrations and schedule editor callbacks.
        const self = try create(allocator, io, services, extension_paths, user_data_dir, runtime_dir, policy);
        errdefer self.deinit();
        try self.boot(runtime_dir);
        try self.attachWindowListeners();
        self.host.attachReadyTask(&self.rpc_task);
        return self;
    }

    fn attachWindowListeners(self: *Extensions) !void {
        try self.registerEditorListeners();
        self.workspace_listener = try self.services.workspace.on_did_change_workspace_folders.listen(self, onWorkspaceChanged);
        self.save_participant = .{
            .allocator = self.allocator,
            .host = self.host,
            .window = self.services.window,
            .models = .{ .context = self, .synchronize = synchronizeSaveModel },
        };
        try self.services.text_files.addDocumentSaveParticipant(self.save_participant.interface());
        self.save_participant_registered = true;
    }

    /// Upstream ExtensionHostManager constructs its RPC customers only after
    /// LocalProcessExtensionHost has received Initialized. Native actors can
    /// be allocated earlier, but must not subscribe to outgoing events until
    /// that same handshake barrier (the first payload must be init JSON).
    fn attachActorListeners(self: *Extensions) !void {
        try self.task_actor.attach();
        try self.secret_state.attach(self.host);
        if (self.output_actor) |*actor| try actor.attach();
        if (self.logger_actor) |*actor| try actor.attach();
        if (self.theming_actor) |*actor| try actor.attach();
        if (self.telemetry_actor) |*actor| try actor.attach();
        if (self.languages_actor) |*actor| try actor.attach();
        if (self.language_features_actor) |*actor| try actor.attachWordDefinitions();
        if (self.file_events_actor) |*actor| try actor.attach();
        if (self.testing_actor) |*actor| try actor.attach();
        if (self.scm_actor) |*actor| try actor.attach();
    }

    /// Non-blocking startup handle for interactive workbench launches: runs
    /// manifest loading, `globalStorage` setup, Node process spawn, socket
    /// accept, and `Ready` handshake on `worker_io`, then completes the RPC
    /// initialization handshake in a cancelable `WorkerIo` fiber without
    /// blocking the first rendered frame.
    pub const AsyncStart = struct {
        pub const Callback = *const fn (context: *anyopaque, host: ?*Extensions, err: ?anyerror) void;

        const dispatch = @import("../../../base/common/windowDispatch.zig");

        allocator: Allocator,
        io: Io,
        services: Services,
        paths: []ExtensionPath,
        user_data_dir: []u8,
        runtime_dir: []u8,
        node_path: ?[]u8 = null,
        enabled_proposals: [][]u8,
        policy: manager.ProposalPolicy,
        context: *anyopaque,
        callback: Callback,
        startup: manager.Startup,

        // Worker-prepared outputs transferred to the window thread.
        descriptions: ?[]manager.ExtensionDescription = null,
        extension_ptrs: ?[]const *const manager.ExtensionDescription = null,
        product_config: ?std.json.Parsed(std.json.Value) = null,
        resolved_data_dir: ?[]u8 = null,
        host: ?*manager.HostManager = null,
        worker_err: ?anyerror = null,

        phase: enum { worker, fiber, done } = .worker,
        worker_completion: Task,
        boot_completion: Task,
        worker_future: Io.Future(void) = undefined,
        boot_group: Io.Group = .init,
        booting_ext: ?*Extensions = null,
        boot_err: ?anyerror = null,

        pub fn start(
            allocator: Allocator,
            io: Io,
            services: Services,
            extension_paths: []const ExtensionPath,
            user_data_dir: []const u8,
            runtime_dir: []const u8,
            policy: manager.ProposalPolicy,
            context: *anyopaque,
            callback: Callback,
        ) !*AsyncStart {
            return startWithRuntime(allocator, io, services, extension_paths, user_data_dir, runtime_dir, null, policy, context, callback);
        }

        pub fn startWithRuntime(
            allocator: Allocator,
            io: Io,
            services: Services,
            extension_paths: []const ExtensionPath,
            user_data_dir: []const u8,
            runtime_dir: []const u8,
            node_path: ?[]const u8,
            policy: manager.ProposalPolicy,
            context: *anyopaque,
            callback: Callback,
        ) !*AsyncStart {
            const host_script = try std.fs.path.join(allocator, &.{ runtime_dir, "extensionHost.mjs" });
            defer allocator.free(host_script);
            std.Io.Dir.cwd().access(io, host_script, .{}) catch return error.ExtensionHostBundleMissing;

            const self = try allocator.create(AsyncStart);
            errdefer allocator.destroy(self);

            const owned_paths = try allocator.alloc(ExtensionPath, extension_paths.len);
            var copied_paths: usize = 0;
            errdefer {
                for (owned_paths[0..copied_paths]) |entry| extension_service.freePath(allocator, entry);
                allocator.free(owned_paths);
            }
            for (extension_paths, 0..) |entry, i| {
                const path = try allocator.dupe(u8, entry.path);
                errdefer allocator.free(path);
                owned_paths[i] = .{
                    .path = path,
                    .contribution_path = if (entry.contribution_path) |location| try allocator.dupe(u8, location) else null,
                    .is_builtin = entry.is_builtin,
                    .is_under_development = entry.is_under_development,
                    .explicit_proposed_api = entry.explicit_proposed_api,
                };
                copied_paths = i + 1;
            }

            const owned_data = try allocator.dupe(u8, user_data_dir);
            errdefer allocator.free(owned_data);
            const owned_runtime = try allocator.dupe(u8, runtime_dir);
            errdefer allocator.free(owned_runtime);
            const owned_node_path = if (node_path) |path| try allocator.dupe(u8, path) else null;
            errdefer if (owned_node_path) |path| allocator.free(path);

            const owned_proposals = try allocator.alloc([]u8, policy.enabled_extensions.len);
            var copied_proposals: usize = 0;
            errdefer {
                for (owned_proposals[0..copied_proposals]) |id| allocator.free(id);
                allocator.free(owned_proposals);
            }
            for (policy.enabled_extensions, 0..) |id, i| {
                owned_proposals[i] = try allocator.dupe(u8, id);
                copied_proposals = i + 1;
            }

            var effective_policy = policy;
            effective_policy.enabled_extensions = owned_proposals;
            effective_policy.product = .null;

            self.* = .{
                .allocator = allocator,
                .io = io,
                .services = services,
                .paths = owned_paths,
                .user_data_dir = owned_data,
                .runtime_dir = owned_runtime,
                .node_path = owned_node_path,
                .enabled_proposals = owned_proposals,
                .policy = effective_policy,
                .context = context,
                .callback = callback,
                .startup = .{ .io = services.window.workerIo() },
                .worker_completion = .{ .queue = services.window, .context = self, .run = onWorkerComplete, .progress = true },
                .boot_completion = .{ .queue = services.window, .context = self, .run = onBootComplete, .progress = true },
            };

            self.worker_future = try services.window.io.concurrent(workerRun, .{self});
            return self;
        }

        fn workerRun(self: *AsyncStart) void {
            defer self.worker_completion.post();
            dispatch.workerCall(self.services.window.io, prepareWorker, .{self}) catch |err| {
                self.worker_err = err;
            };
        }

        fn prepareWorker(self: *AsyncStart) !void {
            const worker_io = self.services.window.workerIo();
            if (self.startup.canceled.load(.acquire)) return error.Canceled;

            const owned_descriptions = try extension_service.readExtensionsCancelable(self.allocator, worker_io, self.paths, &self.startup.canceled);
            errdefer {
                for (owned_descriptions) |*description| description.deinit(self.allocator);
                self.allocator.free(owned_descriptions);
            }
            if (self.startup.canceled.load(.acquire)) return error.Canceled;

            const extension_ptrs = try self.allocator.alloc(*const manager.ExtensionDescription, owned_descriptions.len);
            errdefer self.allocator.free(extension_ptrs);
            for (owned_descriptions, 0..) |*description, index| extension_ptrs[index] = description;

            const cwd = try std.Io.Dir.cwd().realPathFileAlloc(worker_io, ".", self.allocator);
            defer self.allocator.free(cwd);
            const data = try std.fs.path.resolve(self.allocator, &.{ cwd, self.user_data_dir });
            errdefer self.allocator.free(data);

            var product_config: ?std.json.Parsed(std.json.Value) = null;
            errdefer if (product_config) |config| config.deinit();
            const product_path = try std.fs.path.join(self.allocator, &.{ self.runtime_dir, "product.json" });
            defer self.allocator.free(product_path);
            const product_bytes = std.Io.Dir.cwd().readFileAlloc(worker_io, product_path, self.allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (product_bytes) |bytes| {
                defer self.allocator.free(bytes);
                product_config = try product_mod.parseProductConfig(self.allocator, bytes);
            }

            if (self.startup.canceled.load(.acquire)) return error.Canceled;
            const host_script = try std.fs.path.join(self.allocator, &.{ self.runtime_dir, "extensionHost.mjs" });
            defer self.allocator.free(host_script);
            const host = try manager.HostManager.startCancelable(self.allocator, .{
                .node_path = self.node_path,
                .host_script = host_script,
                .extensions = extension_ptrs,
                .workspace_name = "workspace",
                .user_data_dir = data,
                .app_root = self.runtime_dir,
                .parent_pid = @intCast(manager.currentProcessId()),
                .ext_host_commands = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands),
                .ext_host_extension_service = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService),
                .unsupported_reply = ext_host_proxy.unsupportedActorReply,
            }, &self.startup.canceled);
            errdefer host.deinit();

            try self.startup.expectControl(host, 2, manager.startup_timeout_ms);

            self.descriptions = owned_descriptions;
            self.extension_ptrs = extension_ptrs;
            self.product_config = product_config;
            self.resolved_data_dir = data;
            self.host = host;
        }

        fn onWorkerComplete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *AsyncStart = @ptrCast(@alignCast(context));
            self.worker_future.await(self.services.window.io);
            if (self.startup.canceled.load(.acquire)) {
                self.freePrepared();
                self.destroy();
                return false;
            }
            if (self.worker_err) |err| {
                const cb = self.callback;
                const ctx = self.context;
                self.freePrepared();
                self.destroy();
                cb(ctx, null, err);
                return false;
            }

            const owned_descriptions = self.descriptions.?;
            const extension_ptrs = self.extension_ptrs.?;
            const product_config = self.product_config;
            const data = self.resolved_data_dir.?;
            const host = self.host.?;
            self.descriptions = null;
            self.extension_ptrs = null;
            self.product_config = null;
            self.resolved_data_dir = null;
            self.host = null;

            var effective_policy = self.policy;
            if (product_config) |config| effective_policy.product = config.value;

            const ext = Extensions.createFromPrepared(
                self.allocator,
                self.io,
                self.services,
                owned_descriptions,
                extension_ptrs,
                product_config,
                data,
                effective_policy,
                host,
            ) catch |err| {
                host.deinit();
                if (product_config) |config| config.deinit();
                self.allocator.free(data);
                self.allocator.free(extension_ptrs);
                for (owned_descriptions) |*description| description.deinit(self.allocator);
                self.allocator.free(owned_descriptions);
                const cb = self.callback;
                const ctx = self.context;
                self.destroy();
                cb(ctx, null, err);
                return false;
            };
            // Only the transport needs to wake the boot fiber. Registering
            // editor listeners here would send existing documents before init data.
            ext.host.attachReadyTask(&ext.rpc_task);
            self.booting_ext = ext;
            self.phase = .fiber;
            self.boot_group.async(self.services.window.io, bootFiber, .{self});
            return false;
        }

        fn bootFiber(self: *AsyncStart) void {
            defer self.boot_completion.post();
            const ext = self.booting_ext orelse return;
            ext.bootAsync(self.runtime_dir) catch |err| {
                self.boot_err = err;
            };
        }

        fn onBootComplete(context: *anyopaque, _: i64, _: bool) bool {
            const self: *AsyncStart = @ptrCast(@alignCast(context));
            self.boot_group.await(self.services.window.io) catch {};
            self.phase = .done;
            const ext = self.booting_ext;
            self.booting_ext = null;
            const err = self.boot_err;
            const cb = self.callback;
            const ctx = self.context;
            const canceled = self.startup.canceled.load(.acquire);
            self.destroy();
            if (canceled) {
                if (ext) |value| value.deinit();
                return false;
            }
            if (err) |boot_err| {
                if (ext) |value| value.deinit();
                cb(ctx, null, boot_err);
                return false;
            }
            cb(ctx, ext, null);
            return ext != null;
        }

        pub fn cancel(self: *AsyncStart) void {
            self.startup.cancel();
            self.worker_completion.detach();
            self.boot_completion.detach();
            switch (self.phase) {
                .worker => {
                    self.worker_future.cancel(self.services.window.io);
                    self.freePrepared();
                },
                .fiber => {
                    self.boot_group.cancel(self.services.window.io);
                    if (self.booting_ext) |ext| {
                        ext.deinit();
                        self.booting_ext = null;
                    }
                },
                .done => {
                    self.boot_group.await(self.services.window.io) catch {};
                    if (self.booting_ext) |ext| {
                        ext.deinit();
                        self.booting_ext = null;
                    }
                },
            }
            self.destroy();
        }

        fn freePrepared(self: *AsyncStart) void {
            if (self.host) |host| {
                host.deinit();
                self.host = null;
            }
            if (self.product_config) |config| {
                config.deinit();
                self.product_config = null;
            }
            if (self.resolved_data_dir) |data| {
                self.allocator.free(data);
                self.resolved_data_dir = null;
            }
            if (self.extension_ptrs) |ptrs| {
                self.allocator.free(ptrs);
                self.extension_ptrs = null;
            }
            if (self.descriptions) |descriptions| {
                for (descriptions) |*description| description.deinit(self.allocator);
                self.allocator.free(descriptions);
                self.descriptions = null;
            }
        }

        fn destroy(self: *AsyncStart) void {
            // Cancel joins the worker/boot fiber, whose deferred completion
            // can post again after the first cancellation. Unlink both
            // intrusive tasks only after their producers have stopped.
            self.worker_completion.cancel();
            self.boot_completion.cancel();
            extension_service.freePaths(self.allocator, self.paths);
            self.allocator.free(self.user_data_dir);
            self.allocator.free(self.runtime_dir);
            if (self.node_path) |path| self.allocator.free(path);
            for (self.enabled_proposals) |id| self.allocator.free(id);
            self.allocator.free(self.enabled_proposals);
            self.allocator.destroy(self);
        }
    };

    pub fn create(
        allocator: Allocator,
        io: Io,
        services: Services,
        extension_paths: []const ExtensionPath,
        user_data_dir: []const u8,
        runtime_dir: []const u8,
        policy: manager.ProposalPolicy,
    ) !*Extensions {
        const host_script = try std.fs.path.join(allocator, &.{ runtime_dir, "extensionHost.mjs" });
        defer allocator.free(host_script);
        // Fail before reading manifests or spawning node: without the bundle
        // the host can never connect, and reading all 87+ manifests first
        // would waste ~80ms at startup.
        std.Io.Dir.cwd().access(io, host_script, .{}) catch return error.ExtensionHostBundleMissing;

        const owned_descriptions = try extension_service.readExtensions(allocator, io, extension_paths);
        errdefer {
            for (owned_descriptions) |*description| description.deinit(allocator);
            allocator.free(owned_descriptions);
        }
        const extension_ptrs = try allocator.alloc(*const manager.ExtensionDescription, owned_descriptions.len);
        errdefer allocator.free(extension_ptrs);
        for (owned_descriptions, 0..) |*description, index| extension_ptrs[index] = description;

        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
        defer allocator.free(cwd);
        const data = try std.fs.path.resolve(allocator, &.{ cwd, user_data_dir });
        errdefer allocator.free(data);

        // Product authorization is read from the installed runtime, never
        // from a user extension manifest or workspace.
        var product_config: ?std.json.Parsed(std.json.Value) = null;
        errdefer if (product_config) |config| config.deinit();
        const product_path = try std.fs.path.join(allocator, &.{ runtime_dir, "product.json" });
        defer allocator.free(product_path);
        const product_bytes = std.Io.Dir.cwd().readFileAlloc(io, product_path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (product_bytes) |bytes| {
            defer allocator.free(bytes);
            product_config = try product_mod.parseProductConfig(allocator, bytes);
        }
        var effective_policy = policy;
        if (product_config) |config| effective_policy.product = config.value;

        const host = try manager.HostManager.start(allocator, .{
            .host_script = host_script,
            .extensions = extension_ptrs,
            .workspace_name = "workspace",
            .user_data_dir = data,
            .app_root = runtime_dir,
            .parent_pid = @intCast(manager.currentProcessId()),
            .ext_host_commands = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands),
            .ext_host_extension_service = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService),
            .unsupported_reply = ext_host_proxy.unsupportedActorReply,
        });
        errdefer host.deinit();

        return createFromPrepared(allocator, io, services, owned_descriptions, extension_ptrs, product_config, data, effective_policy, host);
    }

    /// Takes ownership of `owned_descriptions`, `extension_ptrs`,
    /// `product_config`, `data`, and `host` on success. On error, the caller
    /// retains ownership of those prepared resources and cleans them up.
    fn createFromPrepared(
        allocator: Allocator,
        io: Io,
        services: Services,
        owned_descriptions: []manager.ExtensionDescription,
        extension_ptrs: []const *const manager.ExtensionDescription,
        product_config: ?std.json.Parsed(std.json.Value),
        data: []u8,
        effective_policy: manager.ProposalPolicy,
        host: *manager.HostManager,
    ) !*Extensions {
        const self = try allocator.create(Extensions);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .services = services,
            .task_service = try services.tasks.resolve(services.tasks.context),
            .file_system_actor = .{ .service = services.file_service, .allocator = allocator, .window = services.window },
            .editor_service = services.common.editors,
            .host = host,
            .descriptions = owned_descriptions,
            .extension_ptrs = extension_ptrs,
            .user_data_dir = data,
            .proposal_policy = effective_policy,
            .product_config = product_config,
            .activation_tracker = extension_service.ActivationTracker.init(allocator),
            .on_did_change_extensions_status = StatusEmitter.init(allocator),
            .last_selections = .empty,
            .models = documents_and_editors.ModelCollection.init(allocator, .{ .context = self, .notify = notifyModelMirror }),
        };

        self.secret_state.secrets = services.secrets;
        self.trust_requests = .{
            .allocator = allocator,
            .service = services.trust_requests,
            .trust = .{ .io = self.io, .workspace = services.workspace, .storage = services.storage },
        };
        self.workspace_save_all = .{ .allocator = allocator, .window = services.window, .editors = self.editor_service.interface() };
        errdefer self.workspace_save_all.?.deinit();
        self.workspace_queries = .{ .allocator = allocator, .io = io, .window = services.window };
        errdefer self.workspace_queries.?.deinit();
        errdefer self.on_did_change_extensions_status.deinit();
        self.rpc_task = .{ .queue = services.window, .context = self, .run = dispatchRpc, .progress = true };
        errdefer self.rpc_task.schedule(null);
        self.responsive_task = .{ .queue = services.window, .context = self, .run = dispatchResponsiveCheck };
        errdefer self.responsive_task.schedule(null);
        self.host.rpc.on_request_sent = .{ .context = self, .callback = scheduleResponsiveCheck };
        self.host.rpc.on_responsive_change = .{ .context = self, .callback = onResponsiveStateChanged };
        self.restart_command_task = .{ .queue = services.window, .context = services.common.commands, .run = runRestartCommand, .progress = true };
        self.models_task = .{ .queue = services.window, .context = self, .run = updateModels, .progress = true };
        self.tabs_task = .{ .queue = services.window, .context = self, .run = updateTabs, .progress = true };
        self.visible_ranges_task = .{ .queue = services.window, .context = self, .run = updateVisibleRanges, .progress = true };
        errdefer self.models.deinit();
        self.inline_completions = .{
            .keys = try .init(services.context_keys.interface()),
            .editors = services.common.editors,
            .configuration = services.common.configuration,
            .io = io,
            .window = services.window,
            .host_context = self,
            .request_frame = requestTerminalFrame,
            .statusbar = services.common.statusbar.interface(),
            .host = self.host,
            .arena = .init(allocator),
            .execute_command = executeInlineCompletionCommand,
        };
        errdefer self.inline_completions.deinit();
        self.message_service = .{ .allocator = allocator, .notification_service = services.notification, .dialog_service = services.dialog };
        errdefer self.message_service.deinit();
        self.storage_actor = MainThreadStorage.initWithStorage(allocator, services.storage);
        try self.storage_actor.?.attachHost(self.host);
        errdefer self.storage_actor.?.deinit();
        self.statusbar_actor = try MainThreadStatusBar.init(allocator, services.common.statusbar, .{
            .context = self,
            .callback = requestTerminalFrame,
        });
        errdefer self.statusbar_actor.?.deinit();
        self.commands_actor = try MainThreadCommands.init(allocator, self.host, .{
            .context = self,
            .execute = executeHostCommand,
        }, services.common.commands, self.descriptions, services.context_keys);
        errdefer self.commands_actor.?.deinit();
        try self.commands_actor.?.attachDeclarations(services.window);
        try self.commands_actor.?.registerExtensionPoints(services.extension_points);
        self.configuration_actor = MainThreadConfiguration.init(
            allocator,
            .{ .context = self, .data = configurationDataHost },
            .{ .context = self, .notify = configurationNotifyHost },
        );
        errdefer self.configuration_actor.?.deinit();
        self.documents_actor = .init(allocator, services.text_model_service, services.window, .{
            .context = self,
            .synchronize = documentsSynchronizeHost,
            .save = documentsSaveHost,
        });
        errdefer self.documents_actor.?.deinit();
        self.text_editors_actor = MainThreadTextEditors.init(allocator, .{
            .context = self,
            .set_selections = textEditorSetSelectionsHost,
            .apply_edits = textEditorApplyEditsHost,
            .show_document = textEditorShowDocumentHost,
            .reveal = textEditorRevealHost,
            .get_model = textEditorModelHost,
            .set_options = textEditorSetOptionsHost,
            .show_editor = textEditorShowEditorHost,
            .hide_editor = textEditorHideEditorHost,
            .code_editor_service = services.code_editor_service,
        });
        self.editor_tabs_actor = MainThreadEditorTabs.init(allocator, .{
            .context = self,
            .notify = editorTabsNotifyHost,
            .move_tab = editorTabsMoveHost,
            .close = editorTabsCloseHost,
        });
        self.window_actor = .{ .allocator = allocator, .window = services.window, .host = .{ .context = self, .open_uri = windowOpenUriHost } };
        self.extension_service_actor = .{ .host = .{
            .context = self,
            .on_will_activate = extensionServiceWillActivateHost,
            .on_did_activate = extensionServiceActivatedHost,
            .as_browser_uri = extensionServiceBrowserUriHost,
            .get_extension = extensionServiceGetExtensionHost,
            .activate_extension = extensionServiceActivateExtensionHost,
        } };
        try self.accounts.init(allocator, services.common.commands, services.common.quick_input, services.common.statusbar.interface(), self.host, services.window, self.descriptions, services.storage, &.{});
        errdefer self.accounts.deinit();
        // Upstream AuthenticationAccessService receives the product service
        // and reads `trustedExtensionAuthAccess`; pass the merged product
        // value to the same owner before any extension can query sessions.
        if (self.product_config) |config| {
            if (config.value == .object) {
                if (config.value.object.get("trustedExtensionAuthAccess")) |trusted| {
                    self.accounts.service.access.setTrustedProductAccess(trusted);
                }
            }
        }
        self.task_service.attachExtensionHost(self.descriptions, .{
            .context = self,
            .activate = activateTaskType,
            .custom_execution_terminal = runTaskInTerminal,
        });
        errdefer self.task_service.detachExtensionHost();
        self.task_actor = .{ .allocator = allocator, .host = self.host, .window = services.window, .service = self.task_service.interface() };
        errdefer self.task_actor.deinit();
        for (self.descriptions) |extension| {
            if (!std.ascii.eqlIgnoreCase(extension.identifier, "vscode.terminal-suggest")) continue;
            self.terminal_completion_provider = try services.terminal_completions.registerTerminalCompletionProvider(.{
                .context = self.host,
                .create = @import("terminalCompletionSession.zig").Session.create,
            });
            break;
        }
        errdefer self.terminal_completion_provider.dispose();
        self.quick_diff_actor = MainThreadQuickDiff.init(allocator, services.quick_diff, services.quick_diff_models, .{
            .context = self,
            .request = quickDiffRequestAsync,
            .notify = quickDiffNotify,
        });
        errdefer self.quick_diff_actor.?.deinit();
        self.quick_open_actor = MainThreadQuickOpen.init(allocator, services.quick_access.interface(), .{ .context = self, .request = quickOpenRequestAsync, .notify = quickOpenNotify });
        errdefer self.quick_open_actor.?.deinit();
        self.document_content_actor = MainThreadDocumentContentProviders.init(allocator, services.text_model_service, .{
            .context = self,
            .request = documentContentRequestAsync,
        });
        errdefer self.document_content_actor.?.deinit();
        self.bulk_edit_actor = .{ .allocator = allocator, .service = services.bulk_edit };
        errdefer self.bulk_edit_actor.?.deinit();
        self.languages_actor = .init(allocator, services.language_status);
        self.languages_actor.?.language_catalog = services.language_catalog;
        self.languages_actor.?.model_service = services.model_service;
        self.languages_actor.?.host = .{ .context = self, .accept_language_ids = acceptLanguageIds };
        errdefer self.languages_actor.?.deinit();
        self.output_actor = .init(allocator, services.output_service, services.views, .{ .context = self, .set_visible_channel = setVisibleOutputChannel });
        errdefer self.output_actor.?.deinit();
        self.logger_actor = MainThreadLoggerService.init(services.logger_service, .{ .context = self, .set_log_level = setLogLevel });
        errdefer self.logger_actor.?.deinit();
        self.clipboard_actor = MainThreadClipboard.init(services.common.clipboard);
        self.theming_actor = MainThreadTheming.init(services.theme_service, .{ .context = self, .on_color_theme_change = onColorThemeChange });
        errdefer self.theming_actor.?.deinit();
        self.telemetry_actor = MainThreadTelemetry.init(.{ .context = self, .initialize_level = initializeTelemetryLevel });
        self.decorations_actor = MainThreadDecorations.init(allocator, services.decorations_service, .{ .context = self, .request = decorationsRequestAsync });
        errdefer self.decorations_actor.?.deinit();
        self.localization_actor = MainThreadLocalization.init(services.file_service);
        self.urls_actor = MainThreadUrls.init(allocator, .{ .context = self, .handle_external_uri = handleExternalUri });
        errdefer self.urls_actor.?.deinit();
        self.dialogs_actor = MainThreadDialogs.init(allocator, services.quick_access.interface());
        self.dialogs_actor.?.default_dir = services.workspaceFolderPath();
        errdefer self.dialogs_actor.?.deinit();
        self.file_events_actor = .init(allocator, services.file_service, .{ .context = self, .notify = notifyFileEvents });
        errdefer self.file_events_actor.?.deinit();
        self.progress_actor = .init(allocator, services.progress_service, .{ .context = self, .cancel = cancelProgress });
        errdefer self.progress_actor.?.deinit();
        self.views_extension_point = ViewsExtensionPoint.init(allocator, services.view_registration_service, services.context_keys, services.common.commands, .{ .context = self, .activate = activateTreeView, .changed = requestTerminalFrame });
        errdefer self.views_extension_point.?.deinit();
        self.tree_views_actor = .{ .allocator = allocator, .extension_point = &self.views_extension_point.?, .views = services.views, .proxy = .{ .context = self, .request = treeViewsRequestAsync, .notify = treeViewsNotify, .execute = executeTreeCommand } };
        try self.views_extension_point.?.registerExtensionPoints(services.extension_points);
        self.terminal_actor = .{
            .allocator = allocator,
            .service = try services.common.terminal_controller.ensureService(),
            .host = .{ .context = self, .notify = terminalNotify, .show = terminalShow, .hide = terminalHide, .dispose = terminalDispose, .changed = requestTerminalFrame },
        };
        errdefer self.terminal_actor.?.deinit();
        const profiles = &self.terminal_actor.?.service.profile_service;
        profiles.attach(.{ .context = self, .activate = activateTaskType, .create = createContributedTerminalProfile });
        self.terminal_point_handler = try profiles.registerExtensionPoint(services.extension_points);
        errdefer self.terminal_point_handler.dispose();
        self.debug_actor = .{ .allocator = allocator, .window = services.window, .service = services.debug_service, .host = .{ .context = self, .request = debugRequest, .notify = debugNotify, .activate = activateTaskType } };
        errdefer self.debug_actor.?.deinit();
        self.testing_actor = .{ .allocator = allocator, .window = services.window, .service = services.testing_service, .host = .{ .context = self, .run = runControllerTests, .notify = testingNotify, .refresh = refreshControllerTests } };
        errdefer self.testing_actor.?.deinit();
        self.scm_actor = .{ .allocator = allocator, .quick_diff = services.quick_diff, .proxy = .{ .context = self, .request = requestSCM, .notify = scmNotify }, .service = services.scm_service, .view_service = services.scm_view_service, .host = .{ .context = self, .notify = scmNotify, .execute = executeSCMCommand } };
        errdefer self.scm_actor.?.deinit();
        if (services.git_model) |model| self.git_actor = .{
            .allocator = allocator,
            .context = self,
            .model = model,
            .send = executeSCMCommand,
        };
        self.registerActors();
        // The same extension-point dispatch handles startup and live deltas.
        // Configuration is available before $initializeConfiguration.
        try self.handleExtensionPoints(null, self.descriptions);
        self.initLanguageActors() catch |err| {
            std.log.warn("language feature actors unavailable: {s}", .{@errorName(err)});
        };
        return self;
    }

    pub fn deinit(self: *Extensions) void {
        self.disposing = true;
        // A window event may be suspended inside an RPC actor. Stop new
        // dispatches and finish those callbacks before disposing their actors.
        self.rpc_task.detach();
        self.responsive_task.detach();
        self.restart_command_task.detach();
        self.on_unexpected_exit = null;
        self.host.rpc.on_request_sent = null;
        self.host.rpc.on_responsive_change = null;
        self.host.disconnectWindow();
        self.pump_idle.waitUncancelable(self.services.window.io);
        self.activation_queries.cancel(self.services.window.io);
        if (self.workspace_queries) |*queries| queries.deinit();
        self.cancelDescriptionDelta(false);
        if (self.workspace_listener) |listener| self.services.workspace.on_did_change_workspace_folders.unlisten(listener);
        if (self.save_participant_registered) self.services.text_files.removeDocumentSaveParticipant(&self.save_participant);
        self.save_participant_registered = false;
        self.trust_requests.deinit();
        if (self.workspace_save_all) |*save_all| save_all.deinit();
        if (self.eager_start_request) |request| self.host.rpc.cancel(request);
        self.eager_start_request = null;
        while (self.pending_document_saves.items.len != 0) {
            const request = self.pending_document_saves.items[self.pending_document_saves.items.len - 1];
            request.channel = null;
            request.document.cancelPendingSave();
        }
        self.pending_document_saves.deinit(self.allocator);
        while (self.pending_workspace_saves.items.len != 0) {
            const request = self.pending_workspace_saves.items[self.pending_workspace_saves.items.len - 1];
            request.channel = null;
            request.document.cancelPendingSave();
        }
        self.pending_workspace_saves.deinit(self.allocator);
        self.file_system_actor.deinit();
        if (self.window_actor) |*actor| actor.deinit();
        if (self.services.quick_access.isOpen()) self.services.quick_access.inputService().hide();
        self.message_service.deinit();
        self.terminal_completion_provider.dispose();
        self.secret_state.deinit();
        self.accounts.deinit();
        self.task_actor.deinit();
        self.task_service.cancelPending();
        self.task_service.detachExtensionHost();
        self.inline_completions.deinit();
        if (self.quick_diff_actor) |*actor| actor.deinit();
        if (self.quick_open_actor) |*actor| actor.deinit();
        if (self.views_extension_point) |*point| point.deinit();
        self.terminal_point_handler.dispose();
        if (self.terminal_actor) |*actor| actor.deinit();
        if (self.testing_actor) |*actor| actor.deinit();
        if (self.debug_actor) |*actor| actor.deinit();
        if (self.git_actor) |*actor| actor.deinit();
        if (self.scm_actor) |*actor| actor.deinit();
        if (self.document_content_actor) |*actor| actor.deinit();
        if (self.bulk_edit_actor) |*actor| actor.deinit();
        if (self.documents_actor) |*actor| actor.deinit();
        self.unregisterEditorListeners();
        self.clearVisibleDocuments();
        if (self.text_editors_actor) |*actor| actor.deinit();
        self.models.deinit();
        if (self.diagnostics_actor) |actor| {
            actor.deinit();
            self.diagnostics_actor = null;
        }
        if (self.language_features_actor) |*actor| actor.deinit();
        if (self.languages_actor) |*actor| actor.deinit();
        if (self.output_actor) |*actor| actor.deinit();
        if (self.logger_actor) |*actor| actor.deinit();
        if (self.theming_actor) |*actor| actor.deinit();
        if (self.decorations_actor) |*actor| actor.deinit();
        if (self.urls_actor) |*actor| actor.deinit();
        if (self.dialogs_actor) |*actor| actor.deinit();
        if (self.file_events_actor) |*actor| actor.deinit();
        if (self.progress_actor) |*actor| actor.deinit();
        self.services.logger_service.clear();
        if (self.storage_actor) |*actor| actor.deinit();
        if (self.statusbar_actor) |*actor| actor.deinit();
        if (self.commands_actor) |*actor| actor.deinit();
        if (self.configuration_actor) |*actor| actor.deinit();
        if (self.editor_tabs_actor) |*actor| actor.deinit();
        for (self.pending_tab_closes.items) |request| {
            request.extensions = null;
            request.channel = null;
        }
        self.pending_tab_closes.deinit(self.allocator);
        self.activation_tracker.deinit();
        if (self.product_config) |config| config.deinit();
        var activated = self.activation_started.keyIterator();
        while (activated.next()) |id| self.allocator.free(id.*);
        self.activation_started.deinit(self.allocator);
        var times = self.activation_times.iterator();
        while (times.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            self.allocator.free(entry.value_ptr.activation_event);
        }
        self.activation_times.deinit(self.allocator);
        self.on_did_change_extensions_status.deinit();
        self.last_selections.deinit(self.allocator);
        self.host.deinit();
        for (self.descriptions) |*description| description.deinit(self.allocator);
        self.allocator.free(self.descriptions);
        self.allocator.free(self.extension_ptrs);
        self.allocator.free(self.user_data_dir);
        self.allocator.destroy(self);
    }

    pub const DeltaResult = enum { unchanged, pending, restart_required };
    pub const DeltaCompletion = struct { context: *anyopaque, complete: *const fn (*anyopaque, bool) void };

    fn handleExtensionPoints(self: *Extensions, previous: ?[]const manager.ExtensionDescription, current: []const manager.ExtensionDescription) !void {
        if (self.commands_actor) |*actor| actor.point_descriptions = current;
        defer if (self.commands_actor) |*actor| {
            actor.point_descriptions = null;
        };
        try extension_service.doHandleExtensionPoints(self.services.extension_points, previous, current);
        try self.services.common.configuration.reloadConfiguration();
    }

    const PendingDescriptionDelta = struct {
        owner: *Extensions,
        delta: extension_service.DescriptionDelta,
        pointers: []*const manager.ExtensionDescription,
        completion: DeltaCompletion,
        request: u32 = undefined,

        fn destroy(self: *PendingDescriptionDelta) void {
            const allocator = self.owner.allocator;
            self.delta.deinit();
            allocator.free(self.pointers);
            allocator.destroy(self);
        }

        fn complete(context: *anyopaque, reply: rpc.Reply) void {
            const self: *PendingDescriptionDelta = @ptrCast(@alignCast(context));
            const owner = self.owner;
            owner.pending_delta = null;
            defer self.destroy();
            if (reply == .err) {
                owner.handleExtensionPoints(self.delta.next, owner.descriptions) catch {};
                self.completion.complete(self.completion.context, false);
                return;
            }
            owner.allocator.free(owner.extension_ptrs);
            owner.descriptions = self.delta.commit(owner.descriptions);
            for (owner.descriptions, self.pointers) |*description, *pointer| pointer.* = description;
            owner.extension_ptrs = self.pointers;
            self.pointers = &.{};
            owner.runtime_version += 1;
            if (owner.commands_actor) |*actor| actor.extensions = owner.descriptions;
            owner.accounts.extensions = owner.descriptions;
            owner.accounts.action.extensions = owner.descriptions;
            owner.task_service.attachExtensionHost(owner.descriptions, .{
                .context = owner,
                .activate = activateTaskType,
                .custom_execution_terminal = runTaskInTerminal,
            });
            for (self.delta.added) |description| owner.activateAddedExtension(description) catch {};
            self.completion.complete(self.completion.context, true);
            owner.requestRender();
        }
    };

    /// The local host owns its extension-description delta. Keep the previous
    /// registry alive until the RPC acknowledgement, then transfer ownership
    /// of unchanged manifests and rebind the actor description consumers.
    pub fn applyDescriptionDelta(self: *Extensions, paths: []const ExtensionPath, completion: DeltaCompletion) !DeltaResult {
        if (self.pending_delta != null) return error.ExtensionOperationInProgress;
        // Upstream ExtensionHostManager.deltaExtensions waits for the host
        // proxy, not for all eager extension activations to settle. Additions
        // must reach the running registry even while $startExtensionHost is
        // still awaiting an unrelated extension's activation promise.
        if (self.host.hasEof()) return .restart_required;
        var delta = extension_service.DescriptionDelta.plan(self.allocator, self.io, self.descriptions, paths, &self.activation_started) catch |err| switch (err) {
            error.RequiresRestart => return .restart_required,
            else => return err,
        };
        var owned = true;
        defer if (owned) delta.deinit();
        if (delta.added.len == 0 and delta.removed.len == 0) return .unchanged;
        const pending = try self.allocator.create(PendingDescriptionDelta);
        errdefer self.allocator.destroy(pending);
        const pointers = try self.allocator.alloc(*const manager.ExtensionDescription, delta.next.len);
        errdefer self.allocator.free(pointers);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const data = try manager.buildExtensionsDeltaWithPolicy(arena.allocator(), self.runtime_version + 1, delta.removed, delta.added, self.proposal_policy);
        pending.* = .{ .owner = self, .delta = delta, .pointers = pointers, .completion = completion };
        // AbstractExtensionService updates affected extension points before
        // sending the host delta. Roll that change back if the RPC fails.
        errdefer self.handleExtensionPoints(delta.next, self.descriptions) catch {};
        try self.handleExtensionPoints(self.descriptions, delta.next);
        pending.request = try self.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService), "$deltaExtensions", &.{.{ .json = data }}, null, .{ .context = pending, .callback = PendingDescriptionDelta.complete });
        self.pending_delta = pending;
        owned = false;
        return .pending;
    }

    pub fn cancelDescriptionDelta(self: *Extensions, notify: bool) void {
        const pending = self.pending_delta orelse return;
        self.pending_delta = null;
        self.host.rpc.cancel(pending.request);
        self.handleExtensionPoints(pending.delta.next, self.descriptions) catch {};
        if (notify) pending.completion.complete(pending.completion.context, false);
        pending.destroy();
    }

    fn activateAddedExtension(self: *Extensions, extension: *const manager.ExtensionDescription) !void {
        var reason: ?[]const u8 = null;
        var has_workspace_contains = false;
        for (extension.activation_events) |event| {
            if (self.host.requested_activation_events.contains(event) or std.mem.eql(u8, event, "*") or std.mem.eql(u8, event, "onStartupFinished")) {
                reason = event;
                break;
            }
            if (std.mem.startsWith(u8, event, "workspaceContains:")) has_workspace_contains = true;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        // Upstream checks workspaceContains for newly added extensions only
        // when an already-requested or eager activation event did not match.
        const identifier_value = try allocator.dupe(u8, extension.identifier);
        if (reason == null) {
            if (!has_workspace_contains) return;
            const WorkspaceFolder = @import("../../../platform/workspace/common/workspace.zig").WorkspaceFolder;
            const dispatch = @import("../../../base/common/windowDispatch.zig");
            const workspace_contains = @import("../../services/extensions/common/workspaceContains.zig");
            const current = self.services.workspace.getWorkspace().folders.items;
            if (self.services.window.scheduler != null) {
                // Run workspaceContains in a window fiber so ripgrep runs on a
                // background worker thread instead of freezing the main TUI thread.
                const Job = struct {
                    owner: *Extensions,
                    arena: std.heap.ArenaAllocator,
                    identifier: []const u8,
                    folders: []WorkspaceFolder,
                    events: [][]const u8,

                    fn run(job: *@This()) void {
                        const owner = job.owner;
                        defer {
                            job.arena.deinit();
                            owner.allocator.destroy(job);
                        }
                        owner.services.window.io.checkCancel() catch return;
                        const matched = dispatch.workerCall(
                            owner.services.window.io,
                            workspace_contains.checkActivateWorkspaceContainsExtension,
                            .{ std.heap.smp_allocator, dispatch.backingIo(owner.io), job.folders, job.events },
                        ) catch return;
                        const activation_event = matched orelse return;
                        defer std.heap.smp_allocator.free(activation_event);
                        if (owner.disposing) return;
                        owner.sendExtensionActivation(job.identifier, activation_event) catch {};
                    }
                };
                const job = try self.allocator.create(Job);
                errdefer self.allocator.destroy(job);
                job.* = .{
                    .owner = self,
                    .arena = .init(self.allocator),
                    .identifier = undefined,
                    .folders = undefined,
                    .events = undefined,
                };
                errdefer job.arena.deinit();
                const ja = job.arena.allocator();
                job.identifier = try ja.dupe(u8, extension.identifier);
                job.folders = try ja.alloc(WorkspaceFolder, current.len);
                for (current, job.folders) |folder, *copy| copy.* = try WorkspaceFolder.create(ja, folder.resource, folder.name, folder.index);
                job.events = try ja.alloc([]const u8, extension.activation_events.len);
                for (extension.activation_events, job.events) |value, *copy| copy.* = try ja.dupe(u8, value);
                try self.activation_queries.concurrent(self.services.window.io, Job.run, .{job});
                return;
            }
            const folders = try allocator.alloc(WorkspaceFolder, current.len);
            for (current, folders) |folder, *copy| copy.* = try WorkspaceFolder.create(allocator, folder.resource, folder.name, folder.index);
            const events = try allocator.alloc([]const u8, extension.activation_events.len);
            for (extension.activation_events, events) |value, *copy| copy.* = try allocator.dupe(u8, value);
            const result = (try dispatch.workerCall(self.services.window.io, workspace_contains.checkActivateWorkspaceContainsExtension, .{ self.allocator, dispatch.backingIo(self.io), folders, events })) orelse return;
            defer self.allocator.free(result);
            try self.sendExtensionActivation(identifier_value, result);
            return;
        }
        try self.sendExtensionActivation(identifier_value, reason.?);
    }

    fn sendExtensionActivation(self: *Extensions, identifier_value: []const u8, event: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const identifier = try manager.extensionIdentifierJson(allocator, identifier_value);
        var activation_reason: std.json.ObjectMap = .empty;
        try activation_reason.put(allocator, "startup", .{ .bool = false });
        try activation_reason.put(allocator, "extensionId", identifier);
        try activation_reason.put(allocator, "activationEvent", .{ .string = event });
        _ = try self.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService), "$activate", &.{ .{ .json = identifier }, .{ .json = .{ .object = activation_reason } } }, null, manager.noop_callback);
    }

    fn registerActors(self: *Extensions) void {
        var nid: u8 = 1;
        while (nid <= protocol.max_nid) : (nid += 1) {
            const entry = protocol.identifier(nid).?;
            if (nid == @backingInt(protocol.MainContext.MainThreadErrors)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeErrors });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadBulkEdits)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeBulkEdits });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadSecretState)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeSecretState });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadAuthentication)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeAuthentication });
            } else if (nid == 26) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeLanguageFeatures });
            } else if (nid == 16) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeDiagnostics });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadDocumentContentProviders)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeDocumentContentProviders });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadTerminalService)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeTerminalService });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadTreeViews)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeTreeViews });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadQuickOpen)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeQuickOpen });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadQuickDiff)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeQuickDiff });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadOutputService)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeOutput });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadLogger)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeLogger });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadLanguages)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeLanguages });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadProgress)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeProgress });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadFileSystemEventService)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeFileEvents });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadFileSystem)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeFileSystem });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadStorage)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeStorage });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadStatusBar)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeStatusBar });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadCommands)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeCommands });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadConfiguration)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeConfiguration });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadDocuments)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeDocuments });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadTextEditors)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeTextEditors });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadEditorTabs)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeEditorTabs });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadSCM)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeSCM });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadDebugService)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeDebug });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadTesting)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeTesting });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadTask)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeTask });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadWindow)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeWindow });
            } else if (nid == @backingInt(protocol.MainContext.MainThreadExtensionService)) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeExtensionService });
            } else if (nid == protocol.MainThreadClipboard.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeClipboard });
            } else if (nid == protocol.MainThreadConsole.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeConsole });
            } else if (nid == protocol.MainThreadTelemetry.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeTelemetry });
            } else if (nid == protocol.MainThreadDecorations.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeDecorations });
            } else if (nid == protocol.MainThreadLocalization.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeLocalization });
            } else if (nid == protocol.MainThreadUrls.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeUrls });
            } else if (nid == protocol.MainThreadDialogs.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeDialogs });
            } else if (nid == protocol.MainThreadMessageService.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeMessages });
            } else if (nid == protocol.MainThreadWorkspace.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeWorkspace });
            } else if (nid == protocol.MainThreadLanguageModelTools.nid) {
                self.host.setActor(.{ .nid = nid, .sid = entry.sid }, .{ .context = self, .invoke = invokeToolInventory });
            }
        }
        for (api_coverage.implemented_main_thread_actors) |supported| {
            if (self.host.rpc.actors[supported] == null) @panic("extension API coverage ledger lists an unregistered actor");
        }
    }

    fn initLanguageActors(self: *Extensions) !void {
        const features = self.services.common.language_features.* orelse return;
        const marker_service = self.services.marker_service orelse return;
        self.language_features_actor = try MainThreadLanguageFeatures.init(self.allocator, features, .{
            .context = self,
            .request = languageFeaturesRequest,
            .notify = languageFeaturesNotify,
            .request_async = languageFeaturesRequestAsync,
        });
        self.language_features_actor.?.workspace_symbol_registry = try self.services.workspace_symbols.get();
        self.language_features_actor.?.text_model_resolver = self.services.text_model_service;
        self.language_features_actor.?.language_catalog = self.services.language_catalog;
        try self.inline_completions.start(&self.language_features_actor.?);
        self.diagnostics_actor = try MainThreadDiagnostics.init(self.allocator, marker_service, .{
            .context = self,
            .notify = diagnosticsNotify,
        }, .{ .context = self, .model_for = diagnosticsModelFor });
    }

    fn languageFeaturesRequest(context: *anyopaque, allocator: Allocator, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, timeout_ms: u32) anyerror!std.json.Value {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const actor = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostLanguageFeatures);
        if (@import("ui").WorkerIo.inFiber(self.services.window.io))
            return self.host.requestAwait(self.services.window, allocator, actor, method, args, token, timeout_ms);
        return self.host.requestSync(allocator, actor, method, args, token, timeout_ms);
    }

    const AsyncActorRequest = struct {
        owner: *Extensions,
        request_id: u32,
        callback: rpc.ReplyCallback,
        late_release_method: ?[]const u8 = null,
        late_release_field: []const u8 = "cacheId",
        late_release_handle: i64 = 0,

        fn complete(context: *anyopaque, reply: rpc.Reply) void {
            const self: *AsyncActorRequest = @ptrCast(@alignCast(context));
            const allocator = self.owner.allocator;
            const callback = self.callback;
            allocator.destroy(self);
            callback.call(reply);
        }
        fn cancel(context: *anyopaque) void {
            const self: *AsyncActorRequest = @ptrCast(@alignCast(context));
            const owner = self.owner;
            const request_id = self.request_id;
            if (self.late_release_method != null) {
                owner.host.rpc.setLateReplyRelease(request_id, .{ .context = self, .callback = releaseLateReply });
                owner.host.rpc.cancel(request_id);
                // If the protocol was already disposed, `canceled_releases`
                // did not store `self`; free it now so nothing leaks.
                if (!owner.host.rpc.canceled_releases.contains(request_id)) {
                    owner.allocator.destroy(self);
                }
                return;
            }
            owner.host.rpc.cancel(request_id);
            owner.allocator.destroy(self);
        }
        fn releaseLateReply(context: *anyopaque, reply: rpc.Reply) void {
            const self: *AsyncActorRequest = @ptrCast(@alignCast(context));
            const owner = self.owner;
            const method = self.late_release_method;
            const field = self.late_release_field;
            const handle = self.late_release_handle;
            owner.allocator.destroy(self);
            if (owner.disposing or owner.host.rpc.disposed) return;
            const release_method = method orelse return;
            const value = reply.jsonValue() orelse return;
            if (value != .object) return;
            const cid = value.object.get(field) orelse return;
            if (cid != .integer) return;
            owner.host.notify(
                ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostLanguageFeatures),
                release_method,
                &.{ .{ .json = .{ .integer = handle } }, .{ .json = .{ .integer = cid.integer } } },
            ) catch {};
        }
    };

    fn lateReleaseSpec(actor: protocol.ExtHostContext, method: []const u8) ?struct { []const u8, []const u8 } {
        if (actor != .ExtHostLanguageFeatures) return null;
        if (std.mem.eql(u8, method, "$provideCompletionItems")) return .{ "$releaseCompletionItems", "x" };
        if (std.mem.eql(u8, method, "$provideCodeLenses")) return .{ "$releaseCodeLenses", "cacheId" };
        if (std.mem.eql(u8, method, "$provideCodeActions")) return .{ "$releaseCodeActions", "cacheId" };
        if (std.mem.eql(u8, method, "$provideDocumentLinks")) return .{ "$releaseDocumentLinks", "cacheId" };
        if (std.mem.eql(u8, method, "$provideInlayHints")) return .{ "$releaseInlayHints", "cacheId" };
        if (std.mem.eql(u8, method, "$provideSignatureHelp")) return .{ "$releaseSignatureHelp", "id" };
        return null;
    }

    fn languageFeaturesRequestAsync(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostLanguageFeatures, method, args, callback);
    }

    fn quickDiffRequestAsync(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostQuickDiff, method, args, callback);
    }

    fn documentContentRequestAsync(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostDocumentContentProviders, method, args, callback);
    }

    fn decorationsRequestAsync(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostDecorations, method, args, callback);
    }

    fn handleExternalUri(context: *anyopaque, handle: u32, uri: std.json.Value) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostUrls),
            "$handleExternalUri",
            &.{ .{ .json = .{ .integer = handle } }, .{ .json = uri } },
        );
    }

    pub fn requestActorAsync(context: *anyopaque, actor: protocol.ExtHostContext, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const pending = try self.allocator.create(AsyncActorRequest);
        errdefer self.allocator.destroy(pending);
        pending.* = .{ .owner = self, .request_id = 0, .callback = callback };
        if (lateReleaseSpec(actor, method)) |spec| {
            if (args.len > 0 and args[0] == .json and args[0].json == .integer) {
                pending.late_release_method = spec[0];
                pending.late_release_field = spec[1];
                pending.late_release_handle = args[0].json.integer;
            }
        }
        pending.request_id = try self.host.call(ext_host_proxy.identifierFromEnum(actor), method, args, @import("../../../base/common/cancellation.zig").CancellationToken.None, .{ .context = pending, .callback = AsyncActorRequest.complete });
        return .{ .context = pending, .disposeFn = AsyncActorRequest.cancel };
    }

    fn terminalNotify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostTerminalService), method, args);
    }

    fn terminalShow(context: *anyopaque, id: usize, preserve_focus: bool) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.services.common.terminal_controller.revealTerminal(id, preserve_focus);
    }

    fn terminalHide(context: *anyopaque, id: usize) void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        self.services.common.terminal_controller.hideExtensionTerminal(id);
    }

    fn terminalDispose(context: *anyopaque, id: usize) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.services.common.terminal_controller.disposeInstance(id, .extension);
    }

    fn invokeTerminalService(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.terminal_actor) |*actor| return actor.invoke(method, args, arena);
        return error.ExtensionHostUnavailable;
    }

    fn activateTreeView(context: *anyopaque, id: []const u8) void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const event = std.fmt.allocPrint(self.allocator, "onView:{s}", .{id}) catch return;
        defer self.allocator.free(event);
        self.host.activateByEvent(event, 0) catch {};
    }

    fn treeViewsRequestAsync(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostTreeViews, method, args, callback);
    }

    fn treeViewsNotify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostTreeViews), method, args);
    }

    fn executeTreeCommand(context: *anyopaque, id: []const u8, args: std.json.Value) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.commands_actor) |*actor| if (actor.registrations.contains(id)) {
            return self.host.executeContributedCommand(id, if (args == .array) args.array.items else &.{});
        };
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        _ = try executeHostCommand(context, id, args, arena.allocator());
    }

    fn invokeTreeViews(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, _: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.tree_views_actor) |*actor| return actor.invoke(method, args);
        return error.ExtensionHostUnavailable;
    }

    fn quickOpenRequestAsync(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostQuickOpen, method, args, callback);
    }

    fn quickOpenNotify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostQuickOpen), method, args);
    }

    fn invokeQuickOpen(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, _: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.quick_open_actor) |*actor| return actor.invoke(method, args, token);
        return error.ExtensionHostUnavailable;
    }

    fn quickDiffNotify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostQuickDiff), method, args);
    }

    fn languageFeaturesNotify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostLanguageFeatures), method, args);
    }

    fn diagnosticsNotify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostDiagnostics), method, args);
    }

    fn requestTerminalFrame(context: *anyopaque) void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        self.requestRender();
    }

    fn diagnosticsModelFor(context: *anyopaque, resource: markers_mod.Resource) ?*TextModel {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const key = resource.key(self.allocator) catch return null;
        defer self.allocator.free(key);
        return self.models.modelForResource(key);
    }

    fn invokeBulkEdits(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.bulk_edit_actor) |*actor| return actor.invoke(method, args, arena);
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadBulkEdits.nid, method, arena);
    }

    fn invokeDocumentContentProviders(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        _ = arena;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.document_content_actor) |*actor| return actor.invoke(method, args);
        return .empty;
    }

    fn invokeQuickDiff(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        _ = arena;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.quick_diff_actor) |*actor| return actor.invoke(method, args);
        return .empty;
    }

    fn invokeLanguageFeatures(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.language_features_actor) |*actor| return actor.invoke(method, args, token, arena);
        return .empty;
    }

    fn invokeDiagnostics(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.diagnostics_actor) |actor| return actor.invoke(method, args, arena);
        return .empty;
    }

    fn setVisibleOutputChannel(context: *anyopaque, id: ?[]const u8) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostOutputService), "$setVisibleChannel", &.{.{ .json = if (id) |value| .{ .string = value } else .null }});
    }

    fn invokeOutput(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.output_actor) |*actor| return actor.invoke(method, args, arena);
        return .{ .err = .{ .name = "Unavailable", .message = method } };
    }

    fn setLogLevel(context: *anyopaque, level: @import("../../../platform/log/common/log.zig").LogLevel, resource: ?std.Uri) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const actor = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostLogLevelServiceShape);
        if (resource) |uri| {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const json_uri = try std_uri.jsonComponents(arena.allocator(), uri);
            try self.host.notify(actor, "$setLogLevel", &.{ .{ .json = .{ .integer = @backingInt(level) } }, .{ .json = json_uri } });
        } else {
            try self.host.notify(actor, "$setLogLevel", &.{.{ .json = .{ .integer = @backingInt(level) } }});
        }
    }

    fn onColorThemeChange(context: *anyopaque, scheme: []const u8) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostTheming),
            "$onColorThemeChange",
            &.{.{ .json = .{ .string = scheme } }},
        );
    }

    fn initializeTelemetryLevel(context: *anyopaque, level: i64, supports_telemetry: bool) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var product_config: std.json.ObjectMap = .empty;
        try product_config.put(arena.allocator(), "usage", .{ .bool = false });
        try product_config.put(arena.allocator(), "error", .{ .bool = false });
        try self.host.notify(
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostTelemetry),
            "$initializeTelemetryLevel",
            &.{ .{ .json = .{ .integer = level } }, .{ .json = .{ .bool = supports_telemetry } }, .{ .json = .{ .object = product_config } } },
        );
    }

    fn invokeLogger(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.logger_actor) |*actor| return actor.invoke(method, args, arena);
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadLogger.nid, method, arena);
    }

    fn invokeConsole(_: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        return MainThreadConsole.invoke(method, args, arena);
    }

    fn invokeTelemetry(_: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        return MainThreadTelemetry.invoke(method, args, arena);
    }

    fn invokeDecorations(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.decorations_actor) |*actor| return actor.invoke(method, args, arena);
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadDecorations.nid, method, arena);
    }

    fn invokeLocalization(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.localization_actor) |*actor| return actor.invoke(method, args, arena);
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadLocalization.nid, method, arena);
    }

    fn invokeUrls(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.urls_actor) |*actor| return actor.invoke(method, args, arena);
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadUrls.nid, method, arena);
    }

    fn invokeDialogs(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.dialogs_actor) |*actor| {
            actor.default_dir = self.services.workspaceFolderPath();
            self.requestRender();
            return actor.invoke(method, args, arena);
        }
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadDialogs.nid, method, arena);
    }

    fn acceptLanguageIds(context: *anyopaque, language_ids: []const []const u8) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        var ids = std.json.Array.init(arena.allocator());
        for (language_ids) |id| try ids.append(.{ .string = id });
        try self.host.notify(
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostLanguages),
            "$acceptLanguageIds",
            &.{.{ .json = .{ .array = ids } }},
        );
    }

    fn invokeLanguages(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.languages_actor) |*actor| {
            const reply = try actor.invokeWithArena(method, args, arena);
            self.requestRender();
            return reply;
        }
        return .{ .err = .{ .name = "Unavailable", .message = method } };
    }

    fn cancelProgress(context: *anyopaque, handle: i64) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostProgress), "$acceptProgressCanceled", &.{.{ .json = .{ .integer = handle } }});
    }

    fn invokeProgress(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, _: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.progress_actor) |*actor| return actor.invoke(method, args);
        return .{ .err = .{ .name = "Unavailable", .message = method } };
    }

    fn notifyFileEvents(context: *anyopaque, event: std.json.Value) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostFileSystemEventService), "$onFileEvent", &.{.{ .json = event }});
    }

    fn invokeFileEvents(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.file_events_actor) |*actor| return actor.invoke(method, args, arena);
        return .{ .err = .{ .name = "Unavailable", .message = method } };
    }

    fn invokeFileSystem(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return self.file_system_actor.invokeAsync(method, args, arena);
    }

    fn invokeStorage(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.storage_actor) |*actor| return actor.invoke(method, args, arena);
        return .empty;
    }

    fn invokeStatusBar(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.statusbar_actor) |*actor| return actor.invoke(method, args, arena);
        return .empty;
    }

    fn invokeCommands(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, method, "$executeCommand") and args.len > 1 and args[0] == .json and args[0].json == .string and std.mem.eql(u8, args[0].json.string, "_minecode.git.state")) {
            if (args[1] != .json or args[1].json != .array) return error.InvalidArguments;
            const actor = if (self.git_actor) |*actor| actor else return error.NoGit;
            return actor.invoke(arena, args[1].json.array.items);
        }
        if (std.mem.eql(u8, method, "$executeCommand") and args.len > 1 and args[0] == .json and args[0].json == .string and std.mem.eql(u8, args[0].json.string, "_executeCodeLensProvider")) {
            if (args[1] != .json or args[1].json != .array or args[1].json.array.items.len == 0) return error.InvalidArguments;
            const parameters = args[1].json.array.items;
            const components = try std_uri.componentsFromJson(parameters[0], arena);
            const key = try std_uri.resourceKeyFromComponents(arena, components);
            const document = self.models.documentForResource(key) orelse return error.InvalidArguments;
            const count: ?usize = if (parameters.len > 1) switch (parameters[1]) {
                .null => null,
                .integer => |number| @intCast(@max(0, number)),
                .float => |number| if (std.math.isFinite(number) and number <= @as(f64, @floatFromInt(std.math.maxInt(i32)))) @intFromFloat(@ceil(@max(0, number))) else return error.InvalidArguments,
                else => return error.InvalidArguments,
            } else null;
            const provider = if (self.language_features_actor) |*actor| actor else return error.LanguageFeaturesUnavailable;
            return provider.executeCodeLensCommand(document, count, self.services.common.commands, self.services.window);
        }
        if (std.mem.eql(u8, method, "$executeCommand") and args.len > 1 and args[0] == .json and args[0].json == .string and std.mem.eql(u8, args[0].json.string, "_executeCodeActionProvider")) {
            if (args[1] != .json or args[1].json != .array or args[1].json.array.items.len < 2) return error.InvalidArguments;
            const parameters = args[1].json.array.items;
            const components = try std_uri.componentsFromJson(parameters[0], arena);
            const key = try std_uri.resourceKeyFromComponents(arena, components);
            const resource: std.Uri = .{ .scheme = components.scheme, .host = if (components.authority.len != 0) .{ .raw = components.authority } else null, .path = .{ .raw = components.path }, .query = if (components.query.len != 0) .{ .raw = components.query } else null, .fragment = if (components.fragment.len != 0) .{ .raw = components.fragment } else null };
            const kind = if (parameters.len > 2 and parameters[2] == .string) parameters[2].string else null;
            const count: usize = if (parameters.len > 3 and parameters[3] == .integer and parameters[3].integer > 0) @intCast(parameters[3].integer) else 0;
            const provider = if (self.language_features_actor) |*actor| actor else return error.LanguageFeaturesUnavailable;
            return provider.executeCodeActionCommand(resource, parameters[1], kind, count, self.models.documentForResource(key), self.services.text_model_service, self.services.common.commands, self.services.window);
        }
        if (std.mem.eql(u8, method, "$executeCommand") and args.len > 1 and args[0] == .json and args[0].json == .string) if (@import("mainThreadLanguageFeatures.zig").ModelPositionCommand.fromId(args[0].json.string)) |command| {
            if (args[1] != .json or args[1].json != .array or args[1].json.array.items.len < 2) return error.InvalidArguments;
            const parameters = args[1].json.array.items;
            const components = try std_uri.componentsFromJson(parameters[0], arena);
            const key = try std_uri.resourceKeyFromComponents(arena, components);
            const resource: std.Uri = .{
                .scheme = components.scheme,
                .host = if (components.authority.len != 0) .{ .raw = components.authority } else null,
                .path = .{ .raw = components.path },
                .query = if (components.query.len != 0) .{ .raw = components.query } else null,
                .fragment = if (components.fragment.len != 0) .{ .raw = components.fragment } else null,
            };
            if (parameters[1] != .object) return error.InvalidArguments;
            const line = parameters[1].object.get("lineNumber") orelse return error.InvalidArguments;
            const column = parameters[1].object.get("column") orelse return error.InvalidArguments;
            if (line != .integer or column != .integer or line.integer < 1 or column.integer < 1) return error.InvalidArguments;
            const provider = if (self.language_features_actor) |*actor| actor else return error.LanguageFeaturesUnavailable;
            return provider.executeModelPositionCommand(command, resource, Position.init(@intCast(line.integer), @intCast(column.integer)), self.models.documentForResource(key), self.services.text_model_service, self.services.common.commands, self.services.window);
        };
        if (self.commands_actor) |*actor| return actor.invoke(method, args, arena);
        return .empty;
    }

    fn invokeSecretState(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return self.secret_state.invoke(self.host, method, args, arena);
    }

    fn invokeAuthentication(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return self.accounts.invoke(method, args, arena);
    }

    fn invokeConfiguration(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.configuration_actor) |*actor| return actor.invokeAsync(method, args, arena);
        return .empty;
    }

    fn invokeDocuments(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.documents_actor) |*actor| return actor.invoke(method, args, arena);
        return .empty;
    }

    fn invokeTextEditors(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.text_editors_actor) |*actor| return actor.invoke(method, args, arena);
        return .empty;
    }

    fn invokeEditorTabs(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.editor_tabs_actor) |*actor| return actor.invoke(method, args, arena);
        return .empty;
    }

    fn invokeErrors(_: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        return @import("mainThreadErrors.zig").invoke(method, args, arena);
    }

    fn scmNotify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostSCM), method, args);
    }

    fn executeSCMCommand(context: *anyopaque, id: []const u8, args: []const std.json.Value) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.executeContributedCommand(id, args);
    }

    fn requestSCM(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostSCM, method, args, callback);
    }

    fn invokeSCM(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.scm_actor) |*actor| return actor.invoke(method, args, arena);
        return error.ExtensionHostUnavailable;
    }

    fn debugRequest(context: *anyopaque, arena: Allocator, method: []const u8, args: []const rpc.Arg, after_token: bool) !std.json.Value {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return self.host.requestAwait(self.services.window, arena, ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostDebugService), method, args, if (after_token) .None else null, 60_000);
    }

    fn debugNotify(context: *anyopaque, method: []const u8, args: []const rpc.Arg) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostDebugService), method, args);
    }

    fn invokeDebug(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.debug_actor) |*actor| return actor.invoke(method, args, arena);
        return error.ExtensionHostUnavailable;
    }

    fn invokeTesting(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.testing_actor) |*actor| return actor.invokeAsyncWithToken(method, args, token, arena);
        return error.ExtensionHostUnavailable;
    }

    fn runControllerTests(context: *anyopaque, arena: Allocator, request: std.json.Value, token: @import("../../../base/common/cancellation.zig").CancellationToken) !std.json.Value {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return self.host.requestAwait(self.services.window, arena, ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostTesting), "$runControllerTests", &.{.{ .json = request }}, token, std.math.maxInt(u32));
    }

    fn refreshControllerTests(context: *anyopaque, arena: Allocator, controller: []const u8) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const identifier = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostTesting);
        _ = try self.host.requestAwait(self.services.window, arena, identifier, "$refreshTests", &.{.{ .json = .{ .string = controller } }}, .None, std.math.maxInt(u32));
        // Flush the extension host collection before reporting refresh
        // completion to the terminal view's event-driven context.
        _ = try self.host.requestAwait(self.services.window, arena, identifier, "$syncTests", &.{}, null, std.math.maxInt(u32));
    }

    fn testingNotify(context: *anyopaque, method: []const u8, values: []const std.json.Value) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const args = try arena.allocator().alloc(rpc.Arg, values.len);
        for (values, args) |value, *arg| arg.* = .{ .json = value };
        const identifier = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostTesting);
        try self.host.notify(identifier, method, args);
    }

    fn invokeTask(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return self.task_actor.invokeAsync(method, args, arena);
    }

    fn invokeWindow(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.window_actor) |*actor| return actor.invokeAsync(method, args, arena);
        return .empty;
    }

    fn invokeExtensionService(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        _ = token;
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.extension_service_actor) |*actor| return actor.invoke(method, args, arena);
        return .empty;
    }

    fn windowOpenUriHost(context: *anyopaque, uri: std.json.Value) anyerror!bool {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (uri != .object) return false;
        const scheme = uri.object.get("scheme") orelse return false;
        if (scheme != .string) return false;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const opener = @import("../../../platform/opener/common/opener.zig");
        if (std.mem.eql(u8, scheme.string, "file")) {
            const path = uriPath(uri) orelse return false;
            return @import("../../../base/common/windowDispatch.zig").workerCall(self.services.window.io, opener.openExternalPath, .{ self.allocator, self.io, path }) catch false;
        }
        const components = try std_uri.componentsFromJson(uri, a);
        const url = try std_uri.resourceKeyFromComponents(a, components);
        for (url) |byte| if (byte < 32 or byte == 127) return false;
        if (!opener.isExternalLink(url)) return false;
        return @import("../../../base/common/windowDispatch.zig").workerCall(self.services.window.io, opener.openExternal, .{ self.allocator, self.io, url }) catch false;
    }

    fn extensionServiceWillActivateHost(context: *anyopaque, identifier: []const u8) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const owned = try std.ascii.allocLowerString(self.allocator, identifier);
        if (self.activation_started.contains(owned)) {
            self.allocator.free(owned);
            return;
        }
        errdefer self.allocator.free(owned);
        try self.activation_started.put(self.allocator, owned, {});
        self.on_did_change_extensions_status.fire({}) catch {};
    }

    fn extensionServiceActivatedHost(context: *anyopaque, identifier: []const u8, times: extension_status.ActivationTimes) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const owned = try std.ascii.allocLowerString(self.allocator, identifier);
        errdefer self.allocator.free(owned);
        const event = try self.allocator.dupe(u8, times.activation_event);
        errdefer self.allocator.free(event);
        var next = times;
        next.activation_event = event;
        const entry = try self.activation_times.getOrPut(self.allocator, owned);
        if (entry.found_existing) {
            self.allocator.free(owned);
            self.allocator.free(entry.value_ptr.activation_event);
        }
        entry.value_ptr.* = next;
        self.activated = true;
        self.on_did_change_extensions_status.fire({}) catch {};
    }

    pub fn interface(self: *Extensions) extension_status.IExtensionStatusService {
        return .{ .context = self, .get_status = getExtensionStatus, .on_did_change_extensions_status = &self.on_did_change_extensions_status };
    }

    fn getExtensionStatus(context: *anyopaque, identifier: []const u8) ?extension_status.IExtensionsStatus {
        const self: *Extensions = @ptrCast(@alignCast(context));
        for (self.descriptions) |description| {
            if (!std.ascii.eqlIgnoreCase(description.identifier, identifier)) continue;
            if (description.manifest != .object or !description.manifest.object.contains("main")) return null;
            return .{
                .activation_started = self.activation_started.contains(description.identifier),
                .activation_times = self.activation_times.get(description.identifier),
            };
        }
        return null;
    }

    fn extensionServiceBrowserUriHost(_: *anyopaque, uri: std.json.Value) std.json.Value {
        return uri;
    }

    fn extensionServiceGetExtensionHost(context: *anyopaque, identifier: []const u8, arena: Allocator) anyerror!?std.json.Value {
        const self: *Extensions = @ptrCast(@alignCast(context));
        for (self.descriptions) |*description| {
            if (std.ascii.eqlIgnoreCase(description.identifier, identifier)) {
                return try manager.extensionDescriptionJson(arena, description, self.proposal_policy);
            }
        }
        return null;
    }

    fn extensionServiceActivateExtensionHost(context: *anyopaque, identifier: std.json.Value, reason: std.json.Value) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        _ = try self.host.call(
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService),
            "$activate",
            &.{ .{ .json = identifier }, .{ .json = reason } },
            null,
            manager.noop_callback,
        );
    }

    fn editorTabsNotifyHost(context: *anyopaque, method: []const u8, model: std.json.Value) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        var args = [_]rpc.Arg{.{ .json = model }};
        _ = self.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostEditorTabs), method, &args, null, manager.noop_callback) catch {};
    }

    fn editorTabsMoveHost(context: *anyopaque, tab_id: []const u8, requested_index: i64, column: i64, preserve_focus: bool) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const target = (try self.findTabById(tab_id)) orelse return error.UnknownTab;
        const opening = self.editor_service.opening orelse return error.EditorOpeningUnavailable;
        const group_actions = opening.group_actions;
        const part = self.editor_service.part;
        const previous_group = part.service.activeGroup().id;
        const columns = @import("../../services/editor/common/editorGroupColumn.zig");
        const preference = group_actions.preferredSideBySideDirection();
        const target_id = try columns.columnToEditorGroup(part.interface(), self.allocator, preference, column);
        const dest = if (std.math.cast(u32, target_id)) |id| part.viewForGroup(part.service.getGroup(id) orelse return error.UnknownTabGroup) orelse return error.UnknownTabGroup else blk: {
            const ordered = try part.orderedViews(self.allocator);
            defer self.allocator.free(ordered);
            if (ordered.len == 0) return error.UnknownTabGroup;
            break :blk try part.addGroup(ordered[ordered.len - 1], if (column == columns.SIDE_GROUP) preference else .RIGHT);
        };
        if (preserve_focus) if (part.service.getGroup(previous_group)) |group| part.service.activateGroup(group);
        const length = dest.group.model.count();
        const index = if (requested_index < 0 or requested_index > @as(i64, @intCast(length))) length else @as(usize, @intCast(requested_index));
        if (target.pane != dest and target.tab.input.canMove(target.pane.group.id, dest.group.id) != .yes) return error.EditorMoveVetoed;
        _ = try target.pane.moveEditor(dest, target.tab, .{ .pinned = true, .sticky = target.pane.group.model.isSticky(.{ .editor = target.tab.input }), .active = true, .preserve_focus = preserve_focus, .index = @intCast(index) }, group_actions.transfer.copy.lifecycle);
        if (target.pane != dest and target.pane.group.model.count() == 0) part.collapseGroup(target.pane, group_actions.transfer);
        self.requestRender();
    }

    const LocatedTab = struct { pane: *GroupPane, tab: *Tab };

    fn findTabById(self: *Extensions, id: []const u8) !?LocatedTab {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        for (self.editor_service.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (std.mem.eql(u8, id, try tabId(arena.allocator(), pane.group.id, tab.input))) return .{ .pane = pane, .tab = tab };
            }
        }
        return null;
    }

    fn editorTabsCloseHost(context: *anyopaque, kind: editor_tabs.CloseKind, ids: []const std.json.Value, preserve_focus: bool) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return TabCloseRequest.create(self, kind, ids, preserve_focus);
    }

    /// Upstream groups all close targets by editor group and awaits each
    /// group's confirmation. The native dialog callback is the continuation
    /// of that promise; the RPC request stays pending until it settles.
    const TabCloseRequest = struct {
        allocator: Allocator,
        extensions: ?*Extensions,
        arena: std.heap.ArenaAllocator,
        kind: editor_tabs.CloseKind,
        batches: std.ArrayList(Batch) = .empty,
        next: usize = 0,
        all_closed: bool = true,
        preserve_focus: bool,
        original_group: u32,
        channel: ?*rpc.RpcProtocol = null,
        request_id: u32 = 0,

        const Batch = struct { group_id: u32, tabs: std.ArrayList([]const u8) = .empty };

        fn create(extensions: *Extensions, kind: editor_tabs.CloseKind, ids: []const std.json.Value, preserve_focus: bool) !rpc.HandlerReply {
            const allocator = extensions.allocator;
            const self = try allocator.create(TabCloseRequest);
            errdefer allocator.destroy(self);
            self.* = .{ .allocator = allocator, .extensions = extensions, .arena = .init(allocator), .kind = kind, .preserve_focus = preserve_focus, .original_group = extensions.editor_service.part.service.activeGroup().id };
            errdefer self.arena.deinit();
            const a = self.arena.allocator();
            for (ids) |id| {
                const group_id = switch (kind) {
                    .tabs => blk: {
                        if (id != .string) continue;
                        const located = (try extensions.findTabById(id.string)) orelse continue;
                        break :blk located.pane.group.id;
                    },
                    .groups => if (id == .integer) std.math.cast(u32, id.integer) orelse continue else continue,
                };
                const batch = blk: {
                    for (self.batches.items) |*batch| if (batch.group_id == group_id) break :blk batch;
                    try self.batches.append(a, .{ .group_id = group_id });
                    break :blk &self.batches.items[self.batches.items.len - 1];
                };
                if (kind == .tabs) {
                    for (batch.tabs.items) |existing| {
                        if (std.mem.eql(u8, existing, id.string)) break;
                    } else try batch.tabs.append(a, try a.dupe(u8, id.string));
                }
            }
            try extensions.pending_tab_closes.append(allocator, self);
            return .{ .deferred = .{ .context = self, .start = start } };
        }

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, request_id: u32) void {
            const self: *TabCloseRequest = @ptrCast(@alignCast(context));
            self.channel = channel;
            self.request_id = request_id;
            self.advance();
        }

        fn restoreFocus(self: *TabCloseRequest, extensions: *Extensions) void {
            if (!self.preserve_focus) return;
            const part = extensions.editor_service.part;
            if (part.service.getGroup(self.original_group)) |group| part.service.activateGroup(group);
        }

        fn advance(self: *TabCloseRequest) void {
            const extensions = self.extensions orelse return self.finish();
            const opening = extensions.editor_service.opening orelse {
                self.all_closed = false;
                return self.finish();
            };
            const part = extensions.editor_service.part;
            const group_actions = opening.group_actions;
            while (self.next < self.batches.items.len) {
                const batch = self.batches.items[self.next];
                self.next += 1;
                const group = part.service.getGroup(batch.group_id) orelse continue;
                const pane = part.viewForGroup(group) orelse continue;
                var tabs: std.ArrayList(*Tab) = .empty;
                const a = self.arena.allocator();
                switch (self.kind) {
                    .groups => tabs.appendSlice(a, pane.tabs.items) catch {
                        self.all_closed = false;
                        continue;
                    },
                    .tabs => for (batch.tabs.items) |id| {
                        const located = extensions.findTabById(id) catch {
                            self.all_closed = false;
                            continue;
                        } orelse continue;
                        if (located.pane == pane) tabs.append(a, located.tab) catch {
                            self.all_closed = false;
                            continue;
                        };
                    },
                }
                pane.closeEditorsWithOptions(tabs.items, group_actions.dialog_service.*, group_actions.closeContext(), .{
                    .preserve_focus = self.preserve_focus,
                    .completion = .{ .context = self, .complete = groupClosed },
                }) catch {
                    self.all_closed = false;
                    continue;
                };
                // Synchronous clean closes may already have finished and
                // destroyed this request. Dirty closes resume in groupClosed.
                return;
            }
            self.finish();
        }

        fn groupClosed(context: *anyopaque, success: bool) void {
            const self: *TabCloseRequest = @ptrCast(@alignCast(context));
            self.all_closed = self.all_closed and success;
            const extensions = self.extensions orelse return self.finish();
            if (self.kind == .groups and success) {
                const group_id = self.batches.items[self.next - 1].group_id;
                const part = extensions.editor_service.part;
                if (part.service.getGroup(group_id)) |group| {
                    if (part.viewForGroup(group)) |pane| {
                        if (group.model.count() == 0) {
                            if (extensions.editor_service.opening) |opening| part.collapseGroup(pane, opening.group_actions.transfer);
                        }
                    }
                }
            }
            self.restoreFocus(extensions);
            extensions.requestRender();
            self.advance();
        }

        fn finish(self: *TabCloseRequest) void {
            if (self.extensions) |extensions| {
                self.restoreFocus(extensions);
                if (std.mem.indexOfScalar(*TabCloseRequest, extensions.pending_tab_closes.items, self)) |index| _ = extensions.pending_tab_closes.swapRemove(index);
            }
            if (self.channel) |channel| channel.sendReply(self.request_id, .{ .json = .{ .bool = self.all_closed } });
            self.arena.deinit();
            self.allocator.destroy(self);
        }
    };

    fn documentsSynchronizeHost(context: *anyopaque, resolved: @import("../../../editor/common/services/resolverService.zig").IResolvedTextEditorModel) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const document = resolved.document orelse return error.UnableToResolveResource;
        try self.models.addTrackedDocument(document);
    }

    fn synchronizeSaveModel(context: *anyopaque, model: *TextModel) !bool {
        const self: *Extensions = @ptrCast(@alignCast(context));
        try self.syncDocumentModels();
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const key = try std_uri.resourceKey(arena.allocator(), model.uri());
        return self.models.modelForResource(key) == model;
    }

    const DocumentSaveRequest = struct {
        owner: *Extensions,
        document: *EditorDocument,
        channel: ?*rpc.RpcProtocol = null,
        id: u32 = 0,

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *DocumentSaveRequest = @ptrCast(@alignCast(context));
            self.channel = channel;
            self.id = id;
            self.document.requestSave(.{ .context = self, .complete = complete }) catch |err| complete(self, err);
        }

        fn complete(context: *anyopaque, result: anyerror!bool) void {
            const self: *DocumentSaveRequest = @ptrCast(@alignCast(context));
            const owner = self.owner;
            if (self.channel) |channel| channel.sendReply(self.id, .{ .json = .{ .bool = result catch false } });
            if (std.mem.indexOfScalar(*DocumentSaveRequest, owner.pending_document_saves.items, self)) |index| _ = owner.pending_document_saves.swapRemove(index);
            const document = self.document;
            owner.allocator.destroy(self);
            document.release();
            owner.requestRender();
        }
    };

    const WorkspaceSaveRequest = struct {
        owner: *Extensions,
        document: *EditorDocument,
        arena: std.heap.ArenaAllocator,
        uri: std.json.Value = .null,
        channel: ?*rpc.RpcProtocol = null,
        id: u32 = 0,

        fn start(context: *anyopaque, channel: *rpc.RpcProtocol, id: u32) void {
            const self: *WorkspaceSaveRequest = @ptrCast(@alignCast(context));
            self.channel = channel;
            self.id = id;
            self.document.requestSave(.{ .context = self, .complete = complete }) catch |err| complete(self, err);
        }

        fn complete(context: *anyopaque, result: anyerror!bool) void {
            const self: *WorkspaceSaveRequest = @ptrCast(@alignCast(context));
            const owner = self.owner;
            if (self.channel) |channel| {
                const saved = result catch false;
                if (saved) channel.sendReply(self.id, .{ .json = self.uri }) else channel.sendReply(self.id, .empty);
            }
            if (std.mem.indexOfScalar(*WorkspaceSaveRequest, owner.pending_workspace_saves.items, self)) |index| _ = owner.pending_workspace_saves.swapRemove(index);
            const document = self.document;
            self.arena.deinit();
            owner.allocator.destroy(self);
            document.release();
            owner.requestRender();
        }
    };

    fn documentsSaveHost(context: *anyopaque, uri: std.json.Value) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const components = try std_uri.componentsFromJson(uri, arena);
        const key = try std_uri.resourceKeyFromComponents(arena, components);
        // Upstream saves through ITextFileService for any synchronized
        // document. A mounted code-editor view is not a precondition:
        // extensions can open a document, edit it with a WorkspaceEdit and
        // call TextDocument.save() in the background.
        const document = self.models.documentForResource(key) orelse return .{ .json = .{ .bool = false } };
        const request = try self.allocator.create(DocumentSaveRequest);
        errdefer self.allocator.destroy(request);
        document.retain();
        errdefer document.release();
        request.* = .{ .owner = self, .document = document };
        try self.pending_document_saves.append(self.allocator, request);
        return .{ .deferred = .{ .context = request, .start = DocumentSaveRequest.start } };
    }

    fn visibleDocumentById(self: *Extensions, id: []const u8) ?*ActiveDocument {
        for (self.visible_editors.items) |record| {
            if (std.mem.eql(u8, record.id, id)) return record;
        }
        return null;
    }

    fn textEditorModelHost(context: *anyopaque, id: []const u8) ?*TextModel {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return if (self.visibleDocumentById(id)) |record| record.editor.model else null;
    }

    fn textEditorSetSelectionsHost(context: *anyopaque, id: []const u8, selections: []Selection) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const record = self.visibleDocumentById(id) orelse return error.UnknownEditor;
        const editor = record.editor;
        for (selections) |*selection| {
            selection.startColumn = columnFromUtf16ForModel(editor.model, selection.startLineNumber, selection.startColumn);
            selection.endColumn = columnFromUtf16ForModel(editor.model, selection.endLineNumber, selection.endColumn);
        }
        if (selections.len > 0) {
            editor.setSelections(selections) catch {};
            self.requestRender();
        }
        if (self.active == record) self.captureSelections(editor);
    }

    fn textEditorApplyEditsHost(context: *anyopaque, id: []const u8, version: u32, edits: []const EditSpec, options: @import("./mainThreadTextEditors.zig").EditOptions) anyerror!bool {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const record = self.visibleDocumentById(id) orelse return error.UnknownEditor;
        if (record.editor.model.getVersionId() != version) return false;
        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        try self.applyEditSpecs(arena_instance.allocator(), record, edits, options);
        return true;
    }

    fn textEditorShowDocumentHost(context: *anyopaque, uri: std.json.Value, options: std.json.Value) anyerror!?[]const u8 {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const path = uriPath(uri) orelse return null;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const resource = try std.Uri.parse(try std_uri.encodedResourceFromJson(arena.allocator(), uri));

        var open_options: @import("../../services/editor/common/editorService.zig").OpenOptions = .{};
        if (options == .object) {
            if (options.object.get("preserveFocus")) |v| if (v == .bool) {
                open_options.preserve_focus = v.bool;
            };
            if (options.object.get("pinned")) |v| if (v == .bool) {
                open_options.pinned = v.bool;
            };
            if (options.object.get("position")) |v| if (v == .integer) {
                if (v.integer == -2) {
                    open_options.preferred_group = .side;
                } else if (v.integer >= 0) {
                    const panes = self.editor_service.part.orderedViews(arena.allocator()) catch &.{};
                    const col: usize = @intCast(v.integer);
                    if (col < panes.len) open_options.preferred_group = .{ .specific = panes[col].group.id };
                }
            };
        }

        if (std.mem.eql(u8, resource.scheme, "file")) {
            try self.services.common.editor_opening.openPathWithOptions(path, open_options);
        } else {
            const reference = try self.services.text_model_service.acquireModelReference(resource);
            const input = try TextResourceEditorInput.initFromReference(self.allocator, reference, std.fs.path.basename(path));
            defer input.destroy();
            try self.editor_service.interface().openTextResource(input, if (open_options.preferred_group == .side) .side else .active);
        }
        if (self.editor_service.activeEditorPane()) |tab| applyShowDocumentSelection(tab.editor, options);
        self.syncActiveDocument() catch {};
        self.syncSelection() catch {};
        self.requestRender();
        return if (self.active) |active| active.id else null;
    }

    fn textEditorSetOptionsHost(context: *anyopaque, id: []const u8, options: std.json.Value) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const record = self.visibleDocumentById(id) orelse return error.UnknownEditor;
        if (options != .object) return error.InvalidArguments;
        const fields = options.object;
        const old_options = record.editor.model.getOptions();
        var model_options: @import("../../../editor/common/model.zig").TextModelUpdateOptions = .{
            .tabSize = null,
            .indentSize = null,
            .insertSpaces = null,
            .trimAutoWhitespace = null,
            .bracketColorizationOptions = null,
        };
        var auto_indent = false;
        if (fields.get("tabSize")) |value| {
            if (value == .integer and value.integer > 0) model_options.tabSize = @intCast(value.integer) else if (value == .string and std.mem.eql(u8, value.string, "auto")) auto_indent = true else return error.InvalidEditorOption;
        }
        if (fields.get("insertSpaces")) |value| {
            if (value == .bool) model_options.insertSpaces = value.bool else if (value == .string and std.mem.eql(u8, value.string, "auto")) auto_indent = true else return error.InvalidEditorOption;
        }
        const detect_tab_size: usize = model_options.tabSize orelse old_options.tabSize;
        const detect_insert_spaces: bool = model_options.insertSpaces orelse old_options.insertSpaces;
        if (fields.get("indentSize")) |value| {
            if (value == .integer and value.integer >= 0) {
                model_options.indentSize = .{ .number = @intCast(value.integer) };
            } else if (value == .string and std.mem.eql(u8, value.string, "tabSize")) {
                model_options.indentSize = .{ .tabSize = 0 };
            } else return error.InvalidEditorOption;
        }
        if (auto_indent) {
            record.editor.model.detectIndentation(detect_insert_spaces, detect_tab_size);
        } else {
            record.editor.model.updateOptions(model_options);
        }
        if (fields.get("cursorStyle")) |value| {
            if (value != .integer or value.integer < 1 or value.integer > 6) return error.InvalidEditorOption;
            record.editor.setCursorStyleOverride(record, @fromBackingInt(@intCast(@as(u32, @intCast(value.integer)))));
        }
        if (fields.get("lineNumbers")) |value| {
            if (value != .integer) return error.InvalidEditorOption;
            switch (value.integer) {
                0 => record.editor.setLineNumbersVisible(false),
                1 => record.editor.setLineNumbersVisible(true),
                else => return error.UnsupportedEditorOption,
            }
        }
        self.requestRender();
    }

    fn textEditorShowEditorHost(context: *anyopaque, id: []const u8, _: std.json.Value) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const record = self.visibleDocumentById(id) orelse return error.UnknownEditor;
        for (self.editor_service.part.group_views.items) |pane| {
            if (std.mem.indexOfScalar(*Tab, pane.tabs.items, record.tab) == null) continue;
            if (self.editor_service.part.service.getGroup(pane.group.id)) |group| self.editor_service.part.service.activateGroup(group);
            try pane.activateTab(record.tab);
            self.syncActiveDocument() catch {};
            self.requestRender();
            return;
        }
        return error.UnknownEditor;
    }

    fn textEditorHideEditorHost(context: *anyopaque, id: []const u8) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const record = self.visibleDocumentById(id) orelse return error.UnknownEditor;
        const opening = self.editor_service.opening orelse return error.Unavailable;
        const group_actions = opening.group_actions;
        for (self.editor_service.part.group_views.items) |pane| {
            if (std.mem.indexOfScalar(*Tab, pane.tabs.items, record.tab) == null) continue;
            var targets = [_]*Tab{record.tab};
            try pane.closeEditorsWithOptions(&targets, group_actions.dialog_service.*, group_actions.closeContext(), .{});
            self.syncActiveDocument() catch {};
            self.requestRender();
            return;
        }
        return error.UnknownEditor;
    }

    fn textEditorRevealHost(
        context: *anyopaque,
        id: []const u8,
        range: RevealSpec,
        reveal_type: TextEditorRevealType,
    ) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.visibleDocumentById(id)) |record| {
            const vertical_type: view_events.VerticalRevealType = switch (reveal_type) {
                .default => .Simple,
                .in_center => .Center,
                .in_center_if_outside_viewport => .CenterIfOutsideViewport,
                .at_top => .Top,
            };
            const start = std.math.clamp(range.start_line, 1, record.editor.model.getLineCount());
            const end = std.math.clamp(range.end_line, start, record.editor.model.getLineCount());
            _ = record.editor.revealRange(
                Range.init(start, 1, end, record.editor.model.getLineMaxColumn(end)),
                vertical_type,
            );
        } else return error.UnknownEditor;
        self.sendVisibleRanges() catch {};
        self.requestRender();
    }

    fn configurationDataHost(context: *anyopaque, arena: Allocator) anyerror!std.json.Value {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return self.services.configurationData(arena);
    }

    fn configurationNotifyHost(context: *anyopaque, arena: Allocator, data: std.json.Value, event: configuration.Change) anyerror!void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        var change: std.json.ObjectMap = .empty;
        var keys = std.json.Array.init(arena);
        for (event.keys) |key| try keys.append(.{ .string = key });
        try change.put(arena, "keys", .{ .array = keys });
        var overrides = std.json.Array.init(arena);
        for (event.overrides) |entry| {
            var pair = std.json.Array.init(arena);
            var changed_keys = std.json.Array.init(arena);
            for (entry.keys) |key| try changed_keys.append(.{ .string = key });
            try pair.append(.{ .string = entry.identifier });
            try pair.append(.{ .array = changed_keys });
            try overrides.append(.{ .array = pair });
        }
        try change.put(arena, "overrides", .{ .array = overrides });
        var args = [_]rpc.Arg{
            .{ .json = data },
            .{ .json = .{ .object = change } },
        };
        _ = self.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostConfiguration), "$acceptConfigurationChanged", &args, null, manager.noop_callback) catch {};
    }

    pub fn boot(self: *Extensions, runtime_dir: []const u8) !void {
        try self.host.expectControl(2, manager.startup_timeout_ms);
        try self.runBootSequence(runtime_dir, false);
    }

    /// Cooperative WorkerIo fiber version of `boot`: expects that the worker
    /// already consumed `Ready (2)` and yields through `expectControlAwait` /
    /// `requestAwait` so the TUI event loop stays responsive while the host
    /// finishes initializing.
    fn bootAsync(self: *Extensions, runtime_dir: []const u8) !void {
        try self.runBootSequence(runtime_dir, true);
    }

    fn runBootSequence(self: *Extensions, runtime_dir: []const u8, is_async: bool) !void {
        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(self.io, ".", arena);
        const workspace = try @import("mainThreadWorkspace.zig").workspaceData(arena, self.io, self.services.workspace);
        const telemetry_info = try telemetry_mod.resolveTelemetryInfo(arena, self.io, self.services.storage);
        const init_data = try manager.buildInitData(arena, .{
            .host_script = "",
            .log_level = self.services.log_level,
            .extensions = self.extension_ptrs,
            .proposal_policy = self.proposal_policy,
            .workspace_data = workspace,
            .workspace_name = "workspace",
            .user_data_dir = self.user_data_dir,
            .app_root = try std.fs.path.resolve(arena, &.{ cwd, runtime_dir }),
            .parent_pid = @intCast(manager.currentProcessId()),
            .telemetry_info = telemetry_info,
        });
        try self.host.sendInitData(init_data);
        if (is_async) {
            try self.host.expectControlAwait(self.services.window, 1, manager.startup_timeout_ms);
        } else {
            try self.host.expectControl(1, manager.startup_timeout_ms);
        }
        try self.attachActorListeners();
        if (is_async) try self.attachWindowListeners();

        const file_resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = "/dummy" } };
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostFileSystemInfo), "$acceptProviderInfos", &.{
            .{ .json = try std_uri.jsonComponents(arena, file_resource) },
            .{ .json = .{ .integer = self.services.file_service.getCapabilities(file_resource) } },
        });

        // Workspace folders may have changed while awaiting Initialized.
        const current_workspace = if (is_async)
            try @import("mainThreadWorkspace.zig").workspaceData(arena, self.io, self.services.workspace)
        else
            workspace;
        const workspace_args = [_]rpc.Arg{ .{ .json = current_workspace }, .{ .json = .{ .bool = @import("mainThreadWorkspace.zig").workspaceTrusted(self.io, self.services.workspace) } } };
        try self.bootBarrier(
            arena,
            is_async,
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostWorkspace),
            "$initializeWorkspace",
            &workspace_args,
            5_000,
            error.InitializeWorkspaceRejected,
        );

        const configuration_data = try self.services.configurationData(arena);
        var config_args = [_]rpc.Arg{.{ .json = if (configuration_data == .null) try emptyConfig(arena) else configuration_data }};
        try self.bootBarrier(
            arena,
            is_async,
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostConfiguration),
            "$initializeConfiguration",
            &config_args,
            5_000,
            error.InitializeConfigurationRejected,
        );

        if (self.configuration_actor) |*actor| try actor.bindConfiguration(self.services.common.configuration, self.services.workspace);

        // MainThreadDocumentsAndEditors publishes existing model state before
        // extension activation. Otherwise provider registration during startup
        // can reenter outline/code-action consumers before the host knows the
        // document URI. The active-editor delta and language activation follow
        // the host-start barrier below.
        try self.syncDocumentModels();

        var delta: std.json.ObjectMap = .empty;
        try delta.put(arena, "versionId", .{ .integer = 1 });
        try delta.put(arena, "toRemove", .{ .array = std.json.Array.init(arena) });
        try delta.put(arena, "toAdd", .{ .array = std.json.Array.init(arena) });
        try delta.put(arena, "addActivationEvents", .{ .object = .empty });
        try delta.put(arena, "myToRemove", .{ .array = std.json.Array.init(arena) });
        try delta.put(arena, "myToAdd", .{ .array = std.json.Array.init(arena) });
        var start_args = [_]rpc.Arg{.{ .json = .{ .object = delta } }};
        // The upstream start promise resolves only when *all* eager
        // activation completes. It is not a workbench startup barrier;
        // the host itself schedules onStartupFinished after eager activation
        // or its 10-second grace period. Providers can register while other
        // extensions are still activating, so keep the window responsive.
        if (self.terminal_actor) |*actor| try actor.attach();
        self.eager_start_request = try self.host.call(
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService),
            "$startExtensionHost",
            &start_args,
            null,
            .{ .context = self, .callback = onEagerStartComplete },
        );

        try self.syncActiveDocument();
        try self.syncTabs();
        if (self.views_extension_point) |*point| point.enableActivation();
    }

    fn bootBarrier(
        self: *Extensions,
        arena: Allocator,
        is_async: bool,
        identifier: proxyIdentifier.ProxyIdentifier,
        method: []const u8,
        args: []const rpc.Arg,
        timeout_ms: u32,
        rejected: anyerror,
    ) !void {
        if (is_async) {
            _ = self.host.requestAwait(
                self.services.window,
                arena,
                identifier,
                method,
                args,
                null,
                timeout_ms,
            ) catch |err| switch (err) {
                error.RequestFailed => return rejected,
                else => return err,
            };
        } else {
            try self.callAndWait(identifier, method, args, timeout_ms, rejected);
        }
    }

    fn onEagerStartComplete(context: *anyopaque, reply: rpc.Reply) void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        self.eager_start_request = null;
        if (reply == .err) std.log.warn("extension host eager activation rejected", .{});
    }

    /// Calls a host method and waits for its reply. A rejected reply becomes
    /// `rejected` instead of being ignored: the handshake calls are barriers on
    /// the host side, so a rejected `$initializeConfiguration` used to leave the
    /// host waiting forever while the editor carried on without an extension.
    fn callAndWait(
        self: *Extensions,
        identifier: proxyIdentifier.ProxyIdentifier,
        method: []const u8,
        args: []const rpc.Arg,
        timeout_ms: u32,
        rejected: anyerror,
    ) !void {
        var wait = WaitFlag{};
        const request = try self.host.call(identifier, method, args, null, .{ .context = &wait, .callback = WaitFlag.callback });
        errdefer if (!wait.done) self.host.rpc.cancel(request);
        const deadline = time_compat.milliTimestamp(self.services.window.io) + timeout_ms;
        // During bootstrap the native event loop has not started yet. Pump a
        // host frame batch, then dispatch one window completion. An activation
        // may asynchronously resolve a document before acknowledging start;
        // waiting on only the transport would deadlock that nested RPC.
        // Never recursively pump inside a frame callback.
        while (!wait.done) {
            _ = self.host.pump();
            const now = time_compat.milliTimestamp(self.services.window.io);
            _ = self.services.window.dispatch(now);
            if (self.host.hasEof()) return error.HostExited;
            if (now > deadline) return error.HostTimeout;
            self.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        if (wait.failed) return rejected;
    }

    // Upstream MainThreadDocumentAndEditorStateComputer and MainThreadEditorTabs
    // subscribe to editor/model/group lifecycle events. A terminal group model
    // changes before its pane is mounted, so use the mounted EditorService pane
    // for the document mirror and coalesce group-tab changes on the window.
    fn registerEditorListeners(self: *Extensions) !void {
        errdefer self.unregisterEditorListeners();
        const model_service = self.services.model_service;
        self.model_removed_listener = try model_service.on_model_removed.listen(self, onModelRemoved);
        self.model_added_listener = try documents_and_editors.observeDocuments(model_service, self.allocator, &self.models, documents_and_editors.ModelCollection.addTrackedDocument);
        self.active_editor_listener = try self.editor_service.onDidActiveEditorChange().listen(self, onActiveEditorChanged);
        self.visible_editors_listener = try self.editor_service.onDidVisibleEditorsChange().listen(self, onVisibleEditorsChanged);
        const part = self.editor_service.part;
        self.group_model_listener = try part.service.on_did_change_group_model.listen(self, onGroupModelChanged);
        self.input_resources_listener = try part.service.on_did_change_input_resources.listen(self, onInputResourcesChanged);
        self.add_group_listener = try part.on_did_add_group.listen(self, onGroupChanged);
        self.remove_group_listener = try part.on_did_remove_group.listen(self, onGroupChanged);
        self.move_group_listener = try part.on_did_move_group.listen(self, onGroupChanged);
    }
    fn onModelRemoved(model: @import("../../../editor/common/services/resolverService.zig").IResolvedTextEditorModel, self: *Extensions) !void {
        self.models.removeTrackedModel(model.textEditorModel);
    }

    fn unregisterEditorListeners(self: *Extensions) void {
        if (self.model_added_listener) |listener| listener.dispose();
        if (self.model_removed_listener) |id| self.services.model_service.on_model_removed.unlisten(id);
        self.model_added_listener = null;
        self.model_removed_listener = null;
        if (self.active_editor_listener) |id| self.editor_service.onDidActiveEditorChange().unlisten(id);
        if (self.visible_editors_listener) |id| self.editor_service.onDidVisibleEditorsChange().unlisten(id);
        const part = self.editor_service.part;
        if (self.group_model_listener) |id| part.service.on_did_change_group_model.unlisten(id);
        if (self.input_resources_listener) |id| part.service.on_did_change_input_resources.unlisten(id);
        if (self.add_group_listener) |id| part.on_did_add_group.unlisten(id);
        if (self.remove_group_listener) |id| part.on_did_remove_group.unlisten(id);
        if (self.move_group_listener) |id| part.on_did_move_group.unlisten(id);
        self.active_editor_listener = null;
        self.visible_editors_listener = null;
        self.group_model_listener = null;
        self.input_resources_listener = null;
        self.add_group_listener = null;
        self.remove_group_listener = null;
        self.move_group_listener = null;
        self.tabs_task.schedule(null);
        self.models_task.schedule(null);
        self.visible_ranges_task.schedule(null);
    }
    fn onActiveEditorChanged(_: ?*EditorInput, self: *Extensions) !void {
        self.syncActiveDocument() catch {};
        if (self.editor_tabs_actor) |*actor| actor.activateGroup(self.editor_service.part.service.activeGroup().id) catch self.tabs_task.post();
    }
    fn onVisibleEditorsChanged(_: void, self: *Extensions) !void {
        self.syncActiveDocument() catch {};
        self.models_task.post();
    }
    fn onGroupChanged(_: *GroupPane, self: *Extensions) !void {
        self.syncActiveDocument() catch {};
        self.models_task.post();
        self.tabs_task.post();
    }
    fn onGroupModelChanged(change: EditorsChangeEvent, self: *Extensions) !void {
        switch (change.event) {
            .EDITOR_OPEN, .EDITOR_CLOSE => self.models_task.post(),
            else => {},
        }
        // The event carries an owned-model input even before its native pane
        // mounts; send the actual tab operation now instead of rescanning the
        // mounted tab list at the next frame.
        if (self.tabs_task.at != null) return;
        self.patchTabModel(change) catch self.tabs_task.post();
    }

    fn patchTabModel(self: *Extensions, change: EditorsChangeEvent) !void {
        const actor = if (self.editor_tabs_actor) |*actor| actor else return;
        const group = self.editor_service.part.service.getGroup(change.group_id) orelse return error.UnknownTabGroup;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const a = scratch.allocator();
        switch (change.event) {
            .EDITOR_OPEN => |event| try actor.open(group.id, event.editor_index, try tabSpec(a, group, event.editor)),
            .EDITOR_CLOSE => |event| try actor.close(group.id, event.editor_index),
            .EDITOR_MOVE => |event| try actor.move(group.id, event.old_editor_index, event.editor_index, try tabId(a, group.id, event.editor)),
            .EDITOR_ACTIVE, .EDITOR_DIRTY, .EDITOR_LABEL, .EDITOR_PIN, .EDITOR_STICKY => |event| try actor.update(group.id, try tabSpec(a, group, event.editor)),
            .GROUP_ACTIVE => if (group == self.editor_service.part.service.activeGroup()) try actor.activateGroup(group.id),
            else => {},
        }
    }

    fn onInputResourcesChanged(input: *EditorInput, self: *Extensions) !void {
        if (self.tabs_task.at != null) return;
        const actor = if (self.editor_tabs_actor) |*actor| actor else return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        for (self.editor_service.part.group_views.items) |pane| {
            const index = pane.group.model.indexOf(.{ .input = input }) orelse continue;
            if (pane.group.model.getEditorByIndex(index) != input) continue;
            actor.update(pane.group.id, try tabSpec(scratch.allocator(), pane.group, input)) catch self.tabs_task.post();
        }
    }

    fn updateTabs(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Extensions = @ptrCast(@alignCast(context));
        self.syncTabs() catch {};
        return true;
    }
    fn updateVisibleRanges(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Extensions = @ptrCast(@alignCast(context));
        self.sendVisibleRanges() catch {};
        return true;
    }
    fn onVisibleTabWillDispose(_: void, record: *ActiveDocument) !void {
        // Do not wait for the next host pump: the editor and its listeners
        // are still alive at this point in the pane's disposal lifecycle.
        try record.owner.removeVisibleDocument(record);
    }
    fn onVisibleEditorWillDispose(_: void, record: *ActiveDocument) !void {
        // A virtualized item can unmount while its input and text documents
        // remain open. Detach from the old code editor before it is released.
        try record.owner.removeVisibleDocument(record);
    }
    fn onVisibleEditorWillChangeModel(_: @import("../../../editor/common/editorCommon.zig").IModelChangedEvent, record: *ActiveDocument) !void {
        // Dispose subscriptions to the outgoing model before the reusable
        // code editor's ViewModel and model reference are detached.
        const owner = record.owner;
        try owner.removeVisibleDocument(record);
        owner.models_task.post();
    }
    fn onVisibleSelectionChanged(_: @import("../../../editor/common/cursorEvents.zig").ICursorSelectionChangedEvent, record: *ActiveDocument) !void {
        // The extension host already knows non-active selections it set by
        // id. TUI-originated selection changes only belong to the active
        // editor, matching MainThreadTextEditor's own selection mirror.
        if (record != record.owner.active) return;
        try record.owner.syncSelectionFrom(record.owner.selectionSource());
    }
    fn onVisibleLanguageChanged(event: ModelLanguageChangedEvent, record: *ActiveDocument) !void {
        const language = try record.owner.allocator.dupe(u8, event.newLanguage);
        record.owner.allocator.free(record.language_id);
        record.language_id = language;
        record.owner.activation_tracker.activateLanguage(record.owner.host, event.newLanguage);
    }

    fn requestRender(self: *Extensions) void {
        self.needs_render = true;
        self.rpc_task.post();
    }

    const restart_command = "workbench.action.restartExtensionHost";

    fn runRestartCommand(context: *anyopaque, _: i64, _: bool) bool {
        const commands: *@import("../../browser/commands.zig").CommandRegistry = @ptrCast(@alignCast(context));
        commands.execute(restart_command) catch |err| {
            std.log.warn("Restart Extension Host failed: {s}", .{@errorName(err)});
        };
        return true;
    }

    fn scheduleResponsiveCheck(context: *anyopaque) void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.disposing or self.responsive_task.detached) return;
        const now = time_compat.milliTimestamp(self.services.window.io);
        self.responsive_task.schedule(now + 1000);
    }

    fn dispatchResponsiveCheck(context: *anyopaque, now: i64, _: bool) bool {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.disposing) return false;
        if (self.host.rpc.checkUnresponsive(now)) {
            self.responsive_task.schedule(now + 1000);
        }
        return false;
    }

    fn onResponsiveStateChanged(_: *anyopaque, state: rpc.ResponsiveState) void {
        switch (state) {
            .unresponsive => std.log.warn("Extension host became unresponsive", .{}),
            .responsive => std.log.info("Extension host became responsive again", .{}),
        }
    }

    fn dispatchRpc(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Extensions = @ptrCast(@alignCast(context));
        return self.pump();
    }

    /// Drains incoming extension messages. Returns true when the TUI should
    /// repaint: processing a frame may update editor model state or retained
    /// view state even when no DOM node changed yet.
    pub fn pump(self: *Extensions) bool {
        if (self.rpc_task.detached) return false;
        // Keep a single consumer in wire order. A nested request from an
        // actor still needs incoming messages to resolve its reply.
        if (self.active_pumps != 0 and !self.host.isAwaitingReply()) {
            self.pump_requested = true;
            // Direct callers drive the transport without a surrounding
            // window turn. Let its suspended actor resume on the owner.
            if (self.services.window.scheduler) |scheduler| {
                if (!@import("ui").WorkerIo.inFiber(scheduler.io())) _ = scheduler.dispatch();
            }
            return false;
        }
        self.active_pumps += 1;
        self.pump_idle.reset();
        defer {
            self.active_pumps -= 1;
            if (self.active_pumps == 0) {
                if (self.pump_requested) self.rpc_task.post();
                self.pump_requested = false;
                self.pump_idle.set(self.services.window.io);
            }
        }
        const processed = self.host.pump();
        if (self.host.hasEof()) {
            self.cancelDescriptionDelta(true);
            if (!self.disposing and !self.host.stopped and !self.unexpected_exit_notified) {
                self.unexpected_exit_notified = true;
                if (self.on_unexpected_exit) |hook| hook.callback(hook.context);
            }
        }
        if (self.diagnostics_actor) |actor| actor.flush() catch {};
        if (self.accounts.changed) {
            self.accounts.changed = false;
            self.needs_render = true;
        }
        const result = self.needs_render or processed;
        self.needs_render = false;
        return result;
    }

    fn notifyModelMirror(context: *anyopaque, actor: documents_and_editors.ModelCollection.Actor, method: []const u8, args: []const rpc.Arg) !void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const identifier = switch (actor) {
            .documents => protocol.ExtHostContext.ExtHostDocuments,
            .documents_and_editors => protocol.ExtHostContext.ExtHostDocumentsAndEditors,
        };
        try self.host.notify(ext_host_proxy.identifierFromEnum(identifier), method, args);
    }

    fn updateModels(context: *anyopaque, _: i64, _: bool) bool {
        const self: *Extensions = @ptrCast(@alignCast(context));
        // `syncActiveDocument` already calls `syncDocumentModels` first.
        self.syncActiveDocument() catch {};
        return true;
    }

    fn activeCodeEditorForTab(tab: *Tab) ?*Editor {
        if (tab.isImage() or tab.terminalInstance() != null) return null;
        const editor = if (tab.diff) |diff| diff.widget.focusedEditor() else if (tab.multi_diff) |multi| blk: {
            const control = multi.widget.activeControl() orelse return null;
            break :blk control.focusedEditor();
        } else tab.editor;
        return if (editor.hasModel() and editor.model.shouldSynchronizeModel()) editor else null;
    }

    fn syncDocumentModels(self: *Extensions) !void {
        var documents: std.ArrayList(*EditorDocument) = .empty;
        defer documents.deinit(self.allocator);
        if (self.editor_service.activeEditorPane()) |tab| {
            if (activeCodeEditorForTab(tab)) |editor| try documents.append(self.allocator, editor.document);
        }
        for (self.editor_service.part.group_views.items) |pane| {
            for (pane.tabs.items) |tab| {
                if (tab.isImage() or tab.terminalInstance() != null) continue;
                if (tab.multi_diff) |multi| {
                    for (0..multi.vtable.count(multi.context)) |entry_index| {
                        const entry = multi.vtable.entry(multi.context, entry_index);
                        for ([_]?@import("../../../editor/browser/widget/multiDiffEditor/model.zig").DiffItemSource{ entry.item.original, entry.item.modified }) |source| {
                            if (source) |side| if (side.textModel) |document| try documents.append(self.allocator, document);
                        }
                    }
                } else if (tab.diff) |diff| {
                    try documents.appendSlice(self.allocator, &.{ diff.widget.original_editor.document, diff.widget.modified_editor.document });
                } else try documents.append(self.allocator, tab.editor.document);
            }
        }
        try self.models.synchronizeDocuments(documents.items);
    }

    fn appendVisibleEditor(self: *Extensions, visible: *std.ArrayList(VisibleEditor), tab: *Tab, editor: *Editor, position: usize) !void {
        if (!editor.hasModel() or !editor.model.shouldSynchronizeModel()) return;
        for (visible.items) |candidate| if (candidate.editor == editor) return;
        try visible.append(self.allocator, .{ .tab = tab, .editor = editor, .position = position });
    }

    fn appendVisibleTab(self: *Extensions, visible: *std.ArrayList(VisibleEditor), tab: *Tab, position: usize) !void {
        if (tab.isImage() or tab.terminalInstance() != null) return;
        if (tab.diff) |diff| {
            // Both sides of a diff are independent code editors upstream and
            // have always been separately addressable from extensions.
            try self.appendVisibleEditor(visible, tab, diff.widget.original_editor, position);
            try self.appendVisibleEditor(visible, tab, diff.widget.modified_editor, position);
            return;
        }
        if (tab.multi_diff) |multi| {
            const control = multi.widget.activeControl() orelse return;
            try self.appendVisibleEditor(visible, tab, control.focusedEditor(), position);
            return;
        }
        try self.appendVisibleEditor(visible, tab, tab.editor, position);
    }

    fn detachVisibleDocument(self: *Extensions, record: *ActiveDocument) void {
        _ = self;
        if (record.dispose_listener) |id| record.tab.unlistenWillDispose(id);
        if (record.editor_dispose_listener) |id| record.editor.on_will_dispose.unlisten(id);
        if (record.editor_model_listener) |id| record.editor.on_will_change_model.unlisten(id);
        if (record.selection_listener) |id| record.editor.on_did_change_cursor_selection.unlisten(id);
        if (record.language_listener) |id| record.editor.model.removeDidChangeLanguageListener(id);
        record.dispose_listener = null;
        record.editor_dispose_listener = null;
        record.editor_model_listener = null;
        record.selection_listener = null;
        record.language_listener = null;
    }

    fn destroyVisibleDocument(self: *Extensions, record: *ActiveDocument) void {
        self.detachVisibleDocument(record);
        self.allocator.free(record.id);
        self.allocator.free(record.uri);
        self.allocator.free(record.language_id);
        self.allocator.destroy(record);
    }

    fn createVisibleDocument(self: *Extensions, tab: *Tab, editor: *Editor) !*ActiveDocument {
        const record = try self.allocator.create(ActiveDocument);
        errdefer self.allocator.destroy(record);
        const id = try std.fmt.allocPrint(self.allocator, "{d}", .{self.next_editor_id});
        errdefer self.allocator.free(id);
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const uri = try self.allocator.dupe(u8, try std_uri.fsPath(editor.model.uri(), scratch.allocator()));
        errdefer self.allocator.free(uri);
        const language = try self.allocator.dupe(u8, editor.languageId());
        errdefer self.allocator.free(language);

        record.* = .{ .owner = self, .tab = tab, .editor = editor, .uri = uri, .id = id, .language_id = language };
        errdefer self.detachVisibleDocument(record);
        record.dispose_listener = try tab.listenWillDispose(record, onVisibleTabWillDispose);
        record.editor_dispose_listener = try editor.on_will_dispose.listen(record, onVisibleEditorWillDispose);
        record.editor_model_listener = try editor.on_will_change_model.listen(record, onVisibleEditorWillChangeModel);
        record.selection_listener = try editor.on_did_change_cursor_selection.listen(record, onVisibleSelectionChanged);
        record.language_listener = try editor.model.listenDidChangeLanguage(record, onVisibleLanguageChanged);
        self.next_editor_id += 1;
        return record;
    }

    fn removeVisibleDocument(self: *Extensions, record: *ActiveDocument) !void {
        const index = std.mem.indexOfScalar(*ActiveDocument, self.visible_editors.items, record) orelse return;
        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        const removed = [_][]const u8{try arena.dupe(u8, record.id)};
        const was_active = self.active == record;
        if (was_active) {
            self.active = null;
            self.setScrollListener(null);
        }
        _ = self.visible_editors.orderedRemove(index);
        self.destroyVisibleDocument(record);
        const delta = try documents_and_editors.editorStateDelta(arena, &.{}, &removed, was_active, null);
        _ = self.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostDocumentsAndEditors), "$acceptDocumentsAndEditorsDelta", &.{.{ .json = delta }}, null, manager.noop_callback) catch {};
        self.visible_ranges_task.schedule(null);
        self.requestRender();
    }

    fn clearVisibleDocuments(self: *Extensions) void {
        self.active = null;
        for (self.visible_editors.items) |record| self.destroyVisibleDocument(record);
        self.visible_editors.clearRetainingCapacity();
        self.visible_editors.deinit(self.allocator);
        self.setScrollListener(null);
    }

    fn syncActiveDocument(self: *Extensions) !void {
        try self.syncDocumentModels();

        var visible: std.ArrayList(VisibleEditor) = .empty;
        defer visible.deinit(self.allocator);
        for (self.editor_service.part.group_views.items, 0..) |pane, position| {
            if (pane.panes.activePane()) |tab| try self.appendVisibleTab(&visible, tab, position);
        }

        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        var added: std.ArrayList(std.json.Value) = .empty;
        defer added.deinit(self.allocator);
        var removed: std.ArrayList([]const u8) = .empty;
        defer removed.deinit(arena);
        var active_changed = false;

        var index: usize = 0;
        while (index < self.visible_editors.items.len) {
            const record = self.visible_editors.items[index];
            var keep = false;
            for (visible.items) |candidate| {
                if (candidate.editor == record.editor) {
                    keep = true;
                    break;
                }
            }
            if (keep) {
                index += 1;
                continue;
            }
            try removed.append(arena, try arena.dupe(u8, record.id));
            if (self.active == record) {
                active_changed = true;
                self.active = null;
            }
            _ = self.visible_editors.orderedRemove(index);
            self.destroyVisibleDocument(record);
        }

        for (visible.items) |candidate| {
            var exists = false;
            for (self.visible_editors.items) |record| {
                if (record.editor == candidate.editor) {
                    exists = true;
                    break;
                }
            }
            if (exists) continue;
            const record = self.createVisibleDocument(candidate.tab, candidate.editor) catch |err| return err;
            self.visible_editors.append(self.allocator, record) catch |err| {
                self.destroyVisibleDocument(record);
                return err;
            };
            const selections = candidate.editor.getSelections() catch |err| return err;
            defer candidate.editor.allocator.free(selections);
            const data = try documents_and_editors.editorAddData(arena, record.id, candidate.editor.model, .{
                .tab_size = candidate.editor.cursor_config.tabSize,
                .indent_size = candidate.editor.cursor_config.indentSize,
                .insert_spaces = candidate.editor.cursor_config.insertSpaces,
            }, selections, currentVisibleRange(candidate.editor), candidate.position);
            try added.append(self.allocator, data);
        }

        var next_active: ?*ActiveDocument = null;
        if (self.editor_service.activeEditorPane()) |tab| {
            if (activeCodeEditorForTab(tab)) |editor| {
                for (self.visible_editors.items) |record| {
                    if (record.editor == editor) {
                        next_active = record;
                        break;
                    }
                }
            }
        }
        if (self.active != next_active) {
            active_changed = true;
            self.active = next_active;
        }
        if (active_changed) {
            self.setScrollListener(if (next_active) |record| record.editor else null);
            if (next_active) |record| self.captureSelections(record.editor);
            if (next_active) |record| self.activation_tracker.activateLanguage(self.host, record.editor.languageId());
        }

        if (added.items.len > 0 or removed.items.len > 0 or active_changed) {
            const delta = try documents_and_editors.editorStateDelta(
                arena,
                added.items,
                removed.items,
                active_changed,
                if (next_active) |record| record.id else null,
            );
            try notifyModelMirror(self, .documents_and_editors, "$acceptDocumentsAndEditorsDelta", &.{.{ .json = delta }});
        }
        if (added.items.len > 0 or removed.items.len > 0 or active_changed) {
            self.visible_ranges_task.schedule(null);
            self.requestRender();
        }
    }

    fn textInputUri(input: *EditorInput) ?std.Uri {
        if (std.mem.eql(u8, input.type_id, FileEditorInput.TYPE_ID)) {
            const file: *FileEditorInput = @ptrCast(@alignCast(input.impl orelse return null));
            return file.document.model.uri();
        }
        if (std.mem.eql(u8, input.type_id, TextResourceEditorInput.ID)) {
            const resource: *TextResourceEditorInput = @ptrCast(@alignCast(input.impl orelse return null));
            return resource.resolve().model.uri();
        }
        return null;
    }

    /// Mirrors upstream EditorResourceAccessor.getCanonicalUri with BOTH for
    /// composite diffs. The group ID distinguishes identical inputs in
    /// different groups, and virtual resource queries are never dropped.
    pub fn tabId(arena: Allocator, group_id: u32, input: *EditorInput) ![]const u8 {
        const resource = if (diff_input_mod.is(input)) |diff| try std.fmt.allocPrint(arena, "{s}-{s}", .{
            if (textInputUri(diff.modified)) |uri| try std_uri.encodedResource(arena, uri) else "undefined",
            if (textInputUri(diff.original)) |uri| try std_uri.encodedResource(arena, uri) else "undefined",
        }) else if (textInputUri(input)) |uri| try std_uri.encodedResource(arena, uri) else input.resource orelse "undefined-undefined";
        return std.fmt.allocPrint(arena, "{d}~{s}-{s}-{s} ", .{ group_id, input.editor_id orelse "undefined", input.type_id, resource });
    }

    fn tabInput(arena: Allocator, input: *EditorInput) !editor_tabs.TabInputSpec {
        if (diff_input_mod.is(input)) |diff| return .{ .text_diff = .{
            .original = textInputUri(diff.original) orelse return .unknown,
            .modified = textInputUri(diff.modified) orelse return .unknown,
        } };
        if (MultiDiffEditorInput.is(input)) |multi| {
            var pairs: std.ArrayList(editor_tabs.TextDiffSpec) = .empty;
            // Input declarations, not resolved/visible/sorted view models.
            for (multi.resources() orelse &.{}) |resource| {
                const original = resource.originalUri orelse continue;
                const modified = resource.modifiedUri orelse continue;
                try pairs.append(arena, .{ .original = original, .modified = modified });
            }
            return .{ .multi_diff = pairs.items };
        }
        if (textInputUri(input)) |uri| return .{ .text = uri };
        if (std.mem.eql(u8, input.type_id, @import("../../contrib/terminal/browser/terminalEditorInput.zig").TerminalEditorInput.ID)) return .terminal;
        if (std.mem.eql(u8, input.type_id, @import("../../contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInput.ID)) return .{ .custom = .{ .uri = .{ .scheme = "file", .path = .{ .raw = input.resource orelse return .unknown } }, .view_type = input.editor_id orelse "" } };
        if (std.mem.eql(u8, input.type_id, "workbench.editors.webviewInput")) return .{ .webview = input.editor_id orelse "" };
        return .unknown;
    }

    fn tabSpec(arena: Allocator, group: *EditorGroup, input: *EditorInput) !editor_tabs.TabSpec {
        return .{
            .id = try tabId(arena, group.id, input),
            .label = input.getName(),
            .editor_id = input.editor_id,
            .input = try tabInput(arena, input),
            .is_active = group.model.activeEditor() == input,
            .is_dirty = input.isDirty(),
            .is_pinned = group.model.isSticky(.{ .editor = input }),
            .is_preview = !group.model.isPinned(.{ .editor = input }),
        };
    }

    fn syncTabs(self: *Extensions) !void {
        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        const part = self.editor_service.part;
        const panes = try part.orderedViews(arena);
        var specs: std.ArrayList(editor_tabs.GroupSpec) = .empty;
        for (panes, 0..) |pane, column| {
            const inputs = try pane.group.model.getEditors(arena, .SEQUENTIAL, false);
            var tabs: std.ArrayList(editor_tabs.TabSpec) = .empty;
            for (inputs) |input| try tabs.append(arena, try tabSpec(arena, pane.group, input));
            try specs.append(arena, .{ .id = pane.group.id, .view_column = column, .is_active = part.activeView() == pane, .tabs = tabs.items });
        }
        if (self.editor_tabs_actor) |*actor| try actor.sync(arena, specs.items);
    }

    fn executeCommand(self: *Extensions, command: []const u8, command_args: []const std.json.Value) void {
        self.host.executeContributedCommand(command, command_args) catch {};
    }

    fn onWorkspaceChanged(_: @import("../../services/workspaces/common/workspaceContextService.zig").WorkspaceFoldersChangeEvent, self: *Extensions) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const data = try @import("mainThreadWorkspace.zig").workspaceData(arena.allocator(), self.io, self.services.workspace);
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostWorkspace), "$acceptWorkspaceData", &.{.{ .json = data }});
    }

    fn invokeClipboard(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.clipboard_actor) |*actor| return actor.invoke(method, args, arena);
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadClipboard.nid, method, arena);
    }

    fn invokeMessages(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        if (!std.mem.eql(u8, method, "$showMessage")) return ext_host_proxy.unsupportedActorReply(protocol.MainThreadMessageService.nid, method, arena);
        const self: *Extensions = @ptrCast(@alignCast(context));
        self.requestRender();
        return self.message_service.showMessage(args);
    }

    fn invokeWorkspace(context: *anyopaque, method: []const u8, args: []const rpc.Arg, token: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, method, "$save")) {
            if (args.len == 0 or args[0] != .json) return error.InvalidArguments;
            const uri = args[0].json;
            const options = if (args.len > 1 and args[1] == .json) args[1].json else null;
            if (options) |value| if (value == .object) {
                if (value.object.get("saveAs")) |save_as| if (save_as == .bool and save_as.bool) {
                    return ext_host_proxy.unsupportedActorReply(protocol.MainThreadWorkspace.nid, method, arena);
                };
            };
            const components = try std_uri.componentsFromJson(uri, arena);
            const key = try std_uri.resourceKeyFromComponents(arena, components);
            const document = self.models.documentForResource(key) orelse return .empty;
            const request = try self.allocator.create(WorkspaceSaveRequest);
            errdefer self.allocator.destroy(request);
            request.* = .{ .owner = self, .document = document, .arena = .init(self.allocator) };
            errdefer request.arena.deinit();
            document.retain();
            errdefer document.release();
            request.uri = try rpc.cloneJsonValue(request.arena.allocator(), uri);
            try self.pending_workspace_saves.append(self.allocator, request);
            return .{ .deferred = .{ .context = request, .start = WorkspaceSaveRequest.start } };
        }
        if (std.mem.eql(u8, method, "$saveAll")) return self.workspace_save_all.?.invoke(args);
        if (std.mem.eql(u8, method, "$checkExists")) {
            return self.workspace_queries.?.invokeCheckExists(args, token, arena);
        }
        if (std.mem.eql(u8, method, "$startFileSearch")) {
            var roots: std.ArrayList([]const u8) = .empty;
            for (self.services.workspace.workspaceFolders()) |folder| try roots.append(arena, folder.resource);
            return self.workspace_queries.?.invokeFindFiles(roots.items, args, token, arena);
        }
        if (try @import("mainThreadWorkspace.zig").trustRequest(&self.trust_requests, arena, method, args)) |reply| return reply;
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadWorkspace.nid, method, arena);
    }

    fn invokeToolInventory(_: *anyopaque, method: []const u8, _: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        // Minecode exposes no language model tools. An empty inventory is
        // accurate, but an invocation or registration is not implemented.
        if (std.mem.eql(u8, method, "$getTools")) return .{ .json = .{ .array = std.json.Array.init(arena) } };
        return ext_host_proxy.unsupportedActorReply(protocol.MainThreadLanguageModelTools.nid, method, arena);
    }

    /// Mirrors the selection/scroll result of a command. Content changes are
    /// handled once, by the model's document mirror.
    fn syncAfterEditorCommand(self: *Extensions, _: Allocator, _: *Editor) !void {
        try self.syncSelection();
        self.sendVisibleRanges() catch {};
        self.requestRender();
    }

    fn applyEditSpecs(self: *Extensions, arena: Allocator, record: *ActiveDocument, edits: []const EditSpec, options: @import("./mainThreadTextEditors.zig").EditOptions) !void {
        const editor = record.editor;
        var text_edits: std.ArrayList(TextEdit) = .empty;
        defer {
            for (text_edits.items) |edit| self.allocator.free(edit.text);
            text_edits.deinit(self.allocator);
        }
        for (edits) |edit| {
            if (edit.text.len == 0 and edit.start_line == edit.end_line and edit.start_column == edit.end_column) continue;
            const range = Range.init(
                edit.start_line,
                columnFromUtf16ForModel(editor.model, edit.start_line, edit.start_column),
                edit.end_line,
                columnFromUtf16ForModel(editor.model, edit.end_line, edit.end_column),
            );
            const copied = try self.allocator.dupe(u8, edit.text);
            errdefer self.allocator.free(copied);
            try text_edits.append(self.allocator, .{ .range = range, .text = copied });
        }
        if (text_edits.items.len == 0 and options.set_end_of_line == null) return;
        if (options.set_end_of_line) |eol| try editor.model.pushEOL(eol);
        try editor.applyTextEditsWithUndoOptions(text_edits.items, options.undo_stop_before, options.undo_stop_after);
        try self.sendSelectionFor(arena, record, .command);
        self.requestRender();
    }

    fn sendSelection(self: *Extensions, arena: Allocator, source: SelectionSource) !void {
        const active = self.active orelse return;
        try self.sendSelectionFor(arena, active, source);
    }

    fn sendSelectionFor(self: *Extensions, arena: Allocator, record: *ActiveDocument, source: SelectionSource) !void {
        const selections = try record.editor.getSelections();
        defer record.editor.allocator.free(selections);
        const value = try documents_and_editors.editorPropertiesChanged(
            arena,
            record.id,
            record.editor.model,
            selections,
            source.wireName(),
            currentVisibleRange(record.editor),
        );
        if (value != .array or value.array.items.len < 2) return;
        var args = [_]rpc.Arg{
            .{ .json = value.array.items[0] },
            .{ .json = value.array.items[1] },
        };
        _ = self.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostEditors), "$acceptEditorPropertiesChanged", &args, null, manager.noop_callback) catch {};
        self.visible_ranges_task.schedule(null);
        if (record == self.active) self.captureSelections(record.editor);
    }

    fn onEditorScroll(context: *anyopaque) void {
        const self: *Extensions = @ptrCast(@alignCast(context));
        self.visible_ranges_task.post();
        self.requestRender();
    }

    fn setScrollListener(self: *Extensions, editor: ?*Editor) void {
        if (self.scroll_listener_editor == editor) return;
        if (self.scroll_listener_editor) |old| {
            old.removeScrollListener(.{ .context = self, .callback = onEditorScroll });
        }
        self.scroll_listener_editor = null;
        if (editor) |value| {
            value.addScrollListener(.{ .context = self, .callback = onEditorScroll });
            self.scroll_listener_editor = value;
        }
    }

    fn sendVisibleRanges(self: *Extensions) !void {
        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        for (self.visible_editors.items) |record| {
            const range = currentVisibleRange(record.editor) orelse continue;
            if (Range.equalsRange(record.last_visible_range, range)) continue;
            record.last_visible_range = range;
            const value = try documents_and_editors.editorVisibleRangesChanged(arena, record.id, record.editor.model, range);
            if (value != .array or value.array.items.len < 2) continue;
            var args = [_]rpc.Arg{
                .{ .json = value.array.items[0] },
                .{ .json = value.array.items[1] },
            };
            _ = self.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostEditors), "$acceptEditorPropertiesChanged", &args, null, manager.noop_callback) catch {};
        }
        self.visible_ranges_task.schedule(null);
    }

    /// Records the selections the extension host now has, without a round
    /// trip. Called after the host applies a selection and after every delta
    /// this side sends, so only real user changes are reported.
    fn captureSelections(self: *Extensions, editor: *Editor) void {
        const selections = editor.getSelections() catch return;
        defer editor.allocator.free(selections);
        self.last_selections.clearRetainingCapacity();
        self.last_selections.appendSlice(self.allocator, selections) catch {};
    }

    fn sameSelections(a: []const Selection, b: []const Selection) bool {
        if (a.len != b.len) return false;
        for (a, b) |left, right| {
            if (!Selection.equalsSelection(&left, &right)) return false;
        }
        return true;
    }

    /// Reports a caret or selection change the TUI applied itself (mouse
    /// press/drag, arrow key, find, tab switch) to the extension host,
    /// mirroring `MainThreadTextEditor`'s properties-changed delta. Without it
    /// Keep the extension host's selection mirror in step with a caret move
    /// the TUI made itself.
    fn syncSelection(self: *Extensions) !void {
        try self.syncSelectionFrom(self.selectionSource());
    }
    fn syncSelectionFrom(self: *Extensions, source: SelectionSource) !void {
        const active = self.active orelse return;
        const selections = try active.editor.getSelections();
        defer active.editor.allocator.free(selections);
        if (sameSelections(self.last_selections.items, selections)) return;
        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        try self.sendSelection(arena_instance.allocator(), source);
    }
};

/// Maps command ids issued by Node extensions to the workbench LSP
/// actions. Returns true when the command was recognized, even when the
/// action produced no result.
pub fn runLspCommand(services: Services, command: []const u8) bool {
    const id = if (std.mem.eql(u8, command, "editor.action.goToDeclaration"))
        go_to_commands.definition.id
    else if (std.mem.eql(u8, command, "editor.action.findReferences"))
        go_to_commands.peek_references.id
    else
        command;
    if (go_to_commands.find(id) == null and
        !std.mem.eql(u8, id, "editor.action.showHover") and
        !std.mem.eql(u8, id, "outline.focus") and
        !std.mem.eql(u8, id, "workbench.action.gotoSymbol")) return false;
    const action = services.common.commands.get(id) orelse return false;
    action.execute() catch return false;
    return true;
}

fn currentVisibleRange(editor: *Editor) ?Range {
    if (editor.viewLineCount() == 0) return null;
    const top = editor.topViewLine();
    const bottom = @min(top + editor.textHeight() -| 1, editor.viewLineCount());
    const line_count = editor.model.getLineCount();
    // The view model can lag the model for one event: deleting the last line
    // leaves a view line that still maps to the deleted model line. Upstream
    // reads the visible range from the view model after that update has
    // settled; clamp to the model here so a selection push cannot query a
    // line that no longer exists.
    const start_line = @min(@max(editor.modelLineNumber(top), 1), line_count);
    const end_line = @min(@max(editor.modelLineNumber(bottom), start_line), line_count);
    return Range.init(start_line, 1, end_line, editor.model.getLineMaxColumn(end_line));
}

fn activateTaskType(context: *anyopaque, arena: Allocator, event: []const u8) !void {
    const self: *Extensions = @ptrCast(@alignCast(context));
    try self.host.rememberActivationEvent(event);
    _ = try self.host.requestAwait(self.services.window, arena, ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService), "$activateByEvent", &.{ .{ .json = .{ .string = event } }, .{ .json = .{ .integer = 0 } } }, null, 5000);
}

fn createContributedTerminalProfile(context: *anyopaque, arena: Allocator, id: []const u8) !void {
    const self: *Extensions = @ptrCast(@alignCast(context));
    var options: std.json.ObjectMap = .empty;
    try options.put(arena, "location", .{ .integer = 1 });
    const args: []const rpc.Arg = &.{ .{ .json = .{ .string = id } }, .{ .json = .{ .object = options } } };
    _ = try self.host.requestAwait(self.services.window, arena, ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostTerminalService), "$createContributedProfileTerminal", args, null, 10_000);
    if (self.terminal_actor) |*actor| if (actor.service.active()) |instance| try Extensions.terminalShow(context, instance.id, false);
}

fn runTaskInTerminal(context: *anyopaque, arena: Allocator, task: std.json.Value) !?*@import("../../contrib/terminal/browser/terminalInstance.zig").TerminalInstance {
    const self: *Extensions = @ptrCast(@alignCast(context));
    const system = @import("../../contrib/tasks/browser/terminalTaskSystem.zig");
    const task_types = @import("../../contrib/tasks/common/tasks.zig");
    const terminal = try self.services.common.terminal_controller.ensureService();
    const shell = if (terminal.profiles.defaultProfile()) |profile| profile.path else if (@import("builtin").os.tag == .windows) "C:\\Windows\\System32\\cmd.exe" else "/bin/sh";
    const execution = task_types.field(task, "execution");
    const launch: @import("../../contrib/terminal/browser/terminalService.zig").LaunchConfig = if (task_types.string(execution, "customExecution") != null) .{
        .name = task_types.string(task, "name"),
        .extension_pty = if (self.terminal_actor) |*actor| actor.extensionPtyHost() else return error.ExtensionHostUnavailable,
    } else try system.launchConfig(arena, task, shell);
    const instance = try terminal.createExtensionTerminal(launch);
    const presentation = task_types.field(task, "presentationOptions");
    const reveal = task_types.field(presentation, "reveal");
    const focus = task_types.field(presentation, "focus");
    if (reveal != .integer or reveal.integer == 1) try Extensions.terminalShow(context, instance.id, focus != .bool or !focus.bool);
    Extensions.requestTerminalFrame(context);
    return instance;
}

fn findInFiles(views: @import("../../services/views/common/viewsService.zig").IViewsService) !void {
    const search = @import("../../contrib/search/browser/searchActionsBase.zig");
    if (try search.openSearchView(views, true)) |view| try search.findInFiles(view);
}

fn executeInlineCompletionCommand(context: *anyopaque, command: []const u8, args: []const std.json.Value, arena: Allocator) anyerror!?std.json.Value {
    var command_args = std.json.Value{ .array = std.json.Array.init(arena) };
    try command_args.array.appendSlice(args);
    return executeHostCommand(context, command, command_args, arena);
}

fn executeHostCommand(context: *anyopaque, command: []const u8, command_args: std.json.Value, arena: Allocator) anyerror!?std.json.Value {
    const self: *Extensions = @ptrCast(@alignCast(context));
    const args: []const std.json.Value = if (command_args == .array) command_args.array.items else &.{};
    if (std.mem.eql(u8, command, "workbench.action.browser.open") or std.mem.eql(u8, command, "simpleBrowser.show")) {
        try self.services.simple_browser.show(if (args.len > 0 and args[0] == .string) args[0].string else null);
        self.requestRender();
        return null;
    }
    if (std.mem.eql(u8, command, "search.action.focusSearchList")) {
        findInFiles(self.services.views) catch {};
        self.requestRender();
        return null;
    }
    if (runLspCommand(self.services, command)) {
        // Publish the new document/selection before the command reply so an
        // extension that reads `activeTextEditor` immediately sees the target.
        self.syncActiveDocument() catch {};
        self.syncSelection() catch {};
        self.requestRender();
        return null;
    }
    if (std.mem.eql(u8, command, "workbench.action.files.save")) {
        if (self.active) |active| active.editor.requestSave(null) catch {};
        self.requestRender();
        return null;
    }
    if (std.mem.eql(u8, command, "vscode.open")) {
        if (args.len > 0 and args[0] == .object) {
            if (args[0].object.get("path")) |path| {
                if (path == .string) {
                    self.services.common.editor_opening.openPathWithOptions(path.string, .{}) catch {};
                    self.requestRender();
                }
            }
        }
        return null;
    }
    if (std.mem.eql(u8, command, "_setContext") or std.mem.eql(u8, command, "setContext")) {
        if (args.len == 0 or args[0] != .string) return error.InvalidArguments;
        const keys = self.services.context_keys;
        try keys.setCustomContext(args[0].string, if (args.len > 1) args[1] else .null);
        self.requestRender();
        return null;
    }
    if (self.services.common.commands.get(command)) |registered| {
        // An extension can restart its own host. Finish this RPC before
        // the restart joins outstanding actor calls and disposes the host.
        if (std.mem.eql(u8, command, Extensions.restart_command)) {
            self.restart_command_task.post();
            return null;
        }
        if (args.len != 0) {
            try registered.executeWithArgument(.from(std.json.Value, &command_args));
        } else registered.execute() catch |err| {
            if (self.active) |active| active.editor.setMessage("{s}: {s}", .{ command, @errorName(err) });
        };
        self.syncActiveDocument() catch {};
        if (self.active) |active| {
            try self.syncAfterEditorCommand(arena, active.editor);
        } else {
            try self.syncSelection();
        }
        self.requestRender();
        return null;
    }
    return null;
}

const WaitFlag = struct {
    done: bool = false,
    failed: bool = false,

    fn callback(context: *anyopaque, reply: rpc.Reply) void {
        const self: *WaitFlag = @ptrCast(@alignCast(context));
        self.failed = reply == .err;
        self.done = true;
    }
};

fn done(context: *anyopaque) bool {
    const flag: *WaitFlag = @ptrCast(@alignCast(context));
    return flag.done;
}

test "WaitFlag records an accepted handshake reply" {
    var wait = WaitFlag{};
    WaitFlag.callback(@ptrCast(&wait), .empty);
    try std.testing.expect(wait.done);
    try std.testing.expect(!wait.failed);
}

test "WaitFlag records a rejected handshake reply" {
    // A rejected reply is a real failure: the handshake calls are barriers on
    // the host side, so treating them as success leaves the host waiting.
    var wait = WaitFlag{};
    WaitFlag.callback(@ptrCast(&wait), .{ .err = .{ .name = "Error", .message = "unknown method" } });
    try std.testing.expect(wait.done);
    try std.testing.expect(wait.failed);
}

fn emptyConfig(arena: Allocator) !std.json.Value {
    var root: std.json.ObjectMap = .empty;
    for ([_][]const u8{ "defaults", "policy", "application", "userLocal", "userRemote", "workspace" }) |key| {
        var model: std.json.ObjectMap = .empty;
        try model.put(arena, "contents", .{ .object = .empty });
        try model.put(arena, "keys", .{ .array = std.json.Array.init(arena) });
        try model.put(arena, "overrides", .{ .array = std.json.Array.init(arena) });
        try root.put(arena, key, .{ .object = model });
    }
    try root.put(arena, "folders", .{ .array = std.json.Array.init(arena) });
    try root.put(arena, "configurationScopes", .{ .array = std.json.Array.init(arena) });
    return .{ .object = root };
}

fn uriPath(value: std.json.Value) ?[]const u8 {
    if (value != .object) return null;
    const path = value.object.get("path") orelse return null;
    if (path != .string) return null;
    return path.string;
}

fn utf16ColumnForModel(model: *TextModel, line_number: usize, column: usize) usize {
    if (line_number < 1 or line_number > model.getLineCount()) return column;
    if (column <= 1) return 1;
    if (!model.mightContainNonBasicASCII()) return @min(model.getLineMaxColumn(line_number), column);
    var line = model.getLineContent(line_number) catch return column;
    defer line.deinit();
    return position_converter.utf16OffsetForColumn(line.items, column);
}

fn columnFromUtf16ForModel(model: *TextModel, line_number: usize, offset: usize) usize {
    if (line_number < 1 or line_number > model.getLineCount()) return offset;
    if (offset <= 1) return 1;
    if (!model.mightContainNonBasicASCII()) return @min(model.getLineMaxColumn(line_number), offset);
    var line = model.getLineContent(line_number) catch return offset;
    defer line.deinit();
    return position_converter.columnForUtf16Offset(line.items, offset);
}

fn selectionFromJson(value: std.json.Value) ?Selection {
    if (value != .object) return null;
    const object = value.object;
    const start_line = integerField(object, "selectionStartLineNumber") orelse return null;
    const start_column = integerField(object, "selectionStartColumn") orelse return null;
    const end_line = integerField(object, "positionLineNumber") orelse return null;
    const end_column = integerField(object, "positionColumn") orelse return null;
    return Selection.init(start_line, start_column, end_line, end_column);
}

fn rangeFromJson(value: std.json.Value) ?Range {
    if (value != .object) return null;
    const object = value.object;
    const start_line = integerField(object, "startLineNumber") orelse return null;
    const start_column = integerField(object, "startColumn") orelse return null;
    const end_line = integerField(object, "endLineNumber") orelse return null;
    const end_column = integerField(object, "endColumn") orelse return null;
    return Range.init(start_line, start_column, end_line, end_column);
}

pub fn applyShowDocumentSelection(editor: *Editor, options: std.json.Value) void {
    if (options != .object) return;
    const selection = options.object.get("selection") orelse return;
    if (selection != .object) return;
    const start_line = integerField(selection.object, "startLineNumber") orelse return;
    const start_column = integerField(selection.object, "startColumn") orelse return;
    const end_line = integerField(selection.object, "endLineNumber") orelse return;
    const end_column = integerField(selection.object, "endColumn") orelse return;
    if (start_line < 1 or end_line < 1) return;
    var owned = Selection.init(
        start_line,
        columnFromUtf16ForModel(editor.model, start_line, start_column),
        end_line,
        columnFromUtf16ForModel(editor.model, end_line, end_column),
    );
    editor.setSelections(&.{owned}) catch {
        owned = Selection.init(start_line, 1, end_line, 1);
        editor.setSelections(&.{owned}) catch return;
    };
    // applyTextEditorOptions: showing a document with an explicit selection
    // separately reveals the range in the center; the selection setter itself
    // must not move the viewport.
    _ = editor.revealRange(Range.fromPositions(owned.getStartPosition(), owned.getEndPosition()), .Center);
}

fn integerField(object: std.json.ObjectMap, name: []const u8) ?usize {
    const value = object.get(name) orelse return null;
    if (value != .integer or value.integer < 0) return null;
    return @intCast(value.integer);
}
