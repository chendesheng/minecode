//! Pull cases from one queue per layer. Each process uses the SDK's serial
//! test runner, including its allocator, leak checks, I/O and fuzz state.
//! Zig's build runner still receives the original case names and results.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Result = std.zig.Server.Message.TestResults;
const allocator = std.heap.page_allocator;

pub const Pool = struct {
    threaded: Io.Threaded,
    argv: []const []const u8,
    worker_count: usize,
    timeout: Io.Timeout,
    next: std.atomic.Value(usize) = .init(0),
    slots: []Slot = &.{},
    threads: []std.Thread = &.{},
    input: WorkerInput = undefined,
    is_worker: bool,
    permits: Io.Dir = undefined,

    const Slot = struct {
        started: Io.Event = .unset,
        done: Io.Event = .unset,
        flags: Result.Flags = .{ .status = .fail, .fuzz = false, .log_err_count = 0, .leak_count = 0 },
        stderr: []const u8 = &.{},
        err: ?anyerror = null,
    };

    pub fn init(self: *Pool, proc: std.process.Init.Minimal, server: *std.zig.Server) !void {
        const args = try proc.args.toSlice(allocator);
        var is_worker = false;
        var count: usize = 0;
        var cache_dir: []const u8 = ".zig-cache";
        var slot_dir: ?[]const u8 = null;
        var timeout: Io.Timeout = .none;
        const count_arg = "--minecode-test-workers=";
        const slot_dir_arg = "--minecode-test-slot-dir=";
        const timeout_arg = "--minecode-test-timeout-ms=";
        for (args[1..]) |arg| {
            if (std.mem.eql(u8, arg, "--minecode-test-worker")) is_worker = true;
            if (std.mem.startsWith(u8, arg, "--cache-dir=")) cache_dir = arg["--cache-dir=".len..];
            if (std.mem.startsWith(u8, arg, slot_dir_arg)) slot_dir = arg[slot_dir_arg.len..];
            if (std.mem.startsWith(u8, arg, count_arg)) {
                const value = arg[count_arg.len..];
                count = if (std.mem.eql(u8, value, "auto"))
                    @max(1, (std.Thread.getCpuCount() catch 1) -| 1)
                else
                    try std.fmt.parseInt(u16, value, 10);
            }
            if (std.mem.startsWith(u8, arg, timeout_arg)) {
                const ms = try std.fmt.parseInt(u32, arg[timeout_arg.len..], 10);
                timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ms) } };
            }
        }
        self.* = .{
            .threaded = .init(allocator, .{ .argv0 = .init(proc.args), .environ = proc.environ }),
            .worker_count = if (is_worker or builtin.fuzz) 0 else count,
            .timeout = timeout,
            .is_worker = is_worker,
            .argv = &.{},
        };
        if (is_worker) {
            try self.input.attach(self.threaded.io(), server);
        } else if (self.coordinates()) {
            const dir = slot_dir orelse try std.fs.path.join(allocator, &.{ cache_dir, "test-worker-slots" });
            defer if (slot_dir == null) allocator.free(dir);
            self.permits = try Io.Dir.cwd().createDirPathOpen(self.threaded.io(), dir, .{});
            const argv = try allocator.alloc([]const u8, args.len + 1);
            @memcpy(argv[0..args.len], args);
            argv[0] = try std.process.executablePathAlloc(self.threaded.io(), allocator);
            argv[args.len] = "--minecode-test-worker";
            self.argv = argv;
        }
    }

    pub fn coordinates(self: *const Pool) bool {
        return self.worker_count != 0;
    }

    // stdout and stderr are independent pipes. Mark the end of the case on
    // stderr before sending its result so delayed bytes stay with their case.
    const output_end = "\x00minecode-test-output-end\x00";

    pub fn finishOutput(self: *Pool) !void {
        if (self.is_worker) try Io.File.stderr().writeStreamingAll(self.threaded.io(), output_end);
    }

    pub fn report(self: *Pool, server: *std.zig.Server) !void {
        const index = try server.receiveBody_u32();
        if (self.slots.len == 0) {
            self.slots = try allocator.alloc(Slot, builtin.test_functions.len);
            @memset(self.slots, .{});
            // After a timeout Zig restarts the server at the next requested index.
            self.next.store(index, .monotonic);
            const n = @min(self.worker_count, self.slots.len - index);
            self.threads = try allocator.alloc(std.Thread, n);
            for (self.threads, 0..) |*thread, lane| thread.* = try std.Thread.spawn(.{}, work, .{ self, lane });
        }
        const io = self.threaded.io();
        const slot = &self.slots[index];
        slot.started.waitUncancelable(io);
        try server.serveStringMessage(.test_started, &.{});
        slot.done.waitUncancelable(io);
        if (!failed(slot) and slot.stderr.len != 0) {
            try Io.File.stderr().writeStreamingAll(io, slot.stderr);
            allocator.free(slot.stderr);
        }
        if (index + 1 == self.slots.len) {
            for (self.threads) |thread| thread.join();
            try self.reportDiagnostics(server);
        }
        try server.serveTestResults(.{ .index = index, .flags = slot.flags });
    }

    fn failed(slot: *const Slot) bool {
        return slot.flags.status == .fail or slot.flags.leak_count != 0 or slot.flags.log_err_count != 0;
    }

    // Deliver failure traces with their names in one structured message.
    // The build runner reads its stdout and stderr pipes independently.
    fn reportDiagnostics(self: *Pool, server: *std.zig.Server) !void {
        var diagnostics = try std.zig.ErrorBundle.Wip.init(allocator);
        defer diagnostics.deinit();
        for (self.slots, builtin.test_functions) |*slot, case| {
            if (!slot.done.isSet() or !failed(slot)) continue;
            const reason = if (slot.err) |err| @errorName(err) else "failed";
            const msg = try diagnostics.printString("{s}: {s}\n{s}", .{ case.name, reason, slot.stderr });
            try diagnostics.addRootErrorMessage(.{ .msg = msg });
        }
        if (diagnostics.root_list.items.len != 0) {
            var bundle = try diagnostics.toOwnedBundle("");
            defer bundle.deinit(allocator);
            try server.serveErrorBundle(.error_bundle, bundle);
        }
    }
    fn claim(self: *Pool) ?usize {
        const i = self.next.fetchAdd(1, .monotonic);
        return if (i < self.slots.len) i else null;
    }

    fn recordFailure(self: *Pool, index: usize, err: anyerror) void {
        const slot = &self.slots[index];
        slot.err = err;
        slot.started.set(self.threaded.io());
        slot.done.set(self.threaded.io());
    }

    fn work(self: *Pool, lane: usize) void {
        self.runLane(lane) catch |err| {
            while (self.claim()) |index| self.recordFailure(index, err);
        };
    }

    fn runLane(self: *Pool, lane: usize) !void {
        const io = self.threaded.io();
        var name: [32]u8 = undefined;
        const file = try self.permits.createFile(io, try std.fmt.bufPrint(&name, "{d}", .{lane}), .{ .truncate = false });
        defer file.close(io);
        while (self.next.load(.monotonic) < self.slots.len) {
            try file.lock(io, .exclusive);
            var index = self.claim() orelse {
                file.unlock(io);
                return;
            };
            self.workerSession(&index, file) catch |err| self.recordFailure(index, err);
        }
    }

    fn workerSession(self: *Pool, index: *usize, permit: Io.File) !void {
        const io = self.threaded.io();
        var holding_permit = true;
        defer if (holding_permit) permit.unlock(io);
        var child = try std.process.spawn(io, .{ .argv = self.argv, .stdin = .pipe, .stdout = .pipe, .stderr = .pipe });
        defer child.kill(io);
        var storage: Io.File.MultiReader.Buffer(2) = undefined;
        var streams: Io.File.MultiReader = undefined;
        streams.init(allocator, io, storage.toStreams(), &.{ child.stdout.?, child.stderr.? });
        defer streams.deinit();
        var writer = child.stdin.?.writerStreaming(io, &.{});
        var client: std.zig.Client = .{ .in = streams.reader(0), .out = &writer.interface };
        errdefer {
            // A crashed worker's final diagnostic may arrive after stdout closes.
            child.kill(io);
            self.slots[index.*].stderr = allocator.dupe(u8, streams.reader(1).buffered()) catch &.{};
        }
        const version = try client.receiveMessageWithMultiReader(&streams, .none);
        if (version.tag != .zig_version) return error.InvalidTestWorker;
        _ = try client.in.take(version.bytes_len);

        while (true) {
            try client.serveRunTest(@intCast(index.*));
            const started = try client.receiveMessageWithMultiReader(&streams, .none);
            if (started.tag != .test_started or started.bytes_len != 0) return error.InvalidTestWorker;
            const deadline = self.timeout.toDeadline(io);
            self.slots[index.*].started.set(io);
            const result = try client.receiveMessageWithMultiReader(&streams, deadline);
            if (result.tag != .test_results or result.bytes_len != @sizeOf(Result)) return error.InvalidTestWorker;
            const body = try client.in.takeStruct(Result, .little);
            if (body.index != index.*) return error.InvalidTestWorker;
            const slot = &self.slots[index.*];
            const stderr = streams.reader(1);
            while (!std.mem.endsWith(u8, stderr.buffered(), output_end)) try streams.fill(output_end.len, deadline);
            slot.stderr = try allocator.dupe(u8, stderr.buffered()[0 .. stderr.bufferedLen() - output_end.len]);
            stderr.tossBuffered();
            slot.flags = body.flags;
            slot.done.set(io);
            if (self.next.load(.monotonic) >= self.slots.len) break;
            // Let other layers compete for this slot between cases. An idle
            // child exits on contention; a new one starts after we own a slot.
            permit.unlock(io);
            holding_permit = permit.tryLock(io, .exclusive) catch false;
            if (!holding_permit) break;
            index.* = self.claim() orelse break;
        }
        // Workers have no pending cases. Reap each before publishing the final suite result.
        client.serveBodylessMessage(.exit) catch return;
        _ = child.wait(io) catch return;
    }
};

/// Observe EOF even while a case is blocked. Killing the coordinator (e.g.
/// --test-timeout or Ctrl-C) closes its pipe and terminates the worker.
const WorkerInput = struct {
    reader: Io.Reader,
    queue: Io.Queue(u8),
    io: Io,
    queue_buffer: [128]u8,
    read_buffer: [64]u8,

    fn attach(self: *WorkerInput, io: Io, server: *std.zig.Server) !void {
        self.* = .{
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = &self.read_buffer, .seek = 0, .end = 0 },
            .queue = .init(&self.queue_buffer),
            .io = io,
            .queue_buffer = undefined,
            .read_buffer = undefined,
        };
        const thread = try std.Thread.spawn(.{}, pump, .{self});
        thread.detach();
        server.in = &self.reader;
    }

    fn pump(self: *WorkerInput) void {
        var buffer: [128]u8 = undefined;
        var upstream = Io.File.stdin().readerStreaming(self.io, &buffer);
        while (true) {
            const bytes = upstream.interface.peekGreedy(1) catch std.process.exit(0);
            self.queue.putAll(self.io, bytes) catch std.process.exit(1);
            upstream.interface.toss(bytes.len);
        }
    }

    fn stream(reader: *Io.Reader, output: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *WorkerInput = @fieldParentPtr("reader", reader);
        const space = try output.writableSliceGreedy(1);
        const dest = space[0..limit.minInt(space.len)];
        const n = self.queue.getUncancelable(self.io, dest, 1) catch return error.EndOfStream;
        output.advance(n);
        return n;
    }
};
