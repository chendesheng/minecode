const std = @import("std");
const Allocator = std.mem.Allocator;
const lifecycle = @import("lifecycle.zig");
const observable_base = @import("observableInternal/base.zig");
const observable_deps = @import("observableInternal/commonFacade/deps.zig");

/// Disposable subscription to an emitter.
pub const SignalSubscription = struct {
    emitter: *anyopaque,
    listener_id: usize,
    remove: *const fn (*anyopaque, usize) void,

    pub fn dispose(self: SignalSubscription) void {
        self.remove(self.emitter, self.listener_id);
    }
};

/// A listener whose event payload has been erased. `Emitter(T)` supplies the
/// typed trampoline that restores `T` before invoking the callback.
const RawListener = struct {
    call: *const fn (event: *const anyopaque, context: ?*anyopaque) anyerror!void,
    context: ?*anyopaque,
};

/// Shared delivery state for an `Emitter` group. Mirrors upstream
/// `EventDeliveryQueuePrivate`: when an emitter with multiple listeners is
/// firing, nested fires first finish the current event's remaining listeners.
/// The queued payload is borrowed from the active `fire` call stack.
pub const DeliveryQueue = struct {
    current: ?*RawEmitter = null,
    value: ?*const anyopaque = null,
    index: usize = 0,
    end: usize = 0,

    pub fn reset(queue: *DeliveryQueue) void {
        queue.current = null;
        queue.value = null;
        queue.index = 0;
        queue.end = 0;
    }
};

/// Type-erased listener storage shared by every `Emitter(T)`.
///
/// `Emitter(T)` stores its listeners here instead of in an `ArrayList(?Listener)`
/// parameterized by `T`, so the allocation growth, delivery loop and listener
/// bookkeeping compile once for the whole program rather than once per event
/// payload type. `Emitter(T)` only adds the small typed trampoline.
const RawEmitter = struct {
    allocator: std.mem.Allocator,
    listeners: std.ArrayList(?RawListener),
    queue: ?*DeliveryQueue = null,

    fn init(allocator: Allocator) RawEmitter {
        return .{ .allocator = allocator, .listeners = .empty };
    }

    fn deinit(self: *RawEmitter) void {
        // As in Emitter.dispose, subscriptions may unregister after disposal.
        self.listeners.clearAndFree(self.allocator);
    }

    fn add(self: *RawEmitter, listener: RawListener) !usize {
        try self.listeners.append(self.allocator, listener);
        return self.listeners.items.len - 1;
    }

    fn remove(self: *RawEmitter, id: usize) void {
        if (id < self.listeners.items.len) {
            self.listeners.items[id] = null;
        }
    }

    fn count(self: *const RawEmitter) usize {
        var total: usize = 0;
        for (self.listeners.items) |entry| {
            if (entry != null) total += 1;
        }
        return total;
    }

    fn has(self: *const RawEmitter) bool {
        for (self.listeners.items) |entry| {
            if (entry != null) return true;
        }
        return false;
    }

    fn deliver(self: *RawEmitter, event: *const anyopaque) anyerror!void {
        // A callback may register another listener, reallocating the list, or
        // dispose a later listener. Capture only the initial length and fetch
        // each current slot immediately before delivery.
        const total = self.listeners.items.len;
        for (0..total) |index| {
            if (index >= self.listeners.items.len) break;
            if (self.listeners.items[index]) |listener| {
                try listener.call(event, listener.context);
            }
        }
    }
};

/// Port of `EventBufferer` from `src/vs/base/common/event.ts`.
///
/// Buffers events fired on attached emitters while `begin()`/`end()` is active
/// (supporting nested calls) and flushes them in FIFO order once the outermost
/// buffering scope finishes. Small payloads (<= 24 bytes, alignment <= 8) are
/// stored inline so buffering common pointer/struct events performs no per-event
/// heap allocations.
pub const EventBufferer = struct {
    const inline_cap = 24;

    const BufferedEntry = struct {
        emitter: ?*anyopaque,
        deliver: *const fn (emitter: *anyopaque, payload: *const anyopaque) anyerror!void,
        inline_buf: [inline_cap]u8 align(8) = undefined,
        heap_buf: ?[]u8 = null,
    };

    allocator: Allocator,
    depth: usize = 0,
    entries: std.ArrayList(BufferedEntry) = .empty,

    pub fn init(allocator: Allocator) EventBufferer {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *EventBufferer) void {
        for (self.entries.items) |entry| {
            if (entry.heap_buf) |buf| self.allocator.free(buf);
        }
        self.entries.deinit(self.allocator);
    }

    pub fn isBuffering(self: *const EventBufferer) bool {
        return self.depth > 0;
    }

    pub fn begin(self: *EventBufferer) void {
        self.depth += 1;
    }

    pub fn end(self: *EventBufferer) anyerror!void {
        if (self.depth == 0) return;
        self.depth -= 1;
        if (self.depth > 0 or self.entries.items.len == 0) return;

        // Swap out the queue so listeners firing re-entrant buffered events
        // enqueue cleanly into a fresh buffer.
        var pending = self.entries;
        self.entries = .empty;
        defer {
            for (pending.items) |entry| {
                if (entry.heap_buf) |buf| self.allocator.free(buf);
            }
            if (self.entries.capacity == 0) {
                pending.clearRetainingCapacity();
                self.entries = pending;
            } else {
                pending.deinit(self.allocator);
            }
        }

        for (pending.items) |*entry| {
            const emitter = entry.emitter orelse continue;
            const payload_ptr: *const anyopaque = if (entry.heap_buf) |buf|
                @ptrCast(buf.ptr)
            else
                @ptrCast(&entry.inline_buf);
            try entry.deliver(emitter, payload_ptr);
        }
    }

    fn cancelEmitter(self: *EventBufferer, emitter: *anyopaque) void {
        for (self.entries.items) |*entry| {
            if (entry.emitter == emitter) entry.emitter = null;
        }
    }

    fn enqueue(self: *EventBufferer, comptime T: type, emitter: *Emitter(T), payload: T) !void {
        const Adapter = struct {
            fn deliver(raw_emitter: *anyopaque, raw_payload: *const anyopaque) anyerror!void {
                const typed: *Emitter(T) = @ptrCast(@alignCast(raw_emitter));
                var value: T = undefined;
                if (@sizeOf(T) > 0) {
                    const src: [*]const u8 = @ptrCast(raw_payload);
                    @memcpy(std.mem.asBytes(&value), src[0..@sizeOf(T)]);
                }
                try typed.fireImmediate(value);
            }
        };

        var entry = BufferedEntry{
            .emitter = @ptrCast(emitter),
            .deliver = Adapter.deliver,
        };
        if (@sizeOf(T) == 0) {
            // Nothing to copy.
        } else if (@sizeOf(T) <= inline_cap and @alignOf(T) <= 8) {
            @memcpy(entry.inline_buf[0..@sizeOf(T)], std.mem.asBytes(&payload));
        } else {
            const buf = try self.allocator.alloc(u8, @sizeOf(T));
            @memcpy(buf, std.mem.asBytes(&payload));
            entry.heap_buf = buf;
        }
        errdefer if (entry.heap_buf) |buf| self.allocator.free(buf);
        try self.entries.append(self.allocator, entry);
    }
};

fn drainDeliveryQueue(queue: *DeliveryQueue) anyerror!void {
    while (queue.current) |raw| {
        if (queue.index >= queue.end) {
            queue.reset();
            return;
        }
        const index = queue.index;
        queue.index += 1;
        if (index >= raw.listeners.items.len) continue;
        if (raw.listeners.items[index]) |listener| {
            listener.call(queue.value.?, listener.context) catch |err| {
                queue.reset();
                return err;
            };
        }
    }
}

pub fn Emitter(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const ListenerId = usize;

        raw: RawEmitter,
        bufferer: ?*EventBufferer = null,

        pub fn init(allocator: Allocator) Self {
            return Self{ .raw = RawEmitter.init(allocator) };
        }

        pub fn deinit(self: *Self) void {
            if (self.bufferer) |buf| buf.cancelEmitter(@ptrCast(self));
            if (self.raw.queue) |queue| {
                if (queue.current == &self.raw) queue.reset();
            }
            self.raw.deinit();
        }

        pub fn setEventBufferer(self: *Self, bufferer: ?*EventBufferer) void {
            self.bufferer = bufferer;
        }

        pub fn fire(self: *Self, payload: T) anyerror!void {
            if (!self.hasListeners()) return;
            if (self.bufferer) |buf| {
                if (buf.isBuffering()) {
                    try buf.enqueue(T, self, payload);
                    return;
                }
            }
            try self.fireImmediate(payload);
        }

        fn fireImmediate(self: *Self, payload: T) anyerror!void {
            if (self.raw.queue) |queue| {
                if (queue.current != null) try drainDeliveryQueue(queue);
                if (self.raw.listeners.items.len > 1) {
                    queue.current = &self.raw;
                    queue.value = @ptrCast(&payload);
                    queue.index = 0;
                    queue.end = self.raw.listeners.items.len;
                    try drainDeliveryQueue(queue);
                    return;
                }
            }
            try self.raw.deliver(@ptrCast(&payload));
        }

        /// Uses `queue` for re-entrant ordered delivery. Upstream
        /// `CodeEditorWidget` puts all of its public emitters on one delivery
        /// queue so model events and their consumers keep a single order.
        pub fn setDeliveryQueue(self: *Self, queue: *DeliveryQueue) void {
            self.raw.queue = queue;
        }

        pub fn listenerCount(self: *const Self) usize {
            return self.raw.count();
        }

        pub fn hasListeners(self: *const Self) bool {
            return self.raw.has();
        }

        /// Registers a listener and returns an id that can be passed to
        /// `unlisten` when the listener's context is destroyed.
        pub fn listen(self: *Self, ctx: anytype, callback: fn (e: T, ctx: @TypeOf(ctx)) anyerror!void) !ListenerId {
            const Context = @TypeOf(ctx);
            const invoke = struct {
                fn call(payload: *const anyopaque, context: ?*anyopaque) anyerror!void {
                    const value: *const T = @ptrCast(@alignCast(payload));
                    switch (@typeInfo(Context)) {
                        .void => try callback(value.*, {}),
                        else => {
                            const typed: Context = @ptrCast(@alignCast(context.?));
                            try callback(value.*, typed);
                        },
                    }
                }
            }.call;
            const context: ?*anyopaque = switch (@typeInfo(Context)) {
                .void => null,
                else => @ptrCast(@alignCast(@constCast(ctx))),
            };
            return self.raw.add(.{ .call = invoke, .context = context });
        }

        /// Upstream Event subscriptions return an IDisposable.
        pub fn listenDisposable(self: *Self, ctx: anytype, comptime callback: fn (T, @TypeOf(ctx)) anyerror!void) !SignalSubscription {
            const Adapter = struct {
                fn remove(source: *anyopaque, id: usize) void {
                    const emitter: *Self = @ptrCast(@alignCast(source));
                    emitter.unlisten(id);
                }
            };
            return .{ .emitter = self, .listener_id = try self.listen(ctx, callback), .remove = Adapter.remove };
        }

        /// Port of Event.signal. Subscribe to the original emitter in its
        /// normal listener order, ignoring the event payload.
        pub fn listenSignal(self: *Self, ctx: anytype, comptime notify: fn (@TypeOf(ctx)) anyerror!void) !SignalSubscription {
            const Adapter = struct {
                fn call(_: T, target: @TypeOf(ctx)) anyerror!void {
                    try notify(target);
                }
            };
            return self.listenDisposable(ctx, Adapter.call);
        }

        pub fn unlisten(self: *Self, id: ListenerId) void {
            self.raw.remove(id);
        }

        pub fn event(self: *Self, ctx: anytype, callback: fn (e: T, ctx: @TypeOf(ctx)) anyerror!void) !void {
            _ = try self.listen(ctx, callback);
        }

        /// Registers a listener that cannot fail. The runtime function pointer
        /// travels in the listener context; only `Emitter(T)`'s trampoline
        /// knows the payload type.
        pub fn eventVoid(self: *Self, callback: *const fn (e: T) void) !void {
            const invoke = struct {
                fn call(payload: *const anyopaque, context: ?*anyopaque) anyerror!void {
                    const value: *const T = @ptrCast(@alignCast(payload));
                    const target: *const fn (T) void = @ptrCast(@alignCast(context.?));
                    target(value.*);
                }
            }.call;
            _ = try self.raw.add(.{ .call = invoke, .context = @ptrCast(@alignCast(@constCast(callback))) });
        }
    };
}

/// Port of `Event.fromObservable` (`EmitterObserver` in `src/vs/base/common/event.ts`).
/// Subscribes to `obs` when the first listener is added and unsubscribes when
/// the last listener is removed, coalescing updates per transaction.
pub fn ObservableEvent(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        obs: observable_base.Observable(T),
        emitter: Emitter(T),
        observer: observable_base.IObserver = undefined,
        counter: usize = 0,
        has_changed: bool = false,
        listening: bool = false,
        destroyed: bool = false,

        pub fn init(allocator: Allocator, obs: observable_base.Observable(T)) !*Self {
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .obs = obs,
                .emitter = Emitter(T).init(allocator),
            };
            self.observer = .{ .context = self, .vtable = &observer_vtable };
            return self;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            if (self.listening) {
                self.listening = false;
                self.obs.removeObserver(&self.observer);
            }
            self.emitter.deinit();
            self.allocator.destroy(self);
        }

        pub fn listen(
            self: *Self,
            ctx: anytype,
            comptime callback: fn (e: T, ctx: @TypeOf(ctx)) anyerror!void,
        ) !Emitter(T).ListenerId {
            if (!self.listening) {
                self.listening = true;
                self.obs.addObserver(&self.observer);
                self.obs.reportChanges();
            }
            return self.emitter.listen(ctx, callback);
        }

        pub fn listenDisposable(
            self: *Self,
            ctx: anytype,
            comptime callback: fn (T, @TypeOf(ctx)) anyerror!void,
        ) !SignalSubscription {
            const Adapter = struct {
                fn remove(source: *anyopaque, id: usize) void {
                    const typed: *Self = @ptrCast(@alignCast(source));
                    typed.unlisten(id);
                }
            };
            const id = try self.listen(ctx, callback);
            return .{ .emitter = self, .listener_id = id, .remove = Adapter.remove };
        }

        pub fn unlisten(self: *Self, id: Emitter(T).ListenerId) void {
            self.emitter.unlisten(id);
            if (self.listening and !self.emitter.hasListeners()) {
                self.listening = false;
                self.obs.removeObserver(&self.observer);
            }
        }

        const observer_vtable = observable_base.IObserver.VTable{
            .begin_update = beginUpdate,
            .end_update = endUpdate,
            .handle_possible_change = handlePossibleChange,
            .handle_change = handleChange,
        };

        fn cast(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn beginUpdate(context: *anyopaque, _: observable_base.ErasedObservable) void {
            cast(context).counter += 1;
        }

        fn handlePossibleChange(_: *anyopaque, _: observable_base.ErasedObservable) void {}

        fn handleChange(context: *anyopaque, _: observable_base.ErasedObservable, _: ?*const anyopaque) void {
            cast(context).has_changed = true;
        }

        fn endUpdate(context: *anyopaque, _: observable_base.ErasedObservable) void {
            const self = cast(context);
            if (self.counter > 0) self.counter -= 1;
            if (self.counter == 0) {
                self.obs.reportChanges();
                if (self.has_changed) {
                    self.has_changed = false;
                    self.emitter.fire(self.obs.get()) catch |err| {
                        observable_deps.onUnexpectedError(err, "Event.fromObservable listener");
                    };
                }
            }
        }
    };
}

/// Port of `Event.fromObservable`. When `store` is supplied, the returned
/// `ObservableEvent(T)` is automatically destroyed with the store.
pub fn fromObservable(
    comptime T: type,
    allocator: Allocator,
    obs: observable_base.Observable(T),
    store: ?*lifecycle.DisposableStore,
) !*ObservableEvent(T) {
    const evt = try ObservableEvent(T).init(allocator, obs);
    if (store) |s| {
        const Helper = struct {
            fn dispose(target: *ObservableEvent(T)) void {
                target.destroy();
            }
        };
        s.add(lifecycle.IDisposable.from(ObservableEvent(T), evt, Helper.dispose));
    }
    return evt;
}

/// Port of `Event.fromObservableLight`. Attaches an observer directly to `obs`,
/// calls `reportChanges()` immediately, and coalesces notifications per
/// transaction.
pub fn fromObservableLight(
    comptime T: type,
    allocator: Allocator,
    obs: observable_base.Observable(T),
    listener_ctx: anytype,
    comptime listener: fn (@TypeOf(listener_ctx)) anyerror!void,
) !lifecycle.IDisposable {
    const Context = @TypeOf(listener_ctx);
    const Bridge = struct {
        allocator: Allocator,
        obs: observable_base.Observable(T),
        listener_ctx: ?*anyopaque,
        listener_fn: *const fn (?*anyopaque) anyerror!void,
        observer: observable_base.IObserver = undefined,
        count: usize = 0,
        did_change: bool = false,
        disposed: bool = false,

        fn beginUpdate(context: *anyopaque, _: observable_base.ErasedObservable) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.count += 1;
        }

        fn endUpdate(context: *anyopaque, _: observable_base.ErasedObservable) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.count > 0) self.count -= 1;
            if (self.count == 0) {
                self.obs.reportChanges();
                if (self.did_change) {
                    self.did_change = false;
                    self.listener_fn(self.listener_ctx) catch |err| {
                        observable_deps.onUnexpectedError(err, "Event.fromObservableLight listener");
                    };
                }
            }
        }

        fn handlePossibleChange(_: *anyopaque, _: observable_base.ErasedObservable) void {}

        fn handleChange(context: *anyopaque, _: observable_base.ErasedObservable, _: ?*const anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.did_change = true;
        }

        fn disposeTyped(self: *@This()) void {
            if (self.disposed) return;
            self.disposed = true;
            self.obs.removeObserver(&self.observer);
            self.allocator.destroy(self);
        }

        const vtable = observable_base.IObserver.VTable{
            .begin_update = beginUpdate,
            .end_update = endUpdate,
            .handle_possible_change = handlePossibleChange,
            .handle_change = handleChange,
        };
    };

    const bridge = try allocator.create(Bridge);
    bridge.* = .{
        .allocator = allocator,
        .obs = obs,
        .listener_ctx = switch (@typeInfo(Context)) {
            .void => null,
            else => @ptrCast(@alignCast(@constCast(listener_ctx))),
        },
        .listener_fn = struct {
            fn call(raw_ctx: ?*anyopaque) anyerror!void {
                switch (@typeInfo(Context)) {
                    .void => try listener({}),
                    else => {
                        const typed: Context = @ptrCast(@alignCast(raw_ctx.?));
                        try listener(typed);
                    },
                }
            }
        }.call,
    };
    bridge.observer = .{ .context = bridge, .vtable = &Bridge.vtable };
    obs.addObserver(&bridge.observer);
    obs.reportChanges();
    return lifecycle.IDisposable.from(Bridge, bridge, Bridge.disposeTyped);
}

test "hasListeners" {
    var emitter = Emitter(i32).init(std.testing.allocator);
    defer emitter.deinit();

    try emitter.event({}, struct {
        fn cb(e: i32, ctx: void) !void {
            _ = e;
            _ = ctx;
        }
    }.cb);

    try std.testing.expect(emitter.hasListeners());
}

test "fire" {
    var emitter = Emitter(i32).init(std.testing.allocator);
    defer emitter.deinit();

    var count: i32 = 0;
    try emitter.event(&count, struct {
        fn cb(e: i32, ctx: *i32) !void {
            ctx.* = e;
        }
    }.cb);

    try emitter.fire(1);
    try std.testing.expectEqual(1, count);
}

test "two listeners" {
    var emitter = Emitter(i32).init(std.testing.allocator);
    defer emitter.deinit();

    var count: i32 = 0;
    try emitter.event(&count, struct {
        fn cb(_: i32, ctx: *i32) !void {
            ctx.* += 1;
        }
    }.cb);

    try emitter.event(&count, struct {
        fn cb(_: i32, ctx: *i32) !void {
            ctx.* += 2;
        }
    }.cb);

    try emitter.fire(1);
    try std.testing.expectEqual(3, count);
}

test "Emitter: dispose during emission and unregister remaining subscriptions" {
    const State = struct {
        emitter: *Emitter(void),
        calls: usize = 0,

        fn onEvent(_: void, self: *@This()) !void {
            if (self.calls == 10) self.emitter.deinit();
            self.calls += 1;
        }
    };
    var emitter = Emitter(void).init(std.testing.allocator);
    defer emitter.deinit();
    var state: State = .{ .emitter = &emitter };
    var subscriptions: [25]SignalSubscription = undefined;
    for (&subscriptions) |*subscription| subscription.* = try emitter.listenDisposable(&state, State.onEvent);
    try emitter.fire({});
    for (subscriptions) |subscription| subscription.dispose();
    try std.testing.expectEqual(11, state.calls);
}

test "Emitter: registering listeners during delivery does not invalidate the current event" {
    const State = struct {
        emitter: *Emitter(void),
        added: bool = false,
        old_calls: usize = 0,
        new_calls: usize = 0,

        fn register(_: void, self: *@This()) !void {
            if (self.added) return;
            self.added = true;
            for (0..32) |_| _ = try self.emitter.listen(self, addedListener);
        }

        fn oldListener(_: void, self: *@This()) !void {
            self.old_calls += 1;
        }

        fn addedListener(_: void, self: *@This()) !void {
            self.new_calls += 1;
        }
    };
    var emitter = Emitter(void).init(std.testing.allocator);
    defer emitter.deinit();
    var state: State = .{ .emitter = &emitter };
    _ = try emitter.listen(&state, State.register);
    _ = try emitter.listen(&state, State.oldListener);
    try emitter.fire({});
    try std.testing.expectEqual(@as(usize, 1), state.old_calls);
    try std.testing.expectEqual(@as(usize, 0), state.new_calls);
    try emitter.fire({});
    try std.testing.expectEqual(@as(usize, 2), state.old_calls);
    try std.testing.expectEqual(@as(usize, 32), state.new_calls);
}

test "Emitter: a shared delivery queue finishes current listeners before nested events" {
    const State = struct {
        a: *Emitter(void),
        b: *Emitter(void),
        calls: [8]u8 = undefined,
        count: usize = 0,

        fn record(self: *@This(), value: u8) void {
            self.calls[self.count] = value;
            self.count += 1;
        }
        fn a1(_: void, state: *@This()) !void {
            state.record('1');
            try state.b.fire({});
        }
        fn a2(_: void, state: *@This()) !void {
            state.record('2');
        }
        fn b1(_: void, state: *@This()) !void {
            state.record('3');
        }
        fn b2(_: void, state: *@This()) !void {
            state.record('4');
        }
    };
    var a = Emitter(void).init(std.testing.allocator);
    defer a.deinit();
    var b = Emitter(void).init(std.testing.allocator);
    defer b.deinit();
    var queue: DeliveryQueue = .{};
    a.setDeliveryQueue(&queue);
    b.setDeliveryQueue(&queue);
    var state: State = .{ .a = &a, .b = &b };
    _ = try a.listen(&state, State.a1);
    _ = try a.listen(&state, State.a2);
    _ = try b.listen(&state, State.b1);
    _ = try b.listen(&state, State.b2);

    try a.fire({});
    try std.testing.expectEqualStrings("1234", state.calls[0..state.count]);
}
