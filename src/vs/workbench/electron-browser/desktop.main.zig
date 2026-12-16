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
const storage = @import("../../platform/storage/common/storage.zig");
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
    var services = try @import("../workbench.desktop.main.zig").createServices(allocator);
    defer services.deinit();
    const workbench = try Window.init(
        allocator,
        io,
        @import("../../editor/standalone/browser/terminalEditorView.zig").View.createWorkbenchHandle,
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

        pub fn onWillSaveState(_: storage.IWillSaveStateEvent, self: *@This()) !void {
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
    return storage.workspaceStatePath(allocator, io, profile, workspace_folders.items, session_path, "state.vscdb");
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

const bootstrap = @import("desktopBootstrap.zig");
pub const runWindowFromLauncher = bootstrap.runWindowFromLauncher;
pub const runWindow = bootstrap.runWindow;
pub const startWorkbench = bootstrap.startWorkbench;
pub const startWorkbenchWithOptions = bootstrap.startWorkbenchWithOptions;
pub const handleQuickInputOrInlineCompletionKey = bootstrap.handleQuickInputOrInlineCompletionKey;
pub const dispatchExtensionKey = bootstrap.dispatchExtensionKey;
