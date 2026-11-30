// Thread-affine cooperative fiber executor implementing Zig's `std.Io` vtable.
// Any owner thread (window event loop or dedicated worker thread) can own a
// `WorkerIo`. Fibers run cooperatively on that owner thread, while blocking
// system I/O and detached calls delegate to a separate concurrent backing `Io`
// (e.g. `std.Io.Threaded`).
//
// Unified setup/teardown:
// - Current thread: `init`/`initInPlace` (with optional `Options.wake`),
//   `dispatch()` or `run()` from the root, then `deinit()` on the owner thread
//   after all fibers and groups are joined (`deinit` also clears `wake`).
// - Dedicated worker thread: `WorkerIo.Thread.start(Hooks, allocator, backing,
//   context)` initializes `WorkerIo` at a stable stack address on the spawned
//   thread, runs `Hooks.setup`, signals readiness, runs `Hooks.run` inside a
//   root fiber, then runs `Hooks.teardown` and `WorkerIo.deinit` on that
//   thread before `stop`/`join` returns.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const native = @import("worker_fiber.zig");

pub const WorkerIo = struct {
    const Self = @This();
    allocator: Allocator,
    backing: Io,
    owner: std.Thread.Id,
    root: native.Context,
    current: ?*Task = null,
    live: usize = 0,
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    head: ?*Task = null,
    tail: ?*Task = null,
    wake: ?Wake = null,

    pub const Wake = struct {
        context: *anyopaque,
        notify: *const fn (*anyopaque) void,
    };

    pub const Options = struct {
        wake: ?Wake = null,
    };

    /// Creates a `WorkerIo` bound to the current thread. The owner must keep
    /// this object at a stable address before calling `io()`, `setWake()`, or
    /// scheduling tasks, and must call `deinit()` on the same thread after all
    /// futures and groups are joined. Blocking operations delegate to
    /// `backing`, which must support concurrency (e.g. `std.Io.Threaded`).
    pub fn init(allocator: Allocator, backing: Io, options: Options) !Self {
        return .{
            .allocator = allocator,
            .backing = backing,
            .owner = std.Thread.getCurrentId(),
            .root = try native.initRoot(),
            .wake = options.wake,
        };
    }

    /// Initializes a `WorkerIo` directly at its final, stable address on the
    /// current thread.
    pub fn initInPlace(self: *Self, allocator: Allocator, backing: Io, options: Options) !void {
        self.* = try init(allocator, backing, options);
    }

    /// Tears down the `WorkerIo` on its owner thread. Detaches any registered
    /// wake callback under lock, asserts that no fibers remain live or queued,
    /// and releases the native root context.
    pub fn deinit(self: *Self) void {
        self.assertOwner();
        self.setWake(null);
        std.debug.assert(self.current == null and self.live == 0 and self.head == null);
        native.deinitRoot(&self.root);
        self.* = undefined;
    }

    pub fn io(self: *Self) Io {
        return .{ .userdata = self, .vtable = &vtable };
    }

    /// Runs `entry` as a root fiber on `self.io()` and awaits it to completion
    /// from the owner thread's root context. Falls back to calling `entry`
    /// directly if fiber creation is unavailable.
    pub fn run(self: *Self, comptime entry: anytype, args: std.meta.ArgsTuple(@TypeOf(entry))) @typeInfo(@TypeOf(entry)).@"fn".return_type.? {
        self.assertOwner();
        std.debug.assert(self.current == null);
        const serial = self.io();
        var future = serial.concurrent(entry, args) catch return @call(.auto, entry, args);
        return future.await(serial);
    }

    /// A dedicated OS thread owning a thread-local `WorkerIo` at a stable
    /// stack address for the thread's full lifetime.
    pub const Thread = struct {
        handle: ?std.Thread = null,
        thread_id: u64 = 0,

        pub fn threadId(self: *const Thread) u64 {
            return self.thread_id;
        }

        pub fn isRunning(self: *const Thread) bool {
            return self.handle != null;
        }

        fn StartErrorFor(comptime Hooks: type) type {
            const SetupReturn = @typeInfo(@TypeOf(Hooks.setup)).@"fn".return_type.?;
            const SetupError = switch (@typeInfo(SetupReturn)) {
                .error_union => |info| info.error_set,
                else => error{},
            };
            const InitReturn = @typeInfo(@TypeOf(WorkerIo.init)).@"fn".return_type.?;
            const InitError = switch (@typeInfo(InitReturn)) {
                .error_union => |info| info.error_set,
                else => error{},
            };
            return std.Thread.SpawnError || Allocator.Error || InitError || SetupError;
        }

        /// Spawns an OS thread that creates a thread-local `WorkerIo`, invokes
        /// `Hooks.setup(&state, context, io)`, signals readiness, runs
        /// `Hooks.run(&state)` in a root fiber, then runs `Hooks.teardown(&state)`
        /// (if declared) and `WorkerIo.deinit()` on that thread.
        ///
        /// `Hooks` must declare:
        /// - `pub const State: type`
        /// - `pub fn setup(state: *State, context: Context, io: Io) !void` (or `void`)
        /// - `pub fn run(state: *State) void`
        /// Optional:
        /// - `pub fn teardown(state: *State) void`
        ///
        /// Blocks until `setup` finishes. If `WorkerIo.init` or `setup` fails,
        /// the spawned thread is joined before returning the error.
        pub fn start(
            comptime Hooks: type,
            allocator: Allocator,
            backing: Io,
            context: anytype,
        ) StartErrorFor(Hooks)!Thread {
            const Context = @TypeOf(context);
            const StartError = StartErrorFor(Hooks);
            const SetupReturn = @typeInfo(@TypeOf(Hooks.setup)).@"fn".return_type.?;

            const Startup = struct {
                allocator: Allocator,
                backing: Io,
                context: Context,
                thread_id: u64 = 0,
                ready: Io.Event = .unset,
                err: ?StartError = null,
                // Two owners (spawner and worker thread) keep `ready` alive
                // until `ready.set`'s futex wake has returned on the worker.
                refs: std.atomic.Value(u8) = .init(2),

                fn release(s: *@This(), alloc: Allocator) void {
                    if (s.refs.fetchSub(1, .acq_rel) == 1) alloc.destroy(s);
                }

                fn main(s: *@This()) void {
                    const alloc = s.allocator;
                    const backing_io = s.backing;
                    const ctx = s.context;

                    s.thread_id = @intCast(std.Thread.getCurrentId());

                    var worker_io = WorkerIo.init(alloc, backing_io, .{}) catch |err| {
                        s.err = err;
                        s.ready.set(backing_io);
                        s.release(alloc);
                        return;
                    };
                    defer worker_io.deinit();

                    const serial = worker_io.io();
                    var state: Hooks.State = undefined;
                    if (comptime @typeInfo(SetupReturn) == .error_union) {
                        Hooks.setup(&state, ctx, serial) catch |err| {
                            s.err = err;
                            s.ready.set(backing_io);
                            s.release(alloc);
                            return;
                        };
                    } else {
                        Hooks.setup(&state, ctx, serial);
                    }
                    defer if (@hasDecl(Hooks, "teardown")) Hooks.teardown(&state);

                    s.ready.set(backing_io);
                    s.release(alloc);

                    worker_io.run(Hooks.run, .{&state});
                }
            };

            const startup = try allocator.create(Startup);
            startup.* = .{
                .allocator = allocator,
                .backing = backing,
                .context = context,
            };
            const handle = std.Thread.spawn(.{}, Startup.main, .{startup}) catch |err| {
                allocator.destroy(startup);
                return err;
            };

            startup.ready.waitUncancelable(backing);
            const thread_id = startup.thread_id;
            const start_err = startup.err;
            startup.release(allocator);

            if (start_err) |err| {
                handle.join();
                return err;
            }
            return .{ .handle = handle, .thread_id = thread_id };
        }

        /// Signals the worker to stop via `requestStop(context)` and joins the
        /// OS thread. Safe to call when not running or already joined.
        pub fn stop(self: *Thread, context: anytype, comptime requestStop: fn (@TypeOf(context)) void) void {
            if (self.handle == null) return;
            requestStop(context);
            self.join();
        }

        /// Joins the worker OS thread if still running.
        pub fn join(self: *Thread) void {
            if (self.handle) |t| {
                t.join();
                self.handle = null;
            }
        }
    };

    /// Whether an event-loop turn can run a fiber without blocking.
    pub fn hasReady(self: *Self) bool {
        self.mutex.lockUncancelable(self.backing);
        defer self.mutex.unlock(self.backing);
        return self.head != null;
    }

    /// The callback may be invoked on a backing worker thread and must only
    /// signal readiness; it must not dispatch work or call back into WorkerIo.
    pub fn setWake(self: *Self, wake: ?Wake) void {
        self.assertOwner();
        self.mutex.lockUncancelable(self.backing);
        defer self.mutex.unlock(self.backing);
        self.wake = wake;
        if (self.head != null) if (wake) |w| w.notify(w.context);
    }

    fn assertOwner(self: *Self) void {
        if (self.owner != std.Thread.getCurrentId()) @panic("WorkerIo task scheduling requires its owner thread");
    }

    fn fromOpaque(context: ?*anyopaque) *Self {
        const self: *Self = @ptrCast(@alignCast(context.?));
        return self;
    }

    fn enqueueLocked(self: *Self, task: *Task) void {
        if (task.queued) return;
        task.queued = true;
        if (self.tail) |tail| tail.next = task else self.head = task;
        self.tail = task;
        self.ready.signal(self.backing);
        if (self.wake) |wake| wake.notify(wake.context);
    }

    fn enqueue(self: *Self, task: *Task) void {
        self.mutex.lockUncancelable(self.backing);
        defer self.mutex.unlock(self.backing);
        self.enqueueLocked(task);
    }

    fn next(self: *Self, wait: bool) ?*Task {
        self.mutex.lockUncancelable(self.backing);
        defer self.mutex.unlock(self.backing);
        while (self.head == null) {
            if (!wait) return null;
            self.ready.waitUncancelable(self.backing, &self.mutex);
        }
        const task = self.head.?;
        self.head = task.next;
        if (self.head == null) self.tail = null;
        task.next = null;
        task.queued = false;
        // A native wake can be coalesced; preserve readiness for the next
        // event-loop turn if this dispatch only consumed one runnable task.
        if (self.head != null) if (self.wake) |wake| wake.notify(wake.context);
        return task;
    }

    /// Run one ready fiber until completion or its next blocking Io operation.
    /// This never blocks when the ready queue is empty.
    pub fn dispatch(self: *Self) bool {
        self.assertOwner();
        std.debug.assert(self.current == null);
        const task = self.next(false) orelse return false;
        self.resumeTask(task);
        return true;
    }

    fn resumeTask(self: *Self, task: *Task) void {
        std.debug.assert(self.current == null and !task.done);
        self.current = task;
        const owns_root = native.enterRoot(&self.root);
        defer native.leaveRoot(owns_root);
        native.switchTo(&self.root, &task.fiber.context);
        self.current = null;
        if (task.done and task.group != null) self.finishGroupTask(task);
    }

    fn suspendFiber(self: *Self) void {
        const current = self.current.?;
        native.switchTo(&current.fiber.context, &self.root);
        std.debug.assert(self.current == current);
    }

    const Bytes = struct {
        allocation: []u8,
        length: usize,
        alignment: Alignment,

        fn init(allocator: Allocator, length: usize, alignment: Alignment) !Bytes {
            const size = @max(length, 1);
            const ptr = allocator.rawAlloc(size, alignment, @returnAddress()) orelse return error.OutOfMemory;
            return .{ .allocation = ptr[0..size], .length = length, .alignment = alignment };
        }

        fn slice(self: Bytes) []u8 {
            return self.allocation[0..self.length];
        }

        fn deinit(self: Bytes, allocator: Allocator) void {
            allocator.rawFree(self.allocation, self.alignment, @returnAddress());
        }
    };

    const WorkerWait = struct {
        context: *anyopaque,
        cancel: *const fn (*anyopaque) void,
    };

    const Task = struct {
        scheduler: *Self,
        fiber: native.Fiber = undefined,
        args: Bytes,
        result: Bytes,
        start: union(enum) {
            future: *const fn (*const anyopaque, *anyopaque) void,
            group: *const fn (*const anyopaque) void,
        },
        next: ?*Task = null,
        queued: bool = false,
        done: bool = false,
        canceled: bool = false,
        cancel_protection: Io.CancelProtection = .unblocked,
        waiter: ?*Task = null,
        waiting: union(enum) { none, future: *Task, group: *GroupState, worker: WorkerWait } = .none,
        group: ?*GroupState = null,
        group_next: ?*Task = null,

        fn entry(context: *anyopaque) noreturn {
            const self: *Task = @ptrCast(@alignCast(context));
            switch (self.start) {
                .future => |start| start(self.args.slice().ptr, self.result.slice().ptr),
                .group => |start| start(self.args.slice().ptr),
            }
            self.done = true;
            if (self.waiter) |waiter| self.scheduler.enqueue(waiter);
            self.scheduler.suspendFiber();
            unreachable;
        }

        fn requestCancel(self: *Task) void {
            if (self.done) return;
            self.canceled = true;
            if (self.cancel_protection == .blocked) return;
            switch (self.waiting) {
                .none => {},
                .future => |task| task.requestCancel(),
                .group => |group| group.requestCancel(),
                .worker => |worker| worker.cancel(worker.context),
            }
        }
    };

    fn createTask(self: *Self, result_len: usize, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: @FieldType(Task, "start")) !*Task {
        self.assertOwner();
        const task = try self.allocator.create(Task);
        errdefer self.allocator.destroy(task);
        const args = try Bytes.init(self.allocator, context.len, context_alignment);
        errdefer args.deinit(self.allocator);
        @memcpy(args.slice(), context);
        const result = try Bytes.init(self.allocator, result_len, result_alignment);
        errdefer result.deinit(self.allocator);
        task.* = .{ .scheduler = self, .args = args, .result = result, .start = start };
        try task.fiber.init(Task.entry, task);
        self.live += 1;
        return task;
    }

    fn destroyTask(self: *Self, task: *Task) void {
        std.debug.assert(task.done and !task.queued);
        task.fiber.deinit();
        task.args.deinit(self.allocator);
        task.result.deinit(self.allocator);
        self.live -= 1;
        self.allocator.destroy(task);
    }

    fn asyncTask(context: ?*anyopaque, result: []u8, result_alignment: Alignment, args: []const u8, args_alignment: Alignment, start: *const fn (*const anyopaque, *anyopaque) void) ?*Io.AnyFuture {
        const self = fromOpaque(context);
        const task = self.createTask(result.len, result_alignment, args, args_alignment, .{ .future = start }) catch {
            start(args.ptr, result.ptr);
            return null;
        };
        self.enqueue(task);
        return @ptrCast(task);
    }

    fn concurrentTask(context: ?*anyopaque, result_len: usize, result_alignment: Alignment, args: []const u8, args_alignment: Alignment, start: *const fn (*const anyopaque, *anyopaque) void) Io.ConcurrentError!*Io.AnyFuture {
        const self = fromOpaque(context);
        const task = self.createTask(result_len, result_alignment, args, args_alignment, .{ .future = start }) catch return error.ConcurrencyUnavailable;
        self.enqueue(task);
        return @ptrCast(task);
    }

    fn awaitTask(context: ?*anyopaque, future: *Io.AnyFuture, result: []u8, _: Alignment) void {
        const self = fromOpaque(context);
        self.assertOwner();
        const task: *Task = @ptrCast(@alignCast(future));
        if (!task.done) {
            if (self.current) |current| {
                std.debug.assert(task != current and task.waiter == null);
                task.waiter = current;
                current.waiting = .{ .future = task };
                if (current.canceled and current.cancel_protection == .unblocked) task.requestCancel();
                self.suspendFiber();
                current.waiting = .none;
            } else while (!task.done) self.resumeTask(self.next(true).?);
        }
        std.debug.assert(task.done);
        @memcpy(result, task.result.slice());
        self.destroyTask(task);
    }

    fn cancelTask(context: ?*anyopaque, future: *Io.AnyFuture, result: []u8, result_alignment: Alignment) void {
        const self = fromOpaque(context);
        self.assertOwner();
        const task: *Task = @ptrCast(@alignCast(future));
        task.requestCancel();
        awaitTask(context, future, result, result_alignment);
    }

    const GroupState = struct {
        group: *Io.Group,
        head: ?*Task = null,
        waiter: ?*Task = null,
        canceled: bool = false,

        fn requestCancel(self: *GroupState) void {
            self.canceled = true;
            var task = self.head;
            while (task) |item| : (task = item.group_next) item.requestCancel();
        }
    };

    fn groupState(self: *Self, group: *Io.Group) !*GroupState {
        if (group.token.load(.acquire)) |token| return @ptrCast(@alignCast(token));
        const state = try self.allocator.create(GroupState);
        state.* = .{ .group = group };
        group.token.store(state, .release);
        return state;
    }

    fn groupConcurrent(context: ?*anyopaque, group: *Io.Group, args: []const u8, args_alignment: Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
        const self = fromOpaque(context);
        self.assertOwner();
        const state = self.groupState(group) catch return error.ConcurrencyUnavailable;
        const task = self.createTask(0, .of(u8), args, args_alignment, .{ .group = start }) catch {
            if (state.head == null) {
                group.token.store(null, .release);
                self.allocator.destroy(state);
            }
            return error.ConcurrencyUnavailable;
        };
        task.group = state;
        task.group_next = state.head;
        state.head = task;
        task.canceled = state.canceled;
        self.enqueue(task);
    }

    fn groupAsync(context: ?*anyopaque, group: *Io.Group, args: []const u8, args_alignment: Alignment, start: *const fn (*const anyopaque) void) void {
        groupConcurrent(context, group, args, args_alignment, start) catch start(args.ptr);
    }

    fn finishGroupTask(self: *Self, task: *Task) void {
        const state = task.group.?;
        var link = &state.head;
        while (link.* != task) link = &link.*.?.group_next;
        link.* = task.group_next;
        self.destroyTask(task);
        if (state.head != null) return;
        state.group.token.store(null, .release);
        if (state.waiter) |waiter| {
            // The group state is freed before its waiter resumes; cancellation
            // in the intervening turn must not follow a stale group pointer.
            waiter.waiting = .none;
            self.enqueue(waiter);
        }
        self.allocator.destroy(state);
    }

    fn groupAwait(context: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
        const self = fromOpaque(context);
        self.assertOwner();
        const state: *GroupState = @ptrCast(@alignCast(token));
        if (self.current) |current| {
            std.debug.assert(state.waiter == null);
            state.waiter = current;
            current.waiting = .{ .group = state };
            if (current.canceled and current.cancel_protection == .unblocked) state.requestCancel();
            self.suspendFiber();
            current.waiting = .none;
            return checkCancel(context);
        }
        while (group.token.load(.acquire) != null) self.resumeTask(self.next(true).?);
    }

    fn groupCancel(context: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
        fromOpaque(context).assertOwner();
        const state: *GroupState = @ptrCast(@alignCast(token));
        state.requestCancel();
        groupAwait(context, group, token) catch {};
    }

    fn checkCancel(context: ?*anyopaque) Io.Cancelable!void {
        const self = fromOpaque(context);
        self.assertOwner();
        if (self.current) |current| {
            if (current.canceled and current.cancel_protection == .unblocked) {
                current.canceled = false;
                return error.Canceled;
            }
        }
    }

    fn recancel(context: ?*anyopaque) void {
        const self = fromOpaque(context);
        self.assertOwner();
        if (self.current) |current| current.canceled = true;
    }

    fn swapCancelProtection(context: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
        const self = fromOpaque(context);
        self.assertOwner();
        const current = self.current orelse return .unblocked;
        const old = current.cancel_protection;
        current.cancel_protection = new;
        return old;
    }

    /// A cooperative RPC can suspend only from a dispatched fiber: a root-level
    /// await does not dispatch an event-loop host's queue.
    pub fn inFiber(serial: Io) bool {
        if (serial.vtable != &vtable) return false;
        const self = fromOpaque(serial.userdata);
        self.assertOwner();
        return self.current != null;
    }

    /// Whether `serial` is a `WorkerIo` fiber scheduler. Image loads use it to
    /// keep blocking I/O off the owner thread and resume on it.
    pub fn isWorkerIo(serial: Io) bool {
        return serial.vtable == &vtable;
    }

    /// Returns the detached concurrent I/O backend for work that must run off
    /// the owner thread. Non-WorkerIo callers (standalone services/tests)
    /// retain their supplied Io.
    pub fn backingIo(serial: Io) Io {
        if (serial.vtable == &vtable) return fromOpaque(serial.userdata).backing;
        return serial;
    }

    /// Run a detached operation while suspending the calling fiber. The
    /// function must only touch its owned/captured data and the backing Io;
    /// callers install results on the owner thread after this returns. On
    /// ordinary Io this runs inline (the caller may already be a background
    /// job).
    pub fn workerCall(serial: Io, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
        if (serial.vtable != &vtable) return @call(.auto, function, args);
        return fromOpaque(serial.userdata).executeWorker(@TypeOf(function), function, args);
    }

    /// Use the backing backend for blocking operations. A fiber retains its
    /// arguments/results until the backing worker has fully joined.
    fn forward(self: *Self, comptime name: []const u8, args: std.meta.ArgsTuple(@typeInfo(@FieldType(Io.VTable, name)).pointer.child)) @typeInfo(@typeInfo(@FieldType(Io.VTable, name)).pointer.child).@"fn".return_type.? {
        const Fn = @typeInfo(@FieldType(Io.VTable, name)).pointer.child;
        var worker_args = args;
        worker_args[0] = self.backing.userdata;
        const function = @field(self.backing.vtable.*, name);
        // Some operations are immediate, or rely on the calling thread.
        if (comptime immediate(name)) return @call(.auto, function, worker_args);
        return self.executeWorker(Fn, function, worker_args);
    }

    fn executeWorker(self: *Self, comptime Fn: type, function: *const Fn, args: std.meta.ArgsTuple(Fn)) @typeInfo(Fn).@"fn".return_type.? {
        const Result = @typeInfo(Fn).@"fn".return_type.?;
        // Forwarding from an existing worker stays on it. Root-level waits
        // enter a structured scope rather than block the scheduler.
        if (self.owner != std.Thread.getCurrentId()) return @call(.auto, function, args);
        const current = self.current orelse {
            const RootCall = struct {
                fn run(runtime: *Self, run_function: *const Fn, original_args: std.meta.ArgsTuple(Fn)) Result {
                    return runtime.executeWorker(Fn, run_function, original_args);
                }
            };
            const serial = self.io();
            var future = serial.concurrent(RootCall.run, .{ self, function, args }) catch return @call(.auto, function, args);
            return future.await(serial);
        };
        if (comptime canCancel(Result)) {
            try checkCancel(self);
        }
        const Work = struct {
            scheduler: *Self,
            task: *Task,
            function: *const Fn,
            args: std.meta.ArgsTuple(Fn),
            result: Result = undefined,
            future: Io.Future(void) = undefined,
            cancellation: ?Io.Future(void) = null,
            done: bool = false,
            canceling: bool = false,

            fn run(work: *@This()) void {
                work.result = @call(.auto, work.function, work.args);
                const scheduler = work.scheduler;
                scheduler.mutex.lockUncancelable(scheduler.backing);
                work.done = true;
                if (!work.canceling) scheduler.enqueueLocked(work.task);
                scheduler.mutex.unlock(scheduler.backing);
            }

            fn cancelRun(work: *@This()) void {
                const scheduler = work.scheduler;
                work.future.cancel(scheduler.backing);
                scheduler.enqueue(work.task);
            }

            fn cancel(opaque_context: *anyopaque) void {
                const work: *@This() = @ptrCast(@alignCast(opaque_context));
                const scheduler = work.scheduler;
                scheduler.mutex.lockUncancelable(scheduler.backing);
                if (work.done or work.canceling) {
                    scheduler.mutex.unlock(scheduler.backing);
                    return;
                }
                work.canceling = true;
                scheduler.mutex.unlock(scheduler.backing);
                work.cancellation = scheduler.backing.concurrent(cancelRun, .{work}) catch {
                    cancelRun(work);
                    return;
                };
            }
        };
        var work: Work = .{ .scheduler = self, .task = current, .function = function, .args = args };
        work.future = self.backing.concurrent(Work.run, .{&work}) catch return @call(.auto, function, args);
        current.waiting = .{ .worker = .{ .context = &work, .cancel = Work.cancel } };
        if (current.canceled and current.cancel_protection == .unblocked) Work.cancel(&work);
        self.suspendFiber();
        current.waiting = .none;
        if (work.cancellation) |*cancellation| {
            cancellation.await(self.backing);
        } else {
            work.future.await(self.backing);
        }
        if (comptime canCancel(Result)) {
            if (work.result) |_| {} else |err| {
                if (err == error.Canceled) current.canceled = false;
            }
        }
        return work.result;
    }

    fn canCancel(comptime Result: type) bool {
        return switch (@typeInfo(Result)) {
            .error_union => |info| blk: {
                const errors = @typeInfo(info.error_set).error_set.error_names orelse break :blk true;
                for (errors) |err| if (std.mem.eql(u8, err, "Canceled")) break :blk true;
                break :blk false;
            },
            else => false,
        };
    }

    fn immediate(comptime name: []const u8) bool {
        const names = .{ "crashHandler", "now", "clockResolution", "futexWake", "lockStderr", "tryLockStderr", "unlockStderr", "processReplace", "processSetCurrentDir", "processSetCurrentPath" };
        inline for (names) |item| if (std.mem.eql(u8, name, item)) return true;
        return false;
    }

    fn Forward(comptime name: []const u8) type {
        const Fn = @typeInfo(@FieldType(Io.VTable, name)).pointer.child;
        const info = @typeInfo(Fn).@"fn";
        const R = info.return_type.?;
        const n = info.param_types.len;
        const A = if (n > 1) info.param_types[1].? else void;
        const B = if (n > 2) info.param_types[2].? else void;
        const C = if (n > 3) info.param_types[3].? else void;
        const D = if (n > 4) info.param_types[4].? else void;
        const E = if (n > 5) info.param_types[5].? else void;
        return struct {
            const call = switch (n) {
                1 => f1,
                2 => f2,
                3 => f3,
                4 => f4,
                5 => f5,
                6 => f6,
                else => @compileError("Unexpected Io vtable arity"),
            };
            fn f1(p: ?*anyopaque) R {
                return fromOpaque(p).forward(name, .{p});
            }
            fn f2(p: ?*anyopaque, a: A) R {
                return fromOpaque(p).forward(name, .{ p, a });
            }
            fn f3(p: ?*anyopaque, a: A, b: B) R {
                return fromOpaque(p).forward(name, .{ p, a, b });
            }
            fn f4(p: ?*anyopaque, a: A, b: B, c: C) R {
                return fromOpaque(p).forward(name, .{ p, a, b, c });
            }
            fn f5(p: ?*anyopaque, a: A, b: B, c: C, d: D) R {
                return fromOpaque(p).forward(name, .{ p, a, b, c, d });
            }
            fn f6(p: ?*anyopaque, a: A, b: B, c: C, d: D, e: E) R {
                return fromOpaque(p).forward(name, .{ p, a, b, c, d, e });
            }
        };
    }

    const vtable: Io.VTable = makeVtable();
    fn makeVtable() Io.VTable {
        const overrides = .{ .async = asyncTask, .concurrent = concurrentTask, .await = awaitTask, .cancel = cancelTask, .groupAsync = groupAsync, .groupConcurrent = groupConcurrent, .groupAwait = groupAwait, .groupCancel = groupCancel, .checkCancel = checkCancel, .recancel = recancel, .swapCancelProtection = swapCancelProtection };
        var result: Io.VTable = undefined;
        inline for (@typeInfo(Io.VTable).@"struct".field_names) |name| {
            @field(result, name) = if (@hasField(@TypeOf(overrides), name)) @field(overrides, name) else Forward(name).call;
        }
        return result;
    }
};
