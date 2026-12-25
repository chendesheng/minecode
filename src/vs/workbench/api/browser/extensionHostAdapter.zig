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

const freeDocumentLines = documents_and_editors.freeLines;
const utf16ColumnInLines = documents_and_editors.utf16ColumnForLines;

fn applyChangeToDocumentLines(allocator: Allocator, lines: *std.ArrayList([]u8), change: LastContentChange) !void {
    try documents_and_editors.applyLineChange(allocator, lines, change.range, change.text);
}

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
        if (self.output_actor) |*actor| try actor.attach();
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
                product_config = try std.json.parseFromSlice(std.json.Value, self.allocator, bytes, .{ .allocate = .alloc_always });
            }

            if (self.startup.canceled.load(.acquire)) return error.Canceled;
            const host_script = try std.fs.path.join(self.allocator, &.{ self.runtime_dir, "extensionHost.mjs" });
            defer self.allocator.free(host_script);
            const host = try manager.HostManager.startCancelable(self.allocator, .{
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
            for (self.enabled_proposals) |id| self.allocator.free(id);
            self.allocator.free(self.enabled_proposals);
            self.allocator.destroy(self);
        }
    };

    fn create(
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
            product_config = try std.json.parseFromSlice(std.json.Value, allocator, bytes, .{ .allocate = .alloc_always });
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
        } };
        try self.accounts.init(allocator, services.common.commands, services.common.quick_input, services.common.statusbar.interface(), self.host, services.window, self.descriptions, services.storage, &.{});
        errdefer self.accounts.deinit();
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
        errdefer self.languages_actor.?.deinit();
        self.output_actor = .init(allocator, services.output_service, services.views, .{ .context = self, .set_visible_channel = setVisibleOutputChannel });
        errdefer self.output_actor.?.deinit();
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
        self.restart_command_task.detach();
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

        fn complete(context: *anyopaque, reply: rpc.Reply) void {
            const self: *AsyncActorRequest = @ptrCast(@alignCast(context));
            const allocator = self.owner.allocator;
            const callback = self.callback;
            allocator.destroy(self);
            callback.call(reply);
        }
        fn cancel(context: *anyopaque) void {
            const self: *AsyncActorRequest = @ptrCast(@alignCast(context));
            self.owner.host.rpc.cancel(self.request_id);
            self.owner.allocator.destroy(self);
        }
    };

    fn languageFeaturesRequestAsync(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostLanguageFeatures, method, args, callback);
    }

    fn quickDiffRequestAsync(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostQuickDiff, method, args, callback);
    }

    fn documentContentRequestAsync(context: *anyopaque, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        return requestActorAsync(context, protocol.ExtHostContext.ExtHostDocumentContentProviders, method, args, callback);
    }

    fn requestActorAsync(context: *anyopaque, actor: protocol.ExtHostContext, method: []const u8, args: []const rpc.Arg, callback: rpc.ReplyCallback) !@import("../../../base/common/lifecycle.zig").IDisposable {
        const self: *Extensions = @ptrCast(@alignCast(context));
        const pending = try self.allocator.create(AsyncActorRequest);
        errdefer self.allocator.destroy(pending);
        pending.* = .{ .owner = self, .request_id = 0, .callback = callback };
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

    fn invokeLogger(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, arena: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        var actor = @import("mainThreadLogService.zig").MainThreadLoggerService{ .service = self.services.logger_service };
        return actor.invoke(method, args, arena);
    }

    fn invokeLanguages(context: *anyopaque, method: []const u8, args: []const rpc.Arg, _: ?@import("../../../base/common/cancellation.zig").CancellationToken, _: Allocator) anyerror!rpc.HandlerReply {
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (self.languages_actor) |*actor| {
            const reply = try actor.invoke(method, args);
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
        if (std.mem.eql(u8, resource.scheme, "file")) {
            try self.services.common.editor_opening.openPathWithOptions(path, .{});
        } else {
            const reference = try self.services.text_model_service.acquireModelReference(resource);
            const input = try TextResourceEditorInput.initFromReference(self.allocator, reference, std.fs.path.basename(path));
            defer input.destroy();
            try self.editor_service.interface().openTextResource(input, .active);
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
        _ = context;
        _ = id;
        return error.Unsupported;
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

    fn boot(self: *Extensions, runtime_dir: []const u8) !void {
        try self.host.expectControl(2, manager.startup_timeout_ms);
        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(self.io, ".", arena);
        const workspace = try @import("mainThreadWorkspace.zig").workspaceData(arena, self.io, self.services.workspace);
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
        });
        try self.host.sendInitData(init_data);
        try self.host.expectControl(1, manager.startup_timeout_ms);
        try self.attachActorListeners();

        const file_resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = "/dummy" } };
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostFileSystemInfo), "$acceptProviderInfos", &.{
            .{ .json = try std_uri.jsonComponents(arena, file_resource) },
            .{ .json = .{ .integer = self.services.file_service.getCapabilities(file_resource) } },
        });

        const workspace_args = [_]rpc.Arg{ .{ .json = workspace }, .{ .json = .{ .bool = @import("mainThreadWorkspace.zig").workspaceTrusted(self.io, self.services.workspace) } } };
        try self.callAndWait(
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostWorkspace),
            "$initializeWorkspace",
            &workspace_args,
            5_000,
            error.InitializeWorkspaceRejected,
        );

        const configuration_data = try self.services.configurationData(arena);
        var config_args = [_]rpc.Arg{.{ .json = if (configuration_data == .null) try emptyConfig(arena) else configuration_data }};
        try self.callAndWait(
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

    /// Cooperative WorkerIo fiber version of `boot`: expects that the worker
    /// already consumed `Ready (2)` and yields through `expectControlAwait` /
    /// `requestAwait` so the TUI event loop stays responsive while the host
    /// finishes initializing.
    fn bootAsync(self: *Extensions, runtime_dir: []const u8) !void {
        var arena_instance = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_instance.deinit();
        const arena = arena_instance.allocator();
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(self.io, ".", arena);
        const workspace = try @import("mainThreadWorkspace.zig").workspaceData(arena, self.io, self.services.workspace);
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
        });
        try self.host.sendInitData(init_data);
        try self.host.expectControlAwait(self.services.window, 1, manager.startup_timeout_ms);
        try self.attachActorListeners();
        try self.attachWindowListeners();

        const file_resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = "/dummy" } };
        try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostFileSystemInfo), "$acceptProviderInfos", &.{
            .{ .json = try std_uri.jsonComponents(arena, file_resource) },
            .{ .json = .{ .integer = self.services.file_service.getCapabilities(file_resource) } },
        });

        // Workspace folders may have changed while the window awaited Initialized.
        const current_workspace = try @import("mainThreadWorkspace.zig").workspaceData(arena, self.io, self.services.workspace);
        const workspace_args = [_]rpc.Arg{ .{ .json = current_workspace }, .{ .json = .{ .bool = @import("mainThreadWorkspace.zig").workspaceTrusted(self.io, self.services.workspace) } } };
        _ = self.host.requestAwait(
            self.services.window,
            arena,
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostWorkspace),
            "$initializeWorkspace",
            &workspace_args,
            null,
            5_000,
        ) catch |err| switch (err) {
            error.RequestFailed => return error.InitializeWorkspaceRejected,
            else => return err,
        };

        const configuration_data = try self.services.configurationData(arena);
        var config_args = [_]rpc.Arg{.{ .json = if (configuration_data == .null) try emptyConfig(arena) else configuration_data }};
        _ = self.host.requestAwait(
            self.services.window,
            arena,
            ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostConfiguration),
            "$initializeConfiguration",
            &config_args,
            null,
            5_000,
        ) catch |err| switch (err) {
            error.RequestFailed => return error.InitializeConfigurationRejected,
            else => return err,
        };

        if (self.configuration_actor) |*actor| try actor.bindConfiguration(self.services.common.configuration, self.services.workspace);
        try self.syncDocumentModels();

        var delta: std.json.ObjectMap = .empty;
        try delta.put(arena, "versionId", .{ .integer = 1 });
        try delta.put(arena, "toRemove", .{ .array = std.json.Array.init(arena) });
        try delta.put(arena, "toAdd", .{ .array = std.json.Array.init(arena) });
        try delta.put(arena, "addActivationEvents", .{ .object = .empty });
        try delta.put(arena, "myToRemove", .{ .array = std.json.Array.init(arena) });
        try delta.put(arena, "myToAdd", .{ .array = std.json.Array.init(arena) });
        var start_args = [_]rpc.Arg{.{ .json = .{ .object = delta } }};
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
        if (self.host.hasEof()) self.cancelDescriptionDelta(true);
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
        if (added.items.len > 0) {
            if (next_active) |record| {
                const language_ids = try record.editor.language_service.getRegisteredLanguageIds(arena);
                var ids = std.json.Array.init(arena);
                for (language_ids) |id| try ids.append(.{ .string = id });
                try self.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostLanguages), "$acceptLanguageIds", &.{.{ .json = .{ .array = ids } }});
            }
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
    fn tabId(arena: Allocator, group_id: u32, input: *EditorInput) ![]const u8 {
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
        if (!std.mem.eql(u8, method, "$writeText")) return ext_host_proxy.unsupportedActorReply(protocol.MainThreadClipboard.nid, method, arena);
        const self: *Extensions = @ptrCast(@alignCast(context));
        if (args.len != 1 or args[0] != .json or args[0].json != .string) return error.InvalidClipboardText;
        const value = args[0].json.string;
        const output = std.Io.File.stdout();
        if (!try output.isTty(self.io)) return error.TerminalClipboardUnavailable;
        const encoder = std.base64.standard.Encoder;
        const prefix = "\x1b]52;c;";
        const size = encoder.calcSize(value.len);
        const sequence = try arena.alloc(u8, prefix.len + size + 1);
        @memcpy(sequence[0..prefix.len], prefix);
        _ = encoder.encode(sequence[prefix.len..][0..size], value);
        sequence[sequence.len - 1] = 7;
        try output.writeStreamingAll(self.io, sequence);
        return .empty;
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
        try self.sendSelectionFor(arena, record, .keyboard);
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

fn applyShowDocumentSelection(editor: *Editor, options: std.json.Value) void {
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

fn countListenerCall(context: *anyopaque) void {
    const calls: *usize = @ptrCast(@alignCast(context));
    calls.* += 1;
}

pub fn Tests(comptime terminal_window_type: type, comptime factory: anytype) type {
    return struct {
        fn expectLine(model: anytype, line: usize, expected: []const u8) !void {
            const content = try model.getLineContent(line);
            defer content.deinit();
            try std.testing.expectEqualStrings(expected, content.items);
        }
        fn lineContains(model: anytype, line: usize, needle: []const u8) !bool {
            const content = try model.getLineContent(line);
            defer content.deinit();
            return std.mem.indexOf(u8, content.items, needle) != null;
        }
        fn lineStartsWith(model: anytype, line: usize, prefix: []const u8) !bool {
            const content = try model.getLineContent(line);
            defer content.deinit();
            return std.mem.startsWith(u8, content.items, prefix);
        }
        fn lineEquals(model: anytype, line: usize, expected: []const u8) !bool {
            const content = try model.getLineContent(line);
            defer content.deinit();
            return std.mem.eql(u8, expected, content.items);
        }
        const TestWindow = @import("../../test/browser/workbenchTestServices.zig").TestWindow(terminal_window_type, factory);
        const gallery_qualification = @import("../../../platform/extensionManagement/test/node/galleryQualification.zig");
        const gallery_service = @import("../../../platform/extensionManagement/common/extensionGalleryService.zig");
        const gallery_scanner = @import("../../../platform/extensionManagement/common/extensionsScannerService.zig");
        const declarative_registry = @import("../../services/extensions/common/extensionsRegistry.zig");

        // The native loop immediately dispatches another turn when work is
        // ready. Sleeping after every callback can starve nested RPC replies.
        fn dispatchTestWindow(wb: *terminal_window_type) !void {
            const io = std.testing.io;
            _ = try wb.window_events.dispatchChecked(time_compat.milliTimestamp(io));
            const delay = wb.window_events.nextTimeout(time_compat.milliTimestamp(io), 5);
            if (delay > 0) time_compat.sleepMillis(io, delay);
        }

        const ExtensionCommandProbe = struct {
            allocator: Allocator,
            command_id: []const u8 = "",
            done: bool = false,
            failed: bool = false,
            result: std.json.Value = .null,

            fn ready(context: *anyopaque, reply: rpc.Reply) void {
                const self: *@This() = @ptrCast(@alignCast(context));
                self.done = true;
                switch (reply) {
                    .json => |value| self.result = rpc.cloneJsonValue(self.allocator, value) catch {
                        self.failed = true;
                        return;
                    },
                    .err => |err| {
                        std.log.warn("Extension command failed: {s}: {s}", .{ err.name, err.message });
                        self.failed = true;
                    },
                    else => {},
                }
            }

            fn waitForRegistration(host: *Extensions, wb: *terminal_window_type, command: []const u8) !void {
                const deadline = time_compat.milliTimestamp(std.testing.io) + manager.startup_timeout_ms;
                while (!host.commands_actor.?.registrations.contains(command)) {
                    if (time_compat.milliTimestamp(std.testing.io) >= deadline) return error.CommandRegistrationTimeout;
                    try dispatchTestWindow(wb);
                }
            }

            fn start(self: *@This(), host: *Extensions, wb: *terminal_window_type, command: []const u8) !u32 {
                return self.startWithArgs(host, wb, command, &.{});
            }

            fn startWithArgs(self: *@This(), host: *Extensions, wb: *terminal_window_type, command: []const u8, values: []const std.json.Value) !u32 {
                try waitForRegistration(host, wb, command);
                self.command_id = command;
                self.done = false;
                self.failed = false;
                self.result = .null;
                const args = try self.allocator.alloc(rpc.Arg, values.len + 1);
                args[0] = .{ .json = .{ .string = command } };
                for (values, args[1..]) |value, *arg| arg.* = .{ .json = value };
                return host.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", args, null, .{ .context = self, .callback = ready });
            }

            fn wait(self: *@This(), wb: *terminal_window_type, timeout: i64) !void {
                const io = std.testing.io;
                const deadline = time_compat.milliTimestamp(io) + timeout;
                while (!self.done) {
                    if (time_compat.milliTimestamp(io) >= deadline) {
                        std.debug.print("Timed out waiting for extension command {s} after {d}ms\n", .{ self.command_id, timeout });
                        return error.ExtensionCommandTimeout;
                    }
                    try dispatchTestWindow(wb);
                }
                if (self.failed) return error.ExtensionCommandFailed;
            }
        };

        fn runExtensionCommand(host: *Extensions, wb: *terminal_window_type, allocator: Allocator, command: []const u8, values: []const std.json.Value) !std.json.Value {
            var probe: ExtensionCommandProbe = .{ .allocator = allocator, .command_id = command };
            const request = try probe.startWithArgs(host, wb, command, values);
            defer if (!probe.done) host.host.rpc.cancel(request);
            try probe.wait(wb, 10_000);
            try std.testing.expect(!probe.failed);
            return probe.result;
        }

        fn findSuggestion(controller: *@import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController, label: []const u8) ?*const @import("../../../editor/common/languages/completion.zig").CompletionItem {
            const model = controller.model.completionModel() orelse return null;
            for (model.items) |*item| if (std.mem.eql(u8, item.label, label)) return item;
            return null;
        }

        fn suggestionIndex(controller: *@import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController, label: []const u8) ?usize {
            const model = controller.model.completionModel() orelse return null;
            for (model.filtered.items, 0..) |item, index| if (std.mem.eql(u8, item.label, label)) return index;
            return null;
        }

        fn waitForSuggestion(wb: *terminal_window_type, controller: *@import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController, label: []const u8, timeout_ms: i64) !usize {
            const io = std.testing.io;
            const deadline = time_compat.milliTimestamp(io) + timeout_ms;
            while (true) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (suggestionIndex(controller, label)) |index| return index;
                if (time_compat.milliTimestamp(io) >= deadline) return error.MissingSuggestion;
                time_compat.sleepMillis(io, 5);
            }
        }

        fn completionProviderHasTrigger(wb: *terminal_window_type, model: *@import("../../../editor/common/model/textModel.zig").TextModel, trigger: []const u8) bool {
            const features = wb.language_extensions.features orelse return false;
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const providers = features.completion_provider.ordered(arena.allocator(), model, false) catch return false;
            for (providers) |provider| {
                for (provider.trigger_characters) |candidate| {
                    if (std.mem.eql(u8, candidate, trigger)) return true;
                }
            }
            return false;
        }

        fn waitForPathWatcherEvent(host: *Extensions, wb: *terminal_window_type, allocator: Allocator, expected: []const u8) !void {
            const io = std.testing.io;
            const deadline = time_compat.milliTimestamp(io) + 10_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                const value = try runExtensionCommand(host, wb, allocator, "fixture.pathWatcherEvents", &.{});
                if (value == .array) {
                    for (value.array.items) |item| {
                        if (item == .string and std.mem.eql(u8, item.string, expected)) return;
                    }
                }
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 20);
            }
            return error.MissingWatcherEvent;
        }

        fn waitForPathCommandCalls(host: *Extensions, wb: *terminal_window_type, allocator: Allocator, expected_count: usize) !std.json.Value {
            const io = std.testing.io;
            const deadline = time_compat.milliTimestamp(io) + 10_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                const value = try runExtensionCommand(host, wb, allocator, "fixture.pathCommandCalls", &.{});
                if (value == .array and value.array.items.len >= expected_count) return value;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 20);
            }
            return error.MissingCommandCall;
        }

        fn installGalleryFixture(allocator: Allocator, io: Io, location: []const u8, id: []const u8) !void {
            var lock = try gallery_qualification.loadLock(allocator);
            defer lock.deinit();
            const platform = gallery_qualification.findPlatform(lock.value, gallery_service.currentTargetPlatform()) orelse return error.UnlockedPlatform;
            try gallery_qualification.install(allocator, io, platform, location, "zig-out/share/minecode/extensions", id);
        }

        test "Gallery integration: MagicPython grammar wins and tokenizes decorated Python" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const tokenizer = @import("../../services/textMate/browser/textMateTokenizationFeature.zig");
            const registry = @import("../../services/textMate/common/TMScopeRegistry.zig");
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDir(io, "extensions", .default_dir);
            const location = try tmp.dir.realPathFileAlloc(io, "extensions", allocator);
            defer allocator.free(location);
            try installGalleryFixture(allocator, io, location, "magicstack.MagicPython");
            try std.Io.Dir.cwd().access(io, "zig-out/share/minecode/extensions/python/package.json", .{});
            var inventory = try gallery_scanner.scanAllExtensions(allocator, io, "zig-out/share/minecode/extensions", location);
            defer inventory.deinit(allocator);
            var catalog = try declarative_registry.scanDescriptions(allocator, io, inventory.all);
            defer catalog.deinit();
            const installed = inventory.find("magicstack.MagicPython") orelse return error.MissingInstalledExtension;
            const grammar = catalog.grammarForLanguage("python") orelse return error.MissingGrammar;
            try std.testing.expectEqualStrings(installed.location, grammar.root);
            try std.testing.expectEqualStrings(grammar.location, registry.forScope(catalog.grammars, grammar.scope).?.location);
            tokenizer.setGrammarCatalog(catalog.grammars);
            defer tokenizer.setGrammarCatalog(&.{});

            var worker = try tokenizer.WorkerRegistry.init(allocator);
            defer worker.deinit();
            const support = (try worker.loadGrammarForLanguage(io, "python", 1)) orelse return error.MissingGrammar;
            const result = try support.tokenizeLine(io, "@decorator", null, 500);
            try std.testing.expect(!result.stopped_early);
            var found = false;
            for (result.tokens) |token| {
                for (token.scopes) |scope| {
                    if (std.mem.eql(u8, scope, "entity.name.function.decorator.python")) found = true;
                }
            }
            try std.testing.expect(found);

            try tmp.dir.writeFile(io, .{ .sub_path = "example.py3", .data = "@decorator\ndef function(arg: int):\n    return f'{arg}'\n" });
            const file = try tmp.dir.realPathFileAlloc(io, "example.py3", allocator);
            defer allocator.free(file);
            const window = try TestWindow.init(allocator, io, &.{file}, 100, 30);
            defer window.deinit();
            window.workbench.setDeclarativeExtensions(&catalog);
            const tab = window.workbench.activeTab() orelse return error.MissingEditor;
            try std.testing.expectEqualStrings("python", tab.editor.languageId());
        }

        test "Gallery integration: PythonSnippets completion edits mirrored placeholders" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const Suggest = @import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDir(io, "extensions", .default_dir);
            const location = try tmp.dir.realPathFileAlloc(io, "extensions", allocator);
            defer allocator.free(location);
            try installGalleryFixture(allocator, io, location, "EricSia.pythonsnippets3");
            var inventory = try gallery_scanner.scanAllExtensions(allocator, io, null, location);
            defer inventory.deinit(allocator);
            var catalog = try declarative_registry.scanDescriptions(allocator, io, inventory.all);
            defer catalog.deinit();
            try tmp.dir.writeFile(io, .{ .sub_path = "example.py", .data = "swap" });
            const file = try tmp.dir.realPathFileAlloc(io, "example.py", allocator);
            defer allocator.free(file);
            const window = try TestWindow.init(allocator, io, &.{file}, 100, 30);
            defer window.deinit();
            window.workbench.setDeclarativeExtensions(&catalog);
            try window.workbench.language_extensions.enable();
            const tab = window.workbench.activeTab() orelse return error.MissingEditor;
            const editor = tab.editor;
            try editor.setCursorPosition(Position.init(1, 5));
            window.workbench.focusEditor();
            const controller = editor.getContribution(Suggest) orelse return error.MissingSuggestController;
            var trigger = ui.KeyEvent{ .key = .{ .char = ' ' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(try controller.handleKey(&trigger, 0));
            const selected = controller.model.selectedItem() orelse return error.MissingSnippet;
            try std.testing.expectEqualStrings("swap", selected.label);
            try std.testing.expectEqualStrings("${1:a}, ${2:b} = $2, $1", selected.insert_text);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            try std.testing.expect(controller.hasSnippetSession());
            try editor.typeCharacter("left");
            var next = ui.KeyEvent{ .key = .tab };
            try std.testing.expect(try controller.handleKey(&next, 0));
            try editor.typeCharacter("right");
            var line = try editor.model.getLineContent(1);
            defer line.deinit();
            try std.testing.expectEqualStrings("left, right = right, left", line.items);
            var escape = ui.KeyEvent{ .key = .escape };
            try std.testing.expect(try controller.handleKey(&escape, 0));
            try std.testing.expect(!controller.hasSnippetSession());
        }

        test "Gallery integration: Prettier formats JavaScript through the real Node extension host" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "extensions");
            try tmp.dir.createDirPath(io, "profile");
            try tmp.dir.createDirPath(io, "workspace");
            const location = try tmp.dir.realPathFileAlloc(io, "extensions", allocator);
            defer allocator.free(location);
            const profile = try tmp.dir.realPathFileAlloc(io, "profile", allocator);
            defer allocator.free(profile);
            const workspace = try tmp.dir.realPathFileAlloc(io, "workspace", allocator);
            defer allocator.free(workspace);
            try installGalleryFixture(allocator, io, location, "esbenp.prettier-vscode");
            var inventory = try gallery_scanner.scanAllExtensions(allocator, io, null, location);
            defer inventory.deinit(allocator);
            const extension = inventory.find("esbenp.prettier-vscode") orelse return error.MissingInstalledExtension;
            // Like the shared gallery fixture, load the installed language
            // catalog before opening the document. A previous grammar test
            // can reset its temporary catalog; Prettier registers selectors
            // based on the host's actual languages.getLanguages() result.
            var declarative_inventory = try gallery_scanner.scanAllExtensions(allocator, io, "zig-out/share/minecode/extensions", location);
            defer declarative_inventory.deinit(allocator);
            var catalog = try declarative_registry.scanDescriptions(allocator, io, declarative_inventory.all);
            defer catalog.deinit();
            const tokenizer = @import("../../services/textMate/browser/textMateTokenizationFeature.zig");
            tokenizer.setGrammarCatalog(catalog.grammars);
            defer tokenizer.setGrammarCatalog(&.{});
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/example.js", .data = "const  obj={a:1,b:'é'}\n" });
            const file = try tmp.dir.realPathFileAlloc(io, "workspace/example.js", allocator);
            defer allocator.free(file);
            const window = try TestWindow.init(allocator, io, &.{}, 100, 30);
            defer window.deinit();
            const workbench = window.workbench;
            workbench.setDeclarativeExtensions(&catalog);
            try workbench.setWorkspaceFolders(&.{workspace});
            try workbench.openPath(file);
            try workbench.language_extensions.enable();
            const editor = workbench.activeTab().?.editor;
            const model = editor.model;
            try std.testing.expectEqualStrings("javascript", model.getLanguageId());
            const features = workbench.language_extensions.features.?;
            const ProviderEvent = struct {
                registered: bool = false,
                fn changed(count: usize, self: *@This()) !void {
                    if (count != 0) self.registered = true;
                }
            };
            var registered: ProviderEvent = .{};
            const registration_listener = try features.document_formatting_edit_provider.on_did_change.listen(&registered, ProviderEvent.changed);
            defer features.document_formatting_edit_provider.on_did_change.unlisten(registration_listener);
            const host = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{.{ .path = extension.location }}, profile, "host/dist");
            defer host.deinit();
            const activation_deadline = time_compat.milliTimestamp(io) + 30_000;
            // Registration can precede the completion of the extension's
            // asynchronous activation and initialization on slower runners.
            while ((!registered.registered or !host.activation_times.contains("esbenp.prettier-vscode") or !features.document_formatting_edit_provider.has(model)) and time_compat.milliTimestamp(io) < activation_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(registered.registered);
            try std.testing.expect(host.activation_times.contains("esbenp.prettier-vscode"));
            try std.testing.expect(features.document_formatting_edit_provider.has(model));

            const ContentEvent = struct {
                changed: bool = false,
                fn onChanged(_: @import("../../../editor/common/textModelEvents.zig").InternalModelContentChangeEvent, self: *@This()) !void {
                    self.changed = true;
                }
            };
            var content: ContentEvent = .{};
            const content_listener = try model.onDidChangeContentWithContextId(&content, ContentEvent.onChanged);
            defer model.removeDidChangeContentListener(content_listener);
            try editor.formatDocument();
            const deadline = time_compat.milliTimestamp(io) + 30_000;
            while (!content.changed and time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(content.changed);
            var formatted = try model.getValue(.LF, false);
            defer formatted.deinit();
            try std.testing.expectEqualStrings("const obj = { a: 1, b: \"é\" };\n", formatted.items);
        }

        const GalleryFixtureFile = struct { path: []const u8, contents: []const u8 };
        const GalleryWorkspaceSetup = *const fn (Allocator, Io, []const u8) anyerror!void;

        fn runGalleryTool(a: Allocator, io: Io, workspace: []const u8, argv: []const []const u8) !void {
            const result = try std.process.run(a, io, .{ .argv = argv, .cwd = .{ .path = workspace }, .stdout_limit = .limited(1024 * 1024), .stderr_limit = .limited(1024 * 1024), .timeout = .{ .duration = .{ .raw = .fromSeconds(180), .clock = .awake } } });
            defer a.free(result.stdout);
            defer a.free(result.stderr);
            if (!result.term.success()) {
                std.log.warn("Gallery tool {s} failed: {s}\n{s}", .{ argv[0], result.stdout, result.stderr });
                return error.GalleryToolFailed;
            }
        }

        fn verifyGalleryWorkflow(id: []const u8, file_name: []const u8, code: []const u8, expected_diagnostic: ?[]const u8, settings: []const u8, policy: manager.ProposalPolicy, extra_files: []const GalleryFixtureFile, additional_check: ?*const fn (*Extensions, *terminal_window_type) anyerror!void) !void {
            return verifyGalleryWorkflowWithPaths(id, file_name, code, expected_diagnostic, settings, policy, extra_files, additional_check, &.{}, null);
        }

        fn verifyGalleryWorkflowWithPaths(id: []const u8, file_name: []const u8, code: []const u8, expected_diagnostic: ?[]const u8, settings: []const u8, policy: manager.ProposalPolicy, extra_files: []const GalleryFixtureFile, additional_check: ?*const fn (*Extensions, *terminal_window_type) anyerror!void, other_extensions: []const Extensions.ExtensionPath, setup: ?GalleryWorkspaceSetup) !void {
            return verifyGalleryWorkflowInWorkspace(id, file_name, code, expected_diagnostic, settings, policy, extra_files, additional_check, other_extensions, setup, null);
        }

        fn verifyGalleryWorkflowInWorkspace(id: []const u8, file_name: []const u8, code: []const u8, expected_diagnostic: ?[]const u8, settings: []const u8, policy: manager.ProposalPolicy, extra_files: []const GalleryFixtureFile, additional_check: ?*const fn (*Extensions, *terminal_window_type) anyerror!void, other_extensions: []const Extensions.ExtensionPath, setup: ?GalleryWorkspaceSetup, existing_workspace: ?[]const u8) !void {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "extensions");
            try tmp.dir.createDirPath(io, "profile");
            try tmp.dir.createDirPath(io, "workspace");
            const location = try tmp.dir.realPathFileAlloc(io, "extensions", allocator);
            defer allocator.free(location);
            const profile = try tmp.dir.realPathFileAlloc(io, "profile", allocator);
            defer allocator.free(profile);
            const workspace = if (existing_workspace) |path| try allocator.dupeSentinel(u8, path, 0) else try tmp.dir.realPathFileAlloc(io, "workspace", allocator);
            defer allocator.free(workspace);
            try installGalleryFixture(allocator, io, location, id);
            var inventory = try gallery_scanner.scanAllExtensions(allocator, io, null, location);
            defer inventory.deinit(allocator);
            _ = inventory.find(id) orelse return error.MissingInstalledExtension;
            // Roslyn supplies the providers. The built-in C# manifest supplies
            // the file association and grammar when the host processes extension points.
            const csharp = std.ascii.eqlIgnoreCase(id, "muhammad-sammy.csharp");
            const gallery_count = inventory.all.len;
            const extension_paths = try allocator.alloc(Extensions.ExtensionPath, gallery_count + other_extensions.len + @intFromBool(csharp));
            defer allocator.free(extension_paths);
            for (inventory.all, extension_paths[0..gallery_count]) |installed, *path| path.* = .{ .path = installed.location };
            @memcpy(extension_paths[gallery_count..][0..other_extensions.len], other_extensions);
            if (csharp) extension_paths[extension_paths.len - 1] = .{ .path = "zig-out/share/minecode/extensions/csharp", .is_builtin = true };
            for (extra_files) |extra| {
                const extra_path = try std.fs.path.join(allocator, &.{ "workspace", extra.path });
                defer allocator.free(extra_path);
                if (std.fs.path.dirname(extra_path)) |parent| try tmp.dir.createDirPath(io, parent);
                try tmp.dir.writeFile(io, .{ .sub_path = extra_path, .data = extra.contents });
            }
            const file = if (existing_workspace != null) try std.fs.path.joinZ(allocator, &.{ workspace, file_name }) else fixture: {
                const relative = try std.fs.path.join(allocator, &.{ "workspace", file_name });
                defer allocator.free(relative);
                if (std.fs.path.dirname(relative)) |parent| try tmp.dir.createDirPath(io, parent);
                try tmp.dir.writeFile(io, .{ .sub_path = relative, .data = code });
                break :fixture try tmp.dir.realPathFileAlloc(io, relative, allocator);
            };
            defer allocator.free(file);
            if (setup) |prepare| try prepare(allocator, io, workspace);
            try tmp.dir.writeFile(io, .{ .sub_path = "profile/settings.json", .data = settings });
            const settings_path = try tmp.dir.realPathFileAlloc(io, "profile/settings.json", allocator);
            defer allocator.free(settings_path);
            // The normal workbench also scans its installed built-in catalog
            // (for example the C# language association is not in the Roslyn
            // package). Executable host paths remain explicitly selected.
            var declarative_inventory = try gallery_scanner.scanAllExtensions(allocator, io, "zig-out/share/minecode/extensions", location);
            defer declarative_inventory.deinit(allocator);
            var catalog = try declarative_registry.scanDescriptions(allocator, io, declarative_inventory.all);
            defer catalog.deinit();
            const tokenizer = @import("../../services/textMate/browser/textMateTokenizationFeature.zig");
            tokenizer.setGrammarCatalog(catalog.grammars);
            defer tokenizer.setGrammarCatalog(&.{});
            const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 30, .{ .initial_user_settings_paths = &.{settings_path} }, null);
            defer window.deinit();
            const workbench = window.workbench;
            workbench.setDeclarativeExtensions(&catalog);
            try workbench.theme_controller.registerThemeSources(catalog.themes);
            try workbench.setWorkspaceFolders(&.{workspace});
            workbench.theme_controller.applyThemeSettings();
            try workbench.openPath(file);
            try workbench.language_extensions.enable();
            for (other_extensions) |extension| {
                if (std.mem.eql(u8, std.fs.path.basename(extension.path), "git")) {
                    try workbench.workspace_extensions.activate(workbench.instantiation, workbench.builtin_host, null);
                    break;
                }
            }
            const editor = workbench.activeTab().?.editor;
            const model = editor.model;
            const markers = &workbench.marker_service;
            const MarkerService = @import("../../../platform/markers/common/markerService.zig");
            var resource = try markers_mod.Resource.fromUri(allocator, model.uri());
            defer resource.deinit(allocator);
            const DiagnosticEvent = struct {
                allocator: Allocator,
                service: *MarkerService.MarkerService,
                resource: markers_mod.Resource,
                expected: []const u8,
                found: bool = false,

                fn changed(_: MarkerService.MarkerChangeEvent, self: *@This()) !void {
                    const items = try self.service.read(self.allocator, .{ .resource = self.resource });
                    defer self.allocator.free(items);
                    for (items) |item| {
                        if (item.severity == markers_mod.MarkerSeverity.Error and std.mem.indexOf(u8, item.message, self.expected) != null) {
                            self.found = true;
                        }
                    }
                }
            };
            var signal: DiagnosticEvent = .{ .allocator = allocator, .service = markers, .resource = resource, .expected = expected_diagnostic orelse "" };
            const listener = try markers.on_marker_changed.listen(&signal, DiagnosticEvent.changed);
            defer markers.on_marker_changed.unlisten(listener);
            const host = try Extensions.initWithProposalPolicy(allocator, io, workbench.extensionHostServices(), extension_paths, profile, "host/dist", policy);
            defer host.deinit();
            // A fresh C# installation acquires Roslyn and its runtime before
            // registering language features. Start the diagnostic and project
            // checks after this first-run setup, as in an interactive window.
            if (csharp) {
                try std.testing.expectEqualStrings("csharp", model.getLanguageId());
                const startup_deadline = time_compat.milliTimestamp(io) + 180_000;
                const providers = &workbench.language_extensions.features.?.hover_provider;
                while (!providers.has(model) and time_compat.milliTimestamp(io) < startup_deadline) {
                    try dispatchTestWindow(workbench);
                }
                if (!providers.has(model)) return error.RoslynStartupTimedOut;
            }
            if (expected_diagnostic != null) {
                const deadline = time_compat.milliTimestamp(io) + 60_000;
                while (!signal.found and time_compat.milliTimestamp(io) < deadline) {
                    try dispatchTestWindow(workbench);
                }
                if (!signal.found) {
                    std.log.warn("Gallery {s}: language = {s}, completion provider registered = {}", .{ id, model.getLanguageId(), workbench.language_extensions.features.?.completion_provider.has(model) });
                    const actual = try markers.read(allocator, .{ .resource = resource });
                    defer allocator.free(actual);
                    for (actual) |marker| std.log.warn("Gallery {s} diagnostic: {s}", .{ id, marker.message });
                    for (host.services.output_service.channels.items) |channel| {
                        if (std.ascii.findIgnoreCase(channel.descriptor.id, id) == null) continue;
                        channel.model.update(.Append, null) catch continue;
                        if (channel.model.content.len > 0) {
                            const content = channel.model.content;
                            std.log.warn("Gallery {s} output ({s}): {s}", .{ id, channel.descriptor.id, content[0..@min(content.len, 16384)] });
                            if (content.len > 16384) std.log.warn("Gallery {s} output tail ({s}): {s}", .{ id, channel.descriptor.id, content[@max(16384, content.len -| 32768)..] });
                        }
                    }
                }
                try std.testing.expect(signal.found);
                try std.testing.expect(workbench.language_extensions.features.?.completion_provider.has(model));
            }
            if (additional_check) |check| try check(host, workbench);
        }

        test "Gallery integration: YAML extension publishes a real syntax diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("redhat.vscode-yaml", "example.yaml", "name: [one, two\n", "Flow sequence", "{}", .{}, &.{}, null);
        }

        test "Gallery integration: Pyrefly bundled server publishes a real Python type diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            // The actual package requests an experimental hover API.
            // Explicitly grant the declared known proposal for this fixture,
            // but this test qualifies type diagnostics, not verbose hovers.
            try verifyGalleryWorkflow("meta.pyrefly", "example.py", "def f() -> int:\n    return 'bad'\n", "is not assignable to declared return type", "{\"pyrefly.pyreflyExecutable\":\"bundled\",\"python.pyrefly.typeCheckingMode\":\"strict\",\"python.pyrefly.displayTypeErrors\":\"force-on\"}", .{ .enabled_extensions = &.{"meta.pyrefly"} }, &.{}, null);
        }

        fn verifyTestResultsPanel(wb: *terminal_window_type, failure_id: []const u8) !void {
            try wb.commands.execute("testing.showMostRecentOutput");
            const content = wb.testing_contribution.results_view.content;
            try std.testing.expect(wb.window_views.interface().isViewVisible("workbench.panel.testResults.view"));
            const history = &content.history;
            // A failed result row is compressed with its single message, so
            // find the logical test case across the whole rendered chain.
            const failure = find: {
                for (0..history.tree.count()) |index| {
                    for (history.renderedElements(index)) |item| {
                        if (item.kind == .test_case and std.mem.eql(u8, item.test_id, failure_id)) break :find item;
                    }
                }
                return error.MissingTestResult;
            };
            history.select(failure);
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try content.handleKey(&enter));
            try std.testing.expect(content.current != null and content.current.? == .message and content.text.len > 0);
        }

        fn verifyPythonTests(host: *Extensions, wb: *terminal_window_type) !void {
            try verifyPythonTestRun(host, wb, false);
            try verifyPythonEnvironmentViews(host, wb);
        }

        fn verifyPythonTestRun(host: *Extensions, wb: *terminal_window_type, select_module: bool) !void {
            const io = std.testing.io;
            const service = &wb.testing_service;
            const discovery_deadline = time_compat.milliTimestamp(io) + 45_000;
            var opened = false;
            var pass_id: ?[]u8 = null;
            var fail_id: ?[]u8 = null;
            const a = std.testing.allocator;
            defer if (pass_id) |id| a.free(id);
            defer if (fail_id) |id| a.free(id);
            while (time_compat.milliTimestamp(io) < discovery_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (!opened and service.controllers.count() > 0) {
                    opened = try wb.showActivityById("workbench.view.extension.test");
                    if (opened) try wb.commands.execute("testing.refreshTests");
                }
                if (service.refreshing_count > 0) {
                    time_compat.sleepMillis(io, 10);
                    continue;
                }
                for (service.collection.items.values()) |item| {
                    if (pass_id == null and std.mem.eql(u8, item.label, "test_pass")) pass_id = try a.dupe(u8, item.id);
                    if (fail_id == null and std.mem.eql(u8, item.label, "test_fail")) fail_id = try a.dupe(u8, item.id);
                }
                if (opened and pass_id != null and fail_id != null and service.profiles.profiles.items.len > 0) break;
                time_compat.sleepMillis(io, 10);
            }
            if (pass_id == null or fail_id == null) {
                std.log.warn("Python discovery: {d} controllers, {d} items, {d} profiles", .{ service.controllers.count(), service.collection.items.count(), service.profiles.profiles.items.len });
                for (service.collection.items.values()) |item| std.log.warn("Python discovered test: {s}", .{item.label});
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "python") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    if (channel.model.content.len > 0) std.log.warn("Python output ({s}): {s}", .{ channel.descriptor.id, channel.model.content[0..@min(channel.model.content.len, 16384)] });
                }
            }
            try std.testing.expect(opened);
            try std.testing.expect(pass_id != null and fail_id != null);
            try std.testing.expect(service.profiles.profiles.items.len > 0);
            if (select_module) {
                // pytest's project adapter can replace its root during the
                // interpreter change. Run the discovered module through the
                // real Test Explorer action rather than requesting the
                // synthetic controller root. The unittest fixture separately
                // exercises Run All, and both require real pass/fail states.
                const parent = @import("../../contrib/testing/common/testId.zig").parent(pass_id.?) orelse return error.MissingPythonTestModule;
                try std.testing.expectEqualStrings(parent, @import("../../contrib/testing/common/testId.zig").parent(fail_id.?) orelse return error.MissingPythonTestModule);
                const view = wb.testing_contribution.view;
                const node = view.projection.nodes.get(parent) orelse return error.MissingPythonTestModule;
                var ancestor = @import("../../contrib/testing/common/testId.zig").parent(parent);
                while (ancestor) |id| : (ancestor = @import("../../contrib/testing/common/testId.zig").parent(id)) {
                    const branch = view.projection.nodes.get(id) orelse return error.MissingPythonTestModule;
                    _ = try view.tree.setCollapsed(branch, false, false);
                }
                view.tree.view.setSelectionNode(try view.tree.model.getNode(node));
                try std.testing.expectEqual(node, view.tree.view.selectedElement().?);
                try wb.commands.execute("testing.runSelected");
            } else {
                try wb.commands.execute("testing.runAll");
            }
            const run_deadline = time_compat.milliTimestamp(io) + 45_000;
            while (time_compat.milliTimestamp(io) < run_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (service.results.runs.count() > 0 and service.results.runs.values()[service.results.runs.count() - 1].completed_at != null) break;
                time_compat.sleepMillis(io, 10);
            }
            const State = @import("../../contrib/testing/common/testTypes.zig").TestResultState;
            if (service.results.stateById(pass_id.?) != .passed or service.results.stateById(fail_id.?) != .failed) {
                std.log.warn("Python run state: {d} runs, expected IDs {s} / {s}", .{ service.results.runs.count(), pass_id.?, fail_id.? });
                for (service.results.runs.values()) |run| {
                    std.log.warn("Python run {s}: completed {any}, {d} tasks, {d} items", .{ run.id, run.completed_at, run.tasks.items.len, run.items.count() });
                    for (run.items.values()) |item| std.log.warn("Python result {s}: {s}", .{ item.id, @tagName(item.computed) });
                    for (run.tasks.items) |task| std.log.warn("Python run output: {s}", .{task.output.items});
                }
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "python") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const content = channel.model.content;
                    if (content.len > 0) std.log.warn("Python output ({s}): {s}", .{ channel.descriptor.id, content[content.len -| 24_000..] });
                }
            }
            try std.testing.expectEqual(State.passed, service.results.stateById(pass_id.?));
            try std.testing.expectEqual(State.failed, service.results.stateById(fail_id.?));
            try verifyTestResultsPanel(wb, fail_id.?);
        }

        fn verifyPythonEnvironmentViews(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const point = &host.views_extension_point.?;
            const project = point.getTreeView("python-projects") orelse return error.MissingPythonProjectsView;
            const managers = point.getTreeView("env-managers") orelse return error.MissingEnvironmentManagersView;
            const deadline = time_compat.milliTimestamp(io) + 30_000;
            const context = host.services.context_keys;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const has_python = context.getValue("python-envs.workspaceHasPython");
                if (has_python == .boolean and has_python.boolean and project.provider != null and managers.provider != null) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(project.provider != null and managers.provider != null);
            try wb.commands.execute("env-managers.focus");
            const tree_deadline = time_compat.milliTimestamp(io) + 30_000;
            while (time_compat.milliTimestamp(io) < tree_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (project.body_visible and managers.body_visible and project.tree.count() > 0 and managers.tree.count() > 0 and !project.tree.hasPending() and !managers.tree.hasPending()) break;
                time_compat.sleepMillis(io, 10);
            }
            if (project.tree.count() == 0 or managers.tree.count() == 0) std.log.warn("Python environments: projects {d}, managers {d}, visible {} {}", .{ project.tree.count(), managers.tree.count(), project.body_visible, managers.body_visible });
            try std.testing.expect(project.body_visible and managers.body_visible);
            try std.testing.expect(project.tree.count() > 0 and managers.tree.count() > 0);
            var iterator = managers.items.valueIterator();
            while (iterator.next()) |item| std.log.info("Python environment manager: {s}", .{item.*.data.label});
        }

        test "Gallery integration: Python discovers and executes real unittest tests" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("ms-python.python", "test_probe.py", "import unittest\n\nclass Probe(unittest.TestCase):\n    def test_pass(self):\n        self.assertEqual(1, 1)\n    def test_fail(self):\n        self.assertEqual(1, 2)\n", null, "{\"python.defaultInterpreterPath\":\"python\",\"python.testing.unittestEnabled\":true,\"python.testing.pytestEnabled\":false,\"python.useEnvironmentsExtension\":true}", .{ .enabled_extensions = &.{ "ms-python.python", "ms-python.vscode-python-envs" } }, &.{}, verifyPythonTests);
        }

        fn preparePythonPytestWorkspace(a: Allocator, io: Io, workspace: []const u8) !void {
            try runGalleryTool(a, io, workspace, &.{ "python", "-m", "venv", ".venv" });
            const python = try std.fs.path.join(a, &.{ workspace, ".venv", if (@import("builtin").os.tag == .windows) "Scripts" else "bin", if (@import("builtin").os.tag == .windows) "python.exe" else "python" });
            defer a.free(python);
            // Explicit transitive pins keep the fixture independent of latest
            // PyPI package updates. The environment belongs to the fixture.
            try runGalleryTool(a, io, workspace, &.{ python, "-m", "pip", "install", "--disable-pip-version-check", "--no-deps", "pytest==9.0.1", "iniconfig==2.1.0", "packaging==25.0", "pluggy==1.6.0", "pygments==2.19.2", "colorama==0.4.6", "exceptiongroup==1.3.0", "tomli==2.3.0" });
        }

        fn verifyPythonPytest(host: *Extensions, wb: *terminal_window_type) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            try verifyPythonEnvironmentViews(host, wb);
            const Result = struct {
                done: bool = false,
                success: bool = false,
                fn reply(context: *anyopaque, response: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.done = true;
                    self.success = response != .err;
                    if (response == .err) std.log.warn("Python interpreter selection failed: {s}: {s}", .{ response.err.name, response.err.message });
                }
            };
            var selection: Result = .{};
            // The user-facing command is contributed by the real extension;
            // await its promise so subsequent test/run commands cannot race
            // interpreter selection.
            const command_deadline = time_compat.milliTimestamp(io) + 60_000;
            while (!host.commands_actor.?.registrations.contains("python.setInterpreter") and time_compat.milliTimestamp(io) < command_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            _ = wb.commands.get("python.setInterpreter") orelse return error.MissingInterpreterCommand;
            try std.testing.expectEqualStrings("Select Interpreter", wb.commands.getRegistration("python.setInterpreter").?.descriptor.title);
            const command_source = wb.commands.source();
            const command_picks = try command_source.get_picks(command_source.context, a);
            defer a.free(command_picks);
            try std.testing.expect(for (command_picks) |pick| {
                if (std.mem.eql(u8, pick.command_id, "python.setInterpreter")) break true;
            } else false);
            const selection_request = try host.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "python.setInterpreter" } }}, null, .{ .context = &selection, .callback = Result.reply });
            defer if (!selection.done) host.host.rpc.cancel(selection_request);
            const picker = wb.quick_access.inputService().pickerRef();
            const deadline = time_compat.milliTimestamp(io) + 45_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const available = for (picker.items.items) |item| {
                    if (item == .item and (std.ascii.findIgnoreCase(item.item.label, ".venv") != null or std.ascii.findIgnoreCase(item.item.description, ".venv") != null or std.ascii.findIgnoreCase(item.item.detail, ".venv") != null)) break true;
                } else false;
                if (picker.isVisible() and available and !picker.busy) break;
                if (selection.done and !picker.isVisible()) break;
                time_compat.sleepMillis(io, 10);
            }
            if (!picker.isVisible()) {
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "python") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const content = channel.model.content;
                    if (content.len > 0) std.log.warn("Python output ({s}): {s}", .{ channel.descriptor.id, content[content.len -| 16_000..] });
                }
                return error.MissingInterpreterPicker;
            }
            const selected = for (picker.items.items, 0..) |item, index| {
                if (item == .item and (std.ascii.findIgnoreCase(item.item.label, ".venv") != null or std.ascii.findIgnoreCase(item.item.description, ".venv") != null or std.ascii.findIgnoreCase(item.item.detail, ".venv") != null)) break index;
            } else {
                for (picker.items.items) |item| if (item == .item) std.log.warn("Interpreter: {s} — {s} — {s}", .{ item.item.label, item.item.description, item.item.detail });
                return error.MissingVirtualEnvironment;
            };
            picker.setActiveIndex(selected);
            picker.accept();
            const selection_deadline = time_compat.milliTimestamp(io) + 30_000;
            while (!selection.done and time_compat.milliTimestamp(io) < selection_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(selection.done and selection.success);
            // The extension's registered Run Python File command must launch
            // the selected interpreter through the native terminal API.
            try wb.commands.execute("python.execInTerminal");
            const output_path = try std.fs.path.join(a, &.{ wb.workspaceFolderPath().?, "gallery-python-run.txt" });
            defer a.free(output_path);
            const run_deadline = time_compat.milliTimestamp(io) + 45_000;
            while (time_compat.milliTimestamp(io) < run_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                try driveGalleryTerminal(wb);
                if (std.Io.Dir.cwd().access(io, output_path, .{})) |_| break else |_| {}
                time_compat.sleepMillis(io, 10);
            }
            const prefix = try std.Io.Dir.cwd().readFileAlloc(io, output_path, a, .limited(4096));
            defer a.free(prefix);
            try std.testing.expect(std.mem.endsWith(u8, prefix, ".venv"));
            try verifyPythonTestRun(host, wb, true);
        }

        test "Gallery integration: Python selects a real venv, runs a file and executes pytest" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflowWithPaths("ms-python.python", "test_probe.py", "import pathlib\nimport sys\n\ndef test_pass():\n    assert 1 == 1\n\ndef test_fail():\n    assert 1 == 2\n\nif __name__ == '__main__':\n    pathlib.Path(__file__).with_name('gallery-python-run.txt').write_text(sys.prefix)\n", null, "{\"python.defaultInterpreterPath\":\"${workspaceFolder}/.venv\",\"python.testing.unittestEnabled\":false,\"python.testing.pytestEnabled\":true,\"python.useEnvironmentsExtension\":true}", .{ .enabled_extensions = &.{ "ms-python.python", "ms-python.vscode-python-envs" } }, &.{
                // Interpreter selection persists workspace settings. Creating
                // the settings file during pytest caused the extension to
                // rediscover and replace the very IDs being reported by the
                // running process, leaving real results marked skipped. Use
                // an existing settings file and the explicit Refresh action.
                .{ .path = ".minecode/settings.json", .contents = "{\"python.testing.autoTestDiscoverOnSaveEnabled\":false}\n" },
            }, verifyPythonPytest, &.{}, preparePythonPytestWorkspace);
        }

        test "Gallery integration: Gleam language server publishes a real type diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("gleam.gleam", "src/gallery_probe.gleam", "pub fn main() -> Int { \"bad\" }\n", "Type mismatch", "{}", .{}, &.{
                .{ .path = "gleam.toml", .contents = "name = \"gallery_probe\"\nversion = \"1.0.0\"\ntarget = \"javascript\"\n" },
            }, null);
        }

        fn verifyGleamLocalWorkspace(host: *Extensions, wb: *terminal_window_type) !void {
            const editor = wb.activeTab().?.editor;
            const position = try gallerySymbolPosition(editor.model, 12, "register_element");
            wb.layout_api.layout();
            expectGalleryHover(wb, position, "Nil") catch |err| {
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "gleam.gleam") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const output = channel.model.content;
                    if (output.len > 0) std.log.warn("Gleam output: {s}", .{output[output.len -| 8192..]});
                }
                return err;
            };
            try expectGalleryCompletion(wb, Position.init(position.lineNumber, position.column + 8), "shadow_root.register_element");
            try expectGalleryDefinition(wb, position, "/src/components/shadow_root.gleam");
        }

        test "Gleam local workspace: completion and cross-module navigation" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const path = std.c.getenv("MINECODE_GLEAM_WORKSPACE") orelse return error.SkipZigTest;
            try verifyGalleryWorkflowInWorkspace("gleam.gleam", "src/visitor_client.gleam", "", null, "{}", .{}, &.{}, verifyGleamLocalWorkspace, &.{}, null, std.mem.span(path));
        }

        test "Gallery integration: Elm language server checks an actual Elm project" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("Elmtooling.elm-ls-vscode", "src/Main.elm", "module Main exposing (value)\n\nvalue : Int\nvalue = \"bad\"\n", "Type mismatch error.", "{\"elmLS.skipInstallPackageConfirmation\":true}", .{}, &.{
                .{ .path = "elm.json", .contents = "{\"type\":\"application\",\"source-directories\":[\"src\"],\"elm-version\":\"0.19.2\",\"dependencies\":{\"direct\":{\"elm/core\":\"1.0.5\",\"elm/json\":\"1.1.3\"},\"indirect\":{}},\"test-dependencies\":{\"direct\":{},\"indirect\":{}}}" },
            }, null);
        }

        fn verifyElmLocalWorkspace(host: *Extensions, wb: *terminal_window_type) !void {
            const editor = wb.activeTab().?.editor;
            const position = try gallerySymbolPosition(editor.model, 58, "formatTime");
            wb.layout_api.layout();
            expectGalleryHover(wb, position, "Posix") catch |err| {
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "elmtooling.elm-ls-vscode") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const output = channel.model.content;
                    if (output.len > 0) std.log.warn("Elm output: {s}", .{output[output.len -| 8192..]});
                }
                return err;
            };
            try expectGalleryCompletion(wb, Position.init(position.lineNumber, position.column + 6), "formatTime");
            try expectGalleryDefinition(wb, position, "/src/Utils.elm");
        }

        test "Elm local workspace: completion and cross-module navigation" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const path = std.c.getenv("MINECODE_ELM_WORKSPACE") orelse return error.SkipZigTest;
            try verifyGalleryWorkflowInWorkspace("Elmtooling.elm-ls-vscode", "src/DropFile.elm", "", null, "{\"elmLS.skipInstallPackageConfirmation\":true}", .{}, &.{}, verifyElmLocalWorkspace, &.{}, null, std.mem.span(path));
        }

        fn verifyClangdViews(host: *Extensions, workbench: *terminal_window_type) !void {
            const point = &host.views_extension_point.?;
            const views = [_][]const u8{ "clangd.typeHierarchyView", "clangd.memoryUsage", "clangd.ast" };
            const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                const ready = for (views) |id| {
                    if (point.getTreeView(id) == null or point.getTreeView(id).?.provider == null) break false;
                } else true;
                if (ready) break;
                time_compat.sleepMillis(std.testing.io, 5);
            }
            for (views) |id| try std.testing.expect(point.getTreeView(id).?.provider != null);
            try host.host.executeContributedCommand("clangd.memoryUsage", &.{});
            const memory = point.getTreeView("clangd.memoryUsage").?;
            const context_keys = host.services.context_keys;
            const context_deadline = time_compat.milliTimestamp(std.testing.io) + 15_000;
            while (time_compat.milliTimestamp(std.testing.io) < context_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                const value = context_keys.getValue("clangd.memoryUsage.hasData");
                if (value == .boolean and value.boolean) break;
                time_compat.sleepMillis(std.testing.io, 5);
            }
            const has_data = context_keys.getValue("clangd.memoryUsage.hasData");
            try std.testing.expect(has_data == .boolean and has_data.boolean);
            // The real command makes the Explorer section available, but
            // does not itself open it. Execute the registered view focus action.
            try workbench.commands.execute("clangd.memoryUsage.focus");
            const memory_deadline = time_compat.milliTimestamp(std.testing.io) + 15_000;
            while (time_compat.milliTimestamp(std.testing.io) < memory_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (memory.body_visible and memory.tree.count() > 0 and !memory.tree.hasPending()) break;
                time_compat.sleepMillis(std.testing.io, 5);
            }
            try std.testing.expect(memory.body_visible);
            try std.testing.expect(memory.tree.count() > 0);
        }

        test "Gallery integration: Clangd language server publishes a real C++ diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("llvm-vs-code-extensions.vscode-clangd", "src/main.cpp", "int main() { return unknown_symbol; }\n", "undeclared identifier", "{\"clangd.path\":\"clangd\",\"clangd.checkUpdates\":false}", .{}, &.{
                .{ .path = "compile_flags.txt", .contents = "-std=c++17\n" },
            }, verifyClangdViews);
        }

        fn verifyGoLanguage(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const editor = wb.activeTab().?.editor;
            const model = editor.model;
            const features = wb.language_extensions.features.?;
            const position = try gallerySymbolPosition(model, 4, "Double");
            wb.layout_api.layout();
            try expectGalleryHover(wb, position, "Double");
            const styling_deadline = time_compat.milliTimestamp(io) + 30_000;
            while (!model.hasSomeSemanticTokens() and time_compat.milliTimestamp(io) < styling_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(model.hasSomeSemanticTokens());
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const CompletionProbe = struct {
                complete: bool = false,
                found: bool = false,
                fn ready(context: *anyopaque, _: *anyopaque, result: anyerror!@import("../../../editor/common/languages/completion.zig").CompletionList) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.complete = true;
                    if (result) |list| {
                        defer list.dispose();
                        for (list.items) |item| if (std.mem.eql(u8, item.label, "Double")) {
                            self.found = true;
                        };
                    } else |_| {}
                }
            };
            var probe: CompletionProbe = .{};
            const providers = try features.completion_provider.ordered(a, model, false);
            const start = try gallerySymbolPosition(model, 5, "Doub");
            var pending: ?@import("../../../editor/common/languages/completion.zig").CompletionRequest = null;
            for (providers) |provider| if (provider.provide_completion_items_deferred) |request| {
                pending = try request(provider.context, a, model.interface(), Position.init(start.lineNumber, start.column + 4), .{}, .None);
                if (pending != null) break;
            };
            const request = pending orelse return error.GoCompletionMissing;
            defer request.cancel(request.context);
            request.on_complete(request.context, &probe, CompletionProbe.ready);
            const completion_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (!probe.complete and time_compat.milliTimestamp(io) < completion_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(probe.complete and probe.found);
            try editor.setCursorPosition(try gallerySymbolPosition(model, 4, "21"));
            try wb.commands.execute("editor.action.triggerParameterHints");
            const ParameterHintsController = @import("../../../editor/contrib/parameterHints/browser/parameterHints.zig").ParameterHintsController;
            const hints = editor.getInstantiatedContribution(ParameterHintsController).?;
            const hints_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (hints.model.hints() == null and time_compat.milliTimestamp(io) < hints_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            const signature = (hints.model.hints() orelse return error.GoSignatureMissing).signatures[0].label;
            try std.testing.expect(std.mem.indexOf(u8, signature, "n int") != null);
            try wb.commands.execute("closeParameterHints");
            try expectGalleryDefinition(wb, position, "/tools/math.go");
            const library = wb.activeTab().?.editor;
            // Exercise inlay hints in the valid library package. gopls may
            // omit hints for the intentionally ill-typed diagnostic fixture.
            wb.layout_api.layout();
            const inlay_position = try gallerySymbolPosition(library.model, 3, "Double");
            try expectGalleryHover(wb, inlay_position, "Double");
            const InlayController = @import("../../../editor/contrib/inlayHints/browser/inlayHintsController.zig").InlayHintsController;
            // Inlay hints are registered AfterFirstRender. Paint the newly
            // opened editor and dispatch the deferred contribution callback.
            try paintRepositoryEditor(wb);
            const inlay_deadline = time_compat.milliTimestamp(io) + 30_000;
            while (library.getInstantiatedContribution(InlayController) == null and time_compat.milliTimestamp(io) < inlay_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            const inlay = library.getInstantiatedContribution(InlayController) orelse return error.GoInlayContributionMissing;
            while (inlay.parts.len == 0 and time_compat.milliTimestamp(io) < inlay_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(inlay.parts.len > 0);
            try std.testing.expect(std.mem.indexOf(u8, (try library.viewLineData(3)).content, "n:") != null);

            try wb.openPath(editor.path);
            try editor.setCursorPosition(position);
            try wb.commands.execute("editor.action.rename");
            const RenameController = @import("../../../editor/contrib/rename/browser/rename.zig").RenameController;
            const rename = editor.getInstantiatedContribution(RenameController).?;
            const rename_deadline = time_compat.milliTimestamp(io) + 20_000;
            while (!rename.widget.visible and time_compat.milliTimestamp(io) < rename_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(rename.widget.visible);
            try std.testing.expectEqualStrings("Double", rename.widget.input.getValue());
            try rename.widget.input.setValue("Twice");
            try wb.commands.execute("acceptRenameInput");
            const edit_deadline = time_compat.milliTimestamp(io) + 20_000;
            while (rename.state != .idle and time_compat.milliTimestamp(io) < edit_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(try lineContains(model, 4, "tools.Twice(21)"));
            try std.testing.expect(try lineContains(library.model, 2, "Twice(n int)"));
            try editor.formatDocument();
            const format_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (model.getLineLength(2) != 0 and time_compat.milliTimestamp(io) < format_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try expectLine(model, 2, "");
            try wb.commands.execute("editor.action.organizeImports");
            const imports_deadline = time_compat.milliTimestamp(io) + 20_000;
            var imports_fixed = false;
            while (!imports_fixed and time_compat.milliTimestamp(io) < imports_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                var content = try model.getValue(.LF, false);
                defer content.deinit();
                imports_fixed = std.mem.indexOf(u8, content.items, "\"strings\"") != null;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(imports_fixed);
            const point = &host.views_extension_point.?;
            const context = host.services.context_keys;
            for ([_]struct { id: []const u8, key: []const u8 }{ .{ .id = "go.explorer", .key = "go.showExplorer" }, .{ .id = "go.package.outline", .key = "go.showPackageOutline" } }) |entry| {
                const deadline = time_compat.milliTimestamp(io) + 30_000;
                while (time_compat.milliTimestamp(io) < deadline) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    const enabled = context.getValue(entry.key);
                    if (point.getTreeView(entry.id)) |tree| {
                        if (tree.provider != null and enabled == .boolean and enabled.boolean) break;
                    }
                    time_compat.sleepMillis(io, 10);
                }
                const tree_view = point.getTreeView(entry.id) orelse return error.GoTreeViewMissing;
                try std.testing.expect(tree_view.provider != null);
                try wb.commands.execute(try std.fmt.allocPrint(a, "{s}.focus", .{entry.id}));
                const tree_deadline = time_compat.milliTimestamp(io) + 20_000;
                while (time_compat.milliTimestamp(io) < tree_deadline) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    if (tree_view.body_visible and tree_view.tree.count() > 0 and !tree_view.tree.hasPending()) break;
                    time_compat.sleepMillis(io, 10);
                }
                try std.testing.expect(tree_view.body_visible and tree_view.tree.count() > 0);
            }
        }

        test "Gallery integration: Go extension publishes a real gopls type diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("golang.Go", "main.go", "package main\nimport \"example.com/galleryprobe/tools\"\nfunc answer() int { return \"bad\" }\nfunc use() int { return tools.Double(21) }\nfunc completion() { _ = tools.Doub }\nfunc main() { _ = strings.ToUpper(\"hello\") }\n", "cannot use", "{\"go.useLanguageServer\":true,\"go.toolsManagement.autoUpdate\":false,\"go.toolsManagement.checkForUpdates\":\"off\",\"gopls\":{\"semanticTokens\":true},\"go.inlayHints.parameterNames\":true,\"editor.semanticHighlighting.enabled\":true}", .{}, &.{
                .{ .path = "go.mod", .contents = "module example.com/galleryprobe\n\ngo 1.24.2\n" },
                .{ .path = "tools/math.go", .contents = "package tools\nfunc Double(n int) int { return n * 2 }\nfunc Example() int { return Double(21) }\n" },
            }, verifyGoLanguage);
        }

        fn verifyGoTests(host: *Extensions, wb: *terminal_window_type) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const service = &wb.testing_service;
            const State = @import("../../contrib/testing/common/testTypes.zig").TestResultState;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            var opened = false;
            var pass_id: ?[]const u8 = null;
            var fail_id: ?[]const u8 = null;
            var bench_id: ?[]const u8 = null;
            const discovery_deadline = time_compat.milliTimestamp(io) + 60_000;
            while (time_compat.milliTimestamp(io) < discovery_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (!opened and service.controllers.count() > 0) {
                    opened = try wb.showActivityById("workbench.view.extension.test");
                    if (opened) try wb.commands.execute("testing.refreshTests");
                }
                if (service.refreshing_count == 0) for (service.collection.items.values()) |item| {
                    if (pass_id == null and std.mem.eql(u8, item.label, "TestPassing")) pass_id = try scratch.dupe(u8, item.id);
                    if (fail_id == null and std.mem.eql(u8, item.label, "TestFailing")) fail_id = try scratch.dupe(u8, item.id);
                    if (bench_id == null and std.mem.eql(u8, item.label, "BenchmarkDouble")) bench_id = try scratch.dupe(u8, item.id);
                };
                if (opened and pass_id != null and fail_id != null and bench_id != null and service.profiles.profiles.items.len > 0) break;
                time_compat.sleepMillis(io, 10);
            }
            if (pass_id == null or fail_id == null or bench_id == null) {
                std.log.warn("Go discovery: {d} controllers, {d} items, {d} profiles", .{ service.controllers.count(), service.collection.items.count(), service.profiles.profiles.items.len });
                for (service.collection.items.values()) |item| std.log.warn("Go discovered test: {s}", .{item.label});
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "golang.go") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    if (channel.model.content.len > 0) std.log.warn("Go output ({s}): {s}", .{ channel.descriptor.id, channel.model.content[0..@min(channel.model.content.len, 16384)] });
                }
            }
            try std.testing.expect(opened and pass_id != null and fail_id != null and bench_id != null);
            try std.testing.expect(service.profiles.profiles.items.len > 0);
            try wb.commands.execute("testing.runAll");
            const run_deadline = time_compat.milliTimestamp(io) + 90_000;
            while (time_compat.milliTimestamp(io) < run_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (service.results.runs.count() > 0 and service.results.runs.values()[service.results.runs.count() - 1].completed_at != null) break;
                time_compat.sleepMillis(io, 10);
            }
            if (service.results.stateById(pass_id.?) != .passed or service.results.stateById(fail_id.?) != .failed or service.results.stateById(bench_id.?) != .passed) {
                for (service.results.runs.values()) |run| {
                    std.log.warn("Go run {s}: completed {any}, {d} tasks, {d} items", .{ run.id, run.completed_at, run.tasks.items.len, run.items.count() });
                    for (run.items.values()) |item| std.log.warn("Go result {s}: {s}", .{ item.id, @tagName(item.computed) });
                    for (run.tasks.items) |task| std.log.warn("Go run output: {s}", .{task.output.items});
                }
            }
            try std.testing.expectEqual(State.passed, service.results.stateById(pass_id.?));
            try std.testing.expectEqual(State.failed, service.results.stateById(fail_id.?));
            try std.testing.expectEqual(State.passed, service.results.stateById(bench_id.?));
            try verifyTestResultsPanel(wb, fail_id.?);
            try wb.commands.execute("testing.reRunFailedFromLastRun");
            const rerun_deadline = time_compat.milliTimestamp(io) + 90_000;
            while (time_compat.milliTimestamp(io) < rerun_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (service.results.runs.count() >= 2 and service.results.runs.values()[service.results.runs.count() - 1].completed_at != null) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(service.results.runs.count() >= 2);
            const rerun = service.results.runs.values()[service.results.runs.count() - 1];
            try std.testing.expect(rerun.completed_at != null);
            try std.testing.expectEqual(State.failed, rerun.items.get(fail_id.?).?.computed);
            if (rerun.items.get(pass_id.?)) |item| try std.testing.expect(item.computed != .passed);
            if (rerun.items.get(bench_id.?)) |item| try std.testing.expect(item.computed != .passed);
            // Create a new source file only in the disposable fixture. The
            // extension discovers its test through normal workspace/editor
            // events, and its own runner must honor a Test Explorer cancel.
            const workspace = wb.workspaceFolderPath().?;
            var dir = try std.Io.Dir.cwd().openDir(io, workspace, .{});
            defer dir.close(io);
            try dir.writeFile(io, .{ .sub_path = "slow_test.go", .data = "package probe\nimport (\"testing\"; \"time\")\nfunc TestSlow(t *testing.T) { t.Log(\"gallery cancellation started\"); time.Sleep(30*time.Second) }\n" });
            try wb.openPath(try std.fs.path.join(scratch, &.{ workspace, "slow_test.go" }));
            try std.testing.expect(try wb.showActivityById("workbench.view.extension.test"));
            try wb.commands.execute("testing.refreshTests");
            var slow_id: ?[]const u8 = null;
            const slow_deadline = time_compat.milliTimestamp(io) + 60_000;
            while (time_compat.milliTimestamp(io) < slow_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (service.refreshing_count == 0) for (service.collection.items.values()) |item| {
                    if (std.mem.eql(u8, item.label, "TestSlow")) slow_id = try scratch.dupe(u8, item.id);
                };
                if (slow_id != null) break;
                time_compat.sleepMillis(io, 10);
            }
            const selected = slow_id orelse return error.GoSlowTestMissing;
            try selectGalleryTest(wb, selected);
            const before_cancel = service.results.runs.count();
            try wb.testing_contribution.view.runAction("testing.runSelected");
            const start_deadline = time_compat.milliTimestamp(io) + 60_000;
            while (time_compat.milliTimestamp(io) < start_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (service.results.runs.count() > before_cancel and service.results.stateById(selected) == .running) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expectEqual(State.running, service.results.stateById(selected));
            try wb.commands.execute("testing.cancelRun");
            const cancel_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (time_compat.milliTimestamp(io) < cancel_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (service.results.runs.values()[service.results.runs.count() - 1].completed_at != null) break;
                time_compat.sleepMillis(io, 10);
            }
            const canceled = service.results.runs.values()[service.results.runs.count() - 1];
            try std.testing.expect(canceled.completed_at != null);
            try std.testing.expect(service.results.stateById(selected) != .passed);
            // Select the real extension's non-default CPU profile using
            // the Testing view's Run Using Profile action.
            try selectGalleryTest(wb, pass_id.?);
            const before_profile = service.results.runs.count();
            try wb.commands.execute("testing.runUsing");
            const picker = wb.quick_access.inputService().pickerRef();
            const profile_index = for (picker.items.items, 0..) |item, index| {
                if (item == .item and std.mem.eql(u8, item.item.label, "Go (Profile)")) break index;
            } else return error.GoProfileMissing;
            picker.setActiveIndex(profile_index);
            picker.accept();
            const profile_deadline = time_compat.milliTimestamp(io) + 90_000;
            while (time_compat.milliTimestamp(io) < profile_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (service.results.runs.count() > before_profile and service.results.runs.values()[service.results.runs.count() - 1].completed_at != null) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(service.results.runs.count() > before_profile);
            const profile_run = service.results.runs.values()[service.results.runs.count() - 1];
            try std.testing.expect(profile_run.completed_at != null);
            try std.testing.expectEqual(State.passed, profile_run.items.get(pass_id.?).?.computed);
            const context = host.services.context_keys;
            const profile_view_deadline = time_compat.milliTimestamp(io) + 20_000;
            while (time_compat.milliTimestamp(io) < profile_view_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const has_profiles = context.getValue("go.hasProfiles");
                if (has_profiles == .boolean and has_profiles.boolean) break;
                time_compat.sleepMillis(io, 10);
            }
            const has_profiles = context.getValue("go.hasProfiles");
            try std.testing.expect(has_profiles == .boolean and has_profiles.boolean);
            const profiles = host.views_extension_point.?.getTreeView("go.test.profile") orelse return error.GoProfileViewMissing;
            try wb.commands.execute("go.test.profile.focus");
            const view_deadline = time_compat.milliTimestamp(io) + 20_000;
            while (time_compat.milliTimestamp(io) < view_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (profiles.body_visible and profiles.tree.count() > 0 and !profiles.tree.hasPending()) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(profiles.body_visible and profiles.tree.count() > 0);
            // Go's own Run Test CodeLens uses the extension's legacy runner,
            // separate from the TestController profile just exercised.
            try wb.openPath(try std.fs.path.join(scratch, &.{ workspace, "probe_test.go" }));
            const editor = wb.activeTab().?.editor;
            // Reopening the retained test model can expose an earlier empty
            // CodeLens result. A fixture edit drives the actual model event.
            try editor.setCursorPosition(Position.init(editor.model.getLineCount(), 1));
            try editor.insertText("// Refresh test lenses\n");
            try editor.setCursorPosition(try gallerySymbolPosition(editor.model, 3, "TestPassing"));
            const Lens = @import("../../../editor/contrib/codelens/browser/codelensController.zig").CodeLensContribution;
            const lens = editor.getContribution(Lens) orelse return error.GoCodeLensMissing;
            const lens_deadline = time_compat.milliTimestamp(io) + 40_000;
            var lens_selected = false;
            while (time_compat.milliTimestamp(io) < lens_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (!picker.isVisible() and lens.enabled and lens.model != null) try wb.commands.execute("codelens.showLensesInCurrentLine");
                if (picker.isVisible()) for (picker.items.items, 0..) |item, index| {
                    if (item == .item and std.ascii.findIgnoreCase(item.item.label, "run test") != null) {
                        picker.setActiveIndex(index);
                        picker.accept();
                        lens_selected = true;
                        break;
                    }
                };
                if (lens_selected) break;
                time_compat.sleepMillis(io, 10);
            }
            if (!lens_selected) {
                std.log.warn("Go CodeLens: enabled={}, registry={}, picker={}", .{ lens.enabled, wb.language_extensions.features.?.code_lens_provider.has(editor.model), picker.isVisible() });
                if (lens.model) |loaded| for (loaded.lenses.items) |entry| {
                    std.log.warn("Go lens at line {d}: {s}", .{ entry.symbol.range.startLineNumber, if (entry.symbol.command) |command| command.title else "unresolved" });
                };
                for (picker.items.items) |item| if (item == .item) std.log.warn("Go lens picker: {s}", .{item.item.label});
            }
            try std.testing.expect(lens_selected);
            const lens_run_deadline = time_compat.milliTimestamp(io) + 60_000;
            var lens_passed = false;
            while (time_compat.milliTimestamp(io) < lens_run_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "golang.go") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const content = channel.model.content;
                    if (std.mem.indexOf(u8, content, "Running tool:") != null and std.mem.indexOf(u8, content, "TestPassing") != null and (std.mem.indexOf(u8, content, "PASS") != null or std.mem.indexOf(u8, content, "ok  ") != null)) lens_passed = true;
                }
                if (lens_passed) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(lens_passed);
        }

        fn selectGalleryTest(wb: *terminal_window_type, id: []const u8) !void {
            const view = wb.testing_contribution.view;
            const test_id = @import("../../contrib/testing/common/testId.zig");
            var parent = test_id.parent(id);
            while (parent) |parent_id| : (parent = test_id.parent(parent_id)) {
                if (view.projection.nodes.get(parent_id)) |node| _ = try view.tree.setCollapsed(node, false, false);
            }
            const element = view.projection.nodes.get(id) orelse return error.GalleryTestMissing;
            view.tree.view.setSelectionNode(try view.tree.model.getNode(element));
            try std.testing.expectEqualStrings(id, view.tree.view.selectedElement().?.id);
        }

        test "Gallery integration: Go extension discovers and runs real tests and benchmarks" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("golang.Go", "probe_test.go", "package probe\nimport \"testing\"\nfunc TestPassing(t *testing.T) { if Double(21) != 42 { t.Fatal(\"incorrect answer\") } }\nfunc TestFailing(t *testing.T) { t.Fatal(\"intentional gallery failure\") }\nfunc BenchmarkDouble(b *testing.B) { for i := 0; i < b.N; i++ { _ = Double(i) } }\n", null, "{\"go.useLanguageServer\":true,\"go.toolsManagement.autoUpdate\":false,\"go.toolsManagement.checkForUpdates\":\"off\",\"go.testExplorer.enable\":true,\"go.testExplorer.alwaysRunBenchmarks\":true,\"go.enableCodeLens\":{\"runtest\":true}}", .{}, &.{
                .{ .path = "go.mod", .contents = "module example.com/galleryprobe\n\ngo 1.24.2\n" },
                .{ .path = "probe.go", .contents = "package probe\nfunc Double(n int) int { return n * 2 }\n" },
            }, verifyGoTests);
        }

        fn verifyGoLocalWorkspace(host: *Extensions, wb: *terminal_window_type) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const editor = wb.activeTab().?.editor;
            const model = editor.model;
            const position = try gallerySymbolPosition(model, 28, "onMainValue");
            try expectGalleryHover(wb, position, "onMainValue");
            // Actual project loading is asynchronous even after providers
            // are registered. Retry a real navigation request until ready.
            const navigation_deadline = time_compat.milliTimestamp(io) + 90_000;
            var navigated = false;
            while (time_compat.milliTimestamp(io) < navigation_deadline) {
                try editor.setCursorPosition(position);
                try std.testing.expect(runLspCommand(wb.extensionHostServices(), "editor.action.revealDefinition"));
                try waitNavigation(wb);
                const key = try std_uri.resourceKey(a, wb.activeTab().?.editor.model.uri());
                defer a.free(key);
                if (std.mem.endsWith(u8, key, "/loop.go")) {
                    navigated = true;
                    break;
                }
                try wb.openPath(editor.path);
                if (wb.quick_access.isOpen()) wb.quick_access.inputService().hide();
                const retry = time_compat.milliTimestamp(io) + 1000;
                while (time_compat.milliTimestamp(io) < retry) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    time_compat.sleepMillis(io, 10);
                }
            }
            try std.testing.expect(navigated);
            try wb.openPath(editor.path);
            const service = &wb.testing_service;
            const view = wb.testing_contribution.view;
            var selected: ?[]u8 = null;
            defer if (selected) |id| a.free(id);
            var opened = false;
            const discovery_deadline = time_compat.milliTimestamp(io) + 120_000;
            while (time_compat.milliTimestamp(io) < discovery_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (!opened and service.controllers.count() > 0) {
                    opened = try wb.showActivityById("workbench.view.extension.test");
                    if (opened) try wb.commands.execute("testing.refreshTests");
                }
                if (service.refreshing_count == 0) for (service.collection.items.values()) |item| {
                    if (selected == null and std.mem.eql(u8, item.label, "TestWindowActiveFollowsFocus")) selected = try a.dupe(u8, item.id);
                };
                if (opened and selected != null and service.profiles.profiles.items.len > 0) break;
                time_compat.sleepMillis(io, 10);
            }
            if (selected == null) {
                std.log.warn("mygo test discovery: {d} controllers, {d} items, {d} profiles", .{ service.controllers.count(), service.collection.items.count(), service.profiles.profiles.items.len });
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "golang.go") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    if (channel.model.content.len > 0) std.log.warn("Go output ({s}): {s}", .{ channel.descriptor.id, channel.model.content[channel.model.content.len -| 16384..] });
                }
                return error.MyGoTestMissing;
            }
            try std.testing.expect(opened);
            try selectGalleryTest(wb, selected.?);
            try view.runAction("testing.runSelected");
            const run_deadline = time_compat.milliTimestamp(io) + 180_000;
            while (time_compat.milliTimestamp(io) < run_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (service.results.runs.count() > 0 and service.results.runs.values()[service.results.runs.count() - 1].completed_at != null) break;
                time_compat.sleepMillis(io, 10);
            }
            const State = @import("../../contrib/testing/common/testTypes.zig").TestResultState;
            if (service.results.stateById(selected.?) != .passed) for (service.results.runs.values()) |run| {
                for (run.tasks.items) |task| std.log.warn("mygo test output: {s}", .{task.output.items});
            };
            try std.testing.expectEqual(State.passed, service.results.stateById(selected.?));
        }

        test "Go local workspace: mygo navigation and Testing Explorer" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const path = std.c.getenv("MINECODE_MYGO_WORKSPACE") orelse return error.SkipZigTest;
            try verifyGalleryWorkflowInWorkspace("golang.Go", "active_test.go", "", null, "{\"go.useLanguageServer\":true,\"go.toolsManagement.autoUpdate\":false,\"go.toolsManagement.checkForUpdates\":\"off\",\"go.testExplorer.enable\":true}", .{}, &.{}, verifyGoLocalWorkspace, &.{}, null, std.mem.span(path));
        }

        fn verifyGoProjectCommands(host: *Extensions, wb: *terminal_window_type) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const editor = wb.activeTab().?.editor;
            const model = editor.model;
            try expectGalleryHover(wb, try gallerySymbolPosition(model, 2, "Double"), "Double");
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            var command: ExtensionCommandProbe = .{ .allocator = scratch };
            const coverage_request = try command.start(host, wb, "go.test.coverage");
            defer if (!command.done) host.host.rpc.cancel(coverage_request);
            try command.wait(wb, 90_000);
            const coverage_deadline = time_compat.milliTimestamp(io) + 20_000;
            var covered = false;
            var uncovered = false;
            while (time_compat.milliTimestamp(io) < coverage_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const decorations = try model.getAllDecorations(0, false);
                defer a.free(decorations);
                for (decorations) |decoration| if (decoration.options.terminal_background) |color| {
                    if (color.r == 64 and color.g == 128 and color.b == 128) covered = true;
                    if (color.r == 128 and color.g == 64 and color.b == 64) uncovered = true;
                };
                if (covered and uncovered) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(covered and uncovered);
            const clear_request = try command.start(host, wb, "go.test.coverage");
            defer if (!command.done) host.host.rpc.cancel(clear_request);
            try command.wait(wb, 15_000);
            const clear_deadline = time_compat.milliTimestamp(io) + 10_000;
            var cleared = false;
            while (time_compat.milliTimestamp(io) < clear_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const decorations = try model.getAllDecorations(0, false);
                defer a.free(decorations);
                cleared = for (decorations) |decoration| {
                    if (decoration.options.terminal_background != null) break false;
                } else true;
                if (cleared) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(cleared);
            // The actual Go build commands log process completion from the
            // execFile callback, not just command registration or launch.
            for ([_]struct { command: []const u8, completed_with: []const u8 }{
                .{ .command = "go.build.package", .completed_with = "build -o" },
                .{ .command = "go.build.workspace", .completed_with = "build example.com/galleryprobe" },
            }) |build| {
                const build_request = try command.start(host, wb, build.command);
                defer if (!command.done) host.host.rpc.cancel(build_request);
                try command.wait(wb, 15_000);
                const deadline = time_compat.milliTimestamp(io) + 60_000;
                var finished = false;
                while (time_compat.milliTimestamp(io) < deadline) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    for (host.services.output_service.channels.items) |channel| {
                        if (std.ascii.findIgnoreCase(channel.descriptor.id, "golang.go") == null) continue;
                        channel.model.update(.Append, null) catch continue;
                        var lines = std.mem.splitScalar(u8, channel.model.content, '\n');
                        while (lines.next()) |line| {
                            if (std.mem.indexOf(u8, line, "Finished running tool:") != null and std.mem.indexOf(u8, line, build.completed_with) != null) finished = true;
                        }
                    }
                    if (finished) break;
                    time_compat.sleepMillis(io, 10);
                }
                try std.testing.expect(finished);
            }
            const tools_request = try command.start(host, wb, "go.locate.tools");
            defer if (!command.done) host.host.rpc.cancel(tools_request);
            try command.wait(wb, 30_000);
            const report = wb.activeTab().?.editor.model;
            try std.testing.expectEqualStrings("untitled", report.uri().scheme);
            var report_content = try report.getValue(.LF, false);
            defer report_content.deinit();
            try std.testing.expect(std.mem.indexOf(u8, report_content.items, "# Tools Configuration") != null);
            try std.testing.expect(std.mem.indexOf(u8, report_content.items, "gopls:") != null);
            try wb.openPath(editor.path);
            const restart_request = try command.start(host, wb, "go.languageserver.restart");
            defer if (!command.done) host.host.rpc.cancel(restart_request);
            try command.wait(wb, 60_000);
            try expectGalleryHover(wb, try gallerySymbolPosition(model, 2, "Double"), "Double");
            // Change go.mod and the call site via the editor, allowing the
            // real file watcher and language client to reload the module.
            const mod_path = try std.fs.path.join(scratch, &.{ wb.workspaceFolderPath().?, "go.mod" });
            try wb.openPath(mod_path);
            const mod_editor = wb.activeTab().?.editor;
            try mod_editor.setSelections(&.{Selection.init(1, 1, 1, mod_editor.model.getLineMaxColumn(1))});
            try mod_editor.insertText("module example.com/renamedprobe");
            try mod_editor.save();
            try wb.openPath(editor.path);
            try editor.setSelections(&.{Selection.init(1, 1, model.getLineCount(), model.getLineMaxColumn(model.getLineCount()))});
            try editor.insertText("package probe\nimport \"example.com/renamedprobe/sub\"\nfunc Double(n int) int { return sub.Twice(n) }\n");
            try editor.save();
            const navigation_deadline = time_compat.milliTimestamp(io) + 60_000;
            var navigated = false;
            while (time_compat.milliTimestamp(io) < navigation_deadline) {
                try editor.setCursorPosition(try gallerySymbolPosition(model, 3, "Twice"));
                try std.testing.expect(runLspCommand(wb.extensionHostServices(), "editor.action.revealDefinition"));
                try waitNavigation(wb);
                const key = try std_uri.resourceKey(a, wb.activeTab().?.editor.model.uri());
                defer a.free(key);
                if (std.mem.endsWith(u8, key, "/sub/math.go")) {
                    navigated = true;
                    break;
                }
                try wb.openPath(editor.path);
                if (wb.quick_access.isOpen()) wb.quick_access.inputService().hide();
                const retry = time_compat.milliTimestamp(io) + 1000;
                while (time_compat.milliTimestamp(io) < retry) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    time_compat.sleepMillis(io, 10);
                }
            }
            try std.testing.expect(navigated);
        }

        test "Gallery integration: Go extension runs coverage, builds and reloads a changed module" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("golang.Go", "probe.go", "package probe\nfunc Double(n int) int {\n if n < 0 { return -n }\n return n * 2\n}\n", null, "{\"go.useLanguageServer\":true,\"go.toolsManagement.autoUpdate\":false,\"go.toolsManagement.checkForUpdates\":\"off\",\"go.buildOnSave\":\"off\",\"go.lintOnSave\":\"off\"}", .{}, &.{
                .{ .path = "go.mod", .contents = "module example.com/galleryprobe\n\ngo 1.24.2\n" },
                .{ .path = "probe_test.go", .contents = "package probe\nimport \"testing\"\nfunc TestDouble(t *testing.T) { if Double(21) != 42 { t.Fatal(\"incorrect\") } }\n" },
                .{ .path = "sub/math.go", .contents = "package sub\nfunc Twice(n int) int { return n * 2 }\n" },
            }, verifyGoProjectCommands);
        }

        fn prepareComposerWorkspace(a: Allocator, io: Io, workspace: []const u8) !void {
            const source = std.c.getenv("MINECODE_GALLERY_COMPOSER_PHAR") orelse return error.MissingComposerPhar;
            const bytes = try std.Io.Dir.cwd().readFileAlloc(io, std.mem.span(source), a, .limited(8 * 1024 * 1024));
            defer a.free(bytes);
            const expected = "04f8b003da4e3a2459056591fbfebd02b4dc3e5adeb158616b90cf55a65113ec";
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
            const hash = std.fmt.bytesToHex(digest, .lower);
            try std.testing.expectEqualStrings(expected, &hash);
            var dir = try std.Io.Dir.cwd().openDir(io, workspace, .{});
            defer dir.close(io);
            try dir.writeFile(io, .{ .sub_path = "composer.phar", .data = bytes });
        }

        fn driveGalleryTerminal(wb: *terminal_window_type) !void {
            if (comptime @import("builtin").os.tag != .windows) if (wb.terminal_controller.service) |service| {
                if (service.active()) |instance| {
                    _ = try instance.feedOutput();
                    instance.flushInput();
                    if (instance.waitForExit(0)) {
                        instance.onProcessExit();
                        try wb.terminal_controller.disposeExitedTerminal(instance);
                    }
                }
            };
        }

        fn waitForGalleryFile(host: *Extensions, wb: *terminal_window_type, path: []const u8) !void {
            const io = std.testing.io;
            const deadline = time_compat.milliTimestamp(io) + 30_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                try driveGalleryTerminal(wb);
                if (std.Io.Dir.cwd().access(io, path, .{})) |_| {
                    if (host.task_service.active.count() == 0) return;
                } else |_| {}
                time_compat.sleepMillis(io, 10);
            }
            for (host.services.output_service.channels.items) |channel| {
                if (std.ascii.findIgnoreCase(channel.descriptor.id, "composer") == null) continue;
                channel.model.update(.Append, null) catch continue;
                if (channel.model.content.len > 0) std.log.warn("Composer output ({s}): {s}", .{ channel.descriptor.id, channel.model.content[0..@min(channel.model.content.len, 16384)] });
            }
            return error.GalleryTaskDidNotProduceFile;
        }

        fn verifyComposerTasks(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const a = std.testing.allocator;
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            const root = wb.workspaceFolderPath().?;
            const autoload = try std.fs.path.join(scratch, &.{ root, "vendor", "autoload.php" });
            const lock = try std.fs.path.join(scratch, &.{ root, "composer.lock" });
            const script_output = try std.fs.path.join(scratch, &.{ root, "gallery-script.txt" });
            const activation_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (time_compat.milliTimestamp(io) < activation_deadline and wb.commands.get("composer.install") == null) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(wb.commands.get("composer.install") != null);
            try wb.commands.execute("composer.install");
            try waitForGalleryFile(host, wb, autoload);
            const lock_data = try std.Io.Dir.cwd().readFileAlloc(io, lock, scratch, .limited(1024 * 1024));
            try std.testing.expect(std.mem.indexOf(u8, lock_data, "minecode/local-probe") != null);
            try wb.commands.execute("composer.run-script");
            const picker = wb.quick_access.inputService().pickerRef();
            const pick_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (time_compat.milliTimestamp(io) < pick_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (picker.isVisible() and picker.activeItem() != null) break;
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(picker.isVisible());
            try std.testing.expectEqualStrings("gallery-probe", picker.activeItem().?.label);
            picker.accept();
            try waitForGalleryFile(host, wb, script_output);
            const output = try std.Io.Dir.cwd().readFileAlloc(io, script_output, scratch, .limited(4096));
            try std.testing.expectEqualStrings("ok", output);
        }

        test "Gallery integration: Composer installs a local dependency and runs a script" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflowWithPaths("devsense.composer-php-vscode", "composer.json", "{\"name\":\"minecode/gallery-probe\",\"version\":\"1.0.0\",\"repositories\":[{\"type\":\"path\",\"url\":\"packages/local\",\"options\":{\"symlink\":false}},{\"packagist.org\":false}],\"require\":{\"minecode/local-probe\":\"1.0.0\"},\"scripts\":{\"gallery-probe\":\"@php -r \\\"file_put_contents('gallery-script.txt', 'ok');\\\"\"}}", null, "{}", .{}, &.{
                .{ .path = "packages/local/composer.json", .contents = "{\"name\":\"minecode/local-probe\",\"version\":\"1.0.0\"}" },
            }, verifyComposerTasks, &.{}, prepareComposerWorkspace);
        }

        test "Gallery integration: PHP Tools publishes a real PHP syntax diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflowWithPaths("devsense.phptools-vscode", "index.php", "<?php\nfunction probe( { }\n", "Syntax error: unexpected token", "{\"php.version\":\"8.4\",\"php.problems.scope\":\"opened\"}", .{}, &.{
                .{ .path = "composer.json", .contents = "{\"name\":\"minecode/php-probe\",\"require\":{\"php\":\"^8.4\"}}" },
            }, null, &.{}, prepareComposerWorkspace);
        }

        fn verifyMavenProject(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const a = std.testing.allocator;
            const tree = host.views_extension_point.?.getTreeView("mavenProjects") orelse return error.MissingMavenProjectsView;
            const deadline = time_compat.milliTimestamp(io) + 30_000;
            var opened = false;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (tree.provider != null and !opened) {
                    try wb.commands.execute("mavenProjects.focus");
                    opened = true;
                }
                if (opened and tree.body_visible and tree.tree.count() > 0 and !tree.tree.hasPending()) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(tree.provider != null and tree.body_visible and tree.tree.count() > 0);
            try wb.commands.execute("maven.goal.execute");
            const picker = wb.quick_access.inputService().pickerRef();
            const pick_deadline = time_compat.milliTimestamp(io) + 20_000;
            while (time_compat.milliTimestamp(io) < pick_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (picker.isVisible() and picker.rows.items.len > 0) {
                    if (std.ascii.findIgnoreCase(picker.placeholder, "goal") != null) break;
                    if (picker.activeItem()) |_| picker.accept();
                }
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(picker.isVisible());
            try picker.setValue("compile");
            try std.testing.expectEqualStrings("compile", picker.activeItem().?.label);
            picker.accept();
            const root = wb.workspaceFolderPath().?;
            const target = try std.fs.path.join(a, &.{ root, "target", "classes", "Probe.class" });
            defer a.free(target);
            const compile_deadline = time_compat.milliTimestamp(io) + 120_000;
            while (time_compat.milliTimestamp(io) < compile_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                try driveGalleryTerminal(wb);
                if (std.Io.Dir.cwd().access(io, target, .{})) |_| return else |_| {}
                time_compat.sleepMillis(io, 10);
            }
            return error.MavenCompileDidNotProduceClass;
        }

        test "Gallery integration: Maven extension discovers a project and runs its compile goal" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("vscjava.vscode-maven", "pom.xml", "<project xmlns=\"http://maven.apache.org/POM/4.0.0\"><modelVersion>4.0.0</modelVersion><groupId>minecode</groupId><artifactId>gallery-probe</artifactId><version>1.0.0</version><properties><maven.compiler.release>17</maven.compiler.release></properties><build><plugins><plugin><groupId>org.apache.maven.plugins</groupId><artifactId>maven-compiler-plugin</artifactId><version>3.14.0</version></plugin></plugins></build></project>\n", null, "{\"maven.executable.preferMavenWrapper\":false,\"maven.executable.options\":\"-B -ntp\"}", .{}, &.{
                .{ .path = "src/main/java/Probe.java", .contents = "public class Probe { public static int answer() { return 42; } }\n" },
            }, verifyMavenProject);
        }

        fn verifyJavaProjectsPack(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            for ([_][]const u8{ "redhat.java", "vscjava.vscode-java-debug", "vscjava.vscode-java-test", "vscjava.vscode-maven", "vscjava.vscode-gradle", "vscjava.vscode-java-dependency" }) |id| {
                const installed = for (host.descriptions) |description| {
                    if (std.ascii.eqlIgnoreCase(description.identifier, id)) break true;
                } else false;
                try std.testing.expect(installed);
            }
            const view = host.views_extension_point.?.getTreeView("javaProjectExplorer") orelse return error.MissingJavaProjectsView;
            const context = host.services.context_keys;
            const deadline = time_compat.milliTimestamp(io) + 45_000;
            var opened = false;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const activated = context.getValue("java:projectManagerActivated");
                if (!opened and view.provider != null and activated == .boolean and activated.boolean) {
                    try wb.commands.execute("javaProjectExplorer.focus");
                    opened = true;
                }
                if (opened and view.body_visible and view.tree.count() > 0 and !view.tree.hasPending()) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(view.provider != null and view.body_visible and view.tree.count() > 0);
        }

        test "Gallery integration: Java Pack activates JDT and the Java Projects companion" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("vscjava.vscode-java-pack", "src/Probe.java", "public class Probe { public static int answer() { return \"bad\"; } }\n", "cannot convert from String to int", "{\"java.server.launchMode\":\"Standard\",\"java.project.sourcePaths\":[\"src\"],\"java.configuration.updateBuildConfiguration\":\"automatic\",\"java.import.gradle.enabled\":false,\"java.import.maven.enabled\":false}", .{}, &.{}, verifyJavaProjectsPack);
        }

        fn prepareGradleWorkspace(a: Allocator, io: Io, workspace: []const u8) !void {
            try runGalleryTool(a, io, workspace, &.{ "gradle", "wrapper", "--gradle-version", "8.14.3", "--distribution-type", "bin", "--gradle-distribution-sha256-sum", "bd71102213493060956ec229d946beee57158dbd89d0e62b91bca0fa2c5f3531", "--no-daemon" });
        }

        fn verifyGradleTasks(host: *Extensions, wb: *terminal_window_type) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const point = &host.views_extension_point.?;
            const view_ids = [_][]const u8{ "gradleTasksView", "gradleDefaultProjectsView", "recentTasksView", "gradleDaemonsView" };
            const deadline = time_compat.milliTimestamp(io) + 60_000;
            const context = host.services.context_keys;
            var focus_id: ?[]const u8 = null;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const active = context.getValue("gradle:activated");
                const ready = for (view_ids) |id| {
                    const view = point.getTreeView(id) orelse break false;
                    if (view.provider == null) break false;
                } else true;
                if (ready and active == .boolean and active.boolean) {
                    const default = context.getValue("gradle:defaultView");
                    const id = if (default == .boolean and default.boolean) "gradleDefaultProjectsView" else "gradleTasksView";
                    if (focus_id == null or !std.mem.eql(u8, focus_id.?, id)) {
                        try wb.commands.execute(if (std.mem.eql(u8, id, "gradleTasksView")) "gradleTasksView.focus" else "gradleDefaultProjectsView.focus");
                        focus_id = id;
                    }
                    const view = point.getTreeView(id).?;
                    if (view.body_visible and view.tree.count() > 0 and !view.tree.hasPending()) break;
                }
                time_compat.sleepMillis(io, 10);
            }
            for (view_ids) |id| try std.testing.expect(point.getTreeView(id).?.provider != null);
            try std.testing.expect(focus_id != null);
            const tree = point.getTreeView(focus_id.?).?;
            try std.testing.expect(tree.body_visible and tree.tree.count() > 0);
            try wb.commands.execute("workbench.action.tasks.runTask");
            time_compat.sleepMillis(io, 20);
            _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
            const picker = wb.quick_access.inputService().pickerRef();
            try picker.setValue("gradle");
            try std.testing.expectEqualStrings("gradle", picker.activeItem().?.id);
            picker.accept();
            const task_deadline = time_compat.milliTimestamp(io) + 90_000;
            while (time_compat.milliTimestamp(io) < task_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (host.task_service.pending == null and picker.isVisible() and picker.rows.items.len > 0) break;
                time_compat.sleepMillis(io, 10);
            }
            if (!picker.isVisible() or picker.rows.items.len == 0) {
                std.log.warn("Gradle task picker: visible {}, {d} providers, {d} tasks", .{ picker.isVisible(), host.task_service.providers.count(), host.task_service.tasks.len });
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "gradle") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const content = channel.model.content;
                    if (content.len > 0) std.log.warn("Gradle output ({s}): {s}", .{ channel.descriptor.id, content[content.len -| 16000..] });
                }
            }
            try std.testing.expect(picker.isVisible());
            try picker.setValue("galleryProbe");
            try std.testing.expect(picker.activeItem() != null);
            try std.testing.expect(std.ascii.findIgnoreCase(picker.activeItem().?.label, "galleryProbe") != null);
            picker.accept();
            const root = wb.workspaceFolderPath().?;
            const output = try std.fs.path.join(a, &.{ root, "gallery-gradle.txt" });
            defer a.free(output);
            const run_deadline = time_compat.milliTimestamp(io) + 120_000;
            while (time_compat.milliTimestamp(io) < run_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                try driveGalleryTerminal(wb);
                if (std.Io.Dir.cwd().access(io, output, .{})) |_| {
                    if (host.task_service.active.count() == 0) break;
                } else |_| {}
                time_compat.sleepMillis(io, 10);
            }
            const contents = try std.Io.Dir.cwd().readFileAlloc(io, output, a, .limited(4096));
            defer a.free(contents);
            try std.testing.expectEqualStrings("ok", contents);
        }

        test "Gallery integration: Gradle extension loads wrapper tasks and runs a real task" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflowWithPaths("vscjava.vscode-gradle", "build.gradle", "tasks.register('galleryProbe') { doLast { file('gallery-gradle.txt').text = 'ok' } }\n", null, "{}", .{}, &.{
                .{ .path = "settings.gradle", .contents = "rootProject.name = 'gallery-probe'\n" },
            }, verifyGradleTasks, &.{}, prepareGradleWorkspace);
        }

        fn prepareJavaTestWorkspace(a: Allocator, io: Io, workspace: []const u8) !void {
            try runGalleryTool(a, io, workspace, &.{ "mvn", "-B", "-ntp", "test-compile" });
        }

        fn verifyJavaTests(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const a = std.testing.allocator;
            const service = &wb.testing_service;
            var pass_id: ?[]u8 = null;
            defer if (pass_id) |id| a.free(id);
            var fail_id: ?[]u8 = null;
            defer if (fail_id) |id| a.free(id);
            var opened = false;
            var expanded: std.StringHashMapUnmanaged(void) = .empty;
            defer {
                var keys = expanded.keyIterator();
                while (keys.next()) |id| a.free(id.*);
                expanded.deinit(a);
            }
            const discovery_deadline = time_compat.milliTimestamp(io) + 120_000;
            while (time_compat.milliTimestamp(io) < discovery_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (!opened and service.controllers.count() > 0) {
                    opened = try wb.showActivityById("workbench.view.extension.test");
                    if (opened) try wb.commands.execute("testing.refreshTests");
                }
                if (service.refreshing_count > 0) {
                    time_compat.sleepMillis(io, 10);
                    continue;
                }
                var next: ?[]const u8 = null;
                for (service.collection.items.values()) |item| {
                    if (pass_id == null and std.mem.startsWith(u8, item.label, "testPass")) pass_id = try a.dupe(u8, item.id);
                    if (fail_id == null and std.mem.startsWith(u8, item.label, "testFail")) fail_id = try a.dupe(u8, item.id);
                    if (next == null and item.expand == .expandable and !expanded.contains(item.id)) next = item.id;
                }
                if (next) |id| {
                    const owned = try a.dupe(u8, id);
                    expanded.put(a, owned, {}) catch |err| {
                        a.free(owned);
                        return err;
                    };
                    try service.expand(owned, 3);
                }
                if (opened and pass_id != null and fail_id != null and service.profiles.profiles.items.len > 0) break;
                time_compat.sleepMillis(io, 10);
            }
            if (pass_id == null or fail_id == null) {
                std.log.warn("Java Test discovery: {d} controllers, {d} items, {d} profiles", .{ service.controllers.count(), service.collection.items.count(), service.profiles.profiles.items.len });
                for (service.collection.items.values()) |item| std.log.warn("Java discovered test: {s}", .{item.label});
            } else {
                try wb.commands.execute("testing.runAll");
                const run_deadline = time_compat.milliTimestamp(io) + 120_000;
                while (time_compat.milliTimestamp(io) < run_deadline) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    try driveGalleryTerminal(wb);
                    if (service.results.runs.count() > 0 and service.results.runs.values()[service.results.runs.count() - 1].completed_at != null) break;
                    time_compat.sleepMillis(io, 10);
                }
            }
            const State = @import("../../contrib/testing/common/testTypes.zig").TestResultState;
            if (pass_id == null or fail_id == null or service.results.stateById(pass_id.?) != .passed or service.results.stateById(fail_id.?) != .failed) {
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "java") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const content = channel.model.content;
                    if (content.len > 0) std.log.warn("Java test output ({s}): {s}", .{ channel.descriptor.id, content[content.len -| 16000..] });
                }
            }
            try std.testing.expect(opened and pass_id != null and fail_id != null);
            try std.testing.expectEqual(State.passed, service.results.stateById(pass_id.?));
            try std.testing.expectEqual(State.failed, service.results.stateById(fail_id.?));
            try verifyTestResultsPanel(wb, fail_id.?);
        }

        test "Gallery integration: Java Test discovers and runs real JUnit tests" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflowWithPaths("vscjava.vscode-java-test", "src/test/java/ProbeTest.java", "import org.junit.Test;\nimport static org.junit.Assert.assertEquals;\npublic class ProbeTest {\n @Test public void testPass() { assertEquals(1,1); }\n @Test public void testFail() { assertEquals(1,2); }\n}\n", null, "{\"java.server.launchMode\":\"Standard\",\"java.configuration.updateBuildConfiguration\":\"automatic\",\"java.import.gradle.enabled\":false,\"java.import.maven.enabled\":true}", .{}, &.{
                .{ .path = "pom.xml", .contents = "<project xmlns=\"http://maven.apache.org/POM/4.0.0\"><modelVersion>4.0.0</modelVersion><groupId>minecode</groupId><artifactId>gallery-junit</artifactId><version>1.0.0</version><properties><maven.compiler.release>17</maven.compiler.release></properties><dependencies><dependency><groupId>junit</groupId><artifactId>junit</artifactId><version>4.13.2</version><scope>test</scope></dependency></dependencies><build><plugins><plugin><groupId>org.apache.maven.plugins</groupId><artifactId>maven-compiler-plugin</artifactId><version>3.14.0</version></plugin></plugins></build></project>" },
            }, verifyJavaTests, &.{}, prepareJavaTestWorkspace);
        }

        fn prepareRubyWorkspace(a: Allocator, io: Io, workspace: []const u8) !void {
            try runGalleryTool(a, io, workspace, &.{ "git", "init", "--initial-branch=main" });
            try runGalleryTool(a, io, workspace, &.{ "bundle", "config", "set", "--local", "path", "vendor/bundle" });
            try runGalleryTool(a, io, workspace, &.{ "bundle", "install", "--jobs", "2", "--retry", "1" });
        }

        fn verifyRubyGitApi(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const Result = struct {
                done: bool = false,
                success: bool = false,
                fn reply(context: *anyopaque, response: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.done = true;
                    self.success = response == .json and response.json == .bool and response.json.bool;
                    if (response == .err) std.log.warn("Git API fixture rejected: {s}: {s}", .{ response.err.name, response.err.message });
                }
            };
            var activation: Result = .{};
            _ = try host.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService), "$activateByEvent", &.{ .{ .json = .{ .string = "onCommand:fixture.git.repository" } }, .{ .json = .{ .integer = 0 } } }, null, .{ .context = &activation, .callback = Result.reply });
            const activation_deadline = time_compat.milliTimestamp(io) + 5000;
            while (!activation.done and time_compat.milliTimestamp(io) < activation_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(activation.done);
            var result: Result = .{};
            _ = try host.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.git.repository" } }}, null, .{ .context = &result, .callback = Result.reply });
            const deadline = time_compat.milliTimestamp(io) + 20_000;
            while (!result.done and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(result.done and result.success);
            try std.testing.expectEqual(@as(usize, 1), host.services.scm_service.repositoryCount());
            try std.testing.expectEqual(0, host.scm_actor.?.providers.count());
            try std.testing.expectEqual(1, wb.workspace_extensions.git.model.repositories().len);
            const native = wb.workspace_extensions.git.model.repositories()[0].interface();
            try std.testing.expect(host.services.scm_service.getRepository(native.id).?.provider == native);
        }

        test "Gallery integration: Ruby LSP diagnoses real Ruby syntax in a Bundler project" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const git = try testLanguageExtension(std.testing.allocator, std.testing.io, "git");
            defer std.testing.allocator.free(git.path);
            const git_base = try testLanguageExtension(std.testing.allocator, std.testing.io, "git-base");
            defer std.testing.allocator.free(git_base.path);
            try verifyGalleryWorkflowWithPaths("Shopify.ruby-lsp", "lib/probe.rb", "def answer(\n", "unexpected end-of-input", "{\"rubyLsp.rubyVersionManager\":{\"identifier\":\"none\"},\"rubyLsp.bundleGemfile\":\"Gemfile\"}", .{}, &.{
                .{ .path = "Gemfile", .contents = @embedFile("../../../platform/extensionManagement/test/node/gallery-fixtures/ruby/Gemfile") },
                .{ .path = "Gemfile.lock", .contents = @embedFile("../../../platform/extensionManagement/test/node/gallery-fixtures/ruby/Gemfile.lock") },
            }, verifyRubyGitApi, &.{ git, git_base, .{ .path = "host/test-fixtures/git-api", .is_under_development = true } }, prepareRubyWorkspace);
        }

        test "Gallery integration: Vue extension diagnoses malformed single-file components" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const typescript = try testLanguageExtension(std.testing.allocator, std.testing.io, "typescript-language-features");
            defer std.testing.allocator.free(typescript.path);
            try verifyGalleryWorkflowWithPaths("Vue.volar", "App.vue", "<template><div><span></div></template>\n<script setup lang=\"ts\">const answer = 42;</script>\n", "Element is missing end tag", "{}", .{}, &.{
                .{ .path = "tsconfig.json", .contents = "{\"compilerOptions\":{\"strict\":true,\"jsx\":\"preserve\"},\"include\":[\"**/*.vue\"]}" },
            }, null, &.{typescript}, null);
        }

        fn writeCSharpSolution(io: Io, workspace: []const u8, name: []const u8) !void {
            var dir = try std.Io.Dir.cwd().openDir(io, workspace, .{});
            defer dir.close(io);
            // Keep the traditional solution format independent of the SDK's
            // installed `dotnet new` template versions and default format.
            // The real `dotnet sln add` command populates the projects.
            try dir.writeFile(io, .{ .sub_path = name, .data = "Microsoft Visual Studio Solution File, Format Version 12.00\n# Visual Studio Version 17\nGlobal\nEndGlobal\n" });
        }

        fn prepareCSharpWorkspace(a: Allocator, io: Io, workspace: []const u8) !void {
            try writeCSharpSolution(io, workspace, "Probe.sln");
            try runGalleryTool(a, io, workspace, &.{ "dotnet", "sln", "Probe.sln", "add", "App/Probe.csproj", "Library/Library.csproj" });
            try runGalleryTool(a, io, workspace, &.{ "dotnet", "restore", "Probe.sln", "--ignore-failed-sources" });
        }

        fn gallerySymbolPosition(model: *@import("../../../editor/common/model/textModel.zig").TextModel, line: usize, word: []const u8) !Position {
            const text = try model.getLineContent(line);
            defer text.deinit();
            const index = std.mem.indexOf(u8, text.items, word) orelse return error.GalleryFixtureSymbolMissing;
            return Position.init(line, index + 1);
        }

        fn expectGalleryHover(wb: *terminal_window_type, position: Position, expected: []const u8) !void {
            const io = std.testing.io;
            const editor = wb.activeTab().?.editor;
            const model = editor.model;
            const HoverController = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            const deadline = time_compat.milliTimestamp(io) + 90_000;
            while (!wb.language_extensions.features.?.hover_provider.has(model) and time_compat.milliTimestamp(io) < deadline) {
                try dispatchTestWindow(wb);
            }
            try std.testing.expect(wb.language_extensions.features.?.hover_provider.has(model));
            try editor.setCursorPosition(position);
            try wb.commands.execute("editor.action.showHover");
            const hover = editor.getInstantiatedContribution(HoverController).?;
            defer hover.hideContentHover();
            // Language servers can register providers before their background
            // project load completes. A hover issued during that interval may finish
            // with no result; issue a fresh user-equivalent request in the test.
            var next_attempt = time_compat.milliTimestamp(io) + 5_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                try dispatchTestWindow(wb);
                for (0..12) |i| if (hover.widget().getAccessibleWidgetContentAtIndex(i)) |content| {
                    if (std.mem.indexOf(u8, content, expected) != null) return;
                };
                if (time_compat.milliTimestamp(io) >= next_attempt) {
                    hover.hideContentHover();
                    try wb.commands.execute("editor.action.showHover");
                    next_attempt = time_compat.milliTimestamp(io) + 5_000;
                }
            }
            std.log.warn("Gallery hover for {s} at {d}:{d} was unavailable", .{ expected, position.lineNumber, position.column });
            return error.GalleryHoverMissing;
        }

        fn expectGalleryDefinition(wb: *terminal_window_type, position: Position, expected_file: []const u8) !void {
            const a = std.testing.allocator;
            try wb.activeTab().?.editor.setCursorPosition(position);
            try std.testing.expect(runLspCommand(wb.extensionHostServices(), "editor.action.revealDefinition"));
            try waitNavigation(wb);
            const key = try std_uri.resourceKey(a, wb.activeTab().?.editor.model.uri());
            defer a.free(key);
            if (!std.mem.endsWith(u8, key, expected_file)) std.log.warn("Gallery definition resolved to {s}, expected {s}", .{ key, expected_file });
            try std.testing.expect(std.mem.endsWith(u8, key, expected_file));
        }

        fn verifyCSharpLanguage(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const allocator = std.testing.allocator;
            const editor = wb.activeTab().?.editor;
            const model = editor.model;
            const features = wb.language_extensions.features.?;
            // Roslyn supplies range tokens and hints for the visible viewport.
            wb.layout_api.layout();
            try paintRepositoryEditor(wb);
            try expectGalleryHover(wb, try gallerySymbolPosition(model, 4, "Twice"), "Twice");
            const InlayController = @import("../../../editor/contrib/inlayHints/browser/inlayHintsController.zig").InlayHintsController;
            const inlay = editor.getInstantiatedContribution(InlayController) orelse return error.CSharpInlayContributionMissing;
            const semantic_deadline = time_compat.milliTimestamp(io) + 15_000;
            while ((!model.hasSomeSemanticTokens() or inlay.parts.len == 0) and time_compat.milliTimestamp(io) < semantic_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            if (!model.hasSomeSemanticTokens() or inlay.parts.len == 0) std.log.warn("C# semantic full={}, range={}, painted={}, inlay provider={}, parts={d}", .{ features.document_semantic_tokens_provider.has(model), features.document_range_semantic_tokens_provider.has(model), model.hasSomeSemanticTokens(), features.inlay_hints_provider.has(model), inlay.parts.len });
            try std.testing.expect(model.hasSomeSemanticTokens());
            try std.testing.expect(inlay.parts.len > 0);
            try std.testing.expect(std.mem.indexOf(u8, (try editor.viewLineData(4)).content, "value:") != null);
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const CompletionProbe = struct {
                complete: bool = false,
                found: bool = false,
                fn ready(context: *anyopaque, _: *anyopaque, result: anyerror!@import("../../../editor/common/languages/completion.zig").CompletionList) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.complete = true;
                    if (result) |list| {
                        defer list.dispose();
                        for (list.items) |item| {
                            if (std.mem.eql(u8, item.label, "Twice")) self.found = true;
                        }
                    } else |_| {}
                }
            };
            var probe: CompletionProbe = .{};
            const providers = try features.completion_provider.ordered(a, model, false);
            const start = try gallerySymbolPosition(model, 5, "Twi");
            var pending: ?@import("../../../editor/common/languages/completion.zig").CompletionRequest = null;
            for (providers) |provider| if (provider.provide_completion_items_deferred) |request| {
                pending = try request(provider.context, a, model.interface(), Position.init(start.lineNumber, start.column + 3), .{}, .None);
                if (pending != null) break;
            };
            const request = pending orelse return error.CSharpCompletionMissing;
            defer request.cancel(request.context);
            request.on_complete(request.context, &probe, CompletionProbe.ready);
            const deadline = time_compat.milliTimestamp(io) + 15_000;
            while (!probe.complete and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(probe.complete and probe.found);
            // Signature help is consumed by the actual parameter-hints widget.
            try editor.setCursorPosition(try gallerySymbolPosition(model, 4, "21"));
            try wb.commands.execute("editor.action.triggerParameterHints");
            const ParameterHintsController = @import("../../../editor/contrib/parameterHints/browser/parameterHints.zig").ParameterHintsController;
            const hints = editor.getInstantiatedContribution(ParameterHintsController).?;
            const hints_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (hints.model.hints() == null and time_compat.milliTimestamp(io) < hints_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            const signature = (hints.model.hints() orelse return error.CSharpSignatureMissing).signatures[0].label;
            try std.testing.expect(std.mem.indexOf(u8, signature, "Twice") != null and std.mem.indexOf(u8, signature, "int value") != null);
            try wb.commands.execute("closeParameterHints");
            try expectGalleryDefinition(wb, try gallerySymbolPosition(model, 4, "Twice"), "/Library/MathTools.cs");
            const library = wb.activeTab().?.editor;
            // Roslyn's actual reference CodeLens executes the public
            // vscode.executeReferenceProvider and editor.action.showReferences
            // commands, not an editor-only shortcut.
            const Lens = @import("../../../editor/contrib/codelens/browser/codelensController.zig").CodeLensContribution;
            const lens = library.getContribution(Lens) orelse return error.CSharpCodeLensMissing;
            try library.setCursorPosition(try gallerySymbolPosition(library.model, 3, "Twice"));
            const lens_deadline = time_compat.milliTimestamp(io) + 30_000;
            const lens_picker = wb.quick_access.inputService().pickerRef();
            var selected_lens = false;
            var lens_command: ?@import("../../../editor/common/languages.zig").Command = null;
            while (!selected_lens and time_compat.milliTimestamp(io) < lens_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (!lens_picker.isVisible() and lens.enabled and lens.model != null) try wb.commands.execute("codelens.showLensesInCurrentLine");
                if (lens_picker.isVisible()) for (lens_picker.items.items, 0..) |item, index| {
                    if (item == .item and std.mem.indexOf(u8, item.item.label, "reference") != null) {
                        const model_index = try std.fmt.parseInt(usize, item.item.id, 10);
                        if (lens.active_picker) |session| if (session.model) |original| {
                            if (model_index < original.lenses.items.len) if (original.lenses.items[model_index].symbol.command) |selected_command| {
                                lens_command = .{ .id = try a.dupe(u8, selected_command.id), .title = try a.dupe(u8, selected_command.title), .arguments = if (selected_command.arguments) |args| try rpc.cloneJsonValue(a, args) else null };
                            };
                        };
                        lens_picker.setActiveIndex(index);
                        lens_picker.accept();
                        selected_lens = true;
                        break;
                    }
                };
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(selected_lens);
            const ReferencesController = @import("../../../editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController;
            const references_deadline = time_compat.milliTimestamp(io) + 15_000;
            var references_controller: ?*ReferencesController = null;
            while (references_controller == null and time_compat.milliTimestamp(io) < references_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.activeTab()) |tab| if (tab.editor.getContribution(ReferencesController)) |candidate| {
                    if (candidate.widget != null and candidate.model != null) references_controller = candidate;
                };
                time_compat.sleepMillis(io, 10);
            }
            const references = if (references_controller) |controller| controller.model.? else {
                const selected = lens_command orelse return error.CSharpCodeLensReferencesMissing;
                const encoded = try std.json.Stringify.valueAlloc(a, selected.arguments orelse .null, .{});
                std.log.warn("C# CodeLens {s} ({s}), registered={}, arguments={s}", .{ selected.id, selected.title, host.commands_actor.?.registrations.contains(selected.id), encoded });
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "muhammad-sammy.csharp") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const content = channel.model.content;
                    if (content.len > 0) std.log.warn("C# CodeLens output ({s}): {s}", .{ channel.descriptor.id, content[content.len -| 32768..] });
                }
                // Capture the exact extension command's error (the normal UI
                // executes it without awaiting a result) for diagnosis only.
                var command: ExtensionCommandProbe = .{ .allocator = a };
                var values: std.ArrayList(rpc.Arg) = .empty;
                try values.append(a, .{ .json = .{ .string = selected.id } });
                if (selected.arguments) |args| if (args == .array) for (args.array.items) |arg| try values.append(a, .{ .json = arg });
                const replay_request = host.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", values.items, null, .{ .context = &command, .callback = ExtensionCommandProbe.ready }) catch return error.CSharpCodeLensReferencesMissing;
                defer if (!command.done) host.host.rpc.cancel(replay_request);
                command.wait(wb, 5000) catch {};
                return error.CSharpCodeLensReferencesMissing;
            };
            const reference_index = for (references.references, 0..) |reference, index| {
                if (std.mem.endsWith(u8, reference.uri(), "/App/Probe.cs")) break index;
            } else return error.CSharpCodeLensReferenceMissing;
            const references_widget_owner = references_controller.?;
            references_widget_owner.widget.?.setSelection(&references.references[reference_index]);
            references_widget_owner.openSelected();
            try std.testing.expectEqual(editor, wb.activeTab().?.editor);
            try editor.setCursorPosition(try gallerySymbolPosition(model, 4, "Twice"));
            try wb.commands.execute("editor.action.rename");
            const RenameController = @import("../../../editor/contrib/rename/browser/rename.zig").RenameController;
            const rename = editor.getInstantiatedContribution(RenameController).?;
            const rename_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (!rename.widget.visible and time_compat.milliTimestamp(io) < rename_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(rename.widget.visible);
            try std.testing.expectEqualStrings("Twice", rename.widget.input.getValue());
            try rename.widget.input.setValue("DoubleValue");
            try wb.commands.execute("acceptRenameInput");
            const edit_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (rename.state != .idle and time_compat.milliTimestamp(io) < edit_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(try lineContains(model, 4, "MathTools.DoubleValue(21)"));
            try std.testing.expect(try lineContains(library.model, 3, "DoubleValue(int value)"));
            // Formatting must edit the model, not merely register a provider.
            try editor.formatDocument();
            const format_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (!(try lineStartsWith(model, 3, "    public static int")) and time_compat.milliTimestamp(io) < format_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(try lineStartsWith(model, 3, "    public static int"));
            try editor.setCursorPosition(try gallerySymbolPosition(model, 6, "Concat"));
            try std.testing.expect(runLspCommand(wb.extensionHostServices(), "editor.action.revealDefinition"));
            // Roslyn can generate metadata source on the first request. The
            // actual edit/navigation assertions below still have to pass.
            try waitNavigationFor(wb, 30_000);
            const metadata_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (wb.activeTab().?.editor.model == model and time_compat.milliTimestamp(io) < metadata_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            const metadata = wb.activeTab().?.editor.model;
            try std.testing.expect(metadata != model);
            var source = try metadata.getValue(.LF, false);
            defer source.deinit();
            try std.testing.expect(std.mem.indexOf(u8, source.items, "Concat(") != null);
            // The genuine solution picker must enumerate the solution and
            // return the selected path to Roslyn's workspace service.
            try wb.openPath(editor.path);
            var command: ExtensionCommandProbe = .{ .allocator = a };
            const solution_request = try command.start(host, wb, "dotnet.openSolution");
            defer if (!command.done) host.host.rpc.cancel(solution_request);
            const picker = wb.quick_access.inputService().pickerRef();
            const picker_deadline = time_compat.milliTimestamp(io) + 15_000;
            var selected_solution = false;
            while (!selected_solution and time_compat.milliTimestamp(io) < picker_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (picker.isVisible() and !picker.busy) for (picker.items.items, 0..) |item, index| {
                    if (item == .item and (std.mem.indexOf(u8, item.item.label, "Probe.sln") != null or std.mem.indexOf(u8, item.item.description, "Probe.sln") != null)) {
                        picker.setActiveIndex(index);
                        picker.accept();
                        selected_solution = true;
                        break;
                    }
                };
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(selected_solution);
            try command.wait(wb, 30_000);
            const restore_request = try command.start(host, wb, "dotnet.restore.all");
            defer if (!command.done) host.host.rpc.cancel(restore_request);
            try command.wait(wb, 60_000);
            // Select a real Roslyn quick fix and apply its deferred workspace
            // edit through the workbench action widget, not the provider alone.
            try editor.setCursorPosition(try gallerySymbolPosition(model, 7, "List"));
            const fix_deadline = time_compat.milliTimestamp(io) + 30_000;
            var fixed = false;
            var retry_at: i64 = 0;
            while (!fixed and time_compat.milliTimestamp(io) < fix_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.context_menu_service.current) |menu| {
                    var enabled_index: usize = 0;
                    for (menu.items.items) |item| {
                        if (!item.enabled) continue;
                        if (std.mem.indexOf(u8, item.label, "using System.Collections.Generic") != null) {
                            _ = wb.context_menu_service.handleKey(&.{ .key = .home });
                            for (0..enabled_index) |_| _ = wb.context_menu_service.handleKey(&.{ .key = .down });
                            try wb.commands.execute("acceptSelectedCodeAction");
                            fixed = true;
                            break;
                        }
                        enabled_index += 1;
                    }
                    if (!fixed) _ = wb.context_menu_service.handleKey(&.{ .key = .escape });
                }
                if (!fixed and time_compat.milliTimestamp(io) >= retry_at) {
                    try wb.commands.execute("editor.action.quickFix");
                    retry_at = time_compat.milliTimestamp(io) + 5_000;
                }
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(fixed);
            const apply_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (!(try lineContains(model, 1, "using System.Collections.Generic;")) and time_compat.milliTimestamp(io) < apply_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(try lineContains(model, 1, "using System.Collections.Generic;"));
        }

        test "Gallery integration: C# extension publishes a real Roslyn type diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflowWithPaths("muhammad-sammy.csharp", "App/Probe.cs", "public class Probe\n{\npublic static int Answer() => \"bad\";\npublic static int Use() => MathTools.Twice(21);\npublic static int Completion() => MathTools.Twi;\npublic static string Metadata() => string.Concat(\"a\", \"b\");\npublic static List<int> MissingImport() => new();\n}\n", "Cannot implicitly convert type 'string' to 'int'", "{\"dotnet.defaultSolution\":\"Probe.sln\",\"dotnet.server.useOmnisharp\":false,\"dotnet.server.suppressMiscellaneousFilesToasts\":true,\"dotnet.inlayHints.enableInlayHintsForParameters\":true,\"dotnet.inlayHints.enableInlayHintsForLiteralParameters\":true,\"editor.semanticHighlighting.enabled\":true,\"workbench.colorTheme\":\"Visual Studio 2019 Dark\"}", .{}, &.{
                .{ .path = "App/Probe.csproj", .contents = "<Project Sdk=\"Microsoft.NET.Sdk\"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup><ItemGroup><ProjectReference Include=\"../Library/Library.csproj\"/></ItemGroup></Project>\n" },
                .{ .path = "global.json", .contents = "{\"sdk\":{\"version\":\"10.0.100\",\"rollForward\":\"disable\"}}" },
                .{ .path = "Library/Library.csproj", .contents = "<Project Sdk=\"Microsoft.NET.Sdk\"><PropertyGroup><TargetFramework>net10.0</TargetFramework></PropertyGroup></Project>\n" },
                .{ .path = "Library/MathTools.cs", .contents = "public static class MathTools\n{\n    public static int Twice(int value) => value * 2;\n}\n" },
            }, verifyCSharpLanguage, &.{}, prepareCSharpWorkspace);
        }

        fn prepareCSharpProjectWorkspace(a: Allocator, io: Io, workspace: []const u8) !void {
            try prepareCSharpWorkspace(a, io, workspace);
            try runGalleryTool(a, io, workspace, &.{ "dotnet", "build", "Probe.sln", "--no-restore" });
            const result = try std.process.run(a, io, .{ .argv = &.{ "dotnet", "run", "--no-build", "--project", "App/Probe.csproj" }, .cwd = .{ .path = workspace }, .stdout_limit = .limited(64 * 1024), .stderr_limit = .limited(64 * 1024), .timeout = .{ .duration = .{ .raw = .fromSeconds(60), .clock = .awake } } });
            defer a.free(result.stdout);
            defer a.free(result.stderr);
            try std.testing.expect(result.term.success());
            try std.testing.expect(std.mem.indexOf(u8, result.stdout, "42") != null and std.mem.indexOf(u8, result.stdout, "Probe") != null);
        }

        fn verifyCSharpProjectCommands(host: *Extensions, wb: *terminal_window_type) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const editor = wb.activeTab().?.editor;
            const model = editor.model;
            try expectGalleryHover(wb, try gallerySymbolPosition(model, 3, "Default"), "ProbeJsonContext");
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            var command: ExtensionCommandProbe = .{ .allocator = scratch };
            const generator_request = try command.start(host, wb, "csharp.rerunSourceGenerators");
            defer if (!command.done) host.host.rpc.cancel(generator_request);
            try command.wait(wb, 15_000);
            // JsonSerializerContext.Default is produced by an actual SDK
            // source generator, not a source file in this fixture.
            const generated_deadline = time_compat.milliTimestamp(io) + 30_000;
            var generated = false;
            while (!generated and time_compat.milliTimestamp(io) < generated_deadline) {
                try editor.setCursorPosition(try gallerySymbolPosition(model, 3, "Default"));
                try std.testing.expect(runLspCommand(wb.extensionHostServices(), "editor.action.revealDefinition"));
                try waitNavigation(wb);
                const attempt = time_compat.milliTimestamp(io) + 1000;
                while (wb.activeTab().?.editor.model == model and time_compat.milliTimestamp(io) < attempt) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    time_compat.sleepMillis(io, 10);
                }
                const active = wb.activeTab().?.editor.model;
                if (active != model) {
                    var source = try active.getValue(.LF, false);
                    defer source.deinit();
                    generated = std.mem.indexOf(u8, source.items, "ProbeJsonContext") != null and std.mem.indexOf(u8, source.items, "Default") != null;
                    if (!generated) try wb.openPath(editor.path);
                }
            }
            try std.testing.expect(generated);
            const shared = try std.fs.path.join(scratch, &.{ wb.workspaceFolderPath().?, "Shared.cs" });
            try wb.openPath(shared);
            const shared_model = wb.activeTab().?.editor.model;
            try expectGalleryHover(wb, try gallerySymbolPosition(shared_model, 9, "Context"), "Context");
            const context_request = try command.start(host, wb, "csharp.changeProjectContext");
            defer if (!command.done) host.host.rpc.cancel(context_request);
            const picker = wb.quick_access.inputService().pickerRef();
            const context_deadline = time_compat.milliTimestamp(io) + 15_000;
            var selected = false;
            while (!selected and time_compat.milliTimestamp(io) < context_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (picker.isVisible() and !picker.busy) {
                    var have_app = false;
                    var library_index: ?usize = null;
                    for (picker.items.items, 0..) |item, index| {
                        if (item != .item) continue;
                        if (std.mem.indexOf(u8, item.item.label, "Probe") != null) have_app = true;
                        if (std.mem.indexOf(u8, item.item.label, "Library") != null) library_index = index;
                    }
                    if (have_app and library_index != null) {
                        picker.setActiveIndex(library_index.?);
                        picker.accept();
                        selected = true;
                    }
                }
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(selected);
            try command.wait(wb, 15_000);
            const status_deadline = time_compat.milliTimestamp(io) + 10_000;
            var selected_status = false;
            while (!selected_status and time_compat.milliTimestamp(io) < status_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const statuses = try host.services.language_status.getLanguageStatus(a, shared_model);
                defer a.free(statuses);
                for (statuses) |status| if (std.mem.endsWith(u8, status.id, "csharp.projectContextStatus") and std.mem.indexOf(u8, status.label, "Library") != null) {
                    selected_status = true;
                    break;
                };
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(selected_status);
            try wb.openPath(editor.path);
            const restart_request = try command.start(host, wb, "dotnet.restartServer");
            defer if (!command.done) host.host.rpc.cancel(restart_request);
            try command.wait(wb, 90_000);
            try expectGalleryHover(wb, try gallerySymbolPosition(model, 3, "Default"), "ProbeJsonContext");
            const assets_request = try command.start(host, wb, "dotnet.generateAssets");
            defer if (!command.done) host.host.rpc.cancel(assets_request);
            try command.wait(wb, 30_000);
            const tasks_path = try std.fs.path.join(scratch, &.{ wb.workspaceFolderPath().?, ".vscode", "tasks.json" });
            const tasks = try std.Io.Dir.cwd().readFileAlloc(io, tasks_path, scratch, .limited(64 * 1024));
            try std.testing.expect(std.mem.indexOf(u8, tasks, "dotnet") != null and std.mem.indexOf(u8, tasks, "build") != null);
            // The third-party C# extension generates VS Code assets. Install its
            // generated task in this test workspace's Minecode task configuration.
            const task_config = @import("../../services/configuration/common/configuration.zig");
            const minecode_tasks = try task_config.folderConfigPath(scratch, wb.workspaceFolderPath().?, "tasks.json");
            try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(minecode_tasks).?);
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = minecode_tasks, .data = tasks });
            try std.testing.expectEqual(@as(i32, 0), try runCSharpBuildTask(host, wb));
            // Verify the generated task's actual $msCompile problem matcher
            // independently of Roslyn's editor diagnostics.
            try editor.setCursorPosition(Position.init(model.getLineCount(), 1));
            try editor.insertText("int broken = \"not an int\";\n");
            try editor.save();
            try std.testing.expect((try runCSharpBuildTask(host, wb)) != 0);
            const markers = &wb.marker_service;
            const errors = try markers.read(a, .{ .owner = "msCompile" });
            defer a.free(errors);
            var found = false;
            for (errors) |marker| if (std.mem.eql(u8, marker.code orelse "", "CS0029") and std.mem.endsWith(u8, marker.resource.path, "Program.cs")) {
                found = true;
                break;
            };
            try std.testing.expect(found);
            try editor.undo();
            try editor.save();
            try std.testing.expectEqual(@as(i32, 0), try runCSharpBuildTask(host, wb));
            const cleared = try markers.read(a, .{ .owner = "msCompile" });
            defer a.free(cleared);
            try std.testing.expectEqual(@as(usize, 0), cleared.len);
        }

        fn runCSharpBuildTask(host: *Extensions, wb: *terminal_window_type) !i32 {
            const io = std.testing.io;
            const picker = wb.quick_access.inputService().pickerRef();
            const TaskResult = struct {
                workbench: *terminal_window_type,
                output: std.ArrayList(u8) = .empty,
                output_listener: ?@import("../../../base/common/event.zig").SignalSubscription = null,
                started: bool = false,
                exit_code: ?i32 = null,
                fn data(bytes: []const u8, self: *@This()) !void {
                    try self.output.appendSlice(std.testing.allocator, bytes);
                }
                fn changed(event: @import("../../contrib/tasks/common/taskService.zig").TaskEvent, self: *@This()) !void {
                    if (event.kind == .process_started) {
                        self.started = true;
                        if (self.workbench.terminal_controller.service) |service| if (service.getInstanceFromId(event.terminal_id)) |terminal| if (terminal.onData) |*output| {
                            self.output_listener = try output.listenDisposable(self, data);
                        };
                    }
                    if (event.kind == .process_ended) {
                        self.exit_code = event.exit_code;
                        if (self.output_listener) |listener| listener.dispose();
                        self.output_listener = null;
                    }
                }
            };
            var result: TaskResult = .{ .workbench = wb };
            defer result.output.deinit(std.testing.allocator);
            defer if (result.output_listener) |listener| listener.dispose();
            const listener = try host.task_service.on_did_state_change.listen(&result, TaskResult.changed);
            defer host.task_service.on_did_state_change.unlisten(listener);
            try wb.commands.execute("workbench.action.tasks.runTask");
            // Repeated builds put Recent tasks before Workspace tasks.
            // Select both levels by label, including on the recovery build.
            for ([_][]const u8{ "Workspace tasks", "build" }) |label| {
                const task_deadline = time_compat.milliTimestamp(io) + 15_000;
                select: while (time_compat.milliTimestamp(io) < task_deadline) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    if (picker.isVisible()) for (picker.items.items, 0..) |item, index| {
                        if (item == .item and std.mem.eql(u8, item.item.label, label)) {
                            picker.setActiveIndex(index);
                            picker.accept();
                            break :select;
                        }
                    };
                    time_compat.sleepMillis(io, 10);
                } else return error.CSharpTaskPickTimedOut;
            }
            const build_deadline = time_compat.milliTimestamp(io) + 90_000;
            while (result.exit_code == null and time_compat.milliTimestamp(io) < build_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                try driveGalleryTerminal(wb);
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(result.started);
            const exit_code = result.exit_code orelse return error.CSharpBuildTimedOut;
            if (exit_code != 0) std.log.warn("C# generated build task output (exit {d}): {s}", .{ exit_code, result.output.items });
            return exit_code;
        }

        test "Gallery integration: C# extension generates source, switches contexts and restarts Roslyn" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflowWithPaths("muhammad-sammy.csharp", "App/Program.cs", "using System.Text.Json;\nusing GalleryGenerated;\nConsole.WriteLine(JsonSerializer.Serialize(42, ProbeJsonContext.Default.Int32));\nConsole.WriteLine(SharedMarker.Context);\n", null, "{\"dotnet.defaultSolution\":\"Probe.sln\",\"dotnet.server.useOmnisharp\":false,\"dotnet.server.suppressMiscellaneousFilesToasts\":true}", .{}, &.{
                .{ .path = "App/Probe.csproj", .contents = "<Project Sdk=\"Microsoft.NET.Sdk\"><PropertyGroup><TargetFramework>net10.0</TargetFramework><OutputType>Exe</OutputType><ImplicitUsings>enable</ImplicitUsings></PropertyGroup><ItemGroup><Compile Include=\"../Shared.cs\" Link=\"Shared.cs\"/><ProjectReference Include=\"../Library/Library.csproj\"/></ItemGroup></Project>\n" },
                .{ .path = "App/GeneratedContext.cs", .contents = "using System.Text.Json.Serialization;\nnamespace GalleryGenerated;\n[JsonSerializable(typeof(int))]\ninternal partial class ProbeJsonContext : JsonSerializerContext { }\n" },
                .{ .path = "Library/Library.csproj", .contents = "<Project Sdk=\"Microsoft.NET.Sdk\"><PropertyGroup><TargetFramework>net10.0</TargetFramework><DefineConstants>LIBRARY_CONTEXT</DefineConstants></PropertyGroup><ItemGroup><Compile Include=\"../Shared.cs\" Link=\"Shared.cs\"/></ItemGroup></Project>\n" },
                .{ .path = "Shared.cs", .contents = "internal static class SharedMarker\n{\n#if LIBRARY_CONTEXT\n    public const string Context = \"Library\";\n#else\n    public const string Context = \"Probe\";\n#endif\n\n    public static string Read() => Context;\n}\n" },
                .{ .path = "global.json", .contents = "{\"sdk\":{\"version\":\"10.0.100\",\"rollForward\":\"disable\"}}" },
            }, verifyCSharpProjectCommands, &.{}, prepareCSharpProjectWorkspace);
        }

        fn prepareCSharpTestWorkspace(a: Allocator, io: Io, workspace: []const u8) !void {
            // Roslyn can classify a loose .cs file as Miscellaneous Files
            // before its project is loaded. Give the extension the same
            // explicit solution entry point used by the language fixtures.
            try writeCSharpSolution(io, workspace, "ProbeTests.sln");
            try runGalleryTool(a, io, workspace, &.{ "dotnet", "sln", "ProbeTests.sln", "add", "ProbeTests.csproj" });
            try runGalleryTool(a, io, workspace, &.{ "dotnet", "restore", "ProbeTests.sln", "--ignore-failed-sources" });
        }

        fn verifyCSharpTestCommand(host: *Extensions, wb: *terminal_window_type) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const editor = wb.activeTab().?.editor;
            const model = editor.model;
            // Hover can succeed on a miscellaneous file before Roslyn has
            // associated it with its solution. Running xUnit requires the
            // real project context, so wait for the extension's language
            // status rather than inferring readiness from hover alone.
            const project_deadline = time_compat.milliTimestamp(io) + 90_000;
            var project_ready = false;
            while (!project_ready and time_compat.milliTimestamp(io) < project_deadline) {
                try dispatchTestWindow(wb);
                const statuses = try host.services.language_status.getLanguageStatus(a, model);
                defer a.free(statuses);
                for (statuses) |status| {
                    if (std.mem.endsWith(u8, status.id, "csharp.projectContextStatus") and std.mem.indexOf(u8, status.label, "ProbeTests") != null) {
                        project_ready = true;
                        break;
                    }
                }
            }
            try std.testing.expect(project_ready);
            try expectGalleryHover(wb, try gallerySymbolPosition(model, 6, "Assert"), "Assert");
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const helper_path = try std.fs.path.join(arena.allocator(), &.{ wb.workspaceFolderPath().?, "Helper.cs" });
            try wb.openPath(helper_path);
            const helper = wb.activeTab().?.editor;
            try helper.setCursorPosition(Position.init(helper.model.getLineCount(), 1));
            try helper.insertText("// saved by extension\n");
            try wb.openPath(editor.path);
            try editor.setCursorPosition(Position.init(model.getLineCount(), 1));
            try editor.insertText("// saved by extension\n");
            try std.testing.expect(editor.isDirty() and helper.isDirty());
            for ([_]struct { line: usize, symbol: []const u8, passed: i64, failed: i64 }{
                .{ .line = 6, .symbol = "Passing", .passed = 1, .failed = 0 },
                .{ .line = 8, .symbol = "Failing", .passed = 0, .failed = 1 },
            }) |test_case| {
                try editor.setCursorPosition(try gallerySymbolPosition(model, test_case.line, test_case.symbol));
                // Deliver the cursor change through the normal event queue
                // before invoking the extension's selection-based command.
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                var command: ExtensionCommandProbe = .{ .allocator = arena.allocator() };
                const selection_request = try command.start(host, wb, "fixture.activeSelection");
                defer if (!command.done) host.host.rpc.cancel(selection_request);
                try command.wait(wb, 5_000);
                if (command.result != .object) return error.CSharpSelectionMissing;
                const active_line = command.result.object.get("line") orelse return error.CSharpSelectionMissing;
                const active_uri = command.result.object.get("uri") orelse return error.CSharpSelectionMissing;
                if (active_line != .integer or active_line.integer != @as(i64, @intCast(test_case.line - 1))) {
                    std.log.warn("C# selection mismatch: native line {d}, Node line {any}, URI {any}", .{ editor.modelCursorPosition().lineNumber, active_line, active_uri });
                    return error.CSharpSelectionMismatch;
                }
                const request = try command.start(host, wb, "dotnet.test.runTestsInContext");
                defer if (!command.done) host.host.rpc.cancel(request);
                try command.wait(wb, 120_000);
                if (command.result != .object) {
                    for (host.services.output_service.channels.items) |channel| {
                        if (std.ascii.findIgnoreCase(channel.descriptor.id, "muhammad-sammy.csharp") == null) continue;
                        channel.model.update(.Append, null) catch continue;
                        const content = channel.model.content;
                        if (content.len > 0) std.log.warn("C# test output ({s}): {s}", .{ channel.descriptor.id, content[content.len -| 16384..] });
                    }
                    return error.CSharpTestResultMissing;
                }
                try std.testing.expect(!editor.isDirty() and !helper.isDirty());
                for ([_][]const u8{ editor.path, helper_path }) |path| {
                    const contents = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, arena.allocator(), .limited(64 * 1024));
                    try std.testing.expect(std.mem.indexOf(u8, contents, "// saved by extension") != null);
                }
                const passed = command.result.object.get("testsPassed") orelse return error.CSharpTestResultMissing;
                const failed = command.result.object.get("testsFailed") orelse return error.CSharpTestResultMissing;
                try std.testing.expect(passed == .integer and failed == .integer);
                if (test_case.passed != passed.integer or test_case.failed != failed.integer) {
                    std.log.warn("C# {s} test results: passed {d}, failed {d}", .{ test_case.symbol, passed.integer, failed.integer });
                    for (host.services.output_service.channels.items) |channel| {
                        if (std.ascii.findIgnoreCase(channel.descriptor.id, "Test Log") == null) continue;
                        channel.model.update(.Append, null) catch continue;
                        std.log.warn("C# test log: {s}", .{channel.model.content});
                    }
                }
                try std.testing.expectEqual(test_case.passed, passed.integer);
                try std.testing.expectEqual(test_case.failed, failed.integer);
            }
        }

        test "Gallery integration: C# extension runs real xUnit tests at the editor cursor" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflowWithPaths("muhammad-sammy.csharp", "ProbeTests.cs", "using Xunit;\n\npublic class ProbeTests\n{\n    [Fact]\n    public void Passing() => Assert.Equal(2, 1 + 1);\n    [Fact]\n    public void Failing() => Assert.Equal(2, 1 + 2);\n}\n", null, "{\"dotnet.defaultSolution\":\"ProbeTests.sln\",\"dotnet.server.useOmnisharp\":false,\"dotnet.server.suppressMiscellaneousFilesToasts\":true}", .{}, &.{
                .{ .path = "Helper.cs", .contents = "public static class Helper { }\n" },
                .{ .path = "ProbeTests.csproj", .contents = "<Project Sdk=\"Microsoft.NET.Sdk\"><PropertyGroup><TargetFramework>net10.0</TargetFramework><IsTestProject>true</IsTestProject><IsPackable>false</IsPackable></PropertyGroup><ItemGroup><PackageReference Include=\"Microsoft.NET.Test.Sdk\" Version=\"17.12.0\"/><PackageReference Include=\"xunit\" Version=\"2.9.3\"/><PackageReference Include=\"xunit.runner.visualstudio\" Version=\"2.8.2\"/></ItemGroup></Project>\n" },
                .{ .path = "global.json", .contents = "{\"sdk\":{\"version\":\"10.0.100\",\"rollForward\":\"disable\"}}" },
            }, verifyCSharpTestCommand, &.{.{ .path = "host/test-fixtures/language-features", .is_under_development = true, .explicit_proposed_api = true }}, prepareCSharpTestWorkspace);
        }

        fn verifyCSharpTestCaller(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const a = std.testing.allocator;
            const editor = wb.activeTab().?.editor;
            const model = editor.model;
            try expectGalleryHover(wb, try gallerySymbolPosition(model, 7, "TranscriptOutput"), "TranscriptOutput");
            // A large workspace can publish hover before design-time MSBuild
            // finishes loading the referenced projects. Wait for cross-file
            // symbol resolution, not just the registered provider.
            const deadline = time_compat.milliTimestamp(io) + 90_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                if (wb.activeTab().?.editor != editor) try wb.openPath(editor.path);
                try editor.setCursorPosition(try gallerySymbolPosition(model, 7, "TranscriptOutput"));
                try std.testing.expect(runLspCommand(wb.extensionHostServices(), "editor.action.revealDefinition"));
                try waitNavigation(wb);
                const key = try std_uri.resourceKey(a, wb.activeTab().?.editor.model.uri());
                defer a.free(key);
                if (std.mem.endsWith(u8, key, "/TranscriptOutput.cs")) return;
                if (wb.quick_access.isOpen()) wb.quick_access.inputService().hide();
                const retry = time_compat.milliTimestamp(io) + 1000;
                while (time_compat.milliTimestamp(io) < retry) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    time_compat.sleepMillis(io, 10);
                }
            }
            for (host.services.output_service.channels.items) |channel| {
                if (std.ascii.findIgnoreCase(channel.descriptor.id, "muhammad-sammy.csharp") == null) continue;
                channel.model.update(.Append, null) catch continue;
                const content = channel.model.content;
                if (content.len > 0) std.log.warn("C# TestCaller output ({s}): {s}", .{ channel.descriptor.id, content[content.len -| 32768..] });
            }
            return error.CSharpTestCallerDefinitionMissing;
        }

        // Explicitly opt in to opening an existing TestCaller checkout; no
        // fixture files are written into it and the extension profile is temporary.
        test "C# local workspace: TestCaller Roslyn cross-file navigation" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const path = std.c.getenv("MINECODE_TESTCALLER_WORKSPACE") orelse return error.SkipZigTest;
            try verifyGalleryWorkflowInWorkspace("muhammad-sammy.csharp", "Program.cs", "", null, "{\"dotnet.server.useOmnisharp\":false,\"dotnet.server.suppressMiscellaneousFilesToasts\":true}", .{}, &.{}, verifyCSharpTestCaller, &.{}, null, std.mem.span(path));
        }

        test "Gallery integration: Java extension publishes a real JDT type diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("redhat.java", "src/Main.java", "public class Main { public static int answer() { return \"bad\"; } }\n", "cannot convert from String to int", "{\"java.server.launchMode\":\"Standard\",\"java.project.sourcePaths\":[\"src\"],\"java.configuration.updateBuildConfiguration\":\"automatic\",\"java.import.gradle.enabled\":false,\"java.import.maven.enabled\":false}", .{}, &.{}, null);
        }

        test "Gallery integration: Haskell extension publishes a real GHC type diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("haskell.haskell", "Main.hs", "module Main where\nanswer :: Int\nanswer = \"bad\"\nmain :: IO ()\nmain = print answer\n", "Couldn't match", "{\"haskell.manageHLS\":\"PATH\",\"haskell.serverExecutablePath\":\"haskell-language-server-wrapper\"}", .{}, &.{
                .{ .path = "hie.yaml", .contents = "cradle:\n  direct:\n    arguments: [Main.hs]\n" },
            }, null);
        }

        fn verifyHaskellGb(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const editor = wb.activeTab().?.editor;
            const position = try gallerySymbolPosition(editor.model, 49, "initialRegisters");
            wb.layout_api.layout();
            expectGalleryHover(wb, position, ":: Registers") catch |err| {
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "haskell.haskell") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const output = channel.model.content;
                    if (output.len > 0) std.log.warn("Haskell output: {s}", .{output[output.len -| 8192..]});
                }
                return err;
            };
            try expectGalleryCompletion(wb, Position.init(position.lineNumber, position.column + 10), "initialRegisters");
            try expectGalleryDefinition(wb, position, "/src/Registers.hs");
            try wb.openPath(editor.path);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var command: ExtensionCommandProbe = .{ .allocator = arena.allocator() };
            const restart_request = try command.start(host, wb, "haskell.commands.restartServer");
            defer if (!command.done) host.host.rpc.cancel(restart_request);
            try command.wait(wb, 90_000);
            // Allow the real restart to unregister and publish fresh providers.
            const deadline = time_compat.milliTimestamp(io) + 1000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try expectGalleryHover(wb, position, ":: Registers");
        }

        test "Haskell local workspace: gb completion, navigation and server restart" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const path = std.c.getenv("MINECODE_GB_WORKSPACE") orelse return error.SkipZigTest;
            try verifyGalleryWorkflowInWorkspace("haskell.haskell", "src/CPU.hs", "", null, "{\"haskell.manageHLS\":\"PATH\",\"haskell.serverExecutablePath\":\"haskell-language-server-wrapper\"}", .{}, &.{}, verifyHaskellGb, &.{}, null, std.mem.span(path));
        }

        test "Gallery integration: Rust Analyzer reports a real Cargo type diagnostic" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("rust-lang.rust-analyzer", "src/lib.rs", "pub fn answer() -> i32 { \"bad\" }\n", "expected i32", "{}", .{}, &.{
                .{ .path = "Cargo.toml", .contents = "[package]\nname = \"gallery_probe\"\nversion = \"0.1.0\"\nedition = \"2024\"\n" },
            }, null);
        }

        fn verifySwiftPackageTasks(host: *Extensions, workbench: *terminal_window_type) !void {
            const io = std.testing.io;
            const deadline = time_compat.milliTimestamp(io) + 30_000;
            var completed = false;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                for (host.services.output_service.channels.items) |channel| {
                    if (std.mem.indexOf(u8, channel.descriptor.id, "swiftlang.swift-vscode") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const output = channel.model.content;
                    if (std.mem.indexOf(u8, output, "Describing Package: ... done.") != null and
                        std.mem.indexOf(u8, output, "Determining Dependencies: ... done.") != null and
                        std.mem.indexOf(u8, output, "Resolving Dependencies: ... done.") != null)
                    {
                        completed = true;
                        break;
                    }
                }
                if (completed) break;
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(completed);
            try std.testing.expect(host.views_extension_point.?.getTreeView("projectPanel") != null);
        }

        test "Gallery integration: Swift extension diagnoses a SwiftPM project through SourceKit-LSP" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifyGalleryWorkflow("swiftlang.swift-vscode", "Sources/GalleryProbe/Probe.swift", "public func answer() -> Int { return \"bad\" }\n", "Cannot convert return expression", "{}", .{}, &.{
                .{ .path = "Package.swift", .contents = "// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: \"GalleryProbe\", targets: [.target(name: \"GalleryProbe\")])\n" },
            }, verifySwiftPackageTasks);
        }

        // Ask the registered extension provider at an existing prefix without
        // modifying the source of real local workspaces.
        fn expectGalleryCompletion(wb: *terminal_window_type, position: Position, expected: []const u8) !void {
            const io = std.testing.io;
            const editor = wb.activeTab().?.editor;
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const CompletionProbe = struct {
                expected: []const u8,
                complete: bool = false,
                found: bool = false,
                fn ready(context: *anyopaque, _: *anyopaque, result: anyerror!@import("../../../editor/common/languages/completion.zig").CompletionList) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.complete = true;
                    if (result) |list| {
                        defer list.dispose();
                        for (list.items) |item| {
                            if (std.mem.startsWith(u8, item.label, self.expected)) self.found = true;
                        }
                    } else |_| {}
                }
            };
            var probe: CompletionProbe = .{ .expected = expected };
            // Native word/snippet providers can match before the extension
            // language client has registered its deferred provider.
            const registration_deadline = time_compat.milliTimestamp(io) + 60_000;
            const registry = &wb.language_extensions.features.?.completion_provider;
            var pending: ?@import("../../../editor/common/languages/completion.zig").CompletionRequest = null;
            while (time_compat.milliTimestamp(io) < registration_deadline) {
                const providers = try registry.ordered(std.testing.allocator, editor.model, false);
                defer std.testing.allocator.free(providers);
                for (providers) |provider| if (provider.provide_completion_items_deferred) |request| {
                    pending = try request(provider.context, arena.allocator(), editor.model.interface(), position, .{}, .None);
                    if (pending != null) break;
                };
                if (pending != null) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            const request = pending orelse return error.GalleryCompletionMissing;
            defer request.cancel(request.context);
            request.on_complete(request.context, &probe, CompletionProbe.ready);
            const completion_deadline = time_compat.milliTimestamp(io) + 30_000;
            while (!probe.complete and time_compat.milliTimestamp(io) < completion_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(probe.complete and probe.found);
        }

        fn verifyAgentConsoleMobile(host: *Extensions, wb: *terminal_window_type) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            const editor = wb.activeTab().?.editor;
            wb.layout_api.layout();
            const position = try gallerySymbolPosition(editor.model, 104, "asInt");
            expectGalleryHover(wb, position, "asInt") catch |err| {
                for (host.services.output_service.channels.items) |channel| {
                    if (std.ascii.findIgnoreCase(channel.descriptor.id, "swiftlang.swift-vscode") == null) continue;
                    channel.model.update(.Append, null) catch continue;
                    const output = channel.model.content;
                    if (output.len > 0) std.log.warn("Swift output: {s}", .{output[output.len -| 8192..]});
                }
                return err;
            };
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            try expectGalleryCompletion(wb, Position.init(position.lineNumber, position.column + 2), "asInt");
            const deadline = time_compat.milliTimestamp(io) + 90_000;
            var navigated = false;
            while (time_compat.milliTimestamp(io) < deadline) {
                try editor.setCursorPosition(position);
                try std.testing.expect(runLspCommand(wb.extensionHostServices(), "editor.action.revealDefinition"));
                try waitNavigation(wb);
                const key = try std_uri.resourceKey(a, wb.activeTab().?.editor.model.uri());
                defer a.free(key);
                if (std.mem.endsWith(u8, key, "/Sources/Utilities/JSON.swift")) {
                    navigated = true;
                    break;
                }
                try wb.openPath(editor.path);
                if (wb.quick_access.isOpen()) wb.quick_access.inputService().hide();
                const retry = time_compat.milliTimestamp(io) + 1000;
                while (time_compat.milliTimestamp(io) < retry) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    time_compat.sleepMillis(io, 10);
                }
            }
            try std.testing.expect(navigated);
            // External Xcode BSP servers may not provide runnable test targets.
            // Observe discovery separately from the required language checks.
            const workspace = std.mem.span(std.c.getenv("MINECODE_AGENTCONSOLEMOBILE_WORKSPACE").?);
            try wb.openPath(try std.fs.path.join(arena.allocator(), &.{ workspace, "Tests/JSONValueTests.swift" }));
            const service = &wb.testing_service;
            var opened = false;
            const discovery_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (time_compat.milliTimestamp(io) < discovery_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (!opened and service.controllers.count() > 0) {
                    opened = try wb.showActivityById("workbench.view.extension.test");
                    if (opened) try wb.commands.execute("testing.refreshTests");
                }
                time_compat.sleepMillis(io, 10);
            }
            std.log.warn("Swift Xcode test discovery: {d} controllers, {d} items, {d} profiles", .{ service.controllers.count(), service.collection.items.count(), service.profiles.profiles.items.len });
        }

        test "Swift local workspace: AgentConsoleMobile completion and cross-file navigation" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const path = std.c.getenv("MINECODE_AGENTCONSOLEMOBILE_WORKSPACE") orelse return error.SkipZigTest;
            try verifyGalleryWorkflowInWorkspace("swiftlang.swift-vscode", "Sources/Models/AgentPreference.swift", "", null, "{}", .{}, &.{}, verifyAgentConsoleMobile, &.{}, null, std.mem.span(path));
        }

        test "Host integration: manifest commands activate lazily and preserve cross-extension arguments" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "caller");
            try tmp.dir.createDirPath(io, "target");
            try tmp.dir.writeFile(io, .{ .sub_path = "caller/package.json", .data = "{\"name\":\"lazy-caller\",\"publisher\":\"fixture\",\"version\":\"1.0.0\",\"engines\":{\"vscode\":\"*\"},\"main\":\"./main.js\",\"contributes\":{\"commands\":[{\"command\":\"fixture.lazy.call\",\"title\":\"Lazy Caller\"}]}}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "caller/main.js", .data = "exports.activate = context => { const vscode = require('vscode'); context.subscriptions.push(vscode.commands.registerCommand('fixture.lazy.call', async (input = 'original') => { const value = await vscode.commands.executeCommand('fixture.lazy.target', { value: input }); await vscode.commands.executeCommand('setContext', 'fixture.lazy.result', value); })); };" });
            try tmp.dir.writeFile(io, .{ .sub_path = "target/package.json", .data = "{\"name\":\"lazy-target\",\"publisher\":\"fixture\",\"version\":\"1.0.0\",\"engines\":{\"vscode\":\"*\"},\"main\":\"./main.js\",\"contributes\":{\"commands\":[{\"command\":\"fixture.lazy.target\",\"title\":\"Lazy Target\"}]}}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "target/main.js", .data = "exports.activate = context => context.subscriptions.push(require('vscode').commands.registerCommand('fixture.lazy.target', arg => arg.value + '-ok'));" });
            const caller = try tmp.dir.realPathFileAlloc(io, "caller", a);
            defer a.free(caller);
            const target = try tmp.dir.realPathFileAlloc(io, "target", a);
            defer a.free(target);
            const profile = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(profile);
            const window = try TestWindow.init(a, io, &.{}, 90, 24);
            defer window.deinit();
            const wb = window.workbench;
            const host = try Extensions.init(a, io, wb.extensionHostServices(), &.{ .{ .path = caller }, .{ .path = target } }, profile, "host/dist");
            defer host.deinit();
            try std.testing.expect(!host.commands_actor.?.registrations.contains("fixture.lazy.call"));
            try std.testing.expect(!host.commands_actor.?.registrations.contains("fixture.lazy.target"));
            try std.testing.expectEqualStrings("Lazy Caller", wb.commands.getRegistration("fixture.lazy.call").?.descriptor.title);
            try std.testing.expect(wb.commands.getRegistration("fixture.lazy.call").?.isInPalette());
            try wb.commands.execute("fixture.lazy.call");
            const keys = host.services.context_keys;
            const deadline = time_compat.milliTimestamp(io) + 10_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const value = keys.getValue("fixture.lazy.result");
                if (value == .string and std.mem.eql(u8, value.string, "original-ok")) break;
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(host.commands_actor.?.registrations.contains("fixture.lazy.call"));
            try std.testing.expect(host.commands_actor.?.registrations.contains("fixture.lazy.target"));
            try std.testing.expectEqualStrings("original-ok", keys.getValue("fixture.lazy.result").string);

            // A native step after an extension command must see its completed
            // side effects, even when that command awaits another extension.
            const Probe = struct {
                keys: @TypeOf(keys),
                observed: ?bool = null,

                fn run(context: *anyopaque) !void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    const value = self.keys.getValue("fixture.lazy.result");
                    self.observed = value == .string and std.mem.eql(u8, value.string, "batch-ok");
                }
            };
            var probe = Probe{ .keys = keys };
            try wb.commands.platform.register(.{ .id = "fixture.observe", .context = &probe, .run = Probe.run });
            defer wb.commands.platform.unregister("fixture.observe");
            {
                const input = try std.json.parseFromSlice(std.json.Value, a,
                    \\{"commands":[{"command":"fixture.lazy.call","args":"batch"},"fixture.observe"]}
                , .{});
                defer input.deinit();
                try wb.commands.get("runCommands").?.executeJson(a, &.{input.value});
            }
            const batch_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (probe.observed == null and time_compat.milliTimestamp(io) < batch_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(probe.observed orelse false);
        }

        test "Host integration: acknowledged live delta activates added extension and protects active removal" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDir(io, "old", .default_dir);
            try tmp.dir.createDir(io, "new", .default_dir);
            try tmp.dir.createDir(io, "inactive", .default_dir);
            try tmp.dir.createDir(io, "inactive-v2", .default_dir);
            try tmp.dir.writeFile(io, .{ .sub_path = "old/package.json", .data = "{\"name\":\"old\",\"publisher\":\"fixture\",\"version\":\"1.0.0\",\"engines\":{\"vscode\":\"*\"},\"main\":\"./main.js\",\"activationEvents\":[\"onCommand:fixture.inert\"]}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "old/main.js", .data = "exports.activate = () => {};" });
            try tmp.dir.writeFile(io, .{
                .sub_path = "inactive/package.json",
                .data =
                \\{"name":"inactive","publisher":"fixture","version":"1.0.0","engines":{"vscode":"*"},"main":"./main.js",
                \\"activationEvents":["onCommand:fixture.inactive.run"],"contributes":{
                \\"commands":[{"command":"fixture.inactive.run","title":"Inactive Command"}],
                \\"configuration":{"properties":{"fixture.inactive.enabled":{"type":"boolean","default":true}}},
                \\"configurationDefaults":{"fixture.inactive.enabled":false},
                \\"viewsContainers":{"activitybar":[{"id":"inactive","title":"Inactive"}]},
                \\"views":{"inactive":[{"id":"fixture.inactive.tree","name":"Inactive Tree","visibility":"hidden"}]},
                \\"terminal":{"profiles":[{"id":"fixture.inactive.profile","title":"Inactive Profile"}]},
                \\"languages":[{"id":"fixture-live","aliases":["Fixture Live"],"extensions":[".livex"]}],
                \\"grammars":[{"language":"fixture-live","scopeName":"source.fixture-live","path":"./grammar.json"}],
                \\"snippets":[{"language":"fixture-live","path":"./snippets.json"}],
                \\"themes":[{"id":"fixture-live-theme","label":"Fixture Theme","uiTheme":"vs-dark","path":"./theme.json"}],
                \\"iconThemes":[{"id":"fixture-live-icons","label":"Fixture Icons","path":"./icons.json"}],
                \\"unportedMetadata":{}}}
                ,
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "inactive/main.js", .data = "exports.activate = () => {};" });
            try tmp.dir.writeFile(io, .{ .sub_path = "inactive/grammar.json", .data = "{\"scopeName\":\"source.fixture-live\",\"patterns\":[{\"match\":\"//.*$\",\"name\":\"comment.line.fixture-live\"}]}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "inactive/snippets.json", .data = "{\"Fixture\":{\"prefix\":\"fixture-prefix\",\"body\":\"fixture-body\"}}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "inactive/theme.json", .data = "{\"colors\":{},\"tokenColors\":[]}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "inactive/icons.json", .data = "{\"iconDefinitions\":{\"fixture\":{\"fontColor\":\"#123456\"}},\"languageIds\":{\"fixture-live\":\"fixture\"}}" });
            try tmp.dir.writeFile(io, .{
                .sub_path = "inactive-v2/package.json",
                .data =
                \\{"name":"inactive","publisher":"fixture","version":"2.0.0","engines":{"vscode":"*"},"main":"./main.js",
                \\"activationEvents":["onCommand:fixture.inactive.run"],"contributes":{
                \\"configuration":{"properties":{"fixture.inactive.enabled":{"type":"boolean","default":true}}},
                \\"languages":[{"id":"fixture-live","aliases":["Fixture Live"],"extensions":[".livex"]}],
                \\"grammars":[{"language":"fixture-live","scopeName":"source.fixture-live","path":"./grammar.json"}]}}
                ,
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "inactive-v2/main.js", .data = "exports.activate = () => {};" });
            try tmp.dir.writeFile(io, .{ .sub_path = "inactive-v2/grammar.json", .data = "{\"scopeName\":\"source.fixture-live\",\"patterns\":[{\"match\":\"word\",\"name\":\"keyword.fixture-live\"}]}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "sample.livex", .data = "word // comment\n" });
            try tmp.dir.writeFile(io, .{
                .sub_path = "new/package.json",
                .data =
                \\{"name":"new","publisher":"fixture","version":"1.0.0","engines":{"vscode":"*"},"main":"./main.js",
                \\"activationEvents":["onStartupFinished"],"contributes":{
                \\"commands":[{"command":"fixture.delta.hello","title":"Delta Hello"}],
                \\"configuration":{"properties":{"fixture.delta.greeting":{"type":"string","default":"initial"}}},
                \\"configurationDefaults":{"fixture.delta.greeting":"from installed defaults"}}}
                ,
            });
            try tmp.dir.writeFile(io, .{
                .sub_path = "new/main.js",
                .data =
                \\exports.activate = async context => {
                \\  const vscode = require('vscode');
                \\  const greeting = vscode.workspace.getConfiguration('fixture.delta').get('greeting');
                \\  await vscode.commands.executeCommand('setContext', 'fixture.delta.greeting', greeting);
                \\  context.subscriptions.push(vscode.commands.registerCommand('fixture.delta.hello', () => greeting));
                \\};
                ,
            });
            const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(root);
            const old_path = try std.fs.path.join(allocator, &.{ root, "old" });
            defer allocator.free(old_path);
            const new_path = try std.fs.path.join(allocator, &.{ root, "new" });
            defer allocator.free(new_path);
            const inactive_path = try std.fs.path.join(allocator, &.{ root, "inactive" });
            defer allocator.free(inactive_path);
            const updated_path = try std.fs.path.join(allocator, &.{ root, "inactive-v2" });
            defer allocator.free(updated_path);
            const sample_path = try std.fs.path.join(allocator, &.{ root, "sample.livex" });
            defer allocator.free(sample_path);
            const window = try TestWindow.init(allocator, io, &.{sample_path}, 80, 24);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.lifecycle.setPhase(.Restored);
            workbench.enableAsyncTokenization();
            try std.testing.expectEqualStrings("plaintext", workbench.activeTab().?.editor.languageId());
            const host = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{.{ .path = old_path }}, root, "host/dist");
            defer host.deinit();
            const deadline = time_compat.milliTimestamp(io) + 10_000;
            while (host.eager_start_request != null and time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(host.eager_start_request == null);
            const Result = struct {
                done: bool = false,
                accepted: bool = false,
                fn complete(context: *anyopaque, accepted: bool) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.done = true;
                    self.accepted = accepted;
                }
            };
            var result: Result = .{};
            const completion: Extensions.DeltaCompletion = .{ .context = &result, .complete = Result.complete };
            try std.testing.expectEqual(Extensions.DeltaResult.pending, try host.applyDescriptionDelta(&.{ .{ .path = old_path }, .{ .path = inactive_path } }, completion));
            const inactive_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (!result.done and time_compat.milliTimestamp(io) < inactive_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(result.done and result.accepted);
            try std.testing.expect(!host.activation_started.contains("fixture.inactive"));
            try std.testing.expect(workbench.commands.get("fixture.inactive.run") != null);
            try std.testing.expect(host.views_extension_point.?.getTreeView("fixture.inactive.tree") != null);
            try std.testing.expectEqual(@as(usize, 1), workbench.terminal_controller.service.?.profile_service.profiles.items.len);
            try std.testing.expect(!workbench.configuration.?.getBool("fixture.inactive.enabled", true));
            try std.testing.expectEqualStrings("fixture-live", workbench.activeTab().?.editor.languageId());
            const text_mate = @import("../../services/textMate/browser/textMateTokenizationFeature.zig");
            const token_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (text_mate.hasPendingLoads() and time_compat.milliTimestamp(io) < token_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(!text_mate.hasPendingLoads());
            const model = workbench.activeTab().?.editor.model;
            model.forceTokenization(1);
            {
                var tokens = try model.tokenization().getLineTokens(1);
                defer tokens.deinit();
                var found_comment = false;
                for (0..tokens.getCount()) |index| {
                    if (tokens.getStandardTokenType(index) == .Comment) found_comment = true;
                }
                try std.testing.expect(found_comment);
            }
            try std.testing.expect(workbench.theme_controller.theme_service.?.findThemeSettingsId("fixture-live-theme") != null);
            try std.testing.expectEqualStrings("fixture-live-icons", workbench.theme_controller.theme_service.?.file_icon_registry.?.icon_themes[0].id);
            {
                const FileIconTheme = @import("../../services/themes/browser/fileIconThemeData.zig").FileIconThemeData;
                var icon_arena = std.heap.ArenaAllocator.init(allocator);
                defer icon_arena.deinit();
                const icons = FileIconTheme.load(icon_arena.allocator(), io, workbench.theme_controller.theme_service.?.file_icon_registry, "fixture-live-icons", "", .{ .r = 0, .g = 0, .b = 0 });
                const icon = icons.forFile("sample.livex", null).?;
                try std.testing.expectEqual(@as(u8, 0x12), icon.color.r);
                try std.testing.expectEqual(@as(u8, 0x34), icon.color.g);
                try std.testing.expectEqual(@as(u8, 0x56), icon.color.b);
            }
            {
                var scratch = std.heap.ArenaAllocator.init(allocator);
                defer scratch.deinit();
                const service = try workbench.instantiation.invokeFunction(@import("../../contrib/snippets/browser/snippets.zig").getSnippetsService, .{});
                const support: @import("../../contrib/snippets/browser/snippetCompletionProvider.zig").SnippetCompletionProvider = .{ .service = service };
                const provider = support.interface();
                const snippets = try provider.provide_completion_items(provider.context, scratch.allocator(), model.interface(), .{ .lineNumber = 1, .column = 1 }, .{}, @import("../../../base/common/cancellation.zig").CancellationToken.None);
                defer snippets.dispose();
                try std.testing.expectEqualStrings("fixture-prefix", snippets.items[0].label);
            }
            // Replace the inactive extension in place. Its removed extension
            // points must disappear and the existing model must retokenize
            // with the replacement grammar rather than the cached scope.
            result = .{};
            try std.testing.expectEqual(Extensions.DeltaResult.pending, try host.applyDescriptionDelta(&.{ .{ .path = old_path }, .{ .path = updated_path } }, completion));
            const update_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (!result.done and time_compat.milliTimestamp(io) < update_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(result.done and result.accepted);
            try std.testing.expectEqualStrings("fixture-live", workbench.activeTab().?.editor.languageId());
            try std.testing.expect(workbench.configuration.?.getBool("fixture.inactive.enabled", false));
            try std.testing.expect(workbench.commands.get("fixture.inactive.run") == null);
            try std.testing.expect(host.views_extension_point.?.getTreeView("fixture.inactive.tree") == null);
            try std.testing.expect(workbench.terminal_controller.service.?.profile_service.profiles.items.len == 0);
            const reset_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (text_mate.hasPendingLoads() and time_compat.milliTimestamp(io) < reset_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(!text_mate.hasPendingLoads());
            model.forceTokenization(1);
            {
                var tokens = try model.tokenization().getLineTokens(1);
                defer tokens.deinit();
                for (0..tokens.getCount()) |index| try std.testing.expect(tokens.getStandardTokenType(index) != .Comment);
            }
            result = .{};
            try std.testing.expectEqual(Extensions.DeltaResult.pending, try host.applyDescriptionDelta(&.{.{ .path = new_path }}, completion));
            // Acknowledgement precedes the added extension's activation.
            const delta_deadline = time_compat.milliTimestamp(io) + 10_000;
            while ((!result.done or !host.commands_actor.?.registrations.contains("fixture.delta.hello")) and time_compat.milliTimestamp(io) < delta_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(result.done and result.accepted);
            try std.testing.expectEqual(@as(usize, 1), host.descriptions.len);
            try std.testing.expectEqualStrings("fixture.new", host.descriptions[0].identifier);
            try std.testing.expect(workbench.commands.get("fixture.delta.hello") != null);
            try std.testing.expect(workbench.commands.get("fixture.inactive.run") == null);
            try std.testing.expect(host.views_extension_point.?.getTreeView("fixture.inactive.tree") == null);
            try std.testing.expect(workbench.terminal_controller.service.?.profile_service.profiles.items.len == 0);
            try std.testing.expect(workbench.configuration.?.registry.getConfigurationProperties().get("fixture.inactive.enabled") == null);
            try std.testing.expectEqualStrings("plaintext", workbench.activeTab().?.editor.languageId());
            try std.testing.expect(workbench.theme_controller.theme_service.?.findThemeSettingsId("fixture-live-theme") == null);
            try std.testing.expect(workbench.theme_controller.theme_service.?.file_icon_registry.?.icon_themes.len == 0);
            try std.testing.expect(@import("../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry.instance.get("fixture-live") == null);
            const keys = host.services.context_keys;
            try std.testing.expectEqualStrings("from installed defaults", keys.getValue("fixture.delta.greeting").string);
            try std.testing.expect(host.activation_started.contains("fixture.new"));
            try std.testing.expectEqual(Extensions.DeltaResult.restart_required, try host.applyDescriptionDelta(&.{}, completion));
        }

        test "editor-pane disposal detaches listeners before the editor is destroyed" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "owned.txt", .data = "alpha" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "owned.txt", &path_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 40, 9);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();

            var content_calls: usize = 0;
            var scroll_calls: usize = 0;
            const content_listener = ChangeListener{ .context = &content_calls, .callback = countListenerCall };
            const scroll_listener = ChangeListener{ .context = &scroll_calls, .callback = countListenerCall };

            // An editor that the workbench still owns is detached normally.
            const owned = workbench.activeTab().?.editor;
            owned.addWorkingCopyContentListener(content_listener);
            owned.addScrollListener(scroll_listener);
            owned.removeWorkingCopyContentListener(content_listener);
            owned.removeScrollListener(scroll_listener);
            try owned.typeCharacter("x");
            owned.emitCurrentViewState();
            try std.testing.expectEqual(@as(usize, 0), content_calls);
            try std.testing.expectEqual(@as(usize, 0), scroll_calls);
            // A clean editor closes without the dirty confirmation.
            try owned.save();

            // A live editor outside this pane must keep its own listeners.
            var stale = try Editor.createFromText(allocator, io, "beta", "stale.txt", 40, 9);
            defer {
                stale.deinit();
                allocator.destroy(stale);
            }
            stale.addWorkingCopyContentListener(content_listener);
            stale.addScrollListener(scroll_listener);
            try stale.typeCharacter("y");
            stale.emitCurrentViewState();
            try std.testing.expect(content_calls > 0);
            try std.testing.expect(scroll_calls > 0);

            // The former Ctrl-W crash now retires subscriptions before tab deinit
            // releases the editor. The callback must run exactly once.
            try workbench.activeTab().?.ensureControllers();
            const tab = workbench.activeTab().?;
            const closed = tab.editor;
            const Detach = struct {
                editor: ?*Editor,
                content: ChangeListener,
                scroll: ChangeListener,
                count: usize = 0,
                fn onDispose(_: void, self: *@This()) !void {
                    const editor = self.editor orelse return error.AlreadyDisposed;
                    editor.removeWorkingCopyContentListener(self.content);
                    editor.removeScrollListener(self.scroll);
                    self.editor = null;
                    self.count += 1;
                }
            };
            var detach: Detach = .{ .editor = closed, .content = content_listener, .scroll = scroll_listener };
            closed.addWorkingCopyContentListener(content_listener);
            closed.addScrollListener(scroll_listener);
            _ = try tab.listenWillDispose(&detach, Detach.onDispose);
            try workbench.commands.execute("workbench.action.closeActiveEditor");
            try std.testing.expect(detach.editor == null);
            try std.testing.expectEqual(@as(usize, 1), detach.count);
        }

        test "insert-mode Backspace and Delete run the core editor commands" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "commands.zig", .data = "abc" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "commands.zig", &path_buffer);
            const window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 40, 8);
            defer window.deinit();
            const workbench = window.workbench;
            workbench.focusEditor();
            const tab = workbench.activeTab().?;
            try tab.ensureControllers();
            const editor = tab.editor;

            // Some editor actions delegate to `deleteLeft`; the key is not an edit by
            // itself, so the registered core command must perform the edit.
            try editor.setSelections(&[_]Selection{Selection.init(1, 4, 1, 4)});
            try workbench.commands.execute("deleteLeft");
            const after_backspace = try editor.model.getValue(.TextDefined, false);
            defer after_backspace.deinit();
            try std.testing.expectEqualStrings("ab", after_backspace.items);
            try std.testing.expectEqual(Position.init(1, 3), editor.modelCursorPosition());

            // DeleteInInsertMode delegates to `deleteRight`.
            try editor.setSelections(&[_]Selection{Selection.init(1, 1, 1, 1)});
            try workbench.commands.execute("deleteRight");
            const after_delete = try editor.model.getValue(.TextDefined, false);
            defer after_delete.deinit();
            try std.testing.expectEqualStrings("b", after_delete.items);
            try std.testing.expectEqual(Position.init(1, 1), editor.modelCursorPosition());

            // The extension host's `default:type` command takes the JSON payload
            // through the same registered command path as other executeCommand calls.
            var parsed = try std.json.parseFromSlice(std.json.Value, allocator, "[{\"text\":\"X\"}]", .{});
            defer parsed.deinit();
            _ = try workbench.commands.platform.executeWithArgument(
                "default:type",
                @import("../../../platform/commands/common/commands.zig").CommandArgument.from(std.json.Value, &parsed.value),
            );
            const after_type = try editor.model.getValue(.TextDefined, false);
            defer after_type.deinit();
            try std.testing.expectEqualStrings("Xb", after_type.items);
        }

        // The Node host serializes VS Code URIs (including lower-cased,
        // percent-encoded drive letters). Compare the decoded file identity.
        fn expectFileResource(arena: Allocator, expected: std.Uri, serialized: []const u8) !void {
            const actual = try std.Uri.parse(serialized);
            const expected_key = try std_uri.resourceKey(arena, expected);
            const actual_key = try std_uri.resourceKey(arena, actual);
            const prefix = "file:///";
            if (@import("builtin").os.tag == .windows and
                std.mem.startsWith(u8, expected_key, prefix) and std.mem.startsWith(u8, actual_key, prefix) and
                expected_key.len > prefix.len + 1 and actual_key.len > prefix.len + 1 and
                expected_key[prefix.len + 1] == ':' and actual_key[prefix.len + 1] == ':')
            {
                try std.testing.expectEqual(std.ascii.toLower(expected_key[prefix.len]), std.ascii.toLower(actual_key[prefix.len]));
                try std.testing.expectEqualStrings(expected_key[prefix.len + 1 ..], actual_key[prefix.len + 1 ..]);
            } else {
                try std.testing.expectEqualStrings(expected_key, actual_key);
            }
        }

        fn waitNavigation(workbench: *terminal_window_type) !void {
            return waitNavigationFor(workbench, 5_000);
        }

        fn waitNavigationFor(workbench: *terminal_window_type, timeout_ms: i64) !void {
            const deadline = time_compat.milliTimestamp(std.testing.io) + timeout_ms;
            while (workbench.symbol_navigation.pending_navigation != null and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(workbench.symbol_navigation.pending_navigation == null);
        }

        fn waitReferences(workbench: *terminal_window_type) !void {
            const deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while (workbench.references_view.pending_search != null and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(workbench.references_view.pending_search == null);
        }

        test "Host integration: public reference commands and workspace saveAll reach shared editor services" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "source.json", .data = "{\n}\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "target.json", .data = "é😀x\n" });
            const source_path = try tmp.dir.realPathFileAlloc(io, "source.json", a);
            defer a.free(source_path);
            const target_path = try tmp.dir.realPathFileAlloc(io, "target.json", a);
            defer a.free(target_path);
            const profile = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(profile);
            const window = try TestWindow.init(a, io, &.{ source_path, target_path }, 80, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            try wb.openPath(source_path);
            const source = wb.activeTab().?.editor;
            try wb.openPath(target_path);
            const target = wb.activeTab().?.editor;
            try wb.openPath(source_path);
            const host = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/language-features", .is_under_development = true, .explicit_proposed_api = true }}, profile, "host/dist");
            defer host.deinit();
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const scratch = arena.allocator();
            const source_uri = try std_uri.encodedResource(scratch, source.model.uri());
            const target_uri = try std_uri.encodedResource(scratch, target.model.uri());
            try ExtensionCommandProbe.waitForRegistration(host, wb, "fixture.executeReferences");
            var references: ExtensionCommandProbe = .{ .allocator = scratch, .command_id = "fixture.executeReferences" };
            const request = try host.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{ .{ .json = .{ .string = "fixture.executeReferences" } }, .{ .json = .{ .string = source_uri } }, .{ .json = .{ .string = target_uri } } }, null, .{ .context = &references, .callback = ExtensionCommandProbe.ready });
            defer if (!references.done) host.host.rpc.cancel(request);
            try references.wait(wb, 5000);
            if (references.result != .array) return error.InvalidReferencesResult;
            try std.testing.expectEqual(@as(usize, 3), references.result.array.items.len);
            const external_reference = references.result.array.items[2].object;
            // The extension host serializes URI.toString() with a normalized
            // drive letter and encoded colon on Windows. Compare resource
            // identity instead of assuming both serializers spell it alike.
            const expected_reference_key = try std_uri.resourceKey(scratch, target.model.uri());
            const actual_reference_key = try std_uri.resourceKey(scratch, try std.Uri.parse(external_reference.get("uri").?.string));
            try std.testing.expectEqualStrings(expected_reference_key, actual_reference_key);
            try std.testing.expectEqual(@as(i64, 3), external_reference.get("start").?.integer);
            const ReferencesController = @import("../../../editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController;
            var references_controller: ?*ReferencesController = null;
            const references_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (references_controller == null and time_compat.milliTimestamp(std.testing.io) < references_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (wb.activeTab()) |tab| if (tab.editor.getContribution(ReferencesController)) |candidate| {
                    if (candidate.widget != null and candidate.model != null) references_controller = candidate;
                };
            }
            const model = if (references_controller) |controller| controller.model.? else return error.ReferencePickerMissing;
            const index = for (model.references, 0..) |reference, index| {
                if (std.mem.endsWith(u8, reference.uri(), "/target.json")) break index;
            } else return error.ReferenceTargetMissing;
            const owner = references_controller.?;
            owner.widget.?.setSelection(&model.references[index]);
            owner.openSelected();
            const target_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (wb.activeTab().?.editor != target and time_compat.milliTimestamp(std.testing.io) < target_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            }
            try std.testing.expectEqual(target, wb.activeTab().?.editor);
            const selection = (try target.getModelSelections());
            defer a.free(selection);
            try std.testing.expectEqual(@as(usize, 7), selection[0].startColumn);
            try std.testing.expectEqual(@as(usize, 8), selection[0].endColumn);
            // Both dirty editors go through the real onWillSave participant.
            var command: ExtensionCommandProbe = .{ .allocator = scratch };
            const enable = try command.start(host, wb, "fixture.enableSaveParticipant");
            defer if (!command.done) host.host.rpc.cancel(enable);
            try command.wait(wb, 5000);
            try target.setCursorPosition(Position.init(1, target.model.getLineMaxColumn(1)));
            try target.insertText("!");
            try wb.openPath(source_path);
            try source.setCursorPosition(Position.init(1, 1));
            try source.insertText(" ");
            try std.testing.expect(source.isDirty() and target.isDirty());
            const save = try command.start(host, wb, "fixture.saveAll");
            defer if (!command.done) host.host.rpc.cancel(save);
            try command.wait(wb, 10_000);
            try std.testing.expect(command.result == .bool and command.result.bool);
            try std.testing.expect(!source.isDirty() and !target.isDirty());
            const source_bytes = try tmp.dir.readFileAlloc(io, "source.json", scratch, .limited(1024));
            const target_bytes = try tmp.dir.readFileAlloc(io, "target.json", scratch, .limited(1024));
            try std.testing.expectEqualStrings("  {\n}\n", source_bytes);
            try std.testing.expectEqualStrings(" é😀x!\n", target_bytes);
            for ([_]usize{ 2, 1 }) |line| {
                if (line == 2) {
                    const pane = wb.activeTab().?;
                    var frame: std.Io.Writer.Allocating = .init(std.testing.allocator);
                    defer frame.deinit();
                    wb.preparePresentation();
                    try wb.ui_window.render(&frame.writer, .{});
                    const bounds = pane.element.?.boundingRect();
                    const x = bounds.x.snap() + source.gutterWidth();
                    const y = bounds.y.snap() + 1;
                    try TestWindow.dispatchWindowPointer(wb, .{ .kind = .down, .button = .left, .x = x, .y = y });
                    try TestWindow.dispatchWindowPointer(wb, .{ .kind = .up, .button = .left, .x = x, .y = y });
                } else try source.setCursorPosition(Position.init(line, 1));
                // Selection deltas must already be in wire order before a
                // dependent command, without a host pump or window turn.
                try std.testing.expectEqual(line, host.last_selections.items[0].endLineNumber);
                const selection_request = try command.start(host, wb, "fixture.activeSelection");
                defer if (!command.done) host.host.rpc.cancel(selection_request);
                try command.wait(wb, 5000);
                try std.testing.expect(command.result == .object);
                const expected_source_key = try std_uri.resourceKey(scratch, source.model.uri());
                const actual_source_key = try std_uri.resourceKey(scratch, try std.Uri.parse(command.result.object.get("uri").?.string));
                try std.testing.expectEqualStrings(expected_source_key, actual_source_key);
                try std.testing.expectEqual(@as(usize, line), host.last_selections.items[0].endLineNumber);
                try std.testing.expectEqual(@as(i64, @intCast(line - 1)), command.result.object.get("line").?.integer);
            }
        }

        test "Host integration: path completion fixture covers workspace.fs, findFiles, configuration and watchers" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            try std.Io.Dir.cwd().access(io, "host/test-fixtures/path-completion/package.json", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "workspace/nested");
            try tmp.dir.createDirPath(io, "workspace/skip");
            try tmp.dir.createDirPath(io, "profile");
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/tsconfig.json", .data = "{\"compilerOptions\":{\"baseUrl\":\".\"}}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/nested/a.json", .data = "{}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/skip/ignored.json", .data = "{}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/readme.txt", .data = "hi" });
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.hidden.txt", .data = "hidden" });
            try tmp.dir.writeFile(io, .{
                .sub_path = "profile/settings.json",
                .data = "{\"pathCompletionFixture.showHiddenFiles\":true,\"pathCompletionFixture.mappings\":{\"@\":\"${workspaceFolder}/nested\"},\"files.exclude\":{\"**/ignored.json\":true}}",
            });
            const workspace = try tmp.dir.realPathFileAlloc(io, "workspace", allocator);
            defer allocator.free(workspace);
            const profile = try tmp.dir.realPathFileAlloc(io, "profile", allocator);
            defer allocator.free(profile);
            const settings_path = try tmp.dir.realPathFileAlloc(io, "profile/settings.json", allocator);
            defer allocator.free(settings_path);

            const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 30, .{
                .initial_user_settings_paths = &.{settings_path},
            }, null);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setWorkspaceFolders(&.{workspace});
            try TestWindow.restoreContributions(wb);
            try wb.language_extensions.enable();

            var host = try Extensions.init(allocator, io, wb.extensionHostServices(), &.{
                .{ .path = "host/test-fixtures/path-completion", .is_under_development = true },
            }, profile, "host/dist");
            defer host.deinit();
            const ready_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (host.eager_start_request != null and time_compat.milliTimestamp(io) < ready_deadline) try dispatchTestWindow(wb);
            try std.testing.expect(host.eager_start_request == null);

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const scratch = arena.allocator();
            const folder_uri = try std_uri.encodedResource(scratch, .{ .scheme = "file", .path = .{ .raw = workspace } });
            const probe_values = [_]std.json.Value{.{ .string = folder_uri }};
            const probe = try runExtensionCommand(host, wb, scratch, "fixture.pathProbe", &probe_values);
            try std.testing.expect(probe == .object);
            const result = probe.object;

            const entries = result.get("entries") orelse return error.MissingProbeEntries;
            try std.testing.expect(entries == .array);
            try std.testing.expectEqual(@as(usize, 5), entries.array.items.len);
            const stats = result.get("stats") orelse return error.MissingProbeStats;
            try std.testing.expect(stats == .array);
            try std.testing.expectEqual(entries.array.items.len, stats.array.items.len);
            for (stats.array.items) |stat| {
                try std.testing.expect(stat == .object);
                try std.testing.expectEqual(stat.object.get("type").?.integer, stat.object.get("statType").?.integer);
            }
            try std.testing.expectEqualStrings("{\"compilerOptions\":{\"baseUrl\":\".\"}}", result.get("tsconfig").?.string);

            const found = result.get("found") orelse return error.MissingProbeFound;
            try std.testing.expect(found == .array);
            try std.testing.expectEqual(@as(usize, 2), found.array.items.len);
            try std.testing.expectEqualStrings("nested/a.json", found.array.items[0].string);
            try std.testing.expectEqualStrings("tsconfig.json", found.array.items[1].string);
            try std.testing.expect(result.get("showHiddenFiles").?.bool);
            try std.testing.expectEqualStrings("${workspaceFolder}/nested", result.get("mappings").?.object.get("@").?.string);
            try std.testing.expect(result.get("exclude").?.object.get("**/ignored.json").?.bool);
            const text_files = @import("../../services/textfile/common/textFileService.zig");
            try std.testing.expect(text_files.samePath(allocator, io, workspace, result.get("workspaceFolder").?.string));

            const watch_ready_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (time_compat.milliTimestamp(io) < watch_ready_deadline) {
                const actor_ready = if (host.file_events_actor) |*actor| actor.watches.count() > 0 else false;
                if (actor_ready and wb.disk_resource_provider.isWatchReady()) break;
                try dispatchTestWindow(wb);
            }
            try std.testing.expect(host.file_events_actor != null);
            try std.testing.expect(host.file_events_actor.?.watches.count() > 0);
            try std.testing.expect(wb.disk_resource_provider.isWatchReady());
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/event.watch", .data = "one" });
            try waitForPathWatcherEvent(host, wb, scratch, "created:event.watch");
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/event.watch", .data = "two" });
            try waitForPathWatcherEvent(host, wb, scratch, "changed:event.watch");
            try tmp.dir.deleteFile(io, "workspace/event.watch");
            try waitForPathWatcherEvent(host, wb, scratch, "deleted:event.watch");
        }

        test "Host integration: path completion fixture completes paths in a normal editor" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const Suggest = @import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;
            const Completion = @import("../../../editor/common/languages/completion.zig");
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            try std.Io.Dir.cwd().access(io, "host/test-fixtures/path-completion/package.json", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "workspace/folder");
            try tmp.dir.createDirPath(io, "profile");
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/main.js", .data = "import x from \".\";\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/target.js", .data = "export default 1;\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/folder/inside.js", .data = "export default 2;\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/.hidden.js", .data = "hidden\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/ignored.js", .data = "ignored\n" });
            try tmp.dir.writeFile(io, .{
                .sub_path = "profile/settings.json",
                .data = "{\"pathCompletionFixture.autoSlashAfterDirectory\":true,\"pathCompletionFixture.autoTriggerNextSuggestion\":true,\"files.exclude\":{\"**/ignored.js\":true}}",
            });
            const workspace = try tmp.dir.realPathFileAlloc(io, "workspace", allocator);
            defer allocator.free(workspace);
            const profile = try tmp.dir.realPathFileAlloc(io, "profile", allocator);
            defer allocator.free(profile);
            const settings_path = try tmp.dir.realPathFileAlloc(io, "profile/settings.json", allocator);
            defer allocator.free(settings_path);
            const main_path = try tmp.dir.realPathFileAlloc(io, "workspace/main.js", allocator);
            defer allocator.free(main_path);

            const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 30, .{
                .initial_user_settings_paths = &.{settings_path},
            }, null);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setWorkspaceFolders(&.{workspace});
            try wb.openPath(main_path);
            try wb.language_extensions.enable();

            var host = try Extensions.init(allocator, io, wb.extensionHostServices(), &.{
                .{ .path = "host/test-fixtures/path-completion", .is_under_development = true },
            }, profile, "host/dist");
            defer host.deinit();
            const ready_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (host.eager_start_request != null and time_compat.milliTimestamp(io) < ready_deadline) try dispatchTestWindow(wb);
            try std.testing.expect(host.eager_start_request == null);

            const tab = wb.activeTab() orelse return error.MissingEditor;
            const editor = tab.editor;
            try std.testing.expectEqualStrings("javascript", editor.model.getLanguageId());
            try editor.setCursorPosition(Position.init(1, "import x from \".".len + 1));
            wb.focusEditor();
            const controller = editor.getContribution(Suggest) orelse return error.MissingSuggestController;
            try editor.typeCharacter("/");

            const folder_index = try waitForSuggestion(wb, controller, "folder", 10_000);
            const folder_item = findSuggestion(controller, "folder") orelse return error.MissingFolderSuggestion;
            try std.testing.expectEqual(Completion.CompletionItemKind.Folder, folder_item.kind);
            try std.testing.expectEqualStrings("folder/", folder_item.insert_text);
            try std.testing.expect(folder_item.command != null);
            try std.testing.expectEqualStrings("editor.action.triggerSuggest", folder_item.command.?.id);
            try std.testing.expect(findSuggestion(controller, "target.js") != null);
            try std.testing.expect(findSuggestion(controller, ".hidden.js") == null);
            try std.testing.expect(findSuggestion(controller, "ignored.js") == null);

            try std.testing.expect(controller.model.select(folder_index));
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            const after_folder = try editor.model.getLineContent(1);
            defer after_folder.deinit();
            try std.testing.expectEqualStrings("import x from \"./folder/\";", after_folder.items);

            const inside_index = try waitForSuggestion(wb, controller, "inside.js", 10_000);
            try std.testing.expect(controller.model.select(inside_index));
            var enter_inside = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter_inside, 0));
            const finished = try editor.model.getLineContent(1);
            defer finished.deinit();
            try std.testing.expectEqualStrings("import x from \"./folder/inside.js\";", finished.items);
        }

        test "Host integration: path completion selectors and delegated completion commands" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            const Suggest = @import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            try std.Io.Dir.cwd().access(io, "host/test-fixtures/path-completion/package.json", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "workspace");
            try tmp.dir.createDirPath(io, "profile");
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/probe.js", .data = "/*js-probe*/\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "workspace/sample.nix", .data = "./\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "profile/settings.json", .data = "{}" });
            const workspace = try tmp.dir.realPathFileAlloc(io, "workspace", allocator);
            defer allocator.free(workspace);
            const profile = try tmp.dir.realPathFileAlloc(io, "profile", allocator);
            defer allocator.free(profile);
            const settings_path = try tmp.dir.realPathFileAlloc(io, "profile/settings.json", allocator);
            defer allocator.free(settings_path);
            const probe_path = try tmp.dir.realPathFileAlloc(io, "workspace/probe.js", allocator);
            defer allocator.free(probe_path);
            const nix_path = try tmp.dir.realPathFileAlloc(io, "workspace/sample.nix", allocator);
            defer allocator.free(nix_path);

            const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 30, .{
                .initial_user_settings_paths = &.{settings_path},
            }, null);
            defer window.deinit();
            const wb = window.workbench;
            try wb.setWorkspaceFolders(&.{workspace});
            try wb.openPath(probe_path);
            try wb.language_extensions.enable();

            var host = try Extensions.init(allocator, io, wb.extensionHostServices(), &.{
                .{ .path = "host/test-fixtures/path-completion", .is_under_development = true },
            }, profile, "host/dist");
            defer host.deinit();
            const ready_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (host.eager_start_request != null and time_compat.milliTimestamp(io) < ready_deadline) try dispatchTestWindow(wb);
            try std.testing.expect(host.eager_start_request == null);

            const probe_editor = wb.activeTab().?.editor;
            try probe_editor.setCursorPosition(Position.init(1, "/*js-probe*/".len + 1));
            wb.focusEditor();
            const probe_controller = probe_editor.getContribution(Suggest) orelse return error.MissingSuggestController;
            var trigger = ui.KeyEvent{ .key = .{ .char = ' ' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(try probe_controller.handleKey(&trigger, 0));
            const js_index = try waitForSuggestion(wb, probe_controller, "js-selector-item", 10_000);
            try std.testing.expect(findSuggestion(probe_controller, "nix-selector-item") == null);
            try std.testing.expect(probe_controller.model.select(js_index));
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try probe_controller.handleKey(&enter, 0));

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const calls = try waitForPathCommandCalls(host, wb, arena.allocator(), 1);
            try std.testing.expect(calls == .array);
            try std.testing.expectEqual(@as(usize, 1), calls.array.items.len);
            const recorded = calls.array.items[0];
            try std.testing.expect(recorded == .array);
            try std.testing.expectEqual(@as(usize, 2), recorded.array.items.len);
            try std.testing.expectEqualStrings("js-probe", recorded.array.items[0].string);
            try std.testing.expectEqual(@as(i64, 7), recorded.array.items[1].integer);

            try wb.openPath(nix_path);
            const nix_editor = wb.activeTab().?.editor;
            try nix_editor.setCursorPosition(Position.init(1, 3));
            wb.focusEditor();
            const nix_controller = nix_editor.getContribution(Suggest) orelse return error.MissingSuggestController;
            var nix_trigger = ui.KeyEvent{ .key = .{ .char = ' ' }, .mods = .{ .ctrl = true } };
            try std.testing.expect(try nix_controller.handleKey(&nix_trigger, 0));
            _ = try waitForSuggestion(wb, nix_controller, "nix-selector-item", 10_000);
            try std.testing.expect(findSuggestion(nix_controller, "js-selector-item") == null);
        }

        fn verifyPathIntellisense(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const Suggest = @import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;
            const Completion = @import("../../../editor/common/languages/completion.zig");
            const startup_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (host.eager_start_request != null and time_compat.milliTimestamp(io) < startup_deadline) try dispatchTestWindow(wb);
            try std.testing.expect(host.eager_start_request == null);

            const editor = wb.activeTab().?.editor;
            try std.testing.expectEqualStrings("javascript", editor.model.getLanguageId());
            try std.testing.expect(wb.language_extensions.features.?.completion_provider.has(editor.model));
            wb.focusEditor();
            const controller = editor.getContribution(Suggest) orelse return error.MissingSuggestController;

            try editor.setCursorPosition(Position.init(1, "import x from \".".len + 1));
            try editor.typeCharacter("/");
            const folder_index = try waitForSuggestion(wb, controller, "folder", 15_000);
            const folder_item = findSuggestion(controller, "folder") orelse return error.MissingFolderSuggestion;
            try std.testing.expectEqual(Completion.CompletionItemKind.Folder, folder_item.kind);
            try std.testing.expectEqualStrings("folder/", folder_item.insert_text);
            try std.testing.expect(folder_item.command != null);
            try std.testing.expectEqualStrings("editor.action.triggerSuggest", folder_item.command.?.id);
            try std.testing.expect(findSuggestion(controller, "main.js") != null);
            try std.testing.expect(findSuggestion(controller, ".hidden.js") == null);
            try std.testing.expect(findSuggestion(controller, "ignored.js") == null);

            try std.testing.expect(controller.model.select(folder_index));
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            const after_folder = try editor.model.getLineContent(1);
            defer after_folder.deinit();
            try std.testing.expectEqualStrings("import x from \"./folder/\";", after_folder.items);

            const inside_index = try waitForSuggestion(wb, controller, "inside.js", 15_000);
            try std.testing.expect(findSuggestion(controller, ".hidden.js") == null);
            try std.testing.expect(controller.model.select(inside_index));
            enter = .{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            const after_inside = try editor.model.getLineContent(1);
            defer after_inside.deinit();
            try std.testing.expectEqualStrings("import x from \"./folder/inside\";", after_inside.items);

            controller.cancel();
            try editor.setCursorPosition(Position.init(1, editor.model.getLineMaxColumn(1)));
            try editor.typeCharacter("\n");
            try editor.setCursorPosition(Position.init(2, 1));
            for ("import y from \"@") |ch| {
                var single = [_]u8{ch};
                try editor.typeCharacter(&single);
            }
            try editor.typeCharacter("/");
            const alias_index = try waitForSuggestion(wb, controller, "aliased.js", 15_000);
            const alias_item = findSuggestion(controller, "aliased.js") orelse return error.MissingAliasedSuggestion;
            try std.testing.expectEqualStrings("aliased", alias_item.insert_text);
            try std.testing.expect(controller.model.select(alias_index));
            enter = .{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            const after_alias = try editor.model.getLineContent(2);
            defer after_alias.deinit();
            try std.testing.expectEqualStrings("import y from \"@/aliased\"", after_alias.items);

            controller.cancel();
            try editor.setCursorPosition(Position.init(2, editor.model.getLineMaxColumn(2)));
            try editor.typeCharacter("\n");
            try editor.setCursorPosition(Position.init(3, 1));
            for ("import z from \"lib") |ch| {
                var single = [_]u8{ch};
                try editor.typeCharacter(&single);
            }
            try editor.typeCharacter("/");
            const lib_index = try waitForSuggestion(wb, controller, "util.js", 15_000);
            const lib_item = findSuggestion(controller, "util.js") orelse return error.MissingTsConfigSuggestion;
            try std.testing.expectEqualStrings("util", lib_item.insert_text);
            try std.testing.expect(controller.model.select(lib_index));
            enter = .{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            const after_tsconfig = try editor.model.getLineContent(3);
            defer after_tsconfig.deinit();
            try std.testing.expectEqualStrings("import z from \"lib/util\"", after_tsconfig.items);
        }

        test "Gallery integration: Path Intellisense completes and inserts workspace paths" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const extra_files = [_]GalleryFixtureFile{
                .{ .path = "src/folder/inside.js", .contents = "export default 2;\n" },
                .{ .path = "src/folder/.hidden.js", .contents = "hidden\n" },
                .{ .path = "src/.hidden.js", .contents = "hidden\n" },
                .{ .path = "src/ignored.js", .contents = "ignored\n" },
                .{ .path = "src/alias/aliased.js", .contents = "export default 3;\n" },
                .{ .path = "src/lib/util.js", .contents = "export default 4;\n" },
                .{ .path = "tsconfig.json", .contents = "{\"compilerOptions\":{\"baseUrl\":\"src\"}}" },
            };
            const settings =
                "{\"path-intellisense.autoSlashAfterDirectory\":true," ++
                "\"path-intellisense.autoTriggerNextSuggestion\":true," ++
                "\"path-intellisense.mappings\":{\"@\":\"${workspaceFolder}/src/alias\"}," ++
                "\"files.exclude\":{\"**/ignored.js\":true}}";
            try verifyGalleryWorkflow(
                "christian-kohler.path-intellisense",
                "src/main.js",
                "import x from \".\";\n",
                null,
                settings,
                .{},
                &extra_files,
                verifyPathIntellisense,
            );
        }

        fn verifyPathAutocomplete(host: *Extensions, wb: *terminal_window_type) !void {
            const io = std.testing.io;
            const Suggest = @import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;
            const Completion = @import("../../../editor/common/languages/completion.zig");
            const startup_deadline = time_compat.milliTimestamp(io) + 15_000;
            while (host.eager_start_request != null and time_compat.milliTimestamp(io) < startup_deadline) try dispatchTestWindow(wb);
            try std.testing.expect(host.eager_start_request == null);
            const editor = wb.activeTab().?.editor;
            while (!completionProviderHasTrigger(wb, editor.model, "/") and time_compat.milliTimestamp(io) < startup_deadline) try dispatchTestWindow(wb);
            try std.testing.expect(completionProviderHasTrigger(wb, editor.model, "/"));
            try std.testing.expectEqualStrings("javascript", editor.model.getLanguageId());
            wb.focusEditor();
            const controller = editor.getContribution(Suggest) orelse return error.MissingSuggestController;

            try editor.setCursorPosition(Position.init(1, "import x from \".".len + 1));
            try editor.typeCharacter("/");
            const folder_index = try waitForSuggestion(wb, controller, "folder/", 15_000);
            const folder_item = findSuggestion(controller, "folder/") orelse return error.MissingFolderSuggestion;
            try std.testing.expectEqual(Completion.CompletionItemKind.Folder, folder_item.kind);
            try std.testing.expectEqualStrings("folder", folder_item.insert_text);
            try std.testing.expect(folder_item.command != null);
            try std.testing.expect(findSuggestion(controller, "main") != null);

            try std.testing.expect(controller.model.select(folder_index));
            var enter = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            const inside_index = try waitForSuggestion(wb, controller, "inside", 15_000);
            const after_folder = try editor.model.getLineContent(1);
            defer after_folder.deinit();
            try std.testing.expectEqualStrings("import x from \"./folder/\";", after_folder.items);
            try std.testing.expect(controller.model.select(inside_index));
            enter = .{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            const after_inside = try editor.model.getLineContent(1);
            defer after_inside.deinit();
            try std.testing.expectEqualStrings("import x from \"./folder/inside\";", after_inside.items);

            controller.cancel();
            try editor.setCursorPosition(Position.init(1, editor.model.getLineMaxColumn(1)));
            try editor.typeCharacter("\n");
            try editor.setCursorPosition(Position.init(2, 1));
            for ("import y from \"@lib") |ch| {
                var single = [_]u8{ch};
                try editor.typeCharacter(&single);
            }
            try editor.typeCharacter("/");
            const mapping_index = try waitForSuggestion(wb, controller, "util", 15_000);
            try std.testing.expect(controller.model.select(mapping_index));
            enter = .{ .key = .enter };
            try std.testing.expect(try controller.handleKey(&enter, 0));
            const after_mapping = try editor.model.getLineContent(2);
            defer after_mapping.deinit();
            try std.testing.expectEqualStrings("import y from \"@lib/util\"", after_mapping.items);
        }

        test "Gallery integration: Path Autocomplete completes and inserts workspace paths" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const extra_files = [_]GalleryFixtureFile{
                .{ .path = "src/folder/inside.js", .contents = "export default 2;\n" },
                .{ .path = "src/alias/aliased.js", .contents = "export default 3;\n" },
                .{ .path = "src/lib/util.js", .contents = "export default 4;\n" },
            };
            const settings =
                "{\"path-autocomplete.pathMappings\":{\"@lib\":\"${folder}/src/lib\"}}";
            try verifyGalleryWorkflow(
                "ionutvmi.path-autocomplete",
                "src/main.js",
                "import x from \".\";\n",
                null,
                settings,
                .{},
                &extra_files,
                verifyPathAutocomplete,
            );
        }

        test "Host integration: language feature registration reaches the workbench registries" {
            // The fixture registers definition/declaration/implementation/type
            // definition/reference providers so the bridge actions run without tsserver.
            if (!build_options.host_integration) return error.SkipZigTest;
            std.Io.Dir.cwd().access(std.testing.io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            std.Io.Dir.cwd().access(std.testing.io, "host/test-fixtures/language-features/package.json", .{}) catch return error.SkipZigTest;

            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "fixture.json", .data = "{\n  \"a\": 1\n}\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const relative_len = try tmp.dir.realPathFile(io, "fixture.json", &path_buffer);
            const relative = path_buffer[0..relative_len];

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.language_extensions.enable();

            var extension_host = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{.{ .path = "host/test-fixtures/language-features", .is_under_development = true, .explicit_proposed_api = true }}, ".cache-ext/data-language-fixture", "host/dist");
            defer extension_host.deinit();

            const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            const features = workbench.language_extensions.features.?;
            const model = workbench.activeTab().?.editor.model;
            // A mirrored active editor is not an activation barrier. These
            // fixture assertions require *all* eager provider registrations.
            while (extension_host.eager_start_request != null and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(extension_host.eager_start_request == null);
            const hover_providers = try features.hover_provider.ordered(allocator, model, false);
            defer allocator.free(hover_providers);
            try std.testing.expect(hover_providers.len > 0);
            const hover = try hover_providers[0].provide_hover(
                hover_providers[0].context,
                model.interface(),
                Position.init(1, 1),
                @import("../../../base/common/cancellation.zig").CancellationToken.None,
                null,
            );
            try std.testing.expect(hover != null);
            try std.testing.expect(hover.?.id != null and hover.?.can_increase_verbosity.?);
            const verbosity_context: @import("../../../editor/common/languages.zig").HoverContext = .{ .verbosity_request = .{ .verbosity_delta = 2, .previous_hover = hover.? } };
            const verbose = (try hover_providers[0].provide_hover(hover_providers[0].context, model.interface(), Position.init(1, 1), .None, &verbosity_context)).?;
            try std.testing.expectEqualStrings("fixture hover verbosity 2: fixture hover", verbose.contents[0].value);
            try std.testing.expect(verbose.can_decrease_verbosity.?);

            // Workspace symbols use a debounced # provider and resolve the
            // selected URI-only symbol before opening its UTF-16 location.
            try workbench.commands.execute("workbench.action.showAllSymbols");
            const workspace_picker = workbench.quick_access.controller.pickerRef();
            try workspace_picker.setValue("#unused");
            try workspace_picker.setValue("#WorkspaceFixture");
            const symbols_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (time_compat.milliTimestamp(std.testing.io) < symbols_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (workspace_picker.items.items.len == 1 and std.mem.eql(u8, workspace_picker.items.items[0].item.label, "WorkspaceFixture")) break;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expectEqual(1, workspace_picker.items.items.len);
            try std.testing.expectEqualStrings("WorkspaceFixture", workspace_picker.items.items[0].item.label);
            workspace_picker.accept();
            const workspace_resolve_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (workbench.quick_access.isOpen() and time_compat.milliTimestamp(std.testing.io) < workspace_resolve_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(!workbench.quick_access.isOpen());
            try std.testing.expectEqual(Position.init(2, 3), workbench.activeTab().?.editor.modelCursorPosition());

            // The async selection provider must be cancelled when the caret
            // moves, then its nested ranges participate in expand/shrink.
            const selection_editor = workbench.activeTab().?.editor;
            try selection_editor.setCursorPosition(Position.init(2, 4));
            try smart_selection.growSelection(selection_editor, true);
            try std.testing.expect(selection_editor.getContribution(smart_selection.SmartSelectContribution).?.controller.pending != null);
            try selection_editor.setCursorPosition(Position.init(1, 1));
            try std.testing.expect(selection_editor.getContribution(smart_selection.SmartSelectContribution).?.controller.pending == null);
            try selection_editor.setCursorPosition(Position.init(2, 4));
            var expanded_line = false;
            for (0..4) |_| {
                try smart_selection.growSelection(selection_editor, true);
                const selection_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                while (selection_editor.getContribution(smart_selection.SmartSelectContribution).?.controller.pending != null and time_compat.milliTimestamp(std.testing.io) < selection_deadline) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    time_compat.sleepMillis(std.testing.io, 5);
                }
                try std.testing.expect(selection_editor.getContribution(smart_selection.SmartSelectContribution).?.controller.pending == null);
                const selections = try selection_editor.getModelSelections();
                defer allocator.free(selections);
                if (selections[0].startLineNumber == 2 and selections[0].startColumn == 1 and selections[0].endColumn == model.getLineMaxColumn(2)) {
                    expanded_line = true;
                    break;
                }
            }
            try std.testing.expect(expanded_line);
            try smart_selection.growSelection(selection_editor, false);
            const shrunk = try selection_editor.getModelSelections();
            defer allocator.free(shrunk);
            try std.testing.expect(shrunk[0].startColumn > 1 or shrunk[0].endColumn < model.getLineMaxColumn(2));

            // Syntax ranges replace the indent fallback, drive the gutter and
            // refresh when the provider's change event arrives.
            const folding_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (folding.FoldingController.get(selection_editor).?.state.?.regionStartingAt(2) == null and time_compat.milliTimestamp(std.testing.io) < folding_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(folding.FoldingController.get(selection_editor).?.state.?.regionStartingAt(2) != null);
            try selection_editor.setCursorPosition(Position.init(2, 1));
            try folding.FoldingController.get(selection_editor).?.foldAtCursor();
            try std.testing.expect(!selection_editor.isModelLineVisible(3));
            try folding.FoldingController.get(selection_editor).?.unfoldAtCursor();
            try std.testing.expect(selection_editor.isModelLineVisible(3));
            try extension_host.host.executeContributedCommand("fixture.changeFoldingRanges", &.{});
            const refresh_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (folding.FoldingController.get(selection_editor).?.state.?.regionStartingAt(2) != null and time_compat.milliTimestamp(std.testing.io) < refresh_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(folding.FoldingController.get(selection_editor).?.state.?.regionStartingAt(2) == null);
            try std.testing.expect(folding.FoldingController.get(selection_editor).?.state.?.regionStartingAt(1) != null);

            const ParameterHintsController = @import("../../../editor/contrib/parameterHints/browser/parameterHints.zig").ParameterHintsController;
            try std.testing.expect(selection_editor.parameter_hints_available);
            try workbench.commands.execute("editor.action.triggerParameterHints");
            const hints = selection_editor.getInstantiatedContribution(ParameterHintsController).?;
            const hints_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (hints.model.hints() == null and time_compat.milliTimestamp(std.testing.io) < hints_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const help = hints.model.hints() orelse return error.SignatureHelpUnavailable;
            try std.testing.expectEqual(@as(usize, 2), help.signatures.len);
            try std.testing.expectEqualStrings("f(é, b)", help.signatures[0].label);
            try std.testing.expectEqualSlices(usize, &.{ 2, 4 }, &help.signatures[0].parameters[0].label.offsets);
            try std.testing.expect(selection_editor.parameter_hints_visible and hints.widget_mounted);
            try workbench.commands.execute("showNextParameterHint");
            try std.testing.expectEqual(@as(usize, 1), hints.model.hints().?.active_signature);
            try workbench.commands.execute("closeParameterHints");
            try std.testing.expect(!selection_editor.parameter_hints_visible and !hints.widget_mounted);

            const RenameSkeleton = @import("../../../editor/contrib/rename/browser/rename.zig").RenameSkeleton;
            const rename_languages = @import("../../../editor/common/languages.zig");
            const RenameProbe = struct {
                location: ?rename_languages.RenameLocation = null,
                edit: ?rename_languages.RenameEdit = null,
                failure: ?anyerror = null,
                fn prepared(context: *anyopaque, result: anyerror!?rename_languages.RenameLocation) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result) |value| self.location = value else |err| self.failure = err;
                }
                fn edited(context: *anyopaque, result: anyerror!?rename_languages.RenameEdit) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result) |value| self.edit = value else |err| self.failure = err;
                }
            };
            var rename_probe: RenameProbe = .{};
            var rename = try RenameSkeleton.init(allocator, model, Position.init(2, 1), &features.rename_provider);
            defer rename.deinit();
            try std.testing.expect(rename.hasProvider());
            rename.resolveRenameLocation(.{ .context = &rename_probe, .complete = RenameProbe.prepared });
            const rename_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (rename_probe.location == null and rename_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < rename_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expectEqualStrings("fixture", (rename_probe.location orelse return error.RenamePrepareUnavailable).text);
            rename.provideRenameEdits("newName", .{ .context = &rename_probe, .complete = RenameProbe.edited });
            const edits_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (rename_probe.edit == null and rename_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < edits_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const rename_edit = (rename_probe.edit orelse return error.RenameEditsUnavailable).edit;
            try std.testing.expectEqual(@as(usize, 1), rename_edit.edits.len);
            try std.testing.expectEqualStrings("newName", rename_edit.edits[0].text.text);
            try std.testing.expectEqual(@as(@FieldType(rename_languages.WorkspaceTextEdit, "column_encoding"), .utf16), rename_edit.edits[0].text.column_encoding);

            const RenameController = @import("../../../editor/contrib/rename/browser/rename.zig").RenameController;
            try selection_editor.setCursorPosition(Position.init(2, 1));
            try std.testing.expect(selection_editor.rename_available);
            try workbench.commands.execute("editor.action.rename");
            const rename_controller = selection_editor.getInstantiatedContribution(RenameController).?;
            const input_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (!rename_controller.widget.visible and time_compat.milliTimestamp(std.testing.io) < input_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(rename_controller.widget.visible and selection_editor.rename_input_visible);
            try std.testing.expectEqualStrings("fixture", rename_controller.widget.input.getValue());
            try rename_controller.widget.input.setValue("previewed");
            try workbench.commands.execute("acceptRenameInputWithPreview");
            const preview_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            const PreviewPane = @import("../../contrib/bulkEdit/browser/preview/bulkEditPane.zig").BulkEditPane;
            while (time_compat.milliTimestamp(std.testing.io) < preview_deadline) {
                if (workbench.views_api.getViewWithId(PreviewPane)) |preview| if (preview.hasInput()) break;
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const preview_pane = workbench.views_api.getViewWithId(PreviewPane) orelse return error.PreviewNotMounted;
            try std.testing.expect(preview_pane.hasInput());
            try workbench.commands.execute("refactorPreview.discard");
            try std.testing.expect(!preview_pane.hasInput());
            try std.testing.expect(workbench.views_api.getViewWithId(PreviewPane) == null);
            try std.testing.expect(!selection_editor.rename_input_visible);

            const SemanticResult = @import("../../../editor/common/languages.zig").SemanticTokensResult;
            const SemanticProbe = struct {
                result: ?SemanticResult = null,
                failure: ?anyerror = null,
                changed: bool = false,
                fn ready(context: *anyopaque, value: anyerror!?SemanticResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (value) |response| self.result = response else |err| self.failure = err;
                }
                fn change(_: void, self: *@This()) !void {
                    self.changed = true;
                }
            };
            var semantic_probe: SemanticProbe = .{};
            var semantic_arena = std.heap.ArenaAllocator.init(allocator);
            defer semantic_arena.deinit();
            const semantic_a = semantic_arena.allocator();
            const semantic_providers = try features.document_semantic_tokens_provider.ordered(semantic_a, model, false);
            try std.testing.expectEqual(@as(usize, 1), semantic_providers.len);
            const semantic_provider = semantic_providers[0];
            try std.testing.expectEqualStrings("variable", semantic_provider.legend.token_types[0]);
            const semantic_listener = try semantic_provider.on_did_change.?.listen(&semantic_probe, SemanticProbe.change);
            defer semantic_provider.on_did_change.?.unlisten(semantic_listener);
            _ = try semantic_provider.request_document_semantic_tokens(semantic_provider.context, semantic_a, model.interface(), null, .{ .context = &semantic_probe, .complete = SemanticProbe.ready });
            const semantic_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (semantic_probe.result == null and semantic_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < semantic_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const full = semantic_probe.result orelse return error.SemanticTokensUnavailable;
            try std.testing.expectEqualSlices(u32, &.{ 1, 0, 1, 0, 1 }, full.payload.full);
            semantic_probe.result = null;
            _ = try semantic_provider.request_document_semantic_tokens(semantic_provider.context, semantic_a, model.interface(), full.id, .{ .context = &semantic_probe, .complete = SemanticProbe.ready });
            const delta_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (semantic_probe.result == null and semantic_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < delta_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const delta = semantic_probe.result orelse return error.SemanticDeltaUnavailable;
            try std.testing.expectEqual(@as(u32, 2), delta.payload.delta[0].start);
            try std.testing.expectEqualSlices(u32, &.{2}, delta.payload.delta[0].data);
            semantic_provider.release_document_semantic_tokens(semantic_provider.context, delta.id);
            const range_providers = try features.document_range_semantic_tokens_provider.ordered(semantic_a, model, false);
            try std.testing.expectEqual(@as(usize, 1), range_providers.len);
            const range_provider = range_providers[0];
            semantic_probe.result = null;
            _ = try range_provider.request_document_range_semantic_tokens(range_provider.context, semantic_a, model.interface(), Range.init(1, 1, 3, 1), .{ .context = &semantic_probe, .complete = SemanticProbe.ready });
            const range_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (semantic_probe.result == null and semantic_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < range_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expectEqualSlices(u32, &.{ 1, 0, 1, 0, 0 }, (semantic_probe.result orelse return error.SemanticRangeUnavailable).payload.full);
            try extension_host.host.executeContributedCommand("fixture.changeSemanticTokens", &.{});
            const event_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (!semantic_probe.changed and time_compat.milliTimestamp(std.testing.io) < event_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(semantic_probe.changed);

            const inlay_languages = @import("../../../editor/common/languages.zig");
            const InlayProbe = struct {
                list: ?inlay_languages.InlayHintList = null,
                resolved: ?inlay_languages.InlayHint = null,
                failure: ?anyerror = null,
                changed: bool = false,
                fn ready(context: *anyopaque, value: anyerror!?inlay_languages.InlayHintList) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (value) |list| self.list = list else |err| self.failure = err;
                }
                fn resolve(context: *anyopaque, value: anyerror!?inlay_languages.InlayHint) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (value) |hint| self.resolved = hint else |err| self.failure = err;
                }
                fn change(_: void, self: *@This()) !void {
                    self.changed = true;
                }
            };
            var inlay_probe: InlayProbe = .{};
            var inlay_arena = std.heap.ArenaAllocator.init(allocator);
            defer inlay_arena.deinit();
            const inlay_a = inlay_arena.allocator();
            const inlay_providers = try features.inlay_hints_provider.ordered(inlay_a, model, false);
            try std.testing.expectEqual(@as(usize, 1), inlay_providers.len);
            const inlay_provider = inlay_providers[0];
            const inlay_listener = try inlay_provider.on_did_change.?.listen(&inlay_probe, InlayProbe.change);
            defer inlay_provider.on_did_change.?.unlisten(inlay_listener);
            _ = try inlay_provider.request_inlay_hints(inlay_provider.context, inlay_a, model.interface(), model.getFullModelRange(), .{ .context = &inlay_probe, .complete = InlayProbe.ready });
            const inlay_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (inlay_probe.list == null and inlay_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < inlay_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            var inlay_list = inlay_probe.list orelse return error.InlayHintsUnavailable;
            defer inlay_list.dispose();
            try std.testing.expectEqual(@as(usize, 1), inlay_list.hints.len);
            const inlay_hint = inlay_list.hints[0];
            try std.testing.expectEqualStrings("fixtureHint", inlay_hint.label[0].label);
            try std.testing.expect(inlay_hint.padding_left and inlay_hint.padding_right and inlay_hint.label[0].location != null and inlay_hint.label[0].command != null);
            _ = try inlay_provider.resolve_inlay_hint.?(inlay_provider.context, inlay_a, model.interface(), inlay_hint, .{ .context = &inlay_probe, .complete = InlayProbe.resolve });
            const inlay_resolve_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (inlay_probe.resolved == null and inlay_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < inlay_resolve_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const resolved_hint = inlay_probe.resolved orelse return error.InlayResolveUnavailable;
            try std.testing.expectEqualStrings("Resolved inlay tooltip", resolved_hint.tooltip.?);
            try std.testing.expectEqualStrings("resolved", resolved_hint.text_edits[0].text);
            try extension_host.host.executeContributedCommand("fixture.changeInlayHints", &.{});
            const inlay_event_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (!inlay_probe.changed and time_compat.milliTimestamp(std.testing.io) < inlay_event_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(inlay_probe.changed);
            const InlayHintsController = @import("../../../editor/contrib/inlayHints/browser/inlayHintsController.zig").InlayHintsController;
            const inlay_controller = selection_editor.getInstantiatedContribution(InlayHintsController).?;
            const injected_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (inlay_controller.parts.len == 0 and time_compat.milliTimestamp(std.testing.io) < injected_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(inlay_controller.parts.len > 0);
            const inlay_view_position = selection_editor.viewPositionOfModelPosition(Position.init(2, 1));
            const injected_line = try selection_editor.viewLineData(inlay_view_position.lineNumber);
            try std.testing.expect(std.mem.indexOf(u8, injected_line.content, "fixtureHint") != null);
            try std.testing.expect(!(try lineContains(model, 2, "fixtureHint")));
            var hit_found = false;
            const hint_column = std.mem.indexOf(u8, injected_line.content, "fixtureHint").? + 2;
            if (try selection_editor.injectedTextAtViewPoint(inlay_view_position.lineNumber, hint_column)) |injection| {
                hit_found = injection.options.attachedData != null;
            }
            try std.testing.expect(hit_found);
            const hint_view = workbench.activeTab().?.view;
            const HoverController = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            const hint_hover = selection_editor.getContribution(HoverController) orelse return error.HoverControllerMissing;
            const settled_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while ((inlay_controller.pending != null or inlay_controller.timer.at != null) and time_compat.milliTimestamp(std.testing.io) < settled_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            // MouseHandler classifies cells against the last rendered view.
            // Present the asynchronously injected label before hit testing.
            var hint_frame: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer hint_frame.deinit();
            workbench.preparePresentation();
            try workbench.ui_window.render(&hint_frame.writer, .{});
            const hint_bounds = workbench.activeTab().?.element.?.boundingRect();
            var mouse: @import("ui").MouseEvent = .{ .kind = .move };
            var hint_cell: ?struct { x: usize, y: usize } = null;
            outer: for (0..selection_editor.screen_height) |y| {
                for (selection_editor.gutterWidth()..selection_editor.screen_width) |x| {
                    mouse.x = x;
                    mouse.y = y;
                    const target = try hint_view.mouseTargetAt(x, y);
                    if (inlay_controller.partAt(.{ .target = target, .event = &mouse }) != null) {
                        hint_cell = .{ .x = x, .y = y };
                        break :outer;
                    }
                }
            }
            const cell = hint_cell orelse return error.InlayMouseTargetUnavailable;
            mouse.x = hint_bounds.x.snap() + cell.x;
            mouse.y = hint_bounds.y.snap() + cell.y;
            try TestWindow.dispatchWindowPointer(workbench, mouse);
            const hint_hover_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            var tooltip_found = false;
            while (!tooltip_found and time_compat.milliTimestamp(std.testing.io) < hint_hover_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                for (0..12) |index| {
                    if (hint_hover.widget().getAccessibleWidgetContentAtIndex(index)) |content| {
                        if (std.mem.indexOf(u8, content, "Resolved inlay tooltip") != null) tooltip_found = true;
                    }
                }
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(tooltip_found);
            hint_hover.hideContentHover();
            // The label points at line 2. The fixture's definition provider
            // resolves that anchor to line 1. Start away from both positions.
            try std.testing.expectEqual(2, inlay_hint.label[0].location.?.range.startLineNumber);
            try selection_editor.setCursorPosition(Position.init(3, 1));
            workbench.preparePresentation();
            try workbench.ui_window.render(&hint_frame.writer, .{});
            for ([_]@import("ui").MouseKind{ .down, .up }) |kind| {
                try TestWindow.dispatchWindowPointer(workbench, .{ .kind = kind, .button = .left, .x = mouse.x, .y = mouse.y, .mods = .{ .ctrl = true } });
            }
            const link_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (selection_editor.modelCursorPosition().lineNumber != 1 and time_compat.milliTimestamp(std.testing.io) < link_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expectEqual(Position.init(1, 1), selection_editor.modelCursorPosition());
            try std.testing.expect(selection_editor.getSelection().isEmpty());

            const action_model = @import("../../../editor/contrib/codeAction/browser/codeAction.zig");
            const action_types = @import("../../../editor/contrib/codeAction/common/types.zig");
            const ActionReceiver = struct {
                result: ?*action_model.ManagedCodeActionSet = null,
                failure: ?anyerror = null,
                resolved: ?@import("../../../editor/common/languages.zig").CodeAction = null,
                workspace_applied: ?bool = null,
                fn ready(context: *anyopaque, value: anyerror!*action_model.ManagedCodeActionSet) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (value) |result| self.result = result else |err| self.failure = err;
                }
                fn resolvedAction(context: *anyopaque, value: anyerror!?@import("../../../editor/common/languages.zig").CodeAction) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (value) |action| self.resolved = action else |err| self.failure = err;
                }
                fn workspaceReply(context: *anyopaque, reply: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.workspace_applied = reply == .json and reply.json == .bool and reply.json.bool;
                }
            };
            var action_receiver: ActionReceiver = .{};
            const action_request = (try action_model.getCodeActions(allocator, &features.code_action_provider, model, Range.init(1, 1, 1, 2), .{ .type = .Invoke, .trigger_action = .QuickFix, .filter = .{ .include = action_types.CodeActionKind.QuickFix } }, .None, .{ .context = &action_receiver, .complete = ActionReceiver.ready })).?;
            const action_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while (action_receiver.result == null and action_receiver.failure == null and time_compat.milliTimestamp(std.testing.io) < action_deadline) {
                _ = extension_host.pump();
                time_compat.sleepMillis(std.testing.io, 5);
            }
            if (action_receiver.result == null and action_receiver.failure == null) action_request.dispose();
            const action_set = action_receiver.result orelse return error.ExpectedCodeAction;
            defer action_set.dispose();
            try std.testing.expectEqual(1, action_set.valid_actions.len);
            try std.testing.expect(action_set.hasAutoFix());
            const action_item = action_set.valid_actions[0];
            try std.testing.expect(action_item.action.cache_id != null);
            const provider = action_item.provider.?;
            const resolve_request = (try provider.request_resolve_code_action.?(provider.context, action_set.arena.allocator(), action_item.action, .None, .{ .context = &action_receiver, .complete = ActionReceiver.resolvedAction })).?;
            const resolve_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while (action_receiver.resolved == null and action_receiver.failure == null and time_compat.milliTimestamp(std.testing.io) < resolve_deadline) {
                _ = extension_host.pump();
                time_compat.sleepMillis(std.testing.io, 5);
            }
            if (action_receiver.resolved == null and action_receiver.failure == null) resolve_request.dispose();
            try std.testing.expectEqualStrings("Fixture code action command", action_receiver.resolved.?.command.?.title);
            var edit_scratch = std.heap.ArenaAllocator.init(allocator);
            defer edit_scratch.deinit();
            const resource = try std_uri.encodedResource(edit_scratch.allocator(), model.uri());
            const workspace_request = try Extensions.requestActorAsync(extension_host, protocol.ExtHostContext.ExtHostCommands, "$executeContributedCommand", &.{ .{ .json = .{ .string = "fixture.applyWorkspaceEdit" } }, .{ .json = .{ .string = resource } } }, .{ .context = &action_receiver, .callback = ActionReceiver.workspaceReply });
            const edit_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while (action_receiver.workspace_applied == null and time_compat.milliTimestamp(std.testing.io) < edit_deadline) {
                _ = extension_host.pump();
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 5);
            }
            if (action_receiver.workspace_applied == null) workspace_request.dispose();
            try std.testing.expect(action_receiver.workspace_applied orelse false);
            try expectLine(model, 1, " {");
            try workbench.activeTab().?.editor.undo();
            try expectLine(model, 1, "{");

            const completion_providers = try features.completion_provider.ordered(allocator, model, false);
            defer allocator.free(completion_providers);
            try std.testing.expect(completion_providers.len > 0);

            const symbol_providers = try features.document_symbol_provider.ordered(allocator, model, false);
            defer allocator.free(symbol_providers);
            try std.testing.expect(symbol_providers.len > 0);

            // These providers now complete through the window queue, without
            // explicitly pumping the extension host from the consumer.
            const DeferredResults = struct {
                completion_items: ?usize = null,
                symbols: ?usize = null,
                fn completions(context: *anyopaque, _: *anyopaque, result: anyerror!@import("../../../editor/common/languages/completion.zig").CompletionList) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result) |list| {
                        defer list.dispose();
                        self.completion_items = list.items.len;
                    } else |_| self.completion_items = 0;
                }
                fn documentSymbols(context: *anyopaque, symbols: []const @import("../../../editor/common/languages.zig").DocumentSymbol) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.symbols = symbols.len;
                }
            };
            var deferred_results: DeferredResults = .{};
            var provider_arena = std.heap.ArenaAllocator.init(allocator);
            defer provider_arena.deinit();
            const completions = completion_providers[0];
            const completion_request = (try completions.provide_completion_items_deferred.?(completions.context, provider_arena.allocator(), model.interface(), Position.init(1, 1), .{}, .None)).?;
            defer completion_request.cancel(completion_request.context);
            completion_request.on_complete(completion_request.context, &deferred_results, DeferredResults.completions);
            const symbols = symbol_providers[0];
            const symbol_request = (try symbols.request_document_symbols.?(symbols.context, provider_arena.allocator(), model.interface(), .{ .context = &deferred_results, .complete = DeferredResults.documentSymbols })).?;
            defer if (deferred_results.symbols == null) symbol_request.dispose();
            try std.testing.expect(deferred_results.completion_items == null and deferred_results.symbols == null);
            const deferred_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while ((deferred_results.completion_items == null or deferred_results.symbols == null) and time_compat.milliTimestamp(std.testing.io) < deferred_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expectEqual(@as(?usize, 1), deferred_results.completion_items);
            try std.testing.expectEqual(@as(?usize, 1), deferred_results.symbols);

            // A fiber awaiting an extension command can receive a nested
            // workspace edit request before the command itself replies.
            const Nested = struct {
                fn run(ext: *Extensions, a: Allocator, uri: []const u8, completed: *bool) !bool {
                    defer completed.* = true;
                    const reply = try ext.host.requestAwait(ext.services.window, a, ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{
                        .{ .json = .{ .string = "fixture.applyWorkspaceEdit" } },
                        .{ .json = .{ .string = uri } },
                    }, null, 5_000);
                    return reply == .bool and reply.bool;
                }
            };
            var nested_done = false;
            const serial = workbench.window_events.io;
            var nested = try serial.concurrent(Nested.run, .{ extension_host, provider_arena.allocator(), resource, &nested_done });
            defer {
                if (!nested_done) _ = nested.cancel(serial) catch false;
            }
            const nested_deadline = time_compat.milliTimestamp(std.testing.io) + 7_000;
            while (!nested_done and time_compat.milliTimestamp(std.testing.io) < nested_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(nested_done);
            try std.testing.expect(try nested.await(serial));
            try expectLine(model, 1, " {");
            try workbench.activeTab().?.editor.undo();

            // The real onWillSave listener sends a nested workspace edit.
            // It must be applied before the disk write and will-save reply.
            const command_actor = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands);
            const enabled = try extension_host.host.requestSync(provider_arena.allocator(), command_actor, "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.enableSaveParticipant" } }}, null, 5_000);
            try std.testing.expect(enabled == .bool and enabled.bool);
            const save_editor = workbench.activeTab().?.editor;
            try workbench.commands.execute("workbench.action.files.save");
            try std.testing.expect(save_editor.document.hasPendingSave());
            const save_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while (save_editor.document.hasPendingSave() and time_compat.milliTimestamp(std.testing.io) < save_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(!save_editor.document.hasPendingSave());
            try expectLine(model, 1, " {");
            try std.testing.expect(!save_editor.isDirty());
            const saved_bytes = try tmp.dir.readFileAlloc(io, "fixture.json", allocator, .limited(1024));
            defer allocator.free(saved_bytes);
            try std.testing.expect(std.mem.startsWith(u8, saved_bytes, " {"));
            try save_editor.undo();

            // Extension-initiated TextDocument.save must also reply only
            // after its participant and disk snapshot have completed.
            var saved_by_extension: ?bool = null;
            const save_request = try Extensions.requestActorAsync(extension_host, protocol.ExtHostContext.ExtHostCommands, "$executeContributedCommand", &.{
                .{ .json = .{ .string = "fixture.saveDocument" } },
                .{ .json = .{ .string = resource } },
            }, .{ .context = &saved_by_extension, .callback = struct {
                fn complete(context: *anyopaque, reply: rpc.Reply) void {
                    const result: *?bool = @ptrCast(@alignCast(context));
                    result.* = reply == .json and reply.json == .bool and reply.json.bool;
                }
            }.complete });
            const extension_save_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while (saved_by_extension == null and time_compat.milliTimestamp(std.testing.io) < extension_save_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            if (saved_by_extension == null) save_request.dispose();
            try std.testing.expect(saved_by_extension orelse false);
            try expectLine(model, 1, " {");
            try std.testing.expect(!save_editor.isDirty());
            try save_editor.undo();

            const declaration_providers = try features.declaration_provider.ordered(allocator, model, false);
            defer allocator.free(declaration_providers);
            try std.testing.expect(declaration_providers.len > 0);
            var check_arena = std.heap.ArenaAllocator.init(allocator);
            defer check_arena.deinit();
            const check_links = try declaration_providers[0].provide_declaration(
                declaration_providers[0].context,
                check_arena.allocator(),
                model.interface(),
                Position.init(1, 1),
                @import("../../../base/common/cancellation.zig").CancellationToken.None,
            );
            try std.testing.expect(check_links.len > 0);
            const implementation_providers = try features.implementation_provider.ordered(allocator, model, false);
            defer allocator.free(implementation_providers);
            try std.testing.expect(implementation_providers.len > 0);
            const type_providers = try features.type_definition_provider.ordered(allocator, model, false);
            defer allocator.free(type_providers);
            try std.testing.expect(type_providers.len > 0);
            const reference_providers = try features.reference_provider.ordered(allocator, model, false);
            defer allocator.free(reference_providers);
            try std.testing.expect(reference_providers.len > 0);

            // Extension command names reach the same workbench actions.
            // The fixture definition targets line 1; start on line 2 so the
            // single-result alternative command does not open references here.
            try selection_editor.setCursorPosition(Position.init(2, 1));
            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.goToDeclaration"));
            try waitNavigation(workbench);
            try std.testing.expectEqual(@as(usize, 1), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);
            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.revealDeclaration"));
            try waitNavigation(workbench);
            try std.testing.expectEqual(@as(usize, 2), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);
            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.goToImplementation"));
            try waitNavigation(workbench);
            try std.testing.expectEqual(@as(usize, 3), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);
            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.goToTypeDefinition"));
            try waitNavigation(workbench);
            try std.testing.expectEqual(@as(usize, 1), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);

            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.goToReferences"));
            try waitNavigation(workbench);
            const ReferencesController = @import("../../../editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController;
            const references_controller = workbench.activeTab().?.editor.getContribution(ReferencesController).?;
            try std.testing.expect(references_controller.widget != null);
            try workbench.commands.execute("closeReferenceSearch");
            try std.testing.expect(references_controller.widget == null);
            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.findReferences"));
            try waitNavigation(workbench);
            try std.testing.expect(workbench.activeTab().?.editor.getContribution(ReferencesController).?.widget != null);
            try workbench.commands.execute("closeReferenceSearch");
            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "outline.focus"));
            try std.testing.expect(workbench.outline_pane.view != null);
            try std.testing.expect(workbench.outline_pane.view.?.focused);
            workbench.focusEditor();
            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.showHover"));
            const hover_controller = workbench.activeTab().?.editor.getInstantiatedContribution(@import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?;
            const hover_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while (!hover_controller.widget().operation.isIdle() and time_compat.milliTimestamp(std.testing.io) < hover_deadline) {
                _ = extension_host.pump();
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(hover_controller.widget().operation.isIdle());
            try std.testing.expect(hover_controller.isVisible());
            const tab = workbench.activeTab().?;
            try tab.editor.setCursorPosition(Position.init(1, model.getLineMaxColumn(1)));
            try tab.editor.insertText("é");
            _ = extension_host.pump();
            const inline_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while (!tab.view.ghost_text.isVisible() and time_compat.milliTimestamp(std.testing.io) < inline_deadline) {
                _ = extension_host.pump();
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(tab.view.ghost_text.isVisible());
            try std.testing.expectEqualStrings(" inline result", tab.view.ghost_text.text().?);
            var before_inline = try model.getLineContent(1);
            defer before_inline.deinit();
            const inline_keys = &workbench.context_keys;
            try std.testing.expect(inline_keys.getValue("inlineSuggestionVisible").boolean);
            var accept_key = @import("ui").KeyEvent{ .key = .tab };
            const resolver = try workbench.window_keybindings.get();
            try std.testing.expectEqualStrings("editor.action.inlineSuggest.commit", resolver.softDispatch(accept_key).commandId orelse "");
            workbench.ui_window.document().dispatchEvent(&accept_key);
            try std.testing.expect(accept_key.default_prevented);
            try std.testing.expect(!inline_keys.getValue("inlineSuggestionVisible").boolean);
            var after_inline = try model.getLineContent(1);
            defer after_inline.deinit();
            try std.testing.expect(std.mem.endsWith(u8, after_inline.items, "é inline result"));
            try tab.editor.undo();
            var undone = try model.getLineContent(1);
            defer undone.deinit();
            try std.testing.expectEqualStrings(before_inline.items, undone.items);

            // Range-only providers paint visible lines without marking the
            // document as completely colored. Exercise this independently of
            // the full/delta provider and through actual theme metadata.
            try tmp.dir.writeFile(io, .{ .sub_path = "semantic-test-theme.json", .data = "{\"semanticHighlighting\":true,\"semanticTokenColors\":{\"*\":{\"foreground\":\"#12ab34\",\"bold\":true}}}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "semantic-test-settings.json", .data = "{\"workbench.colorTheme\":\"Range Semantic Fixture\",\"editor.semanticHighlighting.enabled\":true}" });
            const theme_root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(theme_root);
            const semantic_settings = try std.fs.path.join(allocator, &.{ theme_root, "semantic-test-settings.json" });
            defer allocator.free(semantic_settings);
            try workbench.theme_controller.registerThemeSources(&.{.{ .root = theme_root, .id = "Range Semantic Fixture", .settings_id = "Range Semantic Fixture", .label = "Range Semantic Fixture", .ui_theme = "vs-dark", .path = "semantic-test-theme.json" }});
            try workbench.setUserSettingsPaths(&.{semantic_settings});
            workbench.theme_controller.applyThemeSettings();
            model.setLanguage("plaintext");
            const viewport_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (!model.hasSomeSemanticTokens() and time_compat.milliTimestamp(std.testing.io) < viewport_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(model.hasSomeSemanticTokens());
            try std.testing.expect(!model.hasCompleteSemanticTokens());
        }

        test "Host integration: file events cannot precede the initialization payload" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(root);
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const services = window.workbench.extensionHostServices();
            const ext = try Extensions.create(a, io, services, &.{.{ .path = "host/test-fixtures/transport", .is_under_development = true }}, root, "host/dist", .{});
            defer ext.deinit();
            const files = @import("../../../platform/files/common/files.zig");
            var event = try files.FileChangesEvent.init(a, &.{.{ .type = .UPDATED, .resource = "file:///startup.txt" }}, false);
            defer event.deinit();
            // A workspace watcher can deliver this while the async startup
            // fiber has not sent its first (JSON) frame yet.
            try services.file_service.on_did_files_change.fire(event);
            try ext.boot("host/dist");
            try std.testing.expect(ext.file_events_actor.?.listener != null);
            try services.file_service.on_did_files_change.fire(event);
        }

        test "Host integration: eager activation does not block workbench startup" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifySlowStartup(false);
        }

        test "Host integration: disposing a partially started host unregisters providers and cancels editor work" {
            if (!build_options.host_integration) return error.SkipZigTest;
            try verifySlowStartup(true);
        }

        test "Host integration: canceling asynchronous startup unlinks deferred completion" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(root);
            const Probe = struct {
                called: bool = false,
                fn complete(context: *anyopaque, _: ?*Extensions, _: ?anyerror) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.called = true;
                }
            };
            var probe = Probe{};
            const pending = try Extensions.AsyncStart.start(a, io, window.workbench.extensionHostServices(), &.{.{ .path = "host/test-fixtures/slow-startup", .is_under_development = true }}, root, "host/dist", .{}, &probe, Probe.complete);
            // Keep only the node's address for the assertion, not the freed
            // AsyncStart payload. Cancel joins the not-yet-dispatched fiber.
            const completion_node = &pending.worker_completion.node;
            pending.cancel();
            var cursor = window.workbench.window_events.scheduled.first;
            while (cursor) |node| : (cursor = node.next) {
                try std.testing.expect(node != completion_node);
            }
            try std.testing.expect(!probe.called);
        }

        fn verifySlowStartup(abort_start: bool) !void {
            const a = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "slow.txt", .data = "hello\n" });
            const root = try tmp.dir.realPathFileAlloc(io, ".", a);
            defer a.free(root);
            const path = try tmp.dir.realPathFileAlloc(io, "slow.txt", a);
            defer a.free(path);
            const window = try TestWindow.init(a, io, &.{path}, 100, 30);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.language_extensions.enable();
            const editor = workbench.activeTab().?.editor;
            const registry = &workbench.language_extensions.features.?.code_lens_provider;
            try std.testing.expect(!registry.has(editor.model));
            const extension_paths = &[_]Extensions.ExtensionPath{.{ .path = "host/test-fixtures/slow-startup", .is_under_development = true }};
            // The aborted case exercises the same owner teardown used by
            // init's error path, before the save participant is registered.
            var host: ?*Extensions = if (abort_start)
                try Extensions.create(a, io, workbench.extensionHostServices(), extension_paths, root, "host/dist", .{})
            else
                try Extensions.init(a, io, workbench.extensionHostServices(), extension_paths, root, "host/dist");
            defer if (host) |extension_host| extension_host.deinit();
            const extension_host = host.?;
            if (abort_start) {
                try extension_host.boot("host/dist");
                extension_host.host.attachReadyTask(&extension_host.rpc_task);
            }
            // Startup returned even though the fixture can only finish when
            // it receives the explicit release command below.
            try std.testing.expect(extension_host.eager_start_request != null);
            const Lens = @import("../../../editor/contrib/codelens/browser/codelensController.zig").CodeLensContribution;
            // CodeLens is an AfterFirstRender contribution. In particular,
            // the partial-start path can return before the window has had
            // an idle turn to instantiate it.
            const contribution_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (editor.getInstantiatedContribution(Lens) == null and time_compat.milliTimestamp(std.testing.io) < contribution_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const lens = editor.getInstantiatedContribution(Lens) orelse return error.CodeLensContributionMissing;
            const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while ((!registry.has(editor.model) or lens.pending_fetch == null) and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(registry.has(editor.model));
            try std.testing.expect(lens.pending_fetch != null);
            try std.testing.expect(extension_host.eager_start_request != null);
            if (!abort_start) {
                try extension_host.host.notify(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.slowStartup.release" } }});
                const finish_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                while ((extension_host.eager_start_request != null or lens.pending_fetch != null) and time_compat.milliTimestamp(std.testing.io) < finish_deadline) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    time_compat.sleepMillis(std.testing.io, 10);
                }
                try std.testing.expect(extension_host.eager_start_request == null);
                try std.testing.expect(lens.pending_fetch == null);
            }
            extension_host.deinit();
            host = null;
            try std.testing.expect(!registry.has(editor.model));
            try std.testing.expect(lens.pending_fetch == null);
            try std.testing.expectEqual(@as(usize, 0), lens.providers.len);
            // The real crash occurred after the workbench continued to
            // dispatch a stale CodeLens deadline against the freed host.
            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io) + 1000);
            try std.testing.expect(lens.pending_fetch == null);
        }

        test "Host integration: real vscode-languageclient negotiates mock LSP and applies nested save and workspace edits" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            try std.Io.Dir.cwd().access(io, "host/test-fixtures/lsp-language-features/package.json", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(root);
            const path = try std.fs.path.join(allocator, &.{ root, "mock.txt" });
            defer allocator.free(path);
            const settings_path = try std.fs.path.join(allocator, &.{ root, "settings.json" });
            defer allocator.free(settings_path);
            try tmp.dir.writeFile(io, .{ .sub_path = "mock.txt", .data = "alpha(1)\n  beta\n}\n" });
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"lspFixture.value\":\"fixture setting\",\"workbench.colorTheme\":\"Mock LSP Semantic Theme\",\"editor.semanticHighlighting.enabled\":true}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "theme.json", .data = "{\"semanticHighlighting\":true,\"semanticTokenColors\":{\"*\":{\"foreground\":\"#12ab34\",\"bold\":true}}}" });
            const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 30, .{ .initial_user_settings_paths = &.{settings_path} }, null);
            defer window.deinit();
            const workbench = window.workbench;
            try workbench.setWorkspaceFolders(&.{root});
            try workbench.openPath(path);
            try workbench.language_extensions.enable();
            try workbench.theme_controller.registerThemeSources(&.{.{ .root = root, .id = "Mock LSP Semantic Theme", .settings_id = "Mock LSP Semantic Theme", .label = "Mock LSP Semantic Theme", .ui_theme = "vs-dark", .path = "theme.json" }});
            workbench.theme_controller.applyThemeSettings();
            // Start with the document already open, as on an interactive restart.
            // Registering editor listeners sends the existing model to the host.
            const Startup = struct {
                host: ?*Extensions = null,
                err: ?anyerror = null,

                fn complete(context: *anyopaque, host: ?*Extensions, err: ?anyerror) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.host = host;
                    self.err = err;
                }
            };
            var startup_result = Startup{};
            const pending = try Extensions.AsyncStart.start(allocator, io, workbench.extensionHostServices(), &.{.{ .path = "host/test-fixtures/lsp-language-features", .is_under_development = true }}, ".cache-ext/mock-languageclient", "host/dist", .{}, &startup_result, Startup.complete);
            const boot_deadline = time_compat.milliTimestamp(io) + manager.startup_timeout_ms;
            while (startup_result.host == null and startup_result.err == null and time_compat.milliTimestamp(io) < boot_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            if (startup_result.err) |err| return err;
            const extension_host = startup_result.host orelse {
                pending.cancel();
                return error.HostTimeout;
            };
            defer extension_host.deinit();
            const model = workbench.activeTab().?.editor.model;
            const editor = workbench.activeTab().?.editor;
            const features = workbench.language_extensions.features.?;
            const startup = time_compat.milliTimestamp(std.testing.io) + 20000;
            while (time_compat.milliTimestamp(std.testing.io) < startup) {
                _ = extension_host.pump();
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (extension_host.activated and features.signature_help_provider.has(model) and features.rename_provider.has(model) and features.inlay_hints_provider.has(model) and features.document_semantic_tokens_provider.has(model)) break;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(extension_host.activated);
            try std.testing.expect(features.hover_provider.has(model));
            try std.testing.expect(features.completion_provider.has(model));
            try std.testing.expect(features.signature_help_provider.has(model));
            try std.testing.expect(features.definition_provider.has(model) and features.declaration_provider.has(model) and features.type_definition_provider.has(model));
            try std.testing.expect(features.reference_provider.has(model) and features.document_highlight_provider.has(model) and features.document_symbol_provider.has(model));
            try std.testing.expect(features.code_action_provider.has(model) and features.document_formatting_edit_provider.has(model));
            try std.testing.expect(features.rename_provider.has(model) and features.folding_range_provider.has(model) and features.selection_range_provider.has(model));
            try std.testing.expect(features.document_semantic_tokens_provider.has(model) and features.document_range_semantic_tokens_provider.has(model) and features.inlay_hints_provider.has(model));

            const MockCommand = struct {
                arena: Allocator,
                reply: ?std.json.Value = null,
                failed: bool = false,
                fn ready(context: *anyopaque, result: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result == .json) self.reply = rpc.cloneJsonValue(self.arena, result.json) catch {
                        self.failed = true;
                        return;
                    } else self.failed = true;
                }
                fn call(a: Allocator, wb: *terminal_window_type, host: *Extensions, command: []const u8) !std.json.Value {
                    var receiver: @This() = .{ .arena = a };
                    const request = try Extensions.requestActorAsync(host, protocol.ExtHostContext.ExtHostCommands, "$executeContributedCommand", &.{.{ .json = .{ .string = command } }}, .{ .context = &receiver, .callback = ready });
                    const deadline = time_compat.milliTimestamp(std.testing.io) + 10000;
                    while (receiver.reply == null and !receiver.failed and time_compat.milliTimestamp(std.testing.io) < deadline) {
                        try dispatchTestWindow(wb);
                    }
                    if (receiver.reply == null and !receiver.failed) request.dispose();
                    return receiver.reply orelse error.MockLspCommandFailed;
                }
            };
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const status = try MockCommand.call(a, workbench, extension_host, "fixture.lsp.status");
            try std.testing.expect(status == .object);
            try std.testing.expect(status.object.get("initial").? == .object);
            try std.testing.expect(status.object.get("folders").?.array.items.len == 1);
            const mock_configuration = status.object.get("configuration") orelse return error.MockConfigurationMissing;
            try std.testing.expectEqualStrings("fixture setting", mock_configuration.object.get("value").?.string);
            // An omitted string default must reach the languageclient as the
            // empty string, not JSON null (the real Zig extension calls
            // startsWith on its implicit zig.path default at activation).
            const implicit_string = mock_configuration.object.get("implicitString") orelse return error.MockConfigurationMissing;
            try std.testing.expect(implicit_string == .string);
            try std.testing.expectEqualStrings("", implicit_string.string);
            var resource = try @import("../../../platform/markers/common/markers.zig").Resource.fromUri(allocator, model.uri());
            defer resource.deinit(allocator);
            const diagnostic_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            var diagnostic_found = false;
            while (!diagnostic_found and time_compat.milliTimestamp(std.testing.io) < diagnostic_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                const markers = try workbench.marker_service.read(a, .{ .resource = resource });
                for (markers) |marker| if (std.mem.eql(u8, marker.message, "Mock diagnostic")) {
                    diagnostic_found = true;
                    break;
                };
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(diagnostic_found);

            const Deferred = struct {
                highlight_count: ?usize = null,
                completion_item: ?@import("../../../editor/common/languages/completion.zig").CompletionItem = null,
                completion_list: ?@import("../../../editor/common/languages/completion.zig").CompletionList = null,
                symbol_name: ?[]const u8 = null,
                fn completions(context: *anyopaque, _: *anyopaque, result: anyerror!@import("../../../editor/common/languages/completion.zig").CompletionList) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result) |list| {
                        self.completion_list = list;
                        for (list.items) |item| if (std.mem.eql(u8, item.label, "mockCompletion")) {
                            self.completion_item = item;
                            break;
                        };
                    } else |_| {}
                }
                fn highlights(context: *anyopaque, result: anyerror!?[]const @import("../../../editor/common/languages.zig").DocumentHighlight) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.highlight_count = if (result) |value| if (value) |items| items.len else 0 else |_| 0;
                }
                fn symbols(context: *anyopaque, result: []const @import("../../../editor/common/languages.zig").DocumentSymbol) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result.len > 0) self.symbol_name = result[0].name;
                }
            };
            var deferred_result: Deferred = .{};
            defer if (deferred_result.completion_list) |list| list.dispose();
            const completion_providers = try features.completion_provider.ordered(a, model, false);
            var request_completion: ?@import("../../../editor/common/languages/completion.zig").CompletionRequest = null;
            for (completion_providers) |provider| if (provider.provide_completion_items_deferred) |request| {
                request_completion = try request(provider.context, a, model.interface(), Position.init(1, 1), .{}, .None);
                if (request_completion != null) break;
            };
            const completion_request = request_completion orelse return error.MockCompletionMissing;
            defer completion_request.cancel(completion_request.context);
            completion_request.on_complete(completion_request.context, &deferred_result, Deferred.completions);
            const symbol_providers = try features.document_symbol_provider.ordered(a, model, false);
            const symbols = symbol_providers[0];
            const symbol_request = (try symbols.request_document_symbols.?(symbols.context, a, model.interface(), .{ .context = &deferred_result, .complete = Deferred.symbols })).?;
            defer if (deferred_result.symbol_name == null) symbol_request.dispose();
            const highlight_providers = try features.document_highlight_provider.ordered(a, model, false);
            var highlight_request: ?@import("../../../base/common/lifecycle.zig").IDisposable = null;
            for (highlight_providers) |provider| if (provider.request_document_highlights) |request| {
                highlight_request = try request(provider.context, a, model.interface(), Position.init(1, 2), .None, .{ .context = &deferred_result, .complete = Deferred.highlights });
                if (highlight_request != null) break;
            };
            defer if (deferred_result.highlight_count == null) {
                if (highlight_request) |request| request.dispose();
            };
            const completion_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while ((deferred_result.completion_item == null or deferred_result.symbol_name == null or deferred_result.highlight_count == null) and time_compat.milliTimestamp(std.testing.io) < completion_deadline) {
                try dispatchTestWindow(workbench);
            }
            const completion_item = deferred_result.completion_item orelse return error.MockCompletionMissing;
            try std.testing.expectEqualStrings("(value)", completion_item.label_detail.?);
            try std.testing.expectEqualStrings("mock", completion_item.label_description.?);
            try std.testing.expectEqualStrings("Mock LSP completion", completion_item.detail.?);
            try std.testing.expectEqualStrings("mockCompletion(${1:value})", completion_item.insert_text);
            try std.testing.expectEqualStrings("alpha", deferred_result.symbol_name orelse return error.MockDocumentSymbolMissing);
            try std.testing.expectEqual(@as(?usize, 2), deferred_result.highlight_count);

            for ([_][]const u8{ "editor.action.revealDefinition", "editor.action.revealDeclaration", "editor.action.goToTypeDefinition" }) |command| {
                try editor.setCursorPosition(Position.init(1, 2));
                try std.testing.expect(runLspCommand(workbench.extensionHostServices(), command));
                try waitNavigation(workbench);
                try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
            }
            try editor.setCursorPosition(Position.init(1, 2));
            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.goToReferences"));
            try waitNavigation(workbench);
            const ReferencesController = @import("../../../editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController;
            try std.testing.expect(editor.getContribution(ReferencesController).?.widget != null);
            try workbench.commands.execute("closeReferenceSearch");
            try workbench.commands.execute("workbench.action.showAllSymbols");
            const picker = workbench.quick_access.controller.pickerRef();
            try picker.setValue("#MockWorkspaceSymbol");
            const workspace_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            var workspace_found = false;
            while (!workspace_found and time_compat.milliTimestamp(std.testing.io) < workspace_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                for (picker.items.items, 0..) |item, index| if (item == .item and std.mem.eql(u8, item.item.label, "MockWorkspaceSymbol")) {
                    workspace_found = true;
                    picker.setActiveIndex(index);
                    break;
                };
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(workspace_found);
            picker.accept();
            try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);

            try editor.setCursorPosition(Position.init(1, 2));
            try workbench.commands.execute("editor.action.showHover");
            const HoverController = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            const hover = editor.getInstantiatedContribution(HoverController).?;
            const hover_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            var mock_hover_found = false;
            while (!mock_hover_found and time_compat.milliTimestamp(std.testing.io) < hover_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                for (0..12) |i| if (hover.widget().getAccessibleWidgetContentAtIndex(i)) |content| {
                    if (std.mem.indexOf(u8, content, "Mock hover: alpha(1)") != null) mock_hover_found = true;
                };
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(hover.isVisible() and mock_hover_found);
            hover.hideContentHover();
            try editor.setCursorPosition(Position.init(1, 7));
            try workbench.commands.execute("editor.action.triggerParameterHints");
            const ParameterHintsController = @import("../../../editor/contrib/parameterHints/browser/parameterHints.zig").ParameterHintsController;
            const hints = editor.getInstantiatedContribution(ParameterHintsController).?;
            const hints_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (hints.model.hints() == null and time_compat.milliTimestamp(std.testing.io) < hints_deadline) {
                try dispatchTestWindow(workbench);
            }
            try std.testing.expectEqualStrings("alpha(value: number)", (hints.model.hints() orelse return error.MockSignatureMissing).signatures[0].label);
            try workbench.commands.execute("closeParameterHints");
            const InlayController = @import("../../../editor/contrib/inlayHints/browser/inlayHintsController.zig").InlayHintsController;
            const inlay = editor.getInstantiatedContribution(InlayController).?;
            const features_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while ((!model.hasCompleteSemanticTokens() or inlay.parts.len == 0 or folding.FoldingController.get(editor).?.state.?.regionStartingAt(1) == null) and time_compat.milliTimestamp(std.testing.io) < features_deadline) {
                try dispatchTestWindow(workbench);
            }
            try std.testing.expect(model.hasCompleteSemanticTokens() and model.hasSomeSemanticTokens());
            try std.testing.expect(inlay.parts.len > 0 and folding.FoldingController.get(editor).?.state.?.regionStartingAt(1) != null);
            try std.testing.expect(std.mem.indexOf(u8, (try editor.viewLineData(1)).content, "value:") != null);
            const MockLanguageResults = struct {
                semantic: ?@import("../../../editor/common/languages.zig").SemanticTokensResult = null,
                resolved: ?@import("../../../editor/common/languages.zig").InlayHint = null,
                failed: bool = false,
                fn semanticReady(context: *anyopaque, result: anyerror!?@import("../../../editor/common/languages.zig").SemanticTokensResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result) |value| self.semantic = value else |_| self.failed = true;
                }
                fn inlayReady(context: *anyopaque, result: anyerror!?@import("../../../editor/common/languages.zig").InlayHint) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result) |value| self.resolved = value else |_| self.failed = true;
                }
                fn wait(self: *@This(), wb: *terminal_window_type, req: @import("../../../base/common/lifecycle.zig").IDisposable, is_semantic: bool) !void {
                    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                    while (!self.failed and (if (is_semantic) self.semantic == null else self.resolved == null) and time_compat.milliTimestamp(std.testing.io) < deadline) {
                        _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        time_compat.sleepMillis(std.testing.io, 10);
                    }
                    if (self.failed or (if (is_semantic) self.semantic == null else self.resolved == null)) {
                        if (!self.failed) req.dispose();
                        return error.MockProviderUnavailable;
                    }
                }
            };
            var language_results: MockLanguageResults = .{};
            const full_providers = try features.document_semantic_tokens_provider.ordered(a, model, false);
            const full_provider = full_providers[0];
            const raw_full = try full_provider.request_document_semantic_tokens(full_provider.context, a, model.interface(), null, .{ .context = &language_results, .complete = MockLanguageResults.semanticReady });
            try language_results.wait(workbench, raw_full, true);
            const full_tokens = language_results.semantic.?;
            try std.testing.expectEqualSlices(u32, &.{ 0, 0, 5, 1, 1 }, full_tokens.payload.full);
            language_results.semantic = null;
            const raw_delta = try full_provider.request_document_semantic_tokens(full_provider.context, a, model.interface(), full_tokens.id, .{ .context = &language_results, .complete = MockLanguageResults.semanticReady });
            try language_results.wait(workbench, raw_delta, true);
            const delta = language_results.semantic.?;
            try std.testing.expect(delta.payload == .delta);
            try std.testing.expectEqualSlices(u32, &.{4}, delta.payload.delta[0].data);
            full_provider.release_document_semantic_tokens(full_provider.context, delta.id);
            const range_providers = try features.document_range_semantic_tokens_provider.ordered(a, model, false);
            const range_provider = range_providers[0];
            language_results.semantic = null;
            const raw_range = try range_provider.request_document_range_semantic_tokens(range_provider.context, a, model.interface(), model.getFullModelRange(), .{ .context = &language_results, .complete = MockLanguageResults.semanticReady });
            try language_results.wait(workbench, raw_range, true);
            try std.testing.expectEqualSlices(u32, &.{ 0, 0, 5, 1, 1 }, language_results.semantic.?.payload.full);
            const item = inlay.parts[0].item;
            const raw_resolve = try item.provider.resolve_inlay_hint.?(item.provider.context, a, model.interface(), item.hint, .{ .context = &language_results, .complete = MockLanguageResults.inlayReady });
            try language_results.wait(workbench, raw_resolve, false);
            try std.testing.expectEqualStrings("Mock resolved hint", language_results.resolved.?.tooltip.?);

            try editor.setCursorPosition(Position.init(1, 2));
            try smart_selection.growSelection(editor, true);
            const selection_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (editor.getContribution(smart_selection.SmartSelectContribution).?.controller.pending != null and time_compat.milliTimestamp(std.testing.io) < selection_deadline) {
                try dispatchTestWindow(workbench);
            }
            const selected = try editor.getModelSelections();
            defer allocator.free(selected);
            try std.testing.expect(!selected[0].isEmpty());
            const actions_mod = @import("../../../editor/contrib/codeAction/browser/codeAction.zig");
            const action_kinds = @import("../../../editor/contrib/codeAction/common/types.zig");
            const bulk = @import("../../../editor/browser/services/bulkEditService.zig");
            const ActionProbe = struct {
                result: ?*actions_mod.ManagedCodeActionSet = null,
                applied: ?bool = null,
                failure: ?anyerror = null,
                fn ready(context: *anyopaque, result: anyerror!*actions_mod.ManagedCodeActionSet) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result) |value| self.result = value else |err| self.failure = err;
                }
                fn appliedEdit(context: *anyopaque, result: anyerror!bulk.IBulkEditResult) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    if (result) |value| self.applied = value.is_applied else |err| self.failure = err;
                }
            };
            var action_probe: ActionProbe = .{};
            const action_request = (try actions_mod.getCodeActions(allocator, &features.code_action_provider, model, Range.init(1, 1, 1, 6), .{ .type = .Invoke, .trigger_action = .QuickFix, .filter = .{ .include = action_kinds.CodeActionKind.QuickFix } }, .None, .{ .context = &action_probe, .complete = ActionProbe.ready })).?;
            const action_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (action_probe.result == null and action_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < action_deadline) {
                try dispatchTestWindow(workbench);
            }
            if (action_probe.result == null and action_probe.failure == null) action_request.dispose();
            const action_set = action_probe.result orelse return error.MockCodeActionMissing;
            defer action_set.dispose();
            try std.testing.expectEqual(@as(usize, 1), action_set.valid_actions.len);
            const action = action_set.valid_actions[0].action;
            try std.testing.expectEqualStrings("Mock quick fix", action.title);
            const apply_request = try workbench.bulk_edit_api.apply(action.edit orelse return error.MockActionEditMissing, .{ .editor = editor }, .{ .context = &action_probe, .complete = ActionProbe.appliedEdit });
            const apply_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (action_probe.applied == null and action_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < apply_deadline) {
                try dispatchTestWindow(workbench);
            }
            if (action_probe.applied == null and action_probe.failure == null) if (apply_request) |request| request.dispose();
            try std.testing.expect(action_probe.applied orelse false);
            try expectLine(model, 1, "fixed(1)");
            try editor.undo();
            try expectLine(model, 1, "alpha(1)");

            try editor.setCursorPosition(Position.init(1, 2));
            try editor.formatDocument();
            const format_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (!(try lineStartsWith(model, 2, "    beta")) and time_compat.milliTimestamp(std.testing.io) < format_deadline) {
                try dispatchTestWindow(workbench);
            }
            try expectLine(model, 2, "    beta");
            try editor.undo();
            try expectLine(model, 2, "  beta");
            try editor.setCursorPosition(Position.init(1, 2));
            try workbench.commands.execute("editor.action.rename");
            const RenameController = @import("../../../editor/contrib/rename/browser/rename.zig").RenameController;
            const rename = editor.getInstantiatedContribution(RenameController).?;
            const rename_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (!rename.widget.visible and time_compat.milliTimestamp(std.testing.io) < rename_deadline) {
                try dispatchTestWindow(workbench);
            }
            try std.testing.expectEqualStrings("alpha", rename.widget.input.getValue());
            try rename.widget.input.setValue("renamed");
            try workbench.commands.execute("acceptRenameInput");
            const rename_edits_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (rename.state != .idle and time_compat.milliTimestamp(std.testing.io) < rename_edits_deadline) {
                try dispatchTestWindow(workbench);
            }
            try expectLine(model, 1, "renamed(1)");
            try editor.undo();
            try expectLine(model, 1, "alpha(1)");

            // Saving calls the languageclient's onWillSave waitUntil listener;
            // its returned workspace edit must be applied before writing.
            try editor.setCursorPosition(Position.init(1, model.getLineMaxColumn(1)));
            try editor.insertText("é");
            try workbench.commands.execute("workbench.action.files.save");
            const save_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (editor.document.hasPendingSave()) {
                if (time_compat.milliTimestamp(io) >= save_deadline) return error.MockDocumentSaveTimeout;
                try dispatchTestWindow(workbench);
            }
            const contents = try tmp.dir.readFileAlloc(io, "mock.txt", a, .limited(64 * 1024));
            try std.testing.expectEqualStrings("// mock save\nalpha(1)é\n  beta\n}\n", contents);
            // A disk write can finish before the client delivers didSave.
            // Observe that notification before issuing the next workspace edit.
            const notification_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (true) {
                const current = try MockCommand.call(a, workbench, extension_host, "fixture.lsp.status");
                const text = current.object.get("lastSaveText").?;
                if (text == .string) {
                    try std.testing.expectEqualStrings("// mock save\nalpha(1)é\n  beta\n}\n", text.string);
                    break;
                }
                if (time_compat.milliTimestamp(io) >= notification_deadline) return error.MockDidSaveTimeout;
                try dispatchTestWindow(workbench);
            }
            const applied = try MockCommand.call(a, workbench, extension_host, "fixture.lsp.applyEdit");
            try std.testing.expect(applied == .bool and applied.bool);
            try expectLine(model, 1, "// nested edit");
            const progress = try MockCommand.call(a, workbench, extension_host, "fixture.lsp.progress");
            try std.testing.expect(progress == .bool and progress.bool);
            const config_updated = try MockCommand.call(a, workbench, extension_host, "fixture.lsp.updateConfiguration");
            try std.testing.expect(config_updated == .bool and config_updated.bool);
            const persisted = try tmp.dir.readFileAlloc(io, "settings.json", allocator, .limited(64 * 1024));
            defer allocator.free(persisted);
            try std.testing.expect(std.mem.indexOf(u8, persisted, "updated by extension") != null);
            const config_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            var config_seen = false;
            while (!config_seen and time_compat.milliTimestamp(std.testing.io) < config_deadline) {
                const current = try MockCommand.call(a, workbench, extension_host, "fixture.lsp.status");
                if (current.object.get("configuration")) |cfg| if (cfg == .object) if (cfg.object.get("value")) |value| {
                    config_seen = value == .string and std.mem.eql(u8, value.string, "updated by extension");
                };
                if (!config_seen) time_compat.sleepMillis(std.testing.io, 20);
            }
            try std.testing.expect(config_seen);
            try tmp.dir.writeFile(io, .{ .sub_path = "watched.lspfixture", .data = "change" });
            const watch_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            var watched_file = false;
            while (!watched_file and time_compat.milliTimestamp(std.testing.io) < watch_deadline) {
                const current = try MockCommand.call(a, workbench, extension_host, "fixture.lsp.status");
                for (current.object.get("watched").?.array.items) |change| {
                    if (change == .object and std.mem.endsWith(u8, change.object.get("uri").?.string, "watched.lspfixture")) watched_file = true;
                }
                if (!watched_file) time_compat.sleepMillis(std.testing.io, 20);
            }
            try std.testing.expect(watched_file);
            try tmp.dir.createDir(io, "another", .default_dir);
            const other_root = try std.fs.path.join(allocator, &.{ root, "another" });
            defer allocator.free(other_root);
            try workbench.setWorkspaceFolders(&.{ root, other_root });
            const folders_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            var folders_seen = false;
            while (!folders_seen and time_compat.milliTimestamp(std.testing.io) < folders_deadline) {
                const current = try MockCommand.call(a, workbench, extension_host, "fixture.lsp.status");
                folders_seen = current.object.get("folders").?.array.items.len == 2;
                if (!folders_seen) time_compat.sleepMillis(std.testing.io, 20);
            }
            try std.testing.expect(folders_seen);
            const final_status = try MockCommand.call(a, workbench, extension_host, "fixture.lsp.status");
            const counts = final_status.object.get("counts").?.object;
            try std.testing.expect(counts.get("willSaveWaitUntil") != null and counts.get("save") != null and counts.get("applyEdit") != null);
            try std.testing.expect(counts.get("hover") != null and counts.get("signatureHelp") != null and counts.get("semanticFull") != null and counts.get("inlayHints") != null);
            for ([_][]const u8{ "completion", "documentSymbol", "definition", "declaration", "typeDefinition", "references", "highlight", "workspaceSymbol", "codeAction", "format", "prepareRename", "rename", "folding", "selectionRange", "semanticRange", "semanticDelta", "resolveInlayHint", "watchedFiles", "workspaceFolders", "configurationChanged" }) |method| {
                if (counts.get(method) == null) std.debug.print("Mock LSP method not reached: {s}\n", .{method});
                try std.testing.expect(counts.get(method) != null);
            }
        }

        test "Host integration: relative paths mirror the model URI language features use" {
            // Regression: a relative command-line path used to be mirrored with its
            // raw spelling while language-feature requests carried the model's
            // absolute URI. The host never found the document, so `gd`/F12 and the
            // other navigation actions returned no result for relative paths.
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            std.Io.Dir.cwd().access(io, "host/test-fixtures/language-features/package.json", .{}) catch return error.SkipZigTest;

            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "relative.json", .data = "{\n  \"a\": 1\n}\n" });
            var absolute_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const absolute_length = try tmp.dir.realPathFile(io, "relative.json", &absolute_buffer);
            var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const cwd_length = try Io.Dir.cwd().realPathFile(io, ".", &cwd_buffer);
            const relative = try std.fs.path.relativeAlloc(
                allocator,
                cwd_buffer[0..cwd_length],
                null,
                cwd_buffer[0..cwd_length],
                absolute_buffer[0..absolute_length],
            );
            defer allocator.free(relative);
            // The bug only manifests when the input spelling is relative.
            if (std.fs.path.isAbsolute(relative)) return error.SkipZigTest;

            const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.language_extensions.enable();

            var extension_host = try Extensions.init(
                allocator,
                io,
                workbench.extensionHostServices(),
                &.{.{ .path = "host/test-fixtures/language-features", .is_under_development = true, .explicit_proposed_api = true }},
                ".cache-ext/data-relative-fixture",
                "host/dist",
            );
            defer extension_host.deinit();

            const tab = workbench.activeTab().?;
            const model_uri = try std_uri.resourceKey(allocator, tab.editor.model.uri());
            defer allocator.free(model_uri);

            const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            var mirrored: ?[]u8 = null;
            while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extension_host.pump();
                if (extension_host.active) |active| {
                    mirrored = try std_uri.resourceKeyFromComponents(allocator, .{ .scheme = "file", .path = active.uri });
                    break;
                }
                time_compat.sleepMillis(std.testing.io, 10);
            }
            defer if (mirrored) |value| allocator.free(value);
            try std.testing.expect(mirrored != null);
            try std.testing.expectEqualStrings(model_uri, mirrored.?);

            // The fixture provider sees the mirrored document and the action jumps to
            // its target range on line 1.
            try tab.editor.setCursorPosition(Position.init(3, 1));
            const navigation_deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            var navigated = false;
            while (!navigated and time_compat.milliTimestamp(std.testing.io) < navigation_deadline) {
                _ = extension_host.pump();
                navigated = workbench.symbol_navigation.runEditorCommand(&go_to_commands.definition) catch false;
                if (navigated) try waitNavigation(workbench);
                if (!navigated) time_compat.sleepMillis(std.testing.io, 20);
            }
            try std.testing.expect(navigated);
            try std.testing.expectEqual(@as(usize, 1), tab.editor.modelCursorPosition().lineNumber);

            // Opening, selecting and closing tabs now deliver the document delta on
            // editor events, even if the host's message pump has not been called.
            try tmp.dir.writeFile(io, .{ .sub_path = "second.json", .data = "{\n}\n" });
            var second_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const second_length = try tmp.dir.realPathFile(io, "second.json", &second_buffer);
            try workbench.openPath(second_buffer[0..second_length]);
            const second = workbench.activeTab().?;
            try std.testing.expect(extension_host.active.?.tab == second);
            try std.testing.expect(extension_host.tabs_task.at == null);
            try second.editor.setCursorPosition(Position.init(2, 1));
            try std.testing.expectEqual(@as(usize, 2), extension_host.last_selections.items[0].endLineNumber);
            second.editor.emitCurrentViewState();
            try std.testing.expect(extension_host.visible_ranges_task.at != null);
            second.editor.model.setLanguage("plaintext");
            try std.testing.expectEqualStrings("plaintext", extension_host.active.?.language_id);
            for (0..256) |_| {
                if (extension_host.tabs_task.at == null and extension_host.visible_ranges_task.at == null) break;
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            }
            try std.testing.expect(extension_host.tabs_task.at == null and extension_host.visible_ranges_task.at == null);
            try std.testing.expectEqual(@as(usize, 2), extension_host.last_selections.items[0].endLineNumber);
            _ = try workbench.closeActive();
            try std.testing.expect(extension_host.active.?.tab == tab);
        }

        test "Host integration: CodeLens providers receive both distinct diff side documents before focus" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "diff.json", .data = "{}" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_len = try tmp.dir.realPathFile(io, "diff.json", &path_buffer);
            const path = path_buffer[0..path_len];
            const window = try TestWindow.init(a, io, &.{path}, 120, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const extensions = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/language-features", .is_under_development = true, .explicit_proposed_api = true }}, ".cache-ext/data-diff-lens-fixture", "host/dist");
            defer extensions.deinit();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "{\"old\":1}", "{\"new\":2}", "Original", "Modified");
            const tab = wb.activeTab().?;
            const diff = tab.diff.?.widget;
            try std.testing.expectEqual(diff.modified_editor, extensions.active.?.editor);
            const features = wb.language_extensions.features.?;
            const token = @import("../../../base/common/cancellation.zig").CancellationToken.None;
            const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extensions.pump();
                const providers = try features.code_lens_provider.ordered(a, diff.originalModel(), false);
                defer a.free(providers);
                if (providers.len != 0) break;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            for ([_]*TextModel{ diff.originalModel(), diff.modifiedModel() }, [_][]const u8{ "Original:{\"old\":1}", "Modified:{\"new\":2}" }) |model, title| {
                const providers = try features.code_lens_provider.ordered(arena.allocator(), model, false);
                try std.testing.expect(providers.len > 0);
                const list = (try providers[0].provide_code_lenses(providers[0].context, arena.allocator(), model.interface(), token)).?;
                defer if (list.disposable) |disposable| disposable.dispose();
                try std.testing.expectEqual(@as(usize, 2), list.lenses.len);
                try std.testing.expectEqualStrings(title, list.lenses[0].command.?.title);
                try std.testing.expect(list.lenses[1].command == null);
                const uri = try std_uri.resourceKey(arena.allocator(), model.uri());
                const id = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands);
                const value = try extensions.host.requestSync(arena.allocator(), id, "$executeContributedCommand", &.{
                    .{ .json = .{ .string = "fixture.executeCodeLens" } },
                    .{ .json = .{ .string = uri } },
                    .{ .json = .{ .integer = 1 } },
                }, null, 5000);
                try std.testing.expectEqual(@as(usize, 2), value.array.items.len);
                try std.testing.expectEqualStrings(title, value.array.items[0].object.get("title").?.string);
                try std.testing.expectEqualStrings("resolved lens", value.array.items[1].object.get("title").?.string);
                try std.testing.expectEqual(@as(i64, 1), value.array.items[1].object.get("start").?.integer);
                try std.testing.expect(extensions.language_features_actor.?.code_lens_commands.items.len != 0);
                for (0..64) |_| _ = wb.window_events.dispatch(std.math.maxInt(i64));
                try std.testing.expectEqual(@as(usize, 0), extensions.language_features_actor.?.code_lens_commands.items.len);
            }
            diff.setFocus(.original);
            try std.testing.expectEqual(diff.original_editor, extensions.active.?.editor);
            diff.setFocus(.modified);
            try std.testing.expectEqual(diff.modified_editor, extensions.active.?.editor);
        }

        test "Host integration: semantic document and multi-document highlights render both registered diff editors" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "diff.json", .data = "{}" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = path_buffer[0..try tmp.dir.realPathFile(io, "diff.json", &path_buffer)];
            const window = try TestWindow.init(a, io, &.{path}, 120, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const extensions = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/language-features", .is_under_development = true, .explicit_proposed_api = true }}, ".cache-ext/data-diff-highlight-fixture", "host/dist");
            defer extensions.deinit();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "{\"word\":1}", "{\"word\":2}", "Original", "Modified");
            const diff = wb.activeTab().?.diff.?.widget;
            const WordHighlighterContribution = @import("../../../editor/contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution;
            const original = diff.original_editor.getContribution(WordHighlighterContribution).?;
            const modified = diff.modified_editor.getContribution(WordHighlighterContribution).?;
            const features = wb.language_extensions.features.?;
            try std.testing.expectEqual(features, diff.original_editor.language_features.?);
            try std.testing.expectEqual(features, diff.modified_editor.language_features.?);
            const registered_editors = wb.code_editor_api.listCodeEditors();
            for ([_]*Editor{ diff.original_editor, diff.modified_editor }) |expected| {
                for (registered_editors) |registered| {
                    if (registered.context == expected.interface().context) break;
                } else return error.DiffEditorNotRegistered;
            }
            const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extensions.pump();
                const providers = try features.document_highlight_provider.ordered(a, diff.originalModel(), false);
                defer a.free(providers);
                const multi = try features.multi_document_highlight_provider.ordered(a, diff.originalModel(), false);
                defer a.free(multi);
                if (providers.len > 1 and multi.len > 1) break;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            diff.setFocus(.original);
            try diff.original_editor.setCursorPosition(Position.init(1, 4));
            original.trigger();
            const Pump = struct {
                fn settle(host: *Extensions, contribution: *WordHighlighterContribution) !void {
                    const limit = time_compat.milliTimestamp(std.testing.io) + 10_000;
                    while (time_compat.milliTimestamp(std.testing.io) < limit) {
                        _ = host.pump();
                        const highlighter = contribution.word_highlighter.?;
                        if (highlighter.pending_request == null and highlighter.pending_deadline_ms == null) return;
                        time_compat.sleepMillis(std.testing.io, 10);
                    }
                    return error.OccurrenceRequestDidNotSettle;
                }
            };
            try Pump.settle(extensions, original);
            try std.testing.expectEqual(1, original.word_highlighter.?.decorations.items.len);
            try std.testing.expectEqual(@as(@import("../../../editor/browser/editorBrowser.zig").DecorationKind, .word_highlight), original.word_highlighter.?.decorations.items[0].kind);
            try std.testing.expect(!modified.saveViewState());
            original.applyConfiguration(.{ .occurrences_highlight = .multi_file });
            original.trigger();
            try Pump.settle(extensions, original);
            try std.testing.expectEqual(1, modified.word_highlighter.?.decorations.items.len);
            try std.testing.expectEqual(@as(@import("../../../editor/browser/editorBrowser.zig").DecorationKind, .word_highlight_strong), modified.word_highlighter.?.decorations.items[0].kind);
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const command = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands);
            // Nested provider commands can require other window-owned tasks
            // (model resolution, provider completions). The legacy
            // requestSync harness only pumps RPC frames, so it can starve
            // those tasks depending on the timing of the reply.
            const Execute = struct {
                fn run(host: *Extensions, allocator: Allocator, actor: proxyIdentifier.ProxyIdentifier, args: []const rpc.Arg, completed: *bool) !std.json.Value {
                    defer completed.* = true;
                    return host.host.requestAwait(host.services.window, allocator, actor, "$executeContributedCommand", args, null, 5_000);
                }
                fn call(host: *Extensions, allocator: Allocator, actor: proxyIdentifier.ProxyIdentifier, args: []const rpc.Arg) !std.json.Value {
                    const queue = host.services.window;
                    const serial = queue.io;
                    var completed = false;
                    var future = try serial.concurrent(run, .{ host, allocator, actor, args, &completed });
                    defer if (!completed) {
                        _ = future.cancel(serial) catch {};
                    };
                    const limit = time_compat.milliTimestamp(std.testing.io) + 7_000;
                    while (!completed and time_compat.milliTimestamp(std.testing.io) < limit) {
                        _ = queue.dispatch(time_compat.milliTimestamp(std.testing.io));
                        time_compat.sleepMillis(std.testing.io, 1);
                    }
                    if (!completed) return error.HostTimeout;
                    return future.await(serial);
                }
            };
            const queries = try Execute.call(extensions, scratch.allocator(), command, &.{.{ .json = .{ .string = "fixture.highlightQueries" } }});
            var single_found = false;
            var multi_found = false;
            for (queries.array.items) |query| {
                const object = query.object;
                if (!std.mem.eql(u8, object.get("text").?.string, "{\"word\":1}")) continue;
                if (std.mem.eql(u8, object.get("type").?.string, "single")) single_found = true else {
                    for (object.get("others").?.array.items) |other| {
                        if (std.mem.eql(u8, other.object.get("text").?.string, "{\"word\":2}") and !std.mem.eql(u8, other.object.get("uri").?.string, object.get("uri").?.string)) multi_found = true;
                    }
                }
            }
            try std.testing.expect(single_found and multi_found);
            const original_uri = try std_uri.encodedResource(scratch.allocator(), diff.originalModel().uri());
            const value = try Execute.call(extensions, scratch.allocator(), command, &.{ .{ .json = .{ .string = "fixture.executeDocumentHighlights" } }, .{ .json = .{ .string = original_uri } } });
            try std.testing.expectEqual(1, value.array.items.len);
            try std.testing.expectEqual(2, value.array.items[0].object.get("start").?.integer);
            try std.testing.expectEqual(6, value.array.items[0].object.get("end").?.integer);
            try std.testing.expectEqual(1, value.array.items[0].object.get("kind").?.integer);
            try std.testing.expectEqual(0, extensions.language_features_actor.?.model_position_commands.items.len);
            const modified_uri = try std_uri.encodedResource(scratch.allocator(), diff.modifiedModel().uri());
            for ([_][]const u8{ original_uri, modified_uri }) |uri| {
                for ([_]bool{ false, true }) |recursive| {
                    const hovers = try Execute.call(extensions, scratch.allocator(), command, &.{ .{ .json = .{ .string = "fixture.executeHovers" } }, .{ .json = .{ .string = uri } }, .{ .json = .{ .bool = recursive } } });
                    var found = false;
                    for (hovers.array.items) |item| {
                        for (item.object.get("contents").?.array.items) |value_item| {
                            if (std.mem.eql(u8, value_item.string, "fixture hover")) {
                                found = true;
                                try std.testing.expectEqual(@as(i64, 2), item.object.get("start").?.integer);
                                try std.testing.expectEqual(@as(i64, 6), item.object.get("end").?.integer);
                            }
                        }
                    }
                    try std.testing.expect(found);
                    try std.testing.expectEqual(0, extensions.language_features_actor.?.model_position_commands.items.len);
                }
            }
            // The public code-action command uses the same registered provider
            // set on each genuine diff resource and preserves reversed selection.
            for ([_][]const u8{ original_uri, modified_uri }) |uri| {
                for ([_]i64{ 0, 1 }) |count| {
                    const actions = try Execute.call(extensions, scratch.allocator(), command, &.{ .{ .json = .{ .string = "fixture.executeCodeActions" } }, .{ .json = .{ .string = uri } }, .{ .json = .{ .string = "quickfix" } }, .{ .json = .{ .integer = count } } });
                    const items = actions.object.get("items").?.array.items;
                    try std.testing.expectEqual(@as(usize, 1), items.len);
                    try std.testing.expectEqualStrings("Fixture quick fix", items[0].object.get("title").?.string);
                    try std.testing.expect(items[0].object.get("preferred").?.bool);
                    if (count == 0) {
                        try std.testing.expect(items[0].object.get("edits") == null);
                    } else {
                        const edits = items[0].object.get("edits").?.array.items;
                        try std.testing.expectEqual(@as(usize, 1), edits.len);
                        try std.testing.expectEqualStrings(" ", edits[0].object.get("text").?.string);
                    }
                    const query = actions.object.get("query").?.object;
                    try std.testing.expect(query.get("selection").?.bool);
                    try std.testing.expectEqual(@as(i64, 6), query.get("anchor").?.integer);
                    try std.testing.expectEqual(@as(i64, 2), query.get("active").?.integer);
                }
                const disabled = try Execute.call(extensions, scratch.allocator(), command, &.{ .{ .json = .{ .string = "fixture.executeCodeActions" } }, .{ .json = .{ .string = uri } }, .{ .json = .{ .string = "refactor" } }, .{ .json = .{ .integer = 1 } } });
                try std.testing.expectEqual(@as(usize, 0), disabled.object.get("items").?.array.items.len);
                const source_actions = try Execute.call(extensions, scratch.allocator(), command, &.{ .{ .json = .{ .string = "fixture.executeCodeActions" } }, .{ .json = .{ .string = uri } }, .{ .json = .{ .string = "source" } }, .{ .json = .{ .integer = 0 } } });
                try std.testing.expectEqualStrings("Fixture source action", source_actions.object.get("items").?.array.items[0].object.get("title").?.string);
            }
            for (0..1000) |_| {
                if (extensions.language_features_actor.?.code_action_commands.items.len == 0) break;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expectEqual(@as(usize, 0), extensions.language_features_actor.?.code_action_commands.items.len);
            original.applyConfiguration(.{ .occurrences_highlight = .off });
            try std.testing.expect(!original.saveViewState() and !modified.saveViewState());
        }

        test "Host integration: async content hovers stream through real diff panes and cancel on pointer leave" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "hover.json", .data = "{}" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = path_buffer[0..try tmp.dir.realPathFile(io, "hover.json", &path_buffer)];
            const window = try TestWindow.init(a, io, &.{path}, 120, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const extensions = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/language-features", .is_under_development = true, .explicit_proposed_api = true }}, ".cache-ext/data-diff-hover-fixture", "host/dist");
            defer extensions.deinit();
            try wb.editors.openSnapshotDiff(wb.view_factory, io, null, path, "{\"word\":1}", "{\"word\":2}", "HoverOriginal", "HoverModified");
            const tab = wb.activeTab().?;
            const diff = tab.diff.?.widget;
            const HoverController = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            const DeadlineTimer = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").DeadlineTimer;
            const original = diff.original_editor.getContribution(HoverController).?;
            const modified = diff.modified_editor.getContribution(HoverController).?;
            original.updateSettings(.{ .delay = 60, .sticky = false });
            modified.updateSettings(.{ .delay = 60, .sticky = false });
            const features = wb.language_extensions.features.?;
            const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            // Both diff documents must be mirrored before the extension can
            // provide a hover. Dispatch the real model/task queue as well as
            // waiting for the eager extension activation barrier; the test
            // controls the hover timers manually only after startup settles.
            while ((extensions.eager_start_request != null or extensions.models_task.at != null) and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            try std.testing.expect(extensions.eager_start_request == null);
            try std.testing.expect(extensions.models_task.at == null);
            // Supply a deterministic early result through the same provider
            // registry as the delayed extension hover. Production editors do
            // not register a synthetic word/token hover (matching VS Code).
            const languages = @import("../../../editor/common/languages.zig");
            const EarlyProvider = struct {
                fn provide(_: *anyopaque, _: @import("../../../editor/common/model.zig").ITextModel, _: Position, _: @import("../../../base/common/cancellation.zig").CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
                    return .{ .range = Range.init(1, 3, 1, 7), .contents = &.{.{ .value = "fixture early hover" }} };
                }
            };
            const early_registration = try features.hover_provider.register(.{ .language = "json" }, .{
                .context = @constCast(&{}),
                .provide_hover = EarlyProvider.provide,
            });
            defer early_registration.dispose();
            const providers = try features.hover_provider.ordered(a, diff.originalModel(), false);
            defer a.free(providers);
            try std.testing.expect(providers.len >= 2);
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const arena = scratch.allocator();
            const command = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands);
            const Pump = struct {
                fn fire(timer: *DeadlineTimer) !void {
                    const due = (timer.pending orelse return error.ExpectedHoverDeadline).deadline_ms;
                    try std.testing.expect(timer.tick(due));
                }
                fn call(host: *Extensions, allocator: Allocator, id: @TypeOf(command), name: []const u8, argument: ?[]const u8) !std.json.Value {
                    var args: std.ArrayList(rpc.Arg) = .empty;
                    defer args.deinit(allocator);
                    try args.append(allocator, .{ .json = .{ .string = name } });
                    if (argument) |value| try args.append(allocator, .{ .json = .{ .string = value } });
                    return host.host.requestSync(allocator, id, "$executeContributedCommand", args.items, null, 5000);
                }
                fn waitFor(host: *Extensions, allocator: Allocator, id: @TypeOf(command), name: []const u8, kind: []const u8, count: usize) !void {
                    const limit = time_compat.milliTimestamp(std.testing.io) + 10_000;
                    while (time_compat.milliTimestamp(std.testing.io) < limit) {
                        _ = host.pump();
                        const events = try call(host, allocator, id, "fixture.hoverState", null);
                        var matching: usize = 0;
                        for (events.array.items) |event| {
                            if (std.mem.eql(u8, event.object.get("name").?.string, name) and std.mem.eql(u8, event.object.get("kind").?.string, kind)) matching += 1;
                        }
                        if (matching >= count) return;
                        time_compat.sleepMillis(std.testing.io, 5);
                    }
                    return error.HoverFixtureDidNotSettle;
                }
                fn findAction(root: *@import("ui").Node, action: []const u8) ?*@import("ui").Node {
                    if (root.getAttribute("data-hover-verbosity")) |value| if (std.mem.eql(u8, value, action)) return root;
                    var child = root.firstChild();
                    while (child) |node| : (child = node.nextSibling()) if (findAction(node, action)) |found| return found;
                    return null;
                }
                fn waitForContent(host: *Extensions, controller: *HoverController, content: []const u8) !void {
                    const limit = time_compat.milliTimestamp(std.testing.io) + 10_000;
                    while (time_compat.milliTimestamp(std.testing.io) < limit) {
                        _ = host.pump();
                        if (controller.widget().getWidgetContent()) |value| if (std.mem.indexOf(u8, value, content) != null) return;
                        time_compat.sleepMillis(std.testing.io, 5);
                    }
                    return error.HoverVerbosityDidNotComplete;
                }
                fn settle(host: *Extensions, controller: *HoverController) !void {
                    const limit = time_compat.milliTimestamp(std.testing.io) + 10_000;
                    while (time_compat.milliTimestamp(std.testing.io) < limit) {
                        // Both the native JSON provider and extension RPC deliver replies on this queue.
                        _ = host.services.window.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (controller.widget().operation.isIdle()) return;
                        time_compat.sleepMillis(std.testing.io, 5);
                    }
                    return error.HoverDidNotComplete;
                }
            };
            var diff_frame: std.Io.Writer.Allocating = .init(a);
            defer diff_frame.deinit();
            wb.preparePresentation();
            try wb.ui_window.render(&diff_frame.writer, .{});
            const bounds = tab.element.?.boundingRect();
            var mouse: @import("ui").MouseEvent = .{ .kind = .move, .x = bounds.x.snap() + diff.original_editor.gutterWidth() + 3, .y = bounds.y.snap() };
            try TestWindow.dispatchWindowPointer(wb, mouse);
            try Pump.fire(&original.operation_timer);
            try std.testing.expect(!original.isVisible());
            try Pump.waitFor(extensions, arena, command, "HoverOriginal", "start", 1);
            try Pump.fire(&original.operation_timer);
            try std.testing.expect(!original.widget().operation.isIdle());
            try std.testing.expect(original.isVisible());
            try std.testing.expect(std.mem.indexOf(u8, original.widget().getWidgetContent().?, "fixture early hover") != null);
            try std.testing.expect(std.mem.indexOf(u8, original.widget().getWidgetContent().?, "semantic HoverOriginal") == null);
            try Pump.fire(&original.loading_timer);
            try std.testing.expect(std.mem.indexOf(u8, original.widget().getWidgetContent().?, "Loading...") != null);
            try std.testing.expect((try Pump.call(extensions, arena, command, "fixture.releaseHover", "HoverOriginal")).bool);
            try Pump.settle(extensions, original);
            try std.testing.expect(std.mem.indexOf(u8, original.widget().getWidgetContent().?, "fixture early hover") != null);
            try std.testing.expect(std.mem.indexOf(u8, original.widget().getWidgetContent().?, "semantic HoverOriginal") != null);
            try std.testing.expect(std.mem.indexOf(u8, original.widget().getWidgetContent().?, "Loading...") == null);
            original.hideContentHover();
            try TestWindow.dispatchWindowPointer(wb, mouse);
            try Pump.fire(&original.operation_timer);
            try Pump.waitFor(extensions, arena, command, "HoverOriginal", "start", 2);
            mouse.x = bounds.x.snap() + diff.paneWidths().modifiedLeft() + diff.modified_editor.gutterWidth() + 3;
            try TestWindow.dispatchWindowPointer(wb, mouse);
            try std.testing.expect(original.widget().operation.isIdle() and !original.isVisible());
            try Pump.waitFor(extensions, arena, command, "HoverOriginal", "cancel", 1);
            try Pump.fire(&modified.operation_timer);
            try Pump.waitFor(extensions, arena, command, "HoverModified", "start", 1);
            try Pump.fire(&modified.operation_timer);
            try std.testing.expect((try Pump.call(extensions, arena, command, "fixture.releaseHover", "HoverModified")).bool);
            try Pump.settle(extensions, modified);
            try std.testing.expect(std.mem.indexOf(u8, modified.widget().getWidgetContent().?, "semantic HoverModified") != null);
            try std.testing.expect(!original.isVisible());

            // Use the actual rendered hover part's button, then repeat before
            // the extension resolves. Upstream cancels and accumulates delta.
            try diff.modified_view.paint();
            const widget = modified.widget().widget;
            const plus = Pump.findAction(widget.root.?, "increase") orelse return error.ExpectedVerbosityButton;
            var click: @import("ui").MouseEvent = .{ .kind = .click, .button = .left };
            plus.ownerDocument().dispatchMouse(plus, &click);
            try Pump.waitFor(extensions, arena, command, "HoverModified", "verbosity-start", 1);
            plus.ownerDocument().dispatchMouse(plus, &click);
            try Pump.waitFor(extensions, arena, command, "HoverModified", "verbosity-cancel", 1);
            try Pump.waitFor(extensions, arena, command, "HoverModified", "verbosity-start", 2);
            try std.testing.expect((try Pump.call(extensions, arena, command, "fixture.releaseHover", "HoverModified")).bool);
            try Pump.waitForContent(extensions, modified, "semantic HoverModified verbosity 2");
            try std.testing.expect(modified.isFocused());
            try diff.modified_view.paint();
            const minus = Pump.findAction(widget.root.?, "decrease") orelse return error.ExpectedVerbosityButton;
            const document = minus.ownerDocument();
            try std.testing.expect(document.focus(minus));
            _ = document.dispatchKey(.enter, .{});
            try Pump.waitFor(extensions, arena, command, "HoverModified", "verbosity-start", 3);
            try std.testing.expect((try Pump.call(extensions, arena, command, "fixture.releaseHover", "HoverModified")).bool);
            try Pump.waitForContent(extensions, modified, "semantic HoverModified verbosity 2 verbosity -1");
            try std.testing.expect(!original.isVisible());
            modified.widget().updateHoverVerbosityLevel(.Increase, null, false);
            try Pump.waitFor(extensions, arena, command, "HoverModified", "verbosity-start", 4);
            modified.hideContentHover();
            try Pump.waitFor(extensions, arena, command, "HoverModified", "verbosity-cancel", 2);
            try std.testing.expect(!modified.isVisible());
        }

        test "Host integration: Quick Diff providers resolve virtual originals and publish source-control information asynchronously" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const a = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "quickdiff-fixture.txt", .data = "after\nsecond\n" });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path = path_buffer[0..try tmp.dir.realPathFile(io, "quickdiff-fixture.txt", &path_buffer)];
            const window = try TestWindow.init(a, io, &.{path}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const quick_diff = @import("../../contrib/scm/common/quickDiff.zig");
            const native = struct {
                fn original(_: *anyopaque, allocator: Allocator, _: std.Uri) !?quick_diff.Original {
                    const resource: std.Uri = .{ .scheme = "quickdiff-fixture", .path = .{ .raw = "/baseline #?.txt" }, .query = .{ .raw = "source=fixture#query" } };
                    const encoded = try std_uri.encodedResource(allocator, resource);
                    errdefer allocator.free(encoded);
                    return .{ .resource_uri = encoded, .ref_label = try allocator.dupe(u8, "Native baseline") };
                }
            };
            var primary: quick_diff.QuickDiffProvider = .{ .context = @constCast(&{}), .id = "fixture.primary", .label = "Native baseline", .kind = .primary, .get_original_fn = native.original };
            const registration = try wb.scm.quick_diff_api.?.addQuickDiffProvider(&primary);
            defer registration.dispose();
            const extensions = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/quick-diff", .is_under_development = true, .explicit_proposed_api = true }}, ".cache-ext/data-quickdiff-fixture", "host/dist");
            defer extensions.deinit();
            const editor = wb.activeTab().?.editor;
            const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extensions.pump();
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (extensions.quick_diff_actor.?.providers.count() == 1 and extensions.document_content_actor.?.providers.count() == 1) break;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expectEqual(@as(usize, 1), extensions.quick_diff_actor.?.providers.count());
            try std.testing.expectEqual(@as(usize, 1), extensions.document_content_actor.?.providers.count());
            var reference = (try wb.scm.quick_diff_model_api.?.createQuickDiffModelReference(editor.model.uri(), .{})) orelse return error.TestExpectedQuickDiffModel;
            defer reference.dispose();
            const model = reference.object;
            const Pump = struct {
                fn settle(host: *Extensions, workbench: @TypeOf(wb), quick: *@import("../../contrib/scm/browser/quickDiffModel.zig").QuickDiffModel, expected: usize) !void {
                    const limit = time_compat.milliTimestamp(std.testing.io) + 10_000;
                    while (time_compat.milliTimestamp(std.testing.io) < limit) {
                        _ = host.pump();
                        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (quick.quickDiffs().len == expected and quick.due_at == null and quick.provider_query == null and quick.resolving == null and quick.pending == null) return;
                        time_compat.sleepMillis(std.testing.io, 10);
                    }
                    return error.QuickDiffDidNotSettle;
                }
            };
            try Pump.settle(extensions, wb, model, 2);
            try std.testing.expectEqual(@as(usize, 2), model.all_changes.items.len);
            var baseline: ?*EditorDocument = null;
            for (model.quickDiffs()) |quick| {
                const original = model.getDiffEditorModel(quick.id) orelse return error.TestExpectedOriginalModel;
                if (baseline) |document| try std.testing.expectEqual(document, original.original_document) else baseline = original.original_document;
            }
            const original = baseline.?;
            try expectLine(original.model, 1, "before");
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const arena = scratch.allocator();
            try std.testing.expectEqualStrings("/baseline #?.txt", try std_uri.path(original.model.uri(), arena));
            try std.testing.expectEqualStrings("source=fixture#query", try std_uri.query(original.model.uri(), arena));
            const editor_uri = try std_uri.encodedResource(arena, editor.model.uri());
            const command_id = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands);
            const commands = struct {
                fn call(host: *Extensions, allocator: Allocator, id: @TypeOf(command_id), name: []const u8, value: ?[]const u8) !std.json.Value {
                    var args: std.ArrayList(rpc.Arg) = .empty;
                    defer args.deinit(allocator);
                    try args.append(allocator, .{ .json = .{ .string = name } });
                    if (value) |argument| try args.append(allocator, .{ .json = .{ .string = argument } });
                    return host.host.requestSync(allocator, id, "$executeContributedCommand", args.items, null, 5000);
                }
            };
            const documents = try commands.call(extensions, arena, command_id, "fixture.quickDiff.documents", null);
            try std.testing.expectEqual(@as(usize, 1), documents.array.items.len);
            try std.testing.expectEqualStrings("before\nsecond\n", documents.array.items[0].object.get("text").?.string);
            _ = try commands.call(extensions, arena, command_id, "fixture.quickDiff.createInformation", editor_uri);
            const information = try commands.call(extensions, arena, command_id, "fixture.quickDiff.information", null);
            try std.testing.expectEqual(@as(i64, editor.model.getVersionId()), information.object.get("documentVersion").?.integer);
            try std.testing.expect(!information.object.get("isStale").?.bool);
            try std.testing.expectEqual(@as(usize, 1), information.object.get("changes").?.array.items.len);
            _ = try commands.call(extensions, arena, command_id, "fixture.quickDiff.update", "after\nsecond\n");
            const update_deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            while (time_compat.milliTimestamp(std.testing.io) < update_deadline) {
                _ = extensions.pump();
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (try lineEquals(original.model, 1, "after")) break;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try expectLine(original.model, 1, "after");
            try Pump.settle(extensions, wb, model, 2);
            try std.testing.expectEqual(@as(usize, 0), model.all_changes.items.len);
            const updated = try commands.call(extensions, arena, command_id, "fixture.quickDiff.information", null);
            try std.testing.expectEqual(@as(usize, 0), updated.object.get("changes").?.array.items.len);
            _ = try commands.call(extensions, arena, command_id, "fixture.quickDiff.dispose", null);
            try Pump.settle(extensions, wb, model, 1);
            try std.testing.expectEqual(@as(usize, 0), extensions.quick_diff_actor.?.informations.count());
            // Definition links use the same virtual URI resolver as quick diff.
            try editor.setCursorPosition(Position.init(1, 2));
            try std.testing.expect(runLspCommand(wb.extensionHostServices(), "editor.action.revealDefinition"));
            try waitNavigation(wb);
            const navigation_deadline = time_compat.milliTimestamp(io) + 10_000;
            while (!std.mem.eql(u8, wb.activeTab().?.editor.model.uri().scheme, "quickdiff-fixture") and time_compat.milliTimestamp(io) < navigation_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            const navigated = wb.activeTab().?.editor;
            try std.testing.expectEqualStrings("quickdiff-fixture", navigated.model.uri().scheme);
            try std.testing.expectEqualStrings("/baseline #?.txt", try std_uri.path(navigated.model.uri(), arena));
            try std.testing.expectEqualStrings("source=fixture#query", try std_uri.query(navigated.model.uri(), arena));
            try expectLine(navigated.model, 2, "second");
            try std.testing.expectEqual(@as(usize, 2), navigated.modelCursorPosition().lineNumber);
        }

        test "Host integration: multi-diff tabs expose declared pairs and offscreen documents through virtualization" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const a = std.testing.allocator;
            var scratch = std.heap.ArenaAllocator.init(a);
            defer scratch.deinit();
            const arena = scratch.allocator();
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "bootstrap.json", .data = "{}" });
            const bootstrap = try tmp.dir.realPathFileAlloc(io, "bootstrap.json", arena);
            const Resource = @import("../../common/editor.zig").IMultiDiffEditorResource;
            var resources: [3]Resource = undefined;
            for (&resources, 0..) |*resource, index| {
                var uris: [2]std.Uri = undefined;
                for ([_][]const u8{ "old", "new" }, 0..) |side, side_index| {
                    const name = try std.fmt.allocPrint(arena, "{d}-{s}.json", .{ index, side });
                    var contents: std.ArrayList(u8) = .empty;
                    try contents.appendSlice(arena, try std.fmt.allocPrint(arena, "{s}-{d}\n", .{ side, index }));
                    for (1..45) |line| try contents.appendSlice(arena, try std.fmt.allocPrint(arena, "{s} {d}\n", .{ side, line }));
                    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = contents.items });
                    const path = try tmp.dir.realPathFileAlloc(io, name, arena);
                    uris[side_index] = try std.Uri.parse(try std_uri.encodedResource(arena, .{ .scheme = "file", .path = .{ .raw = path } }));
                }
                resource.* = .{ .original = uris[0], .modified = uris[1] };
            }
            const window = try TestWindow.init(a, io, &.{bootstrap}, 120, 24);
            defer window.deinit();
            const wb = window.workbench;
            try wb.language_extensions.enable();
            const extensions = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/language-features", .is_under_development = true, .explicit_proposed_api = true }}, ".cache-ext/data-multi-diff-fixture", "host/dist");
            defer extensions.deinit();
            const features = wb.language_extensions.features.?;
            const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extensions.pump();
                const providers = try features.code_lens_provider.ordered(arena, wb.activeTab().?.editor.model, false);
                if (providers.len != 0) break;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try wb.editor_api.openMultiDiffResources(.{ .multiDiffSource = try std.Uri.parse("multi-diff-editor:ext-host-test"), .label = "Extension host comparison", .resources = &resources });
            for (0..6000) |_| {
                if (wb.activeTab()) |tab| if (tab.multi_diff) |multi| {
                    if (!multi.widget.getViewModel().?.isLoading()) break;
                };
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                _ = extensions.pump();
                std.Io.sleep(wb.async_io, .fromMilliseconds(1), .awake) catch {};
            }
            const tab = wb.activeTab() orelse return error.TestExpectedMultiDiffTab;
            const multi = tab.multi_diff orelse return error.TestExpectedMultiDiffTab;
            const vm = multi.widget.getViewModel().?;
            try std.testing.expectEqual(@as(usize, 3), vm.items().len);
            const last = vm.items()[2];
            try std.testing.expect(multi.widget.impl.bindingFor(last) == null);
            for (0..32) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            const command_id = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands);
            const command_args = &.{rpc.Arg{ .json = .{ .string = "fixture.tabState" } }};
            const state = try extensions.host.requestSync(arena, command_id, "$executeContributedCommand", command_args, null, 5000);
            const groups = state.object.get("groups").?.array.items;
            try std.testing.expectEqual(@as(usize, 1), groups.len);
            try std.testing.expectEqual(@as(i64, 1), groups[0].object.get("column").?.integer);
            const tabs = groups[0].object.get("tabs").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), tabs.len);
            const comparison = tabs[1].object;
            const open_events = state.object.get("tabEvents").?.array.items;
            try std.testing.expect(for (open_events) |event| {
                if (event.object.get("opened").?.array.items.len > 0) break true;
            } else false);
            try std.testing.expect(comparison.get("active").?.bool);
            try std.testing.expect(!comparison.get("pinned").?.bool);
            const diffs = comparison.get("diffs").?.array.items;
            try std.testing.expectEqual(@as(usize, resources.len), diffs.len);
            for (diffs, resources) |wire, resource| {
                try expectFileResource(arena, resource.original.?, wire.object.get("original").?.string);
                try expectFileResource(arena, resource.modified.?, wire.object.get("modified").?.string);
            }
            const docs = state.object.get("documents").?.array.items;
            try std.testing.expectEqual(@as(usize, 7), docs.len);
            try std.testing.expect(for (docs) |doc| {
                if (std.mem.eql(u8, doc.object.get("firstLine").?.string, "old-2")) break true;
            } else false);
            // A language feature can use the last unmounted document before
            // it is scrolled into view, and the real active editor follows both sides.
            const model = last.original.model;
            try std.testing.expectEqualStrings("json", model.getLanguageId());
            const value = try extensions.host.requestSync(arena, command_id, "$executeContributedCommand", &.{
                .{ .json = .{ .string = "fixture.executeCodeLens" } },
                .{ .json = .{ .string = try std_uri.encodedResource(arena, model.uri()) } },
                .{ .json = .{ .integer = 0 } },
            }, null, 5000);
            try std.testing.expectEqual(@as(usize, 1), value.array.items.len);
            try std.testing.expectEqualStrings(":old-2", value.array.items[0].object.get("title").?.string);
            // Virtualized templates retain their editor contributions, not just
            // the native editor pointers. In-flight old model requests detach
            // before the same contribution is mounted on the last item.
            const first_control = multi.widget.impl.bindingFor(vm.items()[0]).?.editor.?;
            const Lens = @import("../../../editor/contrib/codelens/browser/codelensController.zig").CodeLensContribution;
            const Find = @import("../../../editor/contrib/find/browser/findController.zig").FindController;
            const Word = @import("../../../editor/contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution;
            const Sticky = @import("../../../editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController;
            const Hover = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            const first_hover = first_control.modified_editor.getContribution(Hover).?;
            const first_hover_widget = first_hover.widget();
            const Suggest = @import("../../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;
            const first_suggest = first_control.modified_editor.getContribution(Suggest).?;
            const first_suggest_widget = first_suggest.widget;
            const first_lens = first_control.modified_editor.getContribution(Lens).?;
            const first_find = first_control.modified_editor.getContribution(Find).?;
            const first_word = first_control.modified_editor.getContribution(Word).?;
            const first_sticky = first_control.modified_editor.getContribution(Sticky).?;
            // A focused item intentionally remains alive outside the viewport.
            // Blur the composite before forcing viewport eviction.
            try multi.widget.setFocused(false);
            try multi.widget.impl.setScrollState(@intCast(multi.widget.impl.scroll_view.layout.scrollHeight), null);
            try std.testing.expect(multi.widget.impl.bindingFor(vm.items()[0]) == null);
            const recycled = multi.widget.impl.bindingFor(last).?.editor.?;
            try std.testing.expectEqual(first_control, recycled);
            try std.testing.expectEqual(first_lens, recycled.modified_editor.getContribution(Lens).?);
            try std.testing.expectEqual(first_find, recycled.modified_editor.getContribution(Find).?);
            try std.testing.expectEqual(first_word, recycled.modified_editor.getContribution(Word).?);
            try std.testing.expectEqual(first_sticky, recycled.modified_editor.getContribution(Sticky).?);
            try std.testing.expectEqual(first_hover, recycled.modified_editor.getContribution(Hover).?);
            try std.testing.expectEqual(first_hover_widget, first_hover.widget());
            try std.testing.expectEqual(first_suggest, recycled.modified_editor.getContribution(Suggest).?);
            try std.testing.expectEqual(first_suggest_widget, first_suggest.widget);
            try std.testing.expectEqual(last.modified.model, first_suggest.editor.model);
            try std.testing.expectEqual(last.modified.model, first_hover.model.?);
            try std.testing.expectEqual(last.modified.model, first_lens.editor.model);
            try std.testing.expectEqual(recycled.modified_view, first_lens.view.?);
            try multi.widget.reveal(.{ .original = resources[2].original, .modified = resources[2].modified }, null);
            try multi.widget.setFocused(true);
            const control = multi.widget.activeControl() orelse return error.TestExpectedMultiDiffControl;
            control.setFocus(.original);
            try std.testing.expectEqual(control.original_editor, extensions.active.?.editor);
            control.setFocus(.modified);
            try std.testing.expectEqual(control.modified_editor, extensions.active.?.editor);
            const after = try extensions.host.requestSync(arena, command_id, "$executeContributedCommand", command_args, null, 5000);
            try std.testing.expectEqual(@as(usize, 7), after.object.get("documents").?.array.items.len);
            try expectFileResource(arena, control.modified_editor.model.uri(), after.object.get("activeDocument").?.string);
            // Exercise the main-thread move RPC, including zero-based wire
            // columns, signed append index, target-group creation, and focus
            // preservation. The real extension host must see both groups.
            const source_pane = wb.activePane().?;
            const source_id = source_pane.group.id;
            const comparison_id = try Extensions.tabId(arena, source_id, tab.input);
            const actor = &extensions.editor_tabs_actor.?;
            _ = try actor.invoke("$moveTab", &.{
                .{ .json = .{ .string = comparison_id } },
                .{ .json = .{ .integer = -1 } },
                .{ .json = .{ .integer = 1 } },
                .{ .json = .{ .bool = true } },
            }, arena);
            try std.testing.expectEqual(source_id, wb.activePane().?.group.id);
            try std.testing.expect(wb.activeTab().?.multi_diff == null);
            const ordered = try wb.part.orderedViews(arena);
            try std.testing.expectEqual(@as(usize, 2), ordered.len);
            try std.testing.expectEqual(tab, ordered[1].activeTab().?);
            for (0..32) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            const moved_state = try extensions.host.requestSync(arena, command_id, "$executeContributedCommand", command_args, null, 5000);
            const moved_groups = moved_state.object.get("groups").?.array.items;
            try std.testing.expectEqual(@as(usize, 2), moved_groups.len);
            try std.testing.expectEqual(@as(i64, 2), moved_groups[1].object.get("column").?.integer);
            try std.testing.expect(!moved_groups[1].object.get("active").?.bool);
            const moved_id = try Extensions.tabId(arena, ordered[1].group.id, tab.input);
            _ = try actor.invoke("$moveTab", &.{
                .{ .json = .{ .string = moved_id } },
                .{ .json = .{ .integer = 0 } },
                .{ .json = .{ .integer = 0 } },
                .{ .json = .{ .bool = false } },
            }, arena);
            try std.testing.expectEqual(tab, wb.activeTab().?);
            try std.testing.expectEqual(@as(usize, 0), wb.activePane().?.group.model.indexOf(.{ .input = tab.input }).?);
            for (0..32) |_| _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            // Like textModelResolverService.test.ts, wait for disposal.
            // The close reply confirms the tab closed. Each model's last
            // reference can be released on a later window turn.
            const model_count = resources.len * 2;
            const Removals = struct {
                pending: [model_count]?*TextModel = @splat(null),
                count: usize = 0,

                fn removed(entry: @import("../../../editor/common/services/resolverService.zig").IResolvedTextEditorModel, self: *@This()) !void {
                    for (&self.pending) |*expected| {
                        if (expected.* != entry.textEditorModel) continue;
                        expected.* = null;
                        self.count += 1;
                        break;
                    }
                }
            };
            var removals = Removals{};
            for (vm.items(), 0..) |item, i| {
                removals.pending[2 * i] = item.original.model;
                removals.pending[2 * i + 1] = item.modified.model;
            }
            {
                const listener = try extensions.services.model_service.on_model_removed.listenDisposable(&removals, Removals.removed);
                defer listener.dispose();
                const close_result = try extensions.host.requestSync(arena, command_id, "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.closeComparison" } }}, null, 5000);
                try std.testing.expect(close_result.bool);
                const close_deadline = time_compat.milliTimestamp(io) + 5000;
                while (removals.count < removals.pending.len and time_compat.milliTimestamp(io) < close_deadline) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    _ = extensions.pump();
                    if (removals.count < removals.pending.len) time_compat.sleepMillis(io, 1);
                }
                try std.testing.expectEqual(removals.pending.len, removals.count);
            }
            const closed = try extensions.host.requestSync(arena, command_id, "$executeContributedCommand", command_args, null, 5000);
            try std.testing.expectEqual(@as(usize, 1), closed.object.get("documents").?.array.items.len);
            try std.testing.expect(for (closed.object.get("tabEvents").?.array.items) |event| {
                if (event.object.get("closed").?.array.items.len > 0) break true;
            } else false);
            // The extension's close promise must remain pending during the
            // normal dirty confirmation and report cancellation truthfully.
            const bootstrap_tab = wb.activeTab().?;
            try bootstrap_tab.editor.insertText("dirty");
            const CloseResult = struct {
                resolved: bool = false,
                closed: bool = false,
                fn complete(context: *anyopaque, reply: rpc.Reply) void {
                    const result: *@This() = @ptrCast(@alignCast(context));
                    result.resolved = true;
                    result.closed = reply == .json and reply.json == .bool and reply.json.bool;
                }
            };
            for ([_]usize{ 2, 1 }) |choice| {
                var result: CloseResult = .{};
                _ = try extensions.host.call(command_id, "$executeContributedCommand", &.{
                    .{ .json = .{ .string = "fixture.closeNamedTab" } },
                    .{ .json = .{ .string = "bootstrap.json" } },
                }, null, .{ .context = &result, .callback = CloseResult.complete });
                const confirm_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                while (!wb.dialog_service.hasDialog() and !result.resolved and time_compat.milliTimestamp(std.testing.io) < confirm_deadline) {
                    _ = extensions.pump();
                    time_compat.sleepMillis(std.testing.io, 5);
                }
                try std.testing.expect(wb.dialog_service.hasDialog());
                try std.testing.expect(!result.resolved);
                try std.testing.expectEqual(bootstrap_tab, wb.activeTab().?);
                wb.dialog_service.model.close(choice);
                const reply_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                while (!result.resolved and time_compat.milliTimestamp(std.testing.io) < reply_deadline) {
                    _ = extensions.pump();
                    time_compat.sleepMillis(std.testing.io, 5);
                }
                try std.testing.expect(result.resolved);
                try std.testing.expectEqual(choice == 1, result.closed);
                if (choice == 2) try std.testing.expectEqual(bootstrap_tab, wb.activeTab().?);
            }
            try std.testing.expect(wb.activeTab() == null);
        }

        test "Host integration: real Zig extension starts ZLS and provides hover" {
            if (!build_options.host_integration) return error.SkipZigTest;
            // Explicit opt-in keeps ordinary CI independent of a developer's
            // installed Zig/ZLS binaries and avoids installer network access.
            const extension_path = std.mem.span(std.c.getenv("VSCODE_T_ZIG_EXTENSION") orelse return error.SkipZigTest);
            const zig_path = std.mem.span(std.c.getenv("VSCODE_T_ZIG_PATH") orelse return error.SkipZigTest);
            const zls_path = std.mem.span(std.c.getenv("VSCODE_T_ZLS_PATH") orelse return error.SkipZigTest);
            try verifyRealZig(extension_path, zig_path, zls_path, false);
            try verifyRealZig(extension_path, zig_path, zls_path, true);
        }

        // This is deliberately separate from the synthetic LSP matrix: it
        // opens the actual checkout, build.zig and real editor implementation.
        test "Host integration: real Zig extension works on this repository" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const extension_path = std.mem.span(std.c.getenv("VSCODE_T_ZIG_EXTENSION") orelse return error.SkipZigTest);
            const zig_path = std.mem.span(std.c.getenv("VSCODE_T_ZIG_PATH") orelse return error.SkipZigTest);
            const zls_path = std.mem.span(std.c.getenv("VSCODE_T_ZLS_PATH") orelse return error.SkipZigTest);
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const a = scratch.allocator();
            const checkout = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
            // ZLS skips hidden directory components when indexing workspace symbols.
            // Expose the same checkout through a visible path for the duration of the test.
            const alias = alias: {
                var parts = std.fs.path.componentIterator(checkout);
                while (parts.next()) |part| {
                    if (!std.mem.startsWith(u8, part.name, ".")) continue;
                    var random: [12]u8 = undefined;
                    io.random(&random);
                    const path = try std.fs.path.join(a, &.{ try zlsTestTempRoot(), &std.fmt.bytesToHex(random, .lower) });
                    try std.Io.Dir.symLinkAbsolute(io, checkout, path, .{ .is_directory = true });
                    break :alias @as(?[]const u8, path);
                }
                break :alias null;
            };
            defer if (alias) |path| {
                if (@import("builtin").os.tag == .windows) {
                    std.Io.Dir.deleteDirAbsolute(io, path) catch {};
                } else {
                    std.Io.Dir.deleteFileAbsolute(io, path) catch {};
                }
            };
            const repo = alias orelse checkout;
            try std.Io.Dir.cwd().access(io, "build.zig", .{});
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            const source_path = try std.fs.path.join(a, &.{ repo, "src/vs/editor/common/core/range.zig" });
            const definition_path = try std.fs.path.join(a, &.{ repo, "src/vs/editor/common/core/position.zig" });
            const theme_root = try std.Io.Dir.cwd().realPathFileAlloc(io, "vscode/extensions/theme-defaults", a);
            const original_source = try std.Io.Dir.cwd().readFileAlloc(io, source_path, a, .limited(1024 * 1024));
            const original_definition = try std.Io.Dir.cwd().readFileAlloc(io, definition_path, a, .limited(1024 * 1024));

            // Store settings and extension data outside the checked-in files.
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const data_path = try tmp.dir.realPathFileAlloc(io, ".", a);
            const settings_path = try std.fs.path.join(a, &.{ data_path, "settings.json" });
            const settings = try std.json.Stringify.valueAlloc(a, .{
                .@"zig.path" = zig_path,
                .@"zig.zls.path" = zls_path,
                .@"zig.zls.enabled" = "on",
                .@"zig.zls.trace.server" = "verbose",
                .@"workbench.colorTheme" = "Dark 2026",
            }, .{});
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = settings });
            var catalog = try @import("../../services/extensions/common/extensionsRegistry.zig").scan(allocator, io, &.{extension_path});
            defer catalog.deinit();
            const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 30, .{ .initial_user_settings_paths = &.{settings_path} }, null);
            defer window.deinit();
            const workbench = window.workbench;
            workbench.setDeclarativeExtensions(&catalog);
            try workbench.theme_controller.registerThemeSources(&.{.{ .root = theme_root, .id = "Dark 2026", .settings_id = "Dark 2026", .label = "Dark 2026", .ui_theme = "vs-dark", .path = "themes/2026-dark.json" }});
            workbench.theme_controller.applyThemeSettings();
            try workbench.setWorkspaceFolders(&.{repo});
            try workbench.openPath(source_path);
            try workbench.language_extensions.enable();
            const editor = workbench.activeTab().?.editor;
            const model = editor.model;
            try std.testing.expectEqualStrings("zig", model.getLanguageId());
            const fields = try repositorySourcePosition(model, "startLineNumber: usize");
            const type_offset = fields.column - 1 + "startLineNumber: ".len;
            const registry = @import("../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry;
            model.forceTokenization(fields.lineNumber);
            var lexical_tokens = try model.tokenization().getLineTokens(fields.lineNumber);
            defer lexical_tokens.deinit();
            const lexical_color = registry.instance.getColorForToken(lexical_tokens.getForeground(lexical_tokens.findTokenIndexAtOffset(type_offset))) orelse return error.RepositoryLexicalColorMissing;
            const call = try repositorySourcePosition(model, "Position.init(self.startLineNumber");
            const method = Position.init(call.lineNumber, call.column + "Position.".len + 1);
            const range_declaration = try repositorySourcePosition(model, "pub const Range = struct");
            const literal_call = try repositorySourcePosition(model, "Range.init(1, 2, 1, 3)");
            const extension_host = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{.{ .path = extension_path }}, data_path, "host/dist");
            defer extension_host.deinit();
            const features = workbench.language_extensions.features.?;

            const deadline = time_compat.milliTimestamp(std.testing.io) + 60_000;
            while ((!model.hasCompleteSemanticTokens() or !features.hover_provider.has(model) or !features.completion_provider.has(model)) and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 20);
            }
            try std.testing.expect(extension_host.activated);
            try std.testing.expect(model.hasCompleteSemanticTokens() and model.hasSomeSemanticTokens());
            // Use the real default theme, not an all-token fixture override.
            model.forceTokenization(fields.lineNumber);
            var tokens = try model.tokenization().getLineTokens(fields.lineNumber);
            defer tokens.deinit();
            const type_color = @import("../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry.instance.getColorForToken(tokens.getForeground(tokens.findTokenIndexAtOffset(type_offset))) orelse return error.RepositorySemanticColorMissing;
            try std.testing.expectEqual(@as(u8, 0x4e), type_color.r);
            try std.testing.expectEqual(@as(u8, 0xc9), type_color.g);
            try std.testing.expectEqual(@as(u8, 0xb0), type_color.b);
            try std.testing.expect(lexical_color.r != type_color.r or lexical_color.g != type_color.g or lexical_color.b != type_color.b);
            // Exercise the native editor DOM/layout/paint path, not just
            // the semantic store. At least one actual `usize` must use the
            // semantic foreground in the rendered terminal cell grid.
            try editor.setCursorPosition(fields);
            const watermark = @import("../../browser/parts/editor/editorGroupWatermark.zig");
            const surface = workbench.ui_window;
            try workbench.part.layoutEditorArea(false, watermark.Colors.fromTheme(workbench.theme_controller.theme_palette), workbench.watermarkShortcuts());
            try workbench.activeTab().?.view.paint();
            try surface.paintFrame();
            const grid = surface.grid();
            const wanted = ui.cell.packColor(.{ .r = type_color.r, .g = type_color.g, .b = type_color.b });
            var painted_type = false;
            const glyphs = [_]u32{ 'u', 's', 'i', 'z', 'e' };
            for (0..grid.rows) |row| for (0..grid.cols -| (glyphs.len - 1)) |col| {
                const index = grid.index(col, row);
                if (std.mem.eql(u32, grid.cluster[index..][0..glyphs.len], &glyphs)) {
                    var matched = true;
                    for (grid.fg[index..][0..glyphs.len]) |color| if (color != wanted) {
                        matched = false;
                        break;
                    };
                    painted_type = painted_type or matched;
                }
            };
            try std.testing.expect(painted_type);

            const HoverController = @import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
            try editor.setCursorPosition(method);
            try workbench.commands.execute("editor.action.showHover");
            const hover = editor.getInstantiatedContribution(HoverController).?;
            var hover_found = false;
            const hover_deadline = time_compat.milliTimestamp(std.testing.io) + 10000;
            while (!hover_found and time_compat.milliTimestamp(std.testing.io) < hover_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                for (0..12) |i| if (hover.widget().getAccessibleWidgetContentAtIndex(i)) |content| {
                    hover_found = hover_found or (std.mem.indexOf(u8, content, "fn init") != null and std.mem.indexOf(u8, content, "Position") != null);
                };
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(hover_found and hover.isVisible());
            hover.hideContentHover();

            const Probe = struct {
                completion: ?bool = null,
                symbol: ?bool = null,
                fn completions(context: *anyopaque, _: *anyopaque, result: anyerror!@import("../../../editor/common/languages/completion.zig").CompletionList) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.completion = false;
                    if (result) |list| {
                        defer list.dispose();
                        for (list.items) |item| if (std.mem.eql(u8, item.label, "init")) {
                            self.completion = true;
                            break;
                        };
                    } else |_| {}
                }
                fn symbols(context: *anyopaque, result: []const @import("../../../editor/common/languages.zig").DocumentSymbol) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.symbol = false;
                    for (result) |symbol| if (std.mem.eql(u8, symbol.name, "Range")) {
                        self.symbol = true;
                        break;
                    };
                }
            };
            var probe: Probe = .{};
            const completion_providers = try features.completion_provider.ordered(a, model, false);
            var completion: ?@import("../../../editor/common/languages/completion.zig").CompletionRequest = null;
            for (completion_providers) |provider| if (provider.provide_completion_items_deferred) |request| {
                completion = try request(provider.context, a, model.interface(), Position.init(call.lineNumber, call.column + "Position.ini".len), .{}, .None);
                if (completion != null) break;
            };
            const completion_request = completion orelse return error.RepositoryCompletionMissing;
            defer completion_request.cancel(completion_request.context);
            completion_request.on_complete(completion_request.context, &probe, Probe.completions);
            const symbols = try features.document_symbol_provider.ordered(a, model, false);
            const symbol_provider = symbols[0];
            const symbol_request = (try symbol_provider.request_document_symbols.?(symbol_provider.context, a, model.interface(), .{ .context = &probe, .complete = Probe.symbols })).?;
            defer if (probe.symbol == null) symbol_request.dispose();
            const probe_deadline = time_compat.milliTimestamp(std.testing.io) + 10000;
            while ((probe.completion == null or probe.symbol == null) and time_compat.milliTimestamp(std.testing.io) < probe_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(probe.completion orelse false);
            try std.testing.expect(probe.symbol orelse false);

            try editor.setCursorPosition(method);
            try smart_selection.growSelection(editor, true);
            const selection_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (editor.getContribution(smart_selection.SmartSelectContribution).?.controller.pending != null and time_compat.milliTimestamp(std.testing.io) < selection_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const selections = try editor.getModelSelections();
            defer allocator.free(selections);
            try std.testing.expect(!selections[0].isEmpty());
            try std.testing.expect(folding.FoldingController.get(editor).?.state.?.regionStartingAt(range_declaration.lineNumber) != null);

            try editor.setCursorPosition(Position.init(literal_call.lineNumber, literal_call.column + "Range.init(1,".len));
            try workbench.commands.execute("editor.action.triggerParameterHints");
            const ParameterHintsController = @import("../../../editor/contrib/parameterHints/browser/parameterHints.zig").ParameterHintsController;
            const hints = editor.getInstantiatedContribution(ParameterHintsController).?;
            const InlayController = @import("../../../editor/contrib/inlayHints/browser/inlayHintsController.zig").InlayHintsController;
            const inlay = editor.getInstantiatedContribution(InlayController).?;
            const hints_deadline = time_compat.milliTimestamp(std.testing.io) + 10000;
            var literal_inlay = false;
            while ((hints.model.hints() == null or !literal_inlay) and time_compat.milliTimestamp(std.testing.io) < hints_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                for (inlay.parts) |part| if (part.item.anchor.range.startLineNumber == literal_call.lineNumber) {
                    literal_inlay = true;
                    break;
                };
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const signature = hints.model.hints() orelse return error.RepositorySignatureMissing;
            try std.testing.expect(std.mem.indexOf(u8, signature.signatures[0].label, "startLineNumber") != null);
            try std.testing.expect(literal_inlay);
            try workbench.commands.execute("closeParameterHints");

            // Real workspace symbol search must find the checked-in Range
            // method, not a symbol in the synthetic fixture.
            try workbench.commands.execute("workbench.action.showAllSymbols");
            const picker = workbench.quick_access.controller.pickerRef();
            try picker.setValue("#strictContainsRange");
            const workspace_deadline = time_compat.milliTimestamp(std.testing.io) + 60_000;
            var symbol_found = false;
            while (!symbol_found and time_compat.milliTimestamp(std.testing.io) < workspace_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                for (picker.items.items, 0..) |item, index| if (item == .item and std.mem.eql(u8, item.item.label, "strictContainsRange")) {
                    picker.setActiveIndex(index);
                    symbol_found = true;
                    break;
                };
                time_compat.sleepMillis(std.testing.io, 20);
            }
            try std.testing.expect(symbol_found);
            picker.accept();
            try std.testing.expect(!workbench.quick_access.isOpen());
            const selected_path = try std_uri.fsPath(workbench.activeTab().?.editor.model.uri(), a);
            try std.testing.expectEqualStrings(try std.Io.Dir.cwd().realPathFileAlloc(io, source_path, a), try std.Io.Dir.cwd().realPathFileAlloc(io, selected_path, a));
            const strict_contains = try repositorySourcePosition(model, "pub fn strictContainsRange(");
            try std.testing.expectEqual(strict_contains.lineNumber, editor.modelCursorPosition().lineNumber);

            // Exercise prepareRename against an actual local symbol and
            // cancel the input so no repo source is changed.
            const parameter = try repositorySourcePosition(model, "otherRange: *const Range");
            try editor.setCursorPosition(Position.init(parameter.lineNumber, parameter.column + 1));
            try workbench.commands.execute("editor.action.rename");
            const RenameController = @import("../../../editor/contrib/rename/browser/rename.zig").RenameController;
            const rename = editor.getInstantiatedContribution(RenameController).?;
            const rename_deadline = time_compat.milliTimestamp(std.testing.io) + 10000;
            while (!rename.widget.visible and time_compat.milliTimestamp(std.testing.io) < rename_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(rename.widget.visible);
            try std.testing.expectEqualStrings("otherRange", rename.widget.input.getValue());
            try workbench.commands.execute("cancelRenameInput");
            try std.testing.expect(!rename.widget.visible);

            // Navigate from the real Range implementation into its imported
            // Position definition; this requires real cross-file resolution.
            try editor.setCursorPosition(method);
            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.revealDefinition"));
            try waitNavigation(workbench);
            const opened = workbench.activeTab().?.editor;
            const actual_path = try std_uri.fsPath(opened.model.uri(), a);
            try std.testing.expectEqualStrings(try std.Io.Dir.cwd().realPathFileAlloc(io, definition_path, a), try std.Io.Dir.cwd().realPathFileAlloc(io, actual_path, a));
            const definition = try repositorySourcePosition(opened.model, "pub fn init(line:");
            try std.testing.expectEqual(definition.lineNumber, opened.modelCursorPosition().lineNumber);

            // The reported real-world crash used wake.zig (formerly
            // src/tui/wakeSignal.zig) while ZLS updated semantic tokens and
            // inlay hints. Mount and paint before those requests complete,
            // then keep painting the retained view as callbacks arrive and
            // change wrapping/visible rows.
            const wake_path = try std.fs.path.join(a, &.{ repo, "ui/src/terminal/wake.zig" });
            const original_wake = try std.Io.Dir.cwd().readFileAlloc(io, wake_path, a, .limited(1024 * 1024));
            try workbench.openPath(wake_path);
            const wake_editor = workbench.activeTab().?.editor;
            const wake_model = wake_editor.model;
            wake_editor.setWordWrapOptions(.word_wrap_column, 50, .Same, false);
            try wake_editor.setCursorPosition(Position.init(18, 1));
            try paintRepositoryEditor(workbench);
            const wake_deadline = time_compat.milliTimestamp(std.testing.io) + 15000;
            while (wake_editor.getInstantiatedContribution(InlayController) == null and time_compat.milliTimestamp(io) < wake_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 10);
            }
            const wake_inlay = wake_editor.getInstantiatedContribution(InlayController) orelse return error.RepositoryInlayContributionMissing;
            while ((!wake_model.hasCompleteSemanticTokens() or wake_inlay.active == null) and time_compat.milliTimestamp(std.testing.io) < wake_deadline) {
                if (workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io))) try paintRepositoryEditor(workbench);
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(wake_model.hasCompleteSemanticTokens() and wake_model.hasSomeSemanticTokens());
            try std.testing.expect(wake_inlay.active != null);
            for (0..24) |step| {
                _ = wake_editor.scrollViewLines(if (step % 8 < 4) 3 else -3);
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                try paintRepositoryEditor(workbench);
            }
            workbench.ui_window.box_tree.markFullRebuild();
            try paintRepositoryEditor(workbench);

            // Neither navigation nor the provider requests may write to disk.
            try std.testing.expectEqualStrings(original_source, try std.Io.Dir.cwd().readFileAlloc(io, source_path, a, .limited(1024 * 1024)));
            try std.testing.expectEqualStrings(original_definition, try std.Io.Dir.cwd().readFileAlloc(io, definition_path, a, .limited(1024 * 1024)));
            try std.testing.expectEqualStrings(original_wake, try std.Io.Dir.cwd().readFileAlloc(io, wake_path, a, .limited(1024 * 1024)));
        }

        fn paintRepositoryEditor(workbench: *terminal_window_type) !void {
            const watermark = @import("../../browser/parts/editor/editorGroupWatermark.zig");
            const surface = workbench.ui_window;
            const tab = workbench.activeTab().?;
            try tab.view.refresh();
            try workbench.part.layoutEditorArea(false, watermark.Colors.fromTheme(workbench.theme_controller.theme_palette), workbench.watermarkShortcuts());
            try tab.view.paint();
            try surface.paintFrame();
        }

        fn repositorySourcePosition(model: *TextModel, needle: []const u8) !Position {
            for (1..model.getLineCount() + 1) |line| {
                const content = try model.getLineContent(line);
                defer content.deinit();
                if (std.mem.indexOf(u8, content.items, needle)) |offset| return Position.init(line, offset + 1);
            }
            return error.RepositorySourceAnchorMissing;
        }

        fn zlsTestTempRoot() ![]const u8 {
            if (std.c.getenv("TMPDIR") orelse std.c.getenv("TEMP") orelse std.c.getenv("TMP")) |path| return std.mem.span(path);
            if (@import("builtin").os.tag == .windows) return error.TempDirectoryUnavailable;
            return "/tmp";
        }

        fn verifyRealZig(extension_path: []const u8, zig_path: []const u8, zls_path: []const u8, workspace_activation: bool) !void {
            const io = std.testing.io;
            const allocator = std.testing.allocator;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            try std.Io.Dir.cwd().access(io, zig_path, .{});
            try std.Io.Dir.cwd().access(io, zls_path, .{});
            // ZLS excludes all hidden/zig-cache path components from workspace
            // symbol indexing. std.testing.tmpDir lives under .zig-cache, so
            // use a normal directory in the platform's temporary directory.
            const parent = try std.Io.Dir.openDirAbsolute(io, try zlsTestTempRoot(), .{});
            defer parent.close(io);
            var random: [12]u8 = undefined;
            io.random(&random);
            const name = std.fmt.bytesToHex(random, .lower);
            const directory = try parent.createDirPathOpen(io, &name, .{});
            defer parent.deleteTree(io, &name) catch {};
            defer directory.close(io);
            const root = try directory.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(root);
            const settings = try std.json.Stringify.valueAlloc(allocator, .{
                .@"zig.path" = zig_path,
                .@"zig.zls.path" = zls_path,
                .@"zig.zls.enabled" = "on",
                .@"zig.zls.trace.server" = "verbose",
                .@"editor.semanticHighlighting.enabled" = true,
                .@"workbench.colorTheme" = "LSP Semantic Fixture",
            }, .{});
            defer allocator.free(settings);
            try directory.writeFile(io, .{ .sub_path = "settings.json", .data = settings });
            try directory.writeFile(io, .{ .sub_path = "theme.json", .data = "{\"semanticHighlighting\":true,\"colors\":{\"editor.background\":\"#1e1e1e\",\"editor.foreground\":\"#cccccc\"},\"semanticTokenColors\":{\"*\":{\"foreground\":\"#12ab34\",\"bold\":true}}}" });
            const settings_path = try std.fs.path.join(allocator, &.{ root, "settings.json" });
            defer allocator.free(settings_path);
            try directory.writeFile(io, .{ .sub_path = "sample.zig", .data = "/// Returns the answer.\npub fn answer() u32 { return 42; }\npub fn example() u32 { return answer(); }\npub fn multiline() void {\n    const x = 1;\n    _ = x;\n}\npub fn add(value: u32, other: u32) u32 { return value + other; }\npub fn callAdd() u32 { return add(1, 2); }\npub const Thing = struct { value: u32 };\npub fn makeThing() Thing { return .{ .value = 1 }; }\npub fn useThing() u32 { const t = makeThing(); return t.value; }\n" });
            const document_path = try std.fs.path.join(allocator, &.{ root, "sample.zig" });
            defer allocator.free(document_path);
            var catalog = try @import("../../services/extensions/common/extensionsRegistry.zig").scan(allocator, io, &.{extension_path});
            defer catalog.deinit();
            const window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 30, .{ .initial_user_settings_paths = &.{settings_path} }, null);
            defer window.deinit();
            const workbench = window.workbench;
            workbench.setDeclarativeExtensions(&catalog);
            // This headless window has no terminal restore timer. Language
            // status is registered at AfterRestored and runs on window idle.
            try workbench.lifecycle.setPhase(.Restored);
            if (workspace_activation) {
                try directory.writeFile(io, .{ .sub_path = "build.zig", .data = "const std = @import(\"std\");\npub fn build(b: *std.Build) void { _ = b; }\n" });
                try workbench.setWorkspaceFolders(&.{root});
            } else {
                try workbench.openPath(document_path);
            }
            try workbench.language_extensions.enable();
            try workbench.theme_controller.registerThemeSources(&.{.{ .root = root, .id = "LSP Semantic Fixture", .settings_id = "LSP Semantic Fixture", .label = "LSP Semantic Fixture", .ui_theme = "vs-dark", .path = "theme.json" }});
            workbench.theme_controller.applyThemeSettings();
            var services = workbench.extensionHostServices();
            services.log_level = .trace;
            const extension_host = try Extensions.init(allocator, io, services, &.{.{ .path = extension_path }}, if (workspace_activation) ".cache-ext/data-zig-workspace-test" else ".cache-ext/data-zig-test", "host/dist");
            defer extension_host.deinit();
            try std.testing.expectEqualStrings("ziglang.vscode-zig", extension_host.descriptions[0].identifier);
            if (workspace_activation) {
                // No document is open: activation must come from the pinned
                // host's workspaceContains:build.zig path, not onLanguage.
                const activation_deadline = time_compat.milliTimestamp(std.testing.io) + 30_000;
                while (!extension_host.activated and time_compat.milliTimestamp(std.testing.io) < activation_deadline) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    time_compat.sleepMillis(std.testing.io, 20);
                }
                try std.testing.expect(extension_host.activated);
                try workbench.openPath(document_path);
            }
            const model = workbench.activeTab().?.editor.model;
            try std.testing.expectEqualStrings("zig", model.getLanguageId());
            const features = workbench.language_extensions.features.?;
            const token = @import("../../../base/common/cancellation.zig").CancellationToken.None;
            const deadline = time_compat.milliTimestamp(std.testing.io) + 30_000;
            var hover_received = false;
            var edited_document = false;
            while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                const statuses = try workbench.language_status.getLanguageStatus(allocator, model);
                defer allocator.free(statuses);
                var zig_status = false;
                var zls_status = false;
                for (statuses) |status| {
                    zig_status = zig_status or std.mem.endsWith(u8, status.id, "/zig.status");
                    zls_status = zls_status or std.mem.endsWith(u8, status.id, "/zig.zls.status");
                }
                if (hover_received and zig_status and zls_status) {
                    if (!edited_document) {
                        // A second, changed doc comment must be reflected by
                        // ZLS rather than by a native textual hover fallback.
                        const editor = workbench.activeTab().?.editor;
                        try editor.setCursorPosition(Position.init(1, model.getLineMaxColumn(1)));
                        try editor.insertText(" Updated by the editor.");
                        edited_document = true;
                        hover_received = false;
                    } else {
                        try std.testing.expect(workbench.statusbar.model().findEntry("status.languageStatus") != null);
                        // Invoke the real extension's output command, not a
                        // workbench-only log viewer shortcut.
                        try workbench.commands.execute("zig.zls.openOutput");
                        const output_id = @import("../../services/output/common/output.zig").OUTPUT_VIEW_ID;
                        const output_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
                        while (time_compat.milliTimestamp(std.testing.io) < output_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            if (workbench.output_service.active) |channel| {
                                if (workbench.views_api.isViewVisible(output_id) and
                                    std.mem.endsWith(u8, channel.descriptor.id, ".ZLS language server.log") and
                                    std.mem.indexOf(u8, channel.model.content, "Received response 'initialize") != null) break;
                            }
                            time_compat.sleepMillis(std.testing.io, 20);
                        }
                        try std.testing.expect(workbench.views_api.isViewVisible(output_id));
                        const output_channel = workbench.output_service.active orelse return error.ZlsOutputNotReceived;
                        try std.testing.expect(std.mem.endsWith(u8, output_channel.descriptor.id, ".ZLS language server.log"));
                        try std.testing.expect(std.mem.indexOf(u8, output_channel.model.content, "Received response 'initialize") != null);
                        try workbench.views_api.closeView(output_id);
                        try std.testing.expect(!workbench.views_api.isViewVisible(output_id));
                        if (workspace_activation) {
                            try workbench.commands.execute("workbench.action.showAllSymbols");
                            const picker = workbench.quick_access.controller.pickerRef();
                            try picker.setValue("#answer");
                            const symbols_deadline = time_compat.milliTimestamp(std.testing.io) + 30_000;
                            var found = false;
                            while (time_compat.milliTimestamp(std.testing.io) < symbols_deadline) {
                                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                                for (picker.items.items, 0..) |item, index| {
                                    if (item == .item and std.mem.eql(u8, item.item.label, "answer")) {
                                        picker.setActiveIndex(index);
                                        found = true;
                                        break;
                                    }
                                }
                                if (found) break;
                                time_compat.sleepMillis(std.testing.io, 20);
                            }
                            try std.testing.expect(found);
                            picker.accept();
                            try std.testing.expect(!workbench.quick_access.isOpen());
                            try std.testing.expectEqual(@as(usize, 2), workbench.activeTab().?.editor.modelCursorPosition().lineNumber);
                        }
                        const selection_editor = workbench.activeTab().?.editor;
                        for ([_][]const u8{ "editor.action.revealDefinition", "editor.action.revealDeclaration" }) |command| {
                            try selection_editor.setCursorPosition(Position.init(3, 32));
                            try std.testing.expect(runLspCommand(workbench.extensionHostServices(), command));
                            try waitNavigation(workbench);
                            try std.testing.expectEqual(@as(usize, 2), selection_editor.modelCursorPosition().lineNumber);
                        }
                        const type_line = try model.getLineContent(12);
                        defer type_line.deinit();
                        const type_column = (std.mem.indexOf(u8, type_line.items, "t.value") orelse return error.ZlsTypeFixtureMissing) + 1;
                        try selection_editor.setCursorPosition(Position.init(12, type_column));
                        try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.goToTypeDefinition"));
                        try waitNavigation(workbench);
                        try std.testing.expectEqual(@as(usize, 10), selection_editor.modelCursorPosition().lineNumber);
                        // VS Code's compact reference search excludes the declaration
                        // when there is just one use; start from the declaration.
                        try selection_editor.setCursorPosition(Position.init(2, 9));
                        try std.testing.expect(runLspCommand(workbench.extensionHostServices(), "editor.action.goToReferences"));
                        try waitNavigation(workbench);
                        const ReferencesController = @import("../../../editor/contrib/gotoSymbol/browser/peek/referencesController.zig").ReferencesController;
                        if (selection_editor.getContribution(ReferencesController)) |controller| {
                            if (controller.widget != null) {
                                try workbench.commands.execute("closeReferenceSearch");
                            } else {
                                try std.testing.expectEqual(@as(usize, 3), selection_editor.modelCursorPosition().lineNumber);
                            }
                        } else {
                            try std.testing.expectEqual(@as(usize, 3), selection_editor.modelCursorPosition().lineNumber);
                        }
                        // Query the actual extension providers, not the lexical
                        // fallback or an independently launched ZLS process.
                        const RealProviderProbe = struct {
                            completion_found: ?bool = null,
                            symbol_found: ?bool = null,
                            highlight_count: ?usize = null,
                            fn completions(context: *anyopaque, _: *anyopaque, result: anyerror!@import("../../../editor/common/languages/completion.zig").CompletionList) void {
                                const self: *@This() = @ptrCast(@alignCast(context));
                                self.completion_found = false;
                                if (result) |list| {
                                    defer list.dispose();
                                    for (list.items) |item| if (std.mem.eql(u8, item.label, "answer")) {
                                        self.completion_found = true;
                                        break;
                                    };
                                } else |_| {}
                            }
                            fn symbols(context: *anyopaque, result: []const @import("../../../editor/common/languages.zig").DocumentSymbol) void {
                                const self: *@This() = @ptrCast(@alignCast(context));
                                self.symbol_found = false;
                                for (result) |symbol| if (std.mem.eql(u8, symbol.name, "answer")) {
                                    self.symbol_found = true;
                                    break;
                                };
                            }
                            fn highlights(context: *anyopaque, result: anyerror!?[]const @import("../../../editor/common/languages.zig").DocumentHighlight) void {
                                const self: *@This() = @ptrCast(@alignCast(context));
                                self.highlight_count = if (result) |value| if (value) |items| items.len else 0 else |_| 0;
                            }
                        };
                        var probe_arena = std.heap.ArenaAllocator.init(allocator);
                        defer probe_arena.deinit();
                        const probe_allocator = probe_arena.allocator();
                        var probe: RealProviderProbe = .{};
                        const completion_providers = try features.completion_provider.ordered(probe_allocator, model, false);
                        var completion: ?@import("../../../editor/common/languages/completion.zig").CompletionRequest = null;
                        for (completion_providers) |provider| if (provider.provide_completion_items_deferred) |request| {
                            completion = try request(provider.context, probe_allocator, model.interface(), Position.init(3, 34), .{}, .None);
                            if (completion != null) break;
                        };
                        const completion_request = completion orelse return error.ZlsCompletionProviderMissing;
                        defer completion_request.cancel(completion_request.context);
                        completion_request.on_complete(completion_request.context, &probe, RealProviderProbe.completions);
                        const symbol_providers = try features.document_symbol_provider.ordered(probe_allocator, model, false);
                        const symbol_provider = symbol_providers[0];
                        const symbol_request = (try symbol_provider.request_document_symbols.?(symbol_provider.context, probe_allocator, model.interface(), .{ .context = &probe, .complete = RealProviderProbe.symbols })).?;
                        defer if (probe.symbol_found == null) symbol_request.dispose();
                        const highlight_providers = try features.document_highlight_provider.ordered(probe_allocator, model, false);
                        var highlight_request: ?@import("../../../base/common/lifecycle.zig").IDisposable = null;
                        for (highlight_providers) |provider| if (provider.request_document_highlights) |request| {
                            highlight_request = try request(provider.context, probe_allocator, model.interface(), Position.init(3, 32), .None, .{ .context = &probe, .complete = RealProviderProbe.highlights });
                            if (highlight_request != null) break;
                        };
                        defer if (probe.highlight_count == null) if (highlight_request) |request| request.dispose();
                        const probe_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while ((probe.completion_found == null or probe.symbol_found == null or probe.highlight_count == null) and time_compat.milliTimestamp(std.testing.io) < probe_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try std.testing.expect(probe.completion_found orelse false);
                        try std.testing.expect(probe.symbol_found orelse false);
                        try std.testing.expect((probe.highlight_count orelse 0) >= 2);
                        const RangeSemanticProbe = struct {
                            ready: bool = false,
                            has_tokens: bool = false,
                            fn complete(context: *anyopaque, value: anyerror!?@import("../../../editor/common/languages.zig").SemanticTokensResult) void {
                                const self: *@This() = @ptrCast(@alignCast(context));
                                self.ready = true;
                                if (value) |response| {
                                    if (response) |result| self.has_tokens = result.payload == .full and result.payload.full.len >= 5;
                                } else |_| {}
                            }
                        };
                        var range_semantic: RangeSemanticProbe = .{};
                        const range_providers = try features.document_range_semantic_tokens_provider.ordered(probe_allocator, model, false);
                        try std.testing.expect(range_providers.len > 0);
                        const range_provider = range_providers[0];
                        const range_request = try range_provider.request_document_range_semantic_tokens(range_provider.context, probe_allocator, model.interface(), Range.init(2, 1, 3, model.getLineMaxColumn(3)), .{ .context = &range_semantic, .complete = RangeSemanticProbe.complete });
                        const range_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (!range_semantic.ready and time_compat.milliTimestamp(std.testing.io) < range_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        if (!range_semantic.ready) range_request.dispose();
                        try std.testing.expect(range_semantic.ready and range_semantic.has_tokens);
                        try selection_editor.setCursorPosition(Position.init(3, 32));
                        try smart_selection.growSelection(selection_editor, true);
                        try std.testing.expect(selection_editor.getContribution(smart_selection.SmartSelectContribution).?.controller.pending != null);
                        const selection_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (selection_editor.getContribution(smart_selection.SmartSelectContribution).?.controller.pending != null and time_compat.milliTimestamp(std.testing.io) < selection_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try std.testing.expect(selection_editor.getContribution(smart_selection.SmartSelectContribution).?.controller.pending == null);
                        const selection = try selection_editor.getModelSelections();
                        defer allocator.free(selection);
                        try std.testing.expect(!selection[0].isEmpty());
                        const folding_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (folding.FoldingController.get(selection_editor).?.state.?.regionStartingAt(4) == null and time_compat.milliTimestamp(std.testing.io) < folding_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try std.testing.expect(folding.FoldingController.get(selection_editor).?.state.?.regionStartingAt(4) != null);
                        const ParameterHintsController = @import("../../../editor/contrib/parameterHints/browser/parameterHints.zig").ParameterHintsController;
                        try selection_editor.setCursorPosition(Position.init(9, 35));
                        try workbench.commands.execute("editor.action.triggerParameterHints");
                        const hints = selection_editor.getInstantiatedContribution(ParameterHintsController).?;
                        const hints_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (hints.model.hints() == null and time_compat.milliTimestamp(std.testing.io) < hints_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        const signature_help = hints.model.hints() orelse return error.ZlsSignatureHelpUnavailable;
                        try std.testing.expect(std.mem.indexOf(u8, signature_help.signatures[0].label, "value") != null);
                        try std.testing.expect(selection_editor.parameter_hints_visible);
                        try workbench.commands.execute("closeParameterHints");
                        const InlayHintsController = @import("../../../editor/contrib/inlayHints/browser/inlayHintsController.zig").InlayHintsController;
                        const inlay_controller = selection_editor.getInstantiatedContribution(InlayHintsController).?;
                        const zls_inlay_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (inlay_controller.parts.len == 0 and time_compat.milliTimestamp(std.testing.io) < zls_inlay_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try std.testing.expect(inlay_controller.parts.len > 0);
                        const semantic_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (!model.hasCompleteSemanticTokens() and time_compat.milliTimestamp(std.testing.io) < semantic_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try std.testing.expect(model.hasCompleteSemanticTokens());
                        try std.testing.expect(model.hasSomeSemanticTokens());
                        var semantic_line = try model.tokenization().getLineTokens(8);
                        defer semantic_line.deinit();
                        const registry = @import("../../../editor/common/tokenizationRegistry.zig").TokenizationRegistry;
                        var color_found = false;
                        for (0..semantic_line.getCount()) |i| {
                            const metadata = semantic_line.getMetadata(i);
                            if (registry.instance.getColorForToken(metadata.foreground)) |color| {
                                if (metadata.fontStyle.bold and color.r == 0x12 and color.g == 0xab and color.b == 0x34) color_found = true;
                            }
                        }
                        try std.testing.expect(color_found);
                        const RenameController = @import("../../../editor/contrib/rename/browser/rename.zig").RenameController;
                        try selection_editor.setCursorPosition(Position.init(8, 9));
                        try workbench.commands.execute("editor.action.rename");
                        const rename_controller = selection_editor.getInstantiatedContribution(RenameController).?;
                        const rename_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (!rename_controller.widget.visible and time_compat.milliTimestamp(std.testing.io) < rename_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try std.testing.expect(rename_controller.widget.visible);
                        try std.testing.expectEqualStrings("add", rename_controller.widget.input.getValue());
                        try rename_controller.widget.input.setValue("sumValues");
                        try workbench.commands.execute("acceptRenameInput");
                        const rename_edit_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (rename_controller.state != .idle and time_compat.milliTimestamp(std.testing.io) < rename_edit_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try std.testing.expect(try lineContains(model, 8, "fn sumValues("));
                        try std.testing.expect(try lineContains(model, 9, "return sumValues("));
                        // The real server's formatting response must be applied
                        // before the save lifecycle writes the renamed document.
                        try selection_editor.formatDocument();
                        const format_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while ((try lineContains(model, 2, "return 42")) and time_compat.milliTimestamp(std.testing.io) < format_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try expectLine(model, 2, "pub fn answer() u32 {");
                        try workbench.commands.execute("workbench.action.files.save");
                        const save_deadline = time_compat.milliTimestamp(std.testing.io) + 10000;
                        var saved = false;
                        while (!saved and time_compat.milliTimestamp(std.testing.io) < save_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            const contents = try directory.readFileAlloc(io, "sample.zig", allocator, .limited(64 * 1024));
                            defer allocator.free(contents);
                            saved = std.mem.indexOf(u8, contents, "fn sumValues(") != null and std.mem.indexOf(u8, contents, "return sumValues(") != null and std.mem.indexOf(u8, contents, "    return 42;") != null;
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try std.testing.expect(saved);
                        // A real Zig diagnostic must reach the marker service and
                        // be included in the language client's quick-fix request.
                        const last_line = model.getLineCount();
                        try selection_editor.setCursorPosition(Position.init(last_line, model.getLineMaxColumn(last_line)));
                        try selection_editor.insertText("pub fn invalid() void {\n    const unused = 1;\n}\n");
                        var diagnostic_resource = try @import("../../../platform/markers/common/markers.zig").Resource.fromUri(allocator, model.uri());
                        defer diagnostic_resource.deinit(allocator);
                        const diagnostic_deadline = time_compat.milliTimestamp(std.testing.io) + 10000;
                        var diagnostic_range: ?Range = null;
                        while (diagnostic_range == null and time_compat.milliTimestamp(std.testing.io) < diagnostic_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            const markers = try workbench.marker_service.read(probe_allocator, .{ .resource = diagnostic_resource });
                            for (markers) |marker| if (std.mem.indexOf(u8, marker.message, "unused local constant") != null) {
                                diagnostic_range = Range.init(marker.start_line_number, marker.start_column, marker.end_line_number, marker.end_column);
                                break;
                            };
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        const fix_range = diagnostic_range orelse return error.ZlsDiagnosticMissing;
                        const actions_mod = @import("../../../editor/contrib/codeAction/browser/codeAction.zig");
                        const action_kinds = @import("../../../editor/contrib/codeAction/common/types.zig");
                        const bulk = @import("../../../editor/browser/services/bulkEditService.zig");
                        const RealActionProbe = struct {
                            actions: ?*actions_mod.ManagedCodeActionSet = null,
                            applied: ?bool = null,
                            failure: ?anyerror = null,
                            fn ready(context: *anyopaque, result: anyerror!*actions_mod.ManagedCodeActionSet) void {
                                const self: *@This() = @ptrCast(@alignCast(context));
                                if (result) |value| self.actions = value else |err| self.failure = err;
                            }
                            fn appliedEdit(context: *anyopaque, result: anyerror!bulk.IBulkEditResult) void {
                                const self: *@This() = @ptrCast(@alignCast(context));
                                if (result) |value| self.applied = value.is_applied else |err| self.failure = err;
                            }
                        };
                        var action_probe: RealActionProbe = .{};
                        const action_request = (try actions_mod.getCodeActions(allocator, &features.code_action_provider, model, fix_range, .{ .type = .Invoke, .trigger_action = .QuickFix, .filter = .{ .include = action_kinds.CodeActionKind.QuickFix } }, .None, .{ .context = &action_probe, .complete = RealActionProbe.ready })).?;
                        const action_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (action_probe.actions == null and action_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < action_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        if (action_probe.actions == null and action_probe.failure == null) action_request.dispose();
                        const action_set = action_probe.actions orelse return error.ZlsQuickFixMissing;
                        defer action_set.dispose();
                        var edit: ?@import("../../../editor/common/languages.zig").WorkspaceEdit = null;
                        for (action_set.valid_actions) |item| if (item.action.edit) |value| {
                            edit = value;
                            break;
                        };
                        const apply_request = try workbench.bulk_edit_api.apply(edit orelse return error.ZlsQuickFixEditMissing, .{ .editor = selection_editor }, .{ .context = &action_probe, .complete = RealActionProbe.appliedEdit });
                        const apply_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                        while (action_probe.applied == null and action_probe.failure == null and time_compat.milliTimestamp(std.testing.io) < apply_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        if (action_probe.applied == null and action_probe.failure == null) if (apply_request) |request| request.dispose();
                        try std.testing.expect(action_probe.applied orelse false);
                        try expectLine(model, last_line + 2, "    _ = unused; // autofix");
                        try expectLine(model, last_line + 3, "}");
                        const diagnostic_clear_deadline = time_compat.milliTimestamp(std.testing.io) + 10000;
                        var diagnostic_cleared = false;
                        while (!diagnostic_cleared and time_compat.milliTimestamp(std.testing.io) < diagnostic_clear_deadline) {
                            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                            const markers = try workbench.marker_service.read(probe_allocator, .{ .resource = diagnostic_resource });
                            diagnostic_cleared = true;
                            for (markers) |marker| if (marker.severity == @import("../../../platform/markers/common/markers.zig").MarkerSeverity.Error or std.mem.indexOf(u8, marker.message, "unused local constant") != null) {
                                diagnostic_cleared = false;
                                break;
                            };
                            time_compat.sleepMillis(std.testing.io, 10);
                        }
                        try std.testing.expect(diagnostic_cleared);
                        model.setLanguage("plaintext");
                        try std.testing.expect(workbench.statusbar.model().findEntry("status.languageStatus") == null);
                        return;
                    }
                }
                const providers = try features.hover_provider.ordered(allocator, model, false);
                defer allocator.free(providers);
                for (providers) |provider| {
                    const result = provider.provide_hover(provider.context, model.interface(), Position.init(3, 32), token, null) catch continue;
                    if (result) |hover| for (hover.contents) |contents| {
                        if (std.mem.indexOf(u8, contents.value, if (edited_document) "Updated by the editor." else "Returns the answer.") != null) hover_received = true;
                    };
                }
                time_compat.sleepMillis(std.testing.io, 20);
            }
            return if (hover_received) error.ZigLanguageStatusNotReceived else error.ZlsHoverNotReceived;
        }

        // The deterministic CI suite uses the pinned development bundles.
        // Opt-in release qualification exercises the exact unpacked Open VSX
        // packages as user extensions, without substituting those fixtures.
        fn testLanguageExtension(allocator: Allocator, io: std.Io, name: []const u8) !Extensions.ExtensionPath {
            const optional = std.mem.eql(u8, name, "typescript-language-features") or
                std.mem.eql(u8, name, "html-language-features") or
                std.mem.eql(u8, name, "css-language-features") or std.mem.eql(u8, name, "emmet");
            const gallery_root = if (optional) std.c.getenv("MINECODE_E2E_GALLERY_EXTENSIONS") else null;
            const root = if (gallery_root) |value| std.mem.span(value) else "host/dist/extensions";
            const path = try std.fs.path.join(allocator, &.{ root, name });
            errdefer allocator.free(path);
            const manifest = try std.fs.path.join(allocator, &.{ path, "package.json" });
            defer allocator.free(manifest);
            try std.Io.Dir.cwd().access(io, manifest, .{});
            return .{ .path = path, .is_builtin = gallery_root == null };
        }

        test "Host integration: real TypeScript extension drives the language features" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const extension = try testLanguageExtension(allocator, io, "typescript-language-features");
            defer allocator.free(extension.path);
            if (extension.is_builtin) try std.Io.Dir.cwd().access(io, "host/dist/extensions/node_modules/typescript/lib/tsserver.js", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "sample.ts", .data =
                \\const  value:number = "text";
                \\const other=value.toFixed( );
                \\const é = 1; const x: number = "s";
                \\
            });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_length = try tmp.dir.realPathFile(io, "sample.ts", &path_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_length]}, 100, 30);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.language_extensions.enable();
            var extension_host = try Extensions.init(
                allocator,
                io,
                workbench.extensionHostServices(),
                &.{extension},
                ".cache-ext/data-ts-test",
                "host/dist",
            );
            defer extension_host.deinit();

            const marker_service = &workbench.marker_service;
            const features = workbench.language_extensions.features.?;
            const tab = workbench.activeTab().?;
            const model = tab.editor.model;
            var resource = try markers_mod.Resource.fromUri(allocator, model.uri());
            defer resource.deinit(allocator);
            const token = @import("../../../base/common/cancellation.zig").CancellationToken.None;

            const deadline = time_compat.milliTimestamp(std.testing.io) + 60_000;

            // Diagnostics: the extension's tsserver client publishes semantic errors
            // through its diagnostic collection.
            var found_diagnostic = false;
            var verified_utf16 = false;
            while ((!found_diagnostic or !verified_utf16) and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extension_host.pump();
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const list = marker_service.read(arena.allocator(), .{ .resource = resource }) catch &.{};
                for (list) |marker| {
                    if (std.mem.indexOf(u8, marker.message, "not assignable") == null) continue;
                    found_diagnostic = true;
                    if (marker.start_line_number == 3) {
                        var line = try model.getLineContent(3);
                        defer line.deinit();
                        if (marker.start_column == 21 and marker.end_column == 22 and line.items.len >= 21 and line.items[20] == 'x') {
                            verified_utf16 = true;
                        }
                    }
                }
                if (!found_diagnostic or !verified_utf16) time_compat.sleepMillis(std.testing.io, 20);
            }
            try std.testing.expect(found_diagnostic);
            try std.testing.expect(verified_utf16);

            // Completion: tsserver suggests `toFixed` after `value.`.
            var found_completion = false;
            while (!found_completion and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extension_host.pump();
                const providers = try features.completion_provider.ordered(allocator, model, false);
                defer allocator.free(providers);
                for (providers) |provider| {
                    var arena = std.heap.ArenaAllocator.init(allocator);
                    defer arena.deinit();
                    const list = provider.provide_completion_items(
                        provider.context,
                        arena.allocator(),
                        model.interface(),
                        Position.init(2, 19),
                        .{},
                        token,
                    ) catch continue;
                    defer list.dispose();
                    for (list.items) |item| {
                        if (std.mem.indexOf(u8, item.label, "toFixed") != null) {
                            found_completion = true;
                            break;
                        }
                    }
                    if (found_completion) break;
                }
                if (!found_completion) time_compat.sleepMillis(std.testing.io, 200);
            }
            try std.testing.expect(found_completion);

            // Hover: quick info for `value` carries tsserver's display string.
            var found_hover = false;
            while (!found_hover and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extension_host.pump();
                const providers = try features.hover_provider.ordered(allocator, model, false);
                defer allocator.free(providers);
                for (providers) |provider| {
                    const hover = provider.provide_hover(provider.context, model.interface(), Position.init(2, 14), token, null) catch continue;
                    if (hover) |value| {
                        for (value.contents) |content| {
                            if (std.mem.indexOf(u8, content.value, "number") != null) {
                                found_hover = true;
                                break;
                            }
                        }
                    }
                    if (found_hover) break;
                }
                if (!found_hover) time_compat.sleepMillis(std.testing.io, 200);
            }
            try std.testing.expect(found_hover);

            // Definition: `value` on line 2 resolves to its declaration on line 1.
            const definition_tab = workbench.activeTab().?;
            try definition_tab.editor.setCursorPosition(Position.init(2, 13));
            var found_definition = false;
            while (!found_definition and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extension_host.pump();
                if (try workbench.symbol_navigation.runEditorCommand(&go_to_commands.definition)) {
                    try waitNavigation(workbench);
                    if (workbench.activeTab()) |opened| {
                        const target = opened.editor.modelCursorPosition();
                        if (target.lineNumber == 1 and std.mem.eql(u8, opened.editor.path, definition_tab.editor.path)) {
                            found_definition = true;
                            break;
                        }
                    }
                }
                time_compat.sleepMillis(std.testing.io, 200);
            }
            try std.testing.expect(found_definition);

            try tab.editor.setCursorPosition(Position.init(2, 13));
            try workbench.commands.execute("references-view.findReferences");
            try waitReferences(workbench);
            try std.testing.expect(workbench.quick_access.isOpen());
            const reference_picker = workbench.quick_access.inputService().pickerRef();
            try std.testing.expect(reference_picker.items.items.len >= 3);
            reference_picker.accept();
            try workbench.commands.execute("references-view.pickFromHistory");
            try std.testing.expectEqualStrings("value", reference_picker.items.items[0].item.label);
            reference_picker.accept();
            try waitReferences(workbench);
            try std.testing.expect(reference_picker.items.items.len >= 3);
            workbench.quick_access.inputService().hide();

            // Document symbols: the extension's provider feeds the breadcrumb/outline
            // registries with UTF-16-converted ranges.
            var found_symbol = false;
            while (!found_symbol and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extension_host.pump();
                const providers = try features.document_symbol_provider.ordered(allocator, model, false);
                defer allocator.free(providers);
                for (providers) |provider| {
                    var arena = std.heap.ArenaAllocator.init(allocator);
                    defer arena.deinit();
                    const symbols = provider.provide_document_symbols(
                        provider.context,
                        arena.allocator(),
                        model.interface(),
                        token,
                    ) catch continue;
                    for (symbols) |symbol| {
                        if (std.mem.eql(u8, symbol.name, "value") or std.mem.eql(u8, symbol.name, "other")) {
                            found_symbol = true;
                            break;
                        }
                    }
                    if (found_symbol) break;
                }
                if (!found_symbol) time_compat.sleepMillis(std.testing.io, 200);
            }
            try std.testing.expect(found_symbol);

            // Formatting: the extension's document formatting provider replaces the
            // unformatted text through the regular editor command path.
            var formatted = false;
            while (!formatted and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extension_host.pump();
                tab.editor.formatDocument() catch {};
                const format_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
                while (tab.editor.pending_format != null and time_compat.milliTimestamp(std.testing.io) < format_deadline) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    time_compat.sleepMillis(std.testing.io, 1);
                }
                try std.testing.expect(tab.editor.pending_format == null);
                var text = try model.getValue(.LF, false);
                defer text.deinit();
                formatted = std.mem.indexOf(u8, text.items, "const value: number") != null;
                if (!formatted) time_compat.sleepMillis(std.testing.io, 200);
            }
            try std.testing.expect(formatted);
        }

        test "Host integration: real TypeScript extension reports JavaScript syntax errors" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const extension = try testLanguageExtension(allocator, io, "typescript-language-features");
            defer allocator.free(extension.path);
            if (extension.is_builtin) try std.Io.Dir.cwd().access(io, "host/dist/extensions/node_modules/typescript/lib/tsserver.js", .{});
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "broken.cjs", .data =
                \\function f() {
                \\    return 1;
                \\}
                \\
            });
            var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const path_length = try tmp.dir.realPathFile(io, "broken.cjs", &path_buffer);

            const workbench_window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_length]}, 100, 30);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.language_extensions.enable();
            var extension_host = try Extensions.init(
                allocator,
                io,
                workbench.extensionHostServices(),
                &.{extension},
                ".cache-ext/data-js-test",
                "host/dist",
            );
            defer extension_host.deinit();

            const marker_service = &workbench.marker_service;
            const tab = workbench.activeTab().?;
            const model = tab.editor.model;
            // Let the extension activate and open the mirror before simulating the
            // user edit; the workbench starts the host asynchronously after the first
            // document delta.
            const ready_deadline = time_compat.milliTimestamp(std.testing.io) + 5_000;
            while (time_compat.milliTimestamp(std.testing.io) < ready_deadline) {
                _ = extension_host.pump();
                time_compat.sleepMillis(std.testing.io, 20);
            }
            // Make the file invalid after the extension host has opened it, matching
            // the user path: delete the closing brace and wait for the diagnostics.
            try tab.editor.setCursorPosition(Position.init(3, 2));
            try tab.editor.deleteLeft();
            try std.testing.expect(tab.editor.last_content_changes.items.len > 0);
            var edited_line = try model.getLineContent(3);
            defer edited_line.deinit();
            try std.testing.expectEqualStrings("", edited_line.items);

            var resource = try markers_mod.Resource.fromUri(allocator, model.uri());
            defer resource.deinit(allocator);

            const deadline = time_compat.milliTimestamp(std.testing.io) + 60_000;
            var found_error = false;
            var marker_line: u32 = 0;
            var marker_column: u32 = 0;
            while (!found_error and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = extension_host.pump();
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const list = marker_service.read(arena.allocator(), .{ .resource = resource }) catch &.{};
                for (list) |marker| {
                    if (marker.severity == markers_mod.MarkerSeverity.Error) {
                        found_error = true;
                        marker_line = marker.start_line_number;
                        marker_column = marker.start_column;
                        break;
                    }
                }
                if (!found_error) time_compat.sleepMillis(std.testing.io, 20);
            }
            try std.testing.expect(found_error);

            // The same marker feeds the workbench hover: moving the caret into the
            // diagnostic range and opening the hover (the `gh` path) must show the
            // severity/message rows.
            try tab.ensureControllers();
            try tab.editor.setCursorPosition(Position.init(marker_line, marker_column));
            try std.testing.expect(try workbench.commands.platform.execute("editor.action.showHover"));
            const controllers = tab.controllers orelse return error.TestUnexpectedResult;
            try std.testing.expect(controllers.editor.getInstantiatedContribution(@import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isVisible());
            const content = controllers.editor.getInstantiatedContribution(@import("../../../editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.widget().getWidgetContent() orelse return error.TestUnexpectedResult;
            try std.testing.expect(std.mem.indexOf(u8, content, "Error:") != null);
        }

        test "showDocument applies a line selection" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var editor = try Editor.createFromText(allocator, io, "alpha\nbeta\n", "selection.txt", 40, 8);
            defer {
                editor.deinit();
                allocator.destroy(editor);
            }
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const options = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "{\"selection\":{\"startLineNumber\":2,\"startColumn\":1,\"endLineNumber\":2,\"endColumn\":2}}", .{});
            applyShowDocumentSelection(editor, options);
            try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
            try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().column);
        }

        test "editorScroll, revealLine and cursorMove command arguments" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "test.txt", .data = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight" });
            const path = try tmp.dir.realPathFileAlloc(io, "test.txt", allocator);
            defer allocator.free(path);
            const window = try TestWindow.init(allocator, io, &.{path}, 40, 8);
            defer window.deinit();
            const editor = window.workbench.activeTab().?.editor;
            const host = window.workbench.commands.commandHost();

            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();

            const scroll_args = try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena.allocator(),
                "[{\"to\":\"down\",\"by\":\"line\",\"value\":2}]",
                .{},
            );
            try host.execute(host.context, .{ .id = "editorScroll", .arguments = scroll_args });
            try std.testing.expectEqual(@as(usize, 3), editor.topViewLine());

            const reveal_args = try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena.allocator(),
                "[{\"lineNumber\":0,\"at\":\"top\"}]",
                .{},
            );
            try host.execute(host.context, .{ .id = "revealLine", .arguments = reveal_args });
            try std.testing.expectEqual(@as(usize, 1), editor.topViewLine());

            try editor.setCursorPosition(Position.init(1, 1));
            const move_args = try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena.allocator(),
                "[{\"to\":\"down\",\"by\":\"line\",\"select\":false,\"value\":1}]",
                .{},
            );
            try host.execute(host.context, .{ .id = "cursorMove", .arguments = move_args });
            try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
        }

        test "extension host document mirror keeps UTF-16 deletion ranges valid" {
            const allocator = std.testing.allocator;
            var lines: std.ArrayList([]u8) = .empty;
            try lines.append(allocator, try allocator.dupe(u8, "é}"));
            defer freeDocumentLines(allocator, &lines);

            // `é` is two UTF-8 bytes but one UTF-16 code unit: deleting `}` is byte
            // columns 3..4 and UTF-16 columns 2..3 in the mirrored document.
            try std.testing.expectEqual(@as(usize, 2), utf16ColumnInLines(lines.items, 1, 3));
            try std.testing.expectEqual(@as(usize, 3), utf16ColumnInLines(lines.items, 1, 4));

            var empty: [0]u8 = .{};
            try applyChangeToDocumentLines(allocator, &lines, .{
                .range = Range.init(1, 3, 1, 4),
                .text = empty[0..],
            });
            try std.testing.expectEqual(@as(usize, 1), lines.items.len);
            try std.testing.expectEqualStrings("é", lines.items[0]);
        }

        /// Use one extension per host so an identically labelled native or Emmet
        /// suggestion cannot mask a client/server or activation failure.
        fn checkBuiltinCompletion(comptime name: []const u8, filename: []const u8, source: []const u8, expected: []const u8) !void {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const extension = try testLanguageExtension(allocator, io, name);
            defer allocator.free(extension.path);
            var catalog = try @import("../../services/extensions/common/extensionsRegistry.zig").scan(allocator, io, &.{ "vscode/extensions/configuration-editing", "vscode/extensions/lua" });
            defer catalog.deinit();
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = source });
            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const len = try tmp.dir.realPathFile(io, filename, &buf);
            const workbench_window = try TestWindow.init(allocator, io, &.{buf[0..len]}, 100, 30);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            workbench.setDeclarativeExtensions(&catalog);
            try workbench.language_extensions.enable();
            // The declarative-only Lua extension participates in the same
            // description registry as the executable completion provider.
            var extensions = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{ extension, .{ .path = "vscode/extensions/lua", .is_builtin = true } }, ".cache-ext/test-" ++ name, "host/dist");
            defer extensions.deinit();
            const model = workbench.activeTab().?.editor.model;
            const CompletionList = @import("../../../editor/common/languages/completion.zig").CompletionList;
            const Probe = struct {
                result: ?anyerror!CompletionList = null,

                fn ready(context: *anyopaque, _: *anyopaque, result: anyerror!CompletionList) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.result = result;
                }
            };
            // Follow SuggestModel's deferred path so a cold language server
            // gets the test's deadline across activation and the first reply.
            const deadline = time_compat.milliTimestamp(io) + 15_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                var arena = std.heap.ArenaAllocator.init(allocator);
                defer arena.deinit();
                const a = arena.allocator();
                const providers = try workbench.language_extensions.features.?.completion_provider.ordered(a, model, false);
                for (providers) |provider| {
                    const provide = provider.provide_completion_items_deferred orelse continue;
                    var probe: Probe = .{};
                    const request = (try provide(provider.context, a, model.interface(), Position.init(1, source.len + 1), .{}, .None)) orelse continue;
                    defer request.cancel(request.context);
                    request.on_complete(request.context, &probe, Probe.ready);
                    while (probe.result == null and time_compat.milliTimestamp(io) < deadline) {
                        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
                        time_compat.sleepMillis(io, 10);
                    }
                    const items = try (probe.result orelse return error.BuiltinCompletionTimeout);
                    defer items.dispose();
                    for (items.items) |item| {
                        if (std.mem.indexOf(u8, item.insert_text, expected) != null) return;
                    }
                }
                time_compat.sleepMillis(io, 10);
            }
            return error.MissingBuiltinCompletion;
        }

        test "Host integration: CSS server suggests background-color" {
            try checkBuiltinCompletion("css-language-features", "style.css", "a { background-col", "background-color");
        }

        test "Host integration: HTML server suggests textarea" {
            try checkBuiltinCompletion("html-language-features", "index.html", "<textar", "textarea");
        }

        test "Host integration: Emmet expands a nested abbreviation" {
            try checkBuiltinCompletion("emmet", "index.html", "ul>li", "<li>");
        }

        test "Host integration: settings authoring suggests languages from declarative extensions" {
            try checkBuiltinCompletion("configuration-editing", "settings.json", "{\"files.defaultLanguage\": ", "lua");
        }

        test "Host integration: manifest authoring suggests a language override snippet" {
            try checkBuiltinCompletion("extension-editing", "package.json", "{\"contributes\": {\"configurationDefaults\": ", "language");
        }

        test "Host integration: accept incoming merge conflict in the workbench" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const allocator = std.testing.allocator;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "conflict.txt", .data = "<<<<<<< HEAD\ncurrent\n=======\nincoming\n>>>>>>> branch\n" });
            const path = try tmp.dir.realPathFileAlloc(io, "conflict.txt", allocator);
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 80, 25);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            var host = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{.{ .path = "host/dist/extensions/merge-conflict", .is_builtin = true }}, ".cache-ext/test-merge", "host/dist");
            defer host.deinit();
            const command = "merge-conflict.accept.all-incoming";
            const deadline = time_compat.milliTimestamp(std.testing.io) + 10_000;
            while (!host.commands_actor.?.registrations.contains(command) and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = host.pump();
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const action = workbench.commands.getRegistration(command) orelse return error.MissingMergeCommand;
            try std.testing.expect(action.isInPalette() and workbench.context_keys.contextMatchesRules(action.descriptor.precondition.?));
            try workbench.commands.execute(command);
            while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = host.pump();
                var value = try workbench.activeTab().?.editor.model.getValue(null, false);
                defer value.deinit();
                if (std.mem.eql(u8, value.items, "incoming\n")) return;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            return error.MissingMergeEdit;
        }

        test "Host integration: on-type formatting yields, minimizes edits, and cancels on newer typing" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "on-type.json", .data = "{}" });
            const path = try tmp.dir.realPathFileAlloc(io, "on-type.json", allocator);
            defer allocator.free(path);
            const workbench_window = try TestWindow.init(allocator, io, &.{path}, 100, 30);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.language_extensions.enable();
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}" });
            const settings_path = try tmp.dir.realPathFileAlloc(io, "settings.json", allocator);
            defer allocator.free(settings_path);
            try workbench.setUserSettingsPaths(&.{settings_path});
            try workbench.setUserConfigurationValue("editor.formatOnType", .{ .bool = true });
            const ext = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{.{ .path = "host/test-fixtures/language-features", .is_under_development = true, .explicit_proposed_api = true }}, ".cache-ext/on-type-fixture", "host/dist");
            defer ext.deinit();
            const editor = workbench.activeTab().?.editor;
            const FormatOnType = @import("../../../editor/contrib/format/browser/formatActions.zig").FormatOnType;
            const contribution = editor.getContribution(FormatOnType) orelse return error.MissingFormatContribution;
            const activation_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (contribution.typing_listener == null and time_compat.milliTimestamp(std.testing.io) < activation_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(contribution.typing_listener != null);
            try editor.setCursorPosition(Position.init(1, 2));
            try editor.typeCharacter(";");
            try std.testing.expect(contribution.pending != null);
            try expectLine(editor.model, 1, "{;}");
            const first_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (contribution.pending != null and time_compat.milliTimestamp(std.testing.io) < first_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(contribution.pending == null);
            try expectLine(editor.model, 1, "{!}");
            try editor.undo();
            try expectLine(editor.model, 1, "{;}");

            try editor.setCursorPosition(Position.init(1, 3));
            try editor.typeCharacter(";");
            try std.testing.expect(contribution.pending != null);
            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
            try editor.typeCharacter("x");
            const second_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (contribution.pending != null and time_compat.milliTimestamp(std.testing.io) < second_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(contribution.pending == null);
            try expectLine(editor.model, 1, "{;;x}");
        }

        test "Host integration: transport activates an extension and exchanges a large RPC" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.writeFile(io, .{ .sub_path = "transport.txt", .data = "transport fixture" });
            try tmp.dir.writeFile(io, .{ .sub_path = "background.txt", .data = "background fixture" });
            const path = try tmp.dir.realPathFileAlloc(io, "transport.txt", allocator);
            defer allocator.free(path);
            const data = try tmp.dir.realPathFileAlloc(io, ".", allocator);
            defer allocator.free(data);
            const window = try TestWindow.init(allocator, io, &.{path}, 80, 24);
            defer window.deinit();
            const workbench = window.workbench;
            const ext = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{.{ .path = "host/test-fixtures/transport", .is_under_development = true }}, data, "host/dist");
            defer ext.deinit();
            var arena = std.heap.ArenaAllocator.init(allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const payload = try a.alloc(u8, 192 * 1024);
            for (payload, 0..) |*byte, i| byte.* = @intCast('a' + i % 26);
            const Probe = struct {
                host: *manager.HostManager,
                queue: *@import("../../../base/common/windowDispatch.zig").Queue,
                arena: std.mem.Allocator,
                payload: []const u8,
                done: bool = false,

                fn run(self: *@This()) anyerror!std.json.Value {
                    defer self.done = true;
                    const activation = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService);
                    _ = try self.host.requestAwait(self.queue, self.arena, activation, "$activateByEvent", &.{ .{ .json = .{ .string = "*" } }, .{ .json = .{ .integer = 0 } } }, null, 10_000);
                    const command = ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands);
                    return self.host.requestAwait(self.queue, self.arena, command, "$executeContributedCommand", &.{ .{ .json = .{ .string = "fixture.transportEcho" } }, .{ .json = .{ .string = self.payload } } }, null, 10_000);
                }
            };
            var probe: Probe = .{ .host = ext.host, .queue = &workbench.window_events, .arena = a, .payload = payload };
            var future = try workbench.window_events.io.concurrent(Probe.run, .{&probe});
            const deadline = time_compat.milliTimestamp(std.testing.io) + 20_000;
            while (!probe.done and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            if (!probe.done) {
                _ = future.cancel(workbench.window_events.io) catch {};
                return error.TransportTimeout;
            }
            const result = try future.await(workbench.window_events.io);
            try std.testing.expectEqualStrings(payload, result.object.get("value").?.string);
            try std.testing.expectEqualStrings("background fixture", result.object.get("background").?.string);
            try std.testing.expect(result.object.get("missingRejected").?.bool);
            try std.testing.expect(result.object.get("activeUnchanged").?.bool);
            try std.testing.expect(result.object.get("backgroundHidden").?.bool);
            try std.testing.expect(!result.object.get("missingMirrored").?.bool);
            const document = result.object.get("document").?.string;
            const extension = result.object.get("extension").?.string;
            const text_files = @import("../../services/textfile/common/textFileService.zig");
            try std.testing.expect(text_files.samePath(allocator, io, path, document));
            try std.testing.expect(text_files.samePath(allocator, io, "host/test-fixtures/transport", extension));

            // A real OutputChannel uses the registered file-backed channel,
            // byte offsets, and panel visibility instead of a log-only stub.
            const output_id = @import("../../services/output/common/output.zig").OUTPUT_VIEW_ID;
            const channel_id = "extension-output-minecode.transport-fixture-#1-Transport Output";
            const steps = [_]struct { command: []const u8, content: ?[]const u8, visible: bool }{
                .{ .command = "fixture.outputWrite", .content = "firsté\n", .visible = true },
                .{ .command = "fixture.outputReplace", .content = "replacement\n", .visible = true },
                .{ .command = "fixture.outputClear", .content = "", .visible = true },
                .{ .command = "fixture.outputHide", .content = "", .visible = false },
                .{ .command = "fixture.outputDispose", .content = null, .visible = false },
            };
            for (steps) |step| {
                try ext.host.executeContributedCommand(step.command, &.{});
                const output_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                var matched = false;
                while (time_compat.milliTimestamp(std.testing.io) < output_deadline) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    const channel = workbench.output_service.getChannel(channel_id);
                    const content_matches = if (step.content) |expected| channel != null and std.mem.eql(u8, expected, channel.?.model.content) else channel == null;
                    if (content_matches and workbench.views_api.isViewVisible(output_id) == step.visible) {
                        matched = true;
                        break;
                    }
                    time_compat.sleepMillis(std.testing.io, 10);
                }
                if (!matched) std.debug.print("Output fixture step failed: {s}\n", .{step.command});
                try std.testing.expect(matched);
            }
            // Real RelativePattern outside a workspace must start a native watch.
            try ext.host.executeContributedCommand("fixture.watchStart", &.{});
            const disk = &workbench.disk_resource_provider;
            const watcher_actor = &ext.file_events_actor.?;
            const watch_channel = "extension-output-minecode.transport-fixture-#2-Watcher Events";
            const watch_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (time_compat.milliTimestamp(std.testing.io) < watch_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (watcher_actor.watches.count() == 1 and disk.isWatchReady() and workbench.output_service.getChannel(watch_channel) != null) break;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expectEqual(@as(usize, 1), watcher_actor.watches.count());
            try std.testing.expect(disk.isWatchReady());
            const watcher_steps = [_][]const u8{ "created example.watch", "changed example.watch", "deleted example.watch" };
            for (watcher_steps, 0..) |expected, index| {
                switch (index) {
                    0 => try tmp.dir.writeFile(io, .{ .sub_path = "example.watch", .data = "first" }),
                    1 => try tmp.dir.writeFile(io, .{ .sub_path = "example.watch", .data = "second longer" }),
                    2 => try tmp.dir.deleteFile(io, "example.watch"),
                    else => unreachable,
                }
                const until = time_compat.milliTimestamp(std.testing.io) + 5000;
                var received = false;
                while (time_compat.milliTimestamp(std.testing.io) < until) {
                    _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                    if (workbench.output_service.getChannel(watch_channel)) |channel| {
                        if (std.mem.indexOf(u8, channel.model.content, expected) != null) {
                            received = true;
                            break;
                        }
                    }
                    time_compat.sleepMillis(std.testing.io, 10);
                }
                if (!received) std.debug.print("Watcher fixture missing event: {s}\n", .{expected});
                try std.testing.expect(received);
            }
            try ext.host.executeContributedCommand("fixture.watchStop", &.{});
            const stop_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (time_compat.milliTimestamp(std.testing.io) < stop_deadline and watcher_actor.watches.count() != 0) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expectEqual(@as(usize, 0), watcher_actor.watches.count());
            // withProgress's report, cancellation and completion travel over
            // the real Node actor, not a simulated status message.
            try ext.host.executeContributedCommand("fixture.progressStart", &.{});
            const progress_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            var progress_item: ?*@import("../../common/notifications.zig").NotificationViewItem = null;
            while (time_compat.milliTimestamp(std.testing.io) < progress_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                for (workbench.notification_service.model.notifications.items) |item| {
                    if (item.actions.primary.len > 0 and std.mem.eql(u8, item.actions.primary[0].id(), "progress.cancel") and item.progress().state.worked == 25) {
                        progress_item = item;
                        break;
                    }
                }
                if (progress_item != null) break;
                time_compat.sleepMillis(std.testing.io, 10);
            }
            const item = progress_item orelse return error.ProgressNotificationMissing;
            try std.testing.expectEqual(@as(?i64, 100), item.progress().state.total);
            try item.actions.primary[0].execute(null);
            const cancel_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            var cancelled = false;
            while (time_compat.milliTimestamp(std.testing.io) < cancel_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                if (workbench.output_service.getChannel(watch_channel)) |channel| {
                    if (std.mem.indexOf(u8, channel.model.content, "progress cancelled") != null and ext.progress_actor.?.entries.count() == 0 and workbench.progress_service.tasks.items.len == 0) {
                        cancelled = true;
                        break;
                    }
                }
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(cancelled);
            try ext.host.executeContributedCommand("fixture.windowProgressStart", &.{});
            const status_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (time_compat.milliTimestamp(std.testing.io) < status_deadline and workbench.statusbar.model().findEntry("status.progress") == null) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(workbench.statusbar.model().findEntry("status.progress") != null);
            try ext.host.executeContributedCommand("fixture.windowProgressEnd", &.{});
            const end_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (time_compat.milliTimestamp(std.testing.io) < end_deadline and workbench.statusbar.model().findEntry("status.progress") != null) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 10);
            }
            try std.testing.expect(workbench.statusbar.model().findEntry("status.progress") == null);
        }

        test "Host integration: task activation and provider results resume on the window" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 100, 30);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const ext = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{.{ .path = "host/test-fixtures/task-provider", .is_under_development = true }}, ".cache-ext/task-fixture", "host/dist");
            defer ext.deinit();

            try workbench.commands.execute("workbench.action.tasks.runTask");
            time_compat.sleepMillis(io, 20);
            _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
            const picker = workbench.quick_access.inputService().pickerRef();
            try std.testing.expectEqualStrings("fixture", picker.activeItem().?.id);
            picker.accept();
            try std.testing.expect(ext.task_service.pending != null);
            try std.testing.expect(!workbench.quick_access.isOpen());
            const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (ext.task_service.pending != null and time_compat.milliTimestamp(std.testing.io) < deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(ext.task_service.pending == null);
            try std.testing.expect(workbench.quick_access.isOpen());
            try std.testing.expectEqualStrings("Fixture task", picker.activeItem().?.label);
        }

        test "Host integration: testing controller publishes diffs, profiles and live run results" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            const ext = try Extensions.initWithProposalPolicy(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/testing-api", .is_under_development = true }}, ".cache-ext/testing-api-fixture", "host/dist", .{ .enabled_extensions = &.{"minecode.testing-api-fixture"} });
            defer ext.deinit();
            const Result = struct {
                done: bool = false,
                success: bool = false,
                fn reply(context: *anyopaque, response: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.done = true;
                    self.success = response == .json and response.json == .bool and response.json.bool;
                    if (response == .err) std.log.warn("Testing fixture rejected: {s}: {s}", .{ response.err.name, response.err.message });
                }
            };
            var activation: Result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService), "$activateByEvent", &.{ .{ .json = .{ .string = "*" } }, .{ .json = .{ .integer = 0 } } }, null, .{ .context = &activation, .callback = Result.reply });
            const activation_deadline = time_compat.milliTimestamp(io) + 5000;
            while (!activation.done and time_compat.milliTimestamp(io) < activation_deadline) {
                _ = ext.services.window.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(activation.done);
            var result: Result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.testing.run" } }}, null, .{ .context = &result, .callback = Result.reply });
            const deadline = time_compat.milliTimestamp(io) + 10_000;
            while (!result.done and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            const testing_service = &wb.testing_service;
            if (!result.done or !result.success) std.log.warn("Testing fixture state: {d} controllers, {d} items, {d} profiles, {d} runs", .{ testing_service.controllers.count(), testing_service.collection.items.count(), testing_service.profiles.profiles.items.len, testing_service.results.runs.count() });
            try std.testing.expect(result.done);
            try std.testing.expect(result.success);
            try std.testing.expectEqual(@as(usize, 1), testing_service.controllers.count());
            try std.testing.expectEqual(@as(usize, 4), testing_service.collection.items.count());
            try std.testing.expectEqual(@as(usize, 1), testing_service.profiles.profiles.items.len);
            try std.testing.expectEqual(@as(usize, 1), testing_service.results.runs.count());
            const run = testing_service.results.runs.values()[0];
            try std.testing.expect(run.completed_at != null);
            const states = @import("../../contrib/testing/common/testTypes.zig").TestResultState;
            try std.testing.expectEqual(states.passed, run.items.get("fixture-testing\x00suite\x00pass").?.computed);
            try std.testing.expectEqual(states.failed, run.items.get("fixture-testing\x00suite\x00fail").?.computed);
            try std.testing.expect(std.mem.indexOf(u8, run.tasks.items[0].output.items, "fixture test output") != null);
            try std.testing.expect(std.mem.indexOf(u8, run.tasks.items[0].output.items, &.{ 0, 255, 65 }) != null);
            const testing_view = wb.testing_contribution.view;
            try std.testing.expectEqual(@as(usize, 4), testing_view.tree.count());
            try std.testing.expect(try wb.showActivityById("workbench.view.extension.test"));
            try std.testing.expect(wb.window_views.interface().isViewVisible("workbench.view.testing"));
            const context = ext.services.context_keys;
            try wb.commands.execute("testing.refreshTests");
            try std.testing.expect(testing_service.refreshing_count > 0);
            const refresh_deadline = time_compat.milliTimestamp(io) + 5000;
            while (testing_service.refreshing_count > 0 and time_compat.milliTimestamp(io) < refresh_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expectEqual(@as(usize, 0), testing_service.refreshing_count);
            try std.testing.expectEqualStrings("Fixture suite refreshed 1", testing_service.collection.getItem("fixture-testing\x00suite").?.label);
            try wb.commands.execute("testing.refreshTests");
            const cancel_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < cancel_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const started = context.getValue("fixture.testing.refreshStarted");
                if (started == .number and started.number == 2) break;
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(testing_service.refreshing_count > 0);
            try wb.commands.execute("testing.cancelTestRefresh");
            const canceled_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < canceled_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const canceled = context.getValue("fixture.testing.refreshCanceled");
                if (canceled == .number and canceled.number == 2) break;
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expectEqual(@as(usize, 0), testing_service.refreshing_count);
            try std.testing.expectEqual(@as(f64, 2), context.getValue("fixture.testing.refreshCanceled").number);
            try wb.commands.execute("testing.showMostRecentOutput");
            const results_view = wb.testing_contribution.results_view;
            const content = results_view.content;
            try std.testing.expect(wb.window_views.interface().isViewVisible("workbench.panel.testResults.view"));
            try std.testing.expectEqualStrings("workbench.panel.testResults", wb.geometry().activePanelId());
            try std.testing.expect(std.mem.indexOf(u8, content.text, "fixture test output") != null);
            const history = &content.history;
            const failing = find_failing: {
                for (0..history.tree.count()) |index| {
                    for (history.renderedElements(index)) |item| {
                        if (item.kind == .test_case and std.mem.endsWith(u8, item.test_id, "\x00fail")) break :find_failing item;
                    }
                }
                return error.MissingTestResult;
            };
            const passing = find_passing: {
                for (0..history.tree.count()) |index| {
                    for (history.renderedElements(index)) |item| {
                        if (item.kind == .test_case and std.mem.endsWith(u8, item.test_id, "\x00pass")) break :find_passing item;
                    }
                }
                return error.MissingTestResult;
            };
            var enter = ui.KeyEvent{ .key = .enter };
            history.select(failing);
            try std.testing.expect(try content.handleKey(&enter));
            try std.testing.expect(std.mem.indexOf(u8, content.text, "fixture assertion failed") != null);
            try content.body.mount(wb.layout.main_container.?);
            try content.render(ui.Rect.fromFloats(0, 0, 90, 12));
            try window.ui_window.paintFrame();
            const row = try window.ui_window.grid().rowText(a, 1);
            defer a.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "fixture assertion failed") != null);
            history.select(passing);
            try std.testing.expect(try content.handleKey(&enter));
            try std.testing.expectEqualStrings("passed-only output\n", content.text);
            try wb.commands.execute("testing.reRunFailedFromLastRun");
            const rerun_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < rerun_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (testing_service.results.runs.count() == 2 and testing_service.results.runs.values()[1].completed_at != null) break;
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expectEqual(@as(usize, 2), testing_service.results.runs.count());
            const rerun = testing_service.results.runs.values()[1];
            try std.testing.expect(rerun.completed_at != null);
            try std.testing.expectEqual(states.failed, rerun.items.get("fixture-testing\x00suite\x00fail").?.computed);
            try std.testing.expect(rerun.items.get("fixture-testing\x00suite\x00pass") == null);
            // Cancellation must reach the token passed to the actual Node
            // run handler, not only a tracker-owned TestRun token.
            try ext.host.executeContributedCommand("fixture.testing.addSlow", &.{});
            const slow_id = "fixture-testing\x00suite\x00slow";
            const slow_deadline = time_compat.milliTimestamp(io) + 5000;
            while (testing_service.collection.getItem(slow_id) == null and time_compat.milliTimestamp(io) < slow_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(testing_service.collection.getItem(slow_id) != null);
            try std.testing.expect(try wb.showActivityById("workbench.view.extension.test"));
            try selectGalleryTest(wb, slow_id);
            try testing_view.runAction("testing.runSelected");
            const run_start_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < run_start_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (testing_service.results.stateById(slow_id) == .running) break;
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expectEqual(states.running, testing_service.results.stateById(slow_id));
            try wb.commands.execute("testing.cancelRun");
            const run_cancel_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < run_cancel_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                const canceled = context.getValue("fixture.testing.runHandlerCanceled");
                // The handler reports cancellation via setContext, while the
                // extension host batches test state updates in a separate RPC.
                if (canceled == .boolean and canceled.boolean and testing_service.results.stateById(slow_id) == .skipped) break;
                time_compat.sleepMillis(io, 5);
            }
            const canceled = context.getValue("fixture.testing.runHandlerCanceled");
            try std.testing.expect(canceled == .boolean and canceled.boolean);
            try std.testing.expectEqual(states.skipped, testing_service.results.stateById(slow_id));
        }

        test "Host integration: task API fetches providers and executes a real native process with lifecycle events" {
            if (!build_options.host_integration) return error.SkipZigTest;
            // This integration test drives a real PTY, also covered by the TUI
            // task suite; on GitHub the child stays attached to the test
            // runner's output pipes and keeps the step alive.
            if (std.process.Environ.contains(std.testing.environ, std.testing.allocator, "GITHUB_ACTIONS") catch false) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            const ext = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/task-provider", .is_under_development = true }}, ".cache-ext/task-execution-fixture", "host/dist");
            defer ext.deinit();
            const Result = struct {
                done: bool = false,
                success: bool = false,
                fn reply(context: *anyopaque, response: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.done = true;
                    self.success = response == .json and response.json == .bool and response.json.bool;
                    if (response == .err) std.log.warn("Task fixture rejected: {s}: {s}", .{ response.err.name, response.err.message });
                }
            };
            var activation: Result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService), "$activateByEvent", &.{ .{ .json = .{ .string = "onTaskType:fixture" } }, .{ .json = .{ .integer = 0 } } }, null, .{ .context = &activation, .callback = Result.reply });
            const activation_deadline = time_compat.milliTimestamp(io) + 5000;
            while (!activation.done and time_compat.milliTimestamp(io) < activation_deadline) {
                _ = ext.services.window.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(activation.done);
            var result: Result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.task.execute" } }}, null, .{ .context = &result, .callback = Result.reply });
            const deadline = time_compat.milliTimestamp(io) + 10_000;
            const service = wb.terminal_controller.service.?;
            const pump_terminals = comptime builtin.os.tag != .windows;
            while ((!result.done or (pump_terminals and (ext.task_service.active.count() > 0 or service.instanceCount() > 0))) and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (comptime builtin.os.tag != .windows) {
                    var index: usize = 0;
                    while (index < service.instanceCount()) {
                        const instance = service.instanceAt(index) orelse break;
                        _ = try instance.feedOutput();
                        instance.flushInput();
                        if (instance.waitForExit(0)) {
                            instance.onProcessExit();
                            try wb.terminal_controller.disposeExitedTerminal(instance);
                            // Reusable task terminals can stay mounted after exit.
                            if (service.instanceAt(index) == instance) index += 1;
                            continue;
                        }
                        index += 1;
                    }
                }
                time_compat.sleepMillis(io, 5);
            }
            if (comptime builtin.os.tag == .windows) {
                var cleanup: usize = 0;
                while (cleanup < 200) : (cleanup += 1) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    var index: usize = 0;
                    while (index < service.instanceCount()) {
                        const instance = service.instanceAt(index) orelse break;
                        _ = try instance.feedOutput();
                        if (instance.waitForExit(0)) {
                            instance.onProcessExit();
                            try wb.terminal_controller.disposeExitedTerminal(instance);
                            // Reusable task terminals can stay mounted after exit.
                            if (service.instanceAt(index) == instance) index += 1;
                            continue;
                        }
                        index += 1;
                    }
                    time_compat.sleepMillis(io, 1);
                }
            }
            try std.testing.expect(result.done);
            try std.testing.expect(result.success);
            try std.testing.expectEqual(@as(usize, 0), ext.task_service.active.count());
            // CustomExecution supplies an actual extension-owned PTY; no
            // native shell or simulated process event is substituted.
            result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.task.custom" } }}, null, .{ .context = &result, .callback = Result.reply });
            const custom_deadline = time_compat.milliTimestamp(io) + 5000;
            while ((!result.done or ext.task_service.active.count() > 0 or service.instanceCount() > 0) and time_compat.milliTimestamp(io) < custom_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            if (comptime builtin.os.tag == .windows) {
                var cleanup: usize = 0;
                while (cleanup < 200) : (cleanup += 1) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    var index: usize = 0;
                    while (index < service.instanceCount()) {
                        const instance = service.instanceAt(index) orelse break;
                        _ = try instance.feedOutput();
                        if (instance.waitForExit(0)) {
                            instance.onProcessExit();
                            try wb.terminal_controller.disposeExitedTerminal(instance);
                            // Reusable task terminals can stay mounted after exit.
                            if (service.instanceAt(index) == instance) index += 1;
                            continue;
                        }
                        index += 1;
                    }
                    time_compat.sleepMillis(io, 1);
                }
            }
            try std.testing.expect(result.done);
            try std.testing.expect(result.success);
            try std.testing.expectEqual(@as(usize, 0), ext.task_service.active.count());
            try std.testing.expectEqual(@as(usize, 0), service.instanceCount());
        }

        test "Host integration: terminal API observes native shell output, environment, PID and exit" {
            if (!build_options.host_integration or !@import("../../../platform/terminal/node/pty.zig").is_supported) return error.SkipZigTest;
            if (std.process.Environ.contains(std.testing.environ, std.testing.allocator, "GITHUB_ACTIONS") catch false) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            const ext = try Extensions.initWithProposalPolicy(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/terminal-api", .is_under_development = true }}, ".cache-ext/terminal-api-fixture", "host/dist", .{ .enabled_extensions = &.{"minecode.terminal-api-fixture"} });
            defer ext.deinit();
            const Result = struct {
                done: bool = false,
                success: bool = false,
                fn reply(context: *anyopaque, response: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.done = true;
                    self.success = response == .json and response.json == .bool and response.json.bool;
                    if (response == .err) std.log.warn("Terminal fixture rejected: {s}: {s}", .{ response.err.name, response.err.message });
                }
            };
            var activation: Result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService), "$activateByEvent", &.{ .{ .json = .{ .string = "*" } }, .{ .json = .{ .integer = 0 } } }, null, .{ .context = &activation, .callback = Result.reply });
            const activation_deadline = time_compat.milliTimestamp(io) + 5000;
            while (!activation.done and time_compat.milliTimestamp(io) < activation_deadline) {
                _ = ext.services.window.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(activation.done);
            var result: Result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.terminal.run" } }}, null, .{ .context = &result, .callback = Result.reply });
            const deadline = time_compat.milliTimestamp(io) + 10_000;
            const service = wb.terminal_controller.service.?;
            var saw_panel = false;
            const pump_terminals = comptime builtin.os.tag != .windows;
            while ((!result.done or (pump_terminals and service.instanceCount() > 0)) and time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (wb.terminal_controller.panelActive()) saw_panel = true;
                // The application's descriptor-ready loop drives these same
                // TerminalInstance events; no synthetic process or output.
                if (comptime builtin.os.tag != .windows) {
                    var index: usize = 0;
                    while (index < service.instanceCount()) {
                        const instance = service.instanceAt(index) orelse break;
                        _ = try instance.feedOutput();
                        instance.flushInput();
                        if (instance.waitForExit(0)) {
                            instance.onProcessExit();
                            try wb.terminal_controller.disposeExitedTerminal(instance);
                            // Reusable task terminals can stay mounted after exit.
                            if (service.instanceAt(index) == instance) index += 1;
                            continue;
                        }
                        index += 1;
                    }
                }
                time_compat.sleepMillis(io, 5);
            }
            if (comptime builtin.os.tag == .windows) {
                var cleanup: usize = 0;
                while (cleanup < 200) : (cleanup += 1) {
                    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                    var index: usize = 0;
                    while (index < service.instanceCount()) {
                        const instance = service.instanceAt(index) orelse break;
                        _ = try instance.feedOutput();
                        if (instance.waitForExit(0)) {
                            instance.onProcessExit();
                            try wb.terminal_controller.disposeExitedTerminal(instance);
                            // Reusable task terminals can stay mounted after exit.
                            if (service.instanceAt(index) == instance) index += 1;
                            continue;
                        }
                        index += 1;
                    }
                    time_compat.sleepMillis(io, 1);
                }
            }
            try std.testing.expect(result.done);
            try std.testing.expect(result.success);
            try std.testing.expect(saw_panel);
            try std.testing.expectEqual(@as(usize, 0), service.instanceCount());
            try std.testing.expectEqual(@as(usize, 0), ext.terminal_actor.?.terminals.count());
            result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.terminal.custom" } }}, null, .{ .context = &result, .callback = Result.reply });
            const custom_deadline = time_compat.milliTimestamp(io) + 5000;
            while ((!result.done or ext.task_service.active.count() > 0 or service.instanceCount() > 0) and time_compat.milliTimestamp(io) < custom_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(result.done);
            try std.testing.expect(result.success);
            try std.testing.expectEqual(@as(usize, 0), service.instanceCount());
            try std.testing.expectEqual(@as(usize, 0), ext.terminal_actor.?.terminals.count());
            const profiles = &service.profile_service;
            try std.testing.expectEqual(@as(usize, 1), profiles.profiles.items.len);
            try wb.terminal_controller.action_services.runMenuAction("contributed-profile:minecode.terminal-api-fixture:fixture.profile");
            const profile_deadline = time_compat.milliTimestamp(io) + 5000;
            while (service.instanceCount() == 0 and time_compat.milliTimestamp(io) < profile_deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            const profile_instance = service.active() orelse return error.MissingContributedProfileTerminal;
            try std.testing.expectEqualStrings("Fixture contributed profile", profile_instance.displayTitle());
            try wb.terminal_controller.disposeInstance(profile_instance.id, .extension);
        }

        test "Host integration: terminal collections restore into a replacement Node host" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            const Run = struct {
                done: bool = false,
                success: bool = false,
                fn reply(context: *anyopaque, response: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.done = true;
                    self.success = response == .json and response.json == .bool and response.json.bool;
                }
                fn run(ext: *Extensions, command: []const u8) !void {
                    var activation: @This() = .{};
                    _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService), "$activateByEvent", &.{ .{ .json = .{ .string = "*" } }, .{ .json = .{ .integer = 0 } } }, null, .{ .context = &activation, .callback = reply });
                    try wait(ext, &activation);
                    var result: @This() = .{};
                    _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = command } }}, null, .{ .context = &result, .callback = reply });
                    try wait(ext, &result);
                    try std.testing.expect(result.success);
                }
                fn wait(ext: *Extensions, result: *@This()) !void {
                    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                    while (!result.done and time_compat.milliTimestamp(std.testing.io) < deadline) {
                        _ = ext.services.window.dispatch(time_compat.milliTimestamp(std.testing.io));
                        time_compat.sleepMillis(std.testing.io, 5);
                    }
                    try std.testing.expect(result.done);
                }
            };
            const paths: []const Extensions.ExtensionPath = &.{.{ .path = "host/test-fixtures/terminal-api", .is_under_development = true }};
            const policy: manager.ProposalPolicy = .{ .enabled_extensions = &.{"minecode.terminal-api-fixture"} };
            {
                const ext = try Extensions.initWithProposalPolicy(a, io, wb.extensionHostServices(), paths, ".cache-ext/terminal-restart-fixture", "host/dist", policy);
                defer ext.deinit();
                try Run.run(ext, "fixture.terminal.storeCollection");
                try std.testing.expectEqual(@as(usize, 1), wb.terminal_controller.service.?.environment_collections.collections.count());
            }
            {
                const ext = try Extensions.initWithProposalPolicy(a, io, wb.extensionHostServices(), paths, ".cache-ext/terminal-restart-fixture", "host/dist", policy);
                defer ext.deinit();
                try Run.run(ext, "fixture.terminal.readCollection");
                try std.testing.expectEqual(@as(usize, 0), wb.terminal_controller.service.?.environment_collections.collections.count());
            }
        }

        test "Host integration: contributed custom tree loads lazily and sends selection, command and refresh events" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            const ext = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/tree-view", .is_under_development = true }}, ".cache-ext/tree-view-fixture", "host/dist");
            defer ext.deinit();
            const tree = ext.views_extension_point.?.getTreeView("fixture.tree") orelse return error.MissingTree;
            try std.testing.expect(tree.provider == null);
            try std.testing.expect(try wb.showActivityById("workbench.view.extension.fixture-tree"));
            try std.testing.expect(tree.body_visible);
            const Wait = struct {
                fn children(host: *Extensions, view: @TypeOf(tree), count: usize) !void {
                    const deadline = time_compat.milliTimestamp(std.testing.io) + 8000;
                    while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                        _ = host.services.window.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (view.tree.count() == count and !view.tree.hasPending()) return;
                        time_compat.sleepMillis(std.testing.io, 5);
                    }
                    return error.TreeChildrenTimeout;
                }
            };
            try Wait.children(ext, tree, 2);
            try std.testing.expectEqualStrings("Parent", tree.tree.renderedItem(0).?.data.label);
            try std.testing.expectEqualStrings("Fixture tree message", tree.message);
            tree.tree.setFocus(true);
            tree.tree.setSelectionElement(tree.tree.renderedItem(0));
            const pane = tree.pane();
            var expand = ui.KeyEvent{ .key = .right };
            try std.testing.expect(try pane.handle_key(pane.context, &expand));
            try Wait.children(ext, tree, 3);
            try std.testing.expectEqualStrings("Child", tree.tree.renderedItem(1).?.data.label);
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            wb.preparePresentation();
            try window.ui_window.render(&frame.writer, .{});
            const container = wb.activeSidebarViewContainer() orelse return error.MissingContainer;
            const body = container.bodyRect("fixture.tree") orelse return error.MissingTreeBody;
            // The first two rows are the message and the expanded parent.
            const row = try window.ui_window.grid().rowText(a, body.y.snap() + 2);
            defer a.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "Child") != null);
            var down = ui.KeyEvent{ .key = .down };
            try std.testing.expect(try pane.handle_key(pane.context, &down));
            var accept = ui.KeyEvent{ .key = .enter };
            try std.testing.expect(try pane.handle_key(pane.context, &accept));
            const Result = struct {
                done: bool = false,
                value: [256]u8 = undefined,
                len: usize = 0,
                fn reply(context: *anyopaque, response: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(context));
                    self.done = true;
                    if (response == .err) std.log.warn("Tree fixture RPC rejected: {s}: {s}", .{ response.err.name, response.err.message });
                    if (response == .json and response.json == .string) {
                        self.len = @min(self.value.len, response.json.string.len);
                        @memcpy(self.value[0..self.len], response.json.string[0..self.len]);
                    }
                }
            };
            var result: Result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.tree.events" } }}, null, .{ .context = &result, .callback = Result.reply });
            const deadline = time_compat.milliTimestamp(io) + 5000;
            while (!result.done and time_compat.milliTimestamp(io) < deadline) {
                _ = ext.services.window.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(result.done);
            const events = result.value[0..result.len];
            try std.testing.expect(std.mem.indexOf(u8, events, "expanded:parent") != null);
            try std.testing.expect(std.mem.indexOf(u8, events, "selection:child") != null);
            try std.testing.expect(std.mem.indexOf(u8, events, "open:child") != null);
            // Collapse and refresh the parent's branch so reveal must await
            // a new lazy getChildren reply, rather than just selecting a row.
            tree.tree.setSelectionElement(tree.tree.renderedItem(0));
            var collapse = ui.KeyEvent{ .key = .left };
            try std.testing.expect(try pane.handle_key(pane.context, &collapse));
            try ext.host.executeContributedCommand("fixture.tree.refresh", &.{});
            const refresh_deadline = time_compat.milliTimestamp(io) + 5000;
            while (time_compat.milliTimestamp(io) < refresh_deadline) {
                _ = ext.services.window.dispatch(time_compat.milliTimestamp(io));
                if (tree.tree.renderedItem(1)) |item| if (std.mem.eql(u8, item.data.label, "Leaf 1")) break;
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expectEqualStrings("Leaf 1", tree.tree.renderedItem(1).?.data.label);
            try std.testing.expectEqual(@as(usize, 2), tree.tree.count());
            result = .{};
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = "fixture.tree.reveal" } }}, null, .{ .context = &result, .callback = Result.reply });
            const reveal_deadline = time_compat.milliTimestamp(io) + 5000;
            while (!result.done and time_compat.milliTimestamp(io) < reveal_deadline) {
                _ = ext.services.window.dispatch(time_compat.milliTimestamp(io));
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expect(result.done);
            try std.testing.expectEqualStrings("child", result.value[0..result.len]);
            try std.testing.expectEqualStrings("Child", tree.tree.selectionElement().?.data.label);
            try std.testing.expect(try wb.showActivityById("explorer"));
            try std.testing.expect(!tree.body_visible);
        }

        test "Host integration: contributed panel tree mounts and follows panel visibility" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            try std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{});
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            const ext = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/tree-view", .is_under_development = true }}, ".cache-ext/tree-panel-fixture", "host/dist");
            const container_id = "workbench.view.extension.fixture-tree-panel";
            defer ext.deinit();
            const tree = ext.views_extension_point.?.getTreeView("fixture.panel") orelse return error.MissingTree;
            try std.testing.expect(tree.provider == null and !tree.body_visible);
            try std.testing.expect(!try wb.showActivityById(container_id));
            try wb.commands.execute("fixture.panel.focus");
            try std.testing.expect(tree.body_visible and wb.focus == .panel);
            try std.testing.expectEqualStrings(container_id, wb.geometry().activePanelId());
            const deadline = time_compat.milliTimestamp(io) + 8_000;
            while (time_compat.milliTimestamp(io) < deadline) {
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
                if (tree.tree.count() == 1 and !tree.tree.hasPending()) break;
                time_compat.sleepMillis(io, 5);
            }
            try std.testing.expectEqualStrings("Panel row", tree.tree.renderedItem(0).?.data.label);
            const container = wb.panel_part.getViewPaneContainer(container_id) orelse return error.MissingContainer;
            var frame: std.Io.Writer.Allocating = .init(a);
            defer frame.deinit();
            wb.preparePresentation();
            try window.ui_window.render(&frame.writer, .{});
            const body = container.bodyRect("fixture.panel") orelse return error.MissingTreeBody;
            const row = try window.ui_window.grid().rowText(a, body.y.snap());
            defer a.free(row);
            try std.testing.expect(std.mem.indexOf(u8, row, "Panel row") != null);
            try std.testing.expect(try wb.openPanelContainer(@import("../../contrib/markers/common/markers.zig").Markers.MARKERS_CONTAINER_ID));
            try std.testing.expect(!tree.body_visible);
            try wb.commands.execute("fixture.panel.focus");
            try std.testing.expect(tree.body_visible);
        }

        test "Host integration: quick input accepts, validates, persists and cancels through the Node host" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const a = std.testing.allocator;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const window = try TestWindow.init(a, io, &.{}, 100, 30);
            defer window.deinit();
            const wb = window.workbench;
            const ext = try Extensions.init(a, io, wb.extensionHostServices(), &.{.{ .path = "host/test-fixtures/quick-input", .is_under_development = true }}, ".cache-ext/quick-input-fixture", "host/dist");
            defer ext.deinit();
            const Result = struct {
                done: bool = false,
                value: [512]u8 = undefined,
                len: usize = 0,
                success: bool = false,
                fn reply(ctx: *anyopaque, result: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.done = true;
                    if (result == .json and result.json == .string) {
                        self.len = @min(result.json.string.len, self.value.len);
                        @memcpy(self.value[0..self.len], result.json.string[0..self.len]);
                        self.success = true;
                    } else if (result == .json and result.json == .bool) self.success = result.json.bool;
                }
                fn request(self: *@This(), host: *Extensions, command: []const u8) !void {
                    self.* = .{};
                    _ = try host.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{.{ .json = .{ .string = command } }}, null, .{ .context = self, .callback = reply });
                }
                fn wait(self: *@This(), host: *Extensions, condition: enum { items, validation, done }) !void {
                    const picker = host.services.quick_access.inputService().pickerRef();
                    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                    while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                        _ = host.services.window.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (switch (condition) {
                            .items => picker.isVisible() and picker.rows.items.len > 0,
                            .validation => picker.isVisible() and picker.validation_message.len > 0,
                            .done => self.done,
                        }) return;
                        time_compat.sleepMillis(std.testing.io, 5);
                    }
                    return error.QuickInputTimeout;
                }
            };
            var result: Result = .{};
            const picker = wb.quick_access.inputService().pickerRef();
            _ = try ext.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostExtensionService), "$activateByEvent", &.{ .{ .json = .{ .string = "*" } }, .{ .json = .{ .integer = 0 } } }, null, .{ .context = &result, .callback = Result.reply });
            try result.wait(ext, .done);
            try result.request(ext, "fixture.quickPick");
            try result.wait(ext, .items);
            try std.testing.expectEqualStrings("Fixture picker", picker.title);
            try std.testing.expectEqualStrings("Select entries", picker.placeholder);
            try std.testing.expect(picker.isChecked("0"));
            try picker.setValue("search term");
            try std.testing.expectEqualStrings("Second", picker.activeItem().?.label);
            try picker.toggleActiveChecked();
            picker.accept();
            try result.wait(ext, .done);
            try std.testing.expect(result.success);
            try std.testing.expectEqualStrings("Initial,Second", result.value[0..result.len]);
            try result.request(ext, "fixture.inputBox");
            try result.wait(ext, .validation);
            try std.testing.expectEqualStrings("Enter valid", picker.validation_message);
            picker.accept();
            try picker.setValue("valid");
            picker.accept();
            try result.wait(ext, .done);
            try std.testing.expectEqualStrings("valid", result.value[0..result.len]);
            try result.request(ext, "fixture.persistentPick");
            try result.wait(ext, .items);
            picker.triggerButton(null, picker.buttons[0]);
            try picker.setValue("Beta");
            const active = picker.activeItem().?;
            picker.triggerButton(active.id, active.buttons[0]);
            picker.accept();
            try result.wait(ext, .done);
            const events = result.value[0..result.len];
            try std.testing.expect(std.mem.indexOf(u8, events, "button:Back") != null);
            try std.testing.expect(std.mem.indexOf(u8, events, "itemButton:Beta") != null);
            try std.testing.expect(std.mem.indexOf(u8, events, "value:Beta") != null);
            try std.testing.expect(std.mem.indexOf(u8, events, "active:Beta") != null);
            try std.testing.expect(std.mem.indexOf(u8, events, "selection:Beta|accept|hide") != null);
            try result.request(ext, "fixture.cancelPick");
            try result.wait(ext, .done);
            try std.testing.expect(result.success);
            try std.testing.expect(!picker.isVisible());
        }

        test "Host integration: account sessions need a grant for the requesting extension and scopes" {
            if (!build_options.host_integration) return error.SkipZigTest;
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            std.Io.Dir.cwd().access(io, "host/dist/extensionHost.mjs", .{}) catch return error.SkipZigTest;
            const workbench_window = try TestWindow.init(allocator, io, &.{}, 100, 30);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            const ext = try Extensions.init(allocator, io, workbench.extensionHostServices(), &.{.{ .path = "host/test-fixtures/authentication", .is_under_development = true }}, ".cache-ext/auth-fixture", "host/dist");
            defer ext.deinit();
            var tmp = std.heap.ArenaAllocator.init(allocator);
            defer tmp.deinit();
            const a = tmp.allocator();
            try ext.accounts.activate(a, "fixture");
            const Result = struct {
                success: ?bool = null,
                fn receive(ctx: *anyopaque, reply: rpc.Reply) void {
                    const self: *@This() = @ptrCast(@alignCast(ctx));
                    self.success = reply == .json and reply.json == .bool and reply.json.bool;
                }
                fn request(self: *@This(), host: *Extensions, interactive: bool, scope: []const u8) !void {
                    self.success = null;
                    _ = try host.host.call(ext_host_proxy.identifierFromEnum(protocol.ExtHostContext.ExtHostCommands), "$executeContributedCommand", &.{
                        .{ .json = .{ .string = "fixture.account" } }, .{ .json = .{ .bool = interactive } }, .{ .json = .{ .string = scope } },
                    }, null, .{ .context = self, .callback = receive });
                }
                fn wait(self: *@This(), host: *Extensions, picker: bool) !void {
                    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
                    while (time_compat.milliTimestamp(std.testing.io) < deadline) {
                        _ = host.services.window.dispatch(time_compat.milliTimestamp(std.testing.io));
                        if (if (picker) host.services.quick_access.isOpen() else self.success != null) return;
                        time_compat.sleepMillis(std.testing.io, 10);
                    }
                    return error.Timeout;
                }
            };
            var result: Result = .{};
            try result.request(ext, false, "read");
            try result.wait(ext, false);
            try std.testing.expect(!result.success.?);
            try result.request(ext, true, "read");
            try result.wait(ext, true);
            const picker = workbench.quick_access.inputService().pickerRef();
            try std.testing.expectEqualStrings("Cancel", picker.activeItem().?.label);
            picker.accept();
            try result.wait(ext, false);
            try std.testing.expect(!result.success.?);
            try result.request(ext, true, "read");
            try result.wait(ext, true);
            picker.setActiveIndex(1);
            picker.accept();
            try result.wait(ext, false);
            try std.testing.expect(result.success.?);
            try result.request(ext, false, "read");
            try result.wait(ext, false);
            try std.testing.expect(result.success.?);
            try result.request(ext, false, "write");
            try result.wait(ext, false);
            try std.testing.expect(!result.success.?);
            const accounts = try ext.accounts.accounts(a, "fixture");
            try std.testing.expectEqual(@as(usize, 1), accounts.array.items.len);
            try std.testing.expect(accounts.array.items[0].object.get("accessToken") == null);
            try workbench.commands.execute("workbench.action.accounts.manage");
            picker.accept();
            const manage_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (ext.accounts.action.pending != null and time_compat.milliTimestamp(std.testing.io) < manage_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(ext.accounts.action.pending == null);
            try std.testing.expectEqualStrings("Fixture user", picker.activeItem().?.label);
            picker.accept();
            picker.setActiveIndex(1);
            picker.accept();
            const signout_deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
            while (ext.accounts.action.pending != null and time_compat.milliTimestamp(std.testing.io) < signout_deadline) {
                _ = workbench.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                time_compat.sleepMillis(std.testing.io, 1);
            }
            try std.testing.expect(ext.accounts.action.pending == null);
            try std.testing.expectEqual(@as(usize, 0), (try ext.accounts.accounts(a, "fixture")).array.items.len);
            try result.request(ext, false, "read");
            try result.wait(ext, false);
            try std.testing.expect(!result.success.?);
        }
    };
}
