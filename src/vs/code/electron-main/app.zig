// Desktop application launch prelude (ported from the argument/profile and
// reload orchestration of `src/vs/code/electron-main/app.ts`).
//
// This owner parses and dispatches command-line arguments, keeps the private
// Git helper and PTY-host dispatch ahead of interactive setup, discovers the
// profile, owns logging and the reload loop, and delegates the actual native
// window run through `Launcher`. That explicit callback keeps this VS layer
// independent of `src/tui/`.
const std = @import("std");
const builtin = @import("builtin");
const ui = @import("ui");
const tui = ui.tty;
const vscode_profile = @import("../../platform/environment/node/userDataPath.zig");
const windows = @import("../../platform/windows/electron-main/windowsMainService.zig");
const desktop_main = @import("../../workbench/electron-browser/desktop.main.zig");
const logger = @import("../../platform/log/common/fileLog.zig");
const log_module = @import("../../platform/log/common/log.zig");
const process_log = @import("../../platform/log/common/processLog.zig");
const cli_mod = @import("../node/cli.zig");
const env_argv = @import("../../platform/environment/node/argv.zig");
const env_args = @import("../../platform/environment/common/argv.zig");
const env_argv_helper = @import("../../platform/environment/node/argvHelper.zig");
const product = @import("../../platform/product/common/product.zig");
const native_window = @import("../../workbench/electron-browser/window.zig");

const reload_status = desktop_main.reload_status;
const ReloadState = desktop_main.ReloadState;
const infoLog = process_log.infoLog;

pub const Launcher = struct {
    context: ?*anyopaque = null,
    run_window: *const fn (
        context: ?*anyopaque,
        init: std.process.Init,
        allocator: std.mem.Allocator,
        args: *const env_args.NativeParsedArgs,
        profile: *const vscode_profile.Profile,
        request: windows.PathsToOpen,
        installed_extensions: []const u8,
        executable_dir: []const u8,
        log_service: ?log_module.ILogger,
        reload_state: *const ReloadState,
        next_reload_state: *ReloadState,
        invocation: ?*native_window.EditorInvocation,
    ) anyerror!u8,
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

pub fn main(init: std.process.Init, launcher: Launcher) !u8 {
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

    // Only the direct child of the app receives the private endpoint. An
    // environment variable would also opt nested terminals into this window.
    const desktop_socket = if (builtin.os.tag == .macos and raw_args.items.len == 3 and
        std.mem.eql(u8, raw_args.items[0], "--minecode-desktop"))
    blk: {
        const endpoint = raw_args.items[1];
        raw_args.items[0] = raw_args.items[2];
        raw_args.shrinkRetainingCapacity(1);
        break :blk endpoint;
    } else null;

    if (raw_args.items.len == 2) {
        const client = @import("../../../extensions/git/src/ipc/ipcClient.zig");
        const kind: ?client.Kind = if (std.mem.eql(u8, raw_args.items[0], "--minecode-git-askpass")) .askpass else if (std.mem.eql(u8, raw_args.items[0], "--minecode-git-editor")) .editor else null;
        if (kind) |k| return client.run(allocator, io, init.environ_map, k, raw_args.items[1]) catch 1;
    }

    // The terminal host is a detached child of the workbench process. It is
    // launched with a private IPC endpoint and never touches the TUI.
    if (raw_args.items.len >= 2 and std.mem.eql(u8, raw_args.items[0], "--minecode-pty-host")) {
        return @import("../../platform/terminal/node/ptyHost.zig").run(allocator, io, raw_args.items[1]);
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
    const log_path = if (pre_args.pager and pre_args.logs_path == null) null else profile.mainLogPath(allocator) catch null;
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
    process_log.std_log_sink = log_service;
    defer process_log.std_log_sink = null;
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
    if (desktop_socket) |path| args.desktop_socket = try args.arena.allocator().dupe(u8, path);

    var paths: std.ArrayList([]const u8) = .empty;
    defer paths.deinit(allocator);
    try paths.appendSlice(allocator, args.positionals);
    if (!args.pager) try windows.appendDefaultPath(allocator, &paths, args.session);
    infoLog(log_service, "starting: session={s} paths={d}", .{
        args.session orelse "-",
        paths.items.len,
    });

    // Keep requested file identities and the exit outcome across Reload Window.
    if (args.editor) {
        const files = @import("../../workbench/services/textfile/common/textFileService.zig");
        for (paths.items) |*path| path.* = try files.absolutePath(args.arena.allocator(), io, path.*);
    }
    const initial = windows.PathsToOpen.extractPathsFromCLI(args.arena.allocator(), io, paths.items, .{
        .editor = args.editor,
        .goto = args.goto,
        .merge = args.merge,
        .diff = args.diff,
    }) catch |err| {
        if (!args.editor) return err;
        try streams.stderr.print("minecode --editor: {s}\n", .{@errorName(err)});
        return 1;
    };
    var invocation = if (args.editor) try native_window.EditorInvocation.init(allocator, paths.items) else null;
    defer if (invocation) |*value| value.deinit(allocator);
    var reload_state = ReloadState{};
    defer reload_state.deinit(allocator);
    while (true) {
        var next_reload_state: ReloadState = .{};
        errdefer next_reload_state.deinit(allocator);
        const request = if (reload_state.part != null) initial.forReload(reload_state.folders) else initial;
        const status = launcher.run_window(launcher.context, init, allocator, &args, &profile, request, installed_extensions, executable_dir, log_service, &reload_state, &next_reload_state, if (invocation) |*value| value else null) catch |err| {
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
