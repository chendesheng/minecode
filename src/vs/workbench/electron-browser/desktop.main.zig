// Desktop window lifecycle, session persistence, backup recovery, and reload
// state helpers (counterpart of `src/vs/workbench/electron-browser/desktop.main.ts`).
//
// The terminal document is ready synchronously. The native host drives the
// readiness loop and NativeWindow observes shutdown and editor wait files.
// Launch setup and the desktop service graph are assembled here.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const log_module = @import("../../platform/log/common/log.zig");
const storage_mod = @import("../../platform/storage/common/storage.zig");
const WorkspaceFolder = @import("../../platform/workspace/common/workspace.zig").WorkspaceFolder;
const Layout = @import("../browser/layout.zig").Layout;
const session = @import("../browser/parts/editor/editorSession.zig");
const EditorFactoryRegistry = @import("../common/editor/editorFactory.zig").EditorFactoryRegistry;
const text_resource_input = @import("../common/editor/textResourceEditorInput.zig");
const FileEditorInput = @import("../contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const editor_service = @import("../services/editor/common/editorService.zig");
const SerializedEditorPart = @import("../services/editor/common/editorGroupsService.zig").SerializedEditorPart;
const lifecycle = @import("../services/lifecycle/common/lifecycle.zig");
const text_model = @import("../services/textfile/common/textFileEditorModel.zig");
const copy_editors = @import("../services/workingCopy/common/workingCopyEditorService.zig");
const WorkingCopyBackupService = @import("../services/workingCopy/common/workingCopyBackupService.zig").WorkingCopyBackupService;
const WorkingCopyService = @import("../services/workingCopy/common/workingCopyService.zig").WorkingCopyService;
const WorkspaceContextService = @import("../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService;

const portable_workbench = @import("../browser/workbench.zig");

/// The desktop window composition constructs the portable Workbench and owns
/// the composition edge to its startup/layout implementation.
pub const PortableWorkbench = portable_workbench.Workbench;
pub const IWorkbenchOptions = portable_workbench.IWorkbenchOptions;

pub const reload_status: u8 = 254;

const EditorViewFactory = @import("../browser/parts/editor/editorPane.zig").EditorViewFactory;
const ServiceCollection = @import("../../platform/instantiation/common/serviceCollection.zig").ServiceCollection;

/// The terminal document is ready synchronously. Launch, session restore,
/// reload and injected editor factories all enter through this sequence.
pub const DesktopMain = struct {
    io: Io,
    surface: *ui.Window,
    services: ServiceCollection,

    pub fn init(allocator: Allocator, io: Io, surface: *ui.Window) !DesktopMain {
        return .{ .io = io, .surface = surface, .services = try desktop_main.createServices(allocator) };
    }

    pub fn deinit(self: *DesktopMain) void {
        self.services.deinit();
    }

    /// Construction transfers the desktop service collection to the
    /// workbench. Callers can supply instances before the transfer, and
    /// register listeners and factories before startup.
    pub fn createWorkbench(self: *DesktopMain, factory: EditorViewFactory, previous: ?Workbench.PreviousState, options: IWorkbenchOptions) !*Workbench {
        const storage = try self.createStorageService(options);
        errdefer storage.deinit();
        _ = try self.services.set(storage_mod.storage_service_id, &storage.api);
        errdefer _ = self.services.remove(storage_mod.storage_service_id);
        const parent = self.surface.document().root orelse return error.MissingWorkbenchParent;
        const allocator = self.services.allocator;
        const window = try allocator.create(Workbench);
        errdefer allocator.destroy(window);
        // As in DesktopMain.initServices, publish both workspace services
        // before building the workbench. The window adopts them on success.
        try self.createWorkspaceService(window, options);
        errdefer {
            _ = self.services.remove(@import("../../platform/configuration/common/configurationRegistry.zig").configuration_registry_id);
            _ = self.services.remove(@import("../../platform/configuration/common/configuration.zig").configuration_service_id);
            _ = self.services.remove(@import("../services/workspaces/common/workspaceContextService.zig").workspace_context_service_id);
            window.configuration.?.deinit();
            window.workspace.deinit();
        }
        const has_previous_state = if (previous) |state| state.data != null else false;
        window.core = PortableWorkbench.init(allocator, parent, options, has_previous_state);
        errdefer window.core.deinit();
        window.layout = &window.core.layout;
        window.instantiation = &window.core.instantiation;
        try window.initInPlace(allocator, self.io, factory, self.surface, &self.services, storage, options, previous);
        window.core.idle_queue = &window.window_events;
        return window;
    }

    /// DesktopMain.createStorageService initializes storage before Workbench
    /// construction. The terminal opens each SQLite scope directly. A failed
    /// scope retains its in-memory store and reports the initialization error.
    fn createStorageService(self: *DesktopMain, options: IWorkbenchOptions) !*storage_mod.StorageService {
        const storage = try storage_mod.StorageService.init(self.services.allocator);
        storage.channel_factory = @import("../../platform/storage/electron-main/storageIpc.zig").StorageDatabaseChannel.create;
        if (options.application_storage_path) |path| storage.attachApplicationStorage(self.io, path) catch |err| std.log.scoped(.storage).warn("Application storage unavailable: {s}", .{@errorName(err)});
        if (options.shared_storage_path) |path| storage.attachApplicationSharedStorage(self.io, path) catch |err| std.log.scoped(.storage).warn("Shared storage unavailable: {s}", .{@errorName(err)});
        if (options.profile_storage_path) |path| storage.attachProfileStorage(self.io, path) catch |err| std.log.scoped(.storage).warn("Profile storage unavailable: {s}", .{@errorName(err)});
        if (options.workspace_storage_path) |path| storage.attachWorkspaceStorage(self.io, path) catch |err| std.log.scoped(.storage).warn("Workspace storage unavailable: {s}", .{@errorName(err)});
        storage.initialize();
        @import("../../platform/telemetry/node/telemetryUtils.zig").updateApplicationTelemetryState(self.io, storage.interface());
        return storage;
    }

    pub fn open(factory: EditorViewFactory, allocator: Allocator, io: Io, surface: *ui.Window, paths: []const []const u8, previous: ?Workbench.PreviousState, options: IWorkbenchOptions) !*Workbench {
        var desktop = try DesktopMain.init(allocator, io, surface);
        defer desktop.deinit();
        const workbench = try desktop.createWorkbench(factory, previous, options);
        errdefer workbench.deinit();
        _ = try startup(workbench);
        for (paths) |path| try workbench.openPath(path);
        return workbench;
    }

    fn createWorkspaceService(self: *DesktopMain, window: *Workbench, options: IWorkbenchOptions) !void {
        const allocator = self.services.allocator;
        window.workspace = if (options.initial_workspace_folders.len > 0)
            try WorkspaceContextService.initWithFolders(allocator, "workspace", options.initial_workspace_folders)
        else
            try WorkspaceContextService.initEmpty(allocator, "workspace");
        errdefer window.workspace.deinit();
        for (options.initial_workspace_names, 0..) |name, index| {
            if (index >= window.workspace.workspace.folders.items.len) break;
            const folder = &window.workspace.workspace.folders.items[index];
            const replacement = try allocator.dupe(u8, name);
            allocator.free(folder.name);
            folder.name = replacement;
        }
        try window.workspace.setConfiguration(options.initial_workspace_configuration);
        const extension_point = @import("../api/common/configurationExtensionPoint.zig");
        const ConfigurationService = @import("../services/configuration/browser/configurationService.zig").ConfigurationService;
        const configuration = try ConfigurationService.init(allocator, self.io, window.workspace, .{
            .user_settings_paths = options.initial_user_settings_paths,
            .register_configuration = if (options.embedded_desktop) desktop_main.registerAppConfigurations else desktop_main.registerConfigurations,
            .defaults_json = @import("../workbench.common.main.zig").configuration_defaults,
            .extra_register_context = if (options.initial_declarative) |catalog| catalog else null,
            .extra_register = if (options.initial_declarative != null) extension_point.registerInitialDefaults else null,
        });
        errdefer configuration.deinit();
        window.configuration = configuration;
        window.configuration_api = configuration.interface();
        const workspace_id = @import("../services/workspaces/common/workspaceContextService.zig").workspace_context_service_id;
        const configuration_id = @import("../../platform/configuration/common/configuration.zig").configuration_service_id;
        _ = try self.services.set(workspace_id, window.workspace);
        errdefer _ = self.services.remove(workspace_id);
        _ = try self.services.set(configuration_id, &window.configuration_api);
        errdefer _ = self.services.remove(configuration_id);
        _ = try self.services.set(@import("../../platform/configuration/common/configurationRegistry.zig").configuration_registry_id, configuration.registry);
    }

    fn initServices(window: *Workbench) !void {
        const configuration = window.configuration.?;
        window.configuration_point_handlers = try @import("../api/common/configurationExtensionPoint.zig").registerExtensionPoints(&window.extension_points, configuration.registry);
        try window.registerNativeServices(configuration.registry);
        const factories = if (window.previous_state) |previous| previous.registry else &window.core.editor_factory_registry;
        _ = try window.services.set(portable_workbench.editor_factories_id, factories);
        _ = try window.services.set(portable_workbench.contributions_id, &window.contributions);
        _ = try window.services.set(@import("../browser/commands.zig").commands_id, &window.commands);
        try window.registerActions();
        try @import("../workbench.common.main.zig").registerMenus(&window.commands.menus);
        if (window.core.startup_window.?.options.watch_user_files) {
            configuration.watchSettings(window.file_service_api, window.async_io) catch {};
        }
        try window.part.bindPartOptions(window.configuration_api);
        try window.activity_bar_part.bindConfiguration(window.configuration_api, window.workspace);
        try window.panel_part.bindConfiguration(window.configuration_api, window.workspace);
        try window.sidebar_part.bindConfiguration(window.configuration_api, window.workspace);
        // The grid reads the configured part constraints on changes.
        try window.layout.bindConfiguration(window.configuration_api, window.workspace);
        try window.global_activity_status.bindConfiguration(window.configuration_api, window.workspace);
    }

    pub fn startup(window: *Workbench) !*@import("../../platform/instantiation/common/instantiationService.zig").InstantiationService {
        if (window.core.startup_window == null) return error.WorkbenchAlreadyStarted;
        try initServices(window);
        window.previous_state = null;
        try window.registerNativeListeners();
        const instantiation = try window.core.startup(&window.services);
        try instantiation.invokeFunction(@import("../../../extensions/git/src/commands.zig").CommandContribution.bindServices, .{&window.workspace_extensions.git.commands});
        window.native_window = try instantiation.createInstance(native_window.NativeWindow, native_window.NativeWindow.descriptor);
        try instantiation.invokeFunction(desktop_main.LanguageExtensions.start, .{
            &window.language_extensions,
            desktop_main.LanguageExtensions.Options{
                .io = window.io,
                .worker_io = window.worker_io,
            },
        });
        return instantiation;
    }
};

pub fn SessionOnShutdown(comptime EditorPartType: type) type {
    return struct {
        allocator: Allocator,
        io: Io,
        part: *EditorPartType,
        registry: *EditorFactoryRegistry,
        path: []const u8,
        log: ?log_module.ILogger = null,
        report_err: ?*const fn (log: ?log_module.ILogger, text: []const u8) void = null,

        pub fn save(_: lifecycle.WillShutdownEvent, self: *@This()) !void {
            try self.persist();
        }

        pub fn onWillSaveState(_: storage_mod.IWillSaveStateEvent, self: *@This()) !void {
            try self.persist();
        }

        pub fn persist(self: *@This()) !void {
            var data = self.part.createState(self.allocator, self.registry) catch |err| {
                self.reportFailure("session serialize failed: {s}", .{@errorName(err)});
                return;
            };
            defer data.deinit(self.allocator);
            if (std.fs.path.dirname(self.path)) |directory| {
                try std.Io.Dir.cwd().createDirPath(self.io, directory);
            }
            session.savePart(self.allocator, self.io, self.path, &data) catch |err| {
                self.reportFailure("session save failed: {s}", .{@errorName(err)});
            };
        }

        fn reportFailure(self: *const @This(), comptime fmt: []const u8, args: anytype) void {
            var buffer: [1024]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
            if (self.report_err) |callback| {
                callback(self.log, text);
            } else if (self.log) |logger_value| {
                logger_value.err(.{ .string = text }, &.{}) catch {};
            }
        }
    };
}

pub const ReloadState = struct {
    arena: ?std.heap.ArenaAllocator = null,
    part: ?SerializedEditorPart = null,
    folders: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    configuration: ?[]const u8 = null,
    backup_root: ?[]const u8 = null,
    layout: ?Layout.WorkspaceState = null,
    layout_profile: ?Layout.ProfileState = null,

    pub fn deinit(self: *ReloadState, allocator: Allocator) void {
        if (self.part) |*part| part.deinit(allocator);
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    pub fn capture(
        self: *ReloadState,
        allocator: Allocator,
        workspace_service: *WorkspaceContextService,
        backups: ?*WorkingCopyBackupService,
        layout_state: *const Layout,
        part: anytype,
        registry: *EditorFactoryRegistry,
    ) !void {
        var next: ReloadState = .{ .arena = .init(allocator) };
        errdefer next.deinit(allocator);
        const a = next.arena.?.allocator();
        const workspace = workspace_service.getWorkspace();
        const folders = try a.alloc([]const u8, workspace.folders.items.len);
        const names = try a.alloc([]const u8, folders.len);
        for (workspace.folders.items, 0..) |folder, i| {
            folders[i] = try a.dupe(u8, folder.resource);
            names[i] = try a.dupe(u8, folder.name);
        }
        next.folders = folders;
        next.names = names;
        next.configuration = if (workspace.configuration) |path| try a.dupe(u8, path) else null;
        if (backups) |service| {
            if (service.disk) |disk| next.backup_root = try a.dupe(u8, disk.root);
        }
        var layout = layout_state.workspaceState();
        if (layout.@"workbench.panelpart.activepanelid") |value| layout.@"workbench.panelpart.activepanelid" = try a.dupe(u8, value);
        if (layout.@"workbench.sidebar.activeviewletid") |value| layout.@"workbench.sidebar.activeviewletid" = try a.dupe(u8, value);
        next.layout = layout;
        next.layout_profile = layout_state.profileState();
        next.part = try part.createState(allocator, registry);
        self.deinit(allocator);
        self.* = next;
    }
};

pub fn finishWindow(
    shutdown_reason: ?lifecycle.ShutdownReason,
    workspace_service: *WorkspaceContextService,
    backups: ?*WorkingCopyBackupService,
    layout_state: *const Layout,
    part: anytype,
    registry: *EditorFactoryRegistry,
    state: *ReloadState,
    allocator: Allocator,
) !u8 {
    if (shutdown_reason != .reload) return 0;
    try state.capture(allocator, workspace_service, backups, layout_state, part, registry);
    return reload_status;
}

pub fn recoverWorkingCopies(
    allocator: Allocator,
    backups: *WorkingCopyBackupService,
    working_copy_service: *WorkingCopyService,
    editor_api: editor_service.IEditorService,
    registry: *EditorFactoryRegistry,
) !void {
    var service = copy_editors.WorkingCopyEditorService.init(allocator);
    defer service.deinit();
    var file = copy_editors.SerializerHandler{
        .registry = registry,
        .working_copy_type = text_model.TYPE_ID,
        .editor_type = FileEditorInput.TYPE_ID,
        .scheme = "file",
    };
    var untitled = copy_editors.SerializerHandler{
        .registry = registry,
        .working_copy_type = text_model.UNTITLED_BACKUP_TYPE,
        .editor_type = text_resource_input.TextResourceEditorInput.ID,
        .scheme = "untitled",
    };
    const file_handler = file.interface();
    const untitled_handler = untitled.interface();
    try service.registerHandler(&file_handler);
    try service.registerHandler(&untitled_handler);
    try service.restoreBackups(backups, working_copy_service, editor_api);
}

/// `User/workspaceStorage/<id>/state.vscdb` for the opened folder, or the
/// session file for an empty window, matching the layout/view storage identity.
pub fn workspaceStoragePath(
    allocator: Allocator,
    io: Io,
    profile: []const u8,
    folders: []const []const u8,
    session_path: ?[]const u8,
) !?[]u8 {
    var workspace_folders: std.ArrayList(WorkspaceFolder) = .empty;
    defer {
        for (workspace_folders.items) |*folder| folder.deinit(allocator);
        workspace_folders.deinit(allocator);
    }
    for (folders, 0..) |path, index| try workspace_folders.append(allocator, try WorkspaceFolder.create(allocator, path, "", index));
    return storage_mod.workspaceStatePath(allocator, io, profile, workspace_folders.items, session_path, "state.vscdb");
}

// Terminal renderer bootstrap for DesktopMain.open.
const stdin = @import("../../platform/environment/node/stdin.zig");
const pager = @import("../contrib/files/browser/pager.zig");
const word_character_classifier = @import("../../editor/common/core/wordCharacterClassifier.zig");
const ui = @import("ui");
const tui = ui.tty;
const vscode_profile = @import("../../platform/environment/node/userDataPath.zig");
const terminal_workbench = @import("./terminalHost.zig");
const gui_host_mod = @import("./guiHost.zig");
const TerminalHostLoop = terminal_workbench.TerminalHostLoop;
const Workbench = terminal_workbench.TerminalWorkbench;
const WindowSessionOnShutdown = SessionOnShutdown(std.meta.Child(@FieldType(Workbench, "part")));
const extensions_registry = @import("../services/extensions/common/extensionsRegistry.zig");
const ExtensionStateStorage = @import("../services/storage/browser/extensionStateStorage.zig").ExtensionStateStorage;
const ExtensionEnablementService = @import("../services/extensionManagement/browser/extensionEnablementService.zig").ExtensionEnablementService;
const ExtensionsWorkbenchService = @import("../contrib/extensions/browser/extensionsWorkbenchService.zig").ExtensionsWorkbenchService;
const desktop_main = @import("../workbench.desktop.main.zig");
const FileEditorSerializer = @import("../contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer;
const ImagePreviewEditorInput = @import("../contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInput;
const ImagePreviewEditorInputSerializer = @import("../contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInputSerializer;
const factory_registry = @import("../common/editor/editorFactory.zig");
const native_window = @import("./window.zig");
const MergeEditor = @import("../contrib/mergeEditor/browser/view/mergeEditor.zig").MergeEditor;

const process_log = @import("../../platform/log/common/processLog.zig");
const report = process_log.report;
const reportText = process_log.reportText;
const infoLog = process_log.infoLog;

/// Mirrors the previous `std.debug.print` error reporting, now also written to
/// the main log file. While the alternate screen is active the message goes to
/// the log only: a direct stderr write would paint over the cell grid.
pub fn startWorkbench(allocator: std.mem.Allocator, io: std.Io, surface: *ui.Window, paths: []const []const u8, previous: ?Workbench.PreviousState) !*Workbench {
    return startWorkbenchWithOptions(allocator, io, surface, paths, previous, .{});
}

pub fn startWorkbenchWithOptions(allocator: std.mem.Allocator, io: std.Io, surface: *ui.Window, paths: []const []const u8, previous: ?Workbench.PreviousState, options: @import("./terminalWorkbench.zig").IWorkbenchOptions) !*Workbench {
    return DesktopMain.open(@import("../../editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, allocator, io, surface, paths, previous, options);
}

pub fn runWindowFromLauncher(
    _: ?*anyopaque,
    window_init: std.process.Init,
    allocator: std.mem.Allocator,
    args: *const @import("../../platform/environment/common/argv.zig").NativeParsedArgs,
    profile: *const vscode_profile.Profile,
    request: PathsToOpen,
    installed_extensions: []const u8,
    executable_dir: []const u8,
    log_service: ?log_module.ILogger,
    reload_state: *const ReloadState,
    next_reload_state: *ReloadState,
    invocation: ?*native_window.EditorInvocation,
) anyerror!u8 {
    return runWindow(window_init, allocator, args, profile, request, installed_extensions, executable_dir, log_service, reload_state, next_reload_state, invocation);
}

pub fn runGuiWindowFromLauncher(
    _: ?*anyopaque,
    window_init: std.process.Init,
    allocator: std.mem.Allocator,
    args: *const @import("../../platform/environment/common/argv.zig").NativeParsedArgs,
    profile: *const vscode_profile.Profile,
    request: PathsToOpen,
    installed_extensions: []const u8,
    executable_dir: []const u8,
    log_service: ?log_module.ILogger,
    reload_state: *const ReloadState,
    next_reload_state: *ReloadState,
    invocation: ?*native_window.EditorInvocation,
) anyerror!u8 {
    return runGuiWindow(window_init, allocator, args, profile, request, installed_extensions, executable_dir, log_service, reload_state, next_reload_state, invocation);
}

const BackupService = @import("../services/workingCopy/common/workingCopyBackupService.zig").WorkingCopyBackupService;
const NativeParsedArgs = @import("../../platform/environment/common/argv.zig").NativeParsedArgs;

const PathsToOpen = @import("../../platform/windows/electron-main/windowsMainService.zig").PathsToOpen;

/// Owns the extension enablement store, local extension scan, and declarative
/// contribution catalog for one desktop window lifetime.
const ExtensionBootstrap = struct {
    allocator: Allocator,
    state_storage: ?ExtensionStateStorage = null,
    enablement: ?*ExtensionEnablementService = null,
    service: ?*ExtensionsWorkbenchService = null,
    declarative: ?extensions_registry.Registry = null,

    fn initInPlace(
        self: *ExtensionBootstrap,
        allocator: Allocator,
        io: Io,
        environ_map: *std.process.Environ.Map,
        profile: *const vscode_profile.Profile,
        installed_extensions: []const u8,
        folders: []const []const u8,
        log_service: ?log_module.ILogger,
        startup_start_ms: i64,
    ) !void {
        self.* = .{ .allocator = allocator };
        errdefer self.deinit();

        if (profile.user_data_dir) |dir| {
            self.state_storage = ExtensionStateStorage.init(allocator, io, dir) catch |err| blk: {
                report(log_service, "extension state storage unavailable: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        self.enablement = ExtensionEnablementService.init(
            allocator,
            if (self.state_storage) |*storage| storage.store() else null,
        ) catch |err| blk: {
            report(log_service, "extension enablement unavailable: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (self.enablement) |enablement| {
            try enablement.configureWorkspaceStorage(io, profile.user_data_dir);
            const initial_workspace = try @import("../services/workspaces/common/workspaceContextService.zig").WorkspaceContextService.initWithFolders(allocator, "workspace", folders);
            defer initial_workspace.deinit();
            _ = try enablement.setWorkspace(initial_workspace.getWorkspace());
            self.service = ExtensionsWorkbenchService.init(allocator, io, .{
                .system_location = installed_extensions,
                .user_location = profile.extensions_dir,
                .enablement = enablement,
                .gallery_url = environ_map.get("MINECODE_EXTENSION_GALLERY_URL") orelse @import("../../platform/product/common/product.zig").extension_gallery_service_url,
            }) catch |err| blk: {
                report(log_service, "extension scan failed: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        if (self.service) |service| {
            infoLog(log_service, "extensions: system={d} user={d} total={d} enabled={d} disabled={d} ({d}ms)", .{
                service.systemExtensions().len,
                service.userExtensions().len,
                service.queryLocal().len,
                service.enabledDescriptions().len,
                service.queryLocal().len - service.enabledDescriptions().len,
                std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
            });
        }
        self.declarative = if (self.service) |service|
            service.scanDeclarative(folders) catch |err| blk: {
                report(log_service, "extension contribution scan failed: {s}", .{@errorName(err)});
                break :blk null;
            }
        else
            extensions_registry.scan(allocator, io, &.{installed_extensions}) catch |err| blk: {
                report(log_service, "built-in extension scan failed: {s}", .{@errorName(err)});
                break :blk null;
            };
        const tokenizer = @import("../services/textMate/browser/textMateTokenizationFeature.zig");
        if (self.declarative) |*registry| tokenizer.setGrammarCatalog(registry.grammars);
        infoLog(log_service, "startup: declarative-scan={d}ms", .{
            std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
        });
    }

    fn deinit(self: *ExtensionBootstrap) void {
        @import("../services/textMate/browser/textMateTokenizationFeature.zig").setGrammarCatalog(&.{});
        if (self.declarative) |*registry| registry.deinit();
        if (self.service) |service| service.deinit();
        if (self.enablement) |service| service.deinit();
        if (self.state_storage) |*storage| storage.deinit();
        self.* = .{ .allocator = self.allocator };
    }
};

/// Owns the storage paths, working-copy backups, editor serializers, and
/// editor factory registry used during window startup, restore, and shutdown.
const SessionBootstrap = struct {
    const DiffSerializer = @import("../common/editor/diffEditorInput.zig").DiffEditorSerializer;
    const multi_diff = @import("../contrib/multiDiffEditor/browser/multiDiffEditorInput.zig");
    const UntitledSerializer = @import("../common/editor/textResourceEditorInput.zig").UntitledSerializer;

    allocator: Allocator,
    identity: ?[]const u8 = null,
    workspace_profile: ?[]const u8 = null,
    workspace_storage_path: ?[]u8 = null,
    explicit_backup_storage: ?[]u8 = null,
    backup_service: ?BackupService = null,
    automatic_session: ?[]u8 = null,
    session_path: ?[]const u8 = null,
    profile_storage_path: ?[]u8 = null,
    application_storage_path: ?[]u8 = null,
    shared_storage_path: ?[]u8 = null,
    file_serializer: ?FileEditorSerializer = null,
    image_serializer: ?ImagePreviewEditorInputSerializer = null,
    diff_serializer: ?DiffSerializer = null,
    multi_diff_serializer: multi_diff.MultiDiffEditorSerializer = undefined,
    untitled_serializer: UntitledSerializer = undefined,
    registry: ?EditorFactoryRegistry = null,

    fn initInPlace(
        self: *SessionBootstrap,
        allocator: Allocator,
        io: Io,
        args: *const NativeParsedArgs,
        profile: *const vscode_profile.Profile,
        request: PathsToOpen,
        reloading: bool,
        reload_state: *const ReloadState,
        log_service: ?log_module.ILogger,
    ) !void {
        self.* = .{ .allocator = allocator };
        errdefer self.deinit();

        self.identity = request.storageIdentity(args.session);
        // External editors have no workspace memento, disk backups or saved
        // layout. Without a backup tracker the normal shutdown veto asks to save.
        self.workspace_profile = if (args.editor or args.pager) null else profile.user_data_dir;
        self.workspace_storage_path = if (self.workspace_profile) |dir| try workspaceStoragePath(allocator, io, dir, request.folders, self.identity) else null;
        // Explicit session files have an independent backup identity even in the
        // same folder workspace. Layout storage remains workspace scoped.
        self.explicit_backup_storage = if (args.session) |path| if (profile.user_data_dir) |dir| try workspaceStoragePath(allocator, io, dir, &.{}, path) else null else null;
        const window_directory = if (self.explicit_backup_storage orelse self.workspace_storage_path) |path| std.fs.path.dirname(path) else null;
        self.backup_service = if (window_directory) |dir|
            @import("../services/workingCopy/electron-browser/windowBackups.zig").openWindowBackups(allocator, io, dir, reload_state.backup_root) catch |err| blk: {
                if (reloading and reload_state.backup_root != null) return err;
                report(log_service, "working-copy backups unavailable: {s}", .{@errorName(err)});
                break :blk null;
            }
        else
            null;
        self.automatic_session = if (self.backup_service) |*backups| blk: {
            const root = backups.disk.?.root;
            const directory = if (std.mem.eql(u8, std.fs.path.basename(root), "Backups")) window_directory.? else root;
            break :blk try std.fs.path.join(allocator, &.{ directory, "editors.state.json" });
        } else null;
        // The explicit session path belongs to its primary window. A second
        // live window sharing that path gets its own editor memento too.
        self.session_path = if (self.backup_service != null and !std.mem.eql(u8, std.fs.path.basename(self.backup_service.?.disk.?.root), "Backups"))
            self.automatic_session
        else
            args.session orelse self.automatic_session;

        self.file_serializer = FileEditorSerializer.init(allocator, io);
        self.file_serializer.?.backups = if (self.backup_service) |*value| value else null;
        self.image_serializer = ImagePreviewEditorInputSerializer.init(allocator);
        self.multi_diff_serializer = multi_diff.MultiDiffEditorSerializer.init(allocator);
        self.untitled_serializer = .{
            .allocator = allocator,
            .backups = if (self.backup_service) |*value| value else null,
        };
        self.registry = EditorFactoryRegistry.init(allocator);
        try self.registry.?.registerEditorSerializerFactory(@import("../common/editor/textResourceEditorInput.zig").TextResourceEditorInput.ID, .{ .context = &self.untitled_serializer, .create = UntitledSerializer.create });
        try self.registry.?.registerEditorSerializerFactory(FileEditorInput.TYPE_ID, factory_registry.SerializerFactory.bound(FileEditorSerializer, &self.file_serializer.?));
        try self.registry.?.registerEditorSerializerFactory(ImagePreviewEditorInput.ID, factory_registry.SerializerFactory.bound(ImagePreviewEditorInputSerializer, &self.image_serializer.?));
        self.diff_serializer = DiffSerializer.init(allocator, &self.registry.?);
        try self.registry.?.registerEditorSerializerFactory(@import("../common/editor/diffEditorInput.zig").ID, factory_registry.SerializerFactory.bound(DiffSerializer, &self.diff_serializer.?));
        try self.registry.?.registerEditorSerializerFactory(multi_diff.ID, factory_registry.SerializerFactory.bound(multi_diff.MultiDiffEditorSerializer, &self.multi_diff_serializer));

        self.profile_storage_path = if (args.pager) null else if (profile.user_data_dir) |dir| try std.fs.path.join(allocator, &.{ dir, "User", "globalStorage", "state.vscdb" }) else null;
        self.application_storage_path = if (args.pager) null else if (profile.user_data_dir) |dir| try std.fs.path.join(allocator, &.{ dir, "User", "globalStorage", "application.state.vscdb" }) else null;
        self.shared_storage_path = if (args.pager) null else if (profile.user_data_dir) |dir| try std.fs.path.join(allocator, &.{ dir, "sharedStorage", "state.vscdb" }) else null;
    }

    fn workbenchOptions(
        self: *SessionBootstrap,
        profile: *const vscode_profile.Profile,
        folders: []const []const u8,
        reloading: bool,
        reload_state: *const ReloadState,
        declarative: ?*const extensions_registry.Registry,
        is_pager: bool,
    ) @import("./terminalWorkbench.zig").IWorkbenchOptions {
        return .{
            .initial_user_settings_paths = profile.settings_paths,
            .initial_workspace_folders = folders,
            .initial_workspace_names = if (reloading) reload_state.names else &.{},
            .initial_workspace_configuration = if (reloading) reload_state.configuration else null,
            .working_copy_backups = if (self.backup_service) |*value| value else null,
            .initial_declarative = declarative,
            .profile_storage_path = self.profile_storage_path,
            .application_storage_path = self.application_storage_path,
            .shared_storage_path = self.shared_storage_path,
            .workspace_storage_path = self.workspace_storage_path,
            .pty_host = !is_pager,
            .watch_user_files = !is_pager,
        };
    }

    fn deinit(self: *SessionBootstrap) void {
        if (self.shared_storage_path) |path| self.allocator.free(path);
        if (self.application_storage_path) |path| self.allocator.free(path);
        if (self.profile_storage_path) |path| self.allocator.free(path);
        if (self.registry) |*value| value.deinit();
        if (self.file_serializer) |*value| value.deinit();
        if (self.automatic_session) |path| self.allocator.free(path);
        if (self.backup_service) |*backups| backups.deinit();
        if (self.explicit_backup_storage) |path| self.allocator.free(path);
        if (self.workspace_storage_path) |path| self.allocator.free(path);
        self.* = .{ .allocator = self.allocator };
    }
};

fn openInitialEditors(workbench: *Workbench, request: PathsToOpen, merge_editor: *MergeEditor) !void {
    const editors = Layout.resolveEditorsToOpen(.{
        .files_to_merge = request.files_to_merge,
        .files_to_diff = request.files_to_diff,
        .files_to_open_or_create = request.files_to_open_or_create,
    });
    switch (editors) {
        .merge => |resource| try merge_editor.setInput(resource, &workbench.editor_opening, workbench.editor_api, workbench.core.context_keys),
        .diff => |resource| try workbench.editor_opening.openFileDiff(resource.original, resource.modified),
        .files => |files| for (files) |file| {
            try workbench.editor_opening.openPathWithOptions(file.path, .{
                .force_text = file.force_text,
                .selection_utf16 = if (file.selection) |pos| .init(pos.start_line_number, pos.start_column) else null,
            });
        },
    }
}

/// Applies the launch operands once after restoration. Reload keeps its
/// serialized editor layout, so reopening the original operands would
/// duplicate them. A pager stream owns the editor and never opens local files.
pub fn openLaunchEditors(workbench: *Workbench, request: PathsToOpen, merge_editor: *MergeEditor, reloading: bool) !void {
    if (reloading) return;
    try openInitialEditors(workbench, request, merge_editor);
}

pub fn runWindow(init: std.process.Init, allocator: std.mem.Allocator, args: *const NativeParsedArgs, profile: *const vscode_profile.Profile, request: PathsToOpen, installed_extensions: []const u8, executable_dir: []const u8, log_service: ?log_module.ILogger, reload_state: *const ReloadState, next_reload_state: *ReloadState, invocation: ?*native_window.EditorInvocation) !u8 {
    const io = init.io;
    var source = if (args.pager) try stdin.Input.open(allocator, io) else null;
    if (args.pager and source == null) return 0;
    defer if (source) |*stream| stream.deinit(allocator, io);
    const startup_start_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const reloading = reload_state.part != null;

    // Overlap stdin drain and `git cat-file --batch` with terminal probes and
    // workbench bootstrap when piped stdin looks like `git diff` / `git show`.
    var pager_prefetch: ?*pager.Prefetch = if (source) |*stream|
        try pager.Prefetch.start(allocator, io, stream, .stdin())
    else
        null;
    defer if (pager_prefetch) |pf| pf.deinit();

    const runtime_dir = try std.fs.path.resolveAlloc(allocator, &.{ executable_dir, "../lib/minecode" });
    defer allocator.free(runtime_dir);

    // The whole-word search classifier cache is process-lifetime by design;
    // release it before the safe allocator checks for leaks on exit.
    defer word_character_classifier.freeWordClassifierCache();

    const keyboard = if (source) |stream| stream.keyboard else Io.File.stdin();
    var out_buffer: [65536]u8 = undefined;
    var terminal_session: ui.TerminalSession = undefined;
    try terminal_session.enter(allocator, io, keyboard, &out_buffer);
    defer terminal_session.deinit();
    process_log.screen_owns_terminal = true;
    defer process_log.screen_owns_terminal = false;
    const out = terminal_session.writer();
    const size = terminal_session.size;

    // Pipeline both capability queries under a single DA1 sentinel and overlap
    // the terminal round-trip with extension scan and workbench initialization.
    const probe_session = try terminal_session.startProbe();

    var ext_bootstrap: ExtensionBootstrap = undefined;
    try ext_bootstrap.initInPlace(allocator, io, init.environ_map, profile, installed_extensions, request.folders, log_service, startup_start_ms);
    defer ext_bootstrap.deinit();

    var session_boot: SessionBootstrap = undefined;
    try session_boot.initInPlace(allocator, io, args, profile, request, reloading, reload_state, log_service);
    defer session_boot.deinit();
    const connection = if (args.desktop_socket) |endpoint|
        try @import("../../base/parts/ipc/node/ipc.net.zig").Connection.connect(allocator, io, endpoint)
    else
        null;
    defer if (connection) |channel| channel.close(io);
    var startup_options = session_boot.workbenchOptions(
        profile,
        request.folders,
        reloading,
        reload_state,
        if (ext_bootstrap.declarative) |*decl_ext| decl_ext else null,
        args.pager,
    );

    startup_options.embedded_desktop = connection != null;
    var surface: ui.Window = undefined;
    const e2e_test_ids = if (init.environ_map.get("MINECODE_E2E_TESTIDS")) |value|
        value.len != 0 and !std.mem.eql(u8, value, "0")
    else
        false;
    try terminal_workbench.initUiWindowWithOptions(&surface, allocator, size.width, size.height, .{ .test_ids = e2e_test_ids });
    defer surface.deinit();
    var workbench: *Workbench = undefined;
    var restored = false;
    if (reloading) {
        workbench = try startWorkbenchWithOptions(allocator, io, &surface, &.{}, .{ .data = reload_state.part, .registry = &session_boot.registry.? }, startup_options);
        restored = true;
    } else if (session_boot.session_path != null and (args.session != null or !request.hasFiles() or (session_boot.backup_service != null and session_boot.backup_service.?.backupCount() > 0))) {
        const loaded = session.loadPart(allocator, io, session_boot.session_path.?) catch |err| blk: {
            report(log_service, "session load failed: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (loaded) |data| {
            var owned = data;
            defer owned.deinit(allocator);

            const created = startWorkbenchWithOptions(allocator, io, &surface, &.{}, .{ .data = data, .registry = &session_boot.registry.? }, startup_options) catch |err| blk: {
                report(log_service, "session restore failed: {s}", .{@errorName(err)});
                break :blk @as(?*Workbench, null);
            };

            if (created) |candidate| {
                workbench = candidate;
                restored = true;
            }
        }
    }

    if (restored) {
        infoLog(log_service, "session restored: {d} tab(s)", .{workbench.tabCount()});
    }
    if (!restored) {
        if (!args.pager and !request.hasFiles() and request.folders.len == 0 and !reloading and (session_boot.backup_service == null or session_boot.backup_service.?.backupCount() == 0)) {
            report(log_service, "no files or folders to open and no restorable session", .{});
            return 0;
        }
        workbench = try startWorkbenchWithOptions(allocator, io, &surface, &.{}, if (session_boot.registry) |*value| .{ .registry = value } else null, startup_options);
    }
    if (session_boot.file_serializer) |*value| value.clearResolvedDocuments();
    session_boot.untitled_serializer.models = workbench.text_model_api;
    infoLog(log_service, "startup: workbench-init={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });
    // Deferred cleanup runs in reverse order. Cached language-feature
    // resources notify the extension host when disposed, so release them
    // before the host is destroyed. The host in turn still borrows workbench
    // services during teardown, so the workbench must outlive it.
    var extension_host: ?@import("./extensionHostRuntime.zig").WindowExtensionHost = null;
    defer workbench.deinit();
    defer {
        if (extension_host) |*launch| {
            if (launch.host) |ext| {
                workbench.markers_controller.quickfix.deinit();
                ext.deinit();
            }
        }
    }

    const placeholder_hint = ui.session.placeholderHint(init.environ_map);
    const probe_result = terminal_session.finishProbe(
        allocator,
        probe_session,
        placeholder_hint,
    ) catch |err| blk: {
        infoLog(log_service, "terminal capability probe failed: {s}", .{@errorName(err)});
        break :blk ui.probe.Result{};
    };
    defer probe_result.deinit(allocator);
    const border_probe = probe_result.border;
    const image_probe = probe_result.image;
    infoLog(log_service, "cell borders: supported={} version={d} features=0x{x}", .{
        border_probe.supported,
        border_probe.capabilities.version,
        border_probe.capabilities.features,
    });
    infoLog(log_service, "image protocol: {s} (graphics={} feature={} hint={})", .{
        @tagName(image_probe.capability),
        image_probe.graphics_ok,
        image_probe.feature_ok,
        placeholder_hint,
    });
    infoLog(log_service, "startup: probes={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });

    workbench.setCellBorderCapabilities(if (border_probe.supported) border_probe.capabilities else null);
    terminal_workbench.setImageProtocol(workbench, image_probe.capability);
    terminal_workbench.setCellPixelSize(workbench, size.cell_width_px, size.cell_height_px);
    // OSC 22 needs no probe: a terminal without pointer-shape support ignores
    // the sequence and the frame is unaffected.
    workbench.setPointerShapes(true);
    if (!args.pager) {
        if (ext_bootstrap.service) |service| {
            workbench.setExtensionsService(service);
            try service.attachUpdateChecks(workbench.configuration_api, workbench.lifecycle_api, workbench.core.storage_api);
        }
        workbench.enableAsyncTokenization();
        workbench.language_extensions.enable() catch |err| report(log_service, "language features unavailable: {s}", .{@errorName(err)});
    }
    if (args.pager) {
        try workbench.setKeybindingsPathsUnwatched(profile.keybindings_paths);
    } else {
        try workbench.setKeybindingsPaths(profile.keybindings_paths);
        if (profile.user_data_dir) |dir| workbench.terminal_controller.tabbed_view.setProfileStorage(workbench.allocator, workbench.io, dir) catch {};
    }

    try workbench.prepareSidebarFromWorkspace();
    const LayoutStorage = @import("../services/storage/browser/layoutStorage.zig").LayoutStorage;
    var layout_storage: ?LayoutStorage = if (session_boot.workspace_profile) |dir| try .init(workbench.allocator, workbench.io, workbench.layout, workbench.workspace.getWorkspace().folders.items, dir, session_boot.identity) else null;
    defer if (layout_storage) |*storage| storage.deinit();
    var saved_layout: ?@import("../browser/layout.zig").Layout.WorkspaceState = null;
    if (layout_storage) |*storage| {
        if (storage.load(workbench.layout.reset_layout)) |saved| {
            saved_layout = saved;
            _ = try workbench.core.on_will_shutdown.listen(storage, LayoutStorage.save);
            _ = try workbench.core.storage_api.on_will_save_state.listen(storage, LayoutStorage.onWillSaveState);
        } else |err| report(log_service, "layout restore failed: {s}", .{@errorName(err)});
    }
    if (reloading) {
        saved_layout = reload_state.layout;
        if (reload_state.layout_profile) |sizes| try workbench.layout.restorePartSizes(sizes);
    }
    try workbench.layout.initializeSidebarVisibility(saved_layout);
    if (ext_bootstrap.declarative) |*decl_ext| {
        workbench.theme_controller.registerThemeSources(decl_ext.themes) catch |err| {
            report(log_service, "extension themes unavailable: {s}", .{@errorName(err)});
        };
    }
    workbench.theme_controller.applyThemeSettings();
    infoLog(log_service, "startup: themes={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });
    var merge_editor = MergeEditor{};
    defer merge_editor.deinit();
    var page: ?pager.Page = null;
    defer if (page) |*value| value.deinit();
    if (source) |*stream| {
        page = try pager.Page.openWithPrefetch(allocator, io, stream, &pager_prefetch, workbench.text_model_api, workbench.editor_api);
    } else {
        try openLaunchEditors(workbench, request, &merge_editor, reloading);
    }

    if (session_boot.backup_service) |*backups| {
        try recoverWorkingCopies(workbench.allocator, backups, &workbench.working_copy_service, workbench.editor_api, &session_boot.registry.?);
        session_boot.file_serializer.?.clearResolvedDocuments();
    }

    const modal_extensions = try desktop_main.ModalExtensions.activate(workbench.builtin_host);
    defer modal_extensions.deinit();
    infoLog(log_service, "startup: settings-modal={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });

    var session_writer: WindowSessionOnShutdown = undefined;
    if (session_boot.session_path) |path| {
        session_writer = .{ .allocator = workbench.allocator, .io = workbench.io, .part = workbench.part, .registry = &session_boot.registry.?, .path = path, .log = log_service, .report_err = reportText };
        _ = try workbench.core.on_will_shutdown.listen(&session_writer, WindowSessionOnShutdown.save);
        _ = try workbench.core.storage_api.on_will_save_state.listen(&session_writer, WindowSessionOnShutdown.onWillSaveState);
    }

    if (!args.pager) {
        try workbench.workspace_extensions.activate(workbench.instantiation, workbench.builtin_host, .{
            .environ = init.minimal.environ,
            .map = init.environ_map,
        });
        if (profile.user_data_dir) |user_data| workbench.view_descriptor_service.setSidebarStorage(workbench.io, workbench.workspace, user_data) catch {};
    }
    if (workbench.activeTab()) |active| {
        try active.ensureControllers();
    }
    infoLog(log_service, "startup: workspace-git={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });

    // The streaming pager only needs the built-in modal runtimes.
    defer if (extension_host) |*launch| launch.detach();
    if (!args.pager) {
        extension_host = .{
            .runtime_host = workbench.extensionHostRuntimeHost(),
            .log = log_service,
            .start_ms = startup_start_ms,
        };
        try extension_host.?.start(.{
            .service = ext_bootstrap.service,
            .catalog = if (ext_bootstrap.declarative) |catalog| catalog.extensions else &.{},
            .user_data_dir = profile.user_data_dir,
            .runtime_dir = runtime_dir,
            .proposal_policy = .{
                .enabled_extensions = args.proposedApiIds(),
                .enable_all = args.enablesAllProposedApi(),
            },
        });
    }
    infoLog(log_service, "startup: extension-host={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });

    var terminal_host = try TerminalHostLoop.init(workbench, out, probe_result.leftover, null);
    defer terminal_host.deinit();
    try terminal_host.attachReadiness();
    terminal_host.setKeyboard(keyboard);
    terminal_host.scheduleFrames();

    try tui.hideCursor(out);
    var cursor_hidden = true;
    defer if (cursor_hidden) tui.showCursor(out) catch {};

    var restore_timer = @import("../../base/common/async.zig").WindowTimer{
        .clock = .{ .context = workbench, .now = struct {
            fn now(ctx: *anyopaque) i64 {
                const wb: *Workbench = @ptrCast(@alignCast(ctx));
                return std.Io.Timestamp.now(wb.io, .awake).toMilliseconds();
            }
        }.now },
    };
    workbench.core.provideRestoreState(&restore_timer, saved_layout) catch |err| report(log_service, "workbench restore failed: {s}", .{@errorName(err)});
    // Apply the launch request once, after restoration and before first paint.
    if ((args.zen or args.pager) and !reloading and !workbench.layout.isZenModeActive()) try workbench.layout_api.toggleZenMode();
    const native = workbench.native_window.?;
    const wait_invocation = if (page) |*value| &value.invocation else invocation;
    if (wait_invocation) |value| try native.trackClosedWaitFiles(value, io, &workbench.window_events, &workbench.working_copy_service);
    defer native.stopTracking();
    if (workbench.activeTab() == null) workbench.focusSidebar();
    infoLog(log_service, "workbench ready: {d} tab(s)", .{workbench.tabCount()});
    try terminal_host.render();
    infoLog(log_service, "startup: first-frame={d}ms active-editor-wraps={d}", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
        if (workbench.activeTab()) |active| active.editor.view_lines.rebuildAllCount() else 0,
    });

    if (reloading) infoLog(log_service, "window reloaded", .{});
    // The native host closes only after the lifecycle reports that every
    // veto and will-shutdown joiner is done, exactly like Electron closes the
    // window after the renderer acknowledges `onWillUnload`.
    if (page) |*value| try value.start(.stdin(), &workbench.window_events, &terminal_host.failure);
    defer if (page) |*value| value.stop();
    var app_channel: terminal_workbench.AppChannel = undefined;
    if (connection) |channel| try app_channel.attach(&terminal_host, channel);
    defer if (connection != null) app_channel.detach();
    try terminal_host.run(&terminal_session, &restore_timer, &native.shutdown.requested);
    const status = try finishWindow(workbench.lifecycle.shutdown_reason, workbench.workspace, workbench.working_copy_backups, workbench.layout, workbench.part, &session_boot.registry.?, next_reload_state, allocator);
    // Restore the terminal screen before joining background workers and child
    // processes on a normal exit so the user returns to their shell without
    // waiting for teardown. Reload keeps the session until the outer loop
    // re-enters it.
    if (status != reload_status) {
        if (cursor_hidden) {
            tui.showCursor(out) catch {};
            cursor_hidden = false;
        }
        terminal_session.deinit();
        process_log.screen_owns_terminal = false;
    }
    // Kick off non-blocking shutdown across all workbench workers and helper
    // processes before extension-host and workbench defers run, so their exits
    // overlap instead of serializing.
    workbench.beginShutdown();
    return status;
}

/// Native GUI counterpart of `runWindow`: mounts the shared portable workbench
/// onto `ui.GuiHost(ui.platform.Native)` and drives its lifecycle on the OS run
/// loop without entering raw terminal mode or sending ANSI capability probes.
pub fn runGuiWindow(init: std.process.Init, allocator: std.mem.Allocator, args: *const NativeParsedArgs, profile: *const vscode_profile.Profile, request: PathsToOpen, installed_extensions: []const u8, executable_dir: []const u8, log_service: ?log_module.ILogger, reload_state: *const ReloadState, next_reload_state: *ReloadState, invocation: ?*native_window.EditorInvocation) !u8 {
    const io = init.io;
    const startup_start_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const reloading = reload_state.part != null;

    const runtime_dir = try std.fs.path.resolveAlloc(allocator, &.{ executable_dir, "../lib/minecode" });
    defer allocator.free(runtime_dir);

    defer word_character_classifier.freeWordClassifierCache();

    const host = try ui.GuiHost(ui.platform.Native).create(allocator, .{
        .title = "Minecode",
        .width = 1280.0,
        .height = 800.0,
        .min_width = 640.0,
        .min_height = 420.0,
        .resizable = true,
    });
    defer host.destroy();
    const default_bg = ui.Color{ .r = 30, .g = 30, .b = 33 };
    host.clear_color = default_bg;
    try gui_host_mod.initGuiDocument(host.document(), gui_host_mod.DefaultFontSizePx, default_bg);
    const surface = host.window();

    var ext_bootstrap: ExtensionBootstrap = undefined;
    try ext_bootstrap.initInPlace(allocator, io, init.environ_map, profile, installed_extensions, request.folders, log_service, startup_start_ms);
    defer ext_bootstrap.deinit();

    var session_boot: SessionBootstrap = undefined;
    try session_boot.initInPlace(allocator, io, args, profile, request, reloading, reload_state, log_service);
    defer session_boot.deinit();

    var startup_options = session_boot.workbenchOptions(
        profile,
        request.folders,
        reloading,
        reload_state,
        if (ext_bootstrap.declarative) |*decl_ext| decl_ext else null,
        false,
    );
    startup_options.embedded_desktop = true;

    var workbench: *Workbench = undefined;
    var restored = false;
    if (reloading) {
        workbench = try startWorkbenchWithOptions(allocator, io, surface, &.{}, .{ .data = reload_state.part, .registry = &session_boot.registry.? }, startup_options);
        restored = true;
    } else if (session_boot.session_path != null and (args.session != null or !request.hasFiles() or (session_boot.backup_service != null and session_boot.backup_service.?.backupCount() > 0))) {
        const loaded = session.loadPart(allocator, io, session_boot.session_path.?) catch |err| blk: {
            report(log_service, "session load failed: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (loaded) |data| {
            var owned = data;
            defer owned.deinit(allocator);
            const created = startWorkbenchWithOptions(allocator, io, surface, &.{}, .{ .data = data, .registry = &session_boot.registry.? }, startup_options) catch |err| blk: {
                report(log_service, "session restore failed: {s}", .{@errorName(err)});
                break :blk @as(?*Workbench, null);
            };
            if (created) |candidate| {
                workbench = candidate;
                restored = true;
            }
        }
    }
    if (!restored) {
        workbench = try startWorkbenchWithOptions(allocator, io, surface, &.{}, if (session_boot.registry) |*value| .{ .registry = value } else null, startup_options);
    }
    if (session_boot.file_serializer) |*value| value.clearResolvedDocuments();
    session_boot.untitled_serializer.models = workbench.text_model_api;

    var extension_host: ?@import("./extensionHostRuntime.zig").WindowExtensionHost = null;
    defer workbench.deinit();
    defer {
        if (extension_host) |*launch| {
            if (launch.host) |ext| {
                workbench.markers_controller.quickfix.deinit();
                ext.deinit();
            }
        }
    }

    workbench.setCellBorders(false);
    workbench.setPointerShapes(false);
    if (ext_bootstrap.service) |service| {
        workbench.setExtensionsService(service);
        try service.attachUpdateChecks(workbench.configuration_api, workbench.lifecycle_api, workbench.core.storage_api);
    }
    workbench.enableAsyncTokenization();
    workbench.language_extensions.enable() catch |err| report(log_service, "language features unavailable: {s}", .{@errorName(err)});
    try workbench.setKeybindingsPaths(profile.keybindings_paths);
    if (profile.user_data_dir) |dir| workbench.terminal_controller.tabbed_view.setProfileStorage(workbench.allocator, workbench.io, dir) catch {};

    try workbench.prepareSidebarFromWorkspace();
    const LayoutStorage = @import("../services/storage/browser/layoutStorage.zig").LayoutStorage;
    var layout_storage: ?LayoutStorage = if (session_boot.workspace_profile) |dir| try .init(workbench.allocator, workbench.io, workbench.layout, workbench.workspace.getWorkspace().folders.items, dir, session_boot.identity) else null;
    defer if (layout_storage) |*storage| storage.deinit();
    var saved_layout: ?@import("../browser/layout.zig").Layout.WorkspaceState = null;
    if (layout_storage) |*storage| {
        if (storage.load(workbench.layout.reset_layout)) |saved| {
            saved_layout = saved;
            _ = try workbench.core.on_will_shutdown.listen(storage, LayoutStorage.save);
            _ = try workbench.core.storage_api.on_will_save_state.listen(storage, LayoutStorage.onWillSaveState);
        } else |err| report(log_service, "layout restore failed: {s}", .{@errorName(err)});
    }
    if (reloading) {
        saved_layout = reload_state.layout;
        if (reload_state.layout_profile) |sizes| try workbench.layout.restorePartSizes(sizes);
    }
    try workbench.layout.initializeSidebarVisibility(saved_layout);
    if (ext_bootstrap.declarative) |*decl_ext| {
        workbench.theme_controller.registerThemeSources(decl_ext.themes) catch |err| {
            report(log_service, "extension themes unavailable: {s}", .{@errorName(err)});
        };
    }
    workbench.theme_controller.applyThemeSettings();

    var merge_editor = MergeEditor{};
    defer merge_editor.deinit();
    try openLaunchEditors(workbench, request, &merge_editor, reloading);

    if (session_boot.backup_service) |*backups| {
        try recoverWorkingCopies(workbench.allocator, backups, &workbench.working_copy_service, workbench.editor_api, &session_boot.registry.?);
        session_boot.file_serializer.?.clearResolvedDocuments();
    }

    const modal_extensions = try desktop_main.ModalExtensions.activate(workbench.builtin_host);
    defer modal_extensions.deinit();

    var session_writer: WindowSessionOnShutdown = undefined;
    if (session_boot.session_path) |path| {
        session_writer = .{ .allocator = workbench.allocator, .io = workbench.io, .part = workbench.part, .registry = &session_boot.registry.?, .path = path, .log = log_service, .report_err = reportText };
        _ = try workbench.core.on_will_shutdown.listen(&session_writer, WindowSessionOnShutdown.save);
        _ = try workbench.core.storage_api.on_will_save_state.listen(&session_writer, WindowSessionOnShutdown.onWillSaveState);
    }

    try workbench.workspace_extensions.activate(workbench.instantiation, workbench.builtin_host, .{
        .environ = init.minimal.environ,
        .map = init.environ_map,
    });
    if (profile.user_data_dir) |user_data| workbench.view_descriptor_service.setSidebarStorage(workbench.io, workbench.workspace, user_data) catch {};
    if (workbench.activeTab()) |active| try active.ensureControllers();

    defer if (extension_host) |*launch| launch.detach();
    extension_host = .{
        .runtime_host = workbench.extensionHostRuntimeHost(),
        .log = log_service,
        .start_ms = startup_start_ms,
    };
    try extension_host.?.start(.{
        .service = ext_bootstrap.service,
        .catalog = if (ext_bootstrap.declarative) |catalog| catalog.extensions else &.{},
        .user_data_dir = profile.user_data_dir,
        .runtime_dir = runtime_dir,
        .proposal_policy = .{
            .enabled_extensions = args.proposedApiIds(),
            .enable_all = args.enablesAllProposedApi(),
        },
    });

    var restore_timer = @import("../../base/common/async.zig").WindowTimer{
        .clock = .{ .context = workbench, .now = struct {
            fn now(ctx: *anyopaque) i64 {
                const wb: *Workbench = @ptrCast(@alignCast(ctx));
                return std.Io.Timestamp.now(wb.io, .awake).toMilliseconds();
            }
        }.now },
    };
    workbench.core.provideRestoreState(&restore_timer, saved_layout) catch |err| report(log_service, "workbench restore failed: {s}", .{@errorName(err)});
    if (args.zen and !reloading and !workbench.layout.isZenModeActive()) try workbench.layout_api.toggleZenMode();

    const native = workbench.native_window.?;
    if (invocation) |value| try native.trackClosedWaitFiles(value, io, &workbench.window_events, &workbench.working_copy_service);
    defer native.stopTracking();
    if (workbench.activeTab() == null) workbench.focusSidebar();

    var gui_loop = gui_host_mod.NativeGuiHostLoop.init(workbench, host, &native.shutdown.requested);
    try gui_loop.attach(&restore_timer);
    defer gui_loop.deinit();

    infoLog(log_service, "gui workbench ready: {d} tab(s)", .{workbench.tabCount()});
    try gui_loop.run();

    const status = try finishWindow(workbench.lifecycle.shutdown_reason, workbench.workspace, workbench.working_copy_backups, workbench.layout, workbench.part, &session_boot.registry.?, next_reload_state, allocator);
    workbench.beginShutdown();
    return status;
}
