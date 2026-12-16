// Desktop window lifecycle, session persistence, backup recovery, and reload
// state helpers (counterpart of `src/vs/workbench/electron-browser/desktop.main.ts`).
//
// Portable across workbench host shells: operates purely on VS Code services
// (`EditorPart`, `EditorFactoryRegistry`, `WorkspaceContextService`,
// `WorkingCopyBackupService`, `WorkingCopyService`, `IEditorService`,
// `Layout`, `LifecycleService`, `ILogger`).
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

pub fn initPortableWorkbench(
    allocator: Allocator,
    parent: *@import("ui").Node,
    options: IWorkbenchOptions,
    has_previous_state: bool,
) PortableWorkbench {
    return PortableWorkbench.init(allocator, parent, options, has_previous_state);
}

pub const reload_status: u8 = 254;

/// Constructs the window from the desktop registrations, starts it and opens
/// the launch paths. `Window` is the desktop window type (the terminal
/// adaptation of electron-browser/window); keeping it a type parameter lets
/// this VS-layer owner remain independent of `src/tui/`.
pub fn createWorkbench(
    comptime Window: type,
    allocator: Allocator,
    io: Io,
    surface: *@import("ui").Window,
    paths: []const []const u8,
    previous: ?Window.PreviousState,
    options: anytype,
) !*Window {
    return createWorkbenchWithFactory(Window, @import("../../editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle, allocator, io, surface, paths, previous, options);
}

/// Production workbench construction with an explicitly supplied editor-view
/// factory. The test window uses this to inject its focused editor harness
/// without reconstructing the service collection and startup sequence.
pub fn createWorkbenchWithFactory(
    comptime Window: type,
    comptime factory: @import("../browser/parts/editor/editorPane.zig").EditorViewFactory,
    allocator: Allocator,
    io: Io,
    surface: *@import("ui").Window,
    paths: []const []const u8,
    previous: ?Window.PreviousState,
    options: anytype,
) !*Window {
    var services = try @import("../workbench.desktop.main.zig").createServices(allocator);
    defer services.deinit();
    const workbench = try Window.init(
        allocator,
        io,
        factory,
        surface,
        &services,
        options,
        previous,
    );
    errdefer workbench.deinit();
    _ = try workbench.startup();
    for (paths) |path| try workbench.openPath(path);
    return workbench;
}

/// The native host leaves the input loop when the lifecycle reports that the
/// shutdown sequence finished. Closing is asynchronous: the save confirmation
/// resolves its last save on the worker after the dialog is gone.
pub const ShutdownExit = struct {
    requested: bool = false,

    pub fn onDidShutdown(_: void, self: *ShutdownExit) !void {
        self.requested = true;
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

/// Applies the CLI `--goto` line/column split and opens the referenced path
/// with a selection model through the window's editor-opening path.
pub fn openGotoPath(
    allocator: std.mem.Allocator,
    workbench: anytype,
    path: []const u8,
) !void {
    const Range = @import("../../editor/common/core/range.zig").Range;
    var parsed = try @import("../../base/common/extpath.zig").parseLineAndColumnAware(allocator, path);
    defer parsed.deinit(allocator);
    if (parsed.path.len == 0) return error.InvalidGotoArgument;
    const Window = std.meta.Child(@TypeOf(workbench));
    var options: Window.OpenOptions = .{};
    if (parsed.line) |line| {
        const line_number = @max(line, 1);
        const column = @max(parsed.column orelse 1, 1);
        options.selection_model = Range.init(line_number, column, line_number, column);
    }
    try workbench.openPathWithOptions(parsed.path, options);
}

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
    var workspace_folders = std.array_list.Managed(WorkspaceFolder).init(allocator);
    defer {
        for (workspace_folders.items) |*folder| folder.deinit(allocator);
        workspace_folders.deinit();
    }
    for (folders, 0..) |path, index| try workspace_folders.append(try WorkspaceFolder.create(allocator, path, "", index));
    return storage_mod.workspaceStatePath(allocator, io, profile, workspace_folders.items, session_path, "state.vscdb");
}

/// A terminal launch always has a working directory, so a command line with no
/// paths opens it as the workspace folder. Upstream `code` shows an empty
/// window instead. `--session` restores its own editor group and keeps the
/// empty-workspace fallback for a session file that does not exist yet.
pub fn appendDefaultPath(allocator: Allocator, paths: *std.ArrayList([]const u8), session_path: ?[]const u8) !void {
    if (paths.items.len != 0 or session_path != null) return;
    try paths.append(allocator, ".");
}

/// Splits the command-line paths into workspace folders (existing directories)
/// and files. A path that does not exist stays a file so opening it reports
/// the missing-file error instead of silently becoming a folder.
pub fn classifyPaths(
    allocator: Allocator,
    io: Io,
    cwd_path: []const u8,
    paths: []const []const u8,
    folders: *std.ArrayList([]u8),
    files: *std.ArrayList([]const u8),
) !void {
    const cwd = Io.Dir.cwd();
    for (paths) |path| {
        const stat = cwd.statFile(io, path, .{}) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        };
        if (stat) |info| {
            if (info.kind == .directory) {
                try folders.append(allocator, try std.fs.path.resolveAlloc(allocator, &.{ cwd_path, path }));
                continue;
            }
        }
        try files.append(allocator, path);
    }
}

// Terminal renderer bootstrap: the window lifecycle and input delivery that
// upstream DesktopMain.open owns. Retained here temporarily while feature
// ownership moves to the portable workbench owners.
const pager = @import("../contrib/files/browser/pager.zig");
const terminal_markdown_preview = @import("../../../extensions/markdown-language-features/src/preview/previewTerminal.zig");
const word_character_classifier = @import("../../editor/common/core/wordCharacterClassifier.zig");
const builtin = @import("builtin");
const ui = @import("ui");
const tui = ui.tty;
const input = ui.input;
const vscode_profile = @import("../../platform/environment/node/userDataPath.zig");
const Editor = @import("../../editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const SuggestController = @import("../../editor/contrib/suggest/browser/suggestController.zig").SuggestController;
const View = @import("../../editor/standalone/browser/terminalEditorView.zig").View;
const terminal_workbench = @import("./terminalHost.zig");
const TerminalHostLoop = terminal_workbench.TerminalHostLoop;
const Workbench = terminal_workbench.TerminalWorkbench;
const WindowSessionOnShutdown = SessionOnShutdown(std.meta.Child(@FieldType(Workbench, "part")));
const extensions = @import("../api/browser/extensionHostAdapter.zig");
const extensions_registry = @import("../services/extensions/common/extensionsRegistry.zig");
const ExtensionStateStorage = @import("../services/storage/browser/extensionStateStorage.zig").ExtensionStateStorage;
const ExtensionEnablementService = @import("../services/extensionManagement/browser/extensionEnablementService.zig").ExtensionEnablementService;
const ExtensionsWorkbenchService = @import("../contrib/extensions/browser/extensionsWorkbenchService.zig").ExtensionsWorkbenchService;
const VimRuntime = @import("../../../extensions/vim/src/vimRuntime.zig").VimRuntime;
const HelixRuntime = @import("../../../extensions/helix/src/helixRuntime.zig").HelixRuntime;
const FileEditorSerializer = @import("../contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer;
const ImagePreviewEditorInput = @import("../contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInput;
const ImagePreviewEditorInputSerializer = @import("../contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInputSerializer;
const factory_registry = @import("../common/editor/editorFactory.zig");
const time_compat = @import("../../base/common/timeCompat.zig");
const native_window = @import("./window.zig");
const MergeEditorSession = @import("../contrib/mergeEditor/browser/mergeEditorSession.zig").MergeEditorSession;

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
    return createWorkbench(Workbench, allocator, io, surface, paths, previous, options);
}

pub fn runWindowFromLauncher(
    _: ?*anyopaque,
    window_init: std.process.Init,
    allocator: std.mem.Allocator,
    args: *const @import("../../platform/environment/common/argv.zig").NativeParsedArgs,
    profile: *const vscode_profile.Profile,
    launch_paths: []const []const u8,
    installed_extensions: []const u8,
    executable_dir: []const u8,
    log_service: ?log_module.ILogger,
    reload_state: *const ReloadState,
    next_reload_state: *ReloadState,
    invocation: ?*native_window.EditorInvocation,
) anyerror!u8 {
    return runWindow(window_init, allocator, args, profile, launch_paths, installed_extensions, executable_dir, log_service, reload_state, next_reload_state, invocation);
}

const BackupService = @import("../services/workingCopy/common/workingCopyBackupService.zig").WorkingCopyBackupService;
const NativeParsedArgs = @import("../../platform/environment/common/argv.zig").NativeParsedArgs;

const MergeOperands = struct { input1: []const u8, input2: []const u8, base: []const u8, result: []const u8 };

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

    fn hasEnabledExtensions(self: *const ExtensionBootstrap) bool {
        if (self.service) |service| return service.enabledDescriptions().len > 0;
        if (self.declarative) |catalog| return catalog.extensions.len > 0;
        return false;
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
    empty_identity: ?[]u8 = null,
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
        cwd_path: []const u8,
        paths: []const []const u8,
        folders: []const []const u8,
        reloading: bool,
        reload_state: *const ReloadState,
        size: tui.Size,
        log_service: ?log_module.ILogger,
    ) !void {
        self.* = .{ .allocator = allocator };
        errdefer self.deinit();

        if (folders.len == 0 and args.session == null) {
            var hash = std.hash.Wyhash.init(0);
            hash.update(cwd_path);
            for (paths) |path| {
                hash.update("\x00");
                hash.update(path);
            }
            self.empty_identity = try std.fmt.allocPrint(allocator, ".minecode-window-{x}", .{hash.final()});
        }
        self.identity = args.session orelse self.empty_identity;
        // External editors have no workspace memento, disk backups or saved
        // layout. Without a backup tracker the normal shutdown veto asks to save.
        self.workspace_profile = if (args.editor or args.pager) null else profile.user_data_dir;
        self.workspace_storage_path = if (self.workspace_profile) |dir| try workspaceStoragePath(allocator, io, dir, folders, self.identity) else null;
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

        const restored_editor_height = @max(size.height -| 2, 1);
        self.file_serializer = FileEditorSerializer.init(allocator, io, size.width, restored_editor_height);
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
        if (self.empty_identity) |value| self.allocator.free(value);
        self.* = .{ .allocator = self.allocator };
    }
};

fn openInitialEditors(
    allocator: Allocator,
    io: Io,
    args: *const NativeParsedArgs,
    workbench: *Workbench,
    files: []const []const u8,
    folders: []const []const u8,
    merge_request: ?MergeOperands,
    restored: bool,
    source: *?pager.Input,
    page: *?pager.Page,
    merge_session: *?*MergeEditorSession,
) !void {
    const diff_request: ?struct { original: []const u8, modified: []const u8 } =
        if (files.len == 2 and folders.len == 0) .{ .original = files[0], .modified = files[1] } else null;
    if (source.*) |*stream| {
        page.* = try pager.Page.open(allocator, io, stream, workbench.text_model_api, workbench.editor_api);
    } else if (!restored) {
        if (args.merge and merge_request != null) {
            try workbench.openPath(merge_request.?.result);
            if (workbench.findOpenInput(merge_request.?.result)) |file_input| {
                merge_session.* = try MergeEditorSession.create(
                    allocator,
                    io,
                    merge_request.?.base,
                    merge_request.?.input1,
                    merge_request.?.input2,
                    merge_request.?.result,
                    file_input.document,
                    workbench.configuration,
                );
                var status_buffer: [128]u8 = undefined;
                workbench.setStatusHint("{s}", .{merge_session.*.?.stateText(&status_buffer)});
            }
        } else if (args.diff and diff_request != null) {
            try workbench.openFileDiff(diff_request.?.original, diff_request.?.modified);
        } else {
            for (files) |path| {
                if (args.editor) {
                    try workbench.openPathWithOptions(path, .{ .pinned = true, .force_text = true });
                } else if (args.goto) {
                    try openGotoPath(allocator, workbench, path);
                } else {
                    try workbench.openPath(path);
                }
            }
        }
    }
}

pub fn runWindow(init: std.process.Init, allocator: std.mem.Allocator, args: *const NativeParsedArgs, profile: *const vscode_profile.Profile, paths: []const []const u8, installed_extensions: []const u8, executable_dir: []const u8, log_service: ?log_module.ILogger, reload_state: *const ReloadState, next_reload_state: *ReloadState, invocation: ?*native_window.EditorInvocation) !u8 {
    const io = init.io;
    var source = if (args.pager) try pager.Input.open(allocator, io) else null;
    if (args.pager and source == null) return 0;
    defer if (source) |*stream| stream.deinit(allocator, io);
    const startup_start_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const reloading = reload_state.part != null;
    var folders: std.ArrayList([]u8) = .empty;
    defer {
        for (folders.items) |folder| allocator.free(folder);
        folders.deinit(allocator);
    }
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(allocator);

    const cwd = Io.Dir.cwd();
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = cwd.realPath(io, &cwd_buffer) catch 0;
    const cwd_path = cwd_buffer[0..cwd_len];

    if (reloading) {
        for (reload_state.folders) |folder| try folders.append(allocator, try allocator.dupe(u8, folder));
    } else try classifyPaths(allocator, io, cwd_path, paths, &folders, &files);

    if (args.editor and folders.items.len != 0) return error.ExpectedFile;

    const merge_request: ?MergeOperands =
        if (files.items.len == 4 and folders.items.len == 0)
            .{ .input1 = files.items[0], .input2 = files.items[1], .base = files.items[2], .result = files.items[3] }
        else
            null;
    if (args.merge and merge_request != null) {
        const result_path = merge_request.?.result;
        if (cwd.statFile(io, result_path, .{}) catch null) |_| {} else {
            if (cwd.createFile(io, result_path, .{})) |file| {
                file.close(io);
            } else |_| {}
        }
    }

    var ext_bootstrap: ExtensionBootstrap = undefined;
    try ext_bootstrap.initInPlace(allocator, io, init.environ_map, profile, installed_extensions, folders.items, log_service, startup_start_ms);
    defer ext_bootstrap.deinit();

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
    // the terminal round-trip with local workbench initialization below.
    const probe_session = try terminal_session.startProbe();

    var session_boot: SessionBootstrap = undefined;
    try session_boot.initInPlace(allocator, io, args, profile, cwd_path, paths, folders.items, reloading, reload_state, size, log_service);
    defer session_boot.deinit();
    const startup_options = session_boot.workbenchOptions(
        profile,
        folders.items,
        reloading,
        reload_state,
        if (ext_bootstrap.declarative) |*decl_ext| decl_ext else null,
        args.pager,
    );

    var surface: ui.Window = undefined;
    try terminal_workbench.initUiWindow(&surface, allocator, size.width, size.height);
    defer surface.deinit();
    var workbench: *Workbench = undefined;
    var restored = false;
    if (reloading) {
        workbench = try startWorkbenchWithOptions(allocator, io, &surface, &.{}, .{ .data = reload_state.part, .registry = &session_boot.registry.? }, startup_options);
        restored = true;
    } else if (session_boot.session_path != null and (args.session != null or files.items.len == 0 or (session_boot.backup_service != null and session_boot.backup_service.?.backupCount() > 0))) {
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
        if (!args.pager and files.items.len == 0 and folders.items.len == 0 and !reloading and (session_boot.backup_service == null or session_boot.backup_service.?.backupCount() == 0)) {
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
    var extension_host: ?*extensions.Extensions = null;
    defer workbench.deinit();
    defer if (extension_host) |ext| {
        workbench.markers_controller.quickfix.clear();
        ext.deinit();
    };

    const probe_result = terminal_session.finishProbe(
        allocator,
        probe_session,
        ui.session.placeholderHint(init.environ_map),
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
    infoLog(log_service, "image protocol: {s} (graphics={} feature={})", .{
        @tagName(image_probe.capability),
        image_probe.graphics_ok,
        image_probe.feature_ok,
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
            try service.attachUpdateChecks(workbench.configuration_api, workbench.lifecycle_api, workbench.storage_api);
        }
        workbench.enableAsyncTokenization();
        workbench.enableLanguageFeatures() catch |err| report(log_service, "language features unavailable: {s}", .{@errorName(err)});
    }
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
            _ = try workbench.storage_api.on_will_save_state.listen(storage, LayoutStorage.onWillSaveState);
        } else |err| report(log_service, "layout restore failed: {s}", .{@errorName(err)});
    }
    if (reloading) {
        saved_layout = reload_state.layout;
        if (reload_state.layout_profile) |sizes| try workbench.layout.restorePartSizes(sizes);
    }
    try workbench.layout.initializeSidebarVisibility(saved_layout);
    if (ext_bootstrap.declarative) |*decl_ext| {
        workbench.registerThemeSources(decl_ext.themes) catch |err| {
            report(log_service, "extension themes unavailable: {s}", .{@errorName(err)});
        };
    }
    workbench.applyThemeSettings();
    infoLog(log_service, "startup: themes={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });
    var merge_session: ?*MergeEditorSession = null;
    defer if (merge_session) |value| value.deinit();
    var page: ?pager.Page = null;
    defer if (page) |*value| value.deinit();
    try openInitialEditors(allocator, io, args, workbench, files.items, folders.items, merge_request, restored, &source, &page, &merge_session);

    if (session_boot.backup_service) |*backups| {
        try recoverWorkingCopies(workbench.allocator, backups, &workbench.working_copy_service, workbench.editor_api, &session_boot.registry.?);
        session_boot.file_serializer.?.clearResolvedDocuments();
    }

    // Native Vim and Helix are compiled-in modal built-ins. Their runtimes
    // register Enable/Disable even while the startup settings are false.
    // Only one modal built-in may consume keys at a time; enabling either one
    // disables and persists the other off.
    const vim_runtime = try VimRuntime.init(allocator, workbench.builtin_host);
    defer vim_runtime.deinit();
    const helix_runtime = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer helix_runtime.deinit();
    vim_runtime.setOnEnable(.{ .context = helix_runtime, .on_enable = HelixRuntime.disableOnVimEnable });
    helix_runtime.setOnEnable(.{ .context = vim_runtime, .on_enable = VimRuntime.disableOnHelixEnable });

    const vim_enabled = if (workbench.configuration) |configuration|
        configuration.getBool("vim.enabled", false)
    else
        false;
    const helix_enabled = if (workbench.configuration) |configuration|
        configuration.getBool("helix.enabled", false)
    else
        false;
    if (helix_enabled) {
        if (vim_enabled) vim_runtime.setEnabledPersistent(false) catch {};
        try helix_runtime.enable();
        if (vim_enabled) {
            if (workbench.activeTab()) |tab| tab.editor.setMessage("Only one modal mode can be active; Helix takes precedence", .{});
        }
    } else if (vim_enabled) {
        try vim_runtime.enable();
    }
    infoLog(log_service, "startup: settings-modal={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });

    var session_writer: WindowSessionOnShutdown = undefined;
    if (session_boot.session_path) |path| {
        session_writer = .{ .allocator = workbench.allocator, .io = workbench.io, .part = workbench.part, .registry = &session_boot.registry.?, .path = path, .log = log_service, .report_err = reportText };
        _ = try workbench.core.on_will_shutdown.listen(&session_writer, WindowSessionOnShutdown.save);
        _ = try workbench.storage_api.on_will_save_state.listen(&session_writer, WindowSessionOnShutdown.onWillSaveState);
    }

    // Git contributes `operationInProgress` and other command preconditions.
    _ = workbench.ensureContextKeys() catch {};
    if (!args.pager) {
        try workbench.initSCM();
        try workbench.activateGitWithHelpers(.{
            .environ = init.minimal.environ,
            .map = init.environ_map,
            .editors = workbench.editor_api,
            .input = workbench.git_commands.quick_input,
        });
    }
    if (profile.user_data_dir) |user_data| workbench.setSidebarViewStorage(user_data) catch {};
    if (workbench.activeTab()) |active| {
        try active.ensureControllers();
    }
    infoLog(log_service, "startup: workspace-git={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });

    const proposal_policy: @import("../services/extensions/common/extensionHostManager.zig").ProposalPolicy = .{
        .enabled_extensions = args.proposedApiIds(),
        .enable_all = args.enablesAllProposedApi(),
    };
    var fallback_ext_start: ?*extensions.Extensions.AsyncStart = null;
    defer if (fallback_ext_start) |pending| pending.cancel();
    const HostRuntime = @import("./extensionHostRuntime.zig").ExtensionHostRuntime;
    var extension_runtime: ?HostRuntime = null;
    defer if (extension_runtime) |*runtime| runtime.detach();
    const ExtStartLog = struct {
        log: ?log_module.ILogger,
        io: Io,
        start_ms: i64,
        host_slot: *?*extensions.Extensions,
        fallback_slot: *?*extensions.Extensions.AsyncStart,
        fn onRuntimeStatus(ctx: ?*anyopaque, started: bool, err: ?anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(ctx orelse return));
            if (started) {
                infoLog(self.log, "startup: extension-host-ready={d}ms", .{
                    std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - self.start_ms,
                });
            } else if (err) |e| {
                report(self.log, "extension host disabled: {s}", .{@errorName(e)});
            }
        }
        fn onFallbackComplete(ctx: *anyopaque, started: ?*extensions.Extensions, err: ?anyerror) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.fallback_slot.* = null;
            if (started) |host| {
                self.host_slot.* = host;
                infoLog(self.log, "startup: extension-host-ready={d}ms", .{
                    std.Io.Timestamp.now(self.io, .awake).toMilliseconds() - self.start_ms,
                });
            } else if (err) |e| {
                report(self.log, "extension host disabled: {s}", .{@errorName(e)});
            }
        }
    };
    var ext_start_log: ExtStartLog = .{
        .log = log_service,
        .io = io,
        .start_ms = startup_start_ms,
        .host_slot = &extension_host,
        .fallback_slot = &fallback_ext_start,
    };

    const has_enabled_extensions = ext_bootstrap.hasEnabledExtensions();
    const host_script_path = try std.fs.path.join(allocator, &.{ runtime_dir, "extensionHost.mjs" });
    defer allocator.free(host_script_path);
    const host_bundle_exists = if (std.Io.Dir.cwd().access(io, host_script_path, .{})) |_| true else |_| false;

    if (args.pager) {
        // The built-in modal runtimes above own pager input. No Node host.
    } else if (!has_enabled_extensions) {
        infoLog(log_service, "extension host disabled: no enabled extensions installed", .{});
        if (ext_bootstrap.service) |service| if (profile.user_data_dir) |data_dir| {
            extension_runtime = .{ .runtime_host = workbench.extensionHostRuntimeHost(), .service = service, .host = &extension_host, .user_data_dir = data_dir, .runtime_dir = runtime_dir, .proposal_policy = proposal_policy };
            try extension_runtime.?.attach();
        };
    } else if (profile.user_data_dir == null) {
        infoLog(log_service, "extension host disabled: no user data directory", .{});
    } else if (!host_bundle_exists) {
        report(log_service, "extension host disabled: installed extensionHost.mjs is missing; run `zig build host` (details in README)", .{});
    } else {
        const user_data_dir = profile.user_data_dir.?;
        std.Io.Dir.cwd().createDirPath(io, user_data_dir) catch {};
        const abstract_extensions = @import("../services/extensions/common/abstractExtensionService.zig");
        const extension_paths = if (ext_bootstrap.service) |service|
            try abstract_extensions.resolveEnabledPaths(allocator, io, service.enabledDescriptions(), runtime_dir)
        else
            try abstract_extensions.resolveCatalogPaths(allocator, io, ext_bootstrap.declarative.?.extensions, runtime_dir);
        defer abstract_extensions.freePaths(allocator, extension_paths);
        if (ext_bootstrap.service) |service| {
            extension_runtime = .{ .runtime_host = workbench.extensionHostRuntimeHost(), .service = service, .host = &extension_host, .user_data_dir = user_data_dir, .runtime_dir = runtime_dir, .proposal_policy = proposal_policy };
            try extension_runtime.?.attach();
            extension_runtime.?.startAsync(extension_paths, &ext_start_log, ExtStartLog.onRuntimeStatus) catch |err| {
                report(log_service, "extension host disabled: {s}", .{@errorName(err)});
            };
        } else {
            fallback_ext_start = extensions.Extensions.AsyncStart.start(
                allocator,
                io,
                workbench.extensionHostServices(),
                extension_paths,
                user_data_dir,
                runtime_dir,
                proposal_policy,
                &ext_start_log,
                ExtStartLog.onFallbackComplete,
            ) catch |err| blk: {
                report(log_service, "extension host disabled: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
    }
    infoLog(log_service, "startup: extension-host={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });

    var needs_render = false;
    var terminal_host = try TerminalHostLoop.init(workbench, out, probe_result.leftover, null);
    try terminal_host.attachReadiness();
    defer terminal_host.deinit();
    terminal_host.setKeyboard(keyboard);
    terminal_host.scheduleFrames(&needs_render);

    try tui.hideCursor(out);
    defer tui.showCursor(out) catch {};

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
    var wait_window: native_window.WaitWindow = undefined;
    const wait_invocation = if (page) |*value| &value.invocation else invocation;
    if (wait_invocation) |value| try wait_window.trackClosedWaitFiles(value, allocator, io, &workbench.window_events, &workbench.editor_api, &workbench.working_copy_service, workbench.dialog_api, workbench.host_api);
    defer if (wait_invocation != null) wait_window.deinit();
    if (workbench.activeTab() == null) workbench.focusSidebar();
    infoLog(log_service, "workbench ready: {d} tab(s)", .{workbench.tabCount()});
    try terminal_host.renderFirst();
    infoLog(log_service, "startup: first-frame={d}ms active-editor-wraps={d}", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
        if (workbench.activeTab()) |active| active.editor.view_lines.rebuildAllCount() else 0,
    });

    if (reloading) infoLog(log_service, "window reloaded", .{});
    const outline_models = try workbench.instantiation.invokeFunction(@import("../../editor/contrib/documentSymbols/browser/outlineModel.zig").getOutlineModelService, .{});
    outline_models.attachWindow(&workbench.window_events);
    // The native host closes only after the lifecycle reports that every
    // veto and will-shutdown joiner is done, exactly like Electron closes the
    // window after the renderer acknowledges `onWillUnload`.
    var shutdown_exit = ShutdownExit{};
    _ = try workbench.core.on_did_shutdown.listen(&shutdown_exit, ShutdownExit.onDidShutdown);
    var delivery = InputDelivery{
        .workbench = workbench,
        .merge_session = merge_session,
        .extension_host = &extension_host,
        .vim_runtime = vim_runtime,
        .helix_runtime = helix_runtime,
        .shutdown = &shutdown_exit,
        .needs_render = &needs_render,
        .failure = &terminal_host.failure,
    };
    var suspend_host = terminal_workbench.SuspendHost{
        .terminal_session = &terminal_session,
        .workbench = workbench,
        .terminal_host = &terminal_host,
        .needs_render = &needs_render,
    };
    workbench.setSuspendHandler(.{ .context = &suspend_host, .run = terminal_workbench.suspendToBackground });
    defer workbench.setSuspendHandler(null);
    if (page) |*value| try value.start(.stdin(), &workbench.window_events, &terminal_host.failure);
    defer if (page) |*value| value.stop();
    defer workbench.window_events.joinHandlers();
    while (true) {
        const now_ms = time_compat.milliTimestamp(workbench.async_io);
        if (try workbench.window_events.dispatchChecked(now_ms)) needs_render = true;
        if (terminal_host.failure) |err| return err;
        if (shutdown_exit.requested) return finishWindow(workbench.lifecycle.shutdown_reason, workbench.workspace, workbench.working_copy_backups, workbench.layout, workbench.part, &session_boot.registry.?, next_reload_state, allocator);
        var timeout = workbench.window_events.nextTimeout(now_ms, 250);
        timeout = restore_timer.nextTimeout(timeout);
        const polled = try terminal_host.wait(if (needs_render) 0 else timeout);
        if (terminal_host.failure) |err| return err;
        if (shutdown_exit.requested) return finishWindow(workbench.lifecycle.shutdown_reason, workbench.workspace, workbench.working_copy_backups, workbench.layout, workbench.part, &session_boot.registry.?, next_reload_state, allocator);
        if (polled.redraw) needs_render = true;
        const ready = polled.input or terminal_host.hasBufferedInput();
        if (restore_timer.callback != null) try workbench.window_events.dispatchEvent(InputDelivery.restore, .{ &delivery, &restore_timer, !ready and !needs_render });
        if (try tui.resizedSize()) |new_size| try workbench.window_events.dispatchEvent(TerminalHostLoop.resize, .{ &terminal_host, new_size });

        if (ready) {
            const batch = try terminal_host.readEvents(polled.input);
            var events = batch.items;
            defer events.deinit(allocator);
            for (events.items) |item| {
                try delivery.dispatch(item, now_ms);
                if (terminal_host.failure != null or shutdown_exit.requested) break;
            }
            terminal_host.consume(batch.consumed);
            needs_render = true;
        }
        if (terminal_host.failure) |err| return err;
        if (shutdown_exit.requested) return finishWindow(workbench.lifecycle.shutdown_reason, workbench.workspace, workbench.working_copy_backups, workbench.layout, workbench.part, &session_boot.registry.?, next_reload_state, allocator);
        if (needs_render) {
            if (!ready or delivery.refresh_editor) {
                if (workbench.activeTab()) |current| try current.refresh();
            }
            delivery.refresh_editor = false;
            needs_render = false;
            try terminal_host.render();
        }
    }
}

const InputDelivery = struct {
    workbench: *Workbench,
    merge_session: ?*MergeEditorSession,
    extension_host: *?*extensions.Extensions,
    vim_runtime: *VimRuntime,
    helix_runtime: *HelixRuntime,
    shutdown: *ShutdownExit,
    needs_render: *bool,
    refresh_editor: bool = false,
    failure: *?anyerror,
    click_tracker: ui.ClickTracker = .{},

    fn restore(self: *InputDelivery, timer: *@import("../../base/common/async.zig").WindowTimer, idle: bool) void {
        timer.dispatch(idle) catch |err| {
            self.failure.* = err;
        };
    }

    fn quit(self: *InputDelivery) void {
        self.shutdown.requested = true;
    }

    fn dispatch(self: *InputDelivery, decoded: input.Item, now_ms: i64) !void {
        var item = decoded;
        if (item == .key and item.key.key == .text)
            item.key.key.text = try self.workbench.allocator.dupe(u8, item.key.key.text);
        errdefer if (item == .key and item.key.key == .text) self.workbench.allocator.free(item.key.key.text);
        try self.workbench.window_events.dispatchEvent(handle, .{ self, item, now_ms });
    }

    fn handle(self: *InputDelivery, decoded: input.Item, now_ms: i64) void {
        defer if (decoded == .key and decoded.key.key == .text) self.workbench.allocator.free(decoded.key.key.text);
        var item = decoded;
        if (item == .mouse) self.click_tracker.stamp(now_ms, &item.mouse);
        var context = @import("../../base/common/windowDispatch.zig").Queue.InputContext{ .source = switch (item) {
            .key => .keyboard,
            .mouse => .mouse,
            .focus => null,
        } };
        const scheduler = &self.workbench.async_io_state;
        scheduler.setEventContext(&context);
        defer scheduler.setEventContext(null);
        self.route(&item, now_ms) catch |err| {
            self.failure.* = err;
        };
        self.needs_render.* = true;
    }

    const HintClickContext = struct {
        delivery: *InputDelivery,
        now_ms: i64,
    };

    fn applyHintAction(self: *InputDelivery, action: @import("../contrib/hints/browser/focusHints.zig").Action, now_ms: i64) anyerror!void {
        var context = HintClickContext{ .delivery = self, .now_ms = now_ms };
        try self.workbench.applyHintAction(action, .{ .context = &context, .dispatch = dispatchHintClick });
    }

    fn dispatchHintClick(context: *anyopaque, x: usize, y: usize) anyerror!void {
        const click_context: *HintClickContext = @ptrCast(@alignCast(context));
        try click_context.delivery.clickHintPoint(x, y, click_context.now_ms);
    }

    fn clickHintPoint(self: *InputDelivery, x: usize, y: usize, now_ms: i64) anyerror!void {
        var down_item = input.Item{ .mouse = .{ .kind = .down, .x = x, .y = y, .button = .left } };
        try self.route(&down_item, now_ms);
        var up_item = input.Item{ .mouse = .{ .kind = .up, .x = x, .y = y, .button = .left } };
        try self.route(&up_item, now_ms);
    }

    fn route(self: *InputDelivery, item: *input.Item, now_ms: i64) !void {
        const workbench = self.workbench;
        var refresh_editor = true;
        defer if (refresh_editor) {
            self.refresh_editor = true;
        };
        switch (item.*) {
            .focus => |focused| {
                if (!focused) self.click_tracker.reset();
                try workbench.host_service.setFocus(focused);
            },
            .key => |*event| {
                if (event.key == .escape and workbench.editor_drop_target.cancelEditorDrag()) {
                    self.needs_render.* = true;
                    return;
                }
                if (event.key == .escape and workbench.panel_part.dragActive()) {
                    workbench.panel_part.cancelDrag();
                    self.needs_render.* = true;
                    return;
                }
                // Merge editor commands are active while the merge result
                // tab is the launch session. They precede normal key
                // dispatch so F7/F8/Alt+1/Alt+2 cannot be consumed as text.
                if (self.merge_session) |merge| {
                    if (merge.handleKey(event.*)) {
                        var status_buffer: [128]u8 = undefined;
                        workbench.setStatusHint("{s}", .{merge.stateText(&status_buffer)});
                        self.needs_render.* = true;
                        return;
                    }
                }
                // The save confirmation is modal: it owns every key,
                // including the global quit shortcut.
                if (terminal_workbench.handleDialogKey(workbench, event)) return;
                if (workbench.context_menu_service.handleKey(event)) return;
                if (try terminal_workbench.handleBreadcrumbPopupKey(workbench, event)) return;
                if (workbench.accessible_view.visible() and !workbench.quick_access.isOpen()) {
                    if (event.key != .escape and try terminal_workbench.handleGlobalKey(workbench, event)) return;
                    if (try workbench.accessible_view.handleKey(event)) return;
                }
                // A mounted extension input owns editing and submission, even
                // for keys also bound by the workbench or the editor.
                const modal_host = self.helix_runtime.host orelse self.vim_runtime.host;
                if (!workbench.quick_access.isOpen() and workbench.statusbar.main_part.activeInput() != null) {
                    if (modal_host) |host| {
                        _ = host.dispatchKey(event);
                        self.needs_render.* = true;
                        return;
                    }
                }
                if (try terminal_workbench.handleQuitKeybinding(workbench, event)) return;
                workbench.statusbar.main_part.clearHover();
                const inline_completions = if (self.extension_host.*) |ext| &ext.inline_completions else null;
                if (try handleQuickInputOrInlineCompletionKey(workbench, inline_completions, event, self.needs_render)) return;
                if (workbench.dispatchFocusedDomKey(event)) {
                    if (workbench.takeHintAction()) |action| try self.applyHintAction(action, now_ms);
                    self.needs_render.* = true;
                    return;
                }
                if (try workbench.handleFocusHintsShortcut(event)) {
                    self.needs_render.* = true;
                    return;
                }
                if (workbench.core.notification_controller) |controller| if (controller.handleKey(event)) return;
                if (workbench.handleTabFocus(event)) return;
                if (try terminal_workbench.handleTerminalKey(workbench, event)) return;
                if (try terminal_workbench.handlePanelKey(workbench, event)) return;
                if (try terminal_workbench.handleSidebarKey(workbench, event)) {
                    refresh_editor = false;
                    return;
                }
                if (try terminal_workbench.handleStatusbarKey(workbench, event)) return;
                if (terminal_workbench.handleSearchEditorKey(workbench, event)) {
                    self.needs_render.* = true;
                    return;
                }

                if (modal_host) |host| {
                    const editor_focused = workbench.focus == .editor;
                    const normal_tab = if (workbench.activeTab()) |tab| !tab.isDiff() and !tab.isImage() and tab.registered_pane == null and tab.markdown_preview == null and tab.terminal_control == null else false;
                    if (!workbench.is_pasting and editor_focused and normal_tab and
                        dispatchExtensionKey(workbench, host, event))
                    {
                        self.needs_render.* = true;
                        return;
                    }
                }
                if (try terminal_workbench.handleGlobalKey(workbench, event)) return;

                if (try terminal_workbench.handleBreadcrumbsKey(workbench, event)) return;
                if (terminal_workbench.handleWatermarkKey(workbench, event)) return;

                const current = workbench.activeTab() orelse return;
                if (current.registered_pane) |pane| {
                    if (try pane.key(pane.context, event)) self.needs_render.* = true;
                    return;
                }
                if (terminal_markdown_preview.fromTab(current)) |preview| {
                    try preview.handleKey(event, workbench.clipboard_api);
                    return;
                }
                if (current.isImage()) {
                    switch (@import("../contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(current).?.handleKey(event)) {
                        .changed => {
                            self.needs_render.* = true;
                        },
                        .open_text => {
                            try @import("../contrib/mediaPreview/browser/mediaPreviewActions.zig").reopenActiveImageAsText(workbench.editor_api);
                            self.needs_render.* = true;
                        },
                        .none => {},
                    }
                    return;
                }
                if (current.isDiff() or current.isMultiDiff()) {
                    if (current.handleDiffKey(event)) self.needs_render.* = true;
                    return;
                }
                if (try current.handleEditorKey(event, &workbench.is_pasting, now_ms, null)) return self.quit();
            },
            .mouse => |*event| {
                if (event.kind == .wheel and workbench.handleHintScroll()) {
                    self.needs_render.* = true;
                    return;
                }
                switch (event.kind) {
                    .down => workbench.window_events.fireWindowEvent(.pointer_down),
                    .up, .click, .dblclick => workbench.window_events.fireWindowEvent(.pointer_up),
                    else => {},
                }
                // Deliver captured window gestures before any pane or
                // overlay performs local hit testing. The owner consumes
                // window coordinates just like a browser window listener.
                const pointer_captured = workbench.window_events.beginPointerInput(.{
                    .kind = switch (event.kind) {
                        .down => .down,
                        .move => .move,
                        .up => .up,
                        .click => .click,
                        .dblclick => .click,
                        .wheel => .wheel,
                    },
                    .x = event.x,
                    .y = event.y,
                });
                defer workbench.window_events.endPointerInput();
                if (pointer_captured) {
                    self.needs_render.* = true;
                    return;
                }
                // Only motion re-resolves the whole workbench: a press or
                // release keeps the shape the last move established, so a
                // click on a row does not flicker back to the arrow.
                var entered_editor = false;
                defer if (event.kind == .move and !entered_editor) {
                    if (workbench.activeTab()) |active| if (active.isMultiDiff()) active.hideEditorHovers();
                };
                if (event.kind == .move) terminal_workbench.beginMousePointer(workbench);
                if (terminal_workbench.handleCapturedMouse(workbench, event)) return;
                if (terminal_workbench.handleDialogMouse(workbench, event)) return;
                if (workbench.context_menu_service.handleMouse(event, &workbench.pointer)) return;
                if (terminal_workbench.handleBreadcrumbPopupMouse(workbench, event)) return;
                if (!workbench.quick_access.isOpen() and try workbench.accessible_view.handleMouse(event, &workbench.pointer)) return;
                const statusbar = workbench.statusbar.main_part;
                if (event.kind == .down and statusbar.activeInput() != null and statusbar.inputAt(event.x, event.y) == null) {
                    if (self.helix_runtime.host orelse self.vim_runtime.host) |host| host.resetKeyInput();
                }
                if (terminal_workbench.handleTabDragMouse(workbench, event)) return;
                if (terminal_workbench.handlePanelDragMouse(workbench, event)) return;
                if (terminal_workbench.handleQuickAccessMouse(workbench, event)) return;
                if (try terminal_workbench.handleOverlayMouse(workbench, event)) return;
                if (workbench.core.notification_controller) |controller| if (controller.handleMouse(event)) return;
                if (workbench.part.modal.view != null) {
                    if (try terminal_workbench.handleModalEditorMouse(workbench, event)) {
                        self.needs_render.* = true;
                        return;
                    }
                } else {
                    if (terminal_workbench.handleTitlebarMouse(workbench, event)) return;
                    if (terminal_workbench.handleSashMouse(workbench, event)) return;
                    if (terminal_workbench.handleStatusbarMouse(workbench, event)) return;
                    if (terminal_workbench.handlePanelMouse(workbench, event)) return;
                    if (terminal_workbench.handleSidebarMouse(workbench, event)) {
                        refresh_editor = false;
                        return;
                    }
                    if (terminal_workbench.handleTabMouse(workbench, event)) return;
                    if (terminal_workbench.handleTerminalMouse(workbench, event)) return;
                    if (terminal_workbench.handleSearchEditorMouse(workbench, event)) {
                        self.needs_render.* = true;
                        return;
                    }
                }

                // The editor pane resolves text/pointer/resize shapes from
                // the surface's style tree before the event is routed.
                terminal_workbench.updateMousePointer(workbench, event.*);
                var target = terminal_workbench.editorMouseEvent(workbench, event.*) orelse return;
                entered_editor = true;
                const current = target.tab;
                const adjusted = &target.event;
                if (current.registered_pane) |pane| {
                    if (event.kind == .down) workbench.focusEditor();
                    if (try pane.mouse(pane.context, adjusted)) self.needs_render.* = true;
                    return;
                }
                if (current.isImage()) {
                    const focus_gained = workbench.focus != .editor;
                    if (event.kind == .down) workbench.focusEditor();
                    switch (@import("../contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(current).?.handleMouse(adjusted, focus_gained)) {
                        .changed => {
                            self.needs_render.* = true;
                        },
                        .open_text => {
                            try @import("../contrib/mediaPreview/browser/mediaPreviewActions.zig").reopenActiveImageAsText(workbench.editor_api);
                            self.needs_render.* = true;
                        },
                        .none => {},
                    }
                    return;
                }
                if (event.kind == .down) {
                    workbench.focusEditor();
                    const modal_host = self.helix_runtime.host orelse self.vim_runtime.host;
                    if (modal_host) |host| host.resetKeyInput();
                }
                if (terminal_markdown_preview.fromTab(current)) |preview| {
                    if (preview.handleMouse(adjusted)) |click| {
                        workbench.markdown_previews.handlePreviewClick(current, click) catch |err|
                            workbench.setStatusHint("Cannot open link: {s}", .{@errorName(err)});
                    }
                    if (event.kind == .move) workbench.leaveEditorHover();
                    self.needs_render.* = true;
                    return;
                }
                if (current.isDiff() or current.isMultiDiff()) {
                    if (current.handleDiffMouse(adjusted) catch false) self.needs_render.* = true;
                    return;
                }
                try current.ensureControllers();
                _ = @import("../../editor/contrib/editorInputActions.zig").handleMouseEvent(
                    View.nativeView(current.view),
                    null,
                    null,
                    current.editor,
                    adjusted,
                ) catch |err| blk: {
                    current.editor.setMessage("mouse failed: {s}", .{@errorName(err)});
                    break :blk false;
                };
                // Deliver the click/drag caret change before the next key
                // reaches an extension that follows the selection.
                if (self.extension_host.*) |ext| {
                    if (ext.pump()) self.needs_render.* = true;
                }
            },
        }
    }
};

/// Quick Input owns keyboard focus while its overlay is visible. The
/// remembered workbench part is only restored when it closes; in particular
/// an empty editor group is not a focused code editor. Inline suggestions
/// handle only editor-scoped Tab/Escape (as in the upstream keybindings).
pub fn handleQuickInputOrInlineCompletionKey(workbench: *Workbench, inline_completions: anytype, event: *ui.KeyEvent, needs_render: *bool) !bool {
    if (try terminal_workbench.handleQuickAccessKey(workbench, event)) return true;

    const completions = inline_completions orelse return false;
    if (workbench.is_pasting or event.mods.ctrl or event.mods.alt) return false;
    if (event.key != .tab and event.key != .escape) return false;
    const tab = workbench.activeTab() orelse return false;
    if (!tab.view.isFocused() or !tab.view.hasEditorFocus()) return false;
    const suggest_open = tab.editor.snippet_state.in_snippet_mode or (if (tab.editor.getInstantiatedContribution(SuggestController)) |suggest| suggest.isOpen() else false);
    if (suggest_open) return false;

    if (event.key == .tab) {
        if (!tab.view.ghost_text.isVisible() or !try completions.handleTab()) return false;
    } else {
        // A model version change can invalidate the painted edit before the
        // user rejects it; the provider must still receive the rejection.
        if (!tab.view.ghost_text.isVisible() and !completions.hasSuggestion()) return false;
        completions.dismiss();
    }
    needs_render.* = true;
    return true;
}

/// Routes one editor keydown through the built-in extension key handler.
///
/// Upstream's text area fires `CodeEditorWidget.onKeyDown` to the editor
/// contributions before keybinding dispatch. In the TUI the extension key
/// handler is that dispatch step, so the hover contribution must observe the
/// key first: a Vim cursor motion then dismisses a hover opened with `gh`
/// instead of leaving it behind. A focused editor widget (hover, find, suggest,
/// sticky scroll) owns the keyboard, so the extension handler is skipped and
/// the key falls through to the view's focused-node dispatch.
///
/// Returns true when the extension consumed the key.
pub fn dispatchExtensionKey(workbench: *Workbench, host: anytype, event: *ui.KeyEvent) bool {
    if (workbench.activeTab()) |tab| if (tab.multi_diff != null) {
        const diff = tab.activeDiffWidget() orelse return false;
        const view = diff.focusedView();
        if (diff.accessible_viewer.visible() or !view.isFocused() or !view.hasEditorFocus()) return false;
        diff.focusedEditor().onBeforeInteractionEvent();
        if (!host.dispatchKey(event)) return false;
        if (workbench.activeTab() == tab) {
            if (tab.multi_diff) |multi| multi.widget.impl.syncScrollAfterInput() catch {};
        }
        return true;
    };
    if (workbench.notifyEditorKeyDown(event)) return false;
    return host.dispatchKey(event);
}
