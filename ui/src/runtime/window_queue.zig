//! Window task queue, window events and pointer capture for the terminal
//! window. This is the browser event-loop boundary consumed by VS Code's
//! scheduler and listener abstractions; they no longer own the generic
//! queue or capture state (moved out of
//! `src/vs/base/common/windowDispatch.zig`).
//! A terminal can lose button releases on blur. The capture owner's cancel
//! callback substitutes for pointercancel and lostpointercapture. Only a
//! drag operation can consume Escape, independent of ordinary capture.
const std = @import("std");
const events = @import("../dom/event.zig");
const WorkerIo = @import("worker_io.zig").WorkerIo;
const SelectionFlash = @import("../dom/selection_flash.zig").SelectionFlash;

pub const Wake = struct {
    context: *anyopaque,
    signal: *const fn (*anyopaque) void,
};

pub const WindowEvent = enum { resize, pointer_down, pointer_up };

/// Minimal typed event emitter for window-level events. Listener removal and
/// additions during delivery are safe because every slot is read immediately
/// before it is called.
pub fn Emitter(comptime T: type) type {
    return struct {
        const Self = @This();
        const Listener = struct {
            call: *const fn (T, ?*anyopaque) anyerror!void,
            context: ?*anyopaque,
        };
        pub const Subscription = struct {
            emitter: *anyopaque,
            id: usize,
            remove: *const fn (*anyopaque, usize) void,

            pub fn dispose(self: Subscription) void {
                self.remove(self.emitter, self.id);
            }
        };

        allocator: std.mem.Allocator,
        listeners: std.ArrayList(?Listener) = .empty,
        pending: std.ArrayList(T) = .empty,
        firing: bool = false,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.pending.deinit(self.allocator);
            self.listeners.deinit(self.allocator);
            self.* = undefined;
        }

        pub fn fire(self: *Self, payload: T) anyerror!void {
            if (self.firing) {
                try self.pending.append(self.allocator, payload);
                return;
            }
            self.firing = true;
            defer {
                self.firing = false;
                self.pending.clearRetainingCapacity();
            }
            var current = payload;
            while (true) {
                for (0..self.listeners.items.len) |index| {
                    if (self.listeners.items[index]) |listener| try listener.call(current, listener.context);
                }
                if (self.pending.items.len == 0) break;
                current = self.pending.orderedRemove(0);
            }
        }

        pub fn listenerCount(self: *const Self) usize {
            var count: usize = 0;
            for (self.listeners.items) |listener| if (listener != null) {
                count += 1;
            };
            return count;
        }

        pub fn hasListeners(self: *const Self) bool {
            return self.listenerCount() != 0;
        }

        pub fn listen(self: *Self, context: anytype, comptime callback: fn (T, @TypeOf(context)) anyerror!void) !usize {
            const Context = @TypeOf(context);
            const Adapter = struct {
                fn call(event: T, raw: ?*anyopaque) anyerror!void {
                    switch (@typeInfo(Context)) {
                        .void => try callback(event, {}),
                        else => {
                            const value: Context = @ptrCast(@alignCast(raw.?));
                            try callback(event, value);
                        },
                    }
                }
            };
            const raw: ?*anyopaque = switch (@typeInfo(Context)) {
                .void => null,
                else => @ptrCast(@alignCast(@constCast(context))),
            };
            try self.listeners.append(self.allocator, .{ .call = Adapter.call, .context = raw });
            return self.listeners.items.len - 1;
        }

        pub fn listenDisposable(self: *Self, context: anytype, comptime callback: fn (T, @TypeOf(context)) anyerror!void) !Subscription {
            const Adapter = struct {
                fn remove(source: *anyopaque, id: usize) void {
                    const emitter: *Self = @ptrCast(@alignCast(source));
                    emitter.unlisten(id);
                }
            };
            return .{ .emitter = self, .id = try self.listen(context, callback), .remove = Adapter.remove };
        }

        pub fn unlisten(self: *Self, id: usize) void {
            if (id < self.listeners.items.len) self.listeners.items[id] = null;
        }
    };
}

pub const WindowEventEmitter = Emitter(WindowEvent);
pub const WindowEventSubscription = WindowEventEmitter.Subscription;

/// Window/client coordinates stay independent of the hit-tested editor's
/// local surface. Capture mirrors window mousemove/mouseup listeners.
pub const PointerInput = struct {
    kind: enum { down, move, up, click, wheel, cancel },
    x: usize,
    y: usize,
    button: events.MouseButton = .none,
    mods: events.Modifiers = .{},

    /// Copy only native data. A captured gesture can outlive its DOM target.
    pub fn fromMouse(event: events.MouseEvent) PointerInput {
        return .{
            .kind = switch (event.kind) {
                .down => .down,
                .move => .move,
                .up => .up,
                .click, .dblclick => .click,
                .wheel => .wheel,
                .cancel => .cancel,
            },
            .x = event.x,
            .y = event.y,
            .button = event.button,
            .mods = event.mods,
        };
    }

    pub fn mouseEvent(self: PointerInput) events.MouseEvent {
        return .{
            .kind = switch (self.kind) {
                .down => .down,
                .move => .move,
                .up => .up,
                .click => .click,
                .wheel => .wheel,
                .cancel => .cancel,
            },
            .x = self.x,
            .y = self.y,
            .button = self.button,
            .mods = self.mods,
        };
    }
};
pub const PointerCapture = struct {
    context: *anyopaque,
    dispatch: *const fn (*anyopaque, PointerInput) bool,
    cancel: *const fn (*anyopaque) void,
    cancel_drag: ?*const fn (*anyopaque) bool = null,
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

    pub fn selectionFlashHost(self: *Queue) ?SelectionFlash.Host {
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

    /// Native samples and keyboard-initiated presses share window capture,
    /// DOM capture, modal targeting and hit testing, in that order. Nested
    /// dispatch restores the caller's client coordinates on return.
    pub fn dispatchPointerInput(self: *Queue, window: *@import("../window.zig").Window, event: *events.MouseEvent) !bool {
        switch (event.kind) {
            .down => self.fireWindowEvent(.pointer_down),
            .up, .click, .dblclick, .cancel => self.fireWindowEvent(.pointer_up),
            else => {},
        }
        const context = self.inputContext();
        const outer = context.pointer;
        defer context.pointer = outer;
        if (self.beginPointerInput(.fromMouse(event.*))) return true;
        // Some terminal protocols encode release as a completed click.
        if ((event.kind == .click or event.kind == .dblclick) and window.document().pointer_capture != null)
            event.kind = .up;
        _ = try window.dispatchMouseAt(event);
        return event.document != null;
    }

    /// Called once per native input before hit testing. A captured move or
    /// release belongs to the owner even outside its original editor pane.
    pub fn beginPointerInput(self: *Queue, input: PointerInput) bool {
        self.inputContext().pointer = input;
        const capture = self.pointer_capture orelse return false;
        switch (input.kind) {
            .down => {
                _ = self.cancelPointerCapture();
                return false;
            },
            .up, .click => self.pointer_capture = null,
            .cancel => return self.cancelPointerCapture(),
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
            if (previous.context != capture.context) _ = self.cancelPointerCapture();
        }
        self.pointer_capture = capture;
    }

    /// Clear the current target before notifying it. The callback may
    /// release the old owner, destroy it or establish a new capture.
    pub fn cancelPointerCapture(self: *Queue) bool {
        const capture = self.pointer_capture orelse return false;
        self.pointer_capture = null;
        capture.cancel(capture.context);
        return true;
    }

    /// Document capture plays the role of the browser's native drag loop.
    /// The source decides whether a press has become a cancellable drag.
    pub fn dragListener(self: *Queue) events.Listener {
        return .{ .context = self, .capture = true, .key_down = onDragKey };
    }

    fn onDragKey(context: ?*anyopaque, event: *events.KeyEvent) void {
        if (event.key != .escape or event.from_paste or event.default_prevented) return;
        const self: *Queue = @ptrCast(@alignCast(context.?));
        if (self.cancelDrag()) {
            event.preventDefault();
            event.stopImmediatePropagation();
        }
    }

    /// Browser drag cancellation is distinct from losing pointer capture.
    /// The drag source knows whether the press crossed its drag threshold.
    fn cancelDrag(self: *Queue) bool {
        const capture = self.pointer_capture orelse return false;
        const cancel = capture.cancel_drag orelse return false;
        return cancel(capture.context);
    }

    pub fn releasePointer(self: *Queue, context: *anyopaque) void {
        if (self.pointer_capture) |capture| {
            if (capture.context == context) self.pointer_capture = null;
        }
    }

    /// Removes every queued task during window teardown so no callback can
    /// run with a released window. Task owners still detach their own tasks;
    /// this is the final barrier for anything they forgot.
    pub fn cancelScheduled(self: *Queue) void {
        const worker = self.workerIo();
        self.mutex.lockUncancelable(worker);
        defer self.mutex.unlock(worker);
        while (self.scheduled.first) |node| {
            const task: *Task = @alignCast(@fieldParentPtr("node", node));
            task.removeLocked(self);
        }
        self.idle = .{};
        self.handler_redraw = false;
    }

    pub fn deinitWindowEvents(self: *Queue) void {
        self.joinHandlers();
        self.cancelScheduled();
        self.setWake(null);
        _ = self.cancelPointerCapture();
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
        self.schedule(std.Io.Timestamp.now(queue.workerIo(), .real).toMilliseconds());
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
