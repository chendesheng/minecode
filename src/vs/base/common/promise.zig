// Shared promise result with explicit, owner-scoped completion delivery.
//
// This is a Zig-native refactor of the original pointer-only promise helper:
//  * `Promise(T)` supports arbitrary `T`, including `void` and optionals.
//  * Settlement is exactly-once and thread-safe; the first value/reason wins.
//  * Subscribers are explicit disposable handles. Callbacks are always
//    delivered through an owner `windowDispatch.Queue`, even when the promise
//    is already settled, so no JavaScript-style microtask runtime is needed.
//  * The promise owns a fulfilled payload until `take`/`deinit`; an optional
//    disposer releases owned payload memory. Rejected promises carry an error
//    value only (no owned error data).
//
// This type is a shared completion result, not a task executor. Execution
// belongs to `std.Io.Future`, `std.Io.concurrent` or `windowDispatch.workerCall`;
// an adapter settles the promise when its work completes.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const dispatch = @import("windowDispatch.zig");

pub fn PromiseResult(comptime T: type) type {
    return union(enum) {
        pending: void,
        fulfilled: T,
        rejected: anyerror,

        pub fn isPending(self: @This()) bool {
            return self == .pending;
        }

        pub fn isRejected(self: @This()) bool {
            return self == .rejected;
        }

        /// Returns the value if fulfilled, panics while pending and returns
        /// the rejection error otherwise.
        pub fn getDataOrThrow(self: @This()) !T {
            return switch (self) {
                .pending => @panic("PromiseResult is still pending"),
                .rejected => |reason| reason,
                .fulfilled => |value| value,
            };
        }
    };
}

/// Upstream name compatibility.
pub fn PromiseState(comptime T: type) type {
    return PromiseResult(T);
}

pub fn Promise(comptime T: type) type {
    return struct {
        const Self = @This();
        const State = PromiseResult(T);

        pub const Kind = enum { fulfilled, rejected, any };

        pub const Options = struct {
            dispose_value: ?*const fn (context: ?*anyopaque, allocator: Allocator, value: *T) void = null,
            dispose_context: ?*anyopaque = null,
        };

        pub const Callback = *const fn (
            context: *anyopaque,
            promise: *Self,
            state: State,
        ) anyerror!void;

        allocator: Allocator,
        io: Io,
        mutex: Io.Mutex = .init,
        state: State = .pending,
        value_taken: bool = false,
        options: Options,
        subscribers: ArrayList(*Continuation),
        next_id: u64 = 1,
        active_continuations: usize = 0,
        destroyed: bool = false,

        /// Disposes a pending or queued subscription. The callback is not
        /// invoked after a successful dispose. Must be called from the owner
        /// thread that dispatches the queue; settlement may happen on any
        /// thread.
        pub const Subscription = struct {
            promise: ?*Self = null,
            continuation: ?*Continuation = null,
            disposed: bool = false,

            pub fn dispose(self: *Subscription) void {
                if (self.disposed) return;
                self.disposed = true;
                const promise = self.promise orelse return;
                const continuation = self.continuation orelse return;
                self.continuation = null;
                promise.disposeContinuation(continuation);
            }
        };

        const Continuation = struct {
            allocator: Allocator,
            promise: *Self,
            id: u64,
            kind: Kind,
            context: *anyopaque,
            callback: Callback,
            queue: *dispatch.Queue,
            task: dispatch.Task = undefined,
            queued: bool = false,
            canceled: bool = false,
            running: bool = false,
            destroy_after_run: bool = false,

            fn startTask(self: *Continuation) void {
                self.task = .{
                    .queue = self.queue,
                    .context = self,
                    .run = runTask,
                };
            }

            fn schedule(self: *Continuation) void {
                self.queued = true;
                self.task.schedule(0);
            }

            fn runTask(raw: *anyopaque, _: i64, _: bool) bool {
                const self: *Continuation = @ptrCast(@alignCast(raw));
                const promise = self.promise;
                promise.mutex.lockUncancelable(promise.io);
                if (self.canceled) {
                    self.queued = false;
                    promise.mutex.unlock(promise.io);
                    return false;
                }
                const state = switch (promise.state) {
                    .fulfilled => |value| if (self.kind == .fulfilled or self.kind == .any) State{ .fulfilled = value } else {
                        self.queued = false;
                        promise.mutex.unlock(promise.io);
                        return false;
                    },
                    .rejected => |reason| if (self.kind == .rejected or self.kind == .any) State{ .rejected = reason } else {
                        self.queued = false;
                        promise.mutex.unlock(promise.io);
                        return false;
                    },
                    .pending => {
                        self.queued = false;
                        promise.mutex.unlock(promise.io);
                        return false;
                    },
                };
                self.running = true;
                self.queued = false;
                promise.mutex.unlock(promise.io);

                self.callback(self.context, promise, state) catch |err| {
                    std.log.err("promise continuation: {s}", .{@errorName(err)});
                };

                promise.mutex.lockUncancelable(promise.io);
                self.running = false;
                const destroy_after_run = self.destroy_after_run;
                promise.mutex.unlock(promise.io);
                if (destroy_after_run) self.allocator.destroy(self);
                return false;
            }
        };

        pub fn init(allocator: Allocator, io: Io, options: Options) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .options = options,
                .subscribers = ArrayList(*Continuation).init(allocator),
            };
            return self;
        }

        /// Releases the promise. Every subscription must be disposed first;
        /// a satisfied promise with an untaken payload invokes the optional
        /// value disposer.
        pub fn deinit(self: *Self) void {
            self.mutex.lockUncancelable(self.io);
            std.debug.assert(self.subscribers.items.len == 0);
            std.debug.assert(self.active_continuations == 0);
            const should_dispose = self.state == .fulfilled and !self.value_taken;
            if (should_dispose) {
                if (self.options.dispose_value) |dispose| {
                    dispose(self.options.dispose_context, self.allocator, &self.state.fulfilled);
                }
            }
            self.destroyed = true;
            self.mutex.unlock(self.io);
            self.subscribers.deinit();
            self.allocator.destroy(self);
        }

        /// Settles the promise with `value`. Returns false when it was already
        /// settled (the first settlement wins; the caller retains ownership of
        /// the ignored value).
        pub fn resolve(self: *Self, value: T) bool {
            self.mutex.lockUncancelable(self.io);
            if (self.state != .pending) {
                self.mutex.unlock(self.io);
                return false;
            }
            self.state = .{ .fulfilled = value };
            self.scheduleMatching(.fulfilled);
            self.mutex.unlock(self.io);
            return true;
        }

        pub fn reject(self: *Self, reason: anyerror) bool {
            self.mutex.lockUncancelable(self.io);
            if (self.state != .pending) {
                self.mutex.unlock(self.io);
                return false;
            }
            self.state = .{ .rejected = reason };
            self.scheduleMatching(.rejected);
            self.mutex.unlock(self.io);
            return true;
        }

        /// Moves a fulfilled payload out of the promise. Subsequent calls and
        /// the deinit disposer observe that ownership was transferred.
        pub fn take(self: *Self) ?T {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.state != .fulfilled or self.value_taken) return null;
            self.value_taken = true;
            return self.state.fulfilled;
        }

        pub fn peekState(self: *Self) State {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            return self.state;
        }

        pub fn isPending(self: *Self) bool {
            return self.peekState() == .pending;
        }

        pub fn isResolved(self: *Self) bool {
            return self.peekState() != .pending;
        }

        pub fn then(
            self: *Self,
            queue: *dispatch.Queue,
            context: anytype,
            comptime callback: fn (@TypeOf(context), *Self, State) anyerror!void,
        ) !Subscription {
            return self.subscribe(.fulfilled, queue, context, callback);
        }

        pub fn catch_(
            self: *Self,
            queue: *dispatch.Queue,
            context: anytype,
            comptime callback: fn (@TypeOf(context), *Self, State) anyerror!void,
        ) !Subscription {
            return self.subscribe(.rejected, queue, context, callback);
        }

        /// Runs on either settlement kind.
        pub fn finally(
            self: *Self,
            queue: *dispatch.Queue,
            context: anytype,
            comptime callback: fn (@TypeOf(context), *Self, State) anyerror!void,
        ) !Subscription {
            return self.subscribe(.any, queue, context, callback);
        }

        fn subscribe(
            self: *Self,
            kind: Kind,
            queue: *dispatch.Queue,
            context: anytype,
            comptime callback: fn (@TypeOf(context), *Self, State) anyerror!void,
        ) !Subscription {
            const continuation = try self.allocator.create(Continuation);
            errdefer self.allocator.destroy(continuation);
            continuation.* = .{
                .allocator = self.allocator,
                .promise = self,
                .id = self.next_id,
                .kind = kind,
                .context = @ptrCast(@alignCast(context)),
                .callback = struct {
                    fn call(
                        raw_context: *anyopaque,
                        promise: *Self,
                        state: State,
                    ) anyerror!void {
                        const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                        return callback(typed, promise, state);
                    }
                }.call,
                .queue = queue,
            };
            continuation.startTask();

            self.mutex.lockUncancelable(self.io);
            if (self.destroyed) {
                self.mutex.unlock(self.io);
                self.allocator.destroy(continuation);
                return error.PromiseDisposed;
            }
            self.next_id += 1;
            self.active_continuations += 1;
            const settled = self.state != .pending;
            const matches = switch (self.state) {
                .fulfilled => kind == .fulfilled or kind == .any,
                .rejected => kind == .rejected or kind == .any,
                .pending => false,
            };
            if (settled and matches) {
                continuation.schedule();
                self.mutex.unlock(self.io);
            } else if (settled) {
                // A non-matching settled promise never invokes the callback.
                self.mutex.unlock(self.io);
            } else {
                self.subscribers.append(continuation) catch |err| {
                    self.active_continuations -= 1;
                    self.mutex.unlock(self.io);
                    self.allocator.destroy(continuation);
                    return err;
                };
                self.mutex.unlock(self.io);
            }
            return .{ .promise = self, .continuation = continuation };
        }

        fn scheduleMatching(self: *Self, kind: Kind) void {
            var index: usize = 0;
            while (index < self.subscribers.items.len) {
                const continuation = self.subscribers.items[index];
                if (continuation.kind == kind or continuation.kind == .any) {
                    _ = self.subscribers.orderedRemove(index);
                    continuation.schedule();
                } else {
                    index += 1;
                }
            }
            // For a rejected promise the fulfilled subscribers can never run;
            // they stay owned by their subscriptions so dispose can release
            // them without touching the settled state.
        }

        fn disposeContinuation(self: *Self, continuation: *Continuation) void {
            self.mutex.lockUncancelable(self.io);
            continuation.canceled = true;
            const queued = continuation.queued;
            for (self.subscribers.items, 0..) |candidate, index| {
                if (candidate == continuation) {
                    _ = self.subscribers.orderedRemove(index);
                    break;
                }
            }
            if (self.active_continuations > 0) self.active_continuations -= 1;
            const running = continuation.running;
            self.mutex.unlock(self.io);

            if (queued and !running) continuation.task.cancel();
            if (running) {
                // The callback is executing on this owner thread; release the
                // continuation once the callback returns.
                self.mutex.lockUncancelable(self.io);
                continuation.destroy_after_run = true;
                self.mutex.unlock(self.io);
            } else {
                self.allocator.destroy(continuation);
            }
        }
    };
}

pub fn PromiseResolver(comptime T: type) type {
    return struct {
        promise: *Promise(T),

        pub fn resolve(self: @This(), value: T) bool {
            return self.promise.resolve(value);
        }

        pub fn reject(self: @This(), reason: anyerror) bool {
            return self.promise.reject(reason);
        }
    };
}

test "Promise delivers immediately settled results through the owner queue" {
    const a = std.testing.allocator;
    var queue: dispatch.Queue = .{ .io = std.testing.io };
    const p = try Promise(i32).init(a, std.testing.io, .{});
    defer p.deinit();
    try std.testing.expect(p.resolve(42));

    var seen: i32 = 0;
    const Ctx = struct {
        seen: *i32,
        fn callback(self: *@This(), _: *Promise(i32), state: PromiseResult(i32)) !void {
            self.seen.* = state.fulfilled;
        }
    };
    var ctx = Ctx{ .seen = &seen };
    var subscription = try p.then(&queue, &ctx, Ctx.callback);
    defer subscription.dispose();
    try std.testing.expectEqual(@as(i32, 0), seen);
    _ = queue.dispatch(0);
    try std.testing.expectEqual(@as(i32, 42), seen);
}

test "Promise subscription disposal prevents a pending callback" {
    const a = std.testing.allocator;
    var queue: dispatch.Queue = .{ .io = std.testing.io };
    const p = try Promise(i32).init(a, std.testing.io, .{});
    defer p.deinit();

    var calls: usize = 0;
    const Ctx = struct {
        calls: *usize,
        fn callback(self: *@This(), _: *Promise(i32), _: PromiseResult(i32)) !void {
            self.calls.* += 1;
        }
    };
    var ctx = Ctx{ .calls = &calls };
    var subscription = try p.then(&queue, &ctx, Ctx.callback);
    subscription.dispose();
    _ = p.resolve(1);
    _ = queue.dispatch(0);
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "Promise rejects once and supports void payloads" {
    const a = std.testing.allocator;
    const p = try Promise(void).init(a, std.testing.io, .{});
    defer p.deinit();
    try std.testing.expect(p.resolve({}));
    try std.testing.expect(!p.resolve({}));
    try std.testing.expect(!p.reject(error.TestError));
    const state = p.peekState();
    try std.testing.expect(state == .fulfilled);
}

test "Promise delivers multiple subscribers in registration order" {
    const a = std.testing.allocator;
    var queue: dispatch.Queue = .{ .io = std.testing.io };
    const p = try Promise(i32).init(a, std.testing.io, .{});
    defer p.deinit();

    var order: [2]i32 = .{ 0, 0 };
    var count: usize = 0;
    const Ctx = struct {
        order: *[2]i32,
        count: *usize,
        id: i32,
        fn callback(self: *@This(), _: *Promise(i32), state: PromiseResult(i32)) !void {
            self.order[self.count.*] = state.fulfilled;
            self.count.* += 1;
        }
    };
    var first = Ctx{ .order = &order, .count = &count, .id = 1 };
    var second = Ctx{ .order = &order, .count = &count, .id = 2 };
    var first_sub = try p.then(&queue, &first, Ctx.callback);
    defer first_sub.dispose();
    var second_sub = try p.then(&queue, &second, Ctx.callback);
    defer second_sub.dispose();

    _ = p.resolve(11);
    _ = queue.dispatch(0);
    _ = queue.dispatch(0);
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(i32, 11), order[0]);
    try std.testing.expectEqual(@as(i32, 11), order[1]);
}

test "Promise rejection reaches the catch subscriber" {
    const a = std.testing.allocator;
    var queue: dispatch.Queue = .{ .io = std.testing.io };
    const p = try Promise(i32).init(a, std.testing.io, .{});
    defer p.deinit();

    var reason: ?anyerror = null;
    const Ctx = struct {
        reason: *?anyerror,
        fn callback(self: *@This(), _: *Promise(i32), state: PromiseResult(i32)) !void {
            self.reason.* = state.rejected;
        }
    };
    var ctx = Ctx{ .reason = &reason };
    var subscription = try p.catch_(&queue, &ctx, Ctx.callback);
    defer subscription.dispose();
    _ = p.reject(error.Boom);
    _ = queue.dispatch(0);
    try std.testing.expectEqual(error.Boom, reason.?);
}

test "Promise take transfers payload ownership" {
    const a = std.testing.allocator;
    const p = try Promise(i32).init(a, std.testing.io, .{});
    defer p.deinit();
    try std.testing.expect(p.resolve(7));
    try std.testing.expectEqual(@as(?i32, 7), p.take());
    try std.testing.expectEqual(@as(?i32, null), p.take());
}
