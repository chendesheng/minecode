// Port of `src/vs/base/common/observableInternal/utils/promise.ts`.
//
// The observable side of a shared `Promise(T)`: settlement is published in a
// transaction on the owning event loop, and the promise's fulfilled payload is
// moved into the observable (the promise no longer owns it). Rejection is
// preserved on `PromiseResult`; `resolvedValue` surfaces it as a derived
// compute error.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const observableValueModule = @import("../observables/observableValue.zig");
const derivedModule = @import("../observables/derived.zig");
const autorunModule = @import("../reactions/autorun.zig");
const transactionModule = @import("../transaction.zig");
const deps = @import("../commonFacade/deps.zig");
const promiseModule = @import("../../promise.zig");
const dispatch = @import("../../windowDispatch.zig");

const Observable = base.Observable;
const ObservableValue = observableValueModule.ObservableValue;
const Derived = derivedModule.Derived;
const ITransaction = base.ITransaction;
const Promise = promiseModule.Promise;
pub const PromiseResult = promiseModule.PromiseResult;

pub const PromiseValueError = error{PromiseRejected};

pub fn ObservablePromise(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        io: std.Io,
        queue: *dispatch.Queue,
        promise: *Promise(T),
        result: *ObservableValue(?PromiseResult(T), void),
        resolved_value: *Derived(?T, void, void),
        then_subscription: Promise(T).Subscription,
        catch_subscription: Promise(T).Subscription,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            io: std.Io,
            queue: *dispatch.Queue,
            promise_instance: *Promise(T),
        ) !*Self {
            const result = try ObservableValue(?PromiseResult(T), void).init(
                allocator,
                .init(null, "promiseResult", null),
                null,
                deps.strictEquals(?PromiseResult(T)),
                null,
            );
            errdefer result.destroy();

            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .queue = queue,
                .promise = promise_instance,
                .result = result,
                .resolved_value = undefined,
                .then_subscription = .{},
                .catch_subscription = .{},
            };

            const Fulfilled = struct {
                fn callback(owner: *Self, _: *Promise(T), state: PromiseResult(T)) !void {
                    const value = state.fulfilled;
                    const Tx = struct {
                        owner: *Self,
                        value: T,
                        fn run(ctx: *@This(), tx: ITransaction) anyerror!void {
                            ctx.owner.result.set(.{ .fulfilled = ctx.value }, tx, null);
                        }
                    };
                    var tx_ctx = Tx{ .owner = owner, .value = value };
                    try transactionModule.transaction(owner.allocator, &tx_ctx, "onPromiseResolved", Tx.run);
                }
            };
            const Rejected = struct {
                fn callback(owner: *Self, _: *Promise(T), state: PromiseResult(T)) !void {
                    const Tx = struct {
                        owner: *Self,
                        reason: anyerror,
                        fn run(ctx: *@This(), tx: ITransaction) anyerror!void {
                            ctx.owner.result.set(.{ .rejected = ctx.reason }, tx, null);
                        }
                    };
                    var tx_ctx = Tx{ .owner = owner, .reason = state.rejected };
                    try transactionModule.transaction(owner.allocator, &tx_ctx, "onPromiseRejected", Tx.run);
                }
            };

            self.then_subscription = try promise_instance.then(queue, self, Fulfilled.callback);
            errdefer self.then_subscription.dispose();
            self.catch_subscription = try promise_instance.catch_(queue, self, Rejected.callback);
            errdefer self.catch_subscription.dispose();

            const ResolvedValue = struct {
                fn compute(owner: *Self, reader: *derivedModule.DerivedReader(void)) !?T {
                    const result_value = owner.result.observable().read(reader) orelse return null;
                    return switch (result_value) {
                        .pending => null,
                        .rejected => |err| err,
                        .fulfilled => |value| value,
                    };
                }
            };
            self.resolved_value = try derivedModule.derived(?T, allocator, self, ResolvedValue.compute, null);
            return self;
        }

        pub fn getPromise(self: *Self) *Promise(T) {
            return self.promise;
        }

        pub fn getResult(self: *Self) Observable(?PromiseResult(T)) {
            return self.result.observable();
        }

        pub fn getResolvedValue(self: *Self) Observable(?T) {
            return self.resolved_value.observable();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.then_subscription.dispose();
            self.catch_subscription.dispose();
            self.resolved_value.destroy();
            self.result.destroy();
            self.promise.deinit();
            self.allocator.destroy(self);
        }
    };
}

/// Convenience constructor: creates a settled-promise wrapper from an existing
/// shared promise.
pub fn observablePromise(
    comptime T: type,
    allocator: Allocator,
    io: std.Io,
    queue: *dispatch.Queue,
    promise_instance: *Promise(T),
) !*ObservablePromise(T) {
    return ObservablePromise(T).init(allocator, io, queue, promise_instance);
}

pub const PromiseValue = struct {
    pub fn of(comptime T: type) type {
        return struct {
            value: ?T = null,
        };
    }
};

/// `observableFromPromise`: success-only observable over a shared promise.
pub fn ObservableFromPromise(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        value: *ObservableValue(PromiseValue.of(T), void),
        subscription: Promise(T).Subscription,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            queue: *dispatch.Queue,
            promise_instance: *Promise(T),
        ) !*Self {
            const value = try ObservableValue(PromiseValue.of(T), void).init(
                allocator,
                .init(null, "promiseValue", null),
                .{},
                deps.strictEquals(PromiseValue.of(T)),
                null,
            );
            errdefer value.destroy();
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{ .allocator = allocator, .value = value, .subscription = .{} };

            const Fulfilled = struct {
                fn callback(owner: *Self, _: *Promise(T), state: PromiseResult(T)) !void {
                    owner.value.set(.{ .value = state.fulfilled }, null, null);
                }
            };
            self.subscription = try promise_instance.then(queue, self, Fulfilled.callback);
            return self;
        }

        pub fn observable(self: *Self) Observable(PromiseValue.of(T)) {
            return self.value.observable();
        }

        pub fn dispose(self: *Self) void {
            self.subscription.dispose();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.subscription.dispose();
            self.value.destroy();
            self.allocator.destroy(self);
        }
    };
}

pub fn observableFromPromise(
    comptime T: type,
    allocator: Allocator,
    queue: *dispatch.Queue,
    promise_instance: *Promise(T),
) !*ObservableFromPromise(T) {
    return ObservableFromPromise(T).init(allocator, queue, promise_instance);
}

/// Port of upstream `ObservableLazy`: caches the first computed value, and
/// inspecting the cache does not compute it.
pub fn ObservableLazy(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        compute_ctx: *anyopaque,
        compute_fn: *const fn (context: *anyopaque) T,
        cached: *ObservableValue(?T, void),
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            compute_ctx: anytype,
            comptime compute_fn: fn (@TypeOf(compute_ctx)) T,
        ) !*Self {
            const cached = try ObservableValue(?T, void).init(
                allocator,
                .init(null, "lazyValue", null),
                null,
                deps.strictEquals(?T),
                null,
            );
            errdefer cached.destroy();
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .compute_ctx = @ptrCast(@alignCast(compute_ctx)),
                .compute_fn = struct {
                    fn call(context: *anyopaque) T {
                        const typed: @TypeOf(compute_ctx) = @ptrCast(@alignCast(context));
                        return compute_fn(typed);
                    }
                }.call,
                .cached = cached,
            };
            return self;
        }

        pub fn cachedValue(self: *Self) Observable(?T) {
            return self.cached.observable();
        }

        pub fn getValue(self: *Self) T {
            if (self.cached.value) |value| return value;
            const value = self.compute_fn(self.compute_ctx);
            self.cached.set(value, null, null);
            return value;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.cached.destroy();
            self.allocator.destroy(self);
        }
    };
}

/// Lazy promise: inspecting the cached result never starts the computation.
pub fn ObservableLazyPromise(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        io: std.Io,
        queue: *dispatch.Queue,
        compute_ctx: *anyopaque,
        compute_fn: *const fn (context: *anyopaque) anyerror!T,
        cached: *ObservableValue(?*ObservablePromise(T), void),
        cached_result: *Derived(?PromiseResult(T), void, void),
        future: ?std.Io.Future(void) = null,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            io: std.Io,
            queue: *dispatch.Queue,
            compute_ctx: anytype,
            comptime compute_fn: fn (@TypeOf(compute_ctx)) anyerror!T,
        ) !*Self {
            const cached = try ObservableValue(?*ObservablePromise(T), void).init(
                allocator,
                .init(null, "lazyPromise", null),
                null,
                deps.strictEquals(?*ObservablePromise(T)),
                null,
            );
            errdefer cached.destroy();
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .queue = queue,
                .compute_ctx = @ptrCast(@alignCast(compute_ctx)),
                .compute_fn = struct {
                    fn call(context: *anyopaque) anyerror!T {
                        const typed: @TypeOf(compute_ctx) = @ptrCast(@alignCast(context));
                        return compute_fn(typed);
                    }
                }.call,
                .cached = cached,
                .cached_result = undefined,
            };
            const CachedResult = struct {
                fn compute(owner: *Self, reader: *derivedModule.DerivedReader(void)) !?PromiseResult(T) {
                    const promise_instance = reader.read(?*ObservablePromise(T), owner.cached.observable()) orelse return null;
                    return reader.read(?PromiseResult(T), promise_instance.getResult());
                }
            };
            self.cached_result = try derivedModule.derived(?PromiseResult(T), allocator, self, CachedResult.compute, null);
            return self;
        }

        pub fn getCachedResult(self: *Self) Observable(?PromiseResult(T)) {
            return self.cached_result.observable();
        }

        pub fn getPromise(self: *Self) !*Promise(T) {
            if (self.cached.value) |existing| return existing.getPromise();
            const promise_instance = try Promise(T).init(self.allocator, self.io, .{});
            var promise_owned = true;
            errdefer if (promise_owned) promise_instance.deinit();
            const observable_promise = try ObservablePromise(T).init(self.allocator, self.io, self.queue, promise_instance);
            promise_owned = false;
            errdefer observable_promise.destroy();
            const Job = struct {
                self: *Self,
                promise: *Promise(T),
                fn run(job: *@This()) void {
                    const result = job.self.compute_fn(job.self.compute_ctx);
                    if (result) |value| {
                        _ = job.promise.resolve(value);
                    } else |err| {
                        _ = job.promise.reject(err);
                    }
                    job.self.allocator.destroy(job);
                }
            };
            const job = try self.allocator.create(Job);
            job.* = .{ .self = self, .promise = promise_instance };
            self.future = self.io.async(Job.run, .{job});
            self.cached.set(observable_promise, null, null);
            return promise_instance;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            if (self.future) |*future| {
                future.await(self.io);
                self.future = null;
            }
            self.cached_result.destroy();
            if (self.cached.value) |existing| existing.destroy();
            self.cached.destroy();
            self.allocator.destroy(self);
        }
    };
}

/// Tracks a changing observable promise, retaining the last successful value
/// while a newer promise is pending. Superseded results are ignored.
pub fn ObservableResolvedPromise(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        source: Observable(*ObservablePromise(T)),
        last_resolved: *ObservableValue(T, void),
        is_resolving: *ObservableValue(bool, void),
        watcher: *autorunModule.AutorunObserver(void),
        running: ?*ObservablePromise(T) = null,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            source: Observable(*ObservablePromise(T)),
            initial_value: T,
            store: *base.DisposableStore,
        ) !*Self {
            const last_resolved = try ObservableValue(T, void).init(
                allocator,
                .init(null, "lastResolved", null),
                initial_value,
                deps.strictEquals(T),
                null,
            );
            errdefer last_resolved.destroy();
            const is_resolving = try ObservableValue(bool, void).init(
                allocator,
                .init(null, "isResolving", null),
                false,
                deps.strictEquals(bool),
                null,
            );
            errdefer is_resolving.destroy();
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .source = source,
                .last_resolved = last_resolved,
                .is_resolving = is_resolving,
                .watcher = undefined,
            };
            const Watch = struct {
                fn run(owner: *Self, reader: *autorunModule.AutorunReader) anyerror!void {
                    const current = reader.read(*ObservablePromise(T), owner.source);
                    owner.running = current;
                    const result = reader.read(?PromiseResult(T), current.getResult());
                    if (result) |settled| {
                        switch (settled) {
                            .pending => {},
                            .fulfilled => |value| {
                                if (current == owner.running.?) {
                                    owner.is_resolving.set(false, null, null);
                                    owner.last_resolved.set(value, null, null);
                                }
                            },
                            .rejected => |err| {
                                if (current == owner.running.?) {
                                    owner.is_resolving.set(false, null, null);
                                }
                                deps.onBugIndicatingError(err, "ObservableResolvedPromise rejected");
                            },
                        }
                    } else {
                        owner.is_resolving.set(true, null, null);
                    }
                }
            };
            self.watcher = try autorunModule.autorun(allocator, self, Watch.run, null);
            store.add(.{
                .context = self,
                .disposeFn = struct {
                    fn dispose(context: *anyopaque) void {
                        const owner: *Self = @ptrCast(@alignCast(context));
                        owner.destroy();
                    }
                }.dispose,
            });
            return self;
        }

        pub fn getLastResolved(self: *Self) Observable(T) {
            return self.last_resolved.observable();
        }

        pub fn getIsResolving(self: *Self) Observable(bool) {
            return self.is_resolving.observable();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.watcher.destroy();
            self.last_resolved.destroy();
            self.is_resolving.destroy();
            self.allocator.destroy(self);
        }
    };
}

test "PromiseValue is empty before settlement" {
    const value = PromiseValue.of(i32){};
    try std.testing.expect(value.value == null);
}

test "ObservablePromise publishes fulfilment on the owner queue" {
    const a = std.testing.allocator;
    var queue: dispatch.Queue = .{ .io = std.testing.io };
    const shared = try Promise(i32).init(a, std.testing.io, .{});
    const observable_promise = try ObservablePromise(i32).init(a, std.testing.io, &queue, shared);
    defer observable_promise.destroy();

    var seen: ?i32 = null;
    const Ctx = struct {
        seen: *?i32,
        result: Observable(?PromiseResult(i32)),
        fn run(self: *@This(), reader: *autorunModule.AutorunReader) !void {
            const result = reader.read(?PromiseResult(i32), self.result);
            if (result) |settled| {
                switch (settled) {
                    .fulfilled => |value| self.seen.* = value,
                    else => {},
                }
            }
        }
    };
    var ctx = Ctx{ .seen = &seen, .result = observable_promise.getResult() };
    const watcher = try autorunModule.autorun(a, &ctx, Ctx.run, null);
    defer watcher.destroy();

    _ = shared.resolve(5);
    _ = queue.dispatch(0);
    try std.testing.expectEqual(@as(?i32, 5), seen);
}

test "ObservablePromise publishes rejection" {
    const a = std.testing.allocator;
    var queue: dispatch.Queue = .{ .io = std.testing.io };
    const shared = try Promise(i32).init(a, std.testing.io, .{});
    const observable_promise = try ObservablePromise(i32).init(a, std.testing.io, &queue, shared);
    defer observable_promise.destroy();

    var rejected = false;
    const Ctx = struct {
        rejected: *bool,
        result: Observable(?PromiseResult(i32)),
        fn run(self: *@This(), reader: *autorunModule.AutorunReader) !void {
            const result = reader.read(?PromiseResult(i32), self.result);
            if (result) |settled| {
                if (settled == .rejected) self.rejected.* = true;
            }
        }
    };
    var ctx = Ctx{ .rejected = &rejected, .result = observable_promise.getResult() };
    const watcher = try autorunModule.autorun(a, &ctx, Ctx.run, null);
    defer watcher.destroy();

    _ = shared.reject(error.Boom);
    _ = queue.dispatch(0);
    try std.testing.expect(rejected);
}
