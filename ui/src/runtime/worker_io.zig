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
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const native = @import("worker_fiber.zig");
const TimerWheel = @import("timer_wheel.zig").TimerWheel;

pub const WorkerIo = struct {
    const Self = @This();
    const max_cached_tasks = 32;

    allocator: Allocator,
    backing: Io,
    owner: std.Thread.Id,
    root: native.Context,
    current: ?*Task = null,
    live: usize = 0,
    free_tasks: ?*Task = null,
    free_task_count: usize = 0,
    free_group_state: ?*GroupState = null,
    timers: ?*TimerWheel = null,
    firing_timers: bool = false,
    batch_depth: usize = 0,
    batch_head: ?*Task = null,
    batch_tail: ?*Task = null,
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
            .backing = backingIo(backing),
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
    /// releases any cached fiber stacks, and releases the native root context.
    pub fn deinit(self: *Self) void {
        self.assertOwner();
        self.setWake(null);
        std.debug.assert(self.current == null and self.live == 0 and self.head == null and self.batch_head == null and !self.hasTimers());
        if (self.timers) |wheel| {
            self.allocator.destroy(wheel);
            self.timers = null;
        }
        var free = self.free_tasks;
        while (free) |task| {
            free = task.next;
            if (task.has_cached_stack) native.freeStack(task.fiber.mapping);
            self.allocator.destroy(task);
        }
        self.free_tasks = null;
        self.free_task_count = 0;
        if (self.free_group_state) |state| {
            self.allocator.destroy(state);
            self.free_group_state = null;
        }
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
        ///
        /// `allocator` must be thread-safe: startup teardown and the worker
        /// thread's `WorkerIo` allocate/free concurrently with the caller.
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
                .backing = WorkerIo.backingIo(backing),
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

    fn hasQueuedReady(self: *Self) bool {
        self.mutex.lockUncancelable(self.backing);
        defer self.mutex.unlock(self.backing);
        return self.head != null;
    }

    inline fn hasTimers(self: *const Self) bool {
        const wheel = self.timers orelse return false;
        return !wheel.isEmpty();
    }

    fn ensureTimerWheel(self: *Self) Allocator.Error!*TimerWheel {
        if (self.timers) |wheel| return wheel;
        const wheel = try self.allocator.create(TimerWheel);
        wheel.* = TimerWheel.init();
        self.timers = wheel;
        return wheel;
    }

    /// Whether an event-loop turn can run a fiber (or expired timer) without
    /// blocking.
    pub fn hasReady(self: *Self) bool {
        if (self.owner == std.Thread.getCurrentId()) {
            if (self.batch_head != null) return true;
            if (self.timers) |wheel| {
                if (!wheel.isEmpty()) {
                    const now = Io.Clock.awake.now(self.backing).toNanoseconds();
                    if (wheel.hasExpired(now)) return true;
                }
            }
        }
        return self.hasQueuedReady();
    }

    /// Returns milliseconds until the next runnable work or timer deadline,
    /// clamped to `[0, max_ms]` when `max_ms >= 0` (unclamped when
    /// `max_ms < 0`). Returns `null` when both the ready queue and timer wheel
    /// are empty. Host event loops (`poll` / `terminal_host.wait`) should pass
    /// this as their wait timeout so `WorkerIo` timers fire without spawning
    /// backing threads.
    pub fn nextTimeoutMs(self: *Self, max_ms: i32) ?i32 {
        self.assertOwner();
        if (self.timers) |wheel| {
            if (!wheel.isEmpty()) {
                const now = Io.Clock.awake.now(self.backing).toNanoseconds();
                self.fireExpiredTimersAt(now, true);
                if (self.batch_head != null or self.hasQueuedReady()) return 0;
                return wheel.nextTimeoutMs(now, max_ms);
            }
        }
        return if (self.batch_head != null or self.hasQueuedReady()) 0 else null;
    }

    /// Owner-thread timer node tracked in `WorkerIo`'s intrusive hierarchical
    /// timing wheel for O(1) scheduling and cancelation.
    pub const Timer = struct {
        scheduler: *Self = undefined,
        context: *anyopaque = undefined,
        on_fire: *const fn (*anyopaque) void = undefined,
        node: TimerWheel.Node = .{},

        pub inline fn isActive(self: *const Timer) bool {
            return self.node.isActive();
        }

        pub fn start(
            self: *Timer,
            serial: Io,
            deadline_ns: i96,
            context: *anyopaque,
            on_fire: *const fn (*anyopaque) void,
        ) Allocator.Error!void {
            const scheduler = fromOpaque(serial.userdata);
            scheduler.assertOwner();
            std.debug.assert(!self.node.isActive());
            const now_hint: ?i96 = if (scheduler.timers == null or scheduler.timers.?.isEmpty())
                Io.Clock.awake.now(scheduler.backing).toNanoseconds()
            else
                null;
            try self.startWithNow(serial, deadline_ns, now_hint, context, on_fire);
        }

        pub fn startWithNow(
            self: *Timer,
            serial: Io,
            deadline_ns: i96,
            now_hint_ns: ?i96,
            context: *anyopaque,
            on_fire: *const fn (*anyopaque) void,
        ) Allocator.Error!void {
            const scheduler = fromOpaque(serial.userdata);
            scheduler.assertOwner();
            std.debug.assert(!self.node.isActive());
            const wheel = try scheduler.ensureTimerWheel();
            self.* = .{
                .scheduler = scheduler,
                .context = context,
                .on_fire = on_fire,
                .node = .{},
            };
            wheel.insert(&self.node, deadline_ns, now_hint_ns);
        }

        pub fn reset(
            self: *Timer,
            serial: Io,
            deadline_ns: i96,
            context: *anyopaque,
            on_fire: *const fn (*anyopaque) void,
        ) Allocator.Error!void {
            _ = self.cancel();
            try self.start(serial, deadline_ns, context, on_fire);
        }

        pub fn cancel(self: *Timer) bool {
            if (!self.node.isActive()) return false;
            self.scheduler.assertOwner();
            return self.scheduler.timers.?.cancel(&self.node);
        }
    };

    fn beginEnqueueBatch(self: *Self) void {
        self.batch_depth += 1;
    }

    fn endEnqueueBatch(self: *Self, notify_wake: bool) void {
        std.debug.assert(self.batch_depth > 0);
        self.batch_depth -= 1;
        if (self.batch_depth == 0) {
            self.flushEnqueueBatch(notify_wake);
        }
    }

    fn enqueueOwner(self: *Self, task: *Task) void {
        if (self.batch_depth == 0) {
            self.enqueue(task);
            return;
        }
        if (task.batch_queued) return;
        task.batch_queued = true;
        task.batch_next = null;
        if (self.batch_tail) |tail| {
            tail.batch_next = task;
        } else {
            self.batch_head = task;
        }
        self.batch_tail = task;
    }

    fn flushEnqueueBatch(self: *Self, notify_wake: bool) void {
        var head: ?*Task = self.batch_head orelse return;
        self.batch_head = null;
        self.batch_tail = null;

        self.mutex.lockUncancelable(self.backing);
        var enqueued_any = false;
        while (head) |task| {
            head = task.batch_next;
            task.batch_next = null;
            task.batch_queued = false;
            if (!task.queued) {
                task.queued = true;
                if (self.tail) |tail| tail.next = task else self.head = task;
                self.tail = task;
                enqueued_any = true;
            }
        }
        const wake = if (notify_wake and enqueued_any) self.wake else null;
        self.mutex.unlock(self.backing);
        if (wake) |w| w.notify(w.context);
    }

    fn fireExpiredTimersAt(self: *Self, now_ns: i96, notify_wake: bool) void {
        if (self.firing_timers) return;
        const wheel = self.timers orelse return;
        if (wheel.isEmpty()) return;
        _ = wheel.prepareExpired(now_ns);
        if (!wheel.hasFiring()) return;

        self.firing_timers = true;
        defer self.firing_timers = false;
        self.beginEnqueueBatch();
        defer self.endEnqueueBatch(notify_wake);

        while (wheel.popFiring()) |node| {
            const timer: *Timer = @fieldParentPtr("node", node);
            timer.on_fire(timer.context);
        }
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

    fn removeQueued(self: *Self, task: *Task) bool {
        self.mutex.lockUncancelable(self.backing);
        defer self.mutex.unlock(self.backing);
        if (task.queued) {
            var prev: ?*Task = null;
            var current = self.head;
            while (current) |item| {
                if (item == task) {
                    if (prev) |previous| previous.next = item.next else self.head = item.next;
                    if (self.tail == item) self.tail = prev;
                    item.next = null;
                    item.queued = false;
                    return true;
                }
                prev = item;
                current = item.next;
            }
            return false;
        }
        if (!task.batch_queued) return false;
        var prev: ?*Task = null;
        var current = self.batch_head;
        while (current) |item| {
            if (item == task) {
                if (prev) |previous| previous.batch_next = item.batch_next else self.batch_head = item.batch_next;
                if (self.batch_tail == item) self.batch_tail = prev;
                item.batch_next = null;
                item.batch_queued = false;
                return true;
            }
            prev = item;
            current = item.batch_next;
        }
        return false;
    }

    fn next(self: *Self, wait: bool) ?*Task {
        var now: i96 = 0;
        var has_now = false;
        if (self.hasTimers()) {
            now = Io.Clock.awake.now(self.backing).toNanoseconds();
            has_now = true;
            self.fireExpiredTimersAt(now, false);
        }
        self.mutex.lockUncancelable(self.backing);
        defer self.mutex.unlock(self.backing);
        while (self.head == null) {
            if (!wait) return null;
            if (self.timers) |wheel| {
                if (!wheel.isEmpty()) {
                    if (!has_now) {
                        now = Io.Clock.awake.now(self.backing).toNanoseconds();
                        has_now = true;
                    }
                    const earliest = wheel.earliestDeadlineNs(now).?;
                    if (earliest <= now) {
                        self.mutex.unlock(self.backing);
                        now = Io.Clock.awake.now(self.backing).toNanoseconds();
                        self.fireExpiredTimersAt(now, false);
                        self.mutex.lockUncancelable(self.backing);
                        continue;
                    }
                    const old = self.backing.swapCancelProtection(.blocked);
                    defer _ = self.backing.swapCancelProtection(old);
                    self.ready.waitTimeout(self.backing, &self.mutex, .{
                        .deadline = .{ .raw = .fromNanoseconds(earliest), .clock = .awake },
                    }) catch |err| switch (err) {
                        error.Timeout => {},
                        error.Canceled => unreachable,
                    };
                    self.mutex.unlock(self.backing);
                    now = Io.Clock.awake.now(self.backing).toNanoseconds();
                    self.fireExpiredTimersAt(now, false);
                    self.mutex.lockUncancelable(self.backing);
                    continue;
                }
            }
            self.ready.waitUncancelable(self.backing, &self.mutex);
        }
        const task = self.head.?;
        self.head = task.next;
        if (self.head == null) self.tail = null;
        task.next = null;
        task.queued = false;
        // A native wake can be coalesced; preserve readiness for the next
        // event-loop turn if a non-blocking dispatch consumed one runnable task.
        if (!wait and self.head != null) if (self.wake) |wake| wake.notify(wake.context);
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
        const inline_cap = 64;
        const inline_align = 16;

        inline_buf: [inline_cap]u8 align(inline_align) = undefined,
        allocation: ?[]u8 = null,
        length: usize = 0,
        alignment: Alignment = .of(u8),

        fn init(allocator: Allocator, length: usize, alignment: Alignment) !Bytes {
            if (length == 0) return .{ .length = 0, .alignment = alignment };
            if (length <= inline_cap and alignment.toByteUnits() <= inline_align) {
                return .{ .length = length, .alignment = alignment };
            }
            const ptr = allocator.rawAlloc(length, alignment, @returnAddress()) orelse return error.OutOfMemory;
            return .{ .allocation = ptr[0..length], .length = length, .alignment = alignment };
        }

        fn slice(self: *Bytes) []u8 {
            if (self.allocation) |buf| return buf[0..self.length];
            if (self.length == 0) {
                const empty: [*]u8 = @ptrFromInt(self.alignment.toByteUnits());
                return empty[0..0];
            }
            return self.inline_buf[0..self.length];
        }

        fn deinit(self: *Bytes, allocator: Allocator) void {
            if (self.allocation) |buf| {
                allocator.rawFree(buf, self.alignment, @returnAddress());
                self.allocation = null;
            }
        }
    };

    const WorkerWait = struct {
        context: *anyopaque,
        cancel: *const fn (*anyopaque) void,
    };

    const CancelState = enum { none, canceling, canceled };

    const Task = struct {
        scheduler: *Self,
        fiber: native.Fiber = undefined,
        has_cached_stack: bool = false,
        args: Bytes = .{},
        result: Bytes = .{},
        start: union(enum) {
            future: *const fn (*const anyopaque, *anyopaque) void,
            group: *const fn (*const anyopaque) void,
        },
        next: ?*Task = null,
        queued: bool = false,
        batch_next: ?*Task = null,
        batch_queued: bool = false,
        started: bool = false,
        done: bool = false,
        cancel_state: CancelState = .none,
        cancel_protection: Io.CancelProtection = .unblocked,
        waiter: ?*Task = null,
        waiting: union(enum) { none, future: *Task, group: *GroupState, worker: WorkerWait } = .none,
        group: ?*GroupState = null,
        event_context: ?*anyopaque = null,
        group_prev: ?*Task = null,
        group_next: ?*Task = null,

        fn entry(context: *anyopaque) noreturn {
            const self: *Task = @ptrCast(@alignCast(context));
            self.started = true;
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
            self.cancel_state = .canceling;
            if (self.cancel_protection == .blocked) return;
            switch (self.waiting) {
                .none => {},
                .future => |task| task.requestCancel(),
                .group => |group| group.requestCancel(self.scheduler),
                .worker => |worker| worker.cancel(worker.context),
            }
        }
    };

    fn createTask(self: *Self, result_len: usize, result_alignment: Alignment, context: []const u8, context_alignment: Alignment, start: @FieldType(Task, "start")) !*Task {
        self.assertOwner();
        var cached_stack: ?native.Stack = null;
        const task = if (self.free_tasks) |reused| blk: {
            self.free_tasks = reused.next;
            self.free_task_count -= 1;
            if (reused.has_cached_stack) {
                cached_stack = reused.fiber.mapping;
                reused.has_cached_stack = false;
            }
            break :blk reused;
        } else try self.allocator.create(Task);
        errdefer {
            if (cached_stack) |stack| {
                task.fiber.mapping = stack;
                task.has_cached_stack = true;
                task.next = self.free_tasks;
                self.free_tasks = task;
                self.free_task_count += 1;
            } else if (self.free_task_count < max_cached_tasks) {
                task.has_cached_stack = false;
                task.next = self.free_tasks;
                self.free_tasks = task;
                self.free_task_count += 1;
            } else {
                self.allocator.destroy(task);
            }
        }
        var args = try Bytes.init(self.allocator, context.len, context_alignment);
        errdefer args.deinit(self.allocator);
        @memcpy(args.slice(), context);
        var result = try Bytes.init(self.allocator, result_len, result_alignment);
        errdefer result.deinit(self.allocator);
        task.* = .{ .scheduler = self, .args = args, .result = result, .start = start };
        try task.fiber.init(Task.entry, task, cached_stack);
        self.live += 1;
        return task;
    }

    fn destroyTask(self: *Self, task: *Task) void {
        std.debug.assert(task.done and !task.queued);
        task.args.deinit(self.allocator);
        task.result.deinit(self.allocator);
        self.live -= 1;
        if (self.free_task_count < max_cached_tasks) {
            if (task.fiber.deinit(true)) |stack| {
                task.fiber.mapping = stack;
                task.has_cached_stack = true;
            } else {
                task.has_cached_stack = false;
            }
            task.next = self.free_tasks;
            self.free_tasks = task;
            self.free_task_count += 1;
            return;
        }
        _ = task.fiber.deinit(false);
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

    fn awaitTaskInner(self: *Self, task: *Task, result: []u8, propagate_cancel: bool) void {
        self.assertOwner();
        if (!task.done) {
            if (self.current) |current| {
                std.debug.assert(task != current and task.waiter == null);
                task.waiter = current;
                if (propagate_cancel) {
                    current.waiting = .{ .future = task };
                    if (current.cancel_state == .canceling and current.cancel_protection == .unblocked) {
                        task.requestCancel();
                    }
                }
                self.suspendFiber();
                current.waiting = .none;
                if (propagate_cancel and current.cancel_state == .canceling and current.cancel_protection == .unblocked and task.cancel_state == .canceled) {
                    // The child acknowledged the propagated cancelation; mark
                    // it acknowledged on the parent so the next cancelation
                    // point does not fire a second time, while still allowing
                    // `io.recancel()`.
                    current.cancel_state = .canceled;
                }
            } else while (!task.done) self.resumeTask(self.next(true).?);
        }
        std.debug.assert(task.done);
        @memcpy(result, task.result.slice());
        self.destroyTask(task);
    }

    fn awaitTask(context: ?*anyopaque, future: *Io.AnyFuture, result: []u8, _: Alignment) void {
        const self = fromOpaque(context);
        const task: *Task = @ptrCast(@alignCast(future));
        self.awaitTaskInner(task, result, true);
    }

    fn cancelTask(context: ?*anyopaque, future: *Io.AnyFuture, result: []u8, _: Alignment) void {
        const self = fromOpaque(context);
        self.assertOwner();
        const task: *Task = @ptrCast(@alignCast(future));
        task.requestCancel();
        self.awaitTaskInner(task, result, false);
    }

    /// Removes and destroys a future whose task is still queued, writing the
    /// caller-supplied cancellation result. Returns false when the task has
    /// already started or completed, in which case the caller must cancel or
    /// await it normally.
    pub fn cancelUnstarted(serial: Io, future: anytype, canceled: @TypeOf(future.*.result)) bool {
        if (serial.vtable != &vtable) return false;
        const self = fromOpaque(serial.userdata);
        self.assertOwner();
        const any_future = future.any_future orelse return false;
        const task: *Task = @ptrCast(@alignCast(any_future));
        if (task.started or task.done or task.waiter != null) return false;
        if (!self.removeQueued(task)) return false;
        task.done = true;
        future.result = canceled;
        future.any_future = null;
        self.destroyTask(task);
        return true;
    }

    /// Request cancellation of the current tasks without waiting for their
    /// workers. Later tasks can use the same group. Its owner must still
    /// await or cancel the group before releasing the tasks' backing data.
    pub fn cancelCurrentTasks(serial: Io, group: *Io.Group) void {
        std.debug.assert(isWorkerIo(serial));
        const self = fromOpaque(serial.userdata);
        self.assertOwner();
        const token = group.token.load(.acquire) orelse return;
        const state: *GroupState = @ptrCast(@alignCast(token));
        state.cancelMembers(self);
    }

    const GroupState = struct {
        group: *Io.Group,
        head: ?*Task = null,
        waiter: ?*Task = null,
        canceled: bool = false,

        fn requestCancel(self: *GroupState, scheduler: *Self) void {
            self.canceled = true;
            self.cancelMembers(scheduler);
        }

        fn cancelMembers(self: *GroupState, scheduler: *Self) void {
            scheduler.beginEnqueueBatch();
            defer scheduler.endEnqueueBatch(true);
            var task = self.head;
            while (task) |item| : (task = item.group_next) item.requestCancel();
        }
    };

    fn groupState(self: *Self, group: *Io.Group) !*GroupState {
        if (group.token.load(.acquire)) |token| return @ptrCast(@alignCast(token));
        const state = if (self.free_group_state) |cached| blk: {
            self.free_group_state = null;
            break :blk cached;
        } else try self.allocator.create(GroupState);
        state.* = .{ .group = group };
        group.token.store(state, .release);
        return state;
    }

    fn releaseGroupState(self: *Self, state: *GroupState) void {
        if (self.free_group_state == null) {
            self.free_group_state = state;
        } else {
            self.allocator.destroy(state);
        }
    }

    fn groupConcurrent(context: ?*anyopaque, group: *Io.Group, args: []const u8, args_alignment: Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!void {
        const self = fromOpaque(context);
        self.enqueue(try self.createGroupTask(group, args, args_alignment, start));
    }

    /// Start a native event on the owner thread and return at its first
    /// suspension or completion. The group owns its remaining lifetime.
    pub fn dispatchEvent(self: *Self, group: *Io.Group, comptime handler: anytype, args: std.meta.ArgsTuple(@TypeOf(handler))) Io.ConcurrentError!void {
        std.debug.assert(self.current == null);
        const Entry = struct {
            fn start(context: *const anyopaque) void {
                const owned: *const @TypeOf(args) = @ptrCast(@alignCast(context));
                @call(.auto, handler, owned.*);
            }
        };
        const task = try self.createGroupTask(group, std.mem.asBytes(&args), .of(@TypeOf(args)), Entry.start);
        self.resumeTask(task);
    }

    /// Event data belongs to the active fiber across yields, including when
    /// the next native event is dispatched before this one resumes.
    pub fn currentEventContext(self: *Self) ?*anyopaque {
        const current = self.current orelse return null;
        return current.event_context;
    }

    pub fn setEventContext(self: *Self, context: ?*anyopaque) void {
        self.current.?.event_context = context;
    }

    fn createGroupTask(self: *Self, group: *Io.Group, args: []const u8, args_alignment: Alignment, start: *const fn (*const anyopaque) void) Io.ConcurrentError!*Task {
        self.assertOwner();
        const state = self.groupState(group) catch return error.ConcurrencyUnavailable;
        const task = self.createTask(0, .of(u8), args, args_alignment, .{ .group = start }) catch {
            if (state.head == null) {
                group.token.store(null, .release);
                self.releaseGroupState(state);
            }
            return error.ConcurrencyUnavailable;
        };
        task.group = state;
        task.group_prev = null;
        task.group_next = state.head;
        if (state.head) |head| head.group_prev = task;
        state.head = task;
        task.cancel_state = if (state.canceled) .canceling else .none;
        return task;
    }

    fn groupAsync(context: ?*anyopaque, group: *Io.Group, args: []const u8, args_alignment: Alignment, start: *const fn (*const anyopaque) void) void {
        groupConcurrent(context, group, args, args_alignment, start) catch start(args.ptr);
    }

    fn finishGroupTask(self: *Self, task: *Task) void {
        const state = task.group.?;
        if (task.group_prev) |prev| prev.group_next = task.group_next else state.head = task.group_next;
        if (task.group_next) |next_task| next_task.group_prev = task.group_prev;
        self.destroyTask(task);
        if (state.head != null) return;
        state.group.token.store(null, .release);
        if (state.waiter) |waiter| {
            // The group state is freed before its waiter resumes; cancellation
            // in the intervening turn must not follow a stale group pointer.
            waiter.waiting = .none;
            self.enqueue(waiter);
        }
        self.releaseGroupState(state);
    }

    fn waitGroup(self: *Self, group: *Io.Group, state: *GroupState, propagate_cancel: bool) void {
        if (self.current) |current| {
            std.debug.assert(state.waiter == null);
            state.waiter = current;
            if (propagate_cancel) {
                current.waiting = .{ .group = state };
                if (current.cancel_state == .canceling and current.cancel_protection == .unblocked) {
                    state.requestCancel(self);
                }
            }
            self.suspendFiber();
            current.waiting = .none;
            return;
        }
        while (group.token.load(.acquire) != null) self.resumeTask(self.next(true).?);
    }

    fn groupAwait(context: ?*anyopaque, group: *Io.Group, token: *anyopaque) Io.Cancelable!void {
        const self = fromOpaque(context);
        self.assertOwner();
        const state: *GroupState = @ptrCast(@alignCast(token));
        self.waitGroup(group, state, true);
        return checkCancel(context);
    }

    fn groupCancel(context: ?*anyopaque, group: *Io.Group, token: *anyopaque) void {
        const self = fromOpaque(context);
        self.assertOwner();
        const state: *GroupState = @ptrCast(@alignCast(token));
        state.requestCancel(self);
        self.waitGroup(group, state, false);
    }

    fn checkCancel(context: ?*anyopaque) Io.Cancelable!void {
        const self = fromOpaque(context);
        if (self.owner != std.Thread.getCurrentId()) {
            return self.backing.vtable.checkCancel(self.backing.userdata);
        }
        if (self.current) |current| {
            if (current.cancel_state == .canceling and current.cancel_protection == .unblocked) {
                current.cancel_state = .canceled;
                return error.Canceled;
            }
        }
    }

    fn recancel(context: ?*anyopaque) void {
        const self = fromOpaque(context);
        if (self.owner != std.Thread.getCurrentId()) {
            self.backing.vtable.recancel(self.backing.userdata);
            return;
        }
        if (self.current) |current| {
            std.debug.assert(current.cancel_state == .canceled);
            current.cancel_state = .canceling;
        }
    }

    fn swapCancelProtection(context: ?*anyopaque, new: Io.CancelProtection) Io.CancelProtection {
        const self = fromOpaque(context);
        if (self.owner != std.Thread.getCurrentId()) {
            return self.backing.vtable.swapCancelProtection(self.backing.userdata, new);
        }
        const current = self.current orelse return .unblocked;
        const old = current.cancel_protection;
        current.cancel_protection = new;
        return old;
    }

    fn batchAwaitAsync(context: ?*anyopaque, batch: *Io.Batch) Io.Cancelable!void {
        const self = fromOpaque(context);
        if (builtin.os.tag != .windows) {
            return self.forward("batchAwaitAsync", .{ context, batch });
        }
        // On Windows `Io.Threaded` ties overlapped batch completions to the
        // submitting OS thread via APCs, which cannot survive dispatch across
        // arbitrary backing pool threads. Drain submitted ops via `operate`
        // so every wait stays cooperative and leaves `batch.pending` empty.
        var tail_index = batch.completed.tail;
        defer batch.completed.tail = tail_index;
        var index = batch.submitted.head;
        errdefer batch.submitted.head = index;
        while (index != .none) {
            const storage = &batch.storage[index.toIndex()];
            const submission = &storage.submission;
            const next_index = submission.node.next;
            const result = try self.forward("operate", .{ context, submission.operation });
            switch (tail_index) {
                .none => batch.completed.head = index,
                else => batch.storage[tail_index.toIndex()].completion.node.next = index,
            }
            storage.* = .{ .completion = .{ .node = .{ .next = .none }, .result = result } };
            tail_index = index;
            index = next_index;
        }
        batch.submitted = .empty;
    }

    fn batchAwaitConcurrent(context: ?*anyopaque, batch: *Io.Batch, timeout: Io.Timeout) Io.Batch.AwaitConcurrentError!void {
        const self = fromOpaque(context);
        if (builtin.os.tag != .windows) {
            return self.forward("batchAwaitConcurrent", .{ context, batch, timeout });
        }
        try checkCancel(context);
        return error.ConcurrencyUnavailable;
    }

    fn batchCancel(context: ?*anyopaque, batch: *Io.Batch) void {
        const self = fromOpaque(context);
        if (builtin.os.tag != .windows) {
            self.forward("batchCancel", .{ context, batch });
            return;
        }
        std.debug.assert(batch.pending.head == .none and batch.userdata == null);
    }

    fn sleepTask(context: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
        const self = fromOpaque(context);
        if (self.owner != std.Thread.getCurrentId()) {
            return self.backing.vtable.sleep(self.backing.userdata, timeout);
        }
        const current = self.current orelse {
            if (self.live == 0 and !self.hasTimers()) {
                return self.backing.vtable.sleep(self.backing.userdata, timeout);
            }
            const RootSleep = struct {
                fn run(runtime: *Self, t: Io.Timeout) Io.Cancelable!void {
                    return sleepTask(runtime, t);
                }
            };
            const serial = self.io();
            var future = serial.concurrent(RootSleep.run, .{ self, timeout }) catch {
                return self.backing.vtable.sleep(self.backing.userdata, timeout);
            };
            return future.await(serial);
        };
        try checkCancel(self);

        const SleepWait = struct {
            scheduler: *Self,
            task: *Task,
            timer: Timer = .{},
            fired: bool = false,
            canceled: bool = false,

            fn onFire(ctx: *anyopaque) void {
                const w: *@This() = @ptrCast(@alignCast(ctx));
                if (w.canceled) return;
                w.fired = true;
                w.scheduler.enqueueOwner(w.task);
            }

            fn onCancel(ctx: *anyopaque) void {
                const w: *@This() = @ptrCast(@alignCast(ctx));
                if (w.fired or w.canceled) return;
                _ = w.timer.cancel();
                w.canceled = true;
                w.scheduler.enqueueOwner(w.task);
            }
        };

        var now_hint_ns: ?i96 = null;
        const deadline_ns: ?i96 = switch (timeout) {
            .none => null,
            .duration => |d| switch (d.clock) {
                .awake, .boot, .real => blk: {
                    if (d.raw.nanoseconds <= 0) return;
                    const now = Io.Clock.awake.now(self.backing).toNanoseconds();
                    now_hint_ns = now;
                    break :blk now + d.raw.nanoseconds;
                },
                else => return self.forward("sleep", .{ context, timeout }),
            },
            .deadline => |ts| switch (ts.clock) {
                .awake => blk: {
                    const now = Io.Clock.awake.now(self.backing).toNanoseconds();
                    if (ts.raw.nanoseconds <= now) return;
                    now_hint_ns = now;
                    break :blk ts.raw.nanoseconds;
                },
                else => return self.forward("sleep", .{ context, timeout }),
            },
        };

        var wait_node: SleepWait = .{ .scheduler = self, .task = current };
        if (deadline_ns) |deadline| {
            wait_node.timer.startWithNow(self.io(), deadline, now_hint_ns, &wait_node, SleepWait.onFire) catch {
                return self.forward("sleep", .{ context, timeout });
            };
        }
        current.waiting = .{ .worker = .{ .context = &wait_node, .cancel = SleepWait.onCancel } };
        self.suspendFiber();
        current.waiting = .none;
        _ = wait_node.timer.cancel();
        if (wait_node.canceled) return checkCancel(self);
    }

    fn lockStderr(context: ?*anyopaque, terminal_mode: ?Io.Terminal.Mode) Io.Cancelable!Io.LockedStderr {
        const self = fromOpaque(context);
        if (self.owner == std.Thread.getCurrentId()) try checkCancel(context);
        return self.backing.vtable.lockStderr(self.backing.userdata, terminal_mode);
    }

    fn tryLockStderr(context: ?*anyopaque, terminal_mode: ?Io.Terminal.Mode) Io.Cancelable!?Io.LockedStderr {
        const self = fromOpaque(context);
        if (self.owner == std.Thread.getCurrentId()) try checkCancel(context);
        return self.backing.vtable.tryLockStderr(self.backing.userdata, terminal_mode);
    }

    /// A cooperative RPC can suspend only from a dispatched fiber: a root-level
    /// await does not dispatch an event-loop host's queue.
    pub fn inFiber(serial: Io) bool {
        if (serial.vtable != &vtable) return false;
        const self = fromOpaque(serial.userdata);
        if (self.owner != std.Thread.getCurrentId()) return false;
        return self.current != null;
    }

    /// Thread-safe handle that wakes a parked `WorkerIo` fiber directly onto
    /// its owner thread without spawning a backing thread-pool task.
    pub const FiberWaiter = struct {
        scheduler: *Self,
        task: *Task,

        pub fn wake(self: FiberWaiter) void {
            if (self.scheduler.owner == std.Thread.getCurrentId() and self.scheduler.batch_depth > 0) {
                self.scheduler.enqueueOwner(self.task);
            } else {
                self.scheduler.enqueue(self.task);
            }
        }
    };

    /// Returns a `FiberWaiter` for the currently executing fiber, or `null`
    /// when `serial` is not a `WorkerIo` or is running outside a fiber.
    pub fn currentWaiter(serial: Io) ?FiberWaiter {
        if (serial.vtable != &vtable) return null;
        const self = fromOpaque(serial.userdata);
        if (self.owner != std.Thread.getCurrentId()) return null;
        const current = self.current orelse return null;
        return .{ .scheduler = self, .task = current };
    }

    /// Registers a cancelation callback for a fiber about to suspend via
    /// `suspendParked`. The caller must hold its own synchronization lock so
    /// a concurrent `FiberWaiter.wake` cannot race with registration.
    pub fn armPark(serial: Io, context: *anyopaque, cancel_fn: *const fn (*anyopaque) void) void {
        const self = fromOpaque(serial.userdata);
        self.assertOwner();
        const current = self.current.?;
        current.waiting = .{ .worker = .{ .context = context, .cancel = cancel_fn } };
    }

    /// Suspends the current fiber after `armPark` and clears its wait hook on
    /// resumption.
    pub fn suspendParked(serial: Io) void {
        const self = fromOpaque(serial.userdata);
        self.assertOwner();
        const current = self.current.?;
        self.suspendFiber();
        current.waiting = .none;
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
        // run inline when no sibling fibers exist, or enter a structured scope
        // so sibling fibers can keep progressing while the wait runs.
        if (self.owner != std.Thread.getCurrentId()) return @call(.auto, function, args);
        const current = self.current orelse {
            if (self.live == 0) return @call(.auto, function, args);
            const RootCall = struct {
                fn run(runtime: *Self, run_function: *const Fn, original_args: std.meta.ArgsTuple(Fn)) Result {
                    return runtime.executeWorker(Fn, run_function, original_args);
                }
            };
            const serial = self.io();
            var future = serial.concurrent(RootCall.run, .{ self, function, args }) catch return @call(.auto, function, args);
            return future.await(serial);
        };
        const cancelable = comptime canCancel(Result);
        if (cancelable) {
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
        if (cancelable) {
            current.waiting = .{ .worker = .{ .context = &work, .cancel = Work.cancel } };
            if (current.cancel_state == .canceling and current.cancel_protection == .unblocked) Work.cancel(&work);
        }
        self.suspendFiber();
        current.waiting = .none;
        if (work.cancellation) |*cancellation| {
            cancellation.await(self.backing);
        } else {
            work.future.await(self.backing);
        }
        if (cancelable) {
            if (work.result) |_| {} else |err| {
                if (err == error.Canceled and current.cancel_state == .canceling) {
                    current.cancel_state = .canceled;
                }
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
        const names = .{ "crashHandler", "now", "clockResolution", "futexWake", "unlockStderr", "processReplace", "processSetCurrentDir", "processSetCurrentPath" };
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
        const overrides = .{
            .async = asyncTask,
            .concurrent = concurrentTask,
            .await = awaitTask,
            .cancel = cancelTask,
            .groupAsync = groupAsync,
            .groupConcurrent = groupConcurrent,
            .groupAwait = groupAwait,
            .groupCancel = groupCancel,
            .checkCancel = checkCancel,
            .recancel = recancel,
            .swapCancelProtection = swapCancelProtection,
            .batchAwaitAsync = batchAwaitAsync,
            .batchAwaitConcurrent = batchAwaitConcurrent,
            .batchCancel = batchCancel,
            .sleep = sleepTask,
            .lockStderr = lockStderr,
            .tryLockStderr = tryLockStderr,
        };
        var result: Io.VTable = undefined;
        inline for (@typeInfo(Io.VTable).@"struct".field_names) |name| {
            @field(result, name) = if (@hasField(@TypeOf(overrides), name)) @field(overrides, name) else Forward(name).call;
        }
        return result;
    }
};
