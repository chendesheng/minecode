const std = @import("std");
const Allocator = std.mem.Allocator;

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

/// Type-erased listener storage shared by every `Emitter(T)`.
///
/// `Emitter(T)` stores its listeners here instead of in a `Managed(?Listener)`
/// parameterized by `T`, so the allocation growth, delivery loop and listener
/// bookkeeping compile once for the whole program rather than once per event
/// payload type. `Emitter(T)` only adds the small typed trampoline.
const RawEmitter = struct {
    listeners: std.array_list.Managed(?RawListener),

    fn init(allocator: Allocator) RawEmitter {
        return .{ .listeners = std.array_list.Managed(?RawListener).init(allocator) };
    }

    fn deinit(self: *RawEmitter) void {
        self.listeners.deinit();
    }

    fn add(self: *RawEmitter, listener: RawListener) !usize {
        try self.listeners.append(listener);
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
            if (self.listeners.items[index]) |listener| {
                try listener.call(event, listener.context);
            }
        }
    }
};

pub fn Emitter(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const ListenerId = usize;

        raw: RawEmitter,

        pub fn init(allocator: Allocator) Self {
            return Self{ .raw = RawEmitter.init(allocator) };
        }

        pub fn deinit(self: *Self) void {
            self.raw.deinit();
        }

        pub fn fire(self: *Self, payload: T) anyerror!void {
            try self.raw.deliver(@ptrCast(&payload));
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
