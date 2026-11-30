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
