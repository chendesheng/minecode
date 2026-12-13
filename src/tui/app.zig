const ITextModel = @import("../vs/editor/common/model.zig").ITextModel;
const pager = @import("pager.zig");
const editor_all = @import("../vs/editor/editor.all.zig");
const std = @import("std");
const terminal_markdown_preview = @import("../vs/workbench/contrib/markdown/browser/markdownPreview.zig");
const TestWindow = @import("../vs/workbench/test/browser/workbenchTestServices.zig").TestWindow(@import("workbench.zig").TerminalWorkbench, @import("./editorView.zig").View.createWorkbenchHandle);
const builtin = @import("builtin");
const Io = std.Io;
const tui = @import("./tui.zig");
const vscode_profile = @import("./vscodeProfile.zig");
const ui = @import("ui");
const input = ui.input;
const Editor = @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const desktop = @import("../vs/workbench/electron-browser/desktop.contribution.zig");
const KeybindingService = @import("../vs/workbench/services/keybinding/browser/keybindingService.zig").KeybindingService;
const editorInputDispatch = @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminalInput.zig");
const handleKeyEvent = @import("../vs/editor/contrib/editorInputActions.zig").handleKeyEvent;
const View = @import("./editorView.zig").View;
const terminal_workbench = @import("workbench.zig");
const TerminalHostLoop = terminal_workbench.TerminalHostLoop;
const Workbench = terminal_workbench.TerminalWorkbench;
const extensions = @import("../vs/workbench/api/browser/extensionHostAdapter.zig");
const extensions_registry = @import("../vs/workbench/services/extensions/common/extensionsRegistry.zig");
const ExtensionStateStorage = @import("extensionStateStorage.zig").ExtensionStateStorage;
const ExtensionEnablementService = @import("../vs/workbench/services/extensionManagement/browser/extensionEnablementService.zig").ExtensionEnablementService;
const ExtensionsWorkbenchService = @import("../vs/workbench/contrib/extensions/browser/extensionsWorkbenchService.zig").ExtensionsWorkbenchService;
const VimRuntime = @import("../extensions/vim/src/vimRuntime.zig").VimRuntime;
const HelixRuntime = @import("../extensions/helix/src/helixRuntime.zig").HelixRuntime;
const json_language = @import("../vs/workbench/services/language/common/jsonLanguageClient.zig");
const session = @import("../vs/workbench/browser/parts/editor/editorSession.zig");
const FileEditorSerializer = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorSerializer;
const ImagePreviewEditorInput = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInput;
const ImagePreviewEditorInputSerializer = @import("../vs/workbench/contrib/mediaPreview/browser/imagePreviewEditorInput.zig").ImagePreviewEditorInputSerializer;
const FileEditorInput = @import("../vs/workbench/contrib/files/browser/editors/fileEditorInputTerminal.zig").FileEditorInput;
const factory_registry = @import("../vs/workbench/common/editor/editorFactory.zig");
const EditorFactoryRegistry = factory_registry.EditorFactoryRegistry;
const FindController = @import("../vs/editor/contrib/find/browser/findController.zig").FindController;
const word_character_classifier = @import("../vs/editor/common/core/wordCharacterClassifier.zig");
const editorBrowser = @import("../vs/editor/browser/editorBrowser.zig");
const Position = @import("../vs/editor/common/core/position.zig").Position;
const Range = @import("../vs/editor/common/core/range.zig").Range;
const Selection = @import("../vs/editor/common/core/selection.zig").Selection;
const time_compat = @import("../vs/base/common/timeCompat.zig");
const logger = @import("../vs/platform/log/common/fileLog.zig");
const log_module = @import("../vs/platform/log/common/log.zig");
const native_window = @import("../vs/workbench/electron-browser/window.zig");
const cli_mod = @import("../vs/code/node/cli.zig");
const env_argv = @import("../vs/platform/environment/node/argv.zig");
const env_argv_helper = @import("../vs/platform/environment/node/argvHelper.zig");
const product = @import("../vs/platform/product/common/product.zig");
const extpath = @import("../vs/base/common/extpath.zig");
const MergeEditorSession = @import("../vs/workbench/contrib/mergeEditor/browser/mergeEditorSession.zig").MergeEditorSession;
const merge_model = @import("../vs/workbench/contrib/mergeEditor/browser/model/modifiedBaseRange.zig");
const languages = @import("../vs/editor/common/languages.zig");
const hoverTypes = @import("../vs/editor/contrib/hover/browser/hoverTypes.zig");
const ContentHoverController = @import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController;
const MarkdownHoverParticipant = @import("../vs/editor/contrib/hover/browser/markdownHoverParticipant.zig").MarkdownHoverParticipant;
const WordHighlighterContribution = @import("../vs/editor/contrib/wordHighlighter/browser/wordHighlighter.zig").WordHighlighterContribution;
const SuggestController = @import("../vs/editor/contrib/suggest/browser/suggestController.zig").SuggestController;
const WordBasedCompletionProvider = @import("../vs/editor/contrib/suggest/browser/wordBasedSuggestions.zig").WordBasedCompletionProvider;

/// Process-wide `std.log` sink. The TUI owns the terminal, so engine
/// diagnostics (libghostty-vt's parser included) must never reach stderr while
/// the alternate screen is active; they are routed through the workbench
/// logger instead.
var std_log_sink: ?log_module.ILogger = null;
/// True while the alternate screen owns the terminal.
var screen_owns_terminal = false;

/// `std.log` hook installed as `std_options.logFn` in `src/main.zig`. While the
/// workbench log file is available every engine log line goes there (the file
/// logger's level decides which levels are kept). With no log file, logs are
/// dropped as soon as the TUI owns the screen; before that stderr is still a
/// useful destination.
pub fn logStd(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const mapped: log_module.LogLevel = switch (level) {
        .debug => .debug,
        .info => .info,
        .warn => .warning,
        .err => .err,
    };
    if (std_log_sink) |sink| {
        if (!log_module.canLog(sink.getLevel(), mapped)) return;
        var buffer: [4096]u8 = undefined;
        const scoped_format: []const u8 = if (scope == .default)
            format
        else
            @tagName(scope) ++ ": " ++ format;
        const text = std.fmt.bufPrint(&buffer, scoped_format, args) catch return;
        log_module.log(sink, mapped, text) catch {};
        return;
    }
    if (screen_owns_terminal) return;
    std.log.defaultLog(level, scope, format, args);
}

/// Mirrors the previous `std.debug.print` error reporting, now also written to
/// the main log file. While the alternate screen is active the message goes to
/// the log only: a direct stderr write would paint over the cell grid.
const WillShutdownEvent = @import("../vs/workbench/services/lifecycle/common/lifecycle.zig").WillShutdownEvent;
pub fn startWorkbench(allocator: std.mem.Allocator, io: std.Io, surface: *ui.Window, paths: []const []const u8, previous: ?Workbench.PreviousState) !*Workbench {
    return startWorkbenchWithOptions(allocator, io, surface, paths, previous, .{});
}

pub fn startWorkbenchWithOptions(allocator: std.mem.Allocator, io: std.Io, surface: *ui.Window, paths: []const []const u8, previous: ?Workbench.PreviousState, options: @import("./workbenchWindow.zig").IWorkbenchOptions) !*Workbench {
    var services = try @import("../vs/workbench/workbench.common.main.zig").createServices(allocator);
    defer services.deinit();
    const workbench = try Workbench.init(allocator, io, @import("./editorView.zig").View.createWorkbenchHandle, surface, &services, options, previous);
    errdefer workbench.deinit();
    _ = try workbench.startup();
    for (paths) |path| try workbench.openPath(path);
    return workbench;
}

/// The native host leaves the input loop when the lifecycle reports that the
/// shutdown sequence finished. Closing is asynchronous: the save confirmation
/// resolves its last save on the worker after the dialog is gone.
const ShutdownExit = struct {
    requested: bool = false,

    fn onDidShutdown(_: void, self: *ShutdownExit) !void {
        self.requested = true;
    }
};

const SessionOnShutdown = struct {
    workbench: *Workbench,
    registry: *EditorFactoryRegistry,
    path: []const u8,
    log: ?log_module.ILogger,

    fn save(_: WillShutdownEvent, self: *@This()) !void {
        try self.persist();
    }

    fn onWillSaveState(_: @import("../vs/platform/storage/common/storage.zig").IWillSaveStateEvent, self: *@This()) !void {
        try self.persist();
    }

    fn persist(self: *@This()) !void {
        const allocator = self.workbench.allocator;
        var data = self.workbench.part.createState(allocator, self.registry) catch |err| {
            report(self.log, "session serialize failed: {s}", .{@errorName(err)});
            return;
        };
        defer data.deinit(allocator);
        if (std.fs.path.dirname(self.path)) |directory| try std.Io.Dir.cwd().createDirPath(self.workbench.io, directory);
        session.savePart(allocator, self.workbench.io, self.path, &data) catch |err| {
            report(self.log, "session save failed: {s}", .{@errorName(err)});
        };
    }
};

fn report(log_service: ?log_module.ILogger, comptime fmt: []const u8, args: anytype) void {
    var buffer: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    if (!screen_owns_terminal) std.debug.print("{s}\n", .{text});
    const logger_value = log_service orelse return;
    logger_value.err(.{ .string = text }, &.{}) catch {};
}

fn infoLog(log_service: ?log_module.ILogger, comptime fmt: []const u8, args: anytype) void {
    const logger_value = log_service orelse return;
    var buffer: [1024]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, fmt, args) catch return;
    logger_value.info(text, &.{}) catch {};
}

/// A terminal launch always has a working directory, so a command line with no
/// paths opens it as the workspace folder. Upstream `code` shows an empty
/// window instead; `--preview` already requires a file, and `--session`
/// restores its own editor group and keeps the empty-workspace fallback for a
/// session file that does not exist yet.
/// `User/workspaceStorage/<id>/state.vscdb` for the opened folder, or the
/// session file for an empty window, matching the layout/view storage identity.
fn workspaceStoragePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    profile: []const u8,
    folders: []const []const u8,
    session_path: ?[]const u8,
) !?[]u8 {
    const WorkspaceFolder = @import("../vs/platform/workspace/common/workspace.zig").WorkspaceFolder;
    var workspace_folders = std.array_list.Managed(WorkspaceFolder).init(allocator);
    defer {
        for (workspace_folders.items) |*folder| folder.deinit(allocator);
        workspace_folders.deinit();
    }
    for (folders, 0..) |path, index| try workspace_folders.append(try WorkspaceFolder.create(allocator, path, "", index));
    return @import("workspaceStorage.zig").statePath(allocator, io, profile, workspace_folders.items, session_path, "state.vscdb");
}

fn appendDefaultPath(allocator: std.mem.Allocator, paths: *std.ArrayList([]const u8), session_path: ?[]const u8) !void {
    if (paths.items.len != 0 or session_path != null) return;
    try paths.append(allocator, ".");
}

/// `--goto` operands are already syntax-checked by argvHelper; this applies
/// the upstream `parseLineAndColumnAware` split and carries the selection into
/// the editor-open request so the first display reveals the caret.
fn openGotoPath(allocator: std.mem.Allocator, workbench: *Workbench, path: []const u8) !void {
    var parsed = try extpath.parseLineAndColumnAware(allocator, path);
    defer parsed.deinit(allocator);
    if (parsed.path.len == 0) return error.InvalidGotoArgument;
    var options: Workbench.OpenOptions = .{};
    if (parsed.line) |line| {
        const line_number = @max(line, 1);
        const column = @max(parsed.column orelse 1, 1);
        options.selection_model = Range.init(line_number, column, line_number, column);
    }
    try workbench.openPathWithOptions(parsed.path, options);
}

/// Splits the command-line paths into workspace folders (existing directories)
/// and files. A path that does not exist stays a file so opening it reports
/// the missing-file error instead of silently becoming a folder.
fn classifyPaths(allocator: std.mem.Allocator, io: Io, cwd_path: []const u8, paths: []const []const u8, folders: *std.ArrayList([]u8), files: *std.ArrayList([]const u8)) !void {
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

/// Terminals that implement Unicode placeholders but predate the kitty 0.50
/// feature query, so `ui.image.probe` cannot confirm them from its reply.
/// Ghostty and Rex share the libghostty terminal engine; kitty before 0.50 is
/// recognized through `KITTY_WINDOW_ID`.
fn terminalPlaceholderHint(environ: *const std.process.Environ.Map) bool {
    if (environ.get("KITTY_WINDOW_ID") != null) return true;
    if (environ.get("TERM_PROGRAM")) |program| {
        if (std.ascii.eqlIgnoreCase(program, "ghostty")) return true;
        if (std.ascii.eqlIgnoreCase(program, "rex")) return true;
    }
    if (environ.get("TERM")) |term| {
        if (std.ascii.eqlIgnoreCase(term, "xterm-ghostty")) return true;
        if (std.ascii.eqlIgnoreCase(term, "xterm-rex")) return true;
    }
    return false;
}

test "app: Ghostty and Rex environments enable Unicode placeholders" {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();

    try environ.put("TERM", "xterm-256color");
    try std.testing.expect(!terminalPlaceholderHint(&environ));

    try environ.put("TERM_PROGRAM", "rex");
    try std.testing.expect(terminalPlaceholderHint(&environ));

    try environ.put("TERM_PROGRAM", "vscode");
    try std.testing.expect(!terminalPlaceholderHint(&environ));

    try environ.put("TERM", "xterm-rex");
    try std.testing.expect(terminalPlaceholderHint(&environ));
}

test "app: a path-less command line opens the current directory" {
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(std.testing.allocator);

    try appendDefaultPath(std.testing.allocator, &paths, null);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);
    try std.testing.expectEqualStrings(".", paths.items[0]);

    // An explicit path is never replaced.
    try appendDefaultPath(std.testing.allocator, &paths, null);
    try std.testing.expectEqual(@as(usize, 1), paths.items.len);

    // `--session` supplies its own editor group even without a path.
    var session_paths: std.ArrayList([]const u8) = .empty;
    defer session_paths.deinit(std.testing.allocator);
    try appendDefaultPath(std.testing.allocator, &session_paths, "session.json");
    try std.testing.expectEqual(@as(usize, 0), session_paths.items.len);
}

test "app: a path-less command line resolves the current directory as a folder" {
    const io = std.testing.io;
    var cwd_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const cwd_len = Io.Dir.cwd().realPath(io, &cwd_buffer) catch 0;
    const cwd_path = cwd_buffer[0..cwd_len];
    try std.testing.expect(cwd_len != 0);

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(std.testing.allocator);
    try appendDefaultPath(std.testing.allocator, &paths, null);

    var folders: std.ArrayList([]u8) = .empty;
    defer {
        for (folders.items) |folder| std.testing.allocator.free(folder);
        folders.deinit(std.testing.allocator);
    }
    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(std.testing.allocator);

    try classifyPaths(std.testing.allocator, io, cwd_path, paths.items, &folders, &files);
    try std.testing.expectEqual(@as(usize, 1), folders.items.len);
    try std.testing.expectEqual(@as(usize, 0), files.items.len);
    try std.testing.expect(std.fs.path.isAbsolute(folders.items[0]));
}

const ProbeHost = struct {
    io: Io,

    keyboard: Io.File,

    fn poll(context: *anyopaque, timeout_ms: i32) anyerror!bool {
        const self: *ProbeHost = @ptrCast(@alignCast(context));
        return tui.pollKeyboard(self.keyboard, timeout_ms);
    }

    fn read(context: *anyopaque, allocator: std.mem.Allocator, buffer: *std.ArrayList(u8)) anyerror!void {
        const self: *ProbeHost = @ptrCast(@alignCast(context));
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        const read_bytes = try tui.readFd(allocator, self.io, self.keyboard.handle, &bytes);
        try buffer.appendSlice(allocator, read_bytes);
    }
};

/// The runtime's Debug allocator records a stack trace for every allocation
/// and free; the profile shows that unwinding is 70-94% of active CPU for the
/// default build. Keep the debug allocator's safety and leak checks but skip
/// the traces for the long-running TUI process. Tests keep using the testing
/// allocator, which reports full traces. For investigating runtime leaks,
/// `-Dallocator-stack-traces=true` enables allocation traces on request.
const app_build_options = @import("build_options");
var app_debug_allocator: std.heap.DebugAllocator(.{
    .stack_trace_frames = if (@hasDecl(app_build_options, "allocator_stack_traces") and app_build_options.allocator_stack_traces) 16 else 0,
}) = .{};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const allocator = if (comptime builtin.mode == .debug) app_debug_allocator.allocator() else init.gpa;
    defer if (comptime builtin.mode == .debug) {
        if (app_debug_allocator.deinit() == .leak) {
            std.debug.print("app allocator: allocations leaked at exit\n", .{});
        }
    };
    // Raw arguments without the executable name. `initAllocator` owns the
    // copies, so they stay valid until `argument_iterator` is deinitialized at
    // the end of the launch.
    var argument_iterator = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer argument_iterator.deinit();
    _ = argument_iterator.next();
    var raw_args: std.ArrayList([]const u8) = .empty;
    defer raw_args.deinit(allocator);
    while (argument_iterator.next()) |arg| try raw_args.append(allocator, arg);

    if (raw_args.items.len == 2) {
        const client = @import("../extensions/git/src/ipc/ipcClient.zig");
        const kind: ?client.Kind = if (std.mem.eql(u8, raw_args.items[0], "--minecode-git-askpass")) .askpass else if (std.mem.eql(u8, raw_args.items[0], "--minecode-git-editor")) .editor else null;
        if (kind) |k| return client.run(allocator, io, init.environ_map, k, raw_args.items[1]) catch 1;
    }

    // The terminal host is a detached child of the workbench process. It is
    // launched with a private IPC endpoint and never touches the TUI.
    if (raw_args.items.len >= 2 and std.mem.eql(u8, raw_args.items[0], "--minecode-pty-host")) {
        return @import("../vs/platform/terminal/node/ptyHost.zig").run(allocator, io, raw_args.items[1]);
    }

    // Standard streams remain available until the TUI takes over the
    // alternate screen. `--help`, `--version` and headless extension commands
    // write here; the interactive launch does not use these writers.
    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
    defer stdout_file_writer.interface.flush() catch {};
    var stderr_buffer: [8192]u8 = undefined;
    var stderr_file_writer = std.Io.File.stderr().writer(io, &stderr_buffer);
    defer stderr_file_writer.interface.flush() catch {};
    const report_warnings = !env_argv_helper.isLaunchedFromCli(init.environ_map);
    const stream_columns = if (std.Io.File.stdout().isTty(io) catch false) blk: {
        const terminal_size = tui.getTerminalSize() catch break :blk 80;
        break :blk terminal_size.width;
    } else 80;
    const streams = cli_mod.Streams{
        .stdout = &stdout_file_writer.interface,
        .stderr = &stderr_file_writer.interface,
        .columns = stream_columns,
    };

    // Pre-parse without diagnostics: profile discovery needs the directory
    // overrides, and the dispatcher below owns the single warning pass.
    var pre_args = try env_argv.parseNativeArgs(allocator, raw_args.items, null);
    defer pre_args.deinit();

    // Help, version and an unsupported native subcommand never touch the
    // profile or the terminal.
    if (pre_args.help or pre_args.version or pre_args.subcommand != null) {
        const early = try cli_mod.dispatch(allocator, io, raw_args.items, .{}, streams, report_warnings);
        switch (early) {
            .handled => |status| return status,
            .launch => |launched| {
                var launch = launched;
                launch.deinit();
                return 0;
            },
        }
    }

    // Profile discovery resolves the TUI user-data dir with upstream's
    // `MINECODE_PORTABLE`/`VSCODE_APPData`/`--user-data-dir` precedence and the
    // extensions path with `--extensions-dir`/`MINECODE_EXTENSIONS`/
    // `MINECODE_PORTABLE`. The VS Code `Code/User` profile is the base layer.
    var vscode_environment = vscode_profile.Environment.fromProcess(init.environ_map);
    vscode_environment.cli_extensions_dir = pre_args.extensions_dir;
    vscode_environment.cli_user_data_dir = pre_args.user_data_dir;
    vscode_environment.cli_logs_path = pre_args.logs_path;
    var profile = try vscode_profile.discover(allocator, vscode_environment);
    defer profile.deinit();

    var file_logger: ?*logger.FileLogger = null;
    const log_path = if (pre_args.pager) null else profile.mainLogPath(allocator) catch null;
    defer if (log_path) |path| allocator.free(path);
    if (log_path) |path| {
        file_logger = logger.FileLogger.create(allocator, io, path) catch |err| blk: {
            std.debug.print("log file unavailable: {s}\n", .{@errorName(err)});
            break :blk null;
        };
    }
    defer if (file_logger) |value| value.destroy();
    const log_service: ?log_module.ILogger = if (file_logger) |value| value.logger() else null;
    // Route `std.log` (the embedded terminal engine uses it) into the workbench
    // log instead of the tty. Cleared before the file logger is destroyed.
    std_log_sink = log_service;
    defer std_log_sink = null;
    defer infoLog(log_service, "exit", .{});

    const executable_dir = try std.process.executableDirPathAlloc(io, allocator);
    defer allocator.free(executable_dir);
    const installed_extensions = try std.fs.path.resolveAlloc(allocator, &.{ executable_dir, "../share/minecode/extensions" });
    defer allocator.free(installed_extensions);

    // Headless extension management uses the same profile directories as an
    // interactive launch and runs before the terminal is initialized.
    const cli_environment = cli_mod.Environment{
        .system_extensions_dir = installed_extensions,
        .extensions_dir = profile.extensions_dir,
        .gallery_url = init.environ_map.get("MINECODE_EXTENSION_GALLERY_URL") orelse product.extension_gallery_service_url,
    };
    const dispatched = try cli_mod.dispatch(allocator, io, raw_args.items, cli_environment, streams, report_warnings);
    var args = switch (dispatched) {
        .handled => |status| return status,
        .launch => |launch| launch,
    };
    defer args.deinit();

    if (args.preview and (args.session != null or args.positionals.len != 1)) {
        try streams.stderr.print("Usage: minecode [options] [paths...]\n", .{});
        return 0;
    }
    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(allocator);
    try paths.appendSlice(allocator, args.positionals);
    if (!args.pager) try appendDefaultPath(allocator, &paths, args.session);
    infoLog(log_service, "starting: preview={} session={s} paths={d}", .{
        args.preview,
        args.session orelse "-",
        paths.items.len,
    });

    // Keep requested file identities and the exit outcome across Reload Window.
    if (args.editor) {
        const files = @import("../vs/workbench/services/textfile/common/textFileService.zig");
        for (paths.items) |*path| path.* = try files.absolutePath(args.arena.allocator(), io, path.*);
    }
    var invocation = if (args.editor) try native_window.EditorInvocation.init(allocator, paths.items) else null;
    defer if (invocation) |*value| value.deinit(allocator);
    var reload_state = ReloadState{};
    defer reload_state.deinit(allocator);
    while (true) {
        var next_reload_state: ReloadState = .{};
        errdefer next_reload_state.deinit(allocator);
        const status = runWindow(init, allocator, &args, &profile, paths.items, installed_extensions, executable_dir, log_service, &reload_state, &next_reload_state, if (invocation) |*value| value else null) catch |err| {
            if (!args.editor) return err;
            try streams.stderr.print("minecode --editor: {s}\n", .{@errorName(err)});
            return 1;
        };
        if (args.pager and status == reload_status) return 0;
        if (status != reload_status) return if (status == 0 and invocation != null) invocation.?.exitStatus() else status;
        // Old startup options and layout strings remain live until the old
        // window has disposed all its listeners, parts and services.
        reload_state.deinit(allocator);
        reload_state = next_reload_state;
    }
}

const reload_status: u8 = 254;
const SerializedEditorPart = @import("../vs/workbench/services/editor/common/editorGroupsService.zig").SerializedEditorPart;
const BackupService = @import("../vs/workbench/services/workingCopy/common/workingCopyBackupService.zig").WorkingCopyBackupService;
const ReloadState = struct {
    arena: ?std.heap.ArenaAllocator = null,
    part: ?SerializedEditorPart = null,
    folders: []const []const u8 = &.{},
    names: []const []const u8 = &.{},
    configuration: ?[]const u8 = null,
    backup_root: ?[]const u8 = null,
    layout: ?@import("../vs/workbench/browser/layout.zig").Layout.WorkspaceState = null,
    layout_profile: ?@import("../vs/workbench/browser/layout.zig").Layout.ProfileState = null,

    fn deinit(self: *ReloadState, allocator: std.mem.Allocator) void {
        if (self.part) |*part| part.deinit(allocator);
        if (self.arena) |*arena| arena.deinit();
        self.* = .{};
    }

    fn capture(self: *ReloadState, allocator: std.mem.Allocator, workbench: *Workbench, registry: *EditorFactoryRegistry) !void {
        var next: ReloadState = .{ .arena = .init(allocator) };
        errdefer next.deinit(allocator);
        const a = next.arena.?.allocator();
        const workspace = workbench.workspace.getWorkspace();
        const folders = try a.alloc([]const u8, workspace.folders.items.len);
        const names = try a.alloc([]const u8, folders.len);
        for (workspace.folders.items, 0..) |folder, i| {
            folders[i] = try a.dupe(u8, folder.resource);
            names[i] = try a.dupe(u8, folder.name);
        }
        next.folders = folders;
        next.names = names;
        next.configuration = if (workspace.configuration) |path| try a.dupe(u8, path) else null;
        if (workbench.working_copy_backups) |backups| {
            if (backups.disk) |disk| next.backup_root = try a.dupe(u8, disk.root);
        }
        var layout = workbench.layout.workspaceState();
        if (layout.@"workbench.panelpart.activepanelid") |value| layout.@"workbench.panelpart.activepanelid" = try a.dupe(u8, value);
        if (layout.@"workbench.sidebar.activeviewletid") |value| layout.@"workbench.sidebar.activeviewletid" = try a.dupe(u8, value);
        next.layout = layout;
        next.layout_profile = workbench.layout.profileState();
        next.part = try workbench.part.createState(allocator, registry);
        self.deinit(allocator);
        self.* = next;
    }
};

fn finishWindow(workbench: *Workbench, registry: *EditorFactoryRegistry, state: *ReloadState, allocator: std.mem.Allocator) !u8 {
    if (workbench.lifecycle.shutdown_reason != .reload) return 0;
    try state.capture(allocator, workbench, registry);
    return reload_status;
}

/// Native terminal state for the POSIX job-control stop behind
/// `workbench.action.suspend`.
const SuspendHost = struct {
    out: *Io.Writer,
    orig_termios: *tui.RawModeState,
    workbench: *Workbench,
    terminal_host: *TerminalHostLoop,
    needs_render: *bool,
};

/// Returns the terminal to the shell, stops the process with `SIGTSTP` and
/// rebuilds the interactive screen when `fg` resumes it. The shell may have
/// changed the terminal while the process was stopped, so raw mode, the
/// alternate screen and the frame are re-established instead of resumed from
/// in-memory state.
fn suspendToBackground(context: *anyopaque) !void {
    const host: *SuspendHost = @ptrCast(@alignCast(context));
    if (builtin.os.tag == .windows) return;
    try host.workbench.resetPointerShape(host.out);
    try tui.suspendProcess(host.out, host.orig_termios.*);
    // SIGCONT resumes execution here.
    host.orig_termios.* = try tui.enableRawModeFor(host.terminal_host.keyboard);
    tui.rememberOrigTermios(host.orig_termios.*);
    try tui.enableBracketedPaste(host.out);
    try tui.enterAltScreen(host.out);
    try tui.disableLineWrap(host.out);
    try tui.enableMouseCapture(host.out);
    // A resize signal delivered while stopped must apply before the rebuilt
    // frame so it is not painted at the old size.
    if (try tui.resizedSize()) |size| host.terminal_host.resize(size);
    try tui.clearScreen(host.out);
    // The terminal no longer holds the previous frame; present every cell.
    host.workbench.frame.invalidate();
    host.needs_render.* = true;
    try host.out.flush();
}

fn runWindow(init: std.process.Init, allocator: std.mem.Allocator, args: *const @import("../vs/platform/environment/common/argv.zig").NativeParsedArgs, profile: *const vscode_profile.Profile, paths: []const []const u8, installed_extensions: []const u8, executable_dir: []const u8, log_service: ?log_module.ILogger, reload_state: *const ReloadState, next_reload_state: *ReloadState, invocation: ?*native_window.EditorInvocation) !u8 {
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
    var orig_termios = try tui.enableRawModeFor(keyboard);
    tui.rememberOrigTermios(orig_termios);
    defer tui.disableRawMode(orig_termios) catch {};

    var out_buffer: [65536]u8 = undefined;
    var stdout_writer = tui.TerminalWriter.init(allocator, io, &out_buffer, orig_termios);
    defer stdout_writer.deinit();
    const out = stdout_writer.writer();
    // Flush the exit sequences while the console is still in VT/raw mode.
    defer out.flush() catch {};

    try tui.enableBracketedPaste(out);
    defer tui.disableBracketedPaste(out) catch {};

    try tui.enterAltScreen(out);
    defer tui.exitAltScreen(out) catch {};
    screen_owns_terminal = true;
    defer screen_owns_terminal = false;

    try tui.disableLineWrap(out);
    defer tui.enableLineWrap(out) catch {};

    try tui.enableMouseCapture(out);
    defer tui.disableMouseCapture(out) catch {};
    // Restore the terminal pointer shape on the way out (both the workbench
    // and the read-only preview may have set a non-default OSC 22 shape).
    defer ui.pointer.writeShape(out, .default) catch {};

    try tui.installSigWinch();

    const size = try tui.getTerminalSize();

    if (args.preview) {
        var json_client: ?*json_language.Client = null;
        if (isJsonPath(paths[0])) {
            json_client = json_language.Client.start(allocator, io) catch |err| blk: {
                infoLog(log_service, "JSON language service unavailable: {s}", .{@errorName(err)});
                break :blk null;
            };
        }
        defer if (json_client) |client| client.deinit();
        var json_features: ?*@import("../vs/workbench/services/language/common/jsonLanguageFeatures.zig").JsonLanguageFeatures = null;
        if (json_client) |client| {
            const features = try @import("../vs/workbench/services/language/common/jsonLanguageFeatures.zig").JsonLanguageFeatures.create(allocator, null, null);
            features.setClient(client);
            json_features = features;
        }
        defer if (json_features) |features| features.deinit();
        const editor_files = @import("../vs/workbench/services/textfile/common/textFileService.zig");
        var disk = @import("../vs/platform/files/common/fileService.zig").DiskFileService.init(allocator, io);
        defer disk.deinit();
        var text_files = editor_files.TextFileService.init(allocator, &disk);
        defer text_files.deinit();
        var loaded = try text_files.resolve(paths[0], true);
        defer loaded.deinit(allocator);
        const resolved: @import("../vs/editor/browser/widget/codeEditor/codeEditorWidgetTerminal.zig").LoadedText = .{
            .text = loaded.text,
            .encoding_name = @tagName(loaded.encoding),
            .absolute_path = loaded.absolute_path,
            .disk_version = loaded.disk_version,
        };
        var preview_catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
        defer preview_catalog.deinit();
        if (declarative) |*registry| try preview_catalog.setDeclarative(registry);
        var editor = try editor_all.createWithLanguageCatalogFromLoadedText(allocator, io, &resolved, paths[0], size.width, size.height, preview_catalog.interface(), .{});
        if (json_features) |features| features.attachDocument(editor.document);
        defer {
            editor.deinit();
            allocator.destroy(editor);
        }
        try runPreview(allocator, io, out, editor, size, json_features, profile.keybindings_paths);
        return 0;
    }

    // Pipeline both capability queries under a single DA1 sentinel and overlap
    // the terminal round-trip with local workbench initialization below.
    var probe_host = ProbeHost{ .io = io, .keyboard = keyboard };
    const probe_session = try ui.probe.Session.start(io, out);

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
    const workspace_storage_path = if (workspace_profile) |dir| try workspaceStoragePath(allocator, io, dir, folders.items, identity) else null;
    defer if (workspace_storage_path) |path| allocator.free(path);
    // Explicit session files have an independent backup identity even in the
    // same folder workspace. Layout storage remains workspace scoped.
    const explicit_backup_storage = if (args.session) |path| if (profile.user_data_dir) |dir| try workspaceStoragePath(allocator, io, dir, &.{}, path) else null else null;
    defer if (explicit_backup_storage) |path| allocator.free(path);
    const window_directory = if (explicit_backup_storage orelse workspace_storage_path) |path| std.fs.path.dirname(path) else null;
    var backup_service: ?BackupService = if (window_directory) |dir|
        @import("workspaceStorage.zig").openWindowBackups(allocator, io, dir, reload_state.backup_root) catch |err| blk: {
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
    defer workbench.deinit();

    const probe_result = probe_session.finish(
        allocator,
        io,
        .{ .context = &probe_host, .poll = ProbeHost.poll, .read = ProbeHost.read },
        terminalPlaceholderHint(init.environ_map),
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
    if (profile.user_data_dir) |dir| workbench.setTerminalProfileStorage(dir) catch {};

    try workbench.prepareSidebarFromWorkspace();
    const LayoutStorage = @import("layoutStorage.zig").LayoutStorage;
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
                    try openGotoPath(allocator, workbench, path);
                } else {
                    try workbench.openPath(path);
                }
            }
        }
    }

    if (backup_service) |*backups| {
        try recoverWorkingCopies(workbench, backups, &registry.?);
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
    vim_runtime.setOnEnable(.{ .context = helix_runtime, .on_enable = disableHelixForVim });
    helix_runtime.setOnEnable(.{ .context = vim_runtime, .on_enable = disableVimForHelix });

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
        session_writer = .{ .workbench = workbench, .registry = &registry.?, .path = path, .log = log_service };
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
    var extension_host: ?*extensions.Extensions = null;
    defer if (extension_host) |ext| ext.deinit();
    var fallback_ext_start: ?*extensions.Extensions.AsyncStart = null;
    defer if (fallback_ext_start) |pending| pending.cancel();
    const HostRuntime = @import("extensionHostRuntime.zig").ExtensionHostRuntime;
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
            extension_runtime = .{ .workbench = workbench, .service = service, .host = &extension_host, .user_data_dir = data_dir, .runtime_dir = runtime_dir, .proposal_policy = proposal_policy };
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
            extension_runtime = .{ .workbench = workbench, .service = service, .host = &extension_host, .user_data_dir = user_data_dir, .runtime_dir = runtime_dir, .proposal_policy = proposal_policy };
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
    terminal_host.keyboard = keyboard;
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
    try renderFirstFrame(&terminal_host);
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
    var suspend_host = SuspendHost{
        .out = out,
        .orig_termios = &orig_termios,
        .workbench = workbench,
        .terminal_host = &terminal_host,
        .needs_render = &needs_render,
    };
    workbench.setSuspendHandler(.{ .context = &suspend_host, .run = suspendToBackground });
    defer workbench.setSuspendHandler(null);
    if (page) |*value| try value.start(.stdin(), &workbench.window_events, &terminal_host.failure);
    defer if (page) |*value| value.stop();
    defer workbench.window_events.joinHandlers();
    while (true) {
        const now_ms = time_compat.milliTimestamp(workbench.async_io);
        if (try workbench.window_events.dispatchChecked(now_ms)) needs_render = true;
        if (terminal_host.failure) |err| return err;
        if (shutdown_exit.requested) return finishWindow(workbench, &registry.?, next_reload_state, allocator);
        var timeout = workbench.window_events.nextTimeout(now_ms, 250);
        timeout = restore_timer.nextTimeout(timeout);
        const polled = try terminal_host.wait(if (needs_render) 0 else timeout);
        if (terminal_host.failure) |err| return err;
        if (shutdown_exit.requested) return finishWindow(workbench, &registry.?, next_reload_state, allocator);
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
        if (shutdown_exit.requested) return finishWindow(workbench, &registry.?, next_reload_state, allocator);
        if (needs_render) {
            if (!ready or delivery.refresh_editor) {
                if (workbench.activeTab()) |current| try current.refresh();
            }
            delivery.refresh_editor = false;
            needs_render = false;
            try tui.hideCursor(out);
            try terminal_host.render();
        }
    }
}

fn renderFirstFrame(host: *TerminalHostLoop) !void {
    // Use the same pane dispatch as later frames. A registered pane owns
    // its surface and has no mounted text view.
    if (host.workbench.activeTab()) |active| try active.refresh();
    try host.render();
}

test "app: first frame renders an SVG image preview without a mounted text view" {
    if (!ui.image_decode.magickwand_available) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "badge.svg",
        .data = "<svg width='24' height='16'><rect width='24' height='16' fill='green'/></svg>",
    });
    var path: [Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(io, "badge.svg", &path);
    const window = try TestWindow.init(allocator, io, &.{path[0..len]}, 80, 20);
    defer window.deinit();
    const workbench = window.workbench;
    terminal_workbench.setImageProtocol(workbench, .unicode_placeholders);
    terminal_workbench.setCellPixelSize(workbench, 8, 16);
    try std.testing.expect(workbench.activeTab().?.isImage());
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var host = try TerminalHostLoop.init(workbench, &out.writer, null, null);
    defer host.deinit();
    try renderFirstFrame(&host);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b_Ga=t,f=100") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{10EEEE}") != null);
}

fn recoverWorkingCopies(workbench: *Workbench, backups: *BackupService, registry: *EditorFactoryRegistry) !void {
    const text_model = @import("../vs/workbench/services/textfile/common/textFileEditorModel.zig");
    const resource = @import("../vs/workbench/common/editor/textResourceEditorInput.zig");
    const copy_editors = @import("../vs/workbench/services/workingCopy/common/workingCopyEditorService.zig");
    var service = copy_editors.WorkingCopyEditorService.init(workbench.allocator);
    defer service.deinit();
    var file = copy_editors.SerializerHandler{ .registry = registry, .working_copy_type = text_model.TYPE_ID, .editor_type = FileEditorInput.TYPE_ID, .scheme = "file" };
    var untitled = copy_editors.SerializerHandler{ .registry = registry, .working_copy_type = text_model.UNTITLED_BACKUP_TYPE, .editor_type = resource.TextResourceEditorInput.ID, .scheme = "untitled" };
    const file_handler = file.interface();
    const untitled_handler = untitled.interface();
    try service.registerHandler(&file_handler);
    try service.registerHandler(&untitled_handler);
    try service.restoreBackups(backups, &workbench.working_copy_service, workbench.editor_api);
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

    fn applyHintAction(self: *InputDelivery, action: @import("hintOverlay.zig").Action, now_ms: i64) anyerror!void {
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
                    if (handleMergeKey(merge, workbench, event.*)) {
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

                switch (try terminal_workbench.handleTabKey(workbench, event)) {
                    .quit => return self.quit(),
                    .handled => return,
                    .unhandled => {},
                }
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
                            try workbench.openActiveImageAsText();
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
                            try workbench.openActiveImageAsText();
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
                handleMouseEvent(
                    View.nativeView(current.view),
                    null,
                    null,
                    current.editor,
                    adjusted,
                ) catch |err| {
                    current.editor.setMessage("mouse failed: {s}", .{@errorName(err)});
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
fn handleQuickInputOrInlineCompletionKey(workbench: *Workbench, inline_completions: anytype, event: *ui.KeyEvent, needs_render: *bool) !bool {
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
fn dispatchExtensionKey(workbench: *Workbench, host: anytype, event: *ui.KeyEvent) bool {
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

/// Routes one mouse event through the view. The view owns hit testing, focus,
/// caret placement, drag selection, click synthesis and wheel scrolling.
fn handleMouseEvent(view: *View, hover: ?*ContentHoverController, suggest: ?*SuggestController, editor: *Editor, event: *input.MouseEvent) !void {
    _ = try @import("../vs/editor/contrib/editorInputActions.zig").handleMouseEvent(view, hover, suggest, editor, event);
}

fn viewTextHeight(context: *anyopaque) usize {
    const view: *View = @ptrCast(@alignCast(context));
    return view.editor.textHeight();
}

fn viewVisibleRowOf(context: *anyopaque, position: Position) ?usize {
    const view: *View = @ptrCast(@alignCast(context));
    return view.visibleRowOf(position);
}

fn viewRequestFrame(_: *anyopaque) void {
    // The event loop refreshes and renders after every input batch and after
    // any hover timer fired, so no extra frame request is needed.
}

fn viewFocusEditor(context: *anyopaque) void {
    const view: *View = @ptrCast(@alignCast(context));
    view.focusEditor();
}

fn viewHasEditorFocus(context: *anyopaque) bool {
    const view: *View = @ptrCast(@alignCast(context));
    return view.hasEditorFocus();
}

fn viewSetWordDecorations(context: *anyopaque, decorations: []const editorBrowser.Decoration) void {
    const view: *View = @ptrCast(@alignCast(context));
    view.setWordHighlights(decorations) catch {};
}

fn setHoverModelDecoration(context: *anyopaque, range: ?Range) void {
    if (range) |value| {
        const decorations = [_]editorBrowser.Decoration{
            .{ .range = value, .kind = .hover_highlight },
        };
        View.ModelDecorationSink.set(context, &decorations);
    } else {
        View.ModelDecorationSink.set(context, &.{});
    }
}

fn viewSetHoverDecoration(context: *anyopaque, range: ?Range) void {
    const view: *View = @ptrCast(@alignCast(context));
    if (range) |value| {
        view.setHoverDecorations(&[_]editorBrowser.Decoration{
            .{ .range = value, .kind = .hover_highlight },
        }) catch {};
    } else {
        view.setHoverDecorations(&.{}) catch {};
    }
}

fn viewModelColumnAtViewLineStart(context: *anyopaque, position: Position) usize {
    const view: *View = @ptrCast(@alignCast(context));
    const view_position = view.editor.viewPositionOfModelPosition(position);
    const data = view.editor.viewLineData(view_position.lineNumber) catch return 1;
    return view.editor.modelColumnOfViewPosition(view_position.lineNumber, data.minColumn);
}

/// Hides the hardware cursor when it has no cell, otherwise moves it to the
/// view's caret and shows it.
fn syncCursor(out: *Io.Writer, view: *View) !void {
    if (view.grid().text_cursor != null) return; // Surface.render positioned the input cursor.
    if (view.cursorPresentation()) |cursor| {
        try tui.moveCursor(out, .{ .row = cursor.cell.row + 1, .col = cursor.cell.col + 1 });
        try ui.screen.setCursorStyle(out, cursor.shape, cursor.blinking);
        try tui.showCursor(out);
    } else {
        try tui.hideCursor(out);
    }
}

fn isJsonPath(path: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(path, ".json") or
        std.ascii.endsWithIgnoreCase(path, ".jsonc") or
        std.ascii.endsWithIgnoreCase(path, ".code-snippets");
}

fn runPreview(allocator: std.mem.Allocator, io: Io, out: *Io.Writer, editor: *Editor, initial_size: tui.Size, json_features: ?*@import("../vs/workbench/services/language/common/jsonLanguageFeatures.zig").JsonLanguageFeatures, keybindings_paths: []const []const u8) !void {
    const overrides = try @import("../vs/workbench/services/keybinding/browser/userKeybindings.zig").UserKeybindings.load(allocator, io, keybindings_paths);
    defer overrides.deinit();
    const items = try std.mem.concat(allocator, *const @import("../vs/platform/keybinding/common/resolvedKeybindingItem.zig").ResolvedKeybindingItem, &.{ overrides.userItems(), overrides.removals() });
    defer allocator.free(items);
    var quit_requested = false;
    const bindings = try KeybindingService.initWithOptions(allocator, .{
        .rules = desktop.quit_action.keybindings,
        .overrides = items,
        .executor = .{ .context = &quit_requested, .execute = executePreviewCommand },
    });
    defer bindings.deinit();
    const quit_binding = try bindings.service.lookupKeybinding(allocator, desktop.quit_id, true);
    const quit_label = if (quit_binding) |binding| binding.getLabel() else null;
    var size = initial_size;
    try tui.hideCursor(out);
    defer tui.showCursor(out) catch {};

    const view = try View.init(allocator, editor);
    defer view.deinit();
    try view.setScrollbarWidth(0);
    // The preview is its own focused editor surface; without the focus event
    // the view cursors stay hidden and `--preview` never shows a caret.
    _ = view.setFocused(true);
    try setPreviewStatus(editor, view, quit_label);
    // The preview owns the whole terminal surface, so it can emit OSC 22
    // directly from `View.render`.
    view.setPointerShapes(true);

    try view.renderAnsi(out);
    try syncCursor(out, view);
    try out.flush();

    var input_buffer = try std.ArrayList(u8).initCapacity(allocator, 256);
    defer input_buffer.deinit(allocator);

    while (true) {
        const ready = try tui.pollInput(250);
        if (json_features) |features| {
            if (features.dispatchResponses(false)) {
                try setPreviewStatus(editor, view, quit_label);
                try view.renderAnsi(out);
                try syncCursor(out, view);
                try out.flush();
            }
        }

        if (try tui.resizedSize()) |new_size| {
            size = new_size;
            editor.setViewport(size.width, size.height);
            view.invalidate();
            try tui.clearScreen(out);
            try view.renderAnsi(out);
            try syncCursor(out, view);
            try out.flush();
            continue;
        }

        if (!ready) continue;

        const bytes = try tui.readFd(allocator, io, 0, &input_buffer);
        const decoded = try ui.input.decodeWithRemainder(allocator, bytes);
        var events = decoded.items;
        defer events.deinit(allocator);
        const consumed = decoded.consumed;

        var redraw = false;
        for (events.items) |*item| {
            switch (item.*) {
                .focus => {},
                .key => |event| {
                    _ = bindings.dispatch(event);
                    if (quit_requested) return;
                    if (handlePreviewKey(editor, view, event)) redraw = true;
                },
                .mouse => |event| {
                    if (event.kind == .move) {
                        const shape = view.pointerAt(event.x, event.y) catch .default;
                        if (view.setPointer(shape)) redraw = true;
                    }
                    if (handlePreviewMouse(editor, view, event)) redraw = true;
                },
            }
        }
        if (consumed < input_buffer.items.len) {
            const remainder = input_buffer.items.len - consumed;
            std.mem.copyForwards(u8, input_buffer.items[0..remainder], input_buffer.items[consumed..]);
            input_buffer.shrinkRetainingCapacity(remainder);
        } else {
            input_buffer.clearRetainingCapacity();
        }
        if (redraw) {
            try view.renderAnsi(out);
            try syncCursor(out, view);
            try out.flush();
        }
    }
}

/// Fills the view's fallback status row with the read-only preview text.
fn setPreviewStatus(editor: *Editor, view: *View, quit_label: ?[]const u8) !void {
    const position = editor.modelCursorPosition();
    var status_buf: [1024]u8 = undefined;
    const status = std.fmt.bufPrint(
        &status_buf,
        " {s}{s}  Ln {d}, Col {d}  {s}  PREVIEW  wheel/Up/Down scroll{s}{s}{s}{s}{s}",
        .{
            editor.path,
            if (editor.isDirty()) "*" else "",
            position.lineNumber,
            position.column,
            editor.languageId(),
            if (quit_label != null) "  " else "",
            quit_label orelse "",
            if (quit_label != null) " quit" else "",
            if (editor.message().len > 0) "  " else "",
            editor.message(),
        },
    ) catch status_buf[0..0];
    view.setStatusText(status, "");
    try view.refresh();
}

fn executePreviewCommand(context: *anyopaque, command: []const u8) !void {
    if (std.mem.eql(u8, command, desktop.quit_id)) {
        const requested: *bool = @ptrCast(@alignCast(context));
        requested.* = true;
    }
}

fn handlePreviewKey(editor: *Editor, view: *View, event: input.KeyEvent) bool {
    if (event.mods.ctrl or event.mods.alt) return false;

    const page = editor.textHeight();
    const maximum = editor.viewLineCount() -| page;
    const changed = switch (event.key) {
        .up => editor.scrollViewLines(-1),
        .down => editor.scrollViewLines(1),
        .page_up => editor.scrollViewLines(-@as(isize, @intCast(page))),
        .page_down => editor.scrollViewLines(@intCast(page)),
        .home => editor.setTopViewLine(1),
        .end => editor.setTopViewLine(maximum + 1),
        else => false,
    };
    if (changed) view.refresh() catch return false;
    return changed;
}

fn handlePreviewMouse(editor: *Editor, view: *View, event: ui.MouseEvent) bool {
    if (event.kind != .wheel or event.default_prevented) return false;
    if (event.y >= editor.textHeight()) return false;
    var changed = false;
    if (event.delta_x != 0) changed = editor.scrollColumns(event.delta_x) or changed;
    if (event.delta_y != 0) changed = editor.scrollViewLines(event.delta_y) or changed;
    if (!changed) return false;
    view.refresh() catch return false;
    return true;
}

/// TUI keybindings for the merge session. Upstream exposes these actions
/// through the command palette/toolbars without default keybindings; the
/// terminal launch needs direct keys until command registration is wired.
fn handleMergeKey(merge: *MergeEditorSession, workbench: *Workbench, event: input.KeyEvent) bool {
    var changed = false;
    if (event.mods.ctrl and !event.mods.alt) {
        switch (event.key) {
            .char => |ch| if (ch == 's' or ch == 'S') {
                // The merge result is an ordinary file editor, but no default
                // Ctrl+S keybinding is ported yet. Save the model directly so
                // the `--merge` result operand can always be written.
                merge.save() catch {};
                workbench.setStatusHint("Merge result saved to {s}", .{std.fs.path.basename(merge.result_path)});
                changed = true;
            },
            else => {},
        }
    } else if (event.mods.alt and !event.mods.ctrl) {
        switch (event.key) {
            .char => |ch| switch (ch) {
                '1' => {
                    merge.toggleConflict(merge.active_conflict, merge_model.InputNumber.input1) catch {};
                    changed = true;
                },
                '2' => {
                    merge.toggleConflict(merge.active_conflict, merge_model.InputNumber.input2) catch {};
                    changed = true;
                },
                else => {},
            },
            else => {},
        }
    } else if (!event.mods.alt and !event.mods.ctrl) {
        switch (event.key) {
            .f8 => {
                _ = merge.nextConflict();
                changed = true;
            },
            .f7 => {
                _ = merge.previousConflict();
                changed = true;
            },
            else => {},
        }
    }
    if (changed) {
        var status_buffer: [128]u8 = undefined;
        workbench.setStatusHint("{s}", .{merge.stateText(&status_buffer)});
    }
    return changed;
}

fn requestViewRender(context: ?*anyopaque) void {
    const view: *View = @ptrCast(@alignCast(context orelse return));
    view.invalidate();
}

fn setViewDecorations(context: ?*anyopaque, decorations: []const editorBrowser.Decoration) void {
    const view: *View = @ptrCast(@alignCast(context orelse return));
    view.setDecorations(decorations) catch {};
}

/// Editor tests that exercise the real editor-action rules through the
/// workbench-owned keybinding service. The service executes resolved commands
/// on the editor it was created for, mirroring the shared tab service.
const TestShortcutHost = struct {
    allocator: std.mem.Allocator,
    editor: *Editor,
    context: *@import("../vs/platform/contextkey/common/contextkey.zig").ContextKeyService,
    service: *@import("../vs/workbench/services/keybinding/browser/keybindingService.zig").KeybindingService,

    fn create(allocator: std.mem.Allocator, editor: *Editor) !*TestShortcutHost {
        const Service = @import("../vs/workbench/services/keybinding/browser/keybindingService.zig").KeybindingService;
        const keybindings = @import("../vs/platform/keybinding/common/keybindingsRegistry.zig");
        const contextkey = @import("../vs/platform/contextkey/common/contextkey.zig");
        const self = try allocator.create(TestShortcutHost);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .editor = editor, .context = undefined, .service = undefined };
        const context = try allocator.create(contextkey.ContextKeyService);
        errdefer allocator.destroy(context);
        context.* = contextkey.ContextKeyService.init(allocator);
        errdefer context.deinit();
        self.context = context;
        // The shared workbench context defines both keys while an editor owns
        // text focus; a standalone editor test host must provide them too.
        const text_focus = try context.createKey("textInputFocus", .{ .boolean = false });
        text_focus.set(.{ .boolean = true });
        const editor_focus = try context.createKey("editorTextFocus", .{ .boolean = false });
        editor_focus.set(.{ .boolean = true });
        var rules = keybindings.KeybindingsRegistry.init(allocator);
        defer rules.deinit();
        for (@import("../vs/editor/editor.all.zig").shortcut_commands) |action| {
            for (action.keybindings) |rule| {
                var keybinding = rule;
                keybinding.id = action.id;
                _ = try rules.registerKeybindingRule(keybinding);
            }
        }
        for (@import("../vs/editor/contrib/clipboard/browser/clipboard.zig").editor_keybindings) |rule| {
            _ = try rules.registerKeybindingRule(rule);
        }
        self.service = try Service.initWithOptions(allocator, .{
            .rules = &.{},
            .contributions = &rules,
            .context = context,
            .executor = .{ .context = self, .execute = executeCommand },
        });
        errdefer self.service.deinit();
        editor.attachKeybindingDispatch(.{ .context = self, .dispatch = dispatchKey, .lookup = lookupKey });
        return self;
    }

    fn destroy(self: *TestShortcutHost) void {
        self.editor.attachKeybindingDispatch(null);
        self.service.deinit();
        self.context.deinit();
        self.allocator.destroy(self.context);
        self.allocator.destroy(self);
    }

    fn executeCommand(context: *anyopaque, command_id: []const u8) !void {
        const self: *TestShortcutHost = @ptrCast(@alignCast(context));
        _ = try self.editor.executeShortcutCommand(command_id);
    }

    fn dispatchKey(context: *anyopaque, _: *anyopaque, event: input.KeyEvent) !bool {
        const self: *TestShortcutHost = @ptrCast(@alignCast(context));
        return self.service.dispatch(event);
    }

    fn lookupKey(context: *anyopaque, allocator: std.mem.Allocator, command_id: []const u8) !?@import("../vs/base/common/keybindings.zig").ResolvedKeybinding {
        const self: *TestShortcutHost = @ptrCast(@alignCast(context));
        return self.service.service.lookupKeybinding(allocator, command_id, false);
    }
};

fn dispatch(editor: *Editor, event: input.KeyEvent, is_pasting: *bool) bool {
    return editorInputDispatch.dispatch(editor, event, is_pasting);
}

fn disableHelixForVim(context: *anyopaque) void {
    const helix: *HelixRuntime = @ptrCast(@alignCast(context));
    if (helix.isEnabled()) helix.setEnabledPersistent(false) catch {};
}

fn disableVimForHelix(context: *anyopaque) void {
    const vim: *VimRuntime = @ptrCast(@alignCast(context));
    if (vim.isEnabled()) vim.setEnabledPersistent(false) catch {};
}

test "app: q inserts text" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "hello", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var pasting = false;
    const q_event = input.KeyEvent{ .key = .{ .text = "q" } };
    try std.testing.expect(!dispatch(editor, q_event, &pasting));
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("qhello", line.items);
    try std.testing.expect(editor.isDirty());
}

test "app: move lines and line comment shortcuts" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "a\nb", "test.zig", 40, 8, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    var pasting = false;
    const alt_down = input.KeyEvent{ .key = .down, .mods = .{ .alt = true } };
    try std.testing.expect(!dispatch(editor, alt_down, &pasting));
    const first = try editor.model.getLineContent(1);
    defer first.deinit();
    try std.testing.expectEqualStrings("b", first.items);

    const ctrl_slash = input.KeyEvent{ .key = .{ .char = '/' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_slash, &pasting));
    const second = try editor.model.getLineContent(2);
    defer second.deinit();
    try std.testing.expectEqualStrings("// a", second.items);

    const ctrl_l = input.KeyEvent{ .key = .{ .char = 'l' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_l, &pasting));
    try std.testing.expectEqual(@as(usize, 2), editor.modelSelection().endLineNumber);
}

test "app: folding shortcuts fold and unfold the current region" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(
        allocator,
        io,
        "class A {\n  void f() {\n    x();\n  }\n}",
        "test.zig",
        40,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    var pasting = false;
    const ctrl_k = input.KeyEvent{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } };
    const ctrl_l = input.KeyEvent{ .key = .{ .char = 'l' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_k, &pasting));
    try std.testing.expect(!dispatch(editor, ctrl_l, &pasting));
    try std.testing.expectEqual(@as(usize, 2), editor.viewLineCount());

    try std.testing.expect(!dispatch(editor, ctrl_k, &pasting));
    try std.testing.expect(!dispatch(editor, ctrl_l, &pasting));
    try std.testing.expectEqual(@as(usize, 5), editor.viewLineCount());
}

test "app: jump to bracket shortcut" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "(a)", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    var pasting = false;
    const ctrl_backslash = input.KeyEvent{ .key = .{ .char = '\\' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_backslash, &pasting));
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().column);
}

test "app: indent lines shortcut" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "a", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    var pasting = false;
    const ctrl_bracket = input.KeyEvent{ .key = .{ .char = ']' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(!dispatch(editor, ctrl_bracket, &pasting));
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    try std.testing.expectEqualStrings("    a", line.items);
}

test "app: typing an open bracket auto-closes it" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var catalog = try @import("../vs/workbench/services/language/common/languageCatalog.zig").WorkbenchLanguageCatalog.create(allocator, io);
    defer catalog.deinit();
    var editor = try editor_all.createFromTextWithLanguageCatalog(allocator, io, "", "test.zig", 40, 8, catalog.interface());
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    var pasting = false;
    const open_paren = input.KeyEvent{ .key = .{ .text = "(" } };
    try std.testing.expect(!dispatch(editor, open_paren, &pasting));

    const value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("()", value.items);
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().column);
}

// Regression: the decoder used to drop 0x06, so Ctrl-F never reached the app.
test "app: Ctrl-F opens the find bar through the byte decoder" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "alpha beta\nalpha gamma",
        "test.txt",
        100,
        8,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const find = try FindController.init(allocator, editor, .{
        .context = view,
        .set = setViewDecorations,
    });
    defer find.deinit();
    find.widget().layout_context = view;
    find.widget().on_layout = requestViewRender;
    // Keep the search string empty regardless of the seeding default; this
    // test covers the Ctrl-F byte decoder and the widget's open/close state.
    find.setSeedSearchStringFromSelection(.never);
    editor.setFindController(find, FindController.startFromContext);
    try view.addOverlayWidget(find.widget().interface());
    defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

    const hover = try ContentHoverController.init(allocator, editor.model, &.{}, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);

    var word_sink = View.ModelDecorationSink{ .model = editor.model, .owner = 3 };
    const word_highlighter = try WordHighlighterContribution.init(allocator, editor, .{
        .context = view,
        .decoration_context = word_sink.context(),
        .has_text_focus = viewHasEditorFocus,
        .set_decorations = View.ModelDecorationSink.set,
        .request_frame = viewRequestFrame,
    }, .{});
    defer word_highlighter.deinit();

    var pasting = false;
    var open_events = try ui.input.decodeKeys(allocator, "\x06");
    defer open_events.deinit(allocator);
    for (open_events.items) |*event| {
        try std.testing.expect(!try handleKeyEvent(view.interface(), hover, word_highlighter, null, editor, event, &pasting, 0, null));
    }

    try std.testing.expect(find.isOpen());
    try std.testing.expectEqualStrings("", find.state.search_string);

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const open_row = try view.surface.grid().rowText(allocator, 0);
    defer allocator.free(open_row);
    try std.testing.expect(std.mem.indexOf(u8, open_row, "Find") != null);
    try std.testing.expect(view.surface.document().focusedElement() != null);

    // Escape is handled by the widget, not inserted into the document.
    var close_events = try ui.input.decodeKeys(allocator, "\x1b");
    defer close_events.deinit(allocator);
    for (close_events.items) |*event| {
        try std.testing.expect(!try handleKeyEvent(view.interface(), hover, word_highlighter, null, editor, event, &pasting, 0, null));
    }
    try std.testing.expect(!find.isOpen());

    try view.refresh();
    try view.renderAnsi(&out.writer);
    const closed_row = try view.surface.grid().rowText(allocator, 0);
    defer allocator.free(closed_row);
    try std.testing.expect(std.mem.indexOf(u8, closed_row, "Find") == null);
}

test "app: the word under the caret highlights its occurrences" {
    const allocator = std.testing.allocator;
    defer word_character_classifier.freeWordClassifierCache();
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "word word word other", "test.txt", 60, 5);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var word_sink = View.ModelDecorationSink{ .model = editor.model, .owner = 3 };
    const word_highlighter = try WordHighlighterContribution.init(allocator, editor, .{
        .context = view,
        .decoration_context = word_sink.context(),
        .has_text_focus = viewHasEditorFocus,
        .set_decorations = View.ModelDecorationSink.set,
        .request_frame = viewRequestFrame,
    }, .{});
    var queue = @import("../vs/base/common/windowDispatch.zig").Queue{ .io = io };
    defer word_highlighter.deinit();
    word_highlighter.attachWindow(&queue);

    try std.testing.expect(queue.dispatch(word_highlighter.word_highlighter.?.pending_deadline_ms.?));

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const gutter = editor.gutterWidth();
    const grid = view.surface.grid();
    for ([_]usize{ 0, 5, 10 }) |offset| {
        const background = ui.cell.unpackColor(grid.bg[grid.index(gutter + offset, 0)]);
        try std.testing.expectEqual(@as(u8, 71), background.r);
        try std.testing.expectEqual(@as(u8, 71), background.g);
        try std.testing.expectEqual(@as(u8, 71), background.b);
    }
    // `other` is not an occurrence of `word`.
    const other = ui.cell.unpackColor(grid.bg[grid.index(gutter + 16, 0)]);
    try std.testing.expectEqual(@as(u8, 32), other.r);

    // Move to `other`: the old highlights are replaced.
    try editor.setCursorPosition(Position.init(1, 17));
    try std.testing.expect(queue.dispatch(word_highlighter.word_highlighter.?.pending_deadline_ms.?));
    try view.refresh();
    try view.renderAnsi(&out.writer);

    const moved = ui.cell.unpackColor(view.surface.grid().bg[view.surface.grid().index(gutter + 0, 0)]);
    try std.testing.expectEqual(@as(u8, 32), moved.r);
}

test "app: hover coordinate host uses the wrapped segment start" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "aaaa bbbb cccc dddd", "test.zig", 20, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    try std.testing.expectEqual(@as(usize, 1), viewModelColumnAtViewLineStart(view, Position.init(1, 3)));
    // The final word wraps to the second view line. The gutter width decides
    // where the break lands, so derive the expected column from the view line
    // data instead of hard-coding a text-area width.
    const wrapped = editor.viewPositionOfModelPosition(Position.init(1, 18));
    try std.testing.expect(wrapped.lineNumber > 1);
    const wrapped_data = try editor.viewLineData(wrapped.lineNumber);
    const expected_column = editor.modelColumnOfViewPosition(wrapped.lineNumber, wrapped_data.minColumn);
    try std.testing.expectEqual(expected_column, viewModelColumnAtViewLineStart(view, Position.init(1, 18)));
}

const TestHoverProvider = struct {
    fn provide(_: *anyopaque, _: @import("../vs/editor/common/model.zig").ITextModel, _: Position, _: @import("../vs/base/common/cancellation.zig").CancellationToken, _: ?*const languages.HoverContext) !?languages.Hover {
        return .{ .range = Range.init(1, 7, 1, 12), .contents = &.{.{ .value = "**value**" }} };
    }
};

test "app: hovering a word shows the rendered markdown hover" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(allocator, io, "const value = 42;\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore\nmore", "test.zig", 60, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    var context: u8 = 0;
    const providers = [_]languages.HoverProvider{.{ .context = &context, .provide_hover = TestHoverProvider.provide }};
    var participant = MarkdownHoverParticipant.init(allocator, editor.model, &providers);
    defer participant.deinit();
    const participants = [_]hoverTypes.IEditorHoverParticipant{participant.interface()};

    const hover = try ContentHoverController.init(allocator, editor.model, &participants, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
        .coordinates = .{
            .context = view,
            .model_column_at_view_line_start = viewModelColumnAtViewLineStart,
        },
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);
    const hover_widget = hover.widget().contentWidget();
    try view.addContentWidget(hover_widget);
    // Manual test registrations have the same lifetime contract as
    // MountedHover: detach the node before freeing its widget owner.
    defer view.removeContentWidget(hover_widget.get_id(hover_widget.context)) catch {};
    // Establish the viewport before generating browser-equivalent hover input.
    try view.refresh();
    try view.paint();

    const target = editorBrowser.MouseTarget{
        .type = .content_text,
        .position = Position.init(1, 7),
        .range = Range.init(1, 7, 1, 7),
        .mouse_column = 10,
    };
    const event = hoverTypes.EditorMouseEvent{ .target = target, .x = 9, .y = 0 };
    hover.onMouseMove(event);
    try std.testing.expect(!hover.isVisible());

    const now = time_compat.milliTimestamp(std.testing.io);
    _ = hover.onTick(now + 1000); // async half of the hover delay
    _ = hover.onTick(now + 2000); // sync half
    try std.testing.expect(hover.isVisible());

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const box = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '╭'), grid.cluster[grid.index(box.left, box.top)]);
    try std.testing.expectEqual(@as(u32, '╯'), grid.cluster[grid.index(box.left + box.width - 1, box.top + box.height - 1)]);

    var found_word = false;
    for (0..5) |row| {
        const text = try view.surface.grid().rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "value") != null) found_word = true;
    }
    try std.testing.expect(found_word);

    // The word range is highlighted below the hover (the dark-theme
    // `hoverHighlight` composited over the editor background).
    const highlighted = ui.cell.unpackColor(grid.bg[grid.index(editor.gutterWidth() + 6, 0)]);
    try std.testing.expectEqual(@as(u8, 32), highlighted.r);
    try std.testing.expectEqual(@as(u8, 42), highlighted.g);
    try std.testing.expectEqual(@as(u8, 52), highlighted.b);

    // Leaving the text hides the hover and clears the highlight.
    var leave = event;
    leave.target.type = .gutter_line_numbers;
    hover.onEditorMouseLeave(leave);
    try std.testing.expect(!hover.isVisible());
    try view.refresh();
    try view.renderAnsi(&out.writer);
    const cleared = ui.cell.unpackColor(view.surface.grid().bg[view.surface.grid().index(editor.gutterWidth() + 6, 0)]);
    // Back to the current-line background, not the hover highlight.
    try std.testing.expectEqual(@as(u8, 32), cleared.r);
    try std.testing.expectEqual(@as(u8, 32), cleared.g);
    try std.testing.expectEqual(@as(u8, 36), cleared.b);

    // Show it again, click inside the box and close it with Escape. The click
    // focuses the hover, Escape gives the keyboard back to the editor.
    hover.onMouseMove(event);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 3000);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 4000);
    try std.testing.expect(hover.isVisible());
    try view.refresh();
    try view.renderAnsi(&out.writer);

    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    var down = ui.MouseEvent{
        .kind = .down,
        .x = entry.left + 2,
        .y = entry.top + 1,
        .button = .left,
    };
    _ = try view.dispatchMouse(&down);
    var release = down;
    release.kind = .up;
    _ = try view.dispatchMouse(&release);
    try std.testing.expect(view.surface.document().focusedElement() != null);
    try std.testing.expect(hover.isFocused());

    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(view.dispatchKey(&escape));
    try std.testing.expect(!hover.isVisible());
    try std.testing.expectEqual(view.root_node.?, view.surface.document().focusedElement().?);

    // Programmatic scroll delivers the same editor event without a native
    // mouse-wheel sample, and the hover disappears before another frame.
    hover.onMouseMove(event);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 3000);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 4000);
    try std.testing.expect(hover.isVisible());
    _ = editor.setTopViewLine(3);
    try std.testing.expect(!hover.isVisible());
}

test "app: quick input owns keyboard focus with an empty editor and extension host" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const window = try TestWindow.init(allocator, io, &.{}, 90, 24);
    defer window.deinit();
    const workbench = window.workbench;
    workbench.focusEditor();
    try std.testing.expectEqual(.editor, workbench.focus);
    try std.testing.expect(workbench.activeTab() == null);

    const InlineCompletions = struct {
        dismissals: usize = 0,
        accepts: usize = 0,

        fn hasSuggestion(_: *@This()) bool {
            return true;
        }

        fn handleTab(self: *@This()) !bool {
            self.accepts += 1;
            return true;
        }

        fn dismiss(self: *@This()) void {
            self.dismissals += 1;
        }
    };
    var completions = InlineCompletions{};
    const host: ?*InlineCompletions = &completions;
    var needs_render = false;

    // A file picker is opened from the watermark/empty editor group. Merely
    // having a live extension host must not swallow typed characters.
    var open = ui.KeyEvent{ .key = .{ .char = 'p' }, .mods = .{ .ctrl = true } };
    try std.testing.expect(try handleQuickInputOrInlineCompletionKey(workbench, host, &open, &needs_render));
    try std.testing.expect(workbench.isQuickAccessOpen());
    for ("tests") |ch| {
        var typed = ui.KeyEvent{ .key = .{ .char = ch } };
        try std.testing.expect(try handleQuickInputOrInlineCompletionKey(workbench, host, &typed, &needs_render));
    }
    try std.testing.expectEqualStrings("tests", workbench.quick_access.controller.pickerRef().value.items);

    var tab = ui.KeyEvent{ .key = .tab };
    try std.testing.expect(try handleQuickInputOrInlineCompletionKey(workbench, host, &tab, &needs_render));
    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(try handleQuickInputOrInlineCompletionKey(workbench, host, &escape, &needs_render));
    try std.testing.expect(!workbench.isQuickAccessOpen());

    // Without an editor, neither ordinary keys nor editor-only keys are
    // consumed by the inline suggestion handler.
    var typed = ui.KeyEvent{ .key = .{ .char = 'x' } };
    try std.testing.expect(!try handleQuickInputOrInlineCompletionKey(workbench, host, &typed, &needs_render));
    try std.testing.expect(!try handleQuickInputOrInlineCompletionKey(workbench, host, &tab, &needs_render));
    try std.testing.expect(!try handleQuickInputOrInlineCompletionKey(workbench, host, &escape, &needs_render));
    try std.testing.expectEqual(@as(usize, 0), completions.accepts);
    try std.testing.expectEqual(@as(usize, 0), completions.dismissals);

    // A real editor has focus again. While the picker owns focus, Escape
    // closes it rather than rejecting a pending inline suggestion.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "inline.txt", .data = "sample" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "inline.txt", &path_buffer);
    try workbench.openPath(path_buffer[0..path_len]);
    workbench.focusEditor();
    const editor_tab = workbench.activeTab().?;
    try std.testing.expect(editor_tab.view.isFocused());
    try std.testing.expect(try handleQuickInputOrInlineCompletionKey(workbench, host, &open, &needs_render));
    try std.testing.expect(!editor_tab.view.isFocused());
    try std.testing.expect(try handleQuickInputOrInlineCompletionKey(workbench, host, &escape, &needs_render));
    try std.testing.expect(!workbench.isQuickAccessOpen());
    try std.testing.expectEqual(@as(usize, 0), completions.dismissals);
    try std.testing.expect(editor_tab.view.isFocused());

    // With the editor focused and no overlay, the existing Escape behavior
    // still rejects the session's pending inline suggestion.
    try std.testing.expect(try handleQuickInputOrInlineCompletionKey(workbench, host, &escape, &needs_render));
    try std.testing.expectEqual(@as(usize, 1), completions.dismissals);
}

test "app: vim motions reach the hover before the extension key handler" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "hover-vim.txt", .data = "const value = 1;\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "hover-vim.txt", &path_buffer);

    const workbench_window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 80, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    const tab = workbench.activeTab().?;
    try workbench.enableLanguageFeatures();
    var context: u8 = 0;
    const registration = try workbench.language_features.?.hover_provider.register(.{ .language = "*" }, .{ .context = &context, .provide_hover = TestHoverProvider.provide });
    defer registration.dispose();
    try tab.editor.setCursorPosition(Position.init(1, 7));
    try std.testing.expect(try workbench.showHover());
    try std.testing.expect(tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isVisible());

    const FakeHost = struct {
        calls: usize = 0,

        fn dispatchKey(self: *@This(), event: *ui.KeyEvent) bool {
            self.calls += 1;
            return switch (event.key) {
                .char => |char| char == 'j',
                else => false,
            };
        }
    };
    var host = FakeHost{};
    var motion = ui.KeyEvent{ .key = .{ .char = 'j' } };

    // `gh` opened this hover from the keyboard. The motion key reaches the
    // hover contribution before Vim, so the popup disappears while Vim still
    // receives the key and moves the cursor.
    try std.testing.expect(dispatchExtensionKey(workbench, &host, &motion));
    try std.testing.expectEqual(@as(usize, 1), host.calls);
    try std.testing.expect(!tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isVisible());

    // A focused hover owns the keyboard: the extension handler is skipped and
    // the normal view dispatch gives the key to the hover box.
    try std.testing.expect(try workbench.showHover());
    try std.testing.expect(try workbench.showHover());
    try std.testing.expect(tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isFocused());
    host.calls = 0;
    try std.testing.expect(!dispatchExtensionKey(workbench, &host, &motion));
    try std.testing.expectEqual(@as(usize, 0), host.calls);
    try std.testing.expect(tab.editor.getInstantiatedContribution(@import("../vs/editor/contrib/hover/browser/contentHoverController.zig").ContentHoverController).?.isVisible());
}

test "app: hover renders a GFM table and task list" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // The fenced code block is highlighted by the workbench-owned tokenizer;
    // register it explicitly so the test is independent of suite order.
    @import("../vs/workbench/services/textMate/browser/textMateTokenizationFeature.zig").ensureTokenizer(io, "zig");
    const editor = try editor_all.createFromText(allocator, io, "value here", "test.zig", 72, 80);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const CancellationToken = @import("../vs/base/common/cancellation.zig").CancellationToken;
    const Provider = struct {
        contents: [1]languages.IMarkdownString = .{.{ .value =
        \\| name | value |
        \\|---|---|
        \\| alpha | 1 |
        \\
        \\- [x] done
        \\
        \\> A quote that wraps in the hover box should keep its left border on both rows.
        \\
        \\```zig
        \\const answer = 42;
        \\```
        }},
        range: Range = .{ .startLineNumber = 1, .startColumn = 1, .endLineNumber = 1, .endColumn = 6 },

        fn provide(
            context: *anyopaque,
            _: ITextModel,
            _: Position,
            _: CancellationToken,
            _: ?*const languages.HoverContext,
        ) anyerror!?languages.Hover {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .contents = &self.contents, .range = self.range };
        }
    };
    var provider = Provider{};
    const providers = [_]languages.HoverProvider{.{
        .context = &provider,
        .provide_hover = Provider.provide,
    }};

    var participant = MarkdownHoverParticipant.init(allocator, editor.model, &providers);
    defer participant.deinit();
    const participants = [_]hoverTypes.IEditorHoverParticipant{participant.interface()};

    const hover = try ContentHoverController.init(allocator, editor.model, &participants, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
        .coordinates = .{
            .context = view,
            .model_column_at_view_line_start = viewModelColumnAtViewLineStart,
        },
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);
    const hover_widget = hover.widget().contentWidget();
    try view.addContentWidget(hover_widget);
    // Manual test registrations have the same lifetime contract as
    // MountedHover: detach the node before freeing its widget owner.
    defer view.removeContentWidget(hover_widget.get_id(hover_widget.context)) catch {};
    // Establish the viewport before generating browser-equivalent hover input.
    try view.refresh();
    try view.paint();

    const target = editorBrowser.MouseTarget{
        .type = .content_text,
        .position = Position.init(1, 3),
        .range = Range.init(1, 1, 1, 6),
        .mouse_column = 3,
    };
    hover.onMouseMove(.{ .target = target, .x = 2, .y = 0 });
    const now = time_compat.milliTimestamp(std.testing.io);
    _ = hover.onTick(now + 1000);
    _ = hover.onTick(now + 2000);
    try std.testing.expect(hover.isVisible());

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const box = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    const grid = view.surface.grid();
    try std.testing.expectEqual(@as(u32, '╭'), grid.cluster[grid.index(box.left, box.top)]);
    try std.testing.expectEqual(@as(u32, '╯'), grid.cluster[grid.index(box.left + box.width - 1, box.top + box.height - 1)]);

    var found_table = false;
    var found_cell = false;
    var found_task = false;
    var found_quote_continuation = false;
    const keyword_color = ui.cell.packColor(.{ .r = 197, .g = 134, .b = 192 });
    var found_keyword = false;
    for (grid.fg) |foreground| {
        if (foreground == keyword_color) found_keyword = true;
    }
    for (0..grid.rows) |row| {
        const text = try grid.rowText(allocator, row);
        defer allocator.free(text);
        if (std.mem.indexOf(u8, text, "┌") != null) found_table = true;
        if (std.mem.indexOf(u8, text, "alpha") != null) found_cell = true;
        if (std.mem.indexOf(u8, text, "☑ done") != null) {
            const col = std.mem.indexOfScalar(u32, grid.cluster[row * grid.cols ..][0..grid.cols], '☑').?;
            const checkbox = (try view.surface.elementFromPoint(col, row)) orelse return error.MissingCheckbox;
            try std.testing.expect(checkbox.isCheckbox() and checkbox.isChecked() and checkbox.isDisabled());
            found_task = true;
        }
        if (std.mem.indexOf(u8, text, "both rows") != null and
            std.mem.indexOf(u8, text, "││") != null)
        {
            found_quote_continuation = true;
        }
    }
    try std.testing.expect(found_table);
    try std.testing.expect(found_cell);
    try std.testing.expect(found_task);
    try std.testing.expect(found_quote_continuation);
    try std.testing.expect(found_keyword);

    hover.hideContentHover();
    try view.refresh();
}

test "app: long hover content scrolls without moving the editor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const editor = try editor_all.createFromText(
        allocator,
        io,
        "value\nvalue\nvalue\nvalue\nvalue\nvalue\nvalue\nvalue\nvalue\nvalue",
        "test.zig",
        40,
        10,
    );
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();

    const LongProvider = struct {
        contents: [1]languages.IMarkdownString = undefined,

        fn provide(context: *anyopaque, _: ITextModel, _: Position, _: @import("../vs/base/common/cancellation.zig").CancellationToken, _: ?*const languages.HoverContext) anyerror!?languages.Hover {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.contents[0] = .{ .value = "one\n\ntwo\n\nthree\n\nfour\n\nfive\n\nsix\n\nseven\n\neight\n\nnine\n\nten" };
            return .{ .contents = &self.contents, .range = Range.init(1, 1, 1, 5) };
        }
    };
    var long_provider = LongProvider{};
    const providers = [_]languages.HoverProvider{.{
        .context = &long_provider,
        .provide_hover = LongProvider.provide,
    }};

    var participant = MarkdownHoverParticipant.init(allocator, editor.model, &providers);
    defer participant.deinit();
    const participants = [_]hoverTypes.IEditorHoverParticipant{participant.interface()};
    const hover = try ContentHoverController.init(allocator, editor.model, &participants, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);
    const hover_widget = hover.widget().contentWidget();
    try view.addContentWidget(hover_widget);
    // Manual test registrations have the same lifetime contract as
    // MountedHover: detach the node before freeing its widget owner.
    defer view.removeContentWidget(hover_widget.get_id(hover_widget.context)) catch {};
    // Establish the viewport before generating browser-equivalent hover input.
    try view.refresh();
    try view.paint();

    const target = editorBrowser.MouseTarget{
        .type = .content_text,
        .position = Position.init(1, 1),
        .range = Range.init(1, 1, 1, 1),
        .mouse_column = 1,
    };
    hover.onMouseMove(.{ .target = target, .x = 3, .y = 0 });
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 1000);
    _ = hover.onTick(time_compat.milliTimestamp(std.testing.io) + 2000);
    try std.testing.expect(hover.isVisible());

    try view.refresh();
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try view.renderAnsi(&out.writer);

    const widget = hover.widget().widget;
    try std.testing.expect(widget.content_rows > widget.visible_rows);
    try std.testing.expect(widget.show_scrollbar);

    const top_before = editor.topViewLine();
    const entry = view.terminal_view_host.viewRef().contentWidgets().entries.items[0];
    var wheel = ui.MouseEvent{
        .kind = .wheel,
        .x = entry.left + 3,
        .y = entry.top + 2,
        .delta_y = 1,
    };
    _ = try view.dispatchMouse(&wheel);
    try std.testing.expect(wheel.default_prevented);
    try std.testing.expect(widget.scroll_top > 0);
    try std.testing.expectEqual(top_before, editor.topViewLine());
}

test "app: decoded clicks, drags and wheel reach the editor" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const text =
        "line0\nline1\nline2\nline3\nline4\nline5\nline6\nline7\nline8\nline9";
    const editor = try editor_all.createFromText(allocator, io, text, "test.txt", 40, 6);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    const view = try View.init(allocator, editor);
    defer view.deinit();
    const find = try FindController.init(allocator, editor, .{
        .context = view,
        .set = setViewDecorations,
    });
    defer find.deinit();
    try view.addOverlayWidget(find.widget().interface());
    defer view.removeOverlayWidget("editor.widget.findWidget") catch {};

    const hover = try ContentHoverController.init(allocator, editor.model, &.{}, .{}, .{
        .context = view,
        .text_height = viewTextHeight,
        .visible_row_of = viewVisibleRowOf,
        .request_frame = viewRequestFrame,
        .focus_editor = viewFocusEditor,
        .set_hover_decoration = viewSetHoverDecoration,
    });
    defer hover.deinit();
    try hover.attachEditorEvents(editor);

    const gutter = editor.gutterWidth();
    var press_buf: [40]u8 = undefined;
    var release_buf: [40]u8 = undefined;
    const press = try std.fmt.bufPrint(&press_buf, "\x1b[<0;{d};2M", .{gutter + 2});
    const release = try std.fmt.bufPrint(&release_buf, "\x1b[<0;{d};2m", .{gutter + 2});

    var buffer: [128]u8 = undefined;
    const events = try std.fmt.bufPrint(&buffer, "{s}{s}", .{ press, release });
    var items = try ui.input.decode(allocator, events);
    defer items.deinit(allocator);
    for (items.items) |*item| {
        switch (item.*) {
            .key, .focus => return error.TestUnexpectedResult,
            .mouse => |*mouse| try handleMouseEvent(view, hover, null, editor, mouse),
        }
    }

    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().lineNumber);
    try std.testing.expectEqual(@as(usize, 2), editor.modelCursorPosition().column);

    // Drag from the start of line 3 five cells to the right.
    var drag_buf: [64]u8 = undefined;
    const drag = try std.fmt.bufPrint(
        &drag_buf,
        "\x1b[<0;{d};3M\x1b[<32;{d};3M\x1b[<0;{d};3m",
        .{ gutter + 1, gutter + 6, gutter + 6 },
    );
    var drag_items = try ui.input.decode(allocator, drag);
    defer drag_items.deinit(allocator);
    for (drag_items.items) |*item| {
        switch (item.*) {
            .key, .focus => return error.TestUnexpectedResult,
            .mouse => |*mouse| try handleMouseEvent(view, hover, null, editor, mouse),
        }
    }
    const selection = editor.modelSelection();
    try std.testing.expectEqual(@as(usize, 3), selection.selectionStartLineNumber);
    try std.testing.expectEqual(@as(usize, 1), selection.selectionStartColumn);
    try std.testing.expectEqual(@as(usize, 6), selection.positionColumn);

    var wheel_items = try ui.input.decode(allocator, "\x1b[<65;1;1M");
    defer wheel_items.deinit(allocator);
    for (wheel_items.items) |*item| {
        switch (item.*) {
            .key, .focus => return error.TestUnexpectedResult,
            .mouse => |*mouse| try handleMouseEvent(view, hover, null, editor, mouse),
        }
    }
    try std.testing.expectEqual(@as(usize, 4), editor.topViewLine());
    try std.testing.expectEqual(@as(usize, 3), editor.modelCursorPosition().lineNumber);

    const value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings(text, value.items);
}

test "app: smart select shortcuts expand and shrink the selection" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "fooBar", "test.txt", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    try editor.setSelections(&[_]Selection{Selection.init(1, 2, 1, 2)});

    var pasting = false;
    const expand = input.KeyEvent{
        .key = .right,
        .mods = .{ .shift = true, .alt = true },
    };
    try std.testing.expect(!dispatch(editor, expand, &pasting));
    try std.testing.expectEqualDeep(Selection.init(1, 1, 1, 4), editor.modelSelection());

    const shrink = input.KeyEvent{
        .key = .left,
        .mods = .{ .shift = true, .alt = true },
    };
    try std.testing.expect(!dispatch(editor, shrink, &pasting));
    try std.testing.expectEqualDeep(Selection.init(1, 2, 1, 2), editor.modelSelection());
}

test "app: in-place replace shortcut cycles the value" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "true", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    var pasting = false;
    const next = input.KeyEvent{
        .key = .{ .char = '.' },
        .mods = .{ .alt = true },
    };
    try std.testing.expect(!dispatch(editor, next, &pasting));
    const value = try editor.model.getValue(.TextDefined, false);
    defer value.deinit();
    try std.testing.expectEqualStrings("false", value.items);
}

test "app: navigation keys resolve through the keybinding registry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "abc", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 3, 1, 3)});

    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    const left = input.KeyEvent{ .key = .left };

    try std.testing.expect(try editor.dispatchShortcut(left));
    try std.testing.expectEqualDeep(Selection.init(1, 2, 1, 2), editor.modelSelection());

    const shift_left = input.KeyEvent{ .key = .left, .mods = .{ .shift = true } };
    try std.testing.expect(try editor.dispatchShortcut(shift_left));
    try std.testing.expectEqualDeep(Selection.init(1, 2, 1, 1), editor.modelSelection());

    // Smart selection is registered now and resolves through the host.
    const alt_shift_left = input.KeyEvent{ .key = .left, .mods = .{ .alt = true, .shift = true } };
    try std.testing.expect(try editor.dispatchShortcut(alt_shift_left));

    // Unregistered combinations keep falling back to the legacy dispatch.
    const ctrl_alt_left = input.KeyEvent{ .key = .left, .mods = .{ .ctrl = true, .alt = true } };
    try std.testing.expect(!(try editor.dispatchShortcut(ctrl_alt_left)));
}

test "app: editing keys resolve through the keybinding registry" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var editor = try editor_all.createFromText(allocator, io, "abc", "test.zig", 40, 8);
    defer {
        editor.deinit();
        allocator.destroy(editor);
    }

    try editor.setSelections(&[_]Selection{Selection.init(1, 3, 1, 3)});
    var shortcuts = try TestShortcutHost.create(allocator, editor);
    defer shortcuts.destroy();

    try std.testing.expect(try editor.dispatchShortcut(.{ .key = .enter }));

    try std.testing.expectEqual(@as(usize, 2), editor.model.getLineCount());

    try std.testing.expect(try editor.dispatchShortcut(.{ .key = .backspace }));
    try std.testing.expectEqual(@as(usize, 1), editor.model.getLineCount());

    try std.testing.expect(try editor.dispatchShortcut(.{ .key = .tab }));
    const line = try editor.model.getLineContent(1);
    defer line.deinit();
    // The default language configuration inserts spaces up to the tab stop;
    // the caret sits after "ab" once the newline is removed.
    try std.testing.expectEqualStrings("ab  c", line.items);
}

test "app: std.log routes engine diagnostics to the log file" {
    const allocator = std.testing.allocator;
    const buffer_log = @import("../vs/platform/log/common/bufferLog.zig");
    var sink: buffer_log.BufferLogger = undefined;
    sink.init(allocator, .debug);
    defer sink.deinit();

    const previous = std_log_sink;
    defer std_log_sink = previous;
    std_log_sink = sink.interface();

    logStd(.warn, .osc_iterm2, "unimplemented OSC 1337: {s}", .{"RemoteHost"});

    try std.testing.expectEqual(@as(usize, 1), sink.buffer.items.len);
    try std.testing.expectEqual(log_module.LogLevel.warning, sink.buffer.items[0].level);
    try std.testing.expectEqualStrings("osc_iterm2: unimplemented OSC 1337: RemoteHost", sink.buffer.items[0].message);
}

test "app: Helix mouse reset keeps wrapped sticky header and body click targets" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    // Keep the sticky parent on line 81. The body fits in 50 model lines
    // but overflows the viewport once its indented calls wrap at 60 columns.
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    for (0..80) |_| try source.appendSlice(allocator, "// preceding code\n");
    try source.appendSlice(allocator, "function buildHost() {\n");
    for (0..32) |_| try source.appendSlice(allocator, "    bundle.add('extensions/language-features/client/dist/node/extension.js');\n");
    try source.appendSlice(allocator, "}\n");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.js", .data = source.items });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path_len = try tmp.dir.realPathFile(io, "build.js", &path_buffer);
    const window = try TestWindow.init(allocator, io, &.{path_buffer[0..path_len]}, 92, 53);
    defer window.deinit();
    const workbench = window.workbench;
    const tab = workbench.activeTab().?;
    const editor = tab.editor;
    const view = View.nativeView(tab.view);
    const helix = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer helix.deinit();
    try helix.enable();
    editor.setWordWrapOverride(.on);
    editor.setViewport(60, 50);
    // This test pins the wrapped-row sticky targets; scroll-beyond would let
    // the viewport start past the last sticky parent.
    editor.viewLayout().configure(false, 0, 0, 0);

    const Sticky = @import("../vs/editor/contrib/stickyScroll/browser/stickyScrollController.zig").StickyScrollController;
    const sticky = editor.getContribution(Sticky).?;
    sticky.getStickyScrollCandidateProvider().default_model = .indentation_model;
    try sticky.getStickyScrollCandidateProvider().update();

    // External cursor change, then wheel scroll away from that old caret.
    try editor.setPosition(Position.init(1, 12));
    _ = editor.setTopViewLine(editor.viewLineCount());
    try view.refresh();
    try view.paint();
    try std.testing.expectEqual(@as(usize, 81), sticky.widget.getLineNumberAt(0).?);
    const top = editor.scrollTop();
    // Same modal reset that app invokes before the mouse-down is delivered.
    helix.host.?.resetKeyInput();
    try std.testing.expectEqual(top, editor.scrollTop());
    const x = editor.gutterWidth() + 12;
    var down = ui.MouseEvent{ .kind = .down, .x = x, .y = 0, .button = .left };
    _ = try view.dispatchMouse(&down);
    var up = ui.MouseEvent{ .kind = .up, .x = x, .y = 0, .button = .left };
    _ = try view.dispatchMouse(&up);
    try std.testing.expectEqual(@as(usize, 81), editor.modelCursorPosition().lineNumber);

    // Repeat after sticky navigation: body selection must resolve the visible
    // wrapped row and keep the viewport at the same scroll offset.
    _ = editor.setTopViewLine(editor.viewLineCount());
    try view.refresh();
    try view.paint();
    const body_y = sticky.getStickyScrollWidgetHeight() + 3;
    const target = try view.mouseTargetAt(x, body_y);
    const expected = target.position.?;
    const body_top = editor.scrollTop();
    helix.host.?.resetKeyInput();
    try std.testing.expectEqual(body_top, editor.scrollTop());
    down = .{ .kind = .down, .x = x, .y = body_y, .button = .left };
    _ = try view.dispatchMouse(&down);
    up = .{ .kind = .up, .x = x, .y = body_y, .button = .left };
    _ = try view.dispatchMouse(&up);
    try std.testing.expectEqual(expected, editor.modelCursorPosition());
    try std.testing.expectEqual(body_top, editor.scrollTop());
}

test "app: registering an activity preserves Vim prompt focus between frames" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "modal.txt", .data = "ModalText\n" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(io, "modal.txt", &path);
    const window = try TestWindow.init(allocator, io, &.{path[0..len]}, 140, 40);
    defer window.deinit();
    const workbench = window.workbench;
    const vim = try VimRuntime.init(allocator, workbench.builtin_host);
    defer vim.deinit();
    try vim.enable();
    const host = vim.host.?;
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(workbench, &out.writer);
    var keys = try input.decodeKeys(allocator, ":e 猫x\x1b[D\x7f");
    defer keys.deinit(allocator);
    const backspace = keys.items.len - 1;
    for (keys.items[0..backspace]) |*key| try std.testing.expect(host.dispatchKey(key));
    try terminal_workbench.renderFrame(workbench, &out.writer);
    const box = workbench.statusbar.main_part.activeInput() orelse return error.MissingPrompt;
    const node = box.currentNode() orelse return error.MissingPromptNode;
    try std.testing.expect(node.ownerDocument().focusedElement() == node);
    try std.testing.expectEqualStrings("e 猫x", box.getValue());

    // The extension host can contribute a view after the prompt is painted
    // and before the next key. No intervening render should be necessary.
    try workbench.activity_bar_part.addActivity(.{ .id = "test.view", .name = "Test View" });
    try std.testing.expect(host.dispatchKey(&keys.items[backspace]));
    try std.testing.expectEqualStrings("e x", box.getValue());
    try std.testing.expect(node.ownerDocument().focusedElement() == node);
}

test "app: Helix pattern prompts mount an editable status input and release focus" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "prompt.txt", .data = "hello world" });
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPathFile(io, "prompt.txt", &path);
    const window = try TestWindow.init(allocator, io, &.{path[0..len]}, 92, 24);
    defer window.deinit();
    const workbench = window.workbench;
    const helix = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer helix.deinit();
    try helix.enable();
    const host = helix.host.?;
    const part = workbench.statusbar.main_part;
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    for ("/?sS", [_][]const u8{ "NOR search:", "NOR search:", "NOR select:", "NOR split:" }) |key, label| {
        try std.testing.expect(host.dispatchKey(&.{ .key = .{ .char = key } }));
        try terminal_workbench.renderFrame(workbench, &out.writer);
        const box = part.activeInput() orelse return error.MissingPrompt;
        const node = box.currentNode() orelse return error.MissingPromptNode;
        try std.testing.expect(node.ownerDocument().focusedElement() == node);
        try std.testing.expectEqualStrings(label, part.model.findEntry("helix.status").?.item.text());
        try std.testing.expect(box.isEmpty());
        try std.testing.expect(host.dispatchKey(&.{ .key = .{ .text = "h猫" } }));
        try std.testing.expect(host.dispatchKey(&.{ .key = .left }));
        try std.testing.expect(host.dispatchKey(&.{ .key = .delete }));
        try terminal_workbench.renderFrame(workbench, &out.writer);
        try std.testing.expectEqualStrings("h", box.getValue());
        try std.testing.expect(box.focused);
        try std.testing.expect(host.dispatchKey(&.{ .key = .escape }));
        try std.testing.expect(part.activeInput() == null);
    }
}

test "app: Helix and Vim modal runtimes disable each other" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "modal.txt", .data = "hello\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{}\n" });
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const relative_len = try tmp.dir.realPathFile(io, "modal.txt", &path_buffer);
    const relative = path_buffer[0..relative_len];
    var settings_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const settings_len = try tmp.dir.realPathFile(io, "settings.json", &settings_buffer);
    const settings_path = settings_buffer[0..settings_len];

    const workbench_window = try TestWindow.init(allocator, io, &.{relative}, 80, 24);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.setUserSettingsPaths(&.{settings_path});

    const vim = try VimRuntime.init(allocator, workbench.builtin_host);
    defer vim.deinit();
    const helix = try HelixRuntime.init(allocator, workbench.builtin_host);
    defer helix.deinit();
    vim.setOnEnable(.{ .context = helix, .on_enable = disableHelixForVim });
    helix.setOnEnable(.{ .context = vim, .on_enable = disableVimForHelix });

    const Persistence = struct {
        fn wait(wb: *Workbench) !void {
            const service = wb.configuration orelse return error.ConfigurationUnavailable;
            for (0..5000) |_| {
                if (service.update_group.token.load(.acquire) == null) return;
                _ = wb.window_events.dispatch(time_compat.milliTimestamp(std.testing.io));
                std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            return error.ConfigurationUpdateTimedOut;
        }
    };
    const part = workbench.statusbar.main_part;
    const selection_id = "status.editor.selection";
    const handle = part.model.findHandle(selection_id) orelse return error.MissingSelection;
    try workbench.commands.execute("vim.enable");
    try std.testing.expect(vim.isEnabled());
    try std.testing.expect(!helix.isEnabled());

    try workbench.commands.execute("helix.enable");
    try std.testing.expect(helix.isEnabled());
    try std.testing.expect(!vim.isEnabled());
    try Persistence.wait(workbench);
    try std.testing.expect(!workbench.configuration.?.getBool("vim.enabled", true));
    try std.testing.expectEqualStrings("1 sel  Ln 1, Col 1", part.model.findByHandle(handle).?.item.text());

    // Disabling the extension while a prompt is mounted must release DOM
    // focus and restore the existing editor entry without a cursor motion.
    var open = ui.KeyEvent{ .key = .{ .char = ':' } };
    try std.testing.expect(helix.host.?.dispatchKey(&open));
    var out: Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try terminal_workbench.renderFrame(workbench, &out.writer);
    const box = part.activeInput() orelse return error.MissingPrompt;
    const node = box.currentNode() orelse return error.MissingPromptNode;
    try std.testing.expect(node.ownerDocument().focusedElement() == node);
    var paste = ui.KeyEvent{ .key = .{ .text = "e 猫x" } };
    try std.testing.expect(helix.host.?.dispatchKey(&paste));
    try terminal_workbench.renderFrame(workbench, &out.writer);
    try std.testing.expectEqualStrings("e 猫x", box.getValue());
    const rect = box.currentNode().?.boundingRect();
    try std.testing.expect(terminal_workbench.handleStatusbarMouse(workbench, &.{
        .kind = .down,
        .button = .left,
        .x = rect.x.snap() + 2,
        .y = rect.y.snap(),
    }));
    try std.testing.expectEqual(2, box.cursor);

    try workbench.commands.execute("vim.enable");
    try std.testing.expect(vim.isEnabled());
    try std.testing.expect(!helix.isEnabled());
    try Persistence.wait(workbench);
    try std.testing.expect(!workbench.configuration.?.getBool("helix.enabled", true));
    try std.testing.expect(part.activeInput() == null);
    try std.testing.expect(part.model.findEntry("helix.pending") == null);
    try std.testing.expectEqualStrings("Ln 1, Col 1", part.model.findByHandle(handle).?.item.text());
    try terminal_workbench.renderFrame(workbench, &out.writer);
    try std.testing.expect(workbench.frame.prev.text_cursor == null);
}

test "app: shutdown writes the current editor groups before didShutdown" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "one.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "two.txt", .data = "two" });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];
    const one = try std.fs.path.join(allocator, &.{ root, "one.txt" });
    defer allocator.free(one);
    const two = try std.fs.path.join(allocator, &.{ root, "two.txt" });
    defer allocator.free(two);
    const path = try std.fs.path.join(allocator, &.{ root, "session.json" });
    defer allocator.free(path);
    const workbench_window = try TestWindow.init(allocator, io, &.{one}, 60, 20);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    var serializers = EditorFactoryRegistry.init(allocator);
    defer serializers.deinit();
    var file = workbench.createFileSerializer();
    defer file.deinit();
    try serializers.registerEditorSerializer(FileEditorInput.TYPE_ID, file.interface());
    var writer = SessionOnShutdown{ .workbench = workbench, .registry = &serializers, .path = path, .log = null };
    _ = try workbench.core.on_will_shutdown.listen(&writer, SessionOnShutdown.save);
    const DidShutdown = struct {
        writer: *SessionOnShutdown,
        will_calls: u8 = 0,
        calls: u8 = 0,
        fn will(event: WillShutdownEvent, self: *@This()) !void {
            try std.testing.expectEqual(.quit, event.reason);
            self.will_calls += 1;
        }
        fn check(_: void, self: *@This()) !void {
            try std.testing.expectEqual(@as(u8, 1), self.will_calls);
            var restored = (try session.loadPart(self.writer.workbench.allocator, self.writer.workbench.io, self.writer.path)).?;
            defer restored.deinit(self.writer.workbench.allocator);
            try std.testing.expectEqual(@as(usize, 2), restored.groups[0].editors.len);
            self.calls += 1;
        }
    };
    var did = DidShutdown{ .writer = &writer };
    _ = try workbench.core.on_will_shutdown.listen(&did, DidShutdown.will);
    _ = try workbench.core.on_did_shutdown.listen(&did, DidShutdown.check);
    try workbench.openPath(two);
    try std.testing.expect((try session.loadPart(allocator, io, path)) == null);
    workbench.lifecycle.shutdown(.quit);
    workbench.lifecycle.shutdown(.quit);
    try std.testing.expectEqual(@as(u8, 1), did.calls);
}

test "app: shutdown completion exits the host after Save All" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "quit.txt", .data = "alpha" });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const path = try std.fs.path.join(allocator, &.{ root_buffer[0..root_len], "quit.txt" });
    defer allocator.free(path);

    const workbench_window = try TestWindow.init(allocator, io, &.{path}, 40, 9);
    const workbench = workbench_window.workbench;
    defer workbench_window.deinit();
    try workbench.activeTab().?.ensureControllers();
    try workbench.activeTab().?.editor.insertText("x");

    var exit = ShutdownExit{};
    _ = try workbench.core.on_did_shutdown.listen(&exit, ShutdownExit.onDidShutdown);

    // The lifecycle veto accepts Save All; the dialog closes before the save
    // completes on the worker, so the host only sees the shutdown after the
    // completion is dispatched.
    try workbench.commands.execute(desktop.quit_id);
    try std.testing.expect(workbench.isDialogOpen());
    var enter = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(terminal_workbench.handleDialogKey(workbench, &enter));

    const deadline = time_compat.milliTimestamp(io) + 5000;
    while (!exit.requested) {
        if (time_compat.milliTimestamp(io) >= deadline) return error.QuitTimeout;
        _ = workbench.window_events.dispatch(time_compat.milliTimestamp(io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    // Upstream closes the window, not the editors.
    try std.testing.expectEqual(@as(usize, 1), workbench.tabCount());
    try std.testing.expect(!workbench.activeTab().?.editor.isDirty());
}

test "app: reload flushes dirty file and untitled backups and restores both editors" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "reload.txt", .data = "original\r\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "reload.txt", a);
    defer a.free(path);
    var backups = BackupService.init(a);
    defer backups.deinit();
    var file = FileEditorSerializer.init(a, io, 70, 20);
    defer file.deinit();
    file.backups = &backups;
    var untitled: @import("../vs/workbench/common/editor/textResourceEditorInput.zig").UntitledSerializer = .{ .allocator = a, .backups = &backups };
    var registry = EditorFactoryRegistry.init(a);
    defer registry.deinit();
    try registry.registerEditorSerializer(FileEditorInput.TYPE_ID, file.interface());
    try registry.registerEditorSerializerFactory(@import("../vs/workbench/common/editor/textResourceEditorInput.zig").TextResourceEditorInput.ID, .{ .context = &untitled, .create = @TypeOf(untitled).create });

    var reload_state: ReloadState = .{};
    defer reload_state.deinit(a);
    {
        const window = try TestWindow.initWithOptions(a, io, &.{path}, 70, 20, .{ .working_copy_backups = &backups }, .{ .registry = &registry });
        defer window.deinit();
        const wb = window.workbench;
        try wb.activeTab().?.editor.insertText("dirty ");
        try wb.commands.execute("workbench.action.files.newUntitledFile");
        try wb.activeTab().?.editor.insertText("untitled backup");
        try wb.commands.execute("workbench.action.reloadWindow");
        try std.testing.expectEqual(.reload, wb.lifecycle.shutdown_reason);
        try std.testing.expect(wb.lifecycle.will_shutdown);
        try std.testing.expect(!wb.isDialogOpen());
        try std.testing.expectEqual(@as(usize, 2), backups.backupCount());
        try std.testing.expectEqual(reload_status, try finishWindow(wb, &registry, &reload_state, a));
    }
    // An external change while the old window was closed must not become
    // the saved version of the restored dirty buffer.
    try tmp.dir.writeFile(io, .{ .sub_path = "reload.txt", .data = "externally changed\r\n" });
    // The factory is window-bound. Rebuild it just as the host does on reload.
    var restored_registry = EditorFactoryRegistry.init(a);
    defer restored_registry.deinit();
    try restored_registry.registerEditorSerializer(FileEditorInput.TYPE_ID, file.interface());
    try restored_registry.registerEditorSerializerFactory(@import("../vs/workbench/common/editor/textResourceEditorInput.zig").TextResourceEditorInput.ID, .{ .context = &untitled, .create = @TypeOf(untitled).create });
    const window = try TestWindow.initWithOptions(a, io, &.{}, 70, 20, .{ .working_copy_backups = &backups }, .{ .registry = &restored_registry, .data = reload_state.part });
    defer window.deinit();
    file.clearResolvedDocuments();
    const wb = window.workbench;
    try std.testing.expectEqual(@as(usize, 2), wb.tabCount());
    try std.testing.expect(wb.activeTab().?.editor.document.isDirty());
    var content = try wb.activeTab().?.editor.model.getValue(.TextDefined, true);
    defer content.deinit();
    try std.testing.expectEqualStrings("untitled backup", content.items);
    const input_file = wb.findOpenInput(path) orelse return error.FileNotRestored;
    try std.testing.expect(input_file.document.isDirty());
    var file_content = try input_file.document.model.getValue(.TextDefined, true);
    defer file_content.deinit();
    try std.testing.expectEqualStrings("dirty original\r\n", file_content.items);
    try std.testing.expectError(error.FileModifiedSince, input_file.document.save());
    try std.testing.expect(input_file.document.isDirty());
    const on_disk = try tmp.dir.readFileAlloc(io, "reload.txt", a, .unlimited);
    defer a.free(on_disk);
    try std.testing.expectEqualStrings("externally changed\r\n", on_disk);
}

test "app: reload with Hot Exit disabled can be cancelled" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "reload.txt", .data = "original" });
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"files.hotExit\":\"off\"}" });
    const path = try tmp.dir.realPathFileAlloc(io, "reload.txt", a);
    defer a.free(path);
    const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
    defer a.free(settings);
    var backups = BackupService.init(a);
    defer backups.deinit();
    const window = try TestWindow.initWithOptions(a, io, &.{path}, 60, 20, .{ .working_copy_backups = &backups, .initial_user_settings_paths = &.{settings} }, null);
    defer window.deinit();
    const wb = window.workbench;
    wb.ensureConfigurationReady();
    try wb.activeTab().?.editor.insertText("dirty ");
    try wb.commands.execute("workbench.action.reloadWindow");
    try std.testing.expect(wb.isDialogOpen());
    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(terminal_workbench.handleDialogKey(wb, &escape));
    try std.testing.expect(!wb.lifecycle.will_shutdown);
    try std.testing.expect(wb.activeTab().?.editor.isDirty());
    // Let the scheduled background backup complete before explicitly discarding.
    for (0..100) |_| {
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io) + 2000);
        if (backups.backupCount() == 1) break;
    }
    try std.testing.expectEqual(@as(usize, 1), backups.backupCount());
    try wb.commands.execute("workbench.action.reloadWindow");
    var down = ui.KeyEvent{ .key = .down };
    var enter = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(terminal_workbench.handleDialogKey(wb, &down));
    try std.testing.expect(terminal_workbench.handleDialogKey(wb, &enter));
    try std.testing.expect(wb.lifecycle.will_shutdown);
    try std.testing.expectEqual(@as(usize, 0), backups.backupCount());
}

test "app: reload joins configured autosave before taking backups" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "auto.txt", .data = "original" });
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"files.autoSave\":\"afterDelay\"}" });
    const path = try tmp.dir.realPathFileAlloc(io, "auto.txt", a);
    defer a.free(path);
    const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
    defer a.free(settings);
    var backups = BackupService.init(a);
    defer backups.deinit();
    const window = try TestWindow.initWithOptions(a, io, &.{path}, 60, 20, .{ .working_copy_backups = &backups, .initial_user_settings_paths = &.{settings} }, null);
    defer window.deinit();
    const wb = window.workbench;
    wb.ensureConfigurationReady();
    try wb.activeTab().?.editor.insertText("saved ");
    try wb.commands.execute("workbench.action.reloadWindow");
    const deadline = time_compat.milliTimestamp(io) + 5000;
    while (!wb.lifecycle.will_shutdown) {
        if (time_compat.milliTimestamp(io) >= deadline) return error.ReloadTimedOut;
        _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(usize, 0), backups.backupCount());
    try std.testing.expect(!wb.activeTab().?.editor.isDirty());
    const contents = try tmp.dir.readFileAlloc(io, "auto.txt", a, .unlimited);
    defer a.free(contents);
    try std.testing.expectEqualStrings("saved original", contents);
}

test "app: decoded mouse reports carry UI click counts" {
    const allocator = std.testing.allocator;
    var items = try ui.input.decode(
        allocator,
        "\x1b[<0;3;2M\x1b[<0;3;2m\x1b[<0;3;2M\x1b[<0;3;2m",
    );
    defer items.deinit(allocator);

    var tracker = ui.ClickTracker{};
    var details: [4]usize = undefined;
    var count: usize = 0;
    for (items.items) |*item| switch (item.*) {
        .key, .focus => return error.TestUnexpectedResult,
        .mouse => |*mouse| {
            tracker.stamp(1000, mouse);
            if (count == details.len) return error.TestUnexpectedResult;
            details[count] = mouse.detail;
            count += 1;
        },
    };
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqual(@as(usize, 1), details[0]);
    try std.testing.expectEqual(@as(usize, 1), details[1]);
    try std.testing.expectEqual(@as(usize, 2), details[2]);
    try std.testing.expectEqual(@as(usize, 2), details[3]);
}

test "app: external editor flags preserve literal filenames and reject incompatible launches" {
    const a = std.testing.allocator;
    var buffer: [4096]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    const streams = cli_mod.Streams{ .stdout = &writer, .stderr = &writer };
    const result = try cli_mod.dispatch(a, std.testing.io, &.{ "--editor", "--zen", "--", "a b", "--diff" }, .{}, streams, true);
    var args = result.launch;
    defer args.deinit();
    try std.testing.expect(args.editor and args.zen and !args.diff);
    try std.testing.expectEqual(@as(usize, 2), args.positionals.len);
    try std.testing.expectEqualStrings("a b", args.positionals[0]);
    try std.testing.expectEqualStrings("--diff", args.positionals[1]);
    var zen = (try cli_mod.dispatch(a, std.testing.io, &.{"--zen"}, .{}, streams, true)).launch;
    defer zen.deinit();
    try std.testing.expect(zen.zen and !zen.editor);
    for ([_][]const []const u8{
        &.{"--editor"},
        &.{ "--editor", "--preview", "file" },
        &.{ "--editor", "--session", "state", "file" },
        &.{ "--editor", "--diff", "a", "b" },
        &.{ "--editor", "--merge", "a", "b", "c", "d" },
        &.{ "--zen", "--preview", "file" },
    }) |invalid| {
        const rejected = try cli_mod.dispatch(a, std.testing.io, invalid, .{}, streams, true);
        try std.testing.expectEqual(@as(u8, 1), rejected.handled);
    }
}

fn expectExternalEditorShutdown(wb: *Workbench) !void {
    var exit = ShutdownExit{};
    const listener = try wb.core.on_did_shutdown.listenDisposable(&exit, ShutdownExit.onDidShutdown);
    defer listener.dispose();
    const deadline = time_compat.milliTimestamp(std.testing.io) + 5000;
    while (!exit.requested) {
        const now = time_compat.milliTimestamp(std.testing.io);
        if (now >= deadline) return error.QuitTimeout;
        _ = try wb.window_events.dispatchChecked(now);
        if (!exit.requested) try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
}

test "app: external editor waits for all requested files and remembers discard after cancel" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "first.txt", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "second.txt", .data = "two" });
    const first = try tmp.dir.realPathFileAlloc(io, "first.txt", a);
    defer a.free(first);
    const second = try tmp.dir.realPathFileAlloc(io, "second.txt", a);
    defer a.free(second);
    const paths = &[_][]const u8{ first, second };
    const window = try TestWindow.init(a, io, paths, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    var invocation = try native_window.EditorInvocation.init(a, paths);
    defer invocation.deinit(a);
    var wait: native_window.WaitWindow = undefined;
    try wait.trackClosedWaitFiles(&invocation, a, io, &wb.window_events, &wb.editor_api, &wb.working_copy_service, wb.dialog_api, wb.host_api);
    defer wait.deinit();
    try wb.activeTab().?.editor.insertText("extra");
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(wb.isDialogOpen());
    var escape = ui.KeyEvent{ .key = .escape };
    try std.testing.expect(terminal_workbench.handleDialogKey(wb, &escape));
    try std.testing.expect(!invocation.discarded and wb.tabCount() == 2);
    try wb.commands.execute("workbench.action.closeActiveEditor");
    var down = ui.KeyEvent{ .key = .down };
    var enter = ui.KeyEvent{ .key = .enter };
    try std.testing.expect(terminal_workbench.handleDialogKey(wb, &down));
    try std.testing.expect(terminal_workbench.handleDialogKey(wb, &enter));
    _ = wb.window_events.dispatch(time_compat.milliTimestamp(io));
    try std.testing.expect(invocation.discarded and !wb.lifecycle.will_shutdown);
    try std.testing.expectEqual(@as(usize, 1), wb.tabCount());
    try wb.commands.execute("workbench.action.closeActiveEditor");
    try std.testing.expect(wait.shutdown.at != null);
    try expectExternalEditorShutdown(wb);
    try std.testing.expectEqual(@as(u8, 1), invocation.exitStatus());
}

test "app: external editor waits for a dirty working copy after its tab closes" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "pending.txt", .data = "old" });
    const path = try tmp.dir.realPathFileAlloc(io, "pending.txt", a);
    defer a.free(path);
    const window = try TestWindow.init(a, io, &.{path}, 80, 20);
    defer window.deinit();
    const wb = window.workbench;
    const editor = wb.activeTab().?.editor;
    try editor.insertText("new");
    var invocation = try native_window.EditorInvocation.init(a, &.{path});
    defer invocation.deinit(a);
    // Model the interval after the last close but before auto-save completes.
    invocation.resources[0].closed = true;
    var wait: native_window.WaitWindow = undefined;
    try wait.trackClosedWaitFiles(&invocation, a, io, &wb.window_events, &wb.editor_api, &wb.working_copy_service, wb.dialog_api, wb.host_api);
    defer wait.deinit();
    try std.testing.expect(wait.shutdown.at == null);
    try editor.save();
    try std.testing.expect(wait.shutdown.at != null);
    try expectExternalEditorShutdown(wb);
    try std.testing.expect(!wb.isDialogOpen());
    try std.testing.expectEqual(@as(u8, 0), invocation.exitStatus());
}

test "app: pager takes stdin exclusively" {
    const a = std.testing.allocator;
    var buffer: [4096]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    const streams = cli_mod.Streams{ .stdout = &writer, .stderr = &writer };
    var args = (try cli_mod.dispatch(a, std.testing.io, &.{"--pager"}, .{}, streams, true)).launch;
    defer args.deinit();
    try std.testing.expect(args.pager);
    for ([_][]const []const u8{
        &.{ "--pager", "file" },
        &.{ "--pager", "--preview" },
        &.{ "--pager", "--editor" },
        &.{ "--pager", "--zen" },
        &.{ "--pager", "--diff", "a", "b" },
        &.{ "--pager", "--session", "state" },
        &.{ "--pager", "--list-extensions" },
    }) |invalid| {
        const rejected = try cli_mod.dispatch(a, std.testing.io, invalid, .{}, streams, true);
        try std.testing.expectEqual(@as(u8, 1), rejected.handled);
    }
}

test "app: pager opens a focused read-only workbench editor with modal cursor motions" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    inline for (.{ HelixRuntime, VimRuntime }) |Runtime| {
        const window = try TestWindow.init(a, io, &.{}, 100, 22);
        defer window.deinit();
        const wb = window.workbench;
        var bytes = "first\nsecond\nthird\nfourth".*;
        var source = pager.Input{ .keyboard = .stdin(), .buffer = &bytes, .first = bytes.len };
        var page = try pager.Page.open(a, io, &source, wb.text_model_api, wb.editor_api);
        defer page.deinit();
        const runtime = try Runtime.init(a, wb.builtin_host);
        defer runtime.deinit();
        try runtime.enable();
        try wb.layout_api.toggleZenMode();
        var wait: native_window.WaitWindow = undefined;
        try wait.trackClosedWaitFiles(&page.invocation, a, io, &wb.window_events, &wb.editor_api, &wb.working_copy_service, wb.dialog_api, wb.host_api);
        defer wait.deinit();
        const tab = wb.activeTab().?;
        try std.testing.expect(tab.input.isReadonly() and tab.editor.isReadOnly());
        try std.testing.expectEqualStrings("minecode-pager", tab.editor.languageId());
        try std.testing.expect(wb.focus == .editor);
        var out: Io.Writer.Allocating = .init(a);
        defer out.deinit();
        try terminal_workbench.renderFrame(wb, &out.writer);
        const start = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
        for ([_][]const u8{ "2", "j" }) |key| {
            var event = ui.KeyEvent{ .key = .{ .text = key } };
            try std.testing.expect(dispatchExtensionKey(wb, runtime.host.?, &event));
        }
        try std.testing.expectEqual(3, tab.editor.modelCursorPosition().lineNumber);
        try std.testing.expectError(error.ReadOnly, tab.editor.insertText("X"));
        try page.input.document.appendGeneratedContents("\nfifth");
        try std.testing.expectEqual(5, tab.editor.model.getLineCount());
        try std.testing.expect(!tab.editor.isDirty());
        try terminal_workbench.renderFrame(wb, &out.writer);
        const moved = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
        try std.testing.expectEqual(start.row + 2, moved.row);
        try wb.commands.execute("workbench.action.closeActiveEditor");
        try std.testing.expect(!wb.isDialogOpen());
        try expectExternalEditorShutdown(wb);
    }
}

test "app: pager opens streamed git diff and git show in the native read-only comparison and closes with it" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const multi_diff = @import("../vs/workbench/contrib/multiDiffEditor/browser/multiDiffEditor.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = "{\"zenMode.hideLineNumbers\":false}" });
    const settings = try tmp.dir.realPathFileAlloc(io, "settings.json", a);
    defer a.free(settings);
    const first = "git a/x b/x\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-old\n+new\n";
    const second = "diff --git a/y b/y\n--- /dev/null\n+++ b/y\n@@ -0,0 +1 @@\n+added\n";
    const show = "aeeaa5717f7ded56fde6641de802f9d1b1e70148\x1b[m\nAuthor: Example\nDate:   today\n\n    subject\n\ndiff --" ++ first ++
        "diff --git a/old b/new\nsimilarity index 100%\nrename from old\nrename to new\n";
    for ([_][]const u8{ first, first ++ second, show, show ++ second }) |data| {
        const commit = std.mem.startsWith(u8, data, "aeeaa57");
        const multiple = std.mem.endsWith(u8, data, second);
        try tmp.dir.writeFile(io, .{ .sub_path = "patch", .data = data });
        const stream = try tmp.dir.openFile(io, "patch", .{});
        defer stream.close(io);
        const window = try TestWindow.init(a, io, &.{}, 120, 25);
        defer window.deinit();
        const wb = window.workbench;
        try wb.setUserSettingsPaths(&.{settings});
        var bytes = if (commit) "commit ".* else "diff --".*;
        var source = pager.Input{ .keyboard = .stdin(), .buffer = &bytes, .first = bytes.len };
        var page = try pager.Page.open(a, io, &source, wb.text_model_api, wb.editor_api);
        defer page.deinit();
        try wb.layout_api.toggleZenMode();
        var wait: native_window.WaitWindow = undefined;
        try wait.trackClosedWaitFiles(&page.invocation, a, io, &wb.window_events, &wb.editor_api, &wb.working_copy_service, wb.dialog_api, wb.host_api);
        defer wait.deinit();
        var failure: ?anyerror = null;
        try page.start(stream, &wb.window_events, &failure);
        defer page.stop();
        const deadline = time_compat.milliTimestamp(io) + 6000;
        while (true) {
            const now = time_compat.milliTimestamp(io);
            if (now >= deadline) return error.ComparisonTimeout;
            _ = try wb.window_events.dispatchChecked(now);
            if (failure) |err| return err;
            if (wb.activeTab()) |tab| {
                if (wb.tabCount() == @as(usize, if (commit) 2 else 1)) {
                    if (multiple) {
                        if (multi_diff.fromTab(tab)) |multi| {
                            if (multi.widget.getViewModel()) |vm| {
                                if (!vm.isLoading()) break;
                            }
                        }
                    } else if (tab.isDiff()) break;
                }
            }
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        const tab = wb.activeTab().?;
        if (multiple) {
            const multi = multi_diff.fromTab(tab).?;
            try std.testing.expectEqual(2, multi.widget.getViewModel().?.items().len);
            const control = multi.widget.activeControl() orelse return error.ExpectedDiffControl;
            try std.testing.expect(control.original_editor.isReadOnly() and control.modified_editor.isReadOnly());
            var out: Io.Writer.Allocating = .init(a);
            defer out.deinit();
            var loop = try terminal_workbench.TerminalHostLoop.init(wb, &out.writer, null, null);
            defer loop.deinit();
            try loop.render();
            try std.testing.expect(std.mem.endsWith(u8, out.written(), "\x1b[?25h"));
            const start = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
            var arrow = ui.KeyEvent{ .key = .right };
            try std.testing.expect(tab.handleDiffKey(&arrow));
            try terminal_workbench.renderFrame(wb, &out.writer);
            const moved = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
            try std.testing.expectEqual(start.col + 1, moved.col);
            try std.testing.expect(control.modified_editor.gutterNumberWidth() > 0);
            inline for (.{ HelixRuntime, VimRuntime }) |Runtime| {
                const runtime = try Runtime.init(a, wb.builtin_host);
                defer runtime.deinit();
                try runtime.enable();
                try control.modified_editor.setCursorPosition(.{ .lineNumber = 1, .column = 1 });
                var motion = ui.KeyEvent{ .key = .{ .text = "l" } };
                try std.testing.expect(dispatchExtensionKey(wb, runtime.host.?, &motion));
                try loop.render();
                const after = terminal_workbench.cursorCell(wb) orelse return error.ExpectedCursor;
                try std.testing.expectEqual(start.col + 1, after.col);
            }
        } else {
            const widget = tab.diff.?.widget;
            try std.testing.expect(widget.original_editor.isReadOnly() and widget.modified_editor.isReadOnly());
            const original = try widget.original_editor.model.getLineContent(1);
            defer original.deinit();
            const modified = try widget.modified_editor.model.getLineContent(1);
            defer modified.deinit();
            try std.testing.expectEqualStrings("old", original.items);
            try std.testing.expectEqualStrings("new", modified.items);
        }
        if (commit) {
            try wb.commands.execute("workbench.action.previousEditor");
            try std.testing.expect(wb.editor_api.activeEditor() == page.input.interface());
            const stream_text = try page.input.document.model.getValue(.LF, false);
            defer stream_text.deinit();
            try std.testing.expect(std.mem.indexOf(u8, stream_text.items, "    subject") != null);
            try std.testing.expect(std.mem.indexOf(u8, stream_text.items, "rename to new") != null);
            try wb.commands.execute("workbench.action.nextEditor");
            try std.testing.expect(wb.editor_api.activeEditor() != page.input.interface());
        }
        try wb.commands.execute("workbench.action.closeActiveEditor");
        try std.testing.expect(!wb.isDialogOpen());
        try expectExternalEditorShutdown(wb);
    }
}
