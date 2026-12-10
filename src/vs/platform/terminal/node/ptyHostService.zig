// Workbench-side pty host client. Ports the contract of
// `src/vs/platform/terminal/node/ptyHostService.ts` and the managed starter in
// `nodePtyHostStarter.ts`: the service starts the host process, owns the IPC
// endpoint, creates/attaches child processes and forwards data/lifecycle
// events. The workbench terminal instance no longer owns a native pty.
//
// Windows adaptation: a connected named-pipe handle is not a readable
// `WaitForMultipleObjects` target (the client handle is reported signaled even
// with no frame queued). The window loop therefore drives `poll` from its read
// deadline and `poll` peeks with `PeekNamedPipe` before reading; see
// `TerminalHostLoop.wait`.
const std = @import("std");
const builtin = @import("builtin");
const pty = @import("pty.zig");
const ipc = @import("../../../base/parts/ipc/node/ipc.net.zig");
const protocol = @import("../common/ptyHostProtocol.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const PtyHostService = struct {
    allocator: Allocator,
    io: Io,
    endpoint: []u8,
    child: ?std.process.Child = null,
    connection: ipc.Connection,
    processes: std.AutoHashMapUnmanaged(u32, *Process) = .empty,
    next_request: i64 = 1,
    closed: bool = false,

    pub fn start(allocator: Allocator, io: Io) !*PtyHostService {
        const executable = try std.process.executablePathAlloc(io, allocator);
        defer allocator.free(executable);
        return startWithExecutable(allocator, io, executable);
    }

    /// Starts the host from an explicit binary. Tests use this to point at the
    /// built application instead of the test runner executable.
    pub fn startWithExecutable(allocator: Allocator, io: Io, executable: []const u8) !*PtyHostService {
        const endpoint = try randomEndpoint(allocator, io);
        errdefer allocator.free(endpoint);
        var child = try std.process.spawn(io, .{
            .argv = &.{ executable, "--minecode-pty-host", endpoint },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer child.kill(io);
        var connection: ipc.Connection = undefined;
        var attempts: usize = 0;
        while (attempts < 500) : (attempts += 1) {
            connection = ipc.Connection.connect(allocator, io, endpoint) catch {
                io.sleep(.fromMilliseconds(10), .awake) catch {};
                continue;
            };
            break;
        } else return error.PtyHostConnectFailed;
        const self = try allocator.create(PtyHostService);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .endpoint = endpoint,
            .child = child,
            .connection = connection,
        };
        return self;
    }

    /// Connects to an existing host endpoint. Used by tests and, later, the
    /// window-reload handoff that keeps the host process alive.
    pub fn connect(allocator: Allocator, io: Io, endpoint: []const u8) !*PtyHostService {
        const connection = try ipc.Connection.connect(allocator, io, endpoint);
        const self = try allocator.create(PtyHostService);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .endpoint = try allocator.dupe(u8, endpoint),
            .connection = connection,
        };
        return self;
    }

    pub fn deinit(self: *PtyHostService) void {
        if (!self.closed) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            var object: std.json.ObjectMap = .empty;
            object.put(arena.allocator(), "type", .{ .string = "shutdown" }) catch {};
            protocol.writeValue(arena.allocator(), self.io, self.connection, .{ .object = object }) catch {};
            self.closed = true;
        }
        self.connection.close(self.io);
        if (self.child) |*child| {
            // Let the host consume the shutdown frame and reap its children
            // before the starter forcibly tears it down.
            self.io.sleep(.fromMilliseconds(50), .awake) catch {};
            child.kill(self.io);
        }
        var it = self.processes.valueIterator();
        while (it.next()) |process| process.*.destroy(self.allocator);
        self.processes.deinit(self.allocator);
        self.allocator.free(self.endpoint);
        self.allocator.destroy(self);
    }

    /// Reads and dispatches one host frame. The terminal read loop calls this
    /// from its deadline and after worker wakeups; on Windows it first peeks so
    /// an idle host never blocks the window thread in `readValue`.
    pub fn poll(self: *PtyHostService) !bool {
        if (self.closed) return false;
        if (comptime builtin.os.tag == .windows) {
            // A closed peer fails the peek immediately, which keeps the
            // previous "host died, stop the window" behavior.
            const pending = self.connection.pendingBytes() catch {
                self.closed = true;
                return false;
            };
            if (pending == 0) return true;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const message = (try protocol.readValue(arena.allocator(), self.io, self.connection)) orelse {
            self.closed = true;
            return false;
        };
        self.dispatch(message);
        return true;
    }

    /// Live child processes owned by the host. The window loop keeps a short
    /// polling deadline while this is nonzero so terminal output stays timely.
    pub fn processCount(self: *const PtyHostService) usize {
        return self.processes.count();
    }

    pub fn request(self: *PtyHostService, kind: []const u8, id: u32) void {
        self.writeControl(kind, id, null, null);
    }

    pub fn requestSize(self: *PtyHostService, id: u32, cols: u16, rows: u16) void {
        self.writeControl("resize", id, cols, rows);
    }

    fn writeControl(self: *PtyHostService, kind: []const u8, id: u32, cols: ?u16, rows: ?u16) void {
        if (self.closed) return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var object: std.json.ObjectMap = .empty;
        object.put(a, "type", .{ .string = kind }) catch return;
        object.put(a, "id", .{ .integer = id }) catch return;
        if (cols) |value| object.put(a, "cols", .{ .integer = value }) catch return;
        if (rows) |value| object.put(a, "rows", .{ .integer = value }) catch return;
        protocol.writeValue(self.allocator, self.io, self.connection, .{ .object = object }) catch {};
    }

    pub fn spawn(self: *PtyHostService, options: SpawnOptions) !*Process {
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
        var message: std.json.ObjectMap = .empty;
        const request_id = self.next_request;
        self.next_request += 1;
        try message.put(a, "type", .{ .string = "create" });
        try message.put(a, "requestId", .{ .integer = request_id });
        try message.put(a, "process", .{ .object = process_object });
        try protocol.writeValue(self.allocator, self.io, self.connection, .{ .object = message });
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
        while (true) {
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const message = (try protocol.readValue(arena.allocator(), self.io, self.connection)) orelse return error.PtyHostClosed;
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
        }
    }

    pub fn fd(self: *const PtyHostService) ?i32 {
        if (comptime builtin.os.tag == .windows) return null;
        return @intCast(self.connection.stream.socket.handle);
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
    };
};

pub const Process = struct {
    host: *PtyHostService,
    id: u32,
    pid: ?u32,
    data: std.ArrayList(u8) = .empty,
    exit: ?pty.Exit = null,
    disposed: bool = false,

    pub fn deinit(self: *Process) void {
        if (!self.disposed) {
            self.disposed = true;
            self.host.request("dispose", self.id);
        }
        // Buffer ownership stays with the host service so queued events can
        // still be dispatched until the service itself is torn down.
    }

    pub fn destroy(self: *Process, allocator: Allocator) void {
        self.data.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn write(self: *Process, bytes: []const u8) !void {
        if (self.disposed or bytes.len == 0) return;
        var arena = std.heap.ArenaAllocator.init(self.host.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var object: std.json.ObjectMap = .empty;
        try object.put(a, "type", .{ .string = "write" });
        try object.put(a, "id", .{ .integer = self.id });
        const encoded = try protocol.encodeBytes(a, bytes);
        try object.put(a, "data", .{ .string = encoded });
        try protocol.writeValue(self.host.allocator, self.host.io, self.host.connection, .{ .object = object });
    }

    pub fn resize(self: *Process, cols: u16, rows: u16) !void {
        self.host.requestSize(self.id, cols, rows);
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
