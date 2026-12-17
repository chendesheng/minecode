const std = @import("std");
const ui = @import("ui");

test "window queue: input, resize events, timers, worker wake, capture loss and shutdown" {
    const allocator = std.testing.allocator;
    var scheduler = try ui.WorkerIo.init(allocator, std.testing.io, .{});
    defer scheduler.deinit();
    var queue = ui.WindowQueue.initWithWorkerIoAndEvents(allocator, &scheduler);
    defer queue.deinitWindowEvents();

    var window = try ui.Window.init(allocator, .{ .cols = 10, .rows = 4 });
    defer window.deinit();
    const doc = window.document();
    try std.testing.expectEqual(&window, ui.Window.windowOf(doc).?);
    try std.testing.expectEqual(doc.root, doc.body());
    const root = try doc.createElement(.div);
    doc.setRoot(root);
    const button = try doc.createElement(.div);
    button.setFocusable(true);
    _ = try root.appendChild(button);
    _ = try root.appendChild(try doc.createText("ok"));
    try std.testing.expect(window.focus(button));
    try std.testing.expectEqual(button, window.activeElement().?);
    window.blur();
    try std.testing.expect(doc.focusedElement() == null);
    try std.testing.expect(doc.focus(button));

    // Decoded input reaches the focused DOM target.
    const Keys = struct {
        count: usize = 0,
        fn onKey(context: ?*anyopaque, _: *ui.KeyEvent) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
        }
    };
    var keys = Keys{};
    try button.addEventListener(.{ .context = &keys, .key_down = Keys.onKey });
    const dispatched = doc.dispatchKey(.enter, .{});
    try std.testing.expectEqual(button, dispatched.target.?);
    try std.testing.expectEqual(doc, dispatched.document.?);
    try std.testing.expectEqual(&window, ui.Window.windowOf(dispatched.document.?).?);
    try std.testing.expectEqual(@as(usize, 1), keys.count);

    // Presentation requests go through the window-owned scheduler.
    const Presentations = struct {
        count: usize = 0,
        fn request(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
        }
    };
    var presentations = Presentations{};
    window.setPresentationScheduler(.{ .context = &presentations, .request = Presentations.request });
    window.requestPresentation();
    window.requestPresentation();
    try std.testing.expectEqual(@as(usize, 1), presentations.count);
    // A completed frame consumes the queued request so later work schedules
    // exactly one following presentation.
    try window.paintFrame();
    window.requestPresentation();
    try std.testing.expectEqual(@as(usize, 2), presentations.count);
    window.setPresentationScheduler(null);
    window.requestPresentation();
    try std.testing.expectEqual(@as(usize, 2), presentations.count);

    // Viewport resize updates both the document and the window event listeners.
    const Events = struct {
        count: usize = 0,
        fn onEvent(_: ui.WindowEvent, context: *@This()) !void {
            context.count += 1;
        }
    };
    var events = Events{};
    const emitter = if (queue.window_events) |*value| value else unreachable;
    {
        const subscription = try emitter.listenDisposable(&events, Events.onEvent);
        defer subscription.dispose();
        try window.resize(20, 6);
        try std.testing.expectEqual(@as(usize, 20), doc.cols);
        try std.testing.expectEqual(@as(usize, 6), doc.rows);
        queue.fireWindowEvent(.resize);
        try std.testing.expectEqual(@as(usize, 1), events.count);
        try std.testing.expectEqual(@as(usize, 1), emitter.listenerCount());
    }
    try std.testing.expectEqual(@as(usize, 0), emitter.listenerCount());

    // The same window paints through the retained document and its grid.
    try window.paintFrame();
    try std.testing.expectEqual(@as(u32, 'o'), window.grid().cluster[window.grid().index(0, 0)]);
    try std.testing.expectEqual(@as(u32, 'k'), window.grid().cluster[window.grid().index(1, 0)]);

    // A deadline task runs at its scheduled time after earlier dispatch sees
    // no due work.
    const Timer = struct {
        runs: usize = 0,
        fn run(context: *anyopaque, _: i64, _: bool) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.runs += 1;
            return true;
        }
    };
    var timer = Timer{};
    var task = ui.WindowEventTask{ .queue = &queue, .context = &timer, .run = Timer.run };
    task.schedule(10);
    try std.testing.expectEqual(@as(i32, 10), queue.nextTimeout(0, 250));
    try std.testing.expect(!queue.dispatch(9));
    try std.testing.expect(queue.dispatch(10));
    try std.testing.expectEqual(@as(usize, 1), timer.runs);

    // A completion posted from a worker fiber wakes the queue through the
    // scheduler's wake signal.
    const Worker = struct {
        task: *ui.WindowEventTask,
        fn post(pending: *ui.WindowEventTask) void {
            pending.post();
        }
    };
    var worker_timer = Timer{};
    var worker_task = ui.WindowEventTask{ .queue = &queue, .context = &worker_timer, .run = Timer.run };
    var future = try queue.io.concurrent(Worker.post, .{&worker_task});
    future.await(queue.io);
    const now = std.Io.Timestamp.now(queue.io, .real).toMilliseconds();
    try std.testing.expect(queue.dispatch(now));
    try std.testing.expectEqual(@as(usize, 1), worker_timer.runs);

    // Pointer capture keeps receiving moves outside the originating bounds and
    // is cancelled by a new press and by window teardown.
    const Capture = struct {
        moves: usize = 0,
        cancels: usize = 0,
        mouse: ui.MouseEvent = .{},
        fn dispatch(context: *anyopaque, input: ui.WindowPointerInput) bool {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.mouse = input.mouseEvent();
            self.moves += 1;
            return true;
        }
        fn cancel(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.cancels += 1;
        }
    };
    var capture = Capture{};
    queue.capturePointer(.{ .context = &capture, .dispatch = Capture.dispatch, .cancel = Capture.cancel });
    try std.testing.expect(queue.beginPointerInput(.fromMouse(.{ .kind = .move, .x = 100, .y = 100, .button = .left, .mods = .{ .ctrl = true }, .target = button })));
    try std.testing.expect(capture.mouse.mods.ctrl and capture.mouse.button == .left);
    try std.testing.expect(capture.mouse.target == null);
    try std.testing.expectEqual(@as(usize, 1), capture.moves);
    queue.endPointerInput();
    try std.testing.expect(!queue.beginPointerInput(.{ .kind = .down, .x = 0, .y = 0 }));
    try std.testing.expect(queue.pointer_capture == null);
    try std.testing.expectEqual(@as(usize, 1), capture.cancels);
    try std.testing.expect(!queue.beginPointerInput(.{ .kind = .up, .x = 0, .y = 0 }));
    // A nested gesture sees capture first, restores the outer sample and
    // converts a completed click to a release for a captured DOM drag.
    queue.capturePointer(.{ .context = &capture, .dispatch = Capture.dispatch, .cancel = Capture.cancel });
    var move = ui.MouseEvent{ .kind = .move, .x = 80, .y = 7 };
    try std.testing.expect(try queue.dispatchPointerInput(&window, &move));
    try std.testing.expect(move.document == null);
    try std.testing.expectEqual(2, capture.moves);
    try std.testing.expectEqual(0, queue.inputContext().pointer.?.x);
    queue.releasePointer(&capture);
    queue.endPointerInput();
    try button.setPointerCapture();
    var click = ui.MouseEvent{ .kind = .click, .button = .left, .x = 12, .y = 5 };
    try std.testing.expect(try queue.dispatchPointerInput(&window, &click));
    try std.testing.expectEqual(ui.MouseKind.up, click.kind);
    try std.testing.expectEqual(button, click.target.?);
    try std.testing.expect(!button.hasPointerCapture());
    try std.testing.expect(queue.inputContext().pointer == null);

    queue.capturePointer(.{ .context = &capture, .dispatch = Capture.dispatch, .cancel = Capture.cancel });
    try doc.addEventListener(queue.dragListener());
    defer _ = doc.removeEventListener(queue.dragListener());
    var escape: ui.KeyEvent = .{ .key = .escape };
    doc.dispatchEvent(&escape);
    try std.testing.expect(!escape.default_prevented);
    try std.testing.expect(queue.pointer_capture != null);
    try std.testing.expect(queue.cancelPointerCapture());
    try std.testing.expect(!queue.cancelPointerCapture());
    try std.testing.expectEqual(@as(usize, 2), capture.cancels);

    var second = Capture{};
    queue.capturePointer(.{ .context = &second, .dispatch = Capture.dispatch, .cancel = Capture.cancel });
    var pending_timer = Timer{};
    var pending_task = ui.WindowEventTask{ .queue = &queue, .context = &pending_timer, .run = Timer.run };
    pending_task.schedule(1_000_000);
    try std.testing.expect(queue.scheduled.first != null);
    queue.deinitWindowEvents();
    try std.testing.expect(queue.pointer_capture == null);
    try std.testing.expect(queue.window_events == null);
    try std.testing.expect(queue.scheduled.first == null);
    try std.testing.expect(queue.idle.first == null);
    try std.testing.expectEqual(@as(usize, 1), second.cancels);
    try std.testing.expectEqual(@as(usize, 0), pending_timer.runs);
}

test "window queue: listener removal during window event delivery is safe" {
    const allocator = std.testing.allocator;
    var scheduler = try ui.WorkerIo.init(allocator, std.testing.io, .{});
    defer scheduler.deinit();
    var queue = ui.WindowQueue.initWithWorkerIoAndEvents(allocator, &scheduler);
    defer if (queue.window_events != null) queue.deinitWindowEvents();
    const emitter = if (queue.window_events) |*value| value else unreachable;
    const Probe = struct {
        removed: ?ui.window_queue.WindowEventSubscription = null,
        calls: usize = 0,
        fn onEvent(_: ui.WindowEvent, context: *@This()) !void {
            context.calls += 1;
            if (context.removed) |subscription| subscription.dispose();
        }
    };
    var probe = Probe{};
    probe.removed = try emitter.listenDisposable(&probe, Probe.onEvent);
    try emitter.fire(.resize);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
    try std.testing.expectEqual(@as(usize, 0), emitter.listenerCount());
    try emitter.fire(.resize);
    try std.testing.expectEqual(@as(usize, 1), probe.calls);
}

test "window queue: nested window event delivery keeps listener order" {
    const allocator = std.testing.allocator;
    var scheduler = try ui.WorkerIo.init(allocator, std.testing.io, .{});
    defer scheduler.deinit();
    var queue = ui.WindowQueue.initWithWorkerIoAndEvents(allocator, &scheduler);
    defer queue.deinitWindowEvents();
    const emitter = if (queue.window_events) |*value| value else unreachable;
    const Log = struct {
        events: std.ArrayList(ui.WindowEvent) = .empty,
        emitter: ?*ui.window_queue.WindowEventEmitter = null,
        fn first(event: ui.WindowEvent, context: *@This()) !void {
            try context.events.append(allocator, event);
            if (event == .resize) try context.emitter.?.fire(.pointer_up);
        }
        fn second(event: ui.WindowEvent, context: *@This()) !void {
            try context.events.append(allocator, event);
        }
    };
    var log = Log{ .emitter = emitter };
    defer log.events.deinit(allocator);
    const one = try emitter.listenDisposable(&log, Log.first);
    defer one.dispose();
    const two = try emitter.listenDisposable(&log, Log.second);
    defer two.dispose();
    try emitter.fire(.resize);
    try std.testing.expectEqualSlices(ui.WindowEvent, &.{ .resize, .resize, .pointer_up, .pointer_up }, log.events.items);
}

test "window document ownership is absent for a standalone document" {
    var doc = try ui.Document.init(std.testing.allocator, .{ .cols = 8, .rows = 2 });
    defer doc.deinit();
    try std.testing.expect(ui.Window.windowOf(&doc) == null);
}
