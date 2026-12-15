const pager = @import("../vs/workbench/contrib/files/browser/pager.zig");
const std = @import("std");
const terminal_markdown_preview = @import("../extensions/markdown-language-features/src/preview/previewTerminal.zig");
const word_character_classifier = @import("../vs/editor/common/core/wordCharacterClassifier.zig");
const builtin = @import("builtin");
const Io = std.Io;
const ui = @import("ui");
const tui = ui.tty;
const input = ui.input;
const vscode_profile = @import("../vs/platform/environment/node/userDataPath.zig");
const Editor = @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const SuggestController = @import("../vs/editor/contrib/suggest/browser/suggestController.zig").SuggestController;
const desktop_main = @import("../vs/workbench/electron-browser/desktop.main.zig");
const View = @import("../vs/editor/standalone/browser/terminalEditorView.zig").View;
const terminal_workbench = @import("workbench.zig");
const TerminalHostLoop = terminal_workbench.TerminalHostLoop;
const Workbench = terminal_workbench.TerminalWorkbench;
const extensions = @import("../vs/workbench/api/browser/extensionHostAdapter.zig");
const extensions_registry = @import("../vs/workbench/services/extensions/common/extensionsRegistry.zig");
const ExtensionStateStorage = @import("../vs/workbench/services/storage/browser/extensionStateStorage.zig").ExtensionStateStorage;
const ExtensionEnablementService = @import("../vs/workbench/services/extensionManagement/browser/extensionEnablementService.zig").ExtensionEnablementService;
const ExtensionsWorkbenchService = @import("../vs/workbench/contrib/extensions/browser/extensionsWorkbenchService.zig").ExtensionsWorkbenchService;
const VimRuntime = @import("../extensions/vim/src/vimRuntime.zig").VimRuntime;
const HelixRuntime = @import("../extensions/helix/src/helixRuntime.zig").HelixRuntime;
const session = @import("../vs/workbench/browser/parts/editor/editorSession.zig");
const FileEditorSerializer = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer;
const ImagePreviewEditorInput = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInput;
const ImagePreviewEditorInputSerializer = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInputSerializer;
const FileEditorInput = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const factory_registry = @import("../vs/workbench/common/editor/editorFactory.zig");
const EditorFactoryRegistry = factory_registry.EditorFactoryRegistry;
const time_compat = @import("../vs/base/common/timeCompat.zig");
const log_module = @import("../vs/platform/log/common/log.zig");
const native_window = @import("../vs/workbench/electron-browser/window.zig");
const MergeEditorSession = @import("../vs/workbench/contrib/mergeEditor/browser/mergeEditorSession.zig").MergeEditorSession;

const reload_status = desktop_main.reload_status;
const ReloadState = desktop_main.ReloadState;
const ShutdownExit = desktop_main.ShutdownExit;
const SessionOnShutdown = desktop_main.SessionOnShutdown(std.meta.Child(@FieldType(Workbench, "part")));

const process_log = @import("../vs/platform/log/common/processLog.zig");
const report = process_log.report;
const reportText = process_log.reportText;
const infoLog = process_log.infoLog;

/// Mirrors the previous `std.debug.print` error reporting, now also written to
/// the main log file. While the alternate screen is active the message goes to
/// the log only: a direct stderr write would paint over the cell grid.
pub fn startWorkbench(allocator: std.mem.Allocator, io: std.Io, surface: *ui.Window, paths: []const []const u8, previous: ?Workbench.PreviousState) !*Workbench {
    return startWorkbenchWithOptions(allocator, io, surface, paths, previous, .{});
}

pub fn startWorkbenchWithOptions(allocator: std.mem.Allocator, io: std.Io, surface: *ui.Window, paths: []const []const u8, previous: ?Workbench.PreviousState, options: @import("./workbenchWindow.zig").IWorkbenchOptions) !*Workbench {
    return desktop_main.createWorkbench(Workbench, allocator, io, surface, paths, previous, options);
}

fn runWindowFromLauncher(
    _: ?*anyopaque,
    window_init: std.process.Init,
    allocator: std.mem.Allocator,
    args: *const @import("../vs/platform/environment/common/argv.zig").NativeParsedArgs,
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

/// Native window launcher supplied to the electron-main application owner.
pub const launcher: @import("../vs/code/electron-main/app.zig").Launcher = .{
    .run_window = runWindowFromLauncher,
};

const BackupService = @import("../vs/workbench/services/workingCopy/common/workingCopyBackupService.zig").WorkingCopyBackupService;

pub fn runWindow(init: std.process.Init, allocator: std.mem.Allocator, args: *const @import("../vs/platform/environment/common/argv.zig").NativeParsedArgs, profile: *const vscode_profile.Profile, paths: []const []const u8, installed_extensions: []const u8, executable_dir: []const u8, log_service: ?log_module.ILogger, reload_state: *const ReloadState, next_reload_state: *ReloadState, invocation: ?*native_window.EditorInvocation) !u8 {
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
    } else try desktop_main.classifyPaths(allocator, io, cwd_path, paths, &folders, &files);

    if (args.editor and folders.items.len != 0) return error.ExpectedFile;

    const merge_request: ?struct { input1: []const u8, input2: []const u8, base: []const u8, result: []const u8 } =
        if (files.items.len == 4 and folders.items.len == 0)
            .{ .input1 = files.items[0], .input2 = files.items[1], .base = files.items[2], .result = files.items[3] }
        else
            null;
    if (args.merge and merge_request != null) {
        // The workspace merge mode opens the result resource and rewrites it
        // from the model; VS Code requires the file to exist, so a missing
        // result operand is created empty first.
        const result_path = merge_request.?.result;
        if (cwd.statFile(io, result_path, .{}) catch null) |_| {} else {
            if (cwd.createFile(io, result_path, .{})) |file| {
                file.close(io);
            } else |_| {}
        }
    }

    // Extension inventory: installed built-ins plus the effective VS Code
    // extensions directory. The scanner owns the manifests; the enablement
    // service persists the disabled ids in the profile's global storage.
    var extension_state_storage: ?ExtensionStateStorage = null;
    if (profile.user_data_dir) |dir| {
        extension_state_storage = ExtensionStateStorage.init(allocator, io, dir) catch |err| blk: {
            report(log_service, "extension state storage unavailable: {s}", .{@errorName(err)});
            break :blk null;
        };
    }
    defer if (extension_state_storage) |*storage| storage.deinit();
    const extension_enablement: ?*ExtensionEnablementService = ExtensionEnablementService.init(
        allocator,
        if (extension_state_storage) |*storage| storage.store() else null,
    ) catch |err| blk: {
        report(log_service, "extension enablement unavailable: {s}", .{@errorName(err)});
        break :blk null;
    };
    defer if (extension_enablement) |service| service.deinit();
    var extension_service: ?*ExtensionsWorkbenchService = null;
    if (extension_enablement) |enablement| {
        try enablement.configureWorkspaceStorage(io, profile.user_data_dir);
        const initial_workspace = try @import("../vs/workbench/services/workspaces/common/workspaceContextService.zig").WorkspaceContextService.initWithFolders(allocator, "workspace", folders.items);
        defer initial_workspace.deinit();
        _ = try enablement.setWorkspace(initial_workspace.getWorkspace());
        extension_service = ExtensionsWorkbenchService.init(allocator, io, .{
            .system_location = installed_extensions,
            .user_location = profile.extensions_dir,
            .enablement = enablement,
            .gallery_url = init.environ_map.get("MINECODE_EXTENSION_GALLERY_URL") orelse @import("../vs/platform/product/common/product.zig").extension_gallery_service_url,
        }) catch |err| blk: {
            report(log_service, "extension scan failed: {s}", .{@errorName(err)});
            break :blk null;
        };
    }
    defer if (extension_service) |service| service.deinit();
    if (extension_service) |service| {
        infoLog(log_service, "extensions: system={d} user={d} total={d} enabled={d} disabled={d} ({d}ms)", .{
            service.systemExtensions().len,
            service.userExtensions().len,
            service.queryLocal().len,
            service.enabledDescriptions().len,
            service.queryLocal().len - service.enabledDescriptions().len,
            std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
        });
    }

    var declarative: ?extensions_registry.Registry = if (extension_service) |service|
        service.scanDeclarative(folders.items) catch |err| blk: {
            report(log_service, "extension contribution scan failed: {s}", .{@errorName(err)});
            break :blk null;
        }
    else
        extensions_registry.scan(allocator, io, &.{installed_extensions}) catch |err| blk: {
            report(log_service, "built-in extension scan failed: {s}", .{@errorName(err)});
            break :blk null;
        };
    defer if (declarative) |*registry| registry.deinit();
    const tokenizer = @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig");
    if (declarative) |*registry| tokenizer.setGrammarCatalog(registry.grammars);
    defer tokenizer.setGrammarCatalog(&.{});
    infoLog(log_service, "startup: declarative-scan={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });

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

    // Give file-only windows a stable identity even without --session.
    var empty_identity: ?[]u8 = null;
    defer if (empty_identity) |value| allocator.free(value);
    if (folders.items.len == 0 and args.session == null) {
        var hash = std.hash.Wyhash.init(0);
        hash.update(cwd_path);
        for (paths) |path| {
            hash.update("\x00");
            hash.update(path);
        }
        empty_identity = try std.fmt.allocPrint(allocator, ".minecode-window-{x}", .{hash.final()});
    }
    const identity = args.session orelse empty_identity;
    // External editors have no workspace memento, disk backups or saved
    // layout. Without a backup tracker the normal shutdown veto asks to save.
    const workspace_profile = if (args.editor or args.pager) null else profile.user_data_dir;
    const workspace_storage_path = if (workspace_profile) |dir| try desktop_main.workspaceStoragePath(allocator, io, dir, folders.items, identity) else null;
    defer if (workspace_storage_path) |path| allocator.free(path);
    // Explicit session files have an independent backup identity even in the
    // same folder workspace. Layout storage remains workspace scoped.
    const explicit_backup_storage = if (args.session) |path| if (profile.user_data_dir) |dir| try desktop_main.workspaceStoragePath(allocator, io, dir, &.{}, path) else null else null;
    defer if (explicit_backup_storage) |path| allocator.free(path);
    const window_directory = if (explicit_backup_storage orelse workspace_storage_path) |path| std.fs.path.dirname(path) else null;
    var backup_service: ?BackupService = if (window_directory) |dir|
        @import("../vs/workbench/services/workingCopy/electron-browser/windowBackups.zig").openWindowBackups(allocator, io, dir, reload_state.backup_root) catch |err| blk: {
            if (reloading and reload_state.backup_root != null) return err;
            report(log_service, "working-copy backups unavailable: {s}", .{@errorName(err)});
            break :blk null;
        }
    else
        null;
    defer if (backup_service) |*backups| backups.deinit();
    const automatic_session = if (backup_service) |*backups| blk: {
        const root = backups.disk.?.root;
        const directory = if (std.mem.eql(u8, std.fs.path.basename(root), "Backups")) window_directory.? else root;
        break :blk try std.fs.path.join(allocator, &.{ directory, "editors.state.json" });
    } else null;
    defer if (automatic_session) |path| allocator.free(path);
    // The explicit session path belongs to its primary window. A second
    // live window sharing that path gets its own editor memento too.
    const session_path = if (backup_service != null and !std.mem.eql(u8, std.fs.path.basename(backup_service.?.disk.?.root), "Backups")) automatic_session else args.session orelse automatic_session;

    var file_serializer: ?FileEditorSerializer = null;
    defer if (file_serializer) |*value| value.deinit();
    var image_serializer: ?ImagePreviewEditorInputSerializer = null;
    const DiffSerializer = @import("../vs/workbench/common/editor/diffEditorInput.zig").DiffEditorSerializer;
    var diff_serializer: ?DiffSerializer = null;
    const multi_diff = @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditorInput.zig");
    var multi_diff_serializer = multi_diff.MultiDiffEditorSerializer.init(allocator);
    var untitled_serializer: @import("../vs/workbench/common/editor/textResourceEditorInput.zig").UntitledSerializer = .{
        .allocator = allocator,
        .backups = if (backup_service) |*value| value else null,
    };
    var registry: ?EditorFactoryRegistry = null;
    defer if (registry) |*value| value.deinit();
    {
        // The workbench status bar takes one row and each group's tab strip
        // takes one; restored editors are opened as workbench panes, so their
        // content height is the remaining rows.
        const restored_editor_height = @max(size.height -| 2, 1);
        file_serializer = FileEditorSerializer.init(allocator, io, size.width, restored_editor_height);
        file_serializer.?.backups = if (backup_service) |*value| value else null;
        image_serializer = ImagePreviewEditorInputSerializer.init(allocator);
        registry = EditorFactoryRegistry.init(allocator);
        try registry.?.registerEditorSerializerFactory(@import("../vs/workbench/common/editor/textResourceEditorInput.zig").TextResourceEditorInput.ID, .{ .context = &untitled_serializer, .create = @TypeOf(untitled_serializer).create });
        try registry.?.registerEditorSerializerFactory(FileEditorInput.TYPE_ID, factory_registry.SerializerFactory.bound(FileEditorSerializer, &file_serializer.?));
        try registry.?.registerEditorSerializerFactory(ImagePreviewEditorInput.ID, factory_registry.SerializerFactory.bound(ImagePreviewEditorInputSerializer, &image_serializer.?));
        diff_serializer = DiffSerializer.init(allocator, &registry.?);
        try registry.?.registerEditorSerializerFactory(@import("../vs/workbench/common/editor/diffEditorInput.zig").ID, factory_registry.SerializerFactory.bound(DiffSerializer, &diff_serializer.?));
        try registry.?.registerEditorSerializerFactory(multi_diff.ID, factory_registry.SerializerFactory.bound(multi_diff.MultiDiffEditorSerializer, &multi_diff_serializer));
    }

    const profile_storage_path = if (args.pager) null else if (profile.user_data_dir) |dir| try std.fs.path.join(allocator, &.{ dir, "User", "globalStorage", "state.vscdb" }) else null;
    defer if (profile_storage_path) |path| allocator.free(path);
    const application_storage_path = if (args.pager) null else if (profile.user_data_dir) |dir| try std.fs.path.join(allocator, &.{ dir, "User", "globalStorage", "application.state.vscdb" }) else null;
    defer if (application_storage_path) |path| allocator.free(path);
    const shared_storage_path = if (args.pager) null else if (profile.user_data_dir) |dir| try std.fs.path.join(allocator, &.{ dir, "sharedStorage", "state.vscdb" }) else null;
    defer if (shared_storage_path) |path| allocator.free(path);
    const startup_options: @import("./workbenchWindow.zig").IWorkbenchOptions = .{
        .initial_user_settings_paths = profile.settings_paths,
        .initial_workspace_folders = folders.items,
        .initial_workspace_names = if (reloading) reload_state.names else &.{},
        .initial_workspace_configuration = if (reloading) reload_state.configuration else null,
        .working_copy_backups = if (backup_service) |*value| value else null,
        .initial_declarative = if (declarative) |*decl_ext| decl_ext else null,
        .profile_storage_path = profile_storage_path,
        .application_storage_path = application_storage_path,
        .shared_storage_path = shared_storage_path,
        .workspace_storage_path = workspace_storage_path,
        .pty_host = !args.pager,
    };

    var surface: ui.Window = undefined;
    try terminal_workbench.initUiWindow(&surface, allocator, size.width, size.height);
    defer surface.deinit();
    var workbench: *Workbench = undefined;
    var restored = false;
    if (reloading) {
        workbench = try startWorkbenchWithOptions(allocator, io, &surface, &.{}, .{ .data = reload_state.part, .registry = &registry.? }, startup_options);
        restored = true;
    } else if (session_path != null and (args.session != null or files.items.len == 0 or (backup_service != null and backup_service.?.backupCount() > 0))) {
        const loaded = session.loadPart(allocator, io, session_path.?) catch |err| blk: {
            report(log_service, "session load failed: {s}", .{@errorName(err)});
            break :blk null;
        };
        if (loaded) |data| {
            var owned = data;
            defer owned.deinit(allocator);

            const created = startWorkbenchWithOptions(allocator, io, &surface, &.{}, .{ .data = data, .registry = &registry.? }, startup_options) catch |err| blk: {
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
        if (!args.pager and files.items.len == 0 and folders.items.len == 0 and !reloading and (backup_service == null or backup_service.?.backupCount() == 0)) {
            report(log_service, "no files or folders to open and no restorable session", .{});
            return 0;
        }
        workbench = try startWorkbenchWithOptions(allocator, io, &surface, &.{}, if (registry) |*value| .{ .registry = value } else null, startup_options);
    }
    if (file_serializer) |*value| value.clearResolvedDocuments();
    untitled_serializer.models = workbench.text_model_api;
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
        workbench.problems_quickfix.clear();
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
        if (extension_service) |service| {
            workbench.setExtensionsService(service);
            try service.attachUpdateChecks(workbench.configuration_api, workbench.lifecycle_api, workbench.storage_api);
        }
        workbench.enableAsyncTokenization();
        workbench.enableLanguageFeatures() catch |err| report(log_service, "language features unavailable: {s}", .{@errorName(err)});
    }
    try workbench.setKeybindingsPaths(profile.keybindings_paths);
    if (profile.user_data_dir) |dir| workbench.terminal_tabbed_view.setProfileStorage(workbench.allocator, workbench.io, dir) catch {};

    try workbench.prepareSidebarFromWorkspace();
    const LayoutStorage = @import("../vs/workbench/services/storage/browser/layoutStorage.zig").LayoutStorage;
    var layout_storage: ?LayoutStorage = if (workspace_profile) |dir| try .init(workbench.allocator, workbench.io, workbench.layout, workbench.workspace.getWorkspace().folders.items, dir, identity) else null;
    defer if (layout_storage) |*storage| storage.deinit();
    var saved_layout: ?@import("../vs/workbench/browser/layout.zig").Layout.WorkspaceState = null;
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
    // Color themes come from the enabled declarative catalog: the installed
    // built-ins (including theme-defaults) followed by user extensions in
    // scan order, so later registrations still win for duplicate theme ids. A
    // missing submodule leaves only the fallback syntax theme installed by the
    // workbench. Apply before opening files so async grammar warmups and new
    // tabs start with the configured theme.
    if (declarative) |*decl_ext| {
        workbench.registerThemeSources(decl_ext.themes) catch |err| {
            report(log_service, "extension themes unavailable: {s}", .{@errorName(err)});
        };
    }
    workbench.applyThemeSettings();
    infoLog(log_service, "startup: themes={d}ms", .{
        std.Io.Timestamp.now(io, .awake).toMilliseconds() - startup_start_ms,
    });
    const diff_request: ?struct { original: []const u8, modified: []const u8 } =
        if (files.items.len == 2 and folders.items.len == 0) .{ .original = files.items[0], .modified = files.items[1] } else null;
    var merge_session: ?*MergeEditorSession = null;
    defer if (merge_session) |value| value.deinit();
    var page: ?pager.Page = null;
    defer if (page) |*value| value.deinit();
    if (source) |*stream| {
        page = try pager.Page.open(allocator, io, stream, workbench.text_model_api, workbench.editor_api);
    } else if (!restored) {
        if (args.merge and merge_request != null) {
            try workbench.openPath(merge_request.?.result);
            if (workbench.findOpenInput(merge_request.?.result)) |file_input| {
                merge_session = try MergeEditorSession.create(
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
                workbench.setStatusHint("{s}", .{merge_session.?.stateText(&status_buffer)});
            }
        } else if (args.diff and diff_request != null) {
            try workbench.openFileDiff(diff_request.?.original, diff_request.?.modified);
        } else {
            for (files.items) |path| {
                if (args.editor) {
                    try workbench.openPathWithOptions(path, .{ .pinned = true, .force_text = true });
                } else if (args.goto) {
                    try desktop_main.openGotoPath(allocator, workbench, path);
                } else {
                    try workbench.openPath(path);
                }
            }
        }
    }

    if (backup_service) |*backups| {
        try desktop_main.recoverWorkingCopies(workbench.allocator, backups, &workbench.working_copy_service, workbench.editor_api, &registry.?);
        file_serializer.?.clearResolvedDocuments();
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

    var session_writer: SessionOnShutdown = undefined;
    if (session_path) |path| {
        session_writer = .{ .allocator = workbench.allocator, .io = workbench.io, .part = workbench.part, .registry = &registry.?, .path = path, .log = log_service, .report_err = reportText };
        _ = try workbench.core.on_will_shutdown.listen(&session_writer, SessionOnShutdown.save);
        _ = try workbench.storage_api.on_will_save_state.listen(&session_writer, SessionOnShutdown.onWillSaveState);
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

    const proposal_policy: @import("../vs/workbench/services/extensions/common/extensionHostManager.zig").ProposalPolicy = .{
        .enabled_extensions = args.proposedApiIds(),
        .enable_all = args.enablesAllProposedApi(),
    };
    var fallback_ext_start: ?*extensions.Extensions.AsyncStart = null;
    defer if (fallback_ext_start) |pending| pending.cancel();
    const HostRuntime = @import("../vs/workbench/electron-browser/extensionHostRuntime.zig").ExtensionHostRuntime;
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

    const has_enabled_extensions = if (extension_service) |service|
        service.enabledDescriptions().len > 0
    else if (declarative) |*catalog|
        catalog.extensions.len > 0
    else
        false;
    const host_script_path = try std.fs.path.join(allocator, &.{ runtime_dir, "extensionHost.mjs" });
    defer allocator.free(host_script_path);
    const host_bundle_exists = if (std.Io.Dir.cwd().access(io, host_script_path, .{})) |_| true else |_| false;

    if (args.pager) {
        // The built-in modal runtimes above own pager input. No Node host.
    } else if (!has_enabled_extensions) {
        infoLog(log_service, "extension host disabled: no enabled extensions installed", .{});
        if (extension_service) |service| if (profile.user_data_dir) |data_dir| {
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
        const abstract_extensions = @import("../vs/workbench/services/extensions/common/abstractExtensionService.zig");
        const extension_paths = if (extension_service) |service|
            try abstract_extensions.resolveEnabledPaths(allocator, io, service.enabledDescriptions(), runtime_dir)
        else
            try abstract_extensions.resolveCatalogPaths(allocator, io, declarative.?.extensions, runtime_dir);
        defer abstract_extensions.freePaths(allocator, extension_paths);
        if (extension_service) |service| {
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
    defer terminal_host.deinit();
    terminal_host.setKeyboard(keyboard);
    terminal_host.scheduleFrames(&needs_render);

    try tui.hideCursor(out);
    defer tui.showCursor(out) catch {};

    var restore_timer = @import("../vs/base/common/async.zig").WindowTimer{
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
    const outline_models = try workbench.instantiation.invokeFunction(@import("../vs/editor/contrib/documentSymbols/browser/outlineModel.zig").getOutlineModelService, .{});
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
        if (shutdown_exit.requested) return desktop_main.finishWindow(workbench.lifecycle.shutdown_reason, workbench.workspace, workbench.working_copy_backups, workbench.layout, workbench.part, &registry.?, next_reload_state, allocator);
        var timeout = workbench.window_events.nextTimeout(now_ms, 250);
        timeout = restore_timer.nextTimeout(timeout);
        const polled = try terminal_host.wait(if (needs_render) 0 else timeout);
        if (terminal_host.failure) |err| return err;
        if (shutdown_exit.requested) return desktop_main.finishWindow(workbench.lifecycle.shutdown_reason, workbench.workspace, workbench.working_copy_backups, workbench.layout, workbench.part, &registry.?, next_reload_state, allocator);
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
        if (shutdown_exit.requested) return desktop_main.finishWindow(workbench.lifecycle.shutdown_reason, workbench.workspace, workbench.working_copy_backups, workbench.layout, workbench.part, &registry.?, next_reload_state, allocator);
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

    fn restore(self: *InputDelivery, timer: *@import("../vs/base/common/async.zig").WindowTimer, idle: bool) void {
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
        var context = @import("../vs/base/common/windowDispatch.zig").Queue.InputContext{ .source = switch (item) {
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

    fn applyHintAction(self: *InputDelivery, action: @import("../vs/workbench/contrib/hints/browser/focusHints.zig").Action, now_ms: i64) anyerror!void {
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
                try workbench.host_service.setFocus(focused);
                if (!focused) {
                    self.click_tracker.reset();
                    workbench.window_events.fireWindowEvent(.pointer_up);
                    if (workbench.context_menu_service.current != null) {
                        workbench.context_menu_service.hideContextMenu();
                        self.needs_render.* = true;
                    }
                    if (workbench.editor_drop_target.cancelEditorDrag()) self.needs_render.* = true;
                    workbench.panel_part.cancelDrag();
                    workbench.terminal_tabbed_view.cancelDrag();
                    if (workbench.cancelSashDrag()) self.needs_render.* = true;
                }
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
                    switch (@import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(current).?.handleKey(event)) {
                        .changed => {
                            self.needs_render.* = true;
                        },
                        .open_text => {
                            try @import("../vs/workbench/contrib/mediaPreview/browser/mediaPreviewActions.zig").reopenActiveImageAsText(workbench.editor_api);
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
                    switch (@import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewPane.zig").fromTab(current).?.handleMouse(adjusted, focus_gained)) {
                        .changed => {
                            self.needs_render.* = true;
                        },
                        .open_text => {
                            try @import("../vs/workbench/contrib/mediaPreview/browser/mediaPreviewActions.zig").reopenActiveImageAsText(workbench.editor_api);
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
                _ = @import("../vs/editor/contrib/editorInputActions.zig").handleMouseEvent(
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
