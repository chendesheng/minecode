// Workbench-side pty host client. Ports the contract of
// `src/vs/platform/terminal/node/ptyHostService.ts` and the managed starter in
// `nodePtyHostStarter.ts`: the service starts the host process, owns the IPC
// endpoint, creates/attaches child processes and forwards data/lifecycle
// events. As in LocalTerminalBackend, each process id selects one receiver.
// The terminal transport also reads other process events while waiting for a
// spawn response. Queue notification keeps the caller free of reentrant exits.
//
// Windows named pipes can signal with no frame queued. The transport owns
// a window deadline and peeks before reading. POSIX connects the socket to
// the native descriptor loop. Both registrations end with the client or loop.
const std = @import("std");
const builtin = @import("builtin");
const pty = @import("pty.zig");
const ipc = @import("../../../base/parts/ipc/node/ipc.net.zig");
const protocol = @import("../common/ptyHostProtocol.zig");
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const window_dispatch = @import("../../../base/common/windowDispatch.zig");
const Task = window_dispatch.Task;
const Io = std.Io;
const time_compat = @import("../../../base/common/timeCompat.zig");

const shutdown_timeout_ms: u32 = 200;

extern "c" fn minecode_process_exit_fd(pid: std.posix.pid_t) c_int;
extern "c" fn minecode_process_has_exited(pid: std.posix.pid_t) c_int;
extern "kernel32" fn WaitForSingleObject(std.os.windows.HANDLE, u32) callconv(.winapi) u32;

const ChildExitMonitor = struct {
    fd: ?std.posix.fd_t = null,

    fn arm(child: *const std.process.Child) ChildExitMonitor {
        if (comptime builtin.os.tag == .windows) return .{};
        const pid = child.id orelse return .{};
        switch (builtin.os.tag) {
            .macos, .freebsd, .netbsd, .openbsd, .dragonfly => {
                const fd = minecode_process_exit_fd(pid);
                if (fd >= 0) return .{ .fd = fd };
            },
            .linux => {
                const fd = std.os.linux.pidfd_open(pid, 0);
                switch (std.os.linux.errno(fd)) {
                    .SUCCESS => return .{ .fd = @intCast(fd) },
                    else => {},
                }
            },
            else => {},
        }
        return .{};
    }

    fn deinit(self: *ChildExitMonitor) void {
        if (comptime builtin.os.tag == .windows) return;
        if (self.fd) |fd| {
            _ = std.c.close(fd);
            self.fd = null;
        }
    }

    /// Waits for `child` to exit via OS process-exit notification up to
    /// `timeout_ms`. Returns true once the child has exited (still waitable).
    fn wait(self: *const ChildExitMonitor, io: Io, child: *const std.process.Child, timeout_ms: u32) bool {
        const id = child.id orelse return true;
        if (comptime builtin.os.tag == .windows) {
            return WaitForSingleObject(id, timeout_ms) == 0;
        }
        if (self.fd) |fd| {
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            return (std.posix.poll(&fds, @intCast(timeout_ms)) catch return false) > 0;
        }
        // Fallback when neither kqueue EVFILT_PROC nor Linux pidfd_open is
        // available: poll waitid(WNOWAIT | WNOHANG) up to the bounded timeout.
        const deadline = time_compat.milliTimestamp(io) + timeout_ms;
        while (true) {
            if (minecode_process_has_exited(id) != 0) return true;
            if (time_compat.milliTimestamp(io) >= deadline) return false;
            io.sleep(.fromMilliseconds(1), .awake) catch return false;
        }
    }
};

pub const Readiness = struct {
    loop: ui.FdWatcher,
    window: *window_dispatch.Queue,
    failure: *?anyerror,
};

pub const PtyHostService = struct {
    readiness: ?Readiness = null,
    registration: ?ui.host_loop.FdRegistration = null,
    pipe_timer: Task = .{},
    allocator: Allocator,
    io: Io,
    endpoint: ?[]u8 = null,
    child: ?std.process.Child = null,
    connection: ?ipc.Connection = null,
    processes: std.AutoHashMapUnmanaged(u32, *Process) = .empty,
    next_request: i64 = 1,
    closed: bool = false,
    exit_monitor: ?ChildExitMonitor = null,
    shutdown_started_ms: ?i64 = null,

    /// Creates a lazy host client matching upstream `PtyHostService._ensurePtyHost`:
    /// the pty host child process is not spawned until a terminal process is
    /// actually created.
    pub fn initLazy(allocator: Allocator, io: Io) !*PtyHostService {
        const self = try allocator.create(PtyHostService);
        self.* = .{
            .allocator = allocator,
            .io = io,
        };
        return self;
    }

    pub fn isStarted(self: *const PtyHostService) bool {
        return self.connection != null;
    }

    /// Ensures the pty host process is started and connected. Idempotent.
    pub fn ensureStarted(self: *PtyHostService) !void {
        if (self.connection != null) return;
        if (self.closed) return error.PtyHostClosed;
        const executable = try std.process.executablePathAlloc(self.io, self.allocator);
        defer self.allocator.free(executable);
        try self.startChildWithExecutable(executable);
    }

    pub fn start(allocator: Allocator, io: Io) !*PtyHostService {
        const executable = try std.process.executablePathAlloc(io, allocator);
        defer allocator.free(executable);
        return startWithExecutable(allocator, io, executable);
    }

    /// Starts the host from an explicit binary. Tests use this to point at the
    /// built application instead of the test runner executable.
    pub fn startWithExecutable(allocator: Allocator, io: Io, executable: []const u8) !*PtyHostService {
        const self = try initLazy(allocator, io);
        errdefer self.deinit();
        try self.startChildWithExecutable(executable);
        return self;
    }

    fn startChildWithExecutable(self: *PtyHostService, executable: []const u8) !void {
        const endpoint = try randomEndpoint(self.allocator, self.io);
        errdefer self.allocator.free(endpoint);
        var child = try std.process.spawn(self.io, .{
            .argv = &.{ executable, "--minecode-pty-host", endpoint },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer child.kill(self.io);
        var connection: ipc.Connection = undefined;
        var attempts: usize = 0;
        while (attempts < 500) : (attempts += 1) {
            connection = ipc.Connection.connect(self.allocator, self.io, endpoint) catch {
                self.io.sleep(.fromMilliseconds(if (attempts < 25) 2 else 10), .awake) catch {};
                continue;
            };
            break;
        } else return error.PtyHostConnectFailed;
        self.endpoint = endpoint;
        self.child = child;
        self.connection = connection;
        if (self.readiness) |target| self.arm(target) catch |err| {
            target.failure.* = err;
        };
    }

    /// Connects to an existing host endpoint. Used by tests and, later, the
    /// window-reload handoff that keeps the host process alive.
    pub fn connect(allocator: Allocator, io: Io, endpoint: []const u8) !*PtyHostService {
        const connection = try ipc.Connection.connect(allocator, io, endpoint);
        errdefer {
            var owned = connection;
            owned.close(io);
        }
        const self = try allocator.create(PtyHostService);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .endpoint = try allocator.dupe(u8, endpoint),
            .connection = connection,
        };
        return self;
    }

    /// Sends shutdown to the pty host and closes its control socket without
    /// waiting for the child process to exit. Pair with `deinit()` to reap it.
    pub fn beginShutdown(self: *PtyHostService) void {
        self.detachReadiness();
        if (self.exit_monitor == null) {
            if (self.child) |*child| self.exit_monitor = ChildExitMonitor.arm(child);
        }
        if (self.connection) |*connection| {
            if (!self.closed) {
                var arena = std.heap.ArenaAllocator.init(self.allocator);
                defer arena.deinit();
                var object: std.json.ObjectMap = .empty;
                object.put(arena.allocator(), "type", .{ .string = "shutdown" }) catch {};
                protocol.writeValue(arena.allocator(), self.io, connection.*, .{ .object = object }) catch {};
                self.closed = true;
            }
            connection.close(self.io);
            self.connection = null;
        } else {
            self.closed = true;
        }
        if (self.shutdown_started_ms == null) {
            self.shutdown_started_ms = time_compat.milliTimestamp(self.io);
        }
    }

    pub fn deinit(self: *PtyHostService) void {
        self.beginShutdown();
        if (self.child) |*child| {
            const elapsed = @max(0, time_compat.milliTimestamp(self.io) - (self.shutdown_started_ms orelse 0));
            const remaining_ms: u32 = if (elapsed >= shutdown_timeout_ms) 0 else @intCast(shutdown_timeout_ms - elapsed);
            // Wait for OS process-exit notification up to the remaining bounded
            // timeout so clean shutdown returns immediately without a fixed
            // sleep, while a hung host is still forcibly terminated.
            const exited = if (self.exit_monitor) |*monitor|
                monitor.wait(self.io, child, remaining_ms)
            else
                false;
            if (exited) {
                _ = child.wait(self.io) catch child.kill(self.io);
            } else {
                child.kill(self.io);
            }
        }
        if (self.exit_monitor) |*monitor| monitor.deinit();
        self.exit_monitor = null;
        var it = self.processes.valueIterator();
        while (it.next()) |process| process.*.destroy(self.allocator);
        self.processes.deinit(self.allocator);
        if (self.endpoint) |endpoint| self.allocator.free(endpoint);
        self.allocator.destroy(self);
    }

    pub fn attachReadiness(self: *PtyHostService, target: Readiness) !void {
        self.detachReadiness();
        self.readiness = target;
        errdefer self.detachReadiness();
        if (self.connection != null) try self.arm(target);
    }

    fn arm(self: *PtyHostService, target: Readiness) !void {
        if (comptime builtin.os.tag == .windows) {
            self.pipe_timer = .{ .queue = target.window, .context = self, .run = onPipeDeadline };
            self.pipe_timer.post();
        } else {
            self.registration = try target.loop.registerFd(self.fd().?, std.posix.POLL.IN, self, onReadable);
        }
    }

    pub fn detachReadiness(self: *PtyHostService) void {
        const target = self.readiness orelse return;
        if (self.registration) |token| target.loop.unregisterFd(token);
        self.registration = null;
        self.pipe_timer.cancel();
        self.pipe_timer = .{};
        self.readiness = null;
    }

    fn onReadable(context: *anyopaque, _: i16) void {
        const self: *PtyHostService = @ptrCast(@alignCast(context));
        const target = self.readiness orelse return;
        const open = self.poll() catch |err| {
            target.failure.* = err;
            return;
        };
        if (!open) target.failure.* = error.PtyHostClosed;
    }

    /// Give queued input a turn between frames. Only idle pipes wait 16 ms.
    fn onPipeDeadline(context: *anyopaque, now: i64, _: bool) bool {
        const self: *PtyHostService = @ptrCast(@alignCast(context));
        const target = self.readiness orelse return false;
        const result = self.readFrame() catch |err| {
            target.failure.* = err;
            return false;
        };
        switch (result) {
            .closed => target.failure.* = error.PtyHostClosed,
            .idle => self.pipe_timer.schedule(now +| 16),
            .frame => self.pipe_timer.schedule(now),
        }
        return false;
    }

    pub fn poll(self: *PtyHostService) !bool {
        return try self.readFrame() != .closed;
    }

    const FrameResult = enum { closed, idle, frame };

    fn readFrame(self: *PtyHostService) !FrameResult {
        if (self.closed) return .closed;
        const connection = self.connection orelse return .idle;
        if (comptime builtin.os.tag == .windows) {
            // A closed peer fails the peek immediately, which keeps the
            // previous "host died, stop the window" behavior.
            const pending = connection.pendingBytes() catch {
                self.closed = true;
                return .closed;
            };
            if (pending == 0) return .idle;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const message = (try protocol.readValue(arena.allocator(), self.io, connection)) orelse {
            self.closed = true;
            return .closed;
        };
        self.dispatch(message);
        return .frame;
    }

    pub fn processCount(self: *const PtyHostService) usize {
        return self.processes.count();
    }

    pub fn request(self: *PtyHostService, kind: []const u8, id: u32) void {
        self.writeControl(kind, id, null, null, null, null);
    }

    pub fn requestSize(self: *PtyHostService, id: u32, cols: u16, rows: u16) void {
        self.requestSizeWithPixels(id, cols, rows, 0, 0);
    }

    pub fn requestSizeWithPixels(self: *PtyHostService, id: u32, cols: u16, rows: u16, xpixel: u16, ypixel: u16) void {
        self.writeControl("resize", id, cols, rows, xpixel, ypixel);
    }

    fn writeControl(self: *PtyHostService, kind: []const u8, id: u32, cols: ?u16, rows: ?u16, xpixel: ?u16, ypixel: ?u16) void {
        if (self.closed) return;
        const connection = self.connection orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var object: std.json.ObjectMap = .empty;
        object.put(a, "type", .{ .string = kind }) catch return;
        object.put(a, "id", .{ .integer = id }) catch return;
        if (cols) |value| object.put(a, "cols", .{ .integer = value }) catch return;
        if (rows) |value| object.put(a, "rows", .{ .integer = value }) catch return;
        if (xpixel) |value| object.put(a, "xpixel", .{ .integer = value }) catch return;
        if (ypixel) |value| object.put(a, "ypixel", .{ .integer = value }) catch return;
        protocol.writeValue(self.allocator, self.io, connection, .{ .object = object }) catch {};
    }

    pub fn spawn(self: *PtyHostService, options: SpawnOptions) !*Process {
        try self.ensureStarted();
        const connection = self.connection orelse return error.PtyHostClosed;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var process_object: std.json.ObjectMap = .empty;
        try process_object.put(a, "shell", .{ .string = options.shell });
        var args: std.json.Array = .init(a);
        for (options.args) |arg| try args.append(.{ .string = arg });
        try process_object.put(a, "args", .{ .array = args });
        if (options.raw_args) |raw| try process_object.put(a, "rawArgs", .{ .string = raw });
        if (options.cwd) |cwd| try process_object.put(a, "cwd", .{ .string = cwd });
        var env: std.json.Array = .init(a);
        for (options.env) |entry| {
            var item: std.json.ObjectMap = .empty;
            try item.put(a, "key", .{ .string = entry.key });
            if (entry.value) |value| try item.put(a, "value", .{ .string = value });
            try env.append(.{ .object = item });
        }
        try process_object.put(a, "env", .{ .array = env });
        try process_object.put(a, "inheritEnv", .{ .bool = options.inherit_env });
        try process_object.put(a, "cols", .{ .integer = options.cols });
        try process_object.put(a, "rows", .{ .integer = options.rows });
        try process_object.put(a, "xpixel", .{ .integer = options.xpixel });
        try process_object.put(a, "ypixel", .{ .integer = options.ypixel });
        var message: std.json.ObjectMap = .empty;
        const request_id = self.next_request;
        self.next_request += 1;
        try message.put(a, "type", .{ .string = "create" });
        try message.put(a, "requestId", .{ .integer = request_id });
        try message.put(a, "process", .{ .object = process_object });
        try protocol.writeValue(self.allocator, self.io, connection, .{ .object = message });
        const response = try self.waitResponse(request_id, a);
        if (jsonString(response, "error")) |error_text| {
            _ = error_text;
            return error.PtyHostSpawnFailed;
        }
        const id: u32 = @intCast(jsonInt(response, "id") orelse return error.PtyHostSpawnFailed);
        const pid: ?u32 = if (jsonInt(response, "pid")) |value| @intCast(value) else null;
        const process = try self.allocator.create(Process);
        process.* = .{ .host = self, .id = id, .pid = pid };
        try self.processes.put(self.allocator, id, process);
        return process;
    }

    fn waitResponse(self: *PtyHostService, request_id: i64, result_arena: Allocator) !std.json.Value {
        const connection = self.connection orelse return error.PtyHostClosed;
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const message = (try protocol.readValue(arena.allocator(), self.io, connection)) orelse return error.PtyHostClosed;
            if (jsonString(message, "type")) |kind| {
                if (std.mem.eql(u8, kind, "response") and (jsonInt(message, "requestId") orelse -1) == request_id) {
                    return try cloneValue(result_arena, message);
                }
            }
            self.dispatch(message);
        }
    }

    fn dispatch(self: *PtyHostService, message: std.json.Value) void {
        const kind = jsonString(message, "type") orelse return;
        const id = jsonInt(message, "id") orelse return;
        const key = std.math.cast(u32, id) orelse return;
        const process = self.processes.get(key) orelse return;
        if (process.disposed) return;
        if (std.mem.eql(u8, kind, "data")) {
            const text = jsonString(message, "data") orelse return;
            const bytes = protocol.decodeBytes(self.allocator, text) catch return;
            defer self.allocator.free(bytes);
            process.data.appendSlice(self.allocator, bytes) catch return;
        } else if (std.mem.eql(u8, kind, "exit")) {
            process.exit = .{
                .code = if (jsonInt(message, "code")) |code| @intCast(code) else null,
                .signal = if (jsonInt(message, "signal")) |signal| @intCast(signal) else null,
            };
        } else return;
        if (process.ready) |task| task.post();
    }

    pub fn fd(self: *const PtyHostService) ?i32 {
        if (comptime builtin.os.tag == .windows) return null;
        const connection = self.connection orelse return null;
        return @intCast(connection.stream.socket.handle);
    }

    pub const SpawnOptions = struct {
        shell: []const u8,
        args: []const []const u8 = &.{},
        raw_args: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        env: []const pty.EnvVar = &.{},
        inherit_env: bool = true,
        cols: u16 = 80,
        rows: u16 = 24,
        xpixel: u16 = 0,
        ypixel: u16 = 0,
    };
};

pub const Process = struct {
    host: *PtyHostService,
    id: u32,
    pid: ?u32,
    data: std.ArrayList(u8) = .empty,
    exit: ?pty.Exit = null,
    disposed: bool = false,
    ready: ?*Task = null,

    pub fn attachReady(self: *Process, task: *Task) void {
        if (self.disposed) return;
        self.detachReady();
        self.ready = task;
        if (self.data.items.len != 0 or self.exit != null) task.post();
    }

    pub fn detachReady(self: *Process) void {
        if (self.ready) |task| task.cancel();
        self.ready = null;
    }

    pub fn deinit(self: *Process) void {
        self.detachReady();
        if (!self.disposed) {
            self.disposed = true;
            self.host.request("dispose", self.id);
        }
        // The service retains buffer ownership. Late frames for this id
        // no longer have a consumer.
    }

    pub fn destroy(self: *Process, allocator: Allocator) void {
        self.data.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn write(self: *Process, bytes: []const u8) !void {
        if (self.disposed or bytes.len == 0) return;
        const connection = self.host.connection orelse return;
        var arena = std.heap.ArenaAllocator.init(self.host.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var object: std.json.ObjectMap = .empty;
        try object.put(a, "type", .{ .string = "write" });
        try object.put(a, "id", .{ .integer = self.id });
        const encoded = try protocol.encodeBytes(a, bytes);
        try object.put(a, "data", .{ .string = encoded });
        try protocol.writeValue(self.host.allocator, self.host.io, connection, .{ .object = object });
    }

    pub fn resize(self: *Process, cols: u16, rows: u16) !void {
        self.host.requestSize(self.id, cols, rows);
    }

    pub fn resizeWithPixels(self: *Process, cols: u16, rows: u16, xpixel: u16, ypixel: u16) !void {
        self.host.requestSizeWithPixels(self.id, cols, rows, xpixel, ypixel);
    }

    pub fn kill(self: *Process) void {
        self.host.request("kill", self.id);
    }

    pub fn isRunning(self: *const Process) bool {
        return self.exit == null and !self.disposed;
    }

    pub fn takeData(self: *Process) []const u8 {
        return self.data.items;
    }

    pub fn clearData(self: *Process) void {
        self.data.clearRetainingCapacity();
    }

    pub fn takeExit(self: *Process) ?pty.Exit {
        return self.exit;
    }
};

fn randomEndpoint(allocator: Allocator, io: Io) ![]u8 {
    var random: [10]u8 = undefined;
    try io.randomSecure(&random);
    const hex = std.fmt.bytesToHex(random, .lower);
    if (builtin.os.tag == .windows) return std.fmt.allocPrint(allocator, "\\\\.\\pipe\\minecode-pty-{s}", .{&hex});
    return std.fmt.allocPrint(allocator, "/tmp/minecode-pty-{s}.sock", .{&hex});
}

fn jsonString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = objectField(value, key) orelse return null;
    return if (field == .string) field.string else null;
}

fn jsonInt(value: std.json.Value, key: []const u8) ?i64 {
    const field = objectField(value, key) orelse return null;
    return if (field == .integer) field.integer else null;
}

fn cloneValue(allocator: Allocator, value: std.json.Value) !std.json.Value {
    const raw = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(raw);
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{});
}

fn objectField(value: std.json.Value, key: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(key);
}

test "PtyHostService: lazy init avoids spawning a host until needed" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const service = try PtyHostService.initLazy(allocator, io);
    defer service.deinit();
    try std.testing.expect(!service.isStarted());
    try std.testing.expect(service.fd() == null);
    try std.testing.expectEqual(@as(usize, 0), service.processCount());
    try std.testing.expect(try service.poll());
}

test "ChildExitMonitor: wakes on process exit instead of waiting full timeout" {
    const io = std.testing.io;
    const argv: []const []const u8 = if (comptime builtin.os.tag == .windows)
        &.{ "cmd.exe", "/c", "exit", "0" }
    else
        &.{ "/bin/sh", "-c", "exit 0" };
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    errdefer child.kill(io);
    var monitor = ChildExitMonitor.arm(&child);
    defer monitor.deinit();
    const start_ms = time_compat.milliTimestamp(io);
    try std.testing.expect(monitor.wait(io, &child, 2_000));
    const elapsed_ms = time_compat.milliTimestamp(io) - start_ms;
    _ = try child.wait(io);
    // An event-driven wait completes well before the 2s timeout bound.
    try std.testing.expect(elapsed_ms < 1_000);
}

test "PtyHostService: idle pipe deadline polls after 16ms and cancels on detach" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const service = try PtyHostService.initLazy(allocator, io);
    defer service.deinit();
    var queue: window_dispatch.Queue = .{ .io = io };
    var loop = try ui.HostLoop.init(allocator, null);
    defer loop.deinit();
    var failure: ?anyerror = null;
    try service.attachReadiness(.{ .loop = loop.fdWatcher(), .window = &queue, .failure = &failure });
    // The Windows readiness path owns this deadline; install it directly so the
    // idle scheduling contract is also covered on platforms with fd polling.
    service.pipe_timer = .{ .queue = &queue, .context = service, .run = PtyHostService.onPipeDeadline };
    try std.testing.expect(!PtyHostService.onPipeDeadline(service, 1000, false));
    try std.testing.expectEqual(@as(i32, 16), queue.nextTimeout(1000, 1000));
    _ = queue.dispatch(1016);
    try std.testing.expectEqual(@as(i32, 16), queue.nextTimeout(1016, 1000));
    service.detachReadiness();
    try std.testing.expectEqual(@as(i32, 1000), queue.nextTimeout(1016, 1000));
    try std.testing.expect(service.pipe_timer.queue == null);
}
