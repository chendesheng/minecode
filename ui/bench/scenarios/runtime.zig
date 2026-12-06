//! WorkerIo + MessageChannel + Worker runtime benchmarks:
//! - Fiber spawn / dispatch / await and Io.Group fan-out
//! - WorkerIo.workerCall detached round-trips
//! - MessageChannel ring fast path, batch drain, and overflow spill/drain
//! - Cross-thread ui.Worker RPC round-trips (Threaded and WorkerIo fiber)
//! - Zero-copy SharedBytes + Transfer(OwnedBytes) round-trips

const std = @import("std");
const Io = std.Io;
const ui = @import("ui");
const WorkerIo = ui.WorkerIo;
const harness = @import("../harness.zig");

const RuntimeState = struct {
    allocator: std.mem.Allocator,
    io: Io,
    worker_io: WorkerIo = undefined,
    initialized: bool = false,

    fn init(allocator: std.mem.Allocator, io: Io) !RuntimeState {
        return .{ .allocator = allocator, .io = io };
    }

    fn initInPlace(self: *RuntimeState) !void {
        try self.worker_io.initInPlace(self.allocator, self.io, .{});
        self.initialized = true;
    }

    fn deinit(self: *RuntimeState) void {
        if (self.initialized) {
            self.worker_io.deinit();
            self.initialized = false;
        }
    }
};

fn addOne(x: u64) u64 {
    return x + 1;
}

fn fiberSpawnAwaitStep(state: *RuntimeState, index: usize) !void {
    const serial = state.worker_io.io();
    var acc: u64 = @intCast(index);
    for (0..1000) |_| {
        var f = try serial.concurrent(addOne, .{acc});
        acc = f.await(serial);
    }
    if (acc != @as(u64, @intCast(index)) + 1000) return error.BadSum;
}

fn groupFanOutStep(state: *RuntimeState, index: usize) !void {
    const serial = state.worker_io.io();
    const Counter = struct {
        value: u64,
        fn inc(self: *@This()) void {
            self.value += 1;
        }
    };
    var counter: Counter = .{ .value = @intCast(index) };
    var group: Io.Group = .init;
    defer group.cancel(serial);
    for (0..64) |_| {
        for (0..16) |_| {
            try group.concurrent(serial, Counter.inc, .{&counter});
        }
        try group.await(serial);
    }
    if (counter.value != @as(u64, @intCast(index)) + 1024) return error.BadCount;
}

fn timersScheduleCancelStep(state: *RuntimeState, _: usize) !void {
    const serial = state.worker_io.io();
    const Probe = struct {
        fn sleep(io: Io, seconds: i64) Io.Cancelable!void {
            try io.sleep(.fromSeconds(seconds), .awake);
        }
    };
    var group: Io.Group = .init;
    defer group.cancel(serial);
    for (0..64) |_| {
        for (0..16) |i| {
            try group.concurrent(serial, Probe.sleep, .{ serial, @as(i64, @intCast(60 + i)) });
        }
        for (0..16) |_| {
            if (!state.worker_io.dispatch()) return error.ExpectedTask;
        }
        group.cancel(serial);
    }
}

fn sleepFibers256CancelStep(state: *RuntimeState, _: usize) !void {
    const serial = state.worker_io.io();
    const Probe = struct {
        fn sleep(io: Io, seconds: i64) Io.Cancelable!void {
            try io.sleep(.fromSeconds(seconds), .awake);
        }
    };
    var group: Io.Group = .init;
    defer group.cancel(serial);
    for (0..256) |i| {
        try group.concurrent(serial, Probe.sleep, .{ serial, @as(i64, @intCast(60 + (i % 16))) });
    }
    for (0..256) |_| {
        if (!state.worker_io.dispatch()) return error.ExpectedTask;
    }
    group.cancel(serial);
}

const TimerScaleState = struct {
    const count: usize = 10_000;
    const Clock = struct {
        var now_ns: i96 = 1_000_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
    };

    allocator: std.mem.Allocator,
    vtable: Io.VTable,
    worker_io: WorkerIo = undefined,
    timers: []WorkerIo.Timer,
    churn_timers: []WorkerIo.Timer,
    fired: usize = 0,
    initialized: bool = false,

    fn onFire(ctx: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.fired += 1;
    }

    fn init(allocator: std.mem.Allocator, backing: Io) !TimerScaleState {
        Clock.now_ns = 1_000_000_000;
        var vtable = backing.vtable.*;
        vtable.now = Clock.now;
        const timers = try allocator.alloc(WorkerIo.Timer, count);
        errdefer allocator.free(timers);
        @memset(timers, .{});
        const churn_timers = try allocator.alloc(WorkerIo.Timer, count);
        errdefer allocator.free(churn_timers);
        @memset(churn_timers, .{});
        return .{
            .allocator = allocator,
            .vtable = vtable,
            .timers = timers,
            .churn_timers = churn_timers,
        };
    }

    fn initInPlace(self: *TimerScaleState, backing: Io) !void {
        const backend: Io = .{ .userdata = backing.userdata, .vtable = &self.vtable };
        try self.worker_io.initInPlace(self.allocator, backend, .{});
        self.initialized = true;
    }

    fn armChurnBackground(self: *TimerScaleState) !void {
        const serial = self.worker_io.io();
        const base = Clock.now_ns;
        for (self.churn_timers, 0..) |*timer, i| {
            const delay_ns = @as(i96, @intCast(60_000 + (i % 60_000))) * std.time.ns_per_ms;
            try timer.startWithNow(serial, base + delay_ns, base, self, onFire);
        }
    }

    fn disarmAll(self: *TimerScaleState) void {
        for (self.timers) |*timer| _ = timer.cancel();
        for (self.churn_timers) |*timer| _ = timer.cancel();
    }

    fn deinit(self: *TimerScaleState) void {
        if (self.initialized) {
            self.disarmAll();
            self.worker_io.deinit();
            self.initialized = false;
        }
        self.allocator.free(self.churn_timers);
        self.allocator.free(self.timers);
    }
};

fn timers10kStartCancelStep(state: *TimerScaleState, _: usize) !void {
    const serial = state.worker_io.io();
    const base = TimerScaleState.Clock.now_ns;
    for (state.timers, 0..) |*timer, i| {
        const delay_ns = @as(i96, @intCast((i % 60_000) + 1)) * std.time.ns_per_ms;
        try timer.startWithNow(serial, base + delay_ns, base, state, TimerScaleState.onFire);
    }
    for (state.timers) |*timer| {
        if (!timer.cancel()) return error.ExpectedTimer;
    }
}

fn timers10kStartFireStep(state: *TimerScaleState, _: usize) !void {
    const serial = state.worker_io.io();
    const base = TimerScaleState.Clock.now_ns;
    state.fired = 0;
    for (state.timers, 0..) |*timer, i| {
        const delay_ns = @as(i96, @intCast((i % 10_000) + 1)) * std.time.ns_per_ms;
        try timer.startWithNow(serial, base + delay_ns, base, state, TimerScaleState.onFire);
    }
    TimerScaleState.Clock.now_ns = base + 10_001 * std.time.ns_per_ms;
    _ = state.worker_io.nextTimeoutMs(-1);
    if (state.fired != TimerScaleState.count) return error.BadFireCount;
}

fn timers10kSteadyChurnStep(state: *TimerScaleState, _: usize) !void {
    const serial = state.worker_io.io();
    const base = TimerScaleState.Clock.now_ns;
    for (state.churn_timers, 0..) |*timer, i| {
        if (!timer.cancel()) return error.ExpectedTimer;
        const delay_ns = @as(i96, @intCast(60_000 + ((i * 37) % 60_000))) * std.time.ns_per_ms;
        try timer.startWithNow(serial, base + delay_ns, base, state, TimerScaleState.onFire);
        if ((i & 63) == 0) {
            _ = state.worker_io.hasReady();
            _ = state.worker_io.nextTimeoutMs(100);
        }
    }
}

fn workerCallStep(state: *RuntimeState, index: usize) !void {
    const Probe = struct {
        fn work(v: u64) u64 {
            return v +% 1;
        }
        fn run(serial: Io, start: u64) u64 {
            var acc = start;
            for (0..500) |_| {
                acc = WorkerIo.workerCall(serial, work, .{acc});
            }
            return acc;
        }
    };
    const start: u64 = @intCast(index);
    const result = state.worker_io.run(Probe.run, .{ state.worker_io.io(), start });
    if (result != start + 500) return error.BadWorkerResult;
}

const U64Channel = ui.SymmetricMessageChannel(u64, .{ .capacity = 64 });

const ChannelState = struct {
    io: Io,
    channel: *U64Channel,

    fn init(allocator: std.mem.Allocator, io: Io) !ChannelState {
        return .{
            .io = io,
            .channel = try U64Channel.create(allocator),
        };
    }

    fn deinit(self: *ChannelState) void {
        self.channel.destroy(self.io);
    }
};

fn channelRingStep(state: *ChannelState, index: usize) !void {
    var tx = state.channel.port1();
    var rx = state.channel.port2();
    var sum: u64 = 0;
    const base: u64 = @intCast(index);
    // 10000 messages in 64-item bursts (fits inside ring without overflow).
    var sent: usize = 0;
    while (sent < 10_000) {
        const chunk = @min(@as(usize, 64), 10_000 - sent);
        for (0..chunk) |i| {
            try tx.postMessage(state.io, base + sent + i);
        }
        for (0..chunk) |_| {
            const v = (try rx.tryReceive(state.io)) orelse return error.MissingMessage;
            sum +%= v;
        }
        sent += chunk;
    }
    std.mem.doNotOptimizeAway(sum);
}

fn channelBatchStep(state: *ChannelState, index: usize) !void {
    var tx = state.channel.port1();
    var rx = state.channel.port2();
    var buf: [64]u64 = undefined;
    var sum: u64 = 0;
    const base: u64 = @intCast(index);
    var sent: usize = 0;
    while (sent < 10_000) {
        const chunk = @min(@as(usize, 64), 10_000 - sent);
        for (0..chunk) |i| {
            try tx.postMessage(state.io, base + sent + i);
        }
        var got: usize = 0;
        while (got < chunk) {
            const n = try rx.receiveBatch(state.io, buf[0 .. chunk - got]);
            for (buf[0..n]) |v| sum +%= v;
            got += n;
        }
        sent += chunk;
    }
    std.mem.doNotOptimizeAway(sum);
}

fn channelOverflowStep(state: *ChannelState, index: usize) !void {
    var tx = state.channel.port1();
    var rx = state.channel.port2();
    var sum: u64 = 0;
    const base: u64 = @intCast(index);
    // 10 bursts of 200 messages (capacity is 64 -> 136 overflow items per burst).
    for (0..10) |round| {
        for (0..200) |i| {
            try tx.postMessage(state.io, base + round * 200 + i);
        }
        for (0..200) |_| {
            const v = try rx.receive(state.io);
            sum +%= v;
        }
    }
    std.mem.doNotOptimizeAway(sum);
}

const EchoWorker = ui.Worker(u64, u64, .{ .capacity = 64 });

const EchoHooks = struct {
    pub const State = struct {
        io: Io,
        port: EchoWorker.ParentPort,
    };

    pub fn setup(state: *State, _: void, io: Io, parent_port: EchoWorker.ParentPort) void {
        state.* = .{ .io = io, .port = parent_port };
    }

    pub fn run(state: *State) void {
        while (true) {
            const value = state.port.receive(state.io) catch break;
            state.port.postMessage(state.io, value +% 1) catch break;
        }
    }
};

const WorkerRpcState = struct {
    io: Io,
    worker: *EchoWorker,
    main_worker_io: WorkerIo = undefined,
    initialized: bool = false,

    fn init(allocator: std.mem.Allocator, io: Io) !WorkerRpcState {
        const worker = try EchoWorker.start(EchoHooks, allocator, io, {});
        return .{ .io = io, .worker = worker };
    }

    fn initMainWorkerIo(self: *WorkerRpcState, allocator: std.mem.Allocator) !void {
        try self.main_worker_io.initInPlace(allocator, self.io, .{});
        self.initialized = true;
    }

    fn deinit(self: *WorkerRpcState) void {
        self.worker.terminate(self.io);
        if (self.initialized) {
            self.main_worker_io.deinit();
            self.initialized = false;
        }
    }
};

fn workerRpcThreadedStep(state: *WorkerRpcState, index: usize) !void {
    var acc: u64 = @intCast(index);
    for (0..500) |_| {
        try state.worker.postMessage(state.io, acc);
        acc = try state.worker.receive(state.io);
    }
    if (acc != @as(u64, @intCast(index)) + 500) return error.BadReply;
}

fn workerRpcFiberStep(state: *WorkerRpcState, index: usize) !void {
    const Runner = struct {
        fn run(worker: *EchoWorker, serial: Io, start: u64) !u64 {
            var acc = start;
            for (0..500) |_| {
                try worker.postMessage(serial, acc);
                acc = try worker.receive(serial);
            }
            return acc;
        }
    };
    const start: u64 = @intCast(index);
    const acc = try state.main_worker_io.run(Runner.run, .{ state.worker, state.main_worker_io.io(), start });
    if (acc != start + 500) return error.BadReply;
}

const PayloadRequest = struct {
    shared: ui.SharedBytes,
};

const PayloadReply = struct {
    transfer: ui.Transfer(ui.OwnedBytes),
    checksum: u64,

    pub fn deinit(self: *PayloadReply) void {
        self.transfer.deinitSelf();
    }
};

const PayloadWorker = ui.Worker(PayloadRequest, PayloadReply, .{ .capacity = 32 });

const PayloadHooks = struct {
    pub const State = struct {
        allocator: std.mem.Allocator,
        io: Io,
        port: PayloadWorker.ParentPort,
    };

    pub fn setup(state: *State, allocator: std.mem.Allocator, io: Io, parent_port: PayloadWorker.ParentPort) void {
        state.* = .{ .allocator = allocator, .io = io, .port = parent_port };
    }

    pub fn run(state: *State) void {
        while (true) {
            var req = state.port.receive(state.io) catch break;
            defer req.shared.release();
            const data = req.shared.slice();
            var sum: u64 = 0;
            for (data) |b| sum +%= b;
            const out = ui.OwnedBytes.dupe(state.allocator, data[0..@min(data.len, 64)]) catch break;
            var tx = ui.Transfer(ui.OwnedBytes).init(out);
            errdefer tx.deinitSelf();
            state.port.postMessage(state.io, .{ .transfer = tx.move(), .checksum = sum }) catch break;
        }
    }
};

const PayloadRpcState = struct {
    allocator: std.mem.Allocator,
    io: Io,
    worker: *PayloadWorker,
    shared: ui.SharedBytes,

    fn init(allocator: std.mem.Allocator, io: Io) !PayloadRpcState {
        var bytes: [4096]u8 = undefined;
        for (&bytes, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);
        var shared = try ui.SharedBytes.dupe(allocator, &bytes);
        errdefer shared.release();
        const worker = try PayloadWorker.start(PayloadHooks, allocator, io, allocator);
        return .{
            .allocator = allocator,
            .io = io,
            .worker = worker,
            .shared = shared,
        };
    }

    fn deinit(self: *PayloadRpcState) void {
        self.worker.terminate(self.io);
        self.shared.release();
    }
};

fn payloadRpcStep(state: *PayloadRpcState, _: usize) !void {
    var total: u64 = 0;
    for (0..250) |_| {
        try state.worker.postMessage(state.io, .{ .shared = state.shared.retain() });
        var reply = try state.worker.receive(state.io);
        var owned = reply.transfer.take();
        defer owned.deinit();
        total +%= reply.checksum +% owned.items()[0];
    }
    std.mem.doNotOptimizeAway(total);
}

pub const scenario = harness.Scenario{
    .name = "runtime",
    .description = "WorkerIo fibers, workerCall, MessageChannel, and cross-thread Worker RPC",
    .run = run,
};

fn run(ctx: *harness.Context) !void {
    // Use harness_allocator (GPA/SMP) for realistic runtime allocation behavior
    // while still honoring CountingAllocator when --allocated is requested.
    var counting = harness.CountingAllocator{ .child = ctx.harness_allocator };
    const alloc = if (ctx.allocated) counting.allocator() else ctx.harness_allocator;
    const saved_counting = ctx.counting;
    if (ctx.allocated) ctx.counting = &counting;
    defer ctx.counting = saved_counting;

    {
        var state = try RuntimeState.init(alloc, ctx.io);
        try state.initInPlace();
        defer state.deinit();
        try ctx.measure("runtime: 1000 fibers spawn+await", &state, fiberSpawnAwaitStep);
        try ctx.measure("runtime: 1024 group tasks fan-out/join", &state, groupFanOutStep);
        try ctx.measure("runtime: 1024 timers schedule+cancel", &state, timersScheduleCancelStep);
        try ctx.measure("runtime: 256 concurrent sleep fibers cancel", &state, sleepFibers256CancelStep);
        try ctx.measure("runtime: 500 workerCall round-trips", &state, workerCallStep);
    }

    {
        var state = try TimerScaleState.init(alloc, ctx.io);
        try state.initInPlace(ctx.io);
        defer state.deinit();
        try ctx.measure("runtime: 10000 timers start+cancel", &state, timers10kStartCancelStep);
        try ctx.measure("runtime: 10000 timers start+fire", &state, timers10kStartFireStep);
        try state.armChurnBackground();
        try ctx.measure("runtime: 10000 timers steady-state churn", &state, timers10kSteadyChurnStep);
    }

    {
        var state = try ChannelState.init(alloc, ctx.io);
        defer state.deinit();
        try ctx.measure("runtime: MessageChannel 10000 post+tryReceive", &state, channelRingStep);
        try ctx.measure("runtime: MessageChannel 10000 post+receiveBatch(64)", &state, channelBatchStep);
        try ctx.measure("runtime: MessageChannel 2000 overflow post+receive", &state, channelOverflowStep);
    }

    {
        var state = try WorkerRpcState.init(alloc, ctx.io);
        try state.initMainWorkerIo(alloc);
        defer state.deinit();
        try ctx.measure("runtime: Worker 500 RPC (Threaded -> WorkerIo)", &state, workerRpcThreadedStep);
        try ctx.measure("runtime: Worker 500 RPC (WorkerIo -> WorkerIo)", &state, workerRpcFiberStep);
    }

    {
        var state = try PayloadRpcState.init(alloc, ctx.io);
        defer state.deinit();
        try ctx.measure("runtime: Worker 250 SharedBytes+Transfer RPC", &state, payloadRpcStep);
    }
}
