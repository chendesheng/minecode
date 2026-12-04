// Tests for the standalone cross-worker messaging layer in
// `ui/src/runtime/message_channel.zig`.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ui = @import("ui");
const WorkerIo = ui.WorkerIo;

fn waitForBool(flag: *std.atomic.Value(bool), timeout_ms: u64) bool {
    const deadline = Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() + @as(i64, @intCast(timeout_ms));
    while (Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() < deadline) {
        if (flag.load(.acquire)) return true;
        std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    return flag.load(.acquire);
}

test "message_channel: Shared retains without copying and runs custom cleanup once" {
    const Counter = struct {
        value: usize,
        deinit_calls: *std.atomic.Value(usize),

        pub fn deinit(self: *@This(), allocator: Allocator) void {
            _ = allocator;
            _ = self.deinit_calls.fetchAdd(1, .acq_rel);
        }
    };
    var calls = std.atomic.Value(usize).init(0);

    var shared = try ui.Shared(Counter).init(std.testing.allocator, .{
        .value = 7,
        .deinit_calls = &calls,
    });
    try std.testing.expectEqual(@as(usize, 7), shared.get().value);
    try std.testing.expectEqual(@as(usize, 1), shared.refCount());

    var copy = shared.retain();
    try std.testing.expectEqual(@as(usize, 2), shared.refCount());
    try std.testing.expectEqual(@as(usize, 7), copy.get().value);
    try std.testing.expect(shared.tryMut() == null);

    copy.release();
    try std.testing.expectEqual(@as(usize, 1), shared.refCount());
    try std.testing.expectEqual(@as(usize, 0), calls.load(.acquire));
    try std.testing.expectEqual(@as(usize, 7), shared.tryMut().?.value);

    shared.release();
    try std.testing.expectEqual(@as(usize, 1), calls.load(.acquire));
}

test "message_channel: Shared tryIntoOwned unwraps only unique values" {
    var shared = try ui.Shared(usize).init(std.testing.allocator, 41);
    var held = shared.retain();
    try std.testing.expect(shared.tryIntoOwned() == null);
    try std.testing.expectEqual(@as(usize, 2), shared.refCount());
    held.release();
    try std.testing.expectEqual(@as(usize, 41), shared.tryIntoOwned().?);
    try std.testing.expect(!shared.isValid());
}

test "message_channel: SharedValue crosses threads with zero copies" {
    const SharedBytes = ui.SharedBytes;
    const Thread = struct {
        fn read(shared: SharedBytes, expected: []const u8, out: *std.atomic.Value(bool)) void {
            var local = shared.retain();
            defer local.release();
            if (std.mem.eql(u8, local.slice(), expected)) out.store(true, .release);
        }
    };
    const expected = "immutable bytes shared across worker threads";
    var shared = try SharedBytes.dupe(std.testing.allocator, expected);
    try std.testing.expectEqual(@as(usize, 1), shared.refCount());
    var ok = std.atomic.Value(bool).init(false);
    var thread = try std.Thread.spawn(.{}, Thread.read, .{ shared, expected, &ok });
    thread.join();
    try std.testing.expect(ok.load(.acquire));
    try std.testing.expectEqual(@as(usize, 1), shared.refCount());
    try std.testing.expectEqualStrings(expected, shared.slice());
    shared.release();
}

test "message_channel: SharedSlice single allocation, empty sentinel and tryMut" {
    try std.testing.expectEqual(@as(usize, 0), ui.SharedBytes.empty.slice().len);
    var empty_builder = try ui.SharedBytes.alloc(std.testing.failing_allocator, 0);
    defer empty_builder.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty_builder.writable().len);

    var builder = try ui.SharedBytes.alloc(std.testing.allocator, 4);
    @memcpy(builder.writable(), "abcd");
    var bytes = builder.freeze();
    try std.testing.expectEqualStrings("abcd", bytes.slice());
    try std.testing.expectEqual(@as(usize, 1), bytes.refCount());
    try std.testing.expectEqualStrings("ABcd", blk: {
        const writable = bytes.tryMut().?;
        writable[0] = 'A';
        writable[1] = 'B';
        break :blk bytes.slice();
    });

    var kept = bytes.retain();
    try std.testing.expect(bytes.tryMut() == null);
    kept.release();
    try std.testing.expectEqualStrings("ABcd", bytes.slice());
    bytes.release();

    const duped = try ui.SharedBytes.dupe(std.testing.allocator, "xy");
    defer {
        var copy = duped;
        copy.release();
    }
    try std.testing.expectEqualStrings("xy", duped.slice());
}

test "message_channel: Transfer detaches the sender and deinitSelf is safe" {
    var transfer = ui.Transfer(ui.OwnedBytes).init(try ui.OwnedBytes.dupe(std.testing.allocator, "payload"));
    try std.testing.expect(!transfer.isDetached());
    try std.testing.expectEqualStrings("payload", transfer.get().?.items());

    var moved = transfer.move();
    try std.testing.expect(transfer.isDetached());
    try std.testing.expect(!moved.isDetached());
    transfer.deinit(std.testing.allocator); // detached: must not free twice
    var owned = moved.take();
    try std.testing.expect(moved.isDetached());
    try std.testing.expectEqualStrings("payload", owned.items());
    owned.deinit();

    var borrowed = ui.Transfer(ui.OwnedBytes).init(try ui.OwnedBytes.dupe(std.testing.allocator, "self"));
    borrowed.deinitSelf();
    try std.testing.expect(borrowed.isDetached());
    borrowed.deinit(std.testing.allocator);
}

test "message_channel: fast path post/receive uses no heap allocations" {
    const capacity = 8;
    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = capacity }) = undefined;
    channel.initInPlace(std.testing.failing_allocator);
    var port = channel.port1();
    var peer = channel.port2();

    for (0..capacity) |index| try port.postMessage(std.testing.io, @intCast(index));
    // A ninth message must spill into the failing allocator and fail cleanly,
    // leaving ownership with the caller.
    try std.testing.expectError(error.OutOfMemory, port.postMessage(std.testing.io, 99));
    for (0..capacity) |index| {
        try std.testing.expectEqual(@as(u32, @intCast(index)), try peer.receive(std.testing.io));
    }
    try std.testing.expect((peer.tryReceive(std.testing.io) catch unreachable) == null);
    try std.testing.expectEqual(@as(usize, 0), port.pendingCount());
    channel.deinit(std.testing.io);
}

test "message_channel: overflow preserves FIFO under concurrent producer" {
    const capacity = 4;
    const message_count = 2000;
    var channel: ui.SymmetricMessageChannel(u64, .{ .capacity = capacity }) = undefined;
    channel.initInPlace(std.testing.allocator);
    defer channel.deinit(std.testing.io);
    var port = channel.port1();
    var peer = channel.port2();

    const Producer = struct {
        fn run(sender: *@TypeOf(port), io: Io) void {
            for (0..message_count) |index| {
                sender.postMessage(io, index) catch @panic("producer send failed");
            }
        }
    };
    var thread = try std.Thread.spawn(.{}, Producer.run, .{ &port, std.testing.io });
    for (0..message_count) |index| {
        const value = try peer.receive(std.testing.io);
        try std.testing.expectEqual(@as(u64, index), value);
    }
    thread.join();
    try std.testing.expectEqual(@as(usize, 0), peer.pendingCount());
}

test "message_channel: close with overflow delivers buffered items before Closed" {
    const capacity = 2;
    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = capacity }) = undefined;
    channel.initInPlace(std.testing.allocator);
    var port = channel.port1();
    var peer = channel.port2();

    for (0..7) |index| try port.postMessage(std.testing.io, @intCast(index));
    port.close(std.testing.io);
    try std.testing.expect(port.isOutgoingClosed());
    for (0..7) |index| {
        try std.testing.expectEqual(@as(u32, @intCast(index)), try peer.receive(std.testing.io));
    }
    try std.testing.expectError(error.Closed, peer.receive(std.testing.io));
    try std.testing.expectError(error.Closed, peer.tryReceive(std.testing.io));
    channel.deinit(std.testing.io);
}

test "message_channel: unread Shared and Transfer messages are freed on deinit" {
    const Message = union(enum) {
        shared: ui.SharedBytes,
        transfer: ui.Transfer(ui.OwnedBytes),
        plain: u32,

        pub fn deinit(self: *@This(), allocator: Allocator) void {
            switch (self.*) {
                .shared => |*shared| shared.release(),
                .transfer => |*transfer| transfer.deinit(allocator),
                .plain => {},
            }
        }
    };
    const capacity = 2;
    var channel: ui.MessageChannel(Message, void, .{ .capacity = capacity }) = undefined;
    channel.initInPlace(std.testing.allocator);
    var port = channel.port1();
    _ = channel.port2();

    for (0..2) |index| {
        try port.postMessage(std.testing.io, .{ .shared = try ui.SharedBytes.dupe(std.testing.allocator, if (index == 0) "ring" else "ring2") });
    }
    // Overflow beyond the ring as well.
    for (0..2) |_| {
        try port.postMessage(std.testing.io, .{ .transfer = ui.Transfer(ui.OwnedBytes).init(try ui.OwnedBytes.dupe(std.testing.allocator, "overflow")) });
    }
    try port.postMessage(std.testing.io, .{ .plain = 1 });
    channel.deinit(std.testing.io);
}

test "message_channel: postMessageBlocking applies bounded backpressure and close wakes it" {
    const capacity = 2;
    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = capacity }) = undefined;
    channel.initInPlace(std.testing.allocator);
    defer channel.deinit(std.testing.io);
    var port = channel.port1();
    var peer = channel.port2();

    try port.postMessageBlocking(std.testing.io, 0);
    try port.postMessageBlocking(std.testing.io, 1);

    const Producer = struct {
        sender: *@TypeOf(port),
        io: Io,
        started: *std.atomic.Value(bool),
        finished: *std.atomic.Value(bool),
        result: *std.atomic.Value(bool),
        fn run(self: *@This()) void {
            self.started.store(true, .release);
            self.sender.postMessageBlocking(self.io, 2) catch {
                self.result.store(false, .release);
                self.finished.store(true, .release);
                return;
            };
            self.result.store(true, .release);
            self.finished.store(true, .release);
        }
    };
    var started = std.atomic.Value(bool).init(false);
    var finished = std.atomic.Value(bool).init(false);
    var succeeded = std.atomic.Value(bool).init(false);
    var producer = Producer{
        .sender = &port,
        .io = std.testing.io,
        .started = &started,
        .finished = &finished,
        .result = &succeeded,
    };
    var thread = try std.Thread.spawn(.{}, Producer.run, .{&producer});
    try std.testing.expect(waitForBool(&started, 2000));
    std.testing.io.sleep(.fromMilliseconds(20), .awake) catch {};
    try std.testing.expect(!finished.load(.acquire));

    try std.testing.expectEqual(@as(u32, 0), try peer.receive(std.testing.io));
    try std.testing.expect(waitForBool(&finished, 2000));
    try std.testing.expect(succeeded.load(.acquire));
    thread.join();
    try std.testing.expectEqual(@as(u32, 1), try peer.receive(std.testing.io));
    try std.testing.expectEqual(@as(u32, 2), try peer.receive(std.testing.io));

    // Closing a full channel wakes a blocked producer with `error.Closed`.
    try port.postMessageBlocking(std.testing.io, 10);
    try port.postMessageBlocking(std.testing.io, 11);
    var started2 = std.atomic.Value(bool).init(false);
    var finished2 = std.atomic.Value(bool).init(false);
    var closed_seen = std.atomic.Value(bool).init(false);
    const Closer = struct {
        sender: *@TypeOf(port),
        started: *std.atomic.Value(bool),
        finished: *std.atomic.Value(bool),
        closed_seen: *std.atomic.Value(bool),
        fn run(self: *@This()) void {
            self.started.store(true, .release);
            self.sender.postMessageBlocking(std.testing.io, 12) catch |err| {
                if (err == error.Closed) self.closed_seen.store(true, .release);
            };
            self.finished.store(true, .release);
        }
    };
    var closer = Closer{ .sender = &port, .started = &started2, .finished = &finished2, .closed_seen = &closed_seen };
    var thread2 = try std.Thread.spawn(.{}, Closer.run, .{&closer});
    try std.testing.expect(waitForBool(&started2, 2000));
    port.close(std.testing.io);
    try std.testing.expect(waitForBool(&finished2, 2000));
    try std.testing.expect(closed_seen.load(.acquire));
    thread2.join();
    try std.testing.expectEqual(@as(u32, 10), try peer.receive(std.testing.io));
    try std.testing.expectEqual(@as(u32, 11), try peer.receive(std.testing.io));
    try std.testing.expectError(error.Closed, peer.receive(std.testing.io));
}

test "message_channel: receiveTimeout delivers racing messages and reports Timeout/Closed" {
    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = 4 }) = undefined;
    channel.initInPlace(std.testing.allocator);
    var port = channel.port1();
    var peer = channel.port2();

    try std.testing.expectError(error.Timeout, peer.receiveTimeout(std.testing.io, .fromMilliseconds(5)));

    const Sender = struct {
        sender: *@TypeOf(port),
        fn run(self: *@This()) void {
            std.testing.io.sleep(.fromMilliseconds(10), .awake) catch {};
            self.sender.postMessage(std.testing.io, 1234) catch {};
        }
    };
    var sender = Sender{ .sender = &port };
    var thread = try std.Thread.spawn(.{}, Sender.run, .{&sender});
    try std.testing.expectEqual(@as(u32, 1234), try peer.receiveTimeout(std.testing.io, .fromSeconds(2)));
    thread.join();

    port.close(std.testing.io);
    try std.testing.expectError(error.Closed, peer.receiveTimeout(std.testing.io, .fromSeconds(2)));
    channel.deinit(std.testing.io);
}

test "message_channel: setWake notifies immediately for pending and closed channels" {
    const Probe = struct {
        count: std.atomic.Value(usize) = .init(0),
        fn notify(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.count.fetchAdd(1, .acq_rel);
        }
    };
    var probe: Probe = .{};
    const Wake = struct {
        fn make(probe_value: *Probe) WorkerIo.Wake {
            return .{ .context = @ptrCast(probe_value), .notify = Probe.notify };
        }
    };

    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = 2 }) = undefined;
    channel.initInPlace(std.testing.allocator);
    var port = channel.port1();
    var peer = channel.port2();

    const wake = Wake.make(&probe);
    peer.setWake(std.testing.io, wake);
    try std.testing.expectEqual(@as(usize, 0), probe.count.load(.acquire));

    try port.postMessage(std.testing.io, 1);
    try std.testing.expect(probe.count.load(.acquire) >= 1);
    const after_post = probe.count.load(.acquire);
    peer.setWake(std.testing.io, wake);
    try std.testing.expect(probe.count.load(.acquire) > after_post);

    peer.setWake(std.testing.io, null);
    const after_clear = probe.count.load(.acquire);
    port.close(std.testing.io);
    try std.testing.expectEqual(after_clear, probe.count.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), try peer.receive(std.testing.io));

    peer.setWake(std.testing.io, wake);
    try std.testing.expect(probe.count.load(.acquire) > after_clear);
    peer.setWake(std.testing.io, null);
    channel.deinit(std.testing.io);
}

test "message_channel: WorkerIo fiber receive suspends and resumes on post" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const serial = runtime.io();

    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = 2 }) = undefined;
    channel.initInPlace(std.testing.allocator);
    defer channel.deinit(serial);
    var port = channel.port1();
    var peer = channel.port2();

    const Result = struct {
        value: ?u32 = null,
        err: ?anyerror = null,
    };
    var result: Result = .{};
    const Fiber = struct {
        fn run(io_value: Io, receiver: *@TypeOf(peer), out: *Result) void {
            out.value = receiver.receive(io_value) catch |err| {
                out.err = err;
                return;
            };
        }
    };
    var future = try serial.concurrent(Fiber.run, .{ serial, &peer, &result });
    defer future.cancel(serial);

    try std.testing.expect(runtime.dispatch());
    try std.testing.expect(result.value == null);

    try port.postMessage(serial, 77);
    const deadline = Io.Timestamp.now(serial, .awake).toMilliseconds() + 2000;
    while (result.value == null and Io.Timestamp.now(serial, .awake).toMilliseconds() < deadline) {
        if (!runtime.dispatch()) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expectEqual(@as(u32, 77), result.value.?);
    future.await(serial);
}

test "message_channel: WorkerIo fiber receive honors cancellation" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const serial = runtime.io();

    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = 2 }) = undefined;
    channel.initInPlace(std.testing.allocator);
    defer channel.deinit(serial);
    var peer = channel.port2();

    const Result = struct {
        canceled: bool = false,
    };
    var result: Result = .{};
    const Fiber = struct {
        fn run(io_value: Io, receiver: *@TypeOf(peer), out: *Result) void {
            _ = receiver.receive(io_value) catch |err| {
                if (err == error.Canceled) out.canceled = true;
                return;
            };
        }
    };
    var future = try serial.concurrent(Fiber.run, .{ serial, &peer, &result });
    try std.testing.expect(runtime.dispatch());
    try std.testing.expect(!result.canceled);
    future.cancel(serial);
    const deadline = Io.Timestamp.now(serial, .awake).toMilliseconds() + 2000;
    while (!result.canceled and Io.Timestamp.now(serial, .awake).toMilliseconds() < deadline) {
        if (!runtime.dispatch()) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(result.canceled);
}

test "message_channel: Worker echoes bursty two-way traffic beyond ring capacity" {
    const capacity = 4;
    const MessageCount = 1000;
    const Echo = ui.Worker(u32, u32, .{ .capacity = capacity });
    const Hooks = struct {
        pub const State = struct {
            port: Echo.ParentPort = undefined,
            io: Io = undefined,
        };
        pub fn setup(state: *State, context: *std.atomic.Value(bool), io: Io, port: Echo.ParentPort) !void {
            state.port = port;
            state.io = io;
            context.store(true, .release);
        }
        pub fn run(state: *State) void {
            while (true) {
                const value = state.port.receive(state.io) catch return;
                _ = state.port.postMessageOrDrop(state.io, value);
            }
        }
    };
    var ready = std.atomic.Value(bool).init(false);
    const worker = try Echo.start(Hooks, std.testing.allocator, std.testing.io, &ready);
    defer worker.terminate(std.testing.io);
    try std.testing.expect(ready.load(.acquire));
    try std.testing.expect(worker.isRunning());

    for (0..MessageCount) |index| try worker.postMessage(std.testing.io, @intCast(index));
    for (0..MessageCount) |index| {
        const value = try worker.receive(std.testing.io);
        try std.testing.expectEqual(@as(u32, @intCast(index)), value);
    }
}

test "message_channel: Worker setup errors propagate and clean up" {
    const Echo = ui.Worker(u32, u32, .{ .capacity = 2 });
    const Fail = struct {
        pub const State = struct {};
        pub fn setup(_: *State, _: void, _: Io, _: Echo.ParentPort) !void {
            return error.SetupBoom;
        }
        pub fn run(_: *State) void {}
    };
    try std.testing.expectError(error.SetupBoom, Echo.start(Fail, std.testing.allocator, std.testing.io, {}));
}

test "message_channel: Worker terminate frees unread transferred messages" {
    const Message = ui.Transfer(ui.OwnedBytes);
    const Finish = ui.Worker(Message, u32, .{ .capacity = 4 });
    const Hooks = struct {
        pub const State = struct {};
        pub fn setup(_: *State, _: void, _: Io, _: Finish.ParentPort) void {}
        pub fn run(_: *State) void {}
    };
    const worker = try Finish.start(Hooks, std.testing.allocator, std.testing.io, {});
    for (0..3) |_| {
        try worker.postMessage(std.testing.io, ui.Transfer(ui.OwnedBytes).init(
            try ui.OwnedBytes.dupe(std.testing.allocator, "unread"),
        ));
    }
    worker.terminate(std.testing.io);
}

test "message_channel: Worker transfer message can be mutated and freed by the receiver" {
    const Message = ui.Transfer(ui.OwnedBytes);
    const Channel = ui.Worker(Message, usize, .{ .capacity = 2 });
    const Hooks = struct {
        pub const State = struct {
            port: Channel.ParentPort = undefined,
            io: Io = undefined,
        };
        pub fn setup(state: *State, _: void, io: Io, port: Channel.ParentPort) void {
            state.port = port;
            state.io = io;
        }
        pub fn run(state: *State) void {
            const message = state.port.receive(state.io) catch return;
            var transfer = message;
            var buffer = transfer.take();
            defer buffer.deinit();
            buffer.list.append(buffer.allocator, '!') catch {};
            _ = state.port.postMessageOrDrop(state.io, buffer.list.items.len);
        }
    };
    const worker = try Channel.start(Hooks, std.testing.allocator, std.testing.io, {});
    defer worker.terminate(std.testing.io);
    try worker.postMessage(std.testing.io, ui.Transfer(ui.OwnedBytes).init(
        try ui.OwnedBytes.dupe(std.testing.allocator, "abc"),
    ));
    try std.testing.expectEqual(@as(usize, 4), try worker.receive(std.testing.io));
}

test "message_channel: Worker port closes wake a blocked receive" {
    const Echo = ui.Worker(u32, u32, .{ .capacity = 2 });
    const Hooks = struct {
        pub const State = struct {
            stopped: bool = false,
            port: Echo.ParentPort = undefined,
            io: Io = undefined,
        };
        pub fn setup(state: *State, _: void, io: Io, port: Echo.ParentPort) void {
            state.port = port;
            state.io = io;
        }
        pub fn run(state: *State) void {
            _ = state.port.receive(state.io) catch {
                state.stopped = true;
                return;
            };
        }
    };
    const worker = try Echo.start(Hooks, std.testing.allocator, std.testing.io, {});
    worker.close(std.testing.io);
    worker.terminate(std.testing.io);
}

test "message_channel: receiveBatch handles ring wrap-around and overflow in strict FIFO" {
    const capacity = 4;
    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = capacity }) = undefined;
    channel.initInPlace(std.testing.allocator);
    defer channel.deinit(std.testing.io);
    var port = channel.port1();
    var peer = channel.port2();

    // Advance ring_head so subsequent writes wrap around index 0.
    try port.postMessage(std.testing.io, 100);
    try port.postMessage(std.testing.io, 101);
    try std.testing.expectEqual(@as(u32, 100), try peer.receive(std.testing.io));
    try std.testing.expectEqual(@as(u32, 101), try peer.receive(std.testing.io));

    // Fill ring (4) + spill into overflow (6) = 10 items total.
    for (0..10) |i| try port.postMessage(std.testing.io, @intCast(i));
    try std.testing.expectEqual(@as(usize, 10), peer.pendingCount());

    var batch: [7]u32 = undefined;
    const n1 = try peer.receiveBatch(std.testing.io, &batch);
    try std.testing.expectEqual(@as(usize, 7), n1);
    for (0..7) |i| try std.testing.expectEqual(@as(u32, @intCast(i)), batch[i]);

    const n2 = try peer.receiveBatch(std.testing.io, &batch);
    try std.testing.expectEqual(@as(usize, 3), n2);
    for (0..3) |i| try std.testing.expectEqual(@as(u32, @intCast(7 + i)), batch[i]);
    try std.testing.expectEqual(@as(usize, 0), peer.pendingCount());
}

test "message_channel: WorkerIo fiber postMessageBlocking parks, wakes on receive, and cancels" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const serial = runtime.io();

    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = 2 }) = undefined;
    channel.initInPlace(std.testing.allocator);
    defer channel.deinit(serial);
    var port = channel.port1();
    var peer = channel.port2();

    try port.postMessage(serial, 1);
    try port.postMessage(serial, 2);

    const Probe = struct {
        fn sendBlocking(io_val: Io, p: *@TypeOf(port), val: u32) (Io.QueueClosedError || Io.Cancelable)!void {
            try p.postMessageBlocking(io_val, val);
        }
    };

    // Park on full ring, then wake when peer pops one item.
    var sender = try serial.concurrent(Probe.sendBlocking, .{ serial, &port, 3 });
    try std.testing.expect(runtime.dispatch()); // parks in write_fiber_waiters
    try std.testing.expectEqual(@as(u32, 1), try peer.receive(serial));
    try sender.await(serial);
    try std.testing.expectEqual(@as(u32, 2), try peer.receive(serial));
    try std.testing.expectEqual(@as(u32, 3), try peer.receive(serial));

    // Park on full ring and honor fiber cancellation.
    try port.postMessage(serial, 10);
    try port.postMessage(serial, 11);
    var canceled_sender = try serial.concurrent(Probe.sendBlocking, .{ serial, &port, 12 });
    try std.testing.expect(runtime.dispatch()); // parks in write_fiber_waiters
    try std.testing.expectError(error.Canceled, canceled_sender.cancel(serial));
}

test "message_channel: WorkerIo fiber receiveTimeout expires, delivers, and cancels" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const serial = runtime.io();

    var channel: ui.SymmetricMessageChannel(u32, .{ .capacity = 4 }) = undefined;
    channel.initInPlace(std.testing.allocator);
    defer channel.deinit(serial);
    var port = channel.port1();
    var peer = channel.port2();

    const Probe = struct {
        fn waitTimeout(io_val: Io, p: *@TypeOf(peer), ms: i64) !u32 {
            return p.receiveTimeout(io_val, .fromMilliseconds(ms));
        }
        fn delayedPost(io_val: Io, p: *@TypeOf(port), val: u32) !void {
            try io_val.sleep(.fromMilliseconds(2), .awake);
            try p.postMessage(io_val, val);
        }
    };

    // 1. Timeout expiration via WorkerIo's timer heap.
    try std.testing.expectError(
        error.Timeout,
        runtime.run(Probe.waitTimeout, .{ serial, &peer, @as(i64, 3) }),
    );

    // 2. Message arriving before timeout wakes the fiber cleanly.
    var poster = try serial.concurrent(Probe.delayedPost, .{ serial, &port, 99 });
    defer poster.cancel(serial) catch {};
    const received = try runtime.run(Probe.waitTimeout, .{ serial, &peer, @as(i64, 2000) });
    try std.testing.expectEqual(@as(u32, 99), received);
    try poster.await(serial);

    // 3. Cancellation interrupts a parked receiveTimeout immediately.
    var waiter = try serial.concurrent(Probe.waitTimeout, .{ serial, &peer, @as(i64, 60_000) });
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectError(error.Canceled, waiter.cancel(serial));
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
}
