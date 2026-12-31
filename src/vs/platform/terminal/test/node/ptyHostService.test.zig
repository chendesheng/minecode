// Port of the host/client boundary exercised by
// `src/vs/platform/terminal/test/node/ptyHostService.test.ts`.
const std = @import("std");
const builtin = @import("builtin");
const pty_host = @import("../../node/ptyHost.zig");
const service = @import("../../node/ptyHostService.zig");
const ipc = @import("../../../../base/parts/ipc/node/ipc.net.zig");

test "pty host poll does not block while the host is idle" {
    // A connected named-pipe handle is reported signaled by
    // WaitForMultipleObjects even without a frame. Polling such a handle used
    // to enter a blocking frame read and freeze the window thread; poll must
    // peek first and return when the host is idle.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var random: [8]u8 = undefined;
    try io.randomSecure(&random);
    const endpoint = try std.fmt.allocPrint(allocator, "\\\\.\\pipe\\minecode-pty-idle-{s}", .{&std.fmt.bytesToHex(random, .lower)});
    defer allocator.free(endpoint);
    const MockHost = struct {
        fn run(path: []const u8) void {
            const a = std.heap.page_allocator;
            var server = ipc.Server.listenAt(a, std.testing.io, path) catch return;
            defer server.deinit(std.testing.io);
            var connection = server.accept(std.testing.io, 5_000) catch return;
            defer connection.close(std.testing.io);
            // Hold the connection open longer than the assertion below so a
            // failing peek cannot make poll return by reaching EOF first.
            std.testing.io.sleep(.fromMilliseconds(2_000), .awake) catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, MockHost.run, .{endpoint});
    defer thread.join();
    var client: *service.PtyHostService = undefined;
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        client = service.PtyHostService.connect(allocator, io, endpoint) catch {
            io.sleep(.fromMilliseconds(5), .awake) catch {};
            continue;
        };
        break;
    } else return error.HostNotReady;
    defer client.deinit();
    var finished = std.atomic.Value(bool).init(false);
    var poll_result: anyerror!bool = error.NotRun;
    const Poller = struct {
        client: *service.PtyHostService,
        finished: *std.atomic.Value(bool),
        result: *anyerror!bool,
        fn run(self: @This()) void {
            self.result.* = self.client.poll();
            self.finished.store(true, .release);
        }
    };
    const poll_thread = try std.Thread.spawn(.{}, Poller.run, .{Poller{
        .client = client,
        .finished = &finished,
        .result = &poll_result,
    }});
    var waited: usize = 0;
    while (waited < 100 and !finished.load(.acquire)) : (waited += 1) {
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    if (!finished.load(.acquire)) {
        // Release a read that regressed to blocking before joining, so the
        // test reports the regression instead of hanging the runner.
        if (client.connection) |*conn| conn.shutdown(io);
        poll_thread.join();
        return error.PollBlocked;
    }
    poll_thread.join();
    try std.testing.expect((try poll_result) == true);
}

test "pty host serves a child process over the IPC boundary" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var random: [8]u8 = undefined;
    try io.randomSecure(&random);
    const endpoint = try std.fmt.allocPrint(allocator, "/tmp/minecode-pty-test-{s}.sock", .{&std.fmt.bytesToHex(random, .lower)});
    defer allocator.free(endpoint);
    const Thread = struct {
        fn run(endpoint_path: []const u8) void {
            _ = pty_host.run(std.heap.page_allocator, std.testing.io, endpoint_path) catch {};
        }
    };
    const thread = try std.Thread.spawn(.{}, Thread.run, .{endpoint});
    defer thread.join();
    var client: *service.PtyHostService = undefined;
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        client = service.PtyHostService.connect(allocator, io, endpoint) catch {
            io.sleep(.fromMilliseconds(5), .awake) catch {};
            continue;
        };
        break;
    } else return error.HostNotReady;
    defer client.deinit();
    const child = client.spawn(.{ .shell = "/bin/sh", .args = &.{ "-c", "printf hello; exit 3" } }) catch |err| switch (err) {
        error.PtyHostSpawnFailed => return error.SkipZigTest,
        else => return err,
    };
    defer child.deinit();
    var loop = try @import("ui").HostLoop.init(allocator, null);
    defer loop.deinit();
    var queue: @import("../../../../base/common/windowDispatch.zig").Queue = .{ .io = io };
    var failure: ?anyerror = null;
    const target = service.Readiness{ .loop = loop.fdWatcher(), .window = &queue, .failure = &failure };
    try client.attachReadiness(target);
    defer client.detachReadiness();
    client.detachReadiness();
    try std.testing.expect(client.registration == null);
    try client.attachReadiness(target);
    var polls: usize = 0;
    while (child.exit == null and polls < 500) : (polls += 1) {
        if (client.fd()) |fd| {
            var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
            if ((std.posix.poll(&fds, 100) catch 0) == 0) continue;
        }
        _ = try loop.wait(0, &.{});
        if (failure) |err| return err;
    }
    try std.testing.expectEqualStrings("hello", child.takeData());
    try std.testing.expectEqual(@as(?i32, 3), child.exit.?.code);
}

test "pty host client dispatches response, data and exit frames" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const protocol = @import("../../common/ptyHostProtocol.zig");
    var random: [8]u8 = undefined;
    try io.randomSecure(&random);
    const endpoint = try std.fmt.allocPrint(allocator, "/tmp/minecode-pty-mock-{s}.sock", .{&std.fmt.bytesToHex(random, .lower)});
    defer allocator.free(endpoint);
    const Server = struct {
        fn run(path: []const u8) void {
            const a = std.heap.page_allocator;
            var server = ipc.Server.listenAt(a, std.testing.io, path) catch return;
            defer server.deinit(std.testing.io);
            var connection = server.accept(std.testing.io, 5_000) catch return;
            defer connection.close(std.testing.io);
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const request = (protocol.readValue(arena.allocator(), std.testing.io, connection) catch return) orelse return;
            _ = request;
            var object: std.json.ObjectMap = .empty;
            object.put(arena.allocator(), "type", .{ .string = "response" }) catch return;
            object.put(arena.allocator(), "requestId", .{ .integer = 1 }) catch return;
            object.put(arena.allocator(), "id", .{ .integer = 7 }) catch return;
            object.put(arena.allocator(), "pid", .{ .integer = 1234 }) catch return;
            protocol.writeValue(a, std.testing.io, connection, .{ .object = object }) catch return;
            object = .empty;
            object.put(arena.allocator(), "type", .{ .string = "data" }) catch return;
            object.put(arena.allocator(), "id", .{ .integer = 7 }) catch return;
            const encoded = protocol.encodeBytes(arena.allocator(), "hello") catch return;
            object.put(arena.allocator(), "data", .{ .string = encoded }) catch return;
            protocol.writeValue(a, std.testing.io, connection, .{ .object = object }) catch return;
            object = .empty;
            object.put(arena.allocator(), "type", .{ .string = "exit" }) catch return;
            object.put(arena.allocator(), "id", .{ .integer = 7 }) catch return;
            object.put(arena.allocator(), "code", .{ .integer = 0 }) catch return;
            protocol.writeValue(a, std.testing.io, connection, .{ .object = object }) catch return;
            // The first process's frames precede the next spawn response.
            // No later descriptor event is needed to announce the first exit.
            _ = (protocol.readValue(arena.allocator(), std.testing.io, connection) catch return) orelse return;
            object = .empty;
            object.put(arena.allocator(), "type", .{ .string = "response" }) catch return;
            object.put(arena.allocator(), "requestId", .{ .integer = 2 }) catch return;
            object.put(arena.allocator(), "id", .{ .integer = 8 }) catch return;
            protocol.writeValue(a, std.testing.io, connection, .{ .object = object }) catch return;
        }
    };
    const thread = try std.Thread.spawn(.{}, Server.run, .{endpoint});
    defer thread.join();
    var client: *service.PtyHostService = undefined;
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        client = service.PtyHostService.connect(allocator, io, endpoint) catch {
            io.sleep(.fromMilliseconds(5), .awake) catch {};
            continue;
        };
        break;
    } else return error.HostNotReady;
    defer client.deinit();
    const process = try client.spawn(.{ .shell = "/bin/sh" });
    defer process.deinit();
    try std.testing.expectEqual(@as(?u32, 1234), process.pid);
    const dispatch = @import("../../../../base/common/windowDispatch.zig");
    var queue: dispatch.Queue = .{ .io = io };
    const Probe = struct {
        calls: usize = 0,
        fn run(context: *anyopaque, _: i64, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.calls += 1;
            return true;
        }
    };
    var probe = Probe{};
    var ready: dispatch.Task = .{ .queue = &queue, .context = &probe, .run = Probe.run, .progress = true };
    process.attachReady(&ready);
    const other = try client.spawn(.{ .shell = "/bin/sh" });
    defer other.deinit();
    try std.testing.expectEqual(0, probe.calls);
    try std.testing.expect(queue.dispatch(std.math.maxInt(i64)));
    try std.testing.expectEqual(1, probe.calls);
    try std.testing.expect(!queue.dispatch(std.math.maxInt(i64)));
    try std.testing.expectEqualStrings("hello", process.takeData());
    try std.testing.expectEqual(@as(?i32, 0), process.takeExit().?.code);
    try std.testing.expectEqual(0, other.takeData().len);
    try std.testing.expect(other.takeExit() == null);
    ready.post();
    process.deinit();
    try std.testing.expect(!queue.dispatch(std.math.maxInt(i64)));
}
