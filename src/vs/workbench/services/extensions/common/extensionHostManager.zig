// Workbench-side owner of the Node extension host process.
//
// Transport adaptation of VS Code's IPCExtHostConnection: a local Unix socket
// or Windows named pipe carries the existing framed RPC stream. The pinned
// desktop Electron MessagePort is not available in a standalone Zig process.
// The transport and RPC bytes are independent.
//
// The reader thread only copies complete frames into a queue. `pump()` runs on
// the window thread after attachment. The terminal adaptation of the
// LocalProcessExtensionHost handshake waits for complete frames, EOF or
// cancellation before transferring RPC dispatch to that window.
const std = @import("std");
const processes = @import("../../../../base/node/processes.zig");
const builtin = @import("builtin");
const telemetry_mod = @import("../../../../platform/telemetry/node/telemetryUtils.zig");
pub const ProposalPolicy = @import("extensionsProposedApi.zig").Policy;
const log = @import("../../../../platform/log/common/log.zig");
const ipc = @import("../../../../base/parts/ipc/node/ipc.net.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const time_compat = @import("../../../../base/common/timeCompat.zig");
const Allocator = std.mem.Allocator;
const rpcProtocol = @import("rpcProtocol.zig");
const proxyIdentifier = @import("proxyIdentifier.zig");

pub const max_frame_size: usize = 64 * 1024 * 1024;
// LocalProcessExtensionHost._establishProtocol/_performHandshake allow 60s
// for connection and each handshake phase; the 10s upstream notification is
// a warning, not a deadline that terminates a slow-starting host.
pub const startup_timeout_ms: u32 = 60_000;

/// Bun runs the extension host through its Node compatibility layer and the
/// runtime plugin shim in `host/extensionHost.ts`. Bun 1.5 is the first
/// release whose runtime `Bun.plugin` onResolve hooks handle the bare
/// `vscode` specifier used by the upstream extension host.
pub const minimum_bun_version = "1.5.0";
pub const minimum_bun_version_parts = [3]u32{ 1, 5, 0 };

/// The manager creates its own `Io` for the host transport, and that `Io` must
/// carry the process environment: `std.process.spawn` resolves `node` against
/// the `Io`'s environment, not the calling process's, so an empty one makes
/// every bare executable name fail with `FileNotFound`.
fn processEnviron() std.process.Environ {
    return switch (builtin.os.tag) {
        .windows => .{ .block = .global },
        else => if (builtin.link_libc)
            .{ .block = .{ .slice = @ptrCast(@as([:null]?[*:0]u8, std.mem.span(std.c.environ))) } }
        else
            .empty,
    };
}

/// `std.os.linux.getpid` type-checks on every target but issues a Linux
/// syscall, which traps with SIGSYS on other kernels.
pub fn currentProcessId() u32 {
    return switch (builtin.os.tag) {
        .linux => @intCast(std.os.linux.getpid()),
        .plan9 => std.os.plan9.getpid(),
        .windows => std.os.windows.GetCurrentProcessId(),
        else => @intCast(std.c.getpid()),
    };
}

pub const ExtensionHostError = error{
    HostExited,
    HostTimeout,
    InvalidFrame,
    FrameTooLarge,
    SocketSetupFailed,
    HandshakeFailed,
};

pub const ExtensionDescription = struct {
    /// Absolute extension directory.
    path: []const u8,
    contribution_path: ?[]const u8 = null,
    parsed: std.json.Parsed(std.json.Value),
    manifest: std.json.Value,
    identifier: []const u8,
    activation_events: []const []const u8,
    /// A system/builtin extension (`isBuiltin` in `IExtensionDescription`).
    is_builtin: bool = false,
    /// An extension loaded from a development/unpacked location.
    is_under_development: bool = false,
    explicit_proposed_api: bool = false,

    pub fn deinit(self: *ExtensionDescription, allocator: Allocator) void {
        for (self.activation_events) |event| allocator.free(event);
        if (self.activation_events.len > 0) allocator.free(self.activation_events);
        self.parsed.deinit();
        allocator.free(self.identifier);
        allocator.free(self.path);
        if (self.contribution_path) |path| allocator.free(path);
    }
};

pub const Options = struct {
    /// Explicit runtime override. When null, a supported Bun from `PATH` is
    /// preferred and Node.js (`node`) is the fallback.
    node_path: ?[]const u8 = null,
    /// host/dist/extensionHost.mjs
    host_script: []const u8,
    extensions: []const *const ExtensionDescription,
    proposal_policy: ProposalPolicy = .{},
    log_level: log.LogLevel = log.DEFAULT_LOG_LEVEL,
    workspace_path: ?[]const u8 = null,
    workspace_data: ?std.json.Value = null,
    workspace_name: []const u8 = "workspace",
    /// The TUI user data directory; storage and logs follow upstream's
    /// `<userData>/User/...` and `<userData>/logs` layout.
    user_data_dir: []const u8,
    app_root: []const u8,
    parent_pid: u32,
    /// API-layer proxy identifiers; the services RPC layer stays generic.
    ext_host_commands: ?proxyIdentifier.ProxyIdentifier = null,
    ext_host_extension_service: ?proxyIdentifier.ProxyIdentifier = null,
    /// API-layer protocol fallback for unimplemented actors.
    unsupported_reply: ?rpcProtocol.UnsupportedReplyHook = null,
    /// Grace period after sending Terminate (3) before forcefully killing the
    /// child process group, giving extensions time to run `deactivate()`.
    shutdown_grace_ms: u32 = 1500,
    /// Workbench-resolved telemetry identifiers passed through to extension
    /// host `initData.telemetryInfo`.
    telemetry_info: telemetry_mod.TelemetryInfo = .{},
};

const ResolvedRuntime = struct {
    path: []const u8,
    owned: bool,

    fn deinit(self: ResolvedRuntime, allocator: Allocator) void {
        if (self.owned) allocator.free(self.path);
    }
};

pub fn parseVersionPrefix(text: []const u8) ?[3]u32 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    var parts: [3]u32 = .{ 0, 0, 0 };
    var count: usize = 0;
    var index: usize = 0;
    while (index < trimmed.len and count < parts.len) {
        if (!std.ascii.isDigit(trimmed[index])) return if (count > 0) parts else null;
        var value: u32 = 0;
        while (index < trimmed.len and std.ascii.isDigit(trimmed[index])) : (index += 1) {
            const digit: u32 = trimmed[index] - '0';
            if (value > (std.math.maxInt(u32) - digit) / 10) return null;
            value = value * 10 + digit;
        }
        parts[count] = value;
        count += 1;
        if (index < trimmed.len and trimmed[index] == '.') {
            index += 1;
            continue;
        }
        break;
    }
    if (count == 0) return null;
    return parts;
}

pub fn versionAtLeast(version: [3]u32, minimum: [3]u32) bool {
    for (version, minimum) |value, floor| {
        if (value > floor) return true;
        if (value < floor) return false;
    }
    return true;
}

fn findExecutableInPath(allocator: Allocator, io: std.Io, env: *const std.process.Environ.Map, name: []const u8) !?[]u8 {
    const search = env.get("PATH") orelse return null;
    var directories = std.mem.tokenizeScalar(u8, search, std.fs.path.delimiter);
    while (directories.next()) |raw_directory| {
        var directory = std.mem.trim(u8, raw_directory, " \t");
        if (directory.len >= 2 and directory[0] == '"' and directory[directory.len - 1] == '"') {
            directory = directory[1 .. directory.len - 1];
        }
        if (directory.len == 0) continue;
        const candidate = try std.fs.path.resolve(allocator, &.{ directory, name });
        if (builtin.os.tag == .windows) {
            std.Io.Dir.cwd().access(io, candidate, .{}) catch {
                allocator.free(candidate);
                continue;
            };
        } else {
            std.Io.Dir.cwd().access(io, candidate, .{ .execute = true }) catch {
                allocator.free(candidate);
                continue;
            };
        }
        return candidate;
    }
    return null;
}

fn bunSupportsExtensionHost(allocator: Allocator, io: std.Io, executable: []const u8) bool {
    const result = std.process.run(allocator, io, .{
        .argv = &.{ executable, "--version" },
        .stdout_limit = .limited(256),
        .stderr_limit = .limited(256),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(2), .clock = .awake } },
    }) catch return false;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (!result.term.success()) return false;
    const version = parseVersionPrefix(result.stdout) orelse return false;
    return versionAtLeast(version, minimum_bun_version_parts);
}

/// Resolves the preferred extension-host runtime executable (`bun` >= 1.3.10
/// if available on `PATH`, otherwise `node`). Callers that restart the host
/// repeatedly can cache the returned path to avoid spawning `bun --version` on
/// every restart.
pub fn resolveRuntimePath(allocator: Allocator, io: std.Io, override: ?[]const u8) ![]u8 {
    const resolved = try resolveHostRuntime(allocator, io, override);
    if (resolved.owned) return @constCast(resolved.path);
    return allocator.dupe(u8, resolved.path);
}

fn resolveHostRuntime(allocator: Allocator, io: std.Io, override: ?[]const u8) !ResolvedRuntime {
    if (override) |path| return .{ .path = path, .owned = false };
    var env = try processEnviron().createMap(allocator);
    defer env.deinit();
    const bun_name = if (builtin.os.tag == .windows) "bun.exe" else "bun";
    if (try findExecutableInPath(allocator, io, &env, bun_name)) |bun_path| {
        if (bunSupportsExtensionHost(allocator, io, bun_path)) {
            return .{ .path = bun_path, .owned = true };
        }
        allocator.free(bun_path);
    }
    return .{ .path = "node", .owned = false };
}

const ProtocolWriter = @import("../../../../base/parts/ipc/common/ipc.net.zig").ProtocolWriter;

const SendContext = struct {
    stream: ipc.Connection,
    io: std.Io,
    owner: *HostManager,
    writer: ProtocolWriter,

    fn send(context: *anyopaque, payload: []const u8) void {
        const self: *SendContext = @ptrCast(@alignCast(context));
        self.write(payload) catch {
            self.owner.setEof();
        };
    }

    fn write(self: *SendContext, payload: []const u8) !void {
        if (payload.len > max_frame_size) return ExtensionHostError.FrameTooLarge;
        var length: [4]u8 = undefined;
        std.mem.writeInt(u32, &length, @intCast(payload.len), .big);
        try self.writer.write(&length, payload);
    }

    fn writeDetached(context: *anyopaque, bytes: []const u8) !void {
        const self: *SendContext = @ptrCast(@alignCast(context));
        try self.stream.writeAll(self.io, bytes);
    }

    fn failed(context: *anyopaque) void {
        const self: *SendContext = @ptrCast(@alignCast(context));
        self.owner.setEof();
    }

    fn transport(self: *SendContext) rpcProtocol.Transport {
        return .{ .context = self, .send_fn = send };
    }
};

/// Port of IPCExtHostConnection's environment contract and the standalone
/// process-launch boundary. Electron's utility process is not required.
fn spawnHost(allocator: Allocator, io: std.Io, options: Options, endpoint: []const u8) !processes.ChildProcess {
    const runtime = try resolveHostRuntime(allocator, io, options.node_path);
    defer runtime.deinit(allocator);
    var env = try processEnviron().createMap(allocator);
    defer env.deinit();
    _ = env.swapRemove("VSCODE_EXTHOST_WILL_SEND_SOCKET");
    _ = env.swapRemove("VSCODE_WILL_SEND_MESSAGE_PORT");
    try env.put("VSCODE_EXTHOST_IPC_HOOK", endpoint);
    const stderr_path = try std.fs.path.join(allocator, &.{ options.user_data_dir, "logs", "extension-host.log" });
    defer allocator.free(stderr_path);
    if (std.fs.path.dirname(stderr_path)) |directory| try std.Io.Dir.cwd().createDirPath(io, directory);

    // POSIX needs shell redirection because posix_spawn with .file/.pipe
    // returned EBADF in the live TUI. Pass the log as $0 and forward the
    // runtime command unchanged through "$@".
    const launcher = if (builtin.os.tag == .windows) [_][]const u8{} else [_][]const u8{
        "/bin/sh", "-c", "exec \"$@\" </dev/null >>\"$0\" 2>&1", stderr_path,
    };
    // Older installed bundles still need --socket alongside the IPC hook.
    const host_args = [_][]const u8{ options.host_script, "--socket", endpoint };
    // Bun would otherwise load the working directory's .env into the host.
    const name = std.fs.path.basename(runtime.path);
    const is_bun = std.mem.eql(u8, name, "bun") or std.ascii.eqlIgnoreCase(name, "bun.exe");
    const argv: []const []const u8 = if (is_bun)
        &(launcher ++ [_][]const u8{ runtime.path, "--no-env-file" } ++ host_args)
    else
        &(launcher ++ [_][]const u8{runtime.path} ++ host_args);

    if (builtin.os.tag == .windows) {
        // Keep both output streams off the terminal and separate from IPC.
        // Separate files avoid two independently opened file offsets writing
        // over each other on Windows. No command interpreter is involved.
        const stdout_path = try std.fs.path.join(allocator, &.{ options.user_data_dir, "logs", "extension-host.stdout.log" });
        defer allocator.free(stdout_path);
        const stderr = try std.Io.Dir.cwd().createFile(io, stderr_path, .{});
        defer stderr.close(io);
        const stdout = try std.Io.Dir.cwd().createFile(io, stdout_path, .{});
        defer stdout.close(io);
        return processes.spawn(io, .{
            .argv = argv,
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .{ .file = stdout },
            .stderr = .{ .file = stderr },
            .create_no_window = true,
        });
    }

    // Keep the parent's process group on POSIX: the extension host stays in
    // the foreground job for Ctrl+Z (`kill(0, SIGTSTP)`) / `fg`, and
    // interactive helper shells spawned by extensions (such as
    // `vscode.terminal-suggest` running `bash -icl alias`) are not stopped by
    // `SIGTTIN`/`SIGTTOU` when accessing the controlling terminal.
    return processes.spawn(io, .{
        .argv = argv,
        .environ_map = &env,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    });
}

/// The startup worker owns the transport until Ready. Cancellation from
/// the window must wake an active wait before joining the worker. Keep the
/// host borrowed only for that interval, including on timeout and error.
pub const Startup = struct {
    io: std.Io,
    canceled: std.atomic.Value(bool) = .init(false),
    mutex: std.Io.Mutex = .init,
    waiting: ?*HostManager = null,

    pub fn cancel(self: *Startup) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.canceled.store(true, .release);
        if (self.waiting) |host| {
            host.queue_mutex.lockUncancelable(host.io);
            defer host.queue_mutex.unlock(host.io);
            host.frame_ready.signal(host.io);
        }
    }

    pub fn expectControl(self: *Startup, host: *HostManager, value: u8, timeout_ms: u32) !void {
        self.mutex.lockUncancelable(self.io);
        self.waiting = host;
        self.mutex.unlock(self.io);
        defer {
            self.mutex.lockUncancelable(self.io);
            self.waiting = null;
            self.mutex.unlock(self.io);
        }
        try host.expectControlCancelable(value, timeout_ms, &self.canceled);
    }
};

pub const HostManager = struct {
    allocator: Allocator,
    child: processes.ChildProcess,
    server: ipc.Server,
    stream: ipc.Connection,
    io_state: std.Io.Threaded,
    io: std.Io,
    sender: *SendContext,
    rpc: rpcProtocol.RpcProtocol,
    queue: std.ArrayList([]u8),
    queue_head: usize = 0,
    queue_mutex: std.Io.Mutex = .init,
    frame_ready: std.Io.Condition = .init,
    reader: ?std.Thread = null,
    ready_task: ?*@import("../../../../base/common/windowDispatch.zig").Task = null,
    awaiting: ?*AwaitSlot = null,
    control_waiter: ?*ControlWaiter = null,
    pending_control: ?u8 = null,
    eof: bool = false,
    window_disconnected: bool = false,
    started: bool = false,
    stopped: bool = false,
    shutdown_grace_ms: u32 = 1500,
    requested_activation_events: std.StringHashMapUnmanaged(void) = .empty,
    ext_host_commands: ?proxyIdentifier.ProxyIdentifier = null,
    ext_host_extension_service: ?proxyIdentifier.ProxyIdentifier = null,

    pub fn start(allocator: Allocator, options: Options) !*HostManager {
        var never_canceled = std.atomic.Value(bool).init(false);
        return startCancelable(allocator, options, &never_canceled);
    }

    pub fn startCancelable(allocator: Allocator, options: Options, canceled: *const std.atomic.Value(bool)) !*HostManager {
        if (canceled.load(.acquire)) return error.Canceled;
        const self = try allocator.create(HostManager);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .child = undefined,
            .server = undefined,
            .stream = undefined,
            .sender = undefined,
            .rpc = undefined,
            .queue = .empty,
            .io_state = undefined,
            .io = undefined,
            .ext_host_commands = options.ext_host_commands,
            .ext_host_extension_service = options.ext_host_extension_service,
            .shutdown_grace_ms = options.shutdown_grace_ms,
        };
        self.io_state = std.Io.Threaded.init(std.heap.page_allocator, .{ .environ = processEnviron() });
        self.io = self.io_state.io();

        errdefer self.io_state.deinit();
        errdefer self.queue.deinit(self.allocator);

        for (options.extensions) |extension| {
            if (canceled.load(.acquire)) return error.Canceled;
            const extension_storage = try std.fs.path.join(allocator, &.{ options.user_data_dir, "User", "globalStorage", extension.identifier });
            defer allocator.free(extension_storage);
            std.Io.Dir.cwd().createDirPath(self.io, extension_storage) catch {};
        }

        if (canceled.load(.acquire)) return error.Canceled;
        self.server = ipc.Server.listen(allocator, self.io, processEnviron()) catch return ExtensionHostError.SocketSetupFailed;
        errdefer self.server.deinit(self.io);

        self.child = spawnHost(allocator, self.io, options, self.server.path) catch return ExtensionHostError.HostExited;
        errdefer self.child.killAndWait(self.io);

        // A dead or stalled child cannot hold the workbench at startup.
        self.stream = self.server.acceptCancelable(self.io, startup_timeout_ms, canceled) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => return ExtensionHostError.HostTimeout,
            else => return ExtensionHostError.HostExited,
        };
        errdefer self.stream.close(self.io);

        self.sender = try allocator.create(SendContext);
        errdefer allocator.destroy(self.sender);
        self.sender.* = .{
            .stream = self.stream,
            .io = self.io,
            .owner = self,
            // Transport frames have no window lifetime. Use smp_allocator
            // instead of page_allocator so frames don't trigger per-message
            // VM syscalls while staying independent of the RPC allocator.
            .writer = .{ .allocator = std.heap.smp_allocator, .io = self.io, .sink = .{ .context = self.sender, .write = SendContext.writeDetached, .failed = SendContext.failed } },
        };
        try self.sender.writer.start();
        errdefer {
            self.sender.writer.stop();
            self.stream.shutdown(self.io);
            self.sender.writer.deinit();
        }
        self.rpc = rpcProtocol.RpcProtocol.init(allocator, self.io, self.sender.transport());
        if (options.unsupported_reply) |hook| self.rpc.unsupported_reply = hook;
        errdefer self.rpc.deinit();
        self.reader = try std.Thread.spawn(.{}, readerLoop, .{self});
        self.started = true;
        return self;
    }

    pub fn deinit(self: *HostManager) void {
        self.stop();
        self.failAwaiters();
        self.rpc.deinit();
        self.server.deinit(self.io);
        self.allocator.destroy(self.sender);
        for (self.queue.items[self.queue_head..]) |frame| self.allocator.free(frame);
        self.queue.deinit(self.allocator);
        var events = self.requested_activation_events.keyIterator();
        while (events.next()) |event| self.allocator.free(event.*);
        self.requested_activation_events.deinit(self.allocator);
        self.io_state.deinit();
        self.allocator.destroy(self);
    }

    pub fn stop(self: *HostManager) void {
        if (self.stopped) return;
        self.stopped = true;
        if (self.started) {
            self.started = false;
            const terminate = [_]u8{3};
            self.sendRawFrame(&terminate) catch {};
            self.sender.writer.flush(.{ .duration = .{ .raw = .fromMilliseconds(50), .clock = .awake } });
            // Wait up to `shutdown_grace_ms` for the extension host to finish
            // running `deactivate()` and close the IPC socket cleanly before
            // forcefully terminating its process group.
            if (self.shutdown_grace_ms > 0) {
                const deadline = time_compat.milliTimestamp(self.io) + self.shutdown_grace_ms;
                self.queue_mutex.lockUncancelable(self.io);
                defer self.queue_mutex.unlock(self.io);
                while (!self.eof) {
                    const remaining = deadline - time_compat.milliTimestamp(self.io);
                    if (remaining <= 0) break;
                    self.frame_ready.waitTimeout(self.io, &self.queue_mutex, .{
                        .duration = .{ .raw = .fromMilliseconds(remaining), .clock = .awake },
                    }) catch break;
                }
            }
        }
        self.sender.writer.stop();
        // Interrupt any in-flight read or write before joining either
        // transport thread; termination is best effort on a closing socket.
        self.stream.shutdown(self.io);
        self.sender.writer.deinit();
        if (self.reader) |thread| {
            thread.join();
            self.stream.close(self.io);
            self.reader = null;
        }
        self.child.killAndWait(self.io);
    }

    fn readerLoop(self: *HostManager) void {
        const max_retained_buffer: usize = 1024 * 1024;
        var buffer: std.ArrayList(u8) = .empty;
        defer buffer.deinit(self.allocator);
        var chunk: [16 * 1024]u8 = undefined;
        while (true) {
            const count = self.stream.read(self.io, &chunk) catch break;
            if (count == 0) break;
            buffer.appendSlice(self.allocator, chunk[0..count]) catch break;
            var read_offset: usize = 0;
            var oom = false;
            while (buffer.items.len - read_offset >= 4) {
                const length = std.mem.readInt(u32, buffer.items[read_offset..][0..4], .big);
                if (length > max_frame_size) {
                    self.setEof();
                    return;
                }
                if (buffer.items.len - read_offset < 4 + length) break;
                const payload = self.allocator.dupe(u8, buffer.items[read_offset + 4 .. read_offset + 4 + length]) catch {
                    oom = true;
                    break;
                };
                self.queue_mutex.lockUncancelable(self.io);
                self.queue.append(self.allocator, payload) catch {
                    self.queue_mutex.unlock(self.io);
                    self.allocator.free(payload);
                    oom = true;
                    break;
                };
                self.notifyReady();
                self.queue_mutex.unlock(self.io);
                read_offset += 4 + length;
            }
            if (oom) break;
            if (read_offset > 0) {
                const remaining = buffer.items.len - read_offset;
                if (remaining == 0) {
                    if (buffer.capacity > max_retained_buffer) {
                        buffer.clearAndFree(self.allocator);
                    } else {
                        buffer.clearRetainingCapacity();
                    }
                } else {
                    std.mem.copyForwards(u8, buffer.items[0..remaining], buffer.items[read_offset..]);
                    buffer.shrinkRetainingCapacity(remaining);
                }
            }
        }
        self.setEof();
    }

    fn setEof(self: *HostManager) void {
        self.queue_mutex.lockUncancelable(self.io);
        self.eof = true;
        self.notifyReady();
        self.queue_mutex.unlock(self.io);
    }

    // Called under queue_mutex. The reader only wakes a consumer. It
    // never dispatches RPC or invokes application code on its own thread.
    fn notifyReady(self: *HostManager) void {
        self.frame_ready.signal(self.io);
        if (self.ready_task) |task| task.post();
    }

    /// The reader owns only transport bytes; the window owns RPC dispatch.
    /// Detach under the same lock before freeing the window task.
    pub fn attachReadyTask(self: *HostManager, task: ?*@import("../../../../base/common/windowDispatch.zig").Task) void {
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        self.ready_task = task;
        if (task) |ready| {
            if (self.queue_head < self.queue.items.len or self.eof) ready.post();
        }
    }

    pub fn disconnectWindow(self: *HostManager) void {
        self.queue_mutex.lockUncancelable(self.io);
        self.ready_task = null;
        self.window_disconnected = true;
        self.frame_ready.signal(self.io);
        self.queue_mutex.unlock(self.io);
        self.failAwaiters();
    }

    pub fn isAwaitingReply(self: *const HostManager) bool {
        return self.awaiting != null or self.control_waiter != null;
    }

    pub fn hasEof(self: *HostManager) bool {
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        return self.eof;
    }

    fn popFrame(self: *HostManager) ?[]u8 {
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        if (self.queue_head >= self.queue.items.len) return null;
        const frame = self.queue.items[self.queue_head];
        self.queue_head += 1;
        if (self.queue_head == self.queue.items.len) {
            self.queue.clearRetainingCapacity();
            self.queue_head = 0;
        } else if (self.queue_head >= 64 and self.queue_head * 2 >= self.queue.items.len) {
            const remaining = self.queue.items.len - self.queue_head;
            std.mem.copyForwards([]u8, self.queue.items[0..remaining], self.queue.items[self.queue_head..]);
            self.queue.shrinkRetainingCapacity(remaining);
            self.queue_head = 0;
        }
        return frame;
    }

    pub fn pump(self: *HostManager) bool {
        var worked = false;
        while (!self.window_disconnected) {
            const frame = self.popFrame() orelse break;
            defer self.allocator.free(frame);
            if (frame.len == 1) {
                self.deliverControl(frame[0]);
            } else {
                self.rpc.receive(frame);
            }
            worked = true;
        }
        if (self.hasEof()) self.failAwaiters();
        return worked;
    }

    fn deliverControl(self: *HostManager, byte: u8) void {
        if (self.control_waiter) |waiter| {
            waiter.value = byte;
            waiter.done = true;
            self.control_waiter = null;
            waiter.event.set(waiter.io);
        } else {
            self.pending_control = byte;
        }
    }

    fn deadlineAfter(self: *HostManager, timeout_ms: u32) std.Io.Clock.Timestamp {
        return .fromNow(self.io, .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) });
    }

    /// The bootstrap worker and synchronous tests consume the queue before
    /// a window task owns it. Recheck under the reader lock to cover a frame
    /// arriving between popFrame and wait. A wake never resets the deadline.
    fn waitForInput(self: *HostManager, deadline: std.Io.Clock.Timestamp, canceled: ?*const std.atomic.Value(bool)) !void {
        self.queue_mutex.lockUncancelable(self.io);
        defer self.queue_mutex.unlock(self.io);
        if (std.Io.Timestamp.now(self.io, .awake).nanoseconds >= deadline.raw.nanoseconds) return ExtensionHostError.HostTimeout;
        while (self.queue_head >= self.queue.items.len) {
            if (canceled) |flag| if (flag.load(.acquire)) return error.Canceled;
            if (self.window_disconnected or self.eof) return ExtensionHostError.HostExited;
            self.frame_ready.waitTimeout(self.io, &self.queue_mutex, .{ .deadline = deadline }) catch |err| switch (err) {
                error.Timeout => return ExtensionHostError.HostTimeout,
                error.Canceled => return err,
            };
        }
    }

    pub fn waitUntil(self: *HostManager, context: *anyopaque, done: *const fn (*anyopaque) bool, timeout_ms: u32) !void {
        const deadline = self.deadlineAfter(timeout_ms);
        while (!done(context)) {
            _ = self.pump();
            if (self.window_disconnected or self.hasEof()) return ExtensionHostError.HostExited;
            if (!done(context)) try self.waitForInput(deadline, null);
        }
    }

    pub fn waitForRawFrame(self: *HostManager, timeout_ms: u32) ![]u8 {
        const deadline = self.deadlineAfter(timeout_ms);
        while (true) {
            if (self.popFrame()) |frame| return frame;
            try self.waitForInput(deadline, null);
        }
    }

    pub fn sendRawFrame(self: *HostManager, payload: []const u8) !void {
        try self.sender.write(payload);
    }

    pub fn expectControl(self: *HostManager, value: u8, timeout_ms: u32) !void {
        var never_canceled = std.atomic.Value(bool).init(false);
        return self.expectControlCancelable(value, timeout_ms, &never_canceled);
    }

    fn expectControlCancelable(self: *HostManager, value: u8, timeout_ms: u32, canceled: *const std.atomic.Value(bool)) !void {
        const deadline = self.deadlineAfter(timeout_ms);
        while (true) {
            if (canceled.load(.acquire)) return error.Canceled;
            if (self.popFrame()) |frame| {
                if (frame.len == 1) {
                    defer self.allocator.free(frame);
                    if (frame[0] != value) return ExtensionHostError.HandshakeFailed;
                    return;
                }
                // Requests can arrive before Initialized; dispatch them while
                // waiting for the control byte.
                self.rpc.receive(frame);
                self.allocator.free(frame);
                continue;
            }
            try self.waitForInput(deadline, canceled);
        }
    }

    /// Awaits a 1-byte protocol control frame from a WorkerIo fiber while
    /// letting the normal window queue dispatch interleaved RPC messages.
    pub fn expectControlAwait(
        self: *HostManager,
        window: *@import("../../../../base/common/windowDispatch.zig").Queue,
        expected: u8,
        timeout_ms: u32,
    ) !void {
        if (!@import("ui").WorkerIo.inFiber(window.io)) return error.NotInWindowFiber;
        if (self.pending_control) |byte| {
            self.pending_control = null;
            if (byte != expected) return ExtensionHostError.HandshakeFailed;
            return;
        }
        if (self.window_disconnected or self.hasEof()) return ExtensionHostError.HostExited;
        var waiter: ControlWaiter = .{ .io = window.io };
        self.control_waiter = &waiter;
        defer if (self.control_waiter == &waiter) {
            self.control_waiter = null;
        };
        const deadline = std.Io.Clock.Timestamp.fromNow(window.io, .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) });
        while (!waiter.event.isSet()) {
            waiter.event.waitTimeout(window.io, .{ .deadline = deadline }) catch |err| switch (err) {
                error.Timeout => {
                    if (std.Io.Timestamp.now(window.io, .awake).nanoseconds >= deadline.raw.nanoseconds) return ExtensionHostError.HostTimeout;
                },
                error.Canceled => return err,
            };
        }
        if (waiter.exited) return ExtensionHostError.HostExited;
        if (!waiter.done or waiter.value != expected) return ExtensionHostError.HandshakeFailed;
    }

    /// Sends init data as the first unframed-type payload after `Ready`.
    pub fn sendInitData(self: *HostManager, init_data: std.json.Value) !void {
        var writer: std.Io.Writer.Allocating = .init(self.allocator);
        defer writer.deinit();
        try std.json.Stringify.value(init_data, .{}, &writer.writer);
        try self.sendRawFrame(writer.written());
    }

    pub fn call(
        self: *HostManager,
        identifier: proxyIdentifier.ProxyIdentifier,
        method: []const u8,
        args: []const rpcProtocol.Arg,
        token: ?@import("../../../../base/common/cancellation.zig").CancellationToken,
        callback: rpcProtocol.ReplyCallback,
    ) !u32 {
        return self.rpc.call(identifier, method, args, token, callback);
    }

    pub fn setActor(self: *HostManager, identifier: proxyIdentifier.ProxyIdentifier, handler: rpcProtocol.ActorHandler) void {
        self.rpc.set(identifier, handler);
    }

    /// Runs from a WorkerIo fiber. Incoming frames are dispatched by the
    /// normal window queue, including requests nested inside this RPC.
    /// No recursive pump and no blocking wait on the window thread.
    pub fn requestAwait(
        self: *HostManager,
        window: *@import("../../../../base/common/windowDispatch.zig").Queue,
        allocator: Allocator,
        identifier: proxyIdentifier.ProxyIdentifier,
        method: []const u8,
        args: []const rpcProtocol.Arg,
        token: ?@import("../../../../base/common/cancellation.zig").CancellationToken,
        timeout_ms: u32,
    ) !std.json.Value {
        const cancellation = @import("../../../../base/common/cancellation.zig");
        if (!@import("ui").WorkerIo.inFiber(window.io)) return error.NotInWindowFiber;
        if (self.window_disconnected or self.hasEof()) return ExtensionHostError.HostExited;
        const effective_token = token orelse cancellation.CancellationToken.None;
        try effective_token.throwIfCancellationRequested();
        var slot: AwaitSlot = .{
            .owner = self,
            .io = window.io,
            .allocator = allocator,
            .token = effective_token,
        };
        const listener = try effective_token.onCancellationRequested(cancellation.CancellationListener.from(AwaitSlot, &slot, AwaitSlot.canceled));
        defer listener.dispose();
        slot.id = try self.rpc.call(identifier, method, args, token, .{ .context = &slot, .callback = AwaitSlot.callback });
        slot.next = self.awaiting;
        self.awaiting = &slot;
        defer slot.detach();
        errdefer if (slot.has_value) rpcProtocol.freeJsonValue(allocator, slot.value);

        const deadline = std.Io.Clock.Timestamp.fromNow(window.io, .{ .clock = .awake, .raw = .fromMilliseconds(timeout_ms) });
        while (!slot.event.isSet()) {
            slot.event.waitTimeout(window.io, .{ .deadline = deadline }) catch |err| switch (err) {
                error.Timeout => {
                    if (std.Io.Timestamp.now(window.io, .awake).nanoseconds >= deadline.raw.nanoseconds) return ExtensionHostError.HostTimeout;
                },
                error.Canceled => return err,
            };
        }
        try effective_token.throwIfCancellationRequested();
        if (slot.exited) return ExtensionHostError.HostExited;
        if (slot.failed) return error.RequestFailed;
        return slot.value;
    }

    fn failAwaiters(self: *HostManager) void {
        if (self.control_waiter) |waiter| {
            self.control_waiter = null;
            if (!waiter.done) waiter.exited = true;
            waiter.event.set(waiter.io);
        }
        while (self.awaiting) |slot| {
            slot.detach();
            if (!slot.done) slot.exited = true;
            slot.event.set(slot.io);
        }
    }

    /// Legacy direct-call harness for protocol and provider tests. The
    /// production window must never recursively pump the extension transport;
    /// use requestAwait from an owned window fiber or a deferred callback.
    pub fn requestSync(
        self: *HostManager,
        allocator: Allocator,
        identifier: proxyIdentifier.ProxyIdentifier,
        method: []const u8,
        args: []const rpcProtocol.Arg,
        token: ?@import("../../../../base/common/cancellation.zig").CancellationToken,
        timeout_ms: u32,
    ) !std.json.Value {
        if (!builtin.is_test) return error.NotInWindowFiber;
        const slot = try allocator.create(SyncSlot);
        slot.* = .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
        errdefer {
            slot.arena.deinit();
            allocator.destroy(slot);
        }
        const id = try self.rpc.call(identifier, method, args, token, .{ .context = slot, .callback = SyncSlot.callback });
        const deadline = self.deadlineAfter(timeout_ms);
        while (!slot.done) {
            _ = self.pump();
            if (self.hasEof()) {
                self.rpc.cancel(id);
                return ExtensionHostError.HostExited;
            }
            if (slot.done) break;
            self.waitForInput(deadline, null) catch |err| {
                self.rpc.cancel(id);
                return err;
            };
        }
        if (slot.failed) return error.RequestFailed;
        const value = slot.value orelse std.json.Value.null;
        const result = try rpcProtocol.cloneJsonValue(allocator, value);
        slot.arena.deinit();
        allocator.destroy(slot);
        return result;
    }

    pub fn notify(
        self: *HostManager,
        identifier: proxyIdentifier.ProxyIdentifier,
        method: []const u8,
        args: []const rpcProtocol.Arg,
    ) !void {
        try self.rpc.notify(identifier, method, args);
    }

    /// Activates extensions registered for `activation_event` in the host.
    /// Upstream awaits the returned promise; the terminal workbench fires it
    /// and lets the host queue the activation, exactly like a workbench that
    /// does not block the UI on extension activation.
    pub fn executeContributedCommand(self: *HostManager, id: []const u8, values: []const std.json.Value) !void {
        const args = try self.allocator.alloc(rpcProtocol.Arg, values.len + 1);
        defer self.allocator.free(args);
        args[0] = .{ .json = .{ .string = id } };
        for (values, args[1..]) |value, *arg| arg.* = .{ .json = value };
        try self.notify(self.ext_host_commands orelse return error.MissingProtocolIdentifier, "$executeContributedCommand", args);
    }

    pub fn rememberActivationEvent(self: *HostManager, activation_event: []const u8) !void {
        if (!self.requested_activation_events.contains(activation_event)) {
            const owned = try self.allocator.dupe(u8, activation_event);
            errdefer self.allocator.free(owned);
            try self.requested_activation_events.put(self.allocator, owned, {});
        }
    }

    pub fn activateByEvent(self: *HostManager, activation_event: []const u8, activation_kind: u32) !void {
        try self.rememberActivationEvent(activation_event);
        var args = [_]rpcProtocol.Arg{
            .{ .json = .{ .string = activation_event } },
            .{ .json = .{ .integer = @intCast(activation_kind) } },
        };
        _ = try self.rpc.call(
            self.ext_host_extension_service orelse return error.MissingProtocolIdentifier,
            "$activateByEvent",
            &args,
            null,
            noop_callback,
        );
    }
};

const ControlWaiter = struct {
    io: std.Io,
    event: std.Io.Event = .unset,
    value: u8 = 0,
    done: bool = false,
    exited: bool = false,
};

const AwaitSlot = struct {
    owner: ?*HostManager,
    next: ?*AwaitSlot = null,
    io: std.Io,
    id: u32 = undefined,
    allocator: Allocator,
    token: @import("../../../../base/common/cancellation.zig").CancellationToken,
    event: std.Io.Event = .unset,
    value: std.json.Value = .null,
    has_value: bool = false,
    done: bool = false,
    failed: bool = false,
    exited: bool = false,

    fn callback(context: *anyopaque, reply: rpcProtocol.Reply) void {
        const self: *AwaitSlot = @ptrCast(@alignCast(context));
        self.done = true;
        defer self.event.set(self.io);
        if (self.token.isCancellationRequested()) return;
        switch (reply) {
            .json => |value| {
                self.value = rpcProtocol.cloneJsonValue(self.allocator, value) catch {
                    self.failed = true;
                    return;
                };
                self.has_value = true;
            },
            .json_buffers => |value| {
                self.value = rpcProtocol.cloneJsonValue(self.allocator, value.value) catch {
                    self.failed = true;
                    return;
                };
                self.has_value = true;
            },
            .empty => {},
            else => self.failed = true,
        }
    }

    fn canceled(self: *AwaitSlot) void {
        self.event.set(self.io);
    }

    fn detach(self: *AwaitSlot) void {
        const owner = self.owner orelse return;
        var link = &owner.awaiting;
        while (link.*) |slot| {
            if (slot == self) {
                link.* = self.next;
                break;
            }
            link = &slot.next;
        }
        if (!self.done) {
            // If `token` was cancelled, `rpc.call`'s cancellation listener
            // already sent `.cancel` on the wire.
            if (self.token.state != null and self.token.isCancellationRequested()) {
                owner.rpc.dropPending(self.id);
            } else {
                owner.rpc.cancel(self.id);
            }
        }
        self.owner = null;
    }
};

const SyncSlot = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    done: bool = false,
    failed: bool = false,
    value: ?std.json.Value = null,

    fn callback(context: *anyopaque, reply: rpcProtocol.Reply) void {
        const self: *SyncSlot = @ptrCast(@alignCast(context));
        self.done = true;
        switch (reply) {
            .json => |value| self.value = rpcProtocol.cloneJsonValue(self.arena.allocator(), value) catch {
                self.failed = true;
                return;
            },
            .json_buffers => |value| self.value = rpcProtocol.cloneJsonValue(self.arena.allocator(), value.value) catch {
                self.failed = true;
                return;
            },
            .empty => self.value = .null,
            .buffer => self.failed = true,
            .err => self.failed = true,
        }
    }
};

pub const noop_callback = rpcProtocol.ReplyCallback{
    .context = undefined,
    .callback = struct {
        fn cb(_: *anyopaque, _: rpcProtocol.Reply) void {}
    }.cb,
};

pub fn fileUri(arena: Allocator, path: []const u8) !std.json.Value {
    return std_uri.jsonComponents(arena, .{ .scheme = "file", .path = .{ .raw = path } });
}

pub fn extensionIdentifierJson(arena: Allocator, identifier: []const u8) !std.json.Value {
    var result: std.json.ObjectMap = .empty;
    try result.put(arena, "value", .{ .string = try arena.dupe(u8, identifier) });
    try result.put(arena, "_lower", .{ .string = try std.ascii.allocLowerString(arena, identifier) });
    return .{ .object = result };
}

/// Common IExtensionDescription shape used by both initial data and deltas.
pub fn extensionDescriptionJson(arena: Allocator, extension: *const ExtensionDescription, policy: ProposalPolicy) !std.json.Value {
    var description = switch (extension.manifest) {
        .object => |object| try object.clone(arena),
        else => return error.InvalidManifest,
    };
    try policy.update(arena, &description, extension.identifier, extension.is_builtin, extension.explicit_proposed_api);
    try description.put(arena, "id", .{ .string = try arena.dupe(u8, extension.identifier) });
    try description.put(arena, "identifier", try extensionIdentifierJson(arena, extension.identifier));
    try description.put(arena, "extensionLocation", try fileUri(arena, extension.path));
    try description.put(arena, "isBuiltin", .{ .bool = extension.is_builtin });
    try description.put(arena, "isUserBuiltin", .{ .bool = false });
    try description.put(arena, "isUnderDevelopment", .{ .bool = extension.is_under_development });
    try description.put(arena, "targetPlatform", .{ .string = "undefined" });
    try description.put(arena, "preRelease", .{ .bool = false });
    var events = std.json.Array.init(arena);
    for (extension.activation_events) |event| try events.append(.{ .string = try arena.dupe(u8, event) });
    try description.put(arena, "activationEvents", .{ .array = events });
    return .{ .object = description };
}

/// ExtensionHostManager.deltaExtensions: all extensions and the local host's
/// assigned extensions change together in the single-host terminal topology.
pub fn buildExtensionsDelta(arena: Allocator, version: u32, remove: []const []const u8, add: []const *const ExtensionDescription) !std.json.Value {
    return buildExtensionsDeltaWithPolicy(arena, version, remove, add, .{});
}

pub fn buildExtensionsDeltaWithPolicy(arena: Allocator, version: u32, remove: []const []const u8, add: []const *const ExtensionDescription, policy: ProposalPolicy) !std.json.Value {
    var to_remove = std.json.Array.init(arena);
    for (remove) |identifier| try to_remove.append(try extensionIdentifierJson(arena, identifier));
    var to_add = std.json.Array.init(arena);
    var my_to_add = std.json.Array.init(arena);
    var activation_events: std.json.ObjectMap = .empty;
    for (add) |extension| {
        const value = try extensionDescriptionJson(arena, extension, policy);
        try to_add.append(value);
        try my_to_add.append(value.object.get("identifier").?);
        try activation_events.put(arena, extension.identifier, value.object.get("activationEvents").?);
    }
    var delta: std.json.ObjectMap = .empty;
    try delta.put(arena, "versionId", .{ .integer = version });
    try delta.put(arena, "toRemove", .{ .array = to_remove });
    try delta.put(arena, "toAdd", .{ .array = to_add });
    try delta.put(arena, "addActivationEvents", .{ .object = activation_events });
    try delta.put(arena, "myToRemove", .{ .array = to_remove });
    try delta.put(arena, "myToAdd", .{ .array = my_to_add });
    return .{ .object = delta };
}

pub fn buildInitData(
    arena: Allocator,
    options: Options,
) !std.json.Value {
    var root: std.json.ObjectMap = .empty;
    try root.put(arena, "version", .{ .string = "1.147.0" });
    try root.put(arena, "quality", .{ .string = "stable" });
    try root.put(arena, "parentPid", .{ .integer = options.parent_pid });

    var environment: std.json.ObjectMap = .empty;
    try environment.put(arena, "isExtensionDevelopmentDebug", .{ .bool = false });
    try environment.put(arena, "appName", .{ .string = "zig-editor" });
    try environment.put(arena, "appHost", .{ .string = "node" });
    // Init-data URIs must be absolute: the host resolves storage/log paths to
    // file URIs and a relative directory becomes a path below `/`.
    try environment.put(arena, "appRoot", try fileUri(arena, try std.fs.path.resolve(arena, &.{options.app_root})));
    try environment.put(arena, "appLanguage", .{ .string = "en" });
    try environment.put(arena, "isExtensionTelemetryLoggingOnly", .{ .bool = false });
    try environment.put(arena, "appUriScheme", .{ .string = "zig-editor" });
    try environment.put(arena, "globalStorageHome", try fileUri(arena, try std.fs.path.resolve(arena, &.{ options.user_data_dir, "User", "globalStorage" })));
    try environment.put(arena, "workspaceStorageHome", try fileUri(arena, try std.fs.path.resolve(arena, &.{ options.user_data_dir, "User", "workspaceStorage" })));
    try environment.put(arena, "useHostProxy", .{ .bool = false });
    try environment.put(arena, "skipWorkspaceStorageLock", .{ .bool = true });
    try root.put(arena, "environment", .{ .object = environment });

    if (options.workspace_data) |data| {
        try root.put(arena, "workspace", data);
    } else if (options.workspace_path) |workspace| {
        var workspace_data: std.json.ObjectMap = .empty;
        try workspace_data.put(arena, "id", .{ .string = "workspace" });
        try workspace_data.put(arena, "name", .{ .string = try arena.dupe(u8, options.workspace_name) });
        try workspace_data.put(arena, "transient", .{ .bool = false });
        try workspace_data.put(arena, "configuration", .null);
        try workspace_data.put(arena, "isUntitled", .null);
        var folders = std.json.Array.init(arena);
        var folder: std.json.ObjectMap = .empty;
        try folder.put(arena, "uri", try fileUri(arena, workspace));
        try folder.put(arena, "name", .{ .string = try arena.dupe(u8, options.workspace_name) });
        try folder.put(arena, "index", .{ .integer = 0 });
        try folders.append(.{ .object = folder });
        try workspace_data.put(arena, "folders", .{ .array = folders });
        try root.put(arena, "workspace", .{ .object = workspace_data });
    } else {
        try root.put(arena, "workspace", .null);
    }

    var extensions: std.json.ObjectMap = .empty;
    try extensions.put(arena, "versionId", .{ .integer = 1 });
    var all_extensions: std.json.Array = .init(arena);
    var activation_map: std.json.ObjectMap = .empty;
    var my_extensions = std.json.Array.init(arena);

    for (options.extensions) |extension| {
        const description = try extensionDescriptionJson(arena, extension, options.proposal_policy);
        try all_extensions.append(description);
        try activation_map.put(arena, try arena.dupe(u8, extension.identifier), description.object.get("activationEvents").?);
        try my_extensions.append(description.object.get("identifier").?);
    }

    try extensions.put(arena, "allExtensions", .{ .array = all_extensions });
    try extensions.put(arena, "activationEvents", .{ .object = activation_map });
    try extensions.put(arena, "myExtensions", .{ .array = my_extensions });
    try root.put(arena, "extensions", .{ .object = extensions });

    var telemetry: std.json.ObjectMap = .empty;
    try telemetry.put(arena, "sessionId", .{ .string = try arena.dupe(u8, options.telemetry_info.session_id) });
    try telemetry.put(arena, "machineId", .{ .string = try arena.dupe(u8, options.telemetry_info.machine_id) });
    try telemetry.put(arena, "sqmId", .{ .string = try arena.dupe(u8, options.telemetry_info.sqm_id) });
    try telemetry.put(arena, "devDeviceId", .{ .string = try arena.dupe(u8, options.telemetry_info.dev_device_id) });
    try telemetry.put(arena, "firstSessionDate", .{ .string = try arena.dupe(u8, options.telemetry_info.first_session_date) });
    if (options.telemetry_info.msft_internal) |internal| try telemetry.put(arena, "msftInternal", .{ .bool = internal });
    try root.put(arena, "telemetryInfo", .{ .object = telemetry });
    try root.put(arena, "logLevel", .{ .integer = @backingInt(options.log_level) });
    try root.put(arena, "loggers", .{ .array = std.json.Array.init(arena) });
    try root.put(arena, "logsLocation", try fileUri(arena, try std.fs.path.resolve(arena, &.{ options.user_data_dir, "logs" })));
    try root.put(arena, "autoStart", .{ .bool = false });

    var remote: std.json.ObjectMap = .empty;
    try remote.put(arena, "isRemote", .{ .bool = false });
    try remote.put(arena, "connectionData", .null);
    try root.put(arena, "remote", .{ .object = remote });

    var console_forward: std.json.ObjectMap = .empty;
    try console_forward.put(arena, "includeStack", .{ .bool = false });
    try console_forward.put(arena, "logNative", .{ .bool = false });
    try root.put(arena, "consoleForward", .{ .object = console_forward });
    try root.put(arena, "uiKind", .{ .integer = 1 });
    return .{ .object = root };
}

fn appendActivation(allocator: std.mem.Allocator, seen: *std.StringHashMapUnmanaged(void), events: *std.ArrayList([]const u8), prefix: []const u8, value: []const u8) !void {
    if (value.len == 0) return;
    const owned = try std.mem.concat(allocator, u8, &.{ prefix, value });
    errdefer allocator.free(owned);
    const entry = try seen.getOrPut(allocator, owned);
    if (entry.found_existing) {
        allocator.free(owned);
        return;
    }
    errdefer _ = seen.remove(owned);
    try events.append(allocator, owned);
}

pub fn readExtensionDescription(allocator: Allocator, io: std.Io, extension_path: []const u8) !ExtensionDescription {
    const manifest_path = try std.fs.path.join(allocator, &.{ extension_path, "package.json" });
    defer allocator.free(manifest_path);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, manifest_path, allocator, .unlimited);
    defer allocator.free(text);
    const sanitized = try @import("../../../../platform/configuration/common/configurationModels.zig").stripJsoncCow(allocator, text);
    defer sanitized.deinit(allocator);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, sanitized.slice, .{ .allocate = .alloc_always });
    errdefer parsed.deinit();
    try @import("../../../../platform/extensionManagement/common/extensionNls.zig").localizeDefaultManifest(parsed.arena.allocator(), io, extension_path, &parsed.value);
    const value = parsed.value;

    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidManifest,
    };
    const publisher = if (object.get("publisher")) |v| if (v == .string) v.string else "" else "";
    const name = if (object.get("name")) |v| if (v == .string) v.string else "" else "";
    const identifier = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ publisher, name });

    errdefer allocator.free(identifier);
    var events: std.ArrayList([]const u8) = .empty;
    defer events.deinit(allocator);
    errdefer for (events.items) |event| allocator.free(event);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    if (object.get("activationEvents")) |explicit| {
        if (explicit == .array) for (explicit.array.items) |event| {
            if (event == .string) try appendActivation(allocator, &seen, &events, "", event.string);
        };
    }
    // Upstream `implicitActivationEvents.ts`: declarative-only extensions
    // without a `main` or `browser` entrypoint never receive implicit events.
    const has_entrypoint = object.contains("main") or object.contains("browser");
    if (has_entrypoint) if (object.get("contributes")) |points| {
        if (points == .object) {
            if (points.object.get("languages")) |languages| {
                if (languages == .array) for (languages.array.items) |language| {
                    if (language != .object or !language.object.contains("configuration")) continue;
                    const id = language.object.get("id") orelse continue;
                    if (id == .string) try appendActivation(allocator, &seen, &events, "onLanguage:", id.string);
                };
            }
            if (points.object.get("authentication")) |providers| {
                if (providers == .array) for (providers.array.items) |provider| {
                    if (provider != .object) continue;
                    const id = provider.object.get("id") orelse continue;
                    if (id == .string) try appendActivation(allocator, &seen, &events, "onAuthenticationRequest:", id.string);
                };
            }
            if (points.object.get("terminal")) |terminal| {
                if (terminal == .object) if (terminal.object.get("profiles")) |profiles| {
                    if (profiles == .array) for (profiles.array.items) |profile| {
                        if (profile != .object) continue;
                        const id = profile.object.get("id") orelse continue;
                        if (id == .string) try appendActivation(allocator, &seen, &events, "onTerminalProfile:", id.string);
                    };
                };
            }
            if (points.object.get("commands")) |commands| {
                if (commands == .array) for (commands.array.items) |command| {
                    if (command != .object) continue;
                    const id = command.object.get("command") orelse continue;
                    if (id == .string) try appendActivation(allocator, &seen, &events, "onCommand:", id.string);
                };
            }
            if (points.object.get("views")) |views| {
                if (views == .object) {
                    var iter = views.object.iterator();
                    while (iter.next()) |entry| {
                        if (entry.value_ptr.* != .array) continue;
                        for (entry.value_ptr.array.items) |view| {
                            if (view != .object) continue;
                            const id = view.object.get("id") orelse continue;
                            if (id == .string) try appendActivation(allocator, &seen, &events, "onView:", id.string);
                        }
                    }
                }
            }
            if (points.object.get("taskDefinitions")) |defs| {
                if (defs == .array) for (defs.array.items) |def| {
                    if (def != .object) continue;
                    const task_type = def.object.get("type") orelse continue;
                    if (task_type == .string) try appendActivation(allocator, &seen, &events, "onTaskType:", task_type.string);
                };
            }
        }
    };
    const path_copy = try allocator.dupe(u8, extension_path);
    errdefer allocator.free(path_copy);
    return .{
        .path = path_copy,
        .parsed = parsed,
        .manifest = value,
        .identifier = identifier,
        .activation_events = try events.toOwnedSlice(allocator),
    };
}

test "activation events include implicit commands without eager activation" {
    const allocator = std.testing.allocator;
    var description = try readExtensionDescription(allocator, std.testing.io, "vscode/extensions/emmet");
    defer description.deinit(allocator);
    var language = false;
    var command = false;
    for (description.activation_events) |event| {
        try std.testing.expect(!std.mem.eql(u8, event, "*"));
        if (std.mem.eql(u8, event, "onLanguage")) language = true;
        if (std.mem.eql(u8, event, "onCommand:editor.emmet.action.wrapWithAbbreviation")) command = true;
    }
    try std.testing.expect(language and command);
}

test "activation events include implicit terminal profiles" {
    const a = std.testing.allocator;
    var description = try readExtensionDescription(a, std.testing.io, "host/test-fixtures/terminal-api");
    defer description.deinit(a);
    for (description.activation_events) |event| {
        if (std.mem.eql(u8, event, "onTerminalProfile:fixture.profile")) return;
    }
    return error.MissingTerminalProfileActivation;
}
