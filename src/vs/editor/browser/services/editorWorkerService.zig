// Port of the diff worker lifecycle in `src/vs/editor/browser/services/editorWorkerService.ts`.
// A `ui.Worker` channel replaces the Web Worker and its message port. The
// terminal dispatches replies on its UI thread. Callers own the input until the
// reply callback runs, including when the originating editor closes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ui = @import("ui");
const dispatch = @import("../../../base/common/windowDispatch.zig");

pub const Request = struct {
    node: std.DoublyLinkedList.Node = .{},
    compute: *const fn (*Request) void,
    reply: *const fn (*Request) bool,
};

const new_worker_capacity = 64;
const DiffWorker = ui.Worker(ui.Transfer(*Request), ui.Transfer(*Request), .{ .capacity = new_worker_capacity });

const Hooks = struct {
    pub const Context = struct {
        computing: *std.atomic.Value(bool),
        stopping: *const std.atomic.Value(bool),
    };
    pub const State = struct {
        port: DiffWorker.ParentPort = undefined,
        io: Io = undefined,
        computing: *std.atomic.Value(bool) = undefined,
        stopping: *const std.atomic.Value(bool) = undefined,
    };

    pub fn setup(state: *State, context: Context, io: Io, port: DiffWorker.ParentPort) void {
        state.port = port;
        state.io = io;
        state.computing = context.computing;
        state.stopping = context.stopping;
    }

    pub fn run(state: *State) void {
        while (true) {
            var message = state.port.receive(state.io) catch return;
            const request = message.take();
            if (!state.stopping.load(.acquire)) {
                state.computing.store(true, .release);
                request.compute(request);
                state.computing.store(false, .release);
            }
            _ = state.port.postMessageOrDrop(state.io, ui.Transfer(*Request).init(request));
        }
    }
};

pub const EditorWorkerService = struct {
    const idle_timeout_ms = 5 * 60 * 1000;
    allocator: Allocator = std.heap.page_allocator,
    io_state: std.Io.Threaded,
    worker: ?*DiffWorker = null,
    computing: std.atomic.Value(bool) = .init(false),
    stopping: std.atomic.Value(bool) = .init(false),
    /// The reply `waitForReply` pulled out of the channel for `dispatchReplies`.
    peeked_reply: ?*Request = null,
    /// Requests posted or computed locally and not yet dispatched to their
    /// reply callbacks. Main-thread-only.
    pending_requests: usize = 0,
    /// Local fallback results when the worker thread cannot be started or the
    /// request port is closed. Preserves `EditorWorkerClient`'s behavior.
    fallback_replies: std.ArrayListUnmanaged(*Request) = .empty,
    last_used: i64 = 0,
    next_idle_check: i64 = 0,
    replies_ready: dispatch.Task = .{},
    idle_check: dispatch.Task = .{},

    pub fn init() EditorWorkerService {
        return .{
            .io_state = std.Io.Threaded.init(std.heap.page_allocator, .{}),
            .fallback_replies = .empty,
        };
    }

    fn workerWake(self: *EditorWorkerService) ui.WorkerIo.Wake {
        return .{ .context = self, .notify = onWorkerWake };
    }

    fn onWorkerWake(context: *anyopaque) void {
        const self: *EditorWorkerService = @ptrCast(@alignCast(context));
        self.replies_ready.post();
    }

    pub fn attachWindow(self: *EditorWorkerService, window: *dispatch.Queue) void {
        self.replies_ready = .{ .queue = window, .context = self, .run = onReplies, .progress = true };
        self.idle_check = .{ .queue = window, .context = self, .run = onIdleCheck };
        if (self.worker) |worker| worker.setWake(self.io_state.io(), self.workerWake());
    }

    fn onReplies(context: *anyopaque, _: i64, _: bool) bool {
        const self: *EditorWorkerService = @ptrCast(@alignCast(context));
        return self.dispatchReplies();
    }

    fn onIdleCheck(context: *anyopaque, now: i64, _: bool) bool {
        const self: *EditorWorkerService = @ptrCast(@alignCast(context));
        self.checkStopIdleWorker(now);
        if (self.worker != null) self.idle_check.schedule(self.next_idle_check);
        return false;
    }

    pub fn stopFlag(self: *const EditorWorkerService) *const std.atomic.Value(bool) {
        return &self.stopping;
    }

    /// Signals any in-flight computation to abort and closes the request port
    /// without blocking so shutdown can overlap with other teardown work.
    pub fn beginShutdown(self: *EditorWorkerService) void {
        self.stopping.store(true, .release);
        if (self.worker) |worker| worker.close(self.io_state.io());
    }

    pub fn deinit(self: *EditorWorkerService) void {
        self.beginShutdown();
        self.stopWorker();
        self.fallback_replies.deinit(self.allocator);
        self.io_state.deinit();
    }

    fn startWorker(self: *EditorWorkerService) bool {
        if (self.worker != null) return true;
        self.stopping.store(false, .release);
        const worker = DiffWorker.start(Hooks, self.allocator, self.io_state.io(), Hooks.Context{
            .computing = &self.computing,
            .stopping = &self.stopping,
        }) catch return false;
        self.worker = worker;
        if (self.replies_ready.queue != null) worker.setWake(self.io_state.io(), self.workerWake());
        return true;
    }

    /// Runs the request locally when the worker transport is unavailable.
    fn fallback(self: *EditorWorkerService, request: *Request) void {
        request.compute(request);
        self.fallback_replies.append(self.allocator, request) catch {
            if (self.pending_requests > 0) self.pending_requests -= 1;
            _ = request.reply(request);
            return;
        };
        self.replies_ready.post();
    }

    pub fn computeDiff(self: *EditorWorkerService, request: *Request, now_ms: i64) void {
        self.last_used = now_ms;
        if (self.worker == null) {
            self.next_idle_check = now_ms + idle_timeout_ms / 2;
            if (!self.startWorker()) {
                // EditorWorkerClient falls back to a local worker when
                // creation fails.
                self.pending_requests += 1;
                self.fallback(request);
                return;
            }
            self.idle_check.schedule(self.next_idle_check);
        }
        const worker = self.worker.?;
        self.pending_requests += 1;
        worker.postMessage(self.io_state.io(), ui.Transfer(*Request).init(request)) catch {
            self.fallback(request);
        };
    }

    fn takeReply(self: *EditorWorkerService, transfer: ui.Transfer(*Request)) bool {
        var message = transfer;
        const request = message.take();
        if (self.pending_requests > 0) self.pending_requests -= 1;
        return request.reply(request);
    }

    pub fn dispatchReplies(self: *EditorWorkerService) bool {
        var changed = false;
        if (self.peeked_reply) |request| {
            self.peeked_reply = null;
            if (self.pending_requests > 0) self.pending_requests -= 1;
            if (request.reply(request)) changed = true;
        }
        if (self.worker) |worker| {
            while (true) {
                const maybe_message = worker.tryReceive(self.io_state.io()) catch break;
                const message = maybe_message orelse break;
                if (self.takeReply(message)) changed = true;
            }
        }
        for (self.fallback_replies.items) |request| {
            if (self.pending_requests > 0) self.pending_requests -= 1;
            if (request.reply(request)) changed = true;
        }
        self.fallback_replies.clearRetainingCapacity();
        return changed;
    }

    /// Blocks until a reply is available without consuming it, so
    /// `dispatchReplies` remains the single callback boundary.
    pub fn waitForReply(self: *EditorWorkerService) void {
        if (self.peeked_reply != null) return;
        const worker = self.worker orelse return;
        if (self.pending_requests == 0) return;
        const message = worker.receive(self.io_state.io()) catch return;
        var transfer = message;
        self.peeked_reply = transfer.take();
    }

    pub fn checkStopIdleWorker(self: *EditorWorkerService, now_ms: i64) void {
        if (self.worker == null or now_ms < self.next_idle_check) return;
        self.next_idle_check = now_ms + idle_timeout_ms / 2;
        if (now_ms - self.last_used <= idle_timeout_ms) return;
        // Browser worker termination is nonblocking. Native worker shutdown
        // joins the thread, so an idle check must not stop a worker that is
        // still computing (including an unlimited-duration diff) or has
        // outstanding requests/replies.
        if (self.computing.load(.acquire)) return;
        if (self.pending_requests != 0) return;
        const worker = self.worker.?;
        if (worker.outgoingPendingCount() != 0 or worker.hasPending()) return;
        self.stopWorker();
    }

    pub fn stopWorker(self: *EditorWorkerService) void {
        if (self.worker) |worker| {
            const io = self.io_state.io();
            // Closing the request port lets the worker drain every buffered
            // request before exiting, so outstanding replies are not lost.
            worker.close(io);
            worker.thread.join();
            _ = self.dispatchReplies();
            worker.terminate(io);
            self.worker = null;
            self.pending_requests = 0;
        }
        self.idle_check.schedule(null);
        self.replies_ready.schedule(null);
        _ = self.dispatchReplies();
    }
};

test "editorWorkerService: idle check does not join an in-flight computation" {
    const Probe = struct {
        request: Request = .{ .compute = runProbe, .reply = replyProbe },
        service: *EditorWorkerService,
        started: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),

        fn runProbe(message: *Request) void {
            const self: *@This() = @fieldParentPtr("request", message);
            self.started.store(true, .release);
            // Bound the wait so a regression that joins would fail rather
            // than hang the test runner.
            for (0..1000) |_| {
                if (self.done.load(.acquire)) return;
                self.service.io_state.io().sleep(.fromMilliseconds(1), .awake) catch return;
            }
        }

        fn replyProbe(_: *Request) bool {
            return false;
        }
    };
    var service = EditorWorkerService.init();
    defer service.deinit();
    var probe = Probe{ .service = &service };
    service.computeDiff(&probe.request, 0);
    defer {
        probe.done.store(true, .release);
        service.stopWorker();
    }
    for (0..1000) |_| {
        if (probe.started.load(.acquire)) break;
        service.io_state.io().sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(probe.started.load(.acquire));
    service.checkStopIdleWorker(5 * 60 * 1000 + 1);
    try std.testing.expect(service.worker != null);
}

test "editorWorkerService: beginShutdown signals stopFlag and skips queued work" {
    const Probe = struct {
        request: Request = .{ .compute = runProbe, .reply = replyProbe },
        service: *EditorWorkerService,
        started: std.atomic.Value(bool) = .init(false),
        ran: std.atomic.Value(bool) = .init(false),
        replied: std.atomic.Value(bool) = .init(false),
        wait_for_stop: bool = false,

        fn runProbe(message: *Request) void {
            const self: *@This() = @fieldParentPtr("request", message);
            self.ran.store(true, .release);
            self.started.store(true, .release);
            if (!self.wait_for_stop) return;
            for (0..1000) |_| {
                if (self.service.stopFlag().load(.acquire)) return;
                self.service.io_state.io().sleep(.fromMilliseconds(1), .awake) catch return;
            }
        }

        fn replyProbe(message: *Request) bool {
            const self: *@This() = @fieldParentPtr("request", message);
            self.replied.store(true, .release);
            return false;
        }
    };
    var service = EditorWorkerService.init();
    var first = Probe{ .service = &service, .wait_for_stop = true };
    var second = Probe{ .service = &service };
    service.computeDiff(&first.request, 0);
    for (0..1000) |_| {
        if (first.started.load(.acquire)) break;
        service.io_state.io().sleep(.fromMilliseconds(1), .awake) catch {};
    }
    try std.testing.expect(first.started.load(.acquire));
    service.computeDiff(&second.request, 0);
    service.beginShutdown();
    try std.testing.expect(service.stopFlag().load(.acquire));
    service.deinit();
    try std.testing.expect(first.replied.load(.acquire));
    try std.testing.expect(second.replied.load(.acquire));
    try std.testing.expect(!second.ran.load(.acquire));
}
