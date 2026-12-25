const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const WorkerIo = @import("ui").WorkerIo;

test "WorkerIo clocks use the injected backend without scheduling work" {
    const Backend = struct {
        fn now(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(switch (clock) {
                .real => 12_000_000,
                .awake => 34_000_000,
                else => 0,
            });
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.now = Backend.now;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };
    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();

    const io = runtime.io();
    try std.testing.expectEqual(@as(i64, 12), Io.Timestamp.now(io, .real).toMilliseconds());
    try std.testing.expectEqual(@as(i64, 34), Io.Timestamp.now(io, .awake).toMilliseconds());
    try std.testing.expect(!runtime.hasReady());
}

test "WorkerIo nested save RPC and timer keep the same owner thread" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Model = struct {
        thread: std.Thread.Id,
        phase: u8 = 0,
        edit_ready: Io.Event = .unset,

        fn participate(self: *@This(), serial: Io) !void {
            try std.testing.expectEqual(self.thread, std.Thread.getCurrentId());
            self.phase = 1;
            try self.edit_ready.wait(serial);
            try std.testing.expectEqual(self.thread, std.Thread.getCurrentId());
            try std.testing.expectEqual(@as(u8, 2), self.phase);
            self.phase = 3;
        }

        fn receiveEdit(self: *@This(), serial: Io) !void {
            try std.testing.expectEqual(self.thread, std.Thread.getCurrentId());
            try std.testing.expectEqual(@as(u8, 1), self.phase);
            try serial.sleep(.fromMilliseconds(1), .awake);
            try std.testing.expectEqual(self.thread, std.Thread.getCurrentId());
            self.phase = 2;
            self.edit_ready.set(serial);
        }
    };
    var model: Model = .{ .thread = std.Thread.getCurrentId() };
    var save = try io.concurrent(Model.participate, .{ &model, io });
    defer save.cancel(io) catch {};
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectEqual(@as(u8, 1), model.phase);
    var edit = try io.concurrent(Model.receiveEdit, .{ &model, io });
    defer edit.cancel(io) catch {};
    try save.await(io);
    try edit.await(io);
    try std.testing.expectEqual(@as(u8, 3), model.phase);
}

test "WorkerIo cancelCurrentTasks returns before joining and leaves later tasks runnable" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    var group: Io.Group = .init;
    defer group.cancel(io);
    const Task = struct {
        fn run(serial: Io, canceled: *?bool) Io.Cancelable!void {
            errdefer canceled.* = true;
            try serial.checkCancel();
            canceled.* = false;
        }
    };
    var first: ?bool = null;
    var second: ?bool = null;
    try group.concurrent(io, Task.run, .{ io, &first });
    WorkerIo.cancelCurrentTasks(io, &group);
    try std.testing.expect(first == null);
    try group.concurrent(io, Task.run, .{ io, &second });
    try group.await(io);
    try std.testing.expectEqual(true, first.?);
    try std.testing.expectEqual(false, second.?);
}

test "WorkerIo cancellation interrupts a suspended timer and groups join" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        fn timer(serial: Io) Io.Cancelable!void {
            try serial.sleep(.fromSeconds(60), .awake);
        }
        fn increment(serial: Io, counter: *usize) Io.Cancelable!void {
            try serial.sleep(.fromMilliseconds(1), .awake);
            counter.* += 1;
        }
    };
    var future = try io.concurrent(Probe.timer, .{io});
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectError(error.Canceled, future.cancel(io));
    var counter: usize = 0;
    var group: Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Probe.increment, .{ io, &counter });
    try group.concurrent(io, Probe.increment, .{ io, &counter });
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 2), counter);
}

test "WorkerIo group cancellation after completion but before resumption is safe" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        fn child() Io.Cancelable!void {}
        fn parent(serial: Io) !void {
            var group: Io.Group = .init;
            defer group.cancel(serial);
            try group.concurrent(serial, child, .{});
            try group.await(serial);
        }
    };
    var parent = try io.concurrent(Probe.parent, .{io});
    defer parent.cancel(io) catch {};
    // Parent suspends on the group, then the child completes and destroys
    // the group state. The parent is runnable but has not resumed yet.
    try std.testing.expect(runtime.dispatch());
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectError(error.Canceled, parent.cancel(io));
}

test "WorkerIo awaits a nested future and joins worker file I/O" {
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        fn child(serial: Io, dir: Io.Dir, thread: std.Thread.Id) !void {
            try std.testing.expectEqual(thread, std.Thread.getCurrentId());
            try dir.writeFile(serial, .{ .sub_path = "edit.txt", .data = "modified" });
            try std.testing.expectEqual(thread, std.Thread.getCurrentId());
        }
        fn parent(serial: Io, dir: Io.Dir, thread: std.Thread.Id) !void {
            var future = serial.async(child, .{ serial, dir, thread });
            defer future.cancel(serial) catch {};
            try future.await(serial);
            try std.testing.expectEqual(thread, std.Thread.getCurrentId());
        }
    };
    try runtime.run(Probe.parent, .{ io, temp.dir, std.Thread.getCurrentId() });
    const value = try temp.dir.readFileAlloc(std.testing.io, "edit.txt", std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualStrings("modified", value);
}

test "WorkerIo native wake remains ready when dispatching one task at a time" {
    const WakeProbe = struct {
        signals: std.atomic.Value(usize) = .init(0),
        fn notify(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = self.signals.fetchAdd(1, .monotonic);
        }
        fn task(count: *usize) void {
            count.* += 1;
        }
    };
    var wake: WakeProbe = .{};
    var runtime: WorkerIo = undefined;
    try runtime.initInPlace(std.testing.allocator, std.testing.io, .{
        .wake = .{ .context = &wake, .notify = WakeProbe.notify },
    });
    defer runtime.deinit();
    const io = runtime.io();
    var count: usize = 0;
    var first = try io.concurrent(WakeProbe.task, .{&count});
    defer first.cancel(io);
    var second = try io.concurrent(WakeProbe.task, .{&count});
    defer second.cancel(io);
    wake.signals.store(0, .monotonic);
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expect(wake.signals.load(.monotonic) != 0);
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expect(!runtime.dispatch());
    first.await(io);
    second.await(io);
}

test "WorkerIo accepts a worker completion without moving owner execution" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        editor_thread: std.Thread.Id,
        began: Io.Event = .unset,
        returned: Io.Event = .unset,
        worker_thread: ?std.Thread.Id = null,

        fn editor(self: *@This(), serial: Io) !void {
            try std.testing.expectEqual(self.editor_thread, std.Thread.getCurrentId());
            self.began.set(serial);
            try self.returned.wait(serial);
            try std.testing.expectEqual(self.editor_thread, std.Thread.getCurrentId());
            try std.testing.expect(self.worker_thread.? != self.editor_thread);
        }

        fn worker(self: *@This(), worker_io: Io) Io.Cancelable!void {
            try self.began.wait(worker_io);
            self.worker_thread = std.Thread.getCurrentId();
            self.returned.set(worker_io);
        }
    };
    var probe: Probe = .{ .editor_thread = std.Thread.getCurrentId() };
    var worker = try std.testing.io.concurrent(Probe.worker, .{ &probe, std.testing.io });
    defer worker.cancel(std.testing.io) catch {};
    try runtime.run(Probe.editor, .{ &probe, io });
    try worker.await(std.testing.io);
}

test "WorkerIo root can select a result while sibling fibers are pending" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Result = union(enum) { fast: Io.Cancelable!u32, slow: Io.Cancelable!u32 };
    var buffer: [2]Result = undefined;
    var selection = Io.Select(Result).init(io, &buffer);
    defer selection.cancelDiscard();
    const Probe = struct {
        fn result(serial: Io, duration: Io.Duration, value: u32) Io.Cancelable!u32 {
            try serial.sleep(duration, .awake);
            return value;
        }
    };
    try selection.concurrent(.slow, Probe.result, .{ io, Io.Duration.fromSeconds(60), @as(u32, 1) });
    try selection.concurrent(.fast, Probe.result, .{ io, Io.Duration.fromMilliseconds(1), @as(u32, 42) });
    switch (try selection.await()) {
        .fast => |value| try std.testing.expectEqual(@as(u32, 42), try value),
        .slow => return error.SlowTaskCompletedFirst,
    }
}

test "WorkerIo detached jobs run on the backing pool and resume the owner" {
    var first = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer first.deinit();
    var second = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer second.deinit();
    const Probe = struct {
        fn detached(worker: Io) !std.Thread.Id {
            try worker.sleep(.fromMilliseconds(1), .awake);
            return std.Thread.getCurrentId();
        }
        fn editor(serial: Io) !std.Thread.Id {
            const owner = std.Thread.getCurrentId();
            const worker = WorkerIo.backingIo(serial);
            try std.testing.expect(worker.vtable != serial.vtable);
            const id = try WorkerIo.workerCall(serial, detached, .{worker});
            try std.testing.expect(owner != id);
            try std.testing.expectEqual(owner, std.Thread.getCurrentId());
            return owner;
        }
    };
    const a = first.io();
    const b = second.io();
    var f = try a.concurrent(Probe.editor, .{a});
    defer _ = f.cancel(a) catch 0;
    var g = try b.concurrent(Probe.editor, .{b});
    defer _ = g.cancel(b) catch 0;
    try std.testing.expect(first.dispatch());
    try std.testing.expect(second.dispatch());
    try std.testing.expectEqual(std.Thread.getCurrentId(), try f.await(a));
    try std.testing.expectEqual(std.Thread.getCurrentId(), try g.await(b));
}

test "WorkerIo repeatedly suspends and resumes after detached calls" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const Probe = struct {
        fn increment(value: u64) u64 {
            return value + 1;
        }
        fn run(serial: Io, start: u64) u64 {
            var value = start;
            for (0..500) |_| {
                value = WorkerIo.workerCall(serial, increment, .{value});
            }
            return value;
        }
    };
    for (0..4) |i| {
        const start: u64 = @intCast(i);
        try std.testing.expectEqual(start + 500, runtime.run(Probe.run, .{ runtime.io(), start }));
    }
}

test "WorkerIo fibers support allocator stack tracing" {
    const Probe = struct {
        fn allocate(allocator: std.mem.Allocator) !void {
            const memory = try allocator.alloc(u8, 33);
            defer allocator.free(memory);
            @memset(memory, 42);
            try std.testing.expectEqual(@as(u8, 42), memory[0]);
        }
    };
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    try runtime.run(Probe.allocate, .{std.testing.allocator});
}

test "WorkerIo fibers have native-thread stack capacity across suspension" {
    const Probe = struct {
        noinline fn run(serial: Io) !void {
            // Model a service call chain exceeding the old 1 MiB reserve,
            // including Windows' large native path buffers. Force the pages
            // to be touched and keep them live across a worker-backed wait.
            var buffer: [2 * 1024 * 1024]u8 = undefined;
            @memset(&buffer, 0x5a);
            std.mem.doNotOptimizeAway(&buffer);
            try serial.sleep(.fromMilliseconds(1), .awake);
            std.mem.doNotOptimizeAway(&buffer);
            try std.testing.expectEqual(@as(u8, 0x5a), buffer[0]);
            try std.testing.expectEqual(@as(u8, 0x5a), buffer[buffer.len - 1]);
        }
    };
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    try runtime.run(Probe.run, .{runtime.io()});
}

test "WorkerIo resumes a fiber with its callee-saved registers intact" {
    // The context switch clobbers the callee-saved register set. It must run
    // at the switch site so the compiler spills the owning fiber's live values
    // to that fiber's stack; a noinline wrapper hides the clobbers and resumes
    // the fiber with the other context's registers.
    if (builtin.cpu.arch != .aarch64 and builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    const Probe = struct {
        fn detached(worker: Io) !void {
            try worker.sleep(.fromMilliseconds(1), .awake);
        }
        fn editor(serial: Io) !void {
            const worker = WorkerIo.backingIo(serial);
            const canary: u64 = 0x5a5a_1234_dead_beef;
            var observed: u64 = 0;
            switch (builtin.cpu.arch) {
                .aarch64 => {
                    asm volatile ("mov x24, %[value]"
                        :
                        : [value] "r" (canary),
                        : .{ .x24 = true });
                    try WorkerIo.workerCall(serial, detached, .{worker});
                    asm volatile ("mov %[result], x24"
                        : [result] "=r" (observed),
                        :
                        : .{ .x24 = true });
                },
                .x86_64 => {
                    asm volatile ("movq %[value], %%r12"
                        :
                        : [value] "r" (canary),
                        : .{ .r12 = true });
                    try WorkerIo.workerCall(serial, detached, .{worker});
                    asm volatile ("movq %%r12, %[result]"
                        : [result] "=r" (observed),
                        :
                        : .{ .r12 = true });
                },
                else => unreachable,
            }
            try std.testing.expectEqual(canary, observed);
        }
    };
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    try runtime.run(Probe.editor, .{runtime.io()});
}

test "WorkerIo.Thread runs setup, root fiber, and teardown on a dedicated OS thread" {
    const Context = struct {
        backing: Io,
        stop_event: Io.Event = .unset,
        setup_thread: u64 = 0,
        run_thread: u64 = 0,
        teardown_thread: u64 = 0,
        was_worker_io: bool = false,
        was_in_fiber: bool = false,
        detached_thread: u64 = 0,

        fn requestStop(self: *@This()) void {
            self.stop_event.set(self.backing);
        }
    };
    const Hooks = struct {
        pub const State = struct {
            ctx: *Context,
            io: Io,
            scratch: []u8,
        };

        pub fn setup(state: *State, ctx: *Context, io: Io) !void {
            const scratch = try std.testing.allocator.alloc(u8, 16);
            state.* = .{ .ctx = ctx, .io = io, .scratch = scratch };
            ctx.setup_thread = @intCast(std.Thread.getCurrentId());
            ctx.was_worker_io = WorkerIo.isWorkerIo(io);
        }

        fn detached() u64 {
            return @intCast(std.Thread.getCurrentId());
        }

        pub fn run(state: *State) void {
            state.ctx.run_thread = @intCast(std.Thread.getCurrentId());
            state.ctx.was_in_fiber = WorkerIo.inFiber(state.io);
            state.ctx.detached_thread = WorkerIo.workerCall(state.io, detached, .{});
            state.ctx.stop_event.wait(state.io) catch {};
        }

        pub fn teardown(state: *State) void {
            state.ctx.teardown_thread = @intCast(std.Thread.getCurrentId());
            std.testing.allocator.free(state.scratch);
        }
    };

    var ctx: Context = .{ .backing = std.testing.io };
    var thread = try WorkerIo.Thread.start(Hooks, std.testing.allocator, std.testing.io, &ctx);
    try std.testing.expect(thread.isRunning());
    const main_tid: u64 = @intCast(std.Thread.getCurrentId());
    try std.testing.expect(thread.threadId() != 0);
    try std.testing.expect(thread.threadId() != main_tid);
    try std.testing.expectEqual(thread.threadId(), ctx.setup_thread);
    try std.testing.expect(ctx.was_worker_io);

    thread.stop(&ctx, Context.requestStop);
    try std.testing.expect(!thread.isRunning());
    try std.testing.expectEqual(thread.threadId(), ctx.run_thread);
    try std.testing.expectEqual(thread.threadId(), ctx.teardown_thread);
    try std.testing.expect(ctx.was_in_fiber);
    try std.testing.expect(ctx.detached_thread != 0);
    try std.testing.expect(ctx.detached_thread != thread.threadId());
}

test "WorkerIo.Thread cleans up and propagates setup errors" {
    const Hooks = struct {
        pub const State = struct {};

        pub fn setup(_: *State, _: void, _: Io) error{SetupBoom}!void {
            return error.SetupBoom;
        }

        pub fn run(_: *State) void {
            unreachable;
        }

        pub fn teardown(_: *State) void {
            unreachable;
        }
    };

    try std.testing.expectError(
        error.SetupBoom,
        WorkerIo.Thread.start(Hooks, std.testing.allocator, std.testing.io, {}),
    );
}

test "WorkerIo group.cancel preserves caller fiber pending cancelation" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        fn sleeper(serial: Io) Io.Cancelable!void {
            try serial.sleep(.fromSeconds(60), .awake);
        }

        fn parentAfterRecancel(serial: Io) !void {
            var group: Io.Group = .init;
            defer group.cancel(serial);
            try group.concurrent(serial, sleeper, .{serial});
            // Suspend until canceled by the caller, then re-arm cancelation
            // before calling group.cancel. group.cancel must not swallow it.
            serial.sleep(.fromSeconds(60), .awake) catch |err| switch (err) {
                error.Canceled => {
                    serial.recancel();
                    group.cancel(serial);
                    try std.testing.expectError(error.Canceled, serial.checkCancel());
                    return;
                },
            };
            return error.ExpectedCancel;
        }

        fn parentCanceledDuringGroupCancel(serial: Io, release_child: *Io.Event) !void {
            const Child = struct {
                fn uncancelableWait(child_io: Io, ev: *Io.Event) Io.Cancelable!void {
                    ev.waitUncancelable(child_io);
                }
            };
            var group: Io.Group = .init;
            try group.concurrent(serial, Child.uncancelableWait, .{ serial, release_child });
            // Parent suspends inside group.cancel while child waits on release_child.
            group.cancel(serial);
            // Caller canceled parent while it was suspended in group.cancel.
            try std.testing.expectError(error.Canceled, serial.checkCancel());
        }
    };

    var first = try io.concurrent(Probe.parentAfterRecancel, .{io});
    try std.testing.expect(runtime.dispatch()); // parent starts and suspends on sleep
    try std.testing.expect(runtime.dispatch()); // group sleeper starts and suspends
    try first.cancel(io);

    var release_child: Io.Event = .unset;
    var second = try io.concurrent(Probe.parentCanceledDuringGroupCancel, .{ io, &release_child });
    try std.testing.expect(runtime.dispatch()); // parent enters group.cancel and suspends
    try std.testing.expect(runtime.dispatch()); // child enters waitUncancelable and suspends
    var trigger = try io.concurrent(struct {
        fn setLater(serial: Io, ev: *Io.Event) !void {
            try serial.sleep(.fromMilliseconds(5), .awake);
            ev.set(serial);
        }
    }.setLater, .{ io, &release_child });
    defer trigger.cancel(io) catch {};
    try second.cancel(io);
    try trigger.await(io);
}

test "WorkerIo awaitTask does not double-deliver cancelation acknowledged by child" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        fn cancelableChild(serial: Io) Io.Cancelable!void {
            try serial.sleep(.fromSeconds(60), .awake);
        }

        fn uncancelableChild(serial: Io) !u32 {
            const old = serial.swapCancelProtection(.blocked);
            defer _ = serial.swapCancelProtection(old);
            try serial.sleep(.fromMilliseconds(5), .awake);
            return 42;
        }

        fn parentAcknowledged(serial: Io) !void {
            var child = try serial.concurrent(cancelableChild, .{serial});
            defer child.cancel(serial) catch {};
            child.await(serial) catch |err| switch (err) {
                error.Canceled => {
                    // Child already acknowledged cancelation; parent must not
                    // observe a second error.Canceled here, yet recancel() must work.
                    try serial.checkCancel();
                    serial.recancel();
                    try std.testing.expectError(error.Canceled, serial.checkCancel());
                    return;
                },
            };
            return error.ExpectedCancel;
        }

        fn parentUnacknowledged(serial: Io) !void {
            var child = try serial.concurrent(uncancelableChild, .{serial});
            defer _ = child.cancel(serial) catch 0;
            const value = try child.await(serial);
            try std.testing.expectEqual(@as(u32, 42), value);
            // Child did not acknowledge cancelation; parent must still observe it.
            try std.testing.expectError(error.Canceled, serial.checkCancel());
        }
    };

    var ack = try io.concurrent(Probe.parentAcknowledged, .{io});
    try std.testing.expect(runtime.dispatch()); // parent spawns child and awaits
    try std.testing.expect(runtime.dispatch()); // child suspends on sleep
    try ack.cancel(io);

    var unack = try io.concurrent(Probe.parentUnacknowledged, .{io});
    try std.testing.expect(runtime.dispatch()); // parent spawns child and awaits
    try std.testing.expect(runtime.dispatch()); // child blocks cancel protection and sleeps
    try unack.cancel(io);
}

test "WorkerIo cancelTask preserves caller fiber pending cancelation" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        fn sleeper(serial: Io) Io.Cancelable!void {
            try serial.sleep(.fromSeconds(60), .awake);
        }
        fn parent(serial: Io) !void {
            var child = try serial.concurrent(sleeper, .{serial});
            defer child.cancel(serial) catch {};
            serial.sleep(.fromSeconds(60), .awake) catch |err| switch (err) {
                error.Canceled => {
                    serial.recancel();
                    try std.testing.expectError(error.Canceled, child.cancel(serial));
                    try std.testing.expectError(error.Canceled, serial.checkCancel());
                    return;
                },
            };
            return error.ExpectedCancel;
        }
    };
    var parent = try io.concurrent(Probe.parent, .{io});
    try std.testing.expect(runtime.dispatch()); // parent starts and suspends on sleep
    try std.testing.expect(runtime.dispatch()); // child starts and suspends on sleep
    try parent.cancel(io);
}

test "WorkerIo cancelUnstarted removes a queued future without yielding" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        ran: bool = false,
        fn queued(self: *@This()) anyerror!u8 {
            self.ran = true;
            return 7;
        }
    };
    var probe: Probe = .{};
    var future = try io.concurrent(Probe.queued, .{&probe});
    try std.testing.expect(runtime.hasReady());
    try std.testing.expect(WorkerIo.cancelUnstarted(io, &future, error.Canceled));
    try std.testing.expectError(error.Canceled, future.cancel(io));
    try std.testing.expect(!probe.ran);
    try std.testing.expect(!runtime.hasReady());

    var started = try io.concurrent(Probe.queued, .{&probe});
    try std.testing.expect(runtime.dispatch());
    try std.testing.expect(probe.ran);
    try std.testing.expect(!WorkerIo.cancelUnstarted(io, &started, error.Canceled));
    try std.testing.expectEqual(@as(u8, 7), try started.await(io));
}

test "WorkerIo swapCancelProtection defers cancelation until unblocked" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        fn task(serial: Io) !void {
            const prev = serial.swapCancelProtection(.blocked);
            try std.testing.expectEqual(Io.CancelProtection.unblocked, prev);
            try serial.sleep(.fromMilliseconds(5), .awake);
            try serial.checkCancel();
            try std.testing.expectEqual(Io.CancelProtection.blocked, serial.swapCancelProtection(prev));
            try std.testing.expectError(error.Canceled, serial.checkCancel());
        }
    };
    var future = try io.concurrent(Probe.task, .{io});
    try std.testing.expect(runtime.dispatch()); // enters blocked sleep
    try future.cancel(io);
}

test "WorkerIo uncancelable wait completes when canceled and preserves cancelation" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        fn waiter(serial: Io, ev: *Io.Event) !void {
            ev.waitUncancelable(serial);
            try std.testing.expectError(error.Canceled, serial.checkCancel());
        }
        fn waker(serial: Io, ev: *Io.Event) !void {
            try serial.sleep(.fromMilliseconds(5), .awake);
            ev.set(serial);
        }
    };
    var ev: Io.Event = .unset;
    var waiter = try io.concurrent(Probe.waiter, .{ io, &ev });
    try std.testing.expect(runtime.dispatch()); // waiter suspends in waitUncancelable
    var waker = try io.concurrent(Probe.waker, .{ io, &ev });
    defer waker.cancel(io) catch {};
    try waiter.cancel(io);
    try waker.await(io);
}

test "WorkerIo.Thread.start unwraps a caller WorkerIo backing and supports void setup" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const Context = struct { done: *Io.Event, backing: Io };
    const Hooks = struct {
        pub const State = struct {
            io: Io,
            done: *Io.Event,
            backing: Io,
        };
        pub fn setup(state: *State, ctx: Context, io: Io) void {
            state.* = .{ .io = io, .done = ctx.done, .backing = ctx.backing };
        }
        pub fn run(state: *State) void {
            state.io.sleep(.fromMilliseconds(1), .awake) catch {};
            state.done.set(state.backing);
        }
    };
    const Runner = struct {
        fn spawn(serial: Io, backing: Io) !void {
            var done: Io.Event = .unset;
            var thread = try WorkerIo.Thread.start(Hooks, std.testing.allocator, serial, Context{
                .done = &done,
                .backing = backing,
            });
            defer thread.join();
            try done.wait(serial);
        }
    };
    try runtime.run(Runner.spawn, .{ runtime.io(), std.testing.io });
}

test "WorkerIo reuses fiber stacks across sequential tasks and supports off-owner cancel queries" {
    var runtime = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer runtime.deinit();
    const io = runtime.io();
    const Probe = struct {
        fn allocate(allocator: std.mem.Allocator, value: usize) !usize {
            const buf = try allocator.alloc(u8, 64);
            defer allocator.free(buf);
            @memset(buf, @truncate(value));
            return buf[0];
        }
        fn offOwner(serial: Io) Io.Cancelable!void {
            const old = serial.swapCancelProtection(.blocked);
            defer _ = serial.swapCancelProtection(old);
            try serial.checkCancel();
        }
    };
    for (0..8) |i| {
        const result = try runtime.run(Probe.allocate, .{ std.testing.allocator, i });
        try std.testing.expectEqual(i, result);
    }
    var group: Io.Group = .init;
    defer group.cancel(io);
    const noop = struct {
        fn run() void {}
    }.run;
    for (0..6) |_| try group.concurrent(io, noop, .{});
    try group.await(io);

    try runtime.run(struct {
        fn callOffOwner(serial: Io) !void {
            try WorkerIo.workerCall(serial, Probe.offOwner, .{serial});
        }
    }.callOffOwner, .{io});
}

test "WorkerIo timer heap fires in deadline order and reports nextTimeoutMs without backing sleep" {
    const ClockState = struct {
        var now_ns: i96 = 1_000_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
        fn sleep(_: ?*anyopaque, _: Io.Timeout) Io.Cancelable!void {
            @panic("backing sleep should not be called for awake timers");
        }
    };
    ClockState.now_ns = 1_000_000_000;
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClockState.now;
    vtable.sleep = ClockState.sleep;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();
    const io = runtime.io();

    const Log = struct {
        items: [3]u32 = undefined,
        len: usize = 0,
        fn sleeper(serial: Io, ms: i64, id: u32, log: *@This()) !void {
            try serial.sleep(.fromMilliseconds(ms), .awake);
            log.items[log.len] = id;
            log.len += 1;
        }
    };
    var log: Log = .{};
    var f30 = try io.concurrent(Log.sleeper, .{ io, @as(i64, 30), @as(u32, 30), &log });
    defer f30.cancel(io) catch {};
    var f10 = try io.concurrent(Log.sleeper, .{ io, @as(i64, 10), @as(u32, 10), &log });
    defer f10.cancel(io) catch {};
    var f20 = try io.concurrent(Log.sleeper, .{ io, @as(i64, 20), @as(u32, 20), &log });
    defer f20.cancel(io) catch {};

    // Dispatch all three so they park on the timer heap.
    try std.testing.expect(runtime.dispatch());
    try std.testing.expect(runtime.dispatch());
    try std.testing.expect(runtime.dispatch());
    try std.testing.expect(!runtime.hasReady());
    try std.testing.expectEqual(@as(?i32, 10), runtime.nextTimeoutMs(100));
    try std.testing.expectEqual(@as(?i32, 5), runtime.nextTimeoutMs(5));

    // Advance by 10ms -> 10ms timer fires first.
    ClockState.now_ns += 10 * std.time.ns_per_ms;
    try std.testing.expect(runtime.hasReady());
    try std.testing.expectEqual(@as(?i32, 0), runtime.nextTimeoutMs(100));
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectEqual(@as(usize, 1), log.len);
    try std.testing.expectEqual(@as(u32, 10), log.items[0]);
    try std.testing.expectEqual(@as(?i32, 10), runtime.nextTimeoutMs(100));

    // Advance by 10ms -> 20ms timer fires second.
    ClockState.now_ns += 10 * std.time.ns_per_ms;
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectEqual(@as(usize, 2), log.len);
    try std.testing.expectEqual(@as(u32, 20), log.items[1]);

    // Advance by 10ms -> 30ms timer fires third.
    ClockState.now_ns += 10 * std.time.ns_per_ms;
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectEqual(@as(usize, 3), log.len);
    try std.testing.expectEqual(@as(u32, 30), log.items[2]);
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));

    try f10.await(io);
    try f20.await(io);
    try f30.await(io);
}

test "WorkerIo timer heap cancels many concurrent sleeps and sleep(.none) without backing threads" {
    const NoSleep = struct {
        fn sleep(_: ?*anyopaque, _: Io.Timeout) Io.Cancelable!void {
            @panic("backing sleep should not be called");
        }
    };
    var vtable = std.testing.io.vtable.*;
    vtable.sleep = NoSleep.sleep;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();
    const io = runtime.io();

    const Probe = struct {
        fn sleepLong(serial: Io, seconds: i64, canceled: *usize) Io.Cancelable!void {
            serial.sleep(.fromSeconds(seconds), .awake) catch |err| {
                if (err == error.Canceled) canceled.* += 1;
                return err;
            };
        }
        fn sleepForever(serial: Io) Io.Cancelable!void {
            try Io.Timeout.sleep(.none, serial);
        }
    };

    var canceled: usize = 0;
    var group: Io.Group = .init;
    for (0..64) |i| {
        try group.concurrent(io, Probe.sleepLong, .{ io, @as(i64, @intCast(60 + (i % 7))), &canceled });
    }
    for (0..64) |_| try std.testing.expect(runtime.dispatch());
    try std.testing.expect(!runtime.hasReady());
    group.cancel(io);
    try std.testing.expectEqual(@as(usize, 64), canceled);
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));

    var forever = try io.concurrent(Probe.sleepForever, .{io});
    try std.testing.expect(runtime.dispatch());
    try std.testing.expectError(error.Canceled, forever.cancel(io));
}

test "WorkerIo timer wheel cascades across all 6 levels and overflow" {
    const ClockState = struct {
        var now_ns: i96 = 1_000_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
        fn sleep(_: ?*anyopaque, _: Io.Timeout) Io.Cancelable!void {
            @panic("backing sleep should not be called");
        }
    };
    ClockState.now_ns = 1_000_000_000;
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClockState.now;
    vtable.sleep = ClockState.sleep;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();
    const io = runtime.io();

    const offsets_ms = [_]i64{
        0,
        1,
        63,
        64,
        65,
        4096,
        262_144,
        16_777_216,
        1_073_741_824,
        70_000_000_000, // > 2.18 years -> overflow
    };
    const Entry = struct {
        id: usize,
        fired: *std.ArrayList(usize),
        timer: WorkerIo.Timer = .{},

        fn onFire(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.fired.append(std.testing.allocator, self.id) catch unreachable;
        }
    };

    var fired: std.ArrayList(usize) = .empty;
    defer fired.deinit(std.testing.allocator);
    var entries: [offsets_ms.len]Entry = undefined;
    // Schedule in reverse order to exercise out-of-order insertion across all levels.
    var i: usize = offsets_ms.len;
    while (i > 0) {
        i -= 1;
        entries[i] = .{ .id = i, .fired = &fired };
        const deadline = ClockState.now_ns + @as(i96, offsets_ms[i]) * std.time.ns_per_ms;
        try entries[i].timer.start(io, deadline, &entries[i], Entry.onFire);
        try std.testing.expect(entries[i].timer.isActive());
    }

    // Immediate 0ms timer fires on the first nextTimeoutMs check.
    try std.testing.expect(runtime.hasReady());
    try std.testing.expectEqual(@as(?i32, 1), runtime.nextTimeoutMs(-1));
    try std.testing.expectEqual(@as(usize, 1), fired.items.len);
    try std.testing.expectEqual(@as(usize, 0), fired.items[0]);
    try std.testing.expect(!entries[0].timer.isActive());

    const base_ns = ClockState.now_ns;
    for (offsets_ms[1..], 1..) |ms, idx| {
        const target_ns = base_ns + @as(i96, ms) * std.time.ns_per_ms;
        ClockState.now_ns = target_ns - 1;
        try std.testing.expect(!runtime.hasReady());
        const remaining = runtime.nextTimeoutMs(-1);
        try std.testing.expect(remaining != null and remaining.? >= 1);

        ClockState.now_ns = target_ns;
        try std.testing.expect(runtime.hasReady());
        _ = runtime.nextTimeoutMs(-1);
        try std.testing.expectEqual(idx + 1, fired.items.len);
        try std.testing.expectEqual(idx, fired.items[idx]);
    }
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
}

test "WorkerIo timer wheel honors sub-millisecond deadlines without early firing or busy-spin" {
    const ClockState = struct {
        var now_ns: i96 = 5_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
    };
    ClockState.now_ns = 5_000_000;
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClockState.now;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();
    const io = runtime.io();

    const Probe = struct {
        order: *std.ArrayList(u8),
        id: u8,
        timer: WorkerIo.Timer = .{},
        fn onFire(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.order.append(std.testing.allocator, self.id) catch unreachable;
        }
    };

    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(std.testing.allocator);
    const delays_ns = [_]i96{ 100_000, 500_000, 900_000, 1_000_000 };
    var probes: [delays_ns.len]Probe = undefined;
    for (delays_ns, 0..) |d, idx| {
        probes[idx] = .{ .order = &order, .id = @intCast(idx) };
        try probes[idx].timer.start(io, ClockState.now_ns + d, &probes[idx], Probe.onFire);
    }

    try std.testing.expect(!runtime.hasReady());
    try std.testing.expectEqual(@as(?i32, 1), runtime.nextTimeoutMs(100));

    // Advance 100us -> only id 0 fires; remaining sub-ms timers must report 1ms (no busy-spin).
    ClockState.now_ns = 5_100_000;
    try std.testing.expect(runtime.hasReady());
    try std.testing.expectEqual(@as(?i32, 1), runtime.nextTimeoutMs(100));
    try std.testing.expectEqualSlices(u8, &.{0}, order.items);
    try std.testing.expect(!runtime.hasReady());

    // Advance 500us -> id 1 fires.
    ClockState.now_ns = 5_500_000;
    try std.testing.expectEqual(@as(?i32, 1), runtime.nextTimeoutMs(100));
    try std.testing.expectEqualSlices(u8, &.{ 0, 1 }, order.items);

    // Advance 900us -> id 2 fires.
    ClockState.now_ns = 5_900_000;
    try std.testing.expectEqual(@as(?i32, 1), runtime.nextTimeoutMs(100));
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2 }, order.items);

    // Advance 1ms -> id 3 fires, wheel is empty.
    ClockState.now_ns = 6_000_000;
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3 }, order.items);
}

test "WorkerIo timer wheel handles large clock jumps and empty re-anchoring" {
    const ClockState = struct {
        var now_ns: i96 = 1_000_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
    };
    ClockState.now_ns = 1_000_000_000;
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClockState.now;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();
    const io = runtime.io();

    const Counter = struct {
        count: usize = 0,
        timer: WorkerIo.Timer = .{},
        fn onFire(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
        }
    };

    var near: Counter = .{};
    var far: Counter = .{};
    try near.timer.start(io, ClockState.now_ns + 50 * std.time.ns_per_ms, &near, Counter.onFire);
    try far.timer.start(io, ClockState.now_ns + 900 * 365 * 24 * std.time.ns_per_hour, &far, Counter.onFire);

    // Jump +10 days: near fires, far stays armed.
    ClockState.now_ns += 10 * 24 * std.time.ns_per_hour;
    try std.testing.expect(runtime.nextTimeoutMs(-1) != null);
    try std.testing.expectEqual(@as(usize, 1), near.count);
    try std.testing.expectEqual(@as(usize, 0), far.count);

    // Jump +1000 years: overflow timer fires, wheel becomes empty.
    ClockState.now_ns += 1000 * 365 * 24 * std.time.ns_per_hour;
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
    try std.testing.expectEqual(@as(usize, 1), far.count);

    // Re-anchor on empty wheel after mock clock resets backward.
    ClockState.now_ns = 10_000_000;
    var reanchored: Counter = .{};
    try reanchored.timer.start(io, ClockState.now_ns + 25 * std.time.ns_per_ms, &reanchored, Counter.onFire);
    try std.testing.expectEqual(@as(?i32, 25), runtime.nextTimeoutMs(100));
    ClockState.now_ns += 25 * std.time.ns_per_ms;
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
    try std.testing.expectEqual(@as(usize, 1), reanchored.count);
}

test "WorkerIo timer wheel preserves equal-deadline FIFO firing order" {
    const ClockState = struct {
        var now_ns: i96 = 10_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
    };
    ClockState.now_ns = 10_000_000;
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClockState.now;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();
    const io = runtime.io();

    const Item = struct {
        id: usize,
        order: *std.ArrayList(usize),
        timer: WorkerIo.Timer = .{},
        fn onFire(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.order.append(std.testing.allocator, self.id) catch unreachable;
        }
    };

    var order: std.ArrayList(usize) = .empty;
    defer order.deinit(std.testing.allocator);
    var items: [100]Item = undefined;
    const deadline = ClockState.now_ns + 100 * std.time.ns_per_ms;
    for (&items, 0..) |*item, idx| {
        item.* = .{ .id = idx, .order = &order };
        try item.timer.start(io, deadline, item, Item.onFire);
    }

    ClockState.now_ns = deadline;
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
    try std.testing.expectEqual(@as(usize, 100), order.items.len);
    for (order.items, 0..) |id, idx| {
        try std.testing.expectEqual(idx, id);
    }
}

test "WorkerIo timer wheel handles cancel-during-fire and <= now re-entrant reschedule" {
    const ClockState = struct {
        var now_ns: i96 = 100_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
    };
    ClockState.now_ns = 100_000_000;
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClockState.now;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();
    const io = runtime.io();

    const State = struct {
        runtime: *WorkerIo,
        io: Io,
        a_fires: usize = 0,
        b_fires: usize = 0,
        timer_a: WorkerIo.Timer = .{},
        timer_b: WorkerIo.Timer = .{},
        nested_has_ready: bool = false,
        nested_timeout: ?i32 = null,

        fn onA(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.a_fires += 1;
            if (self.a_fires == 1) {
                // Cancel peer timer B which is already in the firing queue.
                tryAssert(self.timer_b.cancel());
                tryAssert(!self.timer_b.isActive());
                // Reschedule self with <= now: must not loop infinitely in this pass.
                self.timer_a.start(self.io, ClockState.now_ns, self, onA) catch unreachable;
                self.nested_has_ready = self.runtime.hasReady();
                self.nested_timeout = self.runtime.nextTimeoutMs(100);
            }
        }

        fn onB(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.b_fires += 1;
        }

        fn tryAssert(cond: bool) void {
            if (!cond) @panic("unexpected timer state");
        }
    };

    var state: State = .{ .runtime = &runtime, .io = io };
    const deadline = ClockState.now_ns + 5 * std.time.ns_per_ms;
    try state.timer_a.start(io, deadline, &state, State.onA);
    try state.timer_b.start(io, deadline, &state, State.onB);

    ClockState.now_ns = deadline;
    // First pass fires A once, cancels B, and leaves rescheduled A for the next turn.
    try std.testing.expectEqual(@as(?i32, 0), runtime.nextTimeoutMs(100));
    try std.testing.expectEqual(@as(usize, 1), state.a_fires);
    try std.testing.expectEqual(@as(usize, 0), state.b_fires);
    try std.testing.expect(state.nested_has_ready);
    try std.testing.expectEqual(@as(?i32, 0), state.nested_timeout);

    // Second pass fires rescheduled A and leaves the wheel empty.
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
    try std.testing.expectEqual(@as(usize, 2), state.a_fires);
    try std.testing.expectEqual(@as(usize, 0), state.b_fires);
}

test "WorkerIo timer wheel handles >64-node coarse bucket min_node invalidation and maxInt(i96)" {
    const ClockState = struct {
        var now_ns: i96 = 1_000_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
    };
    ClockState.now_ns = 1_000_000_000;
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClockState.now;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();
    const io = runtime.io();

    const Item = struct {
        fired: *usize,
        timer: WorkerIo.Timer = .{},
        fn onFire(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.fired.* += 1;
        }
    };

    // 200 timers in the same Level 2 slot [4096ms, 8192ms).
    var fired: usize = 0;
    var items: [200]Item = undefined;
    for (&items, 0..) |*item, idx| {
        item.* = .{ .fired = &fired };
        const deadline = ClockState.now_ns + @as(i96, 4200 + @as(i64, @intCast(idx))) * std.time.ns_per_ms;
        try item.timer.start(io, deadline, item, Item.onFire);
    }

    try std.testing.expectEqual(@as(usize, 64), @sizeOf(WorkerIo.Timer));
    try std.testing.expect(@sizeOf(@TypeOf(runtime.timers.?.*)) <= 6400);

    // Sequentially cancel the earliest 136 timers (leaving exactly 64 in the bucket).
    for (0..136) |idx| {
        try std.testing.expect(items[idx].timer.cancel());
        const t = runtime.nextTimeoutMs(-1) orelse return error.ExpectedTimeout;
        const true_min_ms: i32 = @intCast(4200 + idx + 1);
        try std.testing.expect(t > 0 and t <= true_min_ms);
    }

    // With exactly 64 timers remaining in the bucket, nextTimeoutMs is exact.
    try std.testing.expectEqual(@as(?i32, 4336), runtime.nextTimeoutMs(-1));

    // Cancel 14 more (leaving 50).
    for (136..150) |idx| {
        try std.testing.expect(items[idx].timer.cancel());
        const t = runtime.nextTimeoutMs(-1) orelse return error.ExpectedTimeout;
        const true_min_ms: i32 = @intCast(4200 + idx + 1);
        try std.testing.expectEqual(true_min_ms, t);
    }

    // Fire remaining 50.
    ClockState.now_ns += 5000 * std.time.ns_per_ms;
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
    try std.testing.expectEqual(@as(usize, 50), fired);

    // Overflow-safe maxInt(i96) deadline + Timer.reset.
    var extreme: Item = .{ .fired = &fired };
    try extreme.timer.start(io, std.math.maxInt(i96), &extreme, Item.onFire);
    try std.testing.expect(extreme.timer.isActive());
    try std.testing.expectEqual(@as(?i32, 100), runtime.nextTimeoutMs(100));
    try std.testing.expectEqual(@as(?i32, std.math.maxInt(i32)), runtime.nextTimeoutMs(-1));

    try extreme.timer.reset(io, ClockState.now_ns + 5 * std.time.ns_per_ms, &extreme, Item.onFire);
    ClockState.now_ns += 5 * std.time.ns_per_ms;
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
    try std.testing.expectEqual(@as(usize, 51), fired);
}

test "WorkerIo batches wake notifications across bulk timer expiry and group cancel" {
    const ClockState = struct {
        var now_ns: i96 = 1_000_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
        fn sleep(_: ?*anyopaque, _: Io.Timeout) Io.Cancelable!void {
            @panic("backing sleep should not be called");
        }
    };
    ClockState.now_ns = 1_000_000_000;
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClockState.now;
    vtable.sleep = ClockState.sleep;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    const WakeProbe = struct {
        signals: std.atomic.Value(usize) = .init(0),
        fn notify(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.signals.fetchAdd(1, .monotonic);
        }
    };
    var wake: WakeProbe = .{};
    var runtime: WorkerIo = undefined;
    try runtime.initInPlace(std.testing.allocator, backend, .{
        .wake = .{ .context = &wake, .notify = WakeProbe.notify },
    });
    defer runtime.deinit();
    const io = runtime.io();

    const Probe = struct {
        fn sleeper(serial: Io, ms: i64, done: *usize) Io.Cancelable!void {
            serial.sleep(.fromMilliseconds(ms), .awake) catch |err| return err;
            done.* += 1;
        }
        fn cancelableSleeper(serial: Io, canceled: *usize) Io.Cancelable!void {
            serial.sleep(.fromSeconds(60), .awake) catch |err| {
                if (err == error.Canceled) canceled.* += 1;
                return err;
            };
        }
    };

    // 1. 200 sleeping fibers expire at once -> at most 1 wake notification.
    var done: usize = 0;
    var group: Io.Group = .init;
    defer group.cancel(io);
    for (0..200) |_| {
        try group.concurrent(io, Probe.sleeper, .{ io, @as(i64, 10), &done });
    }
    for (0..200) |_| try std.testing.expect(runtime.dispatch());
    wake.signals.store(0, .monotonic);
    ClockState.now_ns += 10 * std.time.ns_per_ms;
    try std.testing.expectEqual(@as(?i32, 0), runtime.nextTimeoutMs(-1));
    try std.testing.expect(wake.signals.load(.monotonic) <= 1);
    for (0..200) |_| try std.testing.expect(runtime.dispatch());
    try group.await(io);
    try std.testing.expectEqual(@as(usize, 200), done);

    // 2. 200 sleeping fibers canceled together -> at most 1 wake notification.
    var canceled: usize = 0;
    var cancel_group: Io.Group = .init;
    for (0..200) |_| {
        try cancel_group.concurrent(io, Probe.cancelableSleeper, .{ io, &canceled });
    }
    for (0..200) |_| try std.testing.expect(runtime.dispatch());
    wake.signals.store(0, .monotonic);
    cancel_group.cancel(io);
    try std.testing.expect(wake.signals.load(.monotonic) <= 1);
    try std.testing.expectEqual(@as(usize, 200), canceled);
}

test "WorkerIo high-scale stress: 20000 timers start, partial cancel, and fire without leaks" {
    const ClockState = struct {
        var now_ns: i96 = 1_000_000_000;
        fn now(_: ?*anyopaque, _: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(now_ns);
        }
    };
    ClockState.now_ns = 1_000_000_000;
    var vtable = std.testing.io.vtable.*;
    vtable.now = ClockState.now;
    const backend: Io = .{ .userdata = std.testing.io.userdata, .vtable = &vtable };

    var runtime = try WorkerIo.init(std.testing.allocator, backend, .{});
    defer runtime.deinit();
    const io = runtime.io();

    const Item = struct {
        fired: *usize,
        timer: WorkerIo.Timer = .{},
        fn onFire(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.fired.* += 1;
        }
    };

    const total: usize = 20_000;
    const items = try std.testing.allocator.alloc(Item, total);
    defer std.testing.allocator.free(items);

    var fired: usize = 0;
    for (items, 0..) |*item, i| {
        item.* = .{ .fired = &fired };
        // Spread deadlines across sub-ms, ms, seconds, minutes, and hours.
        const delay_ns: i96 = switch (i % 5) {
            0 => @as(i96, @intCast((i % 63) + 1)) * std.time.ns_per_ms,
            1 => @as(i96, @intCast((i % 4000) + 64)) * std.time.ns_per_ms,
            2 => @as(i96, @intCast((i % 300) + 5)) * std.time.ns_per_s,
            3 => @as(i96, @intCast((i % 120) + 1)) * 60 * std.time.ns_per_s,
            else => @as(i96, @intCast((i % 10) + 1)) * std.time.ns_per_hour + @as(i96, @intCast(i % 999)) * 1000,
        };
        try item.timer.start(io, ClockState.now_ns + delay_ns, item, Item.onFire);
    }

    // Cancel all even-indexed timers (10,000 cancels).
    for (items, 0..) |*item, i| {
        if ((i & 1) == 0) {
            try std.testing.expect(item.timer.cancel());
            try std.testing.expect(!item.timer.isActive());
        }
    }

    // Advance in stages and fire all remaining 10,000 timers.
    ClockState.now_ns += 65 * std.time.ns_per_ms;
    _ = runtime.nextTimeoutMs(-1);
    ClockState.now_ns += 5 * std.time.ns_per_s;
    _ = runtime.nextTimeoutMs(-1);
    ClockState.now_ns += 10 * 60 * std.time.ns_per_s;
    _ = runtime.nextTimeoutMs(-1);
    ClockState.now_ns += 12 * std.time.ns_per_hour;
    try std.testing.expectEqual(@as(?i32, null), runtime.nextTimeoutMs(-1));
    try std.testing.expectEqual(@as(usize, total / 2), fired);
}
