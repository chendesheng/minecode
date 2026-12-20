// Worker completion and timer delivery for the terminal window. The generic
// queue, window events and pointer capture live in `ui.window_queue`; this
// module keeps the VS Code scheduler and host adapter surface that consumes
// them.
const std = @import("std");
const WorkerIo = @import("ui").WorkerIo;
const window_queue = @import("ui").window_queue;

/// Window tasks may await detached work without moving their continuation or
/// editor state to the backing worker thread. Standalone owners keep their
/// supplied Io.
pub fn workerCall(io: std.Io, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
    return WorkerIo.workerCall(io, function, args);
}

pub fn backingIo(io: std.Io) std.Io {
    return WorkerIo.backingIo(io);
}

/// Cancels a queued WorkerIo future before its producer starts, without
/// yielding the caller fiber to the window loop.
pub fn cancelUnstarted(io: std.Io, future: anytype, canceled: @TypeOf(future.*.result)) bool {
    return WorkerIo.cancelUnstarted(io, future, canceled);
}

pub const Wake = window_queue.Wake;
pub const WindowEvent = window_queue.WindowEvent;
pub const WindowEventEmitter = window_queue.WindowEventEmitter;
pub const WindowEventSubscription = window_queue.WindowEventEmitter.Subscription;

/// Window/client coordinates stay independent of the hit-tested editor's
/// local surface. Capture mirrors window mousemove/mouseup listeners.
pub const PointerInput = window_queue.PointerInput;
pub const PointerCapture = window_queue.PointerCapture;
pub const Queue = window_queue.Queue;
pub const Callback = window_queue.Callback;
pub const Task = window_queue.Task;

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
