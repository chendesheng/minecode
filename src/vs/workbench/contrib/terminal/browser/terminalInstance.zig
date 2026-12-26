// Port of the portable state machine of
// `src/vs/workbench/contrib/terminal/browser/terminalInstance.ts`.
//
// The browser instance is dominated by xterm.js/DOM wiring. This slice keeps
// the lifecycle, title/sequence/cwd state, renderer hand-off and exit state.
// The custom key handler lets workbench chords bubble unconsumed because
// the window listener honors preventDefault. The terminal wire format here
// supplies Ctrl, Shift and Alt. The DOM policy also accepts Meta.
// The xterm.js replacement is `terminalEmulator.zig`. Terminal processes come
// from `ptyHostService.zig` (the ported pty-host boundary), while
// `src/vs/platform/terminal/node/pty.zig` is the native backend inside the
// host. The in-process backend remains for extension-owned PTYs and tests.
// Host data and exit events schedule the receiving instance on the window
// queue, sharing dispatch with the Windows native readiness notification.
//
// `TerminalLabelComputer` below is a close port of the upstream class; the
// templating tests are ported in `test/browser/terminalInstance.test.zig`.

const std = @import("std");
const ui = @import("ui");
const builtin = @import("builtin");
const dispatch = @import("../../../../base/common/windowDispatch.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const terminal = @import("../../../../platform/terminal/common/terminal.zig");
const pty = @import("../../../../platform/terminal/node/pty.zig");
const pty_host = @import("../../../../platform/terminal/node/ptyHostService.zig");
const emulator_mod = @import("./terminalEmulator.zig");

pub const TerminalEmulator = emulator_mod.TerminalEmulator;
pub const ProcessState = terminal.ProcessState;

/// Port of `TerminalInstance.Constants` in `terminalInstance.ts`. These are the
/// no-container fallback dimensions (`_initDimensions`); the view always lays
/// the instance out with its measured cells as soon as the container exists.
pub const Constants = struct {
    pub const DefaultCols: u16 = 80;
    pub const DefaultRows: u16 = 30;
};

pub const Options = struct {
    contributions: ?*const @import("terminalExtensions.zig").TerminalContributionRegistry = null,
    shell: []const u8,
    args: []const []const u8 = &.{},
    raw_args: ?[]const u8 = null,
    window: ?*dispatch.Queue = null,
    extension_pty: ?extension_proxy_mod.Host = null,
    pty_host: ?*pty_host.PtyHostService = null,
    exit_handler: ?ExitHandler = null,
    output_changed: ?*@import("../../../../base/common/event.zig").Emitter(void) = null,
    cwd: ?[]const u8 = null,
    env: []const pty.EnvVar = &.{},
    creation_env: []const pty.EnvVar = &.{},
    ext_host_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    host_label: ?[]const u8 = null,
    hidden_from_user: bool = false,
    initial_text: ?[]const u8 = null,
    inherit_env: bool = true,
    /// Fallback dimensions until `layout` receives the view's cell size.
    cols: u16 = Constants.DefaultCols,
    rows: u16 = Constants.DefaultRows,
    /// Host terminal cell pixel geometry (from TIOCGWINSZ). Propagated to
    /// the child pty's ws_xpixel/ws_ypixel so nested TUIs measure images.
    cell_width_px: u16 = 0,
    cell_height_px: u16 = 0,
    scrollback_lines: usize = 1000,
    /// `terminal.integrated.enableImages`; null inherits the host terminal
    /// capability that enables the window image runtime.
    enable_images: ?bool = null,
    colors: emulator_mod.Colors = .{},
    profile_name: []const u8 = "shell",
    workspace_folder: ?[]const u8 = null,
    title_template: []const u8 = "${process}",
    description_template: []const u8 = "${task}${separator}${local}${separator}${cwdFolder}",
    separator: []const u8 = " - ",
    multi_root: bool = false,
};

/// Pixel extent reported to a pty's TIOCGWINSZ. A zero cell dimension keeps
/// the previous pixel-unaware behavior of leaving ws_xpixel/ws_ypixel at 0.
fn pixelExtent(cells: u16, cell_px: u16) u16 {
    return @intCast(@min(@as(usize, cells) * @as(usize, cell_px), std.math.maxInt(u16)));
}

pub const ExitHandler = struct { context: *anyopaque, callback: *const fn (*anyopaque, usize) void };

const Emitter = @import("../../../../base/common/event.zig").Emitter;
const CompletionShell = enum { bash, zsh, fish, pwsh };
const extension_proxy_mod = @import("terminalProcessExtHostProxy.zig");
const ExtensionProcess = extension_proxy_mod.TerminalProcessExtHostProxy;

pub const TerminalInstance = struct {
    allocator: Allocator,
    input_encoder: @import("terminalInput.zig").Encoder = .{},
    id: usize,
    /// Panel groups have contiguous entries in the terminal tab list.
    panel_group_id: usize = 0,
    panel_group_active: bool = false,
    split_weight: f64 = 1,
    tab_selected: bool = false,
    view_focused: bool = false,
    process: ?pty.PtyProcess = null,
    host_process: ?*pty_host.Process = null,
    extension_process: ?ExtensionProcess = null,
    emulator: TerminalEmulator,
    process_state: ProcessState = .running,
    keyboard: ?Keyboard = null,
    /// Terminal-editor context menu hook. Panel terminals are covered by the
    /// tabbed view's MouseHost instead.
    context_menu: ?ContextMenu = null,

    exit: ?pty.Exit = null,
    onExit: Emitter(pty.Exit),
    onDidDispose: ?Emitter(*TerminalInstance) = null,
    onData: ?Emitter([]const u8) = null,
    onLineData: ?Emitter([]const u8) = null,
    onDidProcessReady: ?Emitter(i64) = null,
    onDidInputData: ?Emitter(void) = null,
    onDidChangeDimensions: ?Emitter(void) = null,
    onDidChangeTitle: ?Emitter(void) = null,
    onDidChangeCwd: ?Emitter(void) = null,
    exit_reason: terminal.TerminalExitReason = .unknown,
    launch_storage: ?std.heap.ArenaAllocator = null,
    ext_host_id: ?[]const u8 = null,
    shell_path: []const u8 = "",
    shell_args: []const []const u8 = &.{},
    raw_shell_args: ?[]const u8 = null,
    ready_task: dispatch.Task = .{},
    exit_handler: ?ExitHandler = null,
    output_changed: ?*@import("../../../../base/common/event.zig").Emitter(void) = null,
    creation_env: []const pty.EnvVar = &.{},
    hidden_from_user: bool = false,
    /// Task terminals stay mounted after exit so the next run can reuse them.
    reuse_on_exit: bool = false,
    reuse_message_shown: bool = false,
    show_reuse_message: bool = true,
    task_group: ?[]u8 = null,
    cols: u16,
    rows: u16,
    cell_width_px: u16 = 0,
    cell_height_px: u16 = 0,
    /// Title sequence reported through OSC 0/2, if any.
    sequence: ?[]u8 = null,
    /// Current working directory reported through OSC 7, if any.
    cwd: ?[]u8 = null,
    initial_cwd: ?[]u8 = null,
    workspace_folder: ?[]u8 = null,
    shell_type: ?CompletionShell = null,
    process_name: []u8,
    profile_name: []u8,
    static_title: ?[]u8 = null,
    host_label: ?[]const u8 = null,
    bell_pending: bool = false,
    title_error: bool = false,
    labels: TerminalLabelComputer = undefined,
    contributions: std.StringHashMapUnmanaged(@import("../../../../base/common/lifecycle.zig").IDisposable) = .empty,

    pub fn getContribution(self: *const TerminalInstance, comptime T: type) ?*T {
        const contribution = self.contributions.get(T.ID) orelse return null;
        return @ptrCast(@alignCast(contribution.context orelse return null));
    }

    pub fn create(allocator: Allocator, io: Io, id: usize, options: Options) !*TerminalInstance {
        const self = try allocator.create(TerminalInstance);
        errdefer allocator.destroy(self);

        var process: ?pty.PtyProcess = null;
        var host_process: ?*pty_host.Process = null;
        if (options.extension_pty == null) {
            if (options.pty_host) |host| {
                if (host.ensureStarted()) {
                    host_process = try host.spawn(.{
                        .shell = options.shell,
                        .args = options.args,
                        .raw_args = options.raw_args,
                        .cwd = options.cwd,
                        .env = options.env,
                        .inherit_env = options.inherit_env,
                        .cols = options.cols,
                        .rows = options.rows,
                        .xpixel = pixelExtent(options.cols, options.cell_width_px),
                        .ypixel = pixelExtent(options.rows, options.cell_height_px),
                    });
                } else |err| {
                    std.log.warn("pty host unavailable, using in-process terminal: {s}", .{@errorName(err)});
                    process = try pty.PtyProcess.spawn(allocator, .{
                        .executable = options.shell,
                        .args = options.args,
                        .raw_args = options.raw_args,
                        .cwd = options.cwd,
                        .env = options.env,
                        .inherit_env = options.inherit_env,
                        .cols = options.cols,
                        .rows = options.rows,
                        .xpixel = pixelExtent(options.cols, options.cell_width_px),
                        .ypixel = pixelExtent(options.rows, options.cell_height_px),
                    });
                }
            } else {
                process = try pty.PtyProcess.spawn(allocator, .{
                    .executable = options.shell,
                    .args = options.args,
                    .raw_args = options.raw_args,
                    .cwd = options.cwd,
                    .env = options.env,
                    .inherit_env = options.inherit_env,
                    .cols = options.cols,
                    .rows = options.rows,
                    .xpixel = pixelExtent(options.cols, options.cell_width_px),
                    .ypixel = pixelExtent(options.rows, options.cell_height_px),
                });
            }
        }
        errdefer {
            if (host_process) |host| host.deinit();
            if (process) |*native| native.deinit();
        }

        self.* = .{
            .allocator = allocator,
            .id = id,
            .process = process,
            .host_process = host_process,
            .extension_process = if (options.extension_pty) |host| .{ .id = id, .host = host } else null,
            .onExit = .init(allocator),
            .onDidDispose = .init(allocator),
            .onData = .init(allocator),
            .onLineData = .init(allocator),
            .onDidProcessReady = .init(allocator),
            .onDidInputData = .init(allocator),
            .onDidChangeDimensions = .init(allocator),
            .onDidChangeTitle = .init(allocator),
            .onDidChangeCwd = .init(allocator),
            .launch_storage = .init(allocator),
            .hidden_from_user = options.hidden_from_user,
            .exit_handler = options.exit_handler,
            .output_changed = options.output_changed,
            .emulator = undefined,
            .cols = options.cols,
            .rows = options.rows,
            .cell_width_px = options.cell_width_px,
            .cell_height_px = options.cell_height_px,
            .process_name = try allocator.dupe(u8, options.profile_name),
            .profile_name = try allocator.dupe(u8, options.profile_name),
            .initial_cwd = if (options.cwd) |cwd| try allocator.dupe(u8, cwd) else null,
            .workspace_folder = if (options.workspace_folder) |folder| try allocator.dupe(u8, folder) else null,
        };
        errdefer {
            allocator.free(self.process_name);
            allocator.free(self.profile_name);
            if (self.initial_cwd) |value| allocator.free(value);
            if (self.workspace_folder) |value| allocator.free(value);
        }
        errdefer self.launch_storage.?.deinit();
        const scratch = self.launch_storage.?.allocator();
        self.shell_path = try scratch.dupe(u8, options.shell);
        const args = try scratch.alloc([]const u8, options.args.len);
        for (options.args, args) |arg, *target| target.* = try scratch.dupe(u8, arg);
        self.shell_args = args;
        if (options.raw_args) |raw| self.raw_shell_args = try scratch.dupe(u8, raw);
        const env = try scratch.alloc(pty.EnvVar, options.creation_env.len);
        for (options.creation_env, env) |entry, *target| target.* = .{ .key = try scratch.dupe(u8, entry.key), .value = if (entry.value) |value| try scratch.dupe(u8, value) else null };
        self.creation_env = env;
        if (options.ext_host_id) |host_id| self.ext_host_id = try scratch.dupe(u8, host_id);
        if (options.name) |name| self.static_title = try allocator.dupe(u8, name);
        errdefer if (self.static_title) |value| allocator.free(value);
        if (options.host_label) |label| self.host_label = try scratch.dupe(u8, label);
        const shell_name = std.fs.path.stem(options.shell);
        self.shell_type = if (std.ascii.eqlIgnoreCase(shell_name, "powershell")) .pwsh else std.meta.stringToEnum(CompletionShell, shell_name);
        self.labels = try TerminalLabelComputer.init(allocator);
        self.labels.title_template = options.title_template;
        self.labels.description_template = options.description_template;
        self.labels.separator = options.separator;
        self.labels.multi_root = options.multi_root;
        errdefer self.labels.deinit(allocator);

        self.refreshLabel();

        try self.emulator.init(allocator, io, .{
            .cols = options.cols,
            .rows = options.rows,
            .scrollback_lines = options.scrollback_lines,
            .colors = options.colors,
            .host = .{
                .context = self,
                .write_pty = hostWrite,
                .bell = hostBell,
                .title_changed = hostTitle,
                .pwd_changed = hostPwd,
                .reset = hostReset,
                .render_hold = hostHold,
                .line_data = hostLineData,
            },
        });
        self.emulator.enable_images = options.enable_images;
        if (options.initial_text) |initial| self.emulator.feed(initial);
        if (options.window) |window| {
            self.ready_task = .{ .queue = window, .context = self, .run = dispatchNativeReady, .progress = true };
            if (self.host_process) |host| host.attachReady(&self.ready_task);
            if (comptime builtin.os.tag == .windows) {
                if (self.process) |*native| native.attachReady(self, nativeReady);
            }
        }
        if (options.contributions) |registry| for (registry.descriptions.items) |descriptor| {
            const contribution = descriptor.create(descriptor.context, self) catch |err| {
                std.log.warn("Creating terminal contribution {s} failed: {s}", .{ descriptor.id, @errorName(err) });
                continue;
            };
            self.contributions.put(allocator, descriptor.id, contribution) catch |err| {
                contribution.dispose();
                std.log.warn("Registering terminal contribution {s} failed: {s}", .{ descriptor.id, @errorName(err) });
            };
        };
        return self;
    }

    pub fn setTaskGroup(self: *TerminalInstance, group: ?[]const u8) void {
        if (self.task_group) |value| self.allocator.free(value);
        self.task_group = if (group) |value| self.allocator.dupe(u8, value) catch null else null;
    }

    pub fn canReuseProcess(self: *const TerminalInstance) bool {
        return (self.process != null or self.host_process != null) and self.exit != null and self.extension_process == null;
    }

    /// Port of `TerminalInstance.reuseTerminal`'s process-relaunch subset.
    /// Existing output and emulator state are retained; only the exited native
    /// process is replaced with a new launch configuration.
    pub fn reuseProcess(self: *TerminalInstance, options: Options) !void {
        if (!self.canReuseProcess()) return error.TerminalNotExited;
        const storage = &(self.launch_storage orelse return error.TerminalNotInitialized);
        _ = storage.reset(.retain_capacity);
        const scratch = storage.allocator();
        const shell = try scratch.dupe(u8, options.shell);
        const args = try scratch.alloc([]const u8, options.args.len);
        for (options.args, args) |arg, *target| target.* = try scratch.dupe(u8, arg);
        const raw = if (options.raw_args) |value| try scratch.dupe(u8, value) else null;
        const cwd = if (options.cwd) |value| try scratch.dupe(u8, value) else null;
        const env = try scratch.alloc(pty.EnvVar, options.creation_env.len);
        for (options.creation_env, env) |entry, *target| target.* = .{
            .key = try scratch.dupe(u8, entry.key),
            .value = if (entry.value) |value| try scratch.dupe(u8, value) else null,
        };
        const initial_cwd = if (options.cwd) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (initial_cwd) |value| self.allocator.free(value);
        const static_title = if (options.name) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (static_title) |value| self.allocator.free(value);
        var new_process: ?pty.PtyProcess = null;
        var new_host_process: ?*pty_host.Process = null;
        if (self.host_process) |old_host| {
            new_host_process = try old_host.host.spawn(.{
                .shell = shell,
                .args = args,
                .raw_args = raw,
                .cwd = cwd,
                .env = options.env,
                .inherit_env = options.inherit_env,
                .cols = self.cols,
                .rows = self.rows,
                .xpixel = pixelExtent(self.cols, self.cell_width_px),
                .ypixel = pixelExtent(self.rows, self.cell_height_px),
            });
        } else {
            new_process = try pty.PtyProcess.spawn(self.allocator, .{
                .executable = shell,
                .args = args,
                .raw_args = raw,
                .cwd = cwd,
                .env = options.env,
                .inherit_env = options.inherit_env,
                .cols = self.cols,
                .rows = self.rows,
                .xpixel = pixelExtent(self.cols, self.cell_width_px),
                .ypixel = pixelExtent(self.rows, self.cell_height_px),
            });
        }
        errdefer {
            if (new_host_process) |host| host.deinit();
            if (new_process) |*failed| failed.deinit();
        }
        if (comptime builtin.os.tag == .windows) if (self.process) |*old| old.detachReady();
        if (self.process) |*old| old.deinit();
        if (self.host_process) |old_host| old_host.deinit();
        self.process = new_process;
        self.host_process = new_host_process;
        if (new_host_process) |host| if (self.ready_task.queue != null) host.attachReady(&self.ready_task);
        if (new_process) |*native| if (comptime builtin.os.tag == .windows) native.attachReady(self, nativeReady);
        self.shell_path = shell;
        self.shell_args = args;
        self.raw_shell_args = raw;
        self.creation_env = env;
        self.ext_host_id = null;
        self.exit = null;
        self.process_state = .running;
        self.exit_reason = .unknown;
        self.reuse_message_shown = false;
        if (self.initial_cwd) |value| self.allocator.free(value);
        self.initial_cwd = initial_cwd;
        if (self.static_title) |value| self.allocator.free(value);
        self.static_title = static_title;
        const shell_name = std.fs.path.stem(options.shell);
        self.shell_type = if (std.ascii.eqlIgnoreCase(shell_name, "powershell")) .pwsh else std.meta.stringToEnum(CompletionShell, shell_name);
        self.emulator.feed("\n");
        if (options.initial_text) |initial| self.emulator.feed(initial);
        self.refreshLabel();
    }

    pub fn deinit(self: *TerminalInstance) void {
        if (self.host_process) |host| host.detachReady();
        if (comptime builtin.os.tag == .windows) {
            if (self.process) |*native| native.detachReady();
            self.ready_task.schedule(null);
        }
        if (self.extension_process) |*process_proxy| process_proxy.shutdown();
        if (self.exit == null) self.emulator.emitLineData();
        if (self.onDidDispose) |*event| {
            event.fire(self) catch {};
            event.deinit();
        }
        var contributions = self.contributions.valueIterator();
        while (contributions.next()) |entry| entry.dispose();
        self.contributions.deinit(self.allocator);
        if (self.onData) |*event| event.deinit();
        if (self.onLineData) |*event| event.deinit();
        if (self.onDidProcessReady) |*event| event.deinit();
        if (self.onDidInputData) |*event| event.deinit();
        if (self.onDidChangeDimensions) |*event| event.deinit();
        if (self.onDidChangeTitle) |*event| event.deinit();
        if (self.onDidChangeCwd) |*event| event.deinit();
        if (self.launch_storage) |*storage| storage.deinit();
        self.onExit.deinit();
        self.emulator.deinit();
        if (self.process) |*native| native.deinit();
        if (self.host_process) |host| host.deinit();
        self.labels.deinit(self.allocator);
        self.freeStrings();
        self.allocator.destroy(self);
    }

    fn nativeReady(context: *anyopaque) callconv(.c) void {
        const self: *TerminalInstance = @ptrCast(@alignCast(context));
        self.ready_task.post();
    }

    fn dispatchNativeReady(context: *anyopaque, _: i64, _: bool) bool {
        const self: *TerminalInstance = @ptrCast(@alignCast(context));
        const changed = self.feedOutput() catch false;
        if (changed) {
            if (self.output_changed) |event| event.fire({}) catch {};
        }
        if (self.waitForExit(0) and self.exit == null) {
            const handler = self.exit_handler;
            const id = self.id;
            self.onProcessExit();
            if (handler) |callback| callback.callback(callback.context, id);
            return true;
        }
        return changed;
    }

    fn freeStrings(self: *TerminalInstance) void {
        if (self.sequence) |value| self.allocator.free(value);
        if (self.cwd) |value| self.allocator.free(value);
        if (self.initial_cwd) |value| self.allocator.free(value);
        if (self.workspace_folder) |value| self.allocator.free(value);
        if (self.static_title) |value| self.allocator.free(value);
        if (self.task_group) |value| self.allocator.free(value);
        self.allocator.free(self.process_name);
        self.allocator.free(self.profile_name);
    }

    pub fn fd(self: *const TerminalInstance) ?std.posix.fd_t {
        return if (self.process) |*native| native.fd() else null;
    }

    pub fn isHostProcess(self: *const TerminalInstance) bool {
        return self.host_process != null;
    }

    pub fn hostExitReady(self: *const TerminalInstance) bool {
        const host = self.host_process orelse return false;
        return host.exit != null;
    }

    pub fn nativeExitFd(self: *const TerminalInstance) ?std.posix.fd_t {
        if (comptime builtin.os.tag == .windows) return null;
        return if (self.process) |native| native.exit_fd else null;
    }

    pub fn waitForExit(self: *const TerminalInstance, timeout_ms: i32) bool {
        if (self.host_process) |host| return host.exit != null;
        return if (self.process) |*native| native.waitForExit(timeout_ms) else false;
    }

    pub fn processId(self: *const TerminalInstance) ?u32 {
        if (self.host_process) |host| return host.pid;
        if (self.process) |native| return @intCast(native.pid);
        if (self.extension_process) |proxy| {
            if (proxy.pid) |pid| return std.math.cast(u32, pid);
        }
        return null;
    }

    // Task process-ready events use the upstream extension PTY sentinel -1
    // even though Terminal.processId exposes no native OS process for it.
    pub fn taskProcessId(self: *const TerminalInstance) ?i64 {
        if (self.host_process) |host| return if (host.pid) |pid| @intCast(pid) else null;
        if (self.process) |native| return @intCast(native.pid);
        if (self.extension_process) |proxy| return proxy.pid;
        return null;
    }

    pub fn startExtensionProcess(self: *TerminalInstance) !void {
        if (self.extension_process) |*proxy| try proxy.start(self.cols, self.rows);
    }

    pub fn acceptExtensionReady(self: *TerminalInstance, pid: i64, cwd: []const u8) void {
        if (self.extension_process) |*proxy| {
            proxy.ready(pid);
            if (cwd.len > 0) hostPwd(self, cwd);
            if (self.onDidProcessReady) |*event| event.fire(pid) catch {};
        }
    }

    pub fn acceptExtensionCwd(self: *TerminalInstance, cwd: []const u8, initial: bool) void {
        if (self.extension_process == null or cwd.len == 0) return;
        if (initial) {
            const owned = self.allocator.dupe(u8, cwd) catch return;
            if (self.initial_cwd) |old| self.allocator.free(old);
            self.initial_cwd = owned;
            self.refreshLabel();
        } else hostPwd(self, cwd);
    }

    pub fn acceptExtensionData(self: *TerminalInstance, bytes: []const u8) void {
        if (self.extension_process == null or self.exit != null) return;
        self.emulator.feed(bytes);
        if (self.onData) |*event| event.fire(bytes) catch {};
    }

    pub fn acceptExtensionExit(self: *TerminalInstance, code: ?i32) void {
        const proxy = if (self.extension_process) |*value| value else return;
        if (self.exit != null) return;
        proxy.exited();
        const handler = self.exit_handler;
        const id = self.id;
        self.finishExit(.{ .code = code });
        if (handler) |callback| callback.callback(callback.context, id);
    }

    pub fn feedOutput(self: *TerminalInstance) !bool {
        if (self.host_process) |host| {
            const bytes = host.takeData();
            if (bytes.len == 0) return false;
            self.emulator.feed(bytes);
            if (self.onData) |*event| event.fire(bytes) catch {};
            host.clearData();
            return true;
        }
        const native = if (self.process) |*value| value else return false;
        var buffer: [65536]u8 = undefined;
        var got = false;
        while (true) {
            const n = try native.read(&buffer);
            if (n == 0) break;
            self.emulator.feed(buffer[0..n]);
            if (self.onData) |*event| event.fire(buffer[0..n]) catch {};
            got = true;
        }
        return got;
    }

    /// Port of _onProcessExit: flush xterm data, record the status, then fire
    /// onExit while the instance and its emulator are still accessible.
    pub fn onProcessExit(self: *TerminalInstance) void {
        if (self.exit != null) return;
        if (self.host_process) |host| {
            const result = host.takeExit() orelse return;
            _ = self.feedOutput() catch false;
            self.finishExit(result);
            return;
        }
        const native = if (self.process) |*value| value else return;
        const result = native.reap();
        _ = self.feedOutput() catch false;
        native.closeMaster();
        self.finishExit(result);
    }

    fn finishExit(self: *TerminalInstance, result: pty.Exit) void {
        self.emulator.emitLineData();
        self.exit = result;
        self.process_state = .killed_by_process;
        self.exit_reason = .process;
        self.onExit.fire(result) catch |err| std.log.err("Terminal exit listener failed: {s}", .{@errorName(err)});
    }

    pub fn setFocused(self: *TerminalInstance, focused: bool) bool {
        if (self.view_focused == focused) return false;
        self.view_focused = focused;
        self.input_encoder.button_down = null;
        var bytes: [32]u8 = undefined;
        var writer = Io.Writer.fixed(&bytes);
        self.emulator.encodeFocus(&writer, focused) catch return true;
        self.writeProcessInput(writer.buffered());
        return true;
    }

    /// The encoder stands in for xterm's input listeners. The held button
    /// belongs to this emulator across editor and panel attachment changes.
    pub fn handleMouseEvent(self: *TerminalInstance, content: ui.Rect, event: *const ui.MouseEvent) void {
        if (!self.emulator.mouseReporting()) {
            if (event.kind == .wheel) self.scroll(event.delta_y);
            return;
        }
        var local = event.*;
        local.x -|= content.x.snap();
        local.y -|= content.y.snap();
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        const written = self.input_encoder.mouse(self.allocator, &self.emulator, local, self.cols, self.rows, &out) catch false;
        if (written) self.writeInput(out.items);
    }

    /// xterm.attachCustomKeyEventHandler. Resolve without updating chord
    /// state. Only a workbench key may reach the window's dispatch listener.
    pub fn shouldSendToShell(
        event: ui.event.KeyboardEvent,
        result: @import("../../../../platform/keybinding/common/keybindingResolver.zig").ResolutionResult,
        in_chord_mode: bool,
        config: *const @import("terminalConfigurationService.zig").TerminalConfigurationService,
        skip_command: bool,
    ) bool {
        const valid_chord = result.kind == .MoreChordsNeeded and config.allow_chords and !std.mem.eql(u8, event.key, "Escape");
        if (in_chord_mode or valid_chord) return false;
        if (!config.send_keybindings_to_shell and result.kind == .KbFound and result.commandId != null and
            (event.meta_key or skip_command)) return false;
        return true;
    }

    pub const ContextMenu = struct {
        context: *anyopaque,
        show: *const fn (*anyopaque, *const ui.MouseEvent) bool,
    };

    pub const Keyboard = struct {
        context: *anyopaque,
        configuration: *const @import("terminalConfigurationService.zig").TerminalConfigurationService,
        tab_focus: *const @import("../../../../editor/browser/config/tabFocus.zig").TabFocus,
        keybindings: *const fn (*anyopaque) anyerror!*@import("../../../services/keybinding/browser/keybindingService.zig").KeybindingService,
        report_error: *const fn (*anyopaque, anyerror) void,
        skips_shell: *const fn (*anyopaque, []const u8) bool,
    };

    pub fn handleKey(self: *TerminalInstance, event: *const ui.KeyEvent) bool {
        if (self.exit != null) return true;
        if (event.key == .paste_start or event.key == .paste_end) return true;
        if (!event.from_paste) if (self.keyboard) |keyboard| {
            if ((event.key == .tab or event.key == .backtab) and keyboard.tab_focus.getTabFocusMode()) return false;
            const bindings = keyboard.keybindings(keyboard.context) catch return true;
            const result = bindings.softDispatch(event.*);
            const skip = if (result.commandId) |id| keyboard.skips_shell(keyboard.context, id) else false;
            if (!shouldSendToShell(event.asKeyboardEvent(), result, bindings.inChordMode(), keyboard.configuration, skip)) return false;
        };
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        self.input_encoder.key(self.allocator, &self.emulator, event.*, &out) catch |err| {
            if (event.from_paste) if (self.keyboard) |keyboard| keyboard.report_error(keyboard.context, err);
            return true;
        };
        if (out.items.len > 0) {
            self.writeInput(out.items);
            self.scrollToBottom();
        }
        return true;
    }

    pub fn writeInput(self: *TerminalInstance, bytes: []const u8) void {
        self.writeProcessInput(bytes);
        if (bytes.len > 0) if (self.onDidInputData) |*event| event.fire({}) catch {};
    }

    fn writeProcessInput(self: *TerminalInstance, bytes: []const u8) void {
        self.writeProcess(bytes) catch {
            self.title_error = true;
        };
    }

    /// TerminalInstance.sendText: translate LF/CRLF into terminal Enter
    /// bytes and append Enter only if requested and not already present.
    fn writeProcess(self: *TerminalInstance, bytes: []const u8) !void {
        if (self.host_process) |host| return host.write(bytes);
        if (self.process) |*native| return native.write(bytes);
        if (self.extension_process) |*proxy| return proxy.input(bytes);
    }

    pub fn sendText(self: *TerminalInstance, text: []const u8, should_execute: bool) !void {
        var normalized: std.ArrayList(u8) = .empty;
        defer normalized.deinit(self.allocator);
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
            try normalized.append(self.allocator, if (text[i] == '\n') '\r' else text[i]);
        }
        if (should_execute and (normalized.items.len == 0 or normalized.items[normalized.items.len - 1] != '\r')) try normalized.append(self.allocator, '\r');
        try self.writeProcess(normalized.items);
        if (normalized.items.len > 0) if (self.onDidInputData) |*event| event.fire({}) catch {};
        self.scrollToBottom();
    }

    /// Terminal paste from the clipboard: the emulator answers with the
    /// bracketed-paste envelope when the program enabled it.
    pub fn pasteText(self: *TerminalInstance, text: []const u8) void {
        if (text.len == 0) return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        self.input_encoder.paste(&self.emulator, self.allocator, text, &out) catch return;
        if (out.items.len == 0) return;
        self.writeInput(out.items);
        self.scrollToBottom();
    }

    /// xterm's clearBuffer: clear the active display and the scrollback.
    pub fn clearBuffer(self: *TerminalInstance) void {
        self.emulator.feed("\x1b[2J\x1b[3J\x1b[H");
        self.scrollToBottom();
    }

    pub fn flushInput(self: *TerminalInstance) void {
        if (self.process) |*native| native.flush() catch {};
    }

    pub fn hasPendingWrite(self: *const TerminalInstance) bool {
        return if (self.process) |*native| native.hasPendingWrite() else false;
    }

    pub fn resize(self: *TerminalInstance, cols: u16, rows: u16) !void {
        self.cols = @max(cols, 1);
        self.rows = @max(rows, 1);
        try self.emulator.resize(self.cols, self.rows);
        const xpixel = pixelExtent(self.cols, self.cell_width_px);
        const ypixel = pixelExtent(self.rows, self.cell_height_px);
        if (self.host_process) |host| try host.resizeWithPixels(self.cols, self.rows, xpixel, ypixel);
        if (self.process) |*native| try native.resizeWithPixels(self.cols, self.rows, xpixel, ypixel);
        if (self.onDidChangeDimensions) |*event| event.fire({}) catch {};
    }

    /// The window's measured cell pixel geometry changed. Existing terminals
    /// get a no-op cell resize plus the pixel fields TIOCGWINSZ reports.
    pub fn setCellPixelSize(self: *TerminalInstance, width_px: u16, height_px: u16) void {
        if (self.cell_width_px == width_px and self.cell_height_px == height_px) return;
        self.cell_width_px = width_px;
        self.cell_height_px = height_px;
        self.resize(self.cols, self.rows) catch {
            self.title_error = true;
        };
    }

    /// Port of `TerminalInstance.layout`: apply the view's dimensions to the
    /// emulator and the pty. The browser method converts a DOM pixel dimension
    /// with `getXtermScaledDimensions`; the TUI view layout is already in
    /// terminal cells, so the panel passes its measured content size directly.
    /// Zero dimensions (a hidden or not-yet-attached container upstream) are
    /// ignored, and an unchanged size is a no-op like xterm's own resize.
    pub fn layout(self: *TerminalInstance, cols: u16, rows: u16) void {
        if (cols == 0 or rows == 0) return;
        if (self.cols == cols and self.rows == rows) return;
        self.resize(cols, rows) catch {
            self.title_error = true;
        };
    }

    pub fn scroll(self: *TerminalInstance, delta: isize) void {
        self.emulator.scrollViewport(delta);
    }

    pub fn scrollToTop(self: *TerminalInstance) void {
        self.emulator.scrollToTop();
    }

    pub fn scrollToBottom(self: *TerminalInstance) void {
        self.emulator.scrollToBottom();
    }

    pub fn feedBell(self: *TerminalInstance) void {
        self.bell_pending = true;
    }

    pub fn displayTitle(self: *const TerminalInstance) []const u8 {
        if (self.labels.title.len > 0) return self.labels.title;
        if (self.static_title) |title| return title;
        return self.process_name;
    }

    pub fn rename(self: *TerminalInstance, name: []const u8) !void {
        const new_name = if (name.len > 0) try self.allocator.dupe(u8, name) else null;
        if (self.static_title) |title| self.allocator.free(title);
        self.static_title = new_name;
        self.refreshLabel();
    }

    fn refreshLabel(self: *TerminalInstance) void {
        const changed = self.labels.refresh(self.allocator, self) catch return;
        if (!changed) return;
        if (self.onDidChangeTitle) |*event| event.fire({}) catch {};
    }

    pub fn isRunning(self: *const TerminalInstance) bool {
        if (self.host_process) |host| return host.isRunning();
        return self.exit == null and (if (self.process) |*native| native.isRunning() else if (self.extension_process) |proxy| !proxy.closed else false);
    }

    fn hostWrite(context: *anyopaque, data: []const u8) void {
        const self: *TerminalInstance = @ptrCast(@alignCast(context));
        self.writeProcessInput(data);
    }

    fn hostBell(context: *anyopaque) void {
        const self: *TerminalInstance = @ptrCast(@alignCast(context));
        self.feedBell();
    }

    fn hostTitle(context: *anyopaque, title: []const u8) void {
        const self: *TerminalInstance = @ptrCast(@alignCast(context));
        const copy = self.allocator.dupe(u8, title) catch return;
        if (self.sequence) |old| self.allocator.free(old);
        self.sequence = copy;
        self.refreshLabel();
    }

    fn hostPwd(context: *anyopaque, pwd: []const u8) void {
        const self: *TerminalInstance = @ptrCast(@alignCast(context));
        const copy = self.allocator.dupe(u8, pwd) catch return;
        if (self.cwd) |old| self.allocator.free(old);
        self.cwd = copy;
        self.refreshLabel();
        if (self.onDidChangeCwd) |*event| event.fire({}) catch {};
    }

    fn hostReset(context: *anyopaque) void {
        const self: *TerminalInstance = @ptrCast(@alignCast(context));
        if (self.sequence) |old| self.allocator.free(old);
        self.sequence = null;
        if (self.cwd) |old| self.allocator.free(old);
        self.cwd = null;
        self.refreshLabel();
    }

    fn hostLineData(context: *anyopaque, line: []const u8) void {
        const self: *TerminalInstance = @ptrCast(@alignCast(context));
        if (self.onLineData) |*event| event.fire(line) catch {};
    }

    fn hostHold(_: *anyopaque, _: bool) void {}
};

/// Port of `TerminalLabelComputer` from
/// `src/vs/workbench/contrib/terminal/browser/terminalInstance.ts`.
pub const TerminalLabelComputer = struct {
    title: []u8,
    description: []u8,
    title_template: []const u8 = "${process}",
    description_template: []const u8 = "${task}${separator}${local}${separator}${cwdFolder}",
    separator: []const u8 = " - ",
    multi_root: bool = false,

    pub fn init(allocator: Allocator) !TerminalLabelComputer {
        return .{
            .title = try allocator.dupe(u8, ""),
            .description = try allocator.dupe(u8, ""),
        };
    }

    pub fn deinit(self: *TerminalLabelComputer, allocator: Allocator) void {
        allocator.free(self.title);
        allocator.free(self.description);
    }

    /// Upstream refreshLabel delivers a change to the instance when either
    /// computed label changes. The instance owns this computer directly.
    pub fn refresh(self: *TerminalLabelComputer, allocator: Allocator, instance: *const TerminalInstance) !bool {
        const title = try self.compute(allocator, instance, self.title_template, true);
        errdefer allocator.free(title);
        const description = try self.compute(allocator, instance, self.description_template, false);
        if (std.mem.eql(u8, self.title, title) and std.mem.eql(u8, self.description, description)) {
            allocator.free(title);
            allocator.free(description);
            return false;
        }
        allocator.free(self.title);
        allocator.free(self.description);
        self.title = title;
        self.description = description;
        return true;
    }

    fn compute(
        self: *const TerminalLabelComputer,
        allocator: Allocator,
        instance: *const TerminalInstance,
        template: []const u8,
        is_title: bool,
    ) ![]u8 {
        const label_template = std.mem.trim(u8, template, " \n\r\t");
        if (label_template.len == 0) {
            if (!is_title) return allocator.dupe(u8, "");
            return allocator.dupe(u8, instance.process_name);
        }
        if (is_title and instance.static_title != null) {
            return sanitize(allocator, instance.static_title.?);
        }

        const cwd = instance.cwd orelse instance.initial_cwd orelse "";
        const cwd_folder = if (cwd.len > 0) blk: {
            if (self.multi_root) break :blk std.fs.path.basename(cwd);
            if (instance.workspace_folder) |folder| {
                if (!std.mem.eql(u8, folder, cwd)) break :blk std.fs.path.basename(cwd);
            }
            break :blk "";
        } else "";

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        var pending_separator = false;
        var i: usize = 0;
        while (i < label_template.len) {
            if (std.mem.startsWith(u8, label_template[i..], "${")) {
                if (std.mem.indexOfScalarPos(u8, label_template, i + 2, '}')) |end| {
                    const name = label_template[i + 2 .. end];
                    if (std.mem.eql(u8, name, "separator")) {
                        pending_separator = out.items.len > 0;
                    } else {
                        const value = templateVariable(instance, name, cwd, cwd_folder);
                        if (value.len > 0) {
                            if (pending_separator) try out.appendSlice(allocator, self.separator);
                            pending_separator = false;
                            try out.appendSlice(allocator, value);
                        }
                    }
                    i = end + 1;
                    continue;
                }
            }
            if (pending_separator) try out.appendSlice(allocator, self.separator);
            pending_separator = false;
            try out.append(allocator, label_template[i]);
            i += 1;
        }
        const sanitized = try sanitize(allocator, out.items);
        defer allocator.free(sanitized);
        const label = std.mem.trim(u8, sanitized, " ");
        return allocator.dupe(u8, if (is_title and label.len == 0) instance.process_name else label);
    }
};

fn templateVariable(instance: *const TerminalInstance, name: []const u8, cwd: []const u8, cwd_folder: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "process")) return instance.process_name;
    if (std.mem.eql(u8, name, "cwd")) return cwd;
    if (std.mem.eql(u8, name, "cwdFolder")) return cwd_folder;
    if (std.mem.eql(u8, name, "workspaceFolder") or std.mem.eql(u8, name, "workspaceFolderName")) {
        const folder = instance.workspace_folder orelse return "";
        return std.fs.path.basename(folder);
    }
    if (std.mem.eql(u8, name, "sequence")) return instance.sequence orelse "";
    return "";
}

fn sanitize(allocator: Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (value) |ch| {
        if (ch == '\n' or ch == '\r' or ch == '\t') continue;
        try out.append(allocator, ch);
    }
    return out.toOwnedSlice(allocator);
}

test "TerminalLabelComputer: process/cwd/workspace templates" {
    const allocator = std.testing.allocator;
    var instance = TerminalInstance{
        .allocator = allocator,
        .id = 1,
        .process = undefined,
        .onExit = .init(allocator),
        .emulator = undefined,
        .cols = 80,
        .rows = 24,
        .process_name = try allocator.dupe(u8, "zsh"),
        .profile_name = try allocator.dupe(u8, "zsh"),
        .initial_cwd = try allocator.dupe(u8, "/root"),
        .workspace_folder = try allocator.dupe(u8, "/root"),
    };
    defer {
        allocator.free(instance.process_name);
        allocator.free(instance.profile_name);
        allocator.free(instance.initial_cwd.?);
        allocator.free(instance.workspace_folder.?);
    }
    var labels = try TerminalLabelComputer.init(allocator);
    defer labels.deinit(allocator);
    labels.title_template = "${process}";
    labels.description_template = "${cwd} - ${workspaceFolder}";
    try std.testing.expect(try labels.refresh(allocator, &instance));
    try std.testing.expectEqualStrings("zsh", labels.title);
    try std.testing.expectEqualStrings("/root - root", labels.description);
    try std.testing.expect(!try labels.refresh(allocator, &instance));

    labels.description_template = "${task}${separator}${local}${separator}${cwdFolder}";
    try std.testing.expect(try labels.refresh(allocator, &instance));
    try std.testing.expectEqualStrings("", labels.description);
    labels.description_template = "${process}${separator}${task}${separator}${workspaceFolder}${separator}";
    try std.testing.expect(try labels.refresh(allocator, &instance));
    try std.testing.expectEqualStrings("zsh - root", labels.description);
}

test "TerminalInstance: clipboard paste uses bracketed paste and right click reports when captured" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const ProcessRequest = @import("./terminalProcessExtHostProxy.zig").Request;
    const Probe = struct {
        buf: std.ArrayList(u8) = .empty,

        fn request(context: *anyopaque, _: usize, value: ProcessRequest) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            switch (value) {
                .input => |data| try self.buf.appendSlice(allocator, data),
                else => {},
            }
        }
    };
    var probe = Probe{};
    defer probe.buf.deinit(allocator);
    const instance = try TerminalInstance.create(allocator, io, 7, .{
        .shell = "shell",
        .profile_name = "shell",
        .extension_pty = .{ .context = &probe, .request = Probe.request },
    });
    defer instance.deinit();

    instance.emulator.feed("\x1b[?2004h");
    instance.pasteText("hello\nworld");
    try std.testing.expectEqualStrings("\x1b[200~hello\nworld\x1b[201~", probe.buf.items);

    probe.buf.clearRetainingCapacity();
    instance.emulator.feed("\x1b[?1000h");
    var event: ui.MouseEvent = .{ .kind = .down, .button = .right, .x = 3, .y = 2 };
    instance.handleMouseEvent(ui.Rect.fromFloats(0, 0, 20, 5), &event);
    try std.testing.expect(probe.buf.items.len > 0);
    try std.testing.expect(probe.buf.items[0] == 0x1b);

    probe.buf.clearRetainingCapacity();
    var click: ui.MouseEvent = .{ .kind = .down, .button = .left, .x = 3, .y = 2 };
    instance.handleMouseEvent(ui.Rect.fromFloats(0, 0, 20, 5), &click);
    try std.testing.expect(probe.buf.items.len > 0);
}
