// Worker completion and timer delivery for the terminal window. This adapts
// the browser event loop used by promises and RunOnceScheduler.
const std = @import("std");
const WorkerIo = @import("ui").WorkerIo;

/// Window tasks may await detached work without moving their continuation or
/// editor state to the backing worker thread. Standalone owners keep their
/// supplied Io.
pub fn workerCall(io: std.Io, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
    return WorkerIo.workerCall(io, function, args);
}

pub fn backingIo(io: std.Io) std.Io {
    return WorkerIo.backingIo(io);
}

pub const Wake = struct {
    context: *anyopaque,
    signal: *const fn (*anyopaque) void,
};

/// Global window events corresponding to the browser resize and capturing
/// pointer events. The terminal host delivers them before layout or input.
pub const WindowEvent = enum { resize, pointer_down, pointer_up };
pub const WindowEventEmitter = @import("event.zig").Emitter(WindowEvent);

/// Window/client coordinates stay independent of the hit-tested editor's
/// local surface. Capture mirrors window mousemove/mouseup listeners.
pub const PointerInput = struct {
    kind: enum { down, move, up, click, wheel },
    x: usize,
    y: usize,
};
pub const PointerCapture = struct {
    context: *anyopaque,
    dispatch: *const fn (*anyopaque, PointerInput) bool,
    cancel: *const fn (*anyopaque) void,
};

pub const Queue = struct {
    io: std.Io,
    /// The native window supplies its serial `WorkerIo` executor. Standalone
    /// callers retain their original Io and callback-only dispatch.
    scheduler: ?*WorkerIo = null,
    mutex: std.Io.Mutex = .init,
    scheduled: std.DoublyLinkedList = .{},
    idle: std.DoublyLinkedList = .{},
    wake: ?Wake = null,
    window_events: ?WindowEventEmitter = null,
    handlers: std.Io.Group = .init,
    handler_redraw: bool = false,
    root_input: InputContext = .{},
    pointer_capture: ?PointerCapture = null,

    pub const InputContext = struct {
        pointer: ?PointerInput = null,
        source: ?enum { keyboard, mouse } = null,
    };

    pub fn selectionFlashHost(self: *Queue) ?@import("ui").SelectionFlash.Host {
        return .{ .scheduler = self.scheduler orelse return null, .repaint = .{ .context = self, .notify = requestRedraw } };
    }

    fn requestRedraw(context: *anyopaque) void {
        const self: *Queue = @ptrCast(@alignCast(context));
        self.handler_redraw = true;
    }

    pub fn inputContext(self: *Queue) *InputContext {
        if (self.scheduler) |scheduler| if (scheduler.currentEventContext()) |context| {
            return @ptrCast(@alignCast(context));
        };
        return &self.root_input;
    }

    /// Run the synchronous prefix before the next native event. The window
    /// owns the continuation if the handler suspends.
    pub fn dispatchEvent(self: *Queue, comptime handler: anytype, args: std.meta.ArgsTuple(@TypeOf(handler))) std.Io.ConcurrentError!void {
        if (self.scheduler) |scheduler| {
            try scheduler.dispatchEvent(&self.handlers, handler, args);
        } else @call(.auto, handler, args);
    }

    pub fn joinHandlers(self: *Queue) void {
        self.handlers.cancel(self.io);
    }

    pub fn initWithWorkerIo(scheduler: *WorkerIo) Queue {
        return .{ .io = scheduler.io(), .scheduler = scheduler };
    }

    pub fn initWithWorkerIoAndEvents(allocator: std.mem.Allocator, scheduler: *WorkerIo) Queue {
        return .{ .io = scheduler.io(), .scheduler = scheduler, .window_events = .init(allocator) };
    }

    pub fn fireWindowEvent(self: *Queue, event: WindowEvent) void {
        if (self.window_events) |*emitter| emitter.fire(event) catch {};
    }

    /// Called once per native input before hit testing. A captured move or
    /// release belongs to the owner even outside its original editor pane.
    pub fn beginPointerInput(self: *Queue, input: PointerInput) bool {
        self.inputContext().pointer = input;
        const capture = self.pointer_capture orelse return false;
        switch (input.kind) {
            .down => {
                self.pointer_capture = null;
                capture.cancel(capture.context);
                return false;
            },
            .up, .click => self.pointer_capture = null,
            .wheel => return false,
            .move => {},
        }
        return capture.dispatch(capture.context, input);
    }

    pub fn endPointerInput(self: *Queue) void {
        self.inputContext().pointer = null;
    }

    pub fn capturePointer(self: *Queue, capture: PointerCapture) void {
        if (self.pointer_capture) |previous| {
            if (previous.context != capture.context) {
                self.pointer_capture = null;
                previous.cancel(previous.context);
            }
        }
        self.pointer_capture = capture;
    }

    pub fn releasePointer(self: *Queue, context: *anyopaque) void {
        if (self.pointer_capture) |capture| {
            if (capture.context == context) self.pointer_capture = null;
        }
    }

    pub fn deinitWindowEvents(self: *Queue) void {
        self.joinHandlers();
        self.setWake(null);
        if (self.pointer_capture) |capture| {
            self.pointer_capture = null;
            capture.cancel(capture.context);
        }
        self.inputContext().pointer = null;
        if (self.window_events) |*emitter| emitter.deinit();
        self.window_events = null;
    }

    /// Queue synchronization is also called from true background workers;
    /// it must never suspend a fiber while holding the queue lock.
    pub fn workerIo(self: *const Queue) std.Io {
        return if (self.scheduler) |scheduler| scheduler.backing else self.io;
    }

    pub fn setWake(self: *Queue, wake: ?Wake) void {
        const worker = self.workerIo();
        self.mutex.lockUncancelable(worker);
        self.wake = wake;
        self.mutex.unlock(worker);
        if (self.scheduler) |scheduler| scheduler.setWake(if (wake) |w| .{ .context = w.context, .notify = w.signal } else null);
    }

    pub fn nextTimeout(self: *Queue, now: i64, maximum: i32) i32 {
        var limit = maximum;
        if (self.scheduler) |scheduler| {
            if (scheduler.nextTimeoutMs(limit)) |ms| {
                if (ms == 0) return 0;
                limit = @min(limit, ms);
            }
        }
        const worker = self.workerIo();
        self.mutex.lockUncancelable(worker);
        defer self.mutex.unlock(worker);
        if (self.handler_redraw or self.idle.first != null) return 0;
        const node = self.scheduled.first orelse return limit;
        const task: *Task = @alignCast(@fieldParentPtr("node", node));
        return @intCast(std.math.clamp(task.at.? -| now, 0, limit));
    }

    /// One batch per turn lets input and paint run between result batches.
    /// Due work (including an idle callback's timeout) precedes idle work;
    /// otherwise the next idle callback runs in registration order.
    pub fn dispatch(self: *Queue, now: i64) bool {
        return self.dispatchChecked(now) catch false;
    }

    pub fn dispatchChecked(self: *Queue, now: i64) std.Io.ConcurrentError!bool {
        if (self.scheduler) |scheduler| _ = scheduler.dispatch();
        const worker = self.workerIo();
        self.mutex.lockUncancelable(worker);
        const first = self.scheduled.first;
        const ready = self.idle.first != null or if (first) |node| @as(*Task, @alignCast(@fieldParentPtr("node", node))).at.? <= now else false;
        self.mutex.unlock(worker);
        if (ready) try self.dispatchEvent(runNext, .{ self, now });
        const redraw = self.handler_redraw;
        self.handler_redraw = false;
        return redraw;
    }

    fn runNext(self: *Queue, now: i64) void {
        const worker = self.workerIo();
        self.mutex.lockUncancelable(worker);
        const due: ?*Task = if (self.scheduled.first) |node| blk: {
            const task: *Task = @alignCast(@fieldParentPtr("node", node));
            break :blk if (task.at.? <= now) task else null;
        } else null;
        const task = due orelse if (self.idle.first) |node| @as(*Task, @alignCast(@fieldParentPtr("idle_node", node))) else {
            self.mutex.unlock(worker);
            return;
        };
        self.scheduled.remove(&task.node);
        if (task.idle) self.idle.remove(&task.idle_node);
        task.at = null;
        self.mutex.unlock(worker);
        if (task.run(task.context, now, task.progress)) self.handler_redraw = true;
    }
};

pub const Callback = *const fn (*anyopaque, i64, bool) bool;
pub const Task = struct {
    queue: ?*Queue = null,
    context: *anyopaque = undefined,
    run: Callback = undefined,
    progress: bool = false,
    /// Native adaptation of runWhenWindowIdle: this task can be dispatched
    /// ahead of its deadline when there is no due window work. A deadline of
    /// maxInt(i64) means there is no timeout.
    idle: bool = false,
    node: std.DoublyLinkedList.Node = .{},
    idle_node: std.DoublyLinkedList.Node = .{},
    at: ?i64 = null,
    detached: bool = false,

    /// Removes a scheduled task from its owner queue. Safe to call when the
    /// task already ran or was never scheduled; `run` is not called after a
    /// successful cancel that happens before dispatch removed the node.
    pub fn cancel(self: *Task) void {
        const queue = self.queue orelse return;
        const worker = queue.workerIo();
        queue.mutex.lockUncancelable(worker);
        defer queue.mutex.unlock(worker);
        self.removeLocked(queue);
    }

    /// Retire a job's delivery before joining its worker. A concurrent post
    /// either precedes this removal or observes the detached flag.
    pub fn detach(self: *Task) void {
        const queue = self.queue orelse return;
        const worker = queue.workerIo();
        queue.mutex.lockUncancelable(worker);
        defer queue.mutex.unlock(worker);
        self.detached = true;
        self.removeLocked(queue);
    }

    fn removeLocked(self: *Task, queue: *Queue) void {
        if (self.at == null) return;
        queue.scheduled.remove(&self.node);
        if (self.idle) queue.idle.remove(&self.idle_node);
        self.at = null;
    }

    pub fn post(self: *Task) void {
        const queue = self.queue orelse return;
        self.schedule(@import("timeCompat.zig").milliTimestamp(queue.workerIo()));
    }

    pub fn schedule(self: *Task, at: ?i64) void {
        const queue = self.queue orelse return;
        const worker = queue.workerIo();
        queue.mutex.lockUncancelable(worker);
        defer queue.mutex.unlock(worker);
        if (self.detached or self.at == at or (self.progress and self.at != null and at != null)) return;
        const was_scheduled = self.at != null;
        if (was_scheduled) {
            queue.scheduled.remove(&self.node);
            if (self.idle and at == null) queue.idle.remove(&self.idle_node);
        }
        self.at = at;
        const deadline = at orelse return;
        var cursor = queue.scheduled.last;
        while (cursor) |node| : (cursor = node.prev) {
            const other: *Task = @alignCast(@fieldParentPtr("node", node));
            if (other.at.? <= deadline) break;
        }
        if (cursor) |node| queue.scheduled.insertAfter(node, &self.node) else queue.scheduled.prepend(&self.node);
        if (self.idle and !was_scheduled) queue.idle.append(&self.idle_node);
        if (self.progress) {
            if (queue.wake) |wake| wake.signal(wake.context);
        }
    }
};

test "Window dispatch prioritizes due work and runs idle callbacks in registration order" {
    const Probe = struct {
        order: *std.ArrayList(u8),
        id: u8,
        fn run(context: *anyopaque, _: i64, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.order.append(std.testing.allocator, self.id) catch unreachable;
            return true;
        }
    };
    var queue: Queue = .{ .io = std.testing.io };
    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(std.testing.allocator);
    var first: Probe = .{ .order = &order, .id = 1 };
    var second: Probe = .{ .order = &order, .id = 2 };
    var due: Probe = .{ .order = &order, .id = 3 };
    var idle_first: Task = .{ .queue = &queue, .context = &first, .run = Probe.run, .idle = true };
    var idle_second: Task = .{ .queue = &queue, .context = &second, .run = Probe.run, .idle = true };
    var timed: Task = .{ .queue = &queue, .context = &due, .run = Probe.run };
    idle_first.schedule(std.math.maxInt(i64));
    idle_second.schedule(50);
    timed.schedule(10);
    try std.testing.expectEqual(@as(i32, 0), queue.nextTimeout(0, 250));
    try std.testing.expect(queue.dispatch(10));
    try std.testing.expect(queue.dispatch(10));
    try std.testing.expectEqualSlices(u8, &.{ 3, 1 }, order.items);
    idle_second.schedule(null);
    try std.testing.expect(!queue.dispatch(10));
    try std.testing.expectEqual(@as(i32, 250), queue.nextTimeout(10, 250));

    // An idle deadline that has expired joins the timed work ordering.
    idle_first.schedule(std.math.maxInt(i64));
    idle_second.schedule(50);
    timed.schedule(60);
    try std.testing.expect(queue.dispatch(60));
    try std.testing.expect(queue.dispatch(60));
    try std.testing.expect(queue.dispatch(60));
    try std.testing.expectEqualSlices(u8, &.{ 3, 1, 2, 3, 1 }, order.items);
}

test "Detached completion cannot deliver a late worker post" {
    const Probe = struct {
        fn unexpected(_: *anyopaque, _: i64, _: bool) bool {
            unreachable;
        }
    };
    var queue = Queue{ .io = std.testing.io };
    var task = Task{ .queue = &queue, .context = &queue, .run = Probe.unexpected, .idle = true };
    task.schedule(0);
    task.detach();
    task.post();
    try std.testing.expect(!queue.dispatch(std.math.maxInt(i64)));
}

test "Window event can wait for cancellation while later input and a frame complete" {
    const Probe = struct {
        queue: *Queue,
        release: ?WorkerIo.FiberWaiter = null,
        future: std.Io.Future(void) = undefined,
        joined: bool = false,
        later_input: bool = false,
        painted: bool = false,
        preserved_input: bool = false,

        fn download(self: *@This()) void {
            const io = self.queue.io;
            self.release = WorkerIo.currentWaiter(io).?;
            // Model a transport that acknowledges cancellation only after
            // its underlying read completes.
            WorkerIo.suspendParked(io);
        }

        fn first(self: *@This()) void {
            if (!WorkerIo.inFiber(self.queue.io)) return;
            var input = Queue.InputContext{ .source = .mouse };
            self.queue.scheduler.?.setEventContext(&input);
            defer self.queue.scheduler.?.setEventContext(null);
            self.future.cancel(self.queue.io);
            self.preserved_input = self.queue.inputContext().source == .mouse;
            self.joined = true;
        }

        fn second(self: *@This()) void {
            self.later_input = WorkerIo.inFiber(self.queue.io) and self.queue.inputContext().source == null and !self.joined;
        }

        fn frame(context: *anyopaque, _: i64, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.painted = self.later_input and !self.joined and WorkerIo.inFiber(self.queue.io);
            return self.painted;
        }
    };
    var scheduler = try WorkerIo.init(std.testing.allocator, std.testing.io, .{});
    defer scheduler.deinit();
    var queue = Queue.initWithWorkerIo(&scheduler);
    var probe = Probe{ .queue = &queue };
    probe.future = try queue.io.concurrent(Probe.download, .{&probe});
    try std.testing.expect(scheduler.dispatch());
    defer {
        if (probe.release) |waiter| waiter.wake();
        queue.joinHandlers();
        probe.future.await(queue.io);
    }

    try queue.dispatchEvent(Probe.first, .{&probe});
    try queue.dispatchEvent(Probe.second, .{&probe});
    var frame = Task{ .queue = &queue, .context = &probe, .run = Probe.frame };
    frame.schedule(0);
    try std.testing.expect(try queue.dispatchChecked(0));
    try std.testing.expect(probe.painted);
    try std.testing.expect(!probe.joined);
    probe.release.?.wake();
    probe.release = null;
    queue.joinHandlers();
    try std.testing.expect(probe.joined and probe.preserved_input);
}
