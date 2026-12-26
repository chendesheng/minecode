// Native pty host process. This is the process boundary of
// `src/vs/platform/terminal/node/ptyHostMain.ts` + `ptyService.ts`: the host
// owns ConPTY/forkpty children and forwards bytes, exits, resize and lifecycle
// requests over the starter-provided IPC endpoint. The workbench never owns a
// pty file descriptor directly.
const std = @import("std");
const builtin = @import("builtin");
const pty = @import("pty.zig");
const ipc = @import("../../../base/parts/ipc/node/ipc.net.zig");
const protocol = @import("../common/ptyHostProtocol.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Entry point for `--minecode-pty-host <endpoint>`.
pub fn run(allocator: Allocator, io: Io, endpoint: []const u8) !u8 {
    var server = ipc.Server.listenAt(allocator, io, endpoint) catch return 1;
    defer server.deinit(io);
    var connection = server.accept(io, 30_000) catch return 1;
    defer connection.close(io);
    var host = Host.init(allocator, io, connection);
    defer host.deinit();
    host.serve() catch |err| switch (err) {
        error.EndOfStream, error.TruncatedFrame => return 0,
        else => return 1,
    };
    return 0;
}

const Host = struct {
    allocator: Allocator,
    io: Io,
    connection: ipc.Connection,
    processes: std.AutoHashMapUnmanaged(u32, *HostProcess) = .empty,
    next_id: u32 = 1,
    send_mutex: Io.Mutex = .init,

    fn init(allocator: Allocator, io: Io, connection: ipc.Connection) Host {
        return .{ .allocator = allocator, .io = io, .connection = connection };
    }

    fn deinit(self: *Host) void {
        var it = self.processes.valueIterator();
        while (it.next()) |process| self.destroyProcess(process.*);
        self.processes.deinit(self.allocator);
    }

    fn serve(self: *Host) !void {
        while (true) {
            var frame_arena = std.heap.ArenaAllocator.init(self.allocator);
            defer frame_arena.deinit();
            const message = (try protocol.readValue(frame_arena.allocator(), self.io, self.connection)) orelse return error.EndOfStream;
            try self.dispatch(message);
        }
    }

    fn dispatch(self: *Host, message: std.json.Value) !void {
        const type_name = jsonString(message, "type") orelse return;
        if (std.mem.eql(u8, type_name, "create")) {
            try self.create(message);
        } else if (std.mem.eql(u8, type_name, "write")) {
            const process = self.processById(jsonInt(message, "id")) orelse return;
            const text = jsonString(message, "data") orelse return;
            var arena = std.heap.ArenaAllocator.init(self.allocator);
            defer arena.deinit();
            const bytes = protocol.decodeBytes(arena.allocator(), text) catch return;
            process.mutex.lockUncancelable(self.io);
            defer process.mutex.unlock(self.io);
            process.process.write(bytes) catch {};
        } else if (std.mem.eql(u8, type_name, "resize")) {
            const process = self.processById(jsonInt(message, "id")) orelse return;
            const cols: u16 = @intCast(@max(jsonInt(message, "cols") orelse 80, 1));
            const rows: u16 = @intCast(@max(jsonInt(message, "rows") orelse 24, 1));
            const xpixel: u16 = @intCast(@max(jsonInt(message, "xpixel") orelse 0, 0));
            const ypixel: u16 = @intCast(@max(jsonInt(message, "ypixel") orelse 0, 0));
            process.mutex.lockUncancelable(self.io);
            defer process.mutex.unlock(self.io);
            process.process.resizeWithPixels(cols, rows, xpixel, ypixel) catch {};
        } else if (std.mem.eql(u8, type_name, "kill")) {
            if (self.processById(jsonInt(message, "id"))) |process| {
                if (comptime builtin.os.tag != .windows) process.process.signal(std.posix.SIG.KILL);
            }
        } else if (std.mem.eql(u8, type_name, "dispose")) {
            if (jsonInt(message, "id")) |id| self.removeProcess(id);
        } else if (std.mem.eql(u8, type_name, "shutdown")) {
            return error.EndOfStream;
        }
    }

    fn create(self: *Host, message: std.json.Value) !void {
        const spec = objectField(message, "process") orelse return;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const executable = jsonString(spec, "shell") orelse return;
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(a);
        if (objectField(spec, "args")) |value| if (value == .array) {
            for (value.array.items) |arg| if (arg == .string) try args.append(a, arg.string);
        };
        var env: std.ArrayList(pty.EnvVar) = .empty;
        defer env.deinit(a);
        if (objectField(spec, "env")) |value| if (value == .array) {
            for (value.array.items) |entry| {
                const key = jsonString(entry, "key") orelse continue;
                const val = if (objectField(entry, "value")) |v| if (v == .string) v.string else null else null;
                try env.append(a, .{ .key = key, .value = val });
            }
        };
        const cwd = jsonString(spec, "cwd");
        const raw_args = jsonString(spec, "rawArgs");
        const inherit_env = if (objectField(spec, "inheritEnv")) |value| value == .bool and value.bool else true;
        const cols: u16 = @intCast(@max(jsonInt(spec, "cols") orelse 80, 1));
        const rows: u16 = @intCast(@max(jsonInt(spec, "rows") orelse 24, 1));
        const xpixel: u16 = @intCast(@max(jsonInt(spec, "xpixel") orelse 0, 0));
        const ypixel: u16 = @intCast(@max(jsonInt(spec, "ypixel") orelse 0, 0));
        const process = pty.PtyProcess.spawn(self.allocator, .{
            .executable = executable,
            .args = args.items,
            .raw_args = raw_args,
            .cwd = cwd,
            .env = env.items,
            .inherit_env = inherit_env,
            .cols = cols,
            .rows = rows,
            .xpixel = xpixel,
            .ypixel = ypixel,
        }) catch {
            try self.respond(message, null, "spawn failed");
            return;
        };
        const id = self.next_id;
        self.next_id +%= 1;
        const host_process = try self.allocator.create(HostProcess);
        host_process.* = .{ .host = self, .id = id, .process = process };
        self.processes.put(self.allocator, id, host_process) catch |err| {
            var failed = process;
            failed.deinit();
            self.allocator.destroy(host_process);
            return err;
        };
        // The response must precede any data/exit event for this id, otherwise
        // the workbench has no Process entry to dispatch the event into.
        self.respond(message, id, null) catch |err| {
            _ = self.processes.remove(id);
            var failed = process;
            failed.deinit();
            self.allocator.destroy(host_process);
            return err;
        };
        host_process.thread = std.Thread.spawn(.{}, HostProcess.readLoop, .{host_process}) catch |err| {
            _ = self.processes.remove(id);
            var failed = process;
            failed.deinit();
            self.allocator.destroy(host_process);
            return err;
        };
    }

    fn respond(self: *Host, message: std.json.Value, id: ?u32, failure: ?[]const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var object: std.json.ObjectMap = .empty;
        try object.put(a, "type", .{ .string = "response" });
        if (jsonInt(message, "requestId")) |request_id| try object.put(a, "requestId", .{ .integer = request_id });
        if (id) |process_id| {
            try object.put(a, "id", .{ .integer = process_id });
            const process = self.processById(process_id) orelse return;
            try object.put(a, "pid", .{ .integer = process.process.pid });
        }
        if (failure) |text| try object.put(a, "error", .{ .string = text }) else try object.put(a, "ok", .{ .bool = true });
        try self.send(.{ .object = object });
    }

    fn send(self: *Host, value: std.json.Value) !void {
        self.send_mutex.lockUncancelable(self.io);
        defer self.send_mutex.unlock(self.io);
        try protocol.writeValue(self.allocator, self.io, self.connection, value);
    }

    fn processById(self: *Host, id: ?i64) ?*HostProcess {
        const value = id orelse return null;
        const key = std.math.cast(u32, value) orelse return null;
        return self.processes.get(key);
    }

    fn removeProcess(self: *Host, id: i64) void {
        const key = std.math.cast(u32, id) orelse return;
        if (self.processes.fetchRemove(key)) |entry| self.destroyProcess(entry.value);
    }

    fn destroyProcess(self: *Host, process: *HostProcess) void {
        if (comptime builtin.os.tag == .windows) {
            process.process.terminate();
        } else {
            process.process.signal(std.posix.SIG.KILL);
        }
        if (process.thread) |thread| thread.join();
        process.thread = null;
        process.process.deinit();
        self.allocator.destroy(process);
    }
};

const HostProcess = struct {
    host: *Host,
    id: u32,
    process: pty.PtyProcess,
    thread: ?std.Thread = null,
    mutex: Io.Mutex = .init,

    fn readLoop(self: *HostProcess) void {
        var buffer: [65536]u8 = undefined;
        if (comptime builtin.os.tag == .windows) {
            while (true) {
                const n = self.process.read(&buffer) catch 0;
                if (n > 0) self.sendData(buffer[0..n]);
                if (self.process.waitForExit(0)) break;
                self.host.io.sleep(.fromMilliseconds(5), .awake) catch {};
            }
        } else {
            const master = self.process.fd() orelse return;
            var fds = [_]std.posix.pollfd{
                .{ .fd = master, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = self.process.exit_fd, .events = std.posix.POLL.IN, .revents = 0 },
            };
            while (true) {
                _ = std.posix.poll(&fds, 1000) catch break;
                if (fds[0].revents & std.posix.POLL.IN != 0) {
                    const n = self.process.read(&buffer) catch 0;
                    if (n > 0) self.sendData(buffer[0..n]);
                }
                if (fds[1].revents != 0) break;
                if (fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR) != 0 and fds[1].revents == 0) {
                    _ = std.posix.poll(fds[1..], 1000) catch break;
                }
            }
        }
        self.sendExit();
    }

    fn sendData(self: *HostProcess, bytes: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.host.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var object: std.json.ObjectMap = .empty;
        object.put(a, "type", .{ .string = "data" }) catch return;
        object.put(a, "id", .{ .integer = self.id }) catch return;
        const encoded = protocol.encodeBytes(a, bytes) catch return;
        object.put(a, "data", .{ .string = encoded }) catch return;
        self.host.send(.{ .object = object }) catch {};
    }

    fn sendExit(self: *HostProcess) void {
        const result = self.process.reap();
        var arena = std.heap.ArenaAllocator.init(self.host.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var object: std.json.ObjectMap = .empty;
        object.put(a, "type", .{ .string = "exit" }) catch return;
        object.put(a, "id", .{ .integer = self.id }) catch return;
        if (result.code) |code| object.put(a, "code", .{ .integer = code }) catch return;
        if (result.signal) |signal| object.put(a, "signal", .{ .integer = signal }) catch return;
        self.host.send(.{ .object = object }) catch {};
    }
};

fn jsonString(value: std.json.Value, key: []const u8) ?[]const u8 {
    const field = objectField(value, key) orelse return null;
    return if (field == .string) field.string else null;
}

fn jsonInt(value: std.json.Value, key: []const u8) ?i64 {
    const field = objectField(value, key) orelse return null;
    return if (field == .integer) field.integer else null;
}

fn objectField(value: std.json.Value, key: []const u8) ?std.json.Value {
    if (value != .object) return null;
    return value.object.get(key);
}
