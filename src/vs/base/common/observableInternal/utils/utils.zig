// Port of `src/vs/base/common/observableInternal/utils/utils.ts`.
//
// Adaptations:
//  * JavaScript observables are garbage collected; `keepObserved` and
//    `recomputeInitiallyAndOnChange` return an explicit handle whose
//    `destroy` releases the observer.
//  * Timer-based helpers (`debouncedObservable`, `throttledObservable`,
//    `wasEventTriggeredRecently`) use `DeadlineTimer` and a `Clock` backed by
//    the owning event loop instead of JavaScript `setTimeout`.
//  * Promise helpers are host adapters; see `utils/promise.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const base = @import("../base.zig");
const baseObservable = @import("../observables/baseObservable.zig");
const derived = @import("../observables/derived.zig");
const observableValueModule = @import("../observables/observableValue.zig");
const observableSignalModule = @import("../observables/observableSignal.zig");
const observableFromEvent = @import("../observables/observableFromEvent.zig");
const logging = @import("../logging/logging.zig");
const deps = @import("../commonFacade/deps.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugOwner = @import("../debugName.zig").DebugOwner;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const event = @import("../../event.zig");
const deadlineTimer = @import("../../deadlineTimer.zig");
const timeCompat = @import("../../timeCompat.zig");
const transactionModule = @import("../transaction.zig");
const autorunModule = @import("../reactions/autorun.zig");

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const DisposableStore = base.DisposableStore;
const IDisposable = base.IDisposable;

/// A signal-like observable that fires whenever the source changes, even when
/// the new value is equal (upstream `signalFromObservable`).
pub fn signalFromObservable(
    comptime T: type,
    allocator: Allocator,
    owner: ?*const DebugOwner,
    observable: Observable(T),
    location: ?DebugLocation,
) !*derived.Derived(void, void, void) {
    const Context = struct {
        allocator: Allocator,
        observable: Observable(T),
    };
    const context = try allocator.create(Context);
    var ctx_owned = true;
    errdefer if (ctx_owned) allocator.destroy(context);
    context.* = .{ .allocator = allocator, .observable = observable };
    const Compute = struct {
        fn compute(ctx: *Context, reader: *derived.DerivedReader(void)) !void {
            _ = reader.read(T, ctx.observable);
        }
    };
    const Destroy = struct {
        fn destroy(ctx: *Context) void {
            ctx.allocator.destroy(ctx);
        }
    };
    const result = try derived.derivedOpts(
        void,
        allocator,
        .{
            .owner = owner,
            .equality = deps.alwaysFalse(void),
            .on_destroy = deps.callback(Context, Destroy.destroy),
            .on_destroy_context = context,
        },
        context,
        Compute.compute,
        location,
    );
    ctx_owned = false;
    return result;
}

/// Port of upstream `derivedObservableWithCache`.
pub fn derivedObservableWithCache(
    comptime T: type,
    allocator: Allocator,
    owner: ?*const DebugOwner,
    context: anytype,
    comptime compute_fn: fn (@TypeOf(context), *derived.DerivedReader(void), ?T) anyerror!T,
) !*derived.Derived(T, void, void) {
    const State = struct {
        allocator: Allocator,
        context: @TypeOf(context),
        compute_fn: *const fn (@TypeOf(context), *derived.DerivedReader(void), ?T) anyerror!T,
        last_value: ?T = null,
    };
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    state.* = .{ .allocator = allocator, .context = context, .compute_fn = compute_fn };
    const Compute = struct {
        fn compute(run_state: *State, reader: *derived.DerivedReader(void)) !T {
            const value = try run_state.compute_fn(run_state.context, reader, run_state.last_value);
            run_state.last_value = value;
            return value;
        }
    };
    const Destroy = struct {
        fn destroy(run_state: *State) void {
            run_state.allocator.destroy(run_state);
        }
    };
    return derived.derivedOpts(
        T,
        allocator,
        .{
            .owner = owner,
            .on_destroy = deps.callback(State, Destroy.destroy),
            .on_destroy_context = state,
        },
        state,
        Compute.compute,
        null,
    );
}

/// Keeps an observable observed without forcing recomputation (unless
/// `force_recompute` is set), matching upstream `KeepAliveObserver`.
pub fn KeepAliveObserver(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        observable: Observable(T),
        force_recompute: bool,
        handle_value: ?*const fn (context: *anyopaque, value: T) void,
        handle_value_context: ?*anyopaque,
        counter: usize = 0,
        observer: IObserver = undefined,
        disposed: bool = false,

        pub fn init(
            allocator: Allocator,
            observable: Observable(T),
            force_recompute: bool,
            handle_value: ?*const fn (context: *anyopaque, value: T) void,
            handle_value_context: ?*anyopaque,
        ) !*Self {
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .observable = observable,
                .force_recompute = force_recompute,
                .handle_value = handle_value,
                .handle_value_context = handle_value_context,
            };
            self.observer = .{ .context = self, .vtable = &observer_vtable };
            return self;
        }

        pub fn attach(self: *Self) void {
            self.observable.addObserver(&self.observer);
        }

        pub fn runInitially(self: *Self) void {
            self.beginUpdate(self.observable.erased);
            self.endUpdate(self.observable.erased);
        }

        pub fn dispose(self: *Self) void {
            if (self.disposed) return;
            self.disposed = true;
            self.observable.removeObserver(&self.observer);
        }

        pub fn destroy(self: *Self) void {
            self.dispose();
            self.allocator.destroy(self);
        }

        fn beginUpdate(self: *Self, _: ErasedObservable) void {
            self.counter += 1;
        }

        fn endUpdate(self: *Self, source: ErasedObservable) void {
            if (self.counter == 1 and self.force_recompute) {
                if (self.handle_value) |handle| {
                    var value: T = undefined;
                    source.getInto(@ptrCast(&value));
                    handle(self.handle_value_context orelse @ptrFromInt(@alignOf(usize)), value);
                } else {
                    source.reportChanges();
                }
            }
            if (self.counter > 0) self.counter -= 1;
        }

        fn handlePossibleChange(_: *Self, _: ErasedObservable) void {}

        fn handleChange(_: *Self, _: ErasedObservable, _: ?*const anyopaque) void {}

        const observer_vtable = IObserver.VTable{
            .begin_update = beginThunk,
            .end_update = endThunk,
            .handle_possible_change = possibleThunk,
            .handle_change = changeThunk,
        };

        fn cast(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn beginThunk(context: *anyopaque, observable: ErasedObservable) void {
            cast(context).beginUpdate(observable);
        }

        fn endThunk(context: *anyopaque, observable: ErasedObservable) void {
            cast(context).endUpdate(observable);
        }

        fn possibleThunk(context: *anyopaque, observable: ErasedObservable) void {
            cast(context).handlePossibleChange(observable);
        }

        fn changeThunk(context: *anyopaque, observable: ErasedObservable, change: ?*const anyopaque) void {
            cast(context).handleChange(observable, change);
        }
    };
}

/// Port of upstream `keepObserved`.
pub fn keepObserved(
    comptime T: type,
    allocator: Allocator,
    observable: Observable(T),
) !*KeepAliveObserver(T) {
    const observer = try KeepAliveObserver(T).init(allocator, observable, false, null, null);
    observer.attach();
    return observer;
}

/// Port of upstream `recomputeInitiallyAndOnChange`.
pub fn recomputeInitiallyAndOnChange(
    comptime T: type,
    allocator: Allocator,
    observable: Observable(T),
    handle_value: ?*const fn (context: *anyopaque, value: T) void,
    handle_value_context: ?*anyopaque,
) !*KeepAliveObserver(T) {
    const observer = try KeepAliveObserver(T).init(allocator, observable, true, handle_value, handle_value_context);
    observer.attach();
    observer.runInitially();
    return observer;
}

/// Adds a `KeepAliveObserver` to a disposable store.
pub fn storeKeepObserved(
    comptime T: type,
    allocator: Allocator,
    store: *DisposableStore,
    observable: Observable(T),
) !void {
    const observer = try keepObserved(T, allocator, observable);
    const Helper = struct {
        fn dispose(inner: *KeepAliveObserver(T)) void {
            inner.destroy();
        }
    };
    store.add(IDisposable.from(*KeepAliveObserver(T), observer, Helper.dispose));
}

test "keepObserved keeps a derived cached" {
    const a = std.testing.allocator;
    const observableValue = @import("../observables/observableValue.zig");
    const o = try observableValue.observableValue(i32, void, a, "source", 0, null);
    defer o.destroy();
    var compute_count: usize = 0;
    const Ctx = struct {
        o: *observableValue.ObservableValue(i32, void),
        count: *usize,
        fn compute(self: *@This(), reader: *derived.DerivedReader(void)) !i32 {
            self.count.* += 1;
            return reader.read(i32, self.o.observable());
        }
    };
    var ctx = Ctx{ .o = o, .count = &compute_count };
    const d = try derived.derived(i32, a, &ctx, Ctx.compute, null);
    defer d.destroy();
    const keep = try keepObserved(i32, a, d.observable());
    defer keep.destroy();
    _ = d.get();
    _ = d.get();
    try std.testing.expectEqual(@as(usize, 1), compute_count);
}

/// Owner clock used by timer-backed observables. Tests pass an explicit
/// function; production uses the owner Io's real clock, while the queue
/// dispatches the resulting deadline.
pub const Clock = struct {
    context: ?*anyopaque = null,
    now_fn: ?*const fn (context: ?*anyopaque) i64 = null,

    pub fn now(self: Clock, io: std.Io) i64 {
        if (self.now_fn) |now_fn| return now_fn(self.context);
        return timeCompat.milliTimestamp(io);
    }
};

/// Debounces the source observable. The deadline is owned by a
/// `DeadlineTimer`: production attaches it to the window queue, tests call
/// `tick` with controlled time.
pub fn DebouncedObservable(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        io: std.Io,
        base: baseObservable.BaseObservable,
        source: Observable(T),
        delay_ms: u64,
        delay_context: ?*anyopaque,
        delay_fn: ?*const fn (context: ?*anyopaque, last: ?T, new_value: T) u64,
        clock: Clock,
        timer: deadlineTimer.DeadlineTimer = .{},
        last_value: T = undefined,
        has_value: bool = false,
        pending_value: ?T = null,
        autorun_observer: ?*autorunModule.AutorunObserver(void) = null,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            io: std.Io,
            source: Observable(T),
            delay_ms: u64,
            delay_context: ?*anyopaque,
            delay_fn: ?*const fn (context: ?*anyopaque, last: ?T, new_value: T) u64,
            clock: Clock,
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .base = baseObservable.BaseObservable.init(
                    allocator,
                    DebugNameData.init(null, "debounced", null),
                    location,
                    .{
                        .context = self,
                        .on_first_observer_added = onFirstObserverAdded,
                        .on_last_observer_removed = onLastObserverRemoved,
                    },
                ),
                .source = source,
                .delay_ms = delay_ms,
                .delay_context = delay_context,
                .delay_fn = delay_fn,
                .clock = clock,
            };
            self.base.self_handle = self.erased();
            logging.handleObservableCreated(self.erased(), location);
            return self;
        }

        pub fn observable(self: *Self) Observable(T) {
            return .{ .erased = self.erased() };
        }

        pub fn attachWindow(self: *Self, queue: *@import("../../windowDispatch.zig").Queue) void {
            self.timer.attachWindow(queue);
        }

        pub fn tick(self: *Self, now_ms: i64) bool {
            return self.timer.tick(now_ms);
        }

        pub fn hasPending(self: *const Self) bool {
            return self.timer.isScheduled();
        }

        fn onFirstObserverAdded(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.autorun_observer != null) return;
            const Runner = struct {
                fn run(run_self: *Self, reader: *autorunModule.AutorunReader) anyerror!void {
                    const value = reader.read(T, run_self.source);
                    if (!run_self.has_value) {
                        run_self.has_value = true;
                        run_self.last_value = value;
                        logging.handleObservableUpdated(run_self.erased());
                        return;
                    }
                    const delay = if (run_self.delay_fn) |delay_fn|
                        delay_fn(run_self.delay_context, run_self.last_value, value)
                    else
                        run_self.delay_ms;
                    run_self.timer.cancel();
                    run_self.pending_value = null;
                    if (delay == 0) {
                        run_self.deliver(value);
                        return;
                    }
                    run_self.pending_value = value;
                    run_self.timer.scheduleAt(
                        run_self.clock.now(run_self.io) + @as(i64, @intCast(delay)),
                        fireTimer,
                        run_self,
                    );
                }
            };
            self.autorun_observer = autorunModule.autorun(self.allocator, self, Runner.run, null) catch |err| {
                deps.onUnexpectedError(err, "debouncedObservable autorun");
                return;
            };
        }

        fn onLastObserverRemoved(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.autorun_observer) |observer| {
                observer.destroy();
                self.autorun_observer = null;
            }
            self.timer.cancel();
            self.pending_value = null;
            self.has_value = false;
        }

        fn fireTimer(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const value = self.pending_value orelse return;
            self.pending_value = null;
            self.deliver(value);
        }

        fn deliver(self: *Self, value: T) void {
            if (self.has_value and deps.strictEqualsValue(T, self.last_value, value)) return;
            self.has_value = true;
            self.last_value = value;
            logging.handleObservableUpdated(self.erased());
            const VisitCtx = struct {
                observable: ErasedObservable,
                tx: base.ITransaction,
                fn visit(ctx: @This(), observer: *const IObserver) void {
                    ctx.tx.updateObserver(observer, ctx.observable);
                    observer.handleChange(ctx.observable, null);
                }
            };
            if (observableFromEvent.global_transaction) |existing| {
                baseObservable.forEachObserver(
                    self.allocator,
                    &self.base.observers,
                    VisitCtx{ .observable = self.erased(), .tx = existing },
                    VisitCtx.visit,
                );
            } else {
                var tx = transactionModule.TransactionImpl.init(self.allocator, "debouncedObservable");
                defer tx.deinit();
                defer tx.finish();
                baseObservable.forEachObserver(
                    self.allocator,
                    &self.base.observers,
                    VisitCtx{ .observable = self.erased(), .tx = tx.interface() },
                    VisitCtx.visit,
                );
            }
        }

        pub fn get(self: *Self) T {
            if (self.has_value) return self.last_value;
            return self.source.get();
        }

        fn erased(self: *Self) base.ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            onLastObserverRemoved(self);
            self.base.deinit();
            self.allocator.destroy(self);
        }

        const vtable = base.ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = reportNoop,
            .add_observer = addObserverThunk,
            .remove_observer = removeObserverThunk,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugState,
            .destroy = destroyThunk,
        };

        fn cast(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn getInto(context: *anyopaque, out: *anyopaque) void {
            const self = cast(context);
            const target: *T = @ptrCast(@alignCast(out));
            target.* = self.get();
        }

        fn reportNoop(_: *anyopaque) void {}

        fn addObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.addObserver(observer);
        }

        fn removeObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.removeObserver(observer);
        }

        fn debugNameThunk(_: *anyopaque) []const u8 {
            return "debounced";
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .from_event;
        }

        fn debugState(_: *anyopaque) []const u8 {
            return "upToDate";
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

/// Throttles the source observable: the first change starts a deadline that is
/// not reset by later changes, preventing starvation.
pub fn ThrottledObservable(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        io: std.Io,
        base: baseObservable.BaseObservable,
        source: Observable(T),
        throttle_ms: u64,
        clock: Clock,
        timer: deadlineTimer.DeadlineTimer = .{},
        last_value: T = undefined,
        has_value: bool = false,
        autorun_observer: ?*autorunModule.AutorunObserver(void) = null,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            io: std.Io,
            source: Observable(T),
            throttle_ms: u64,
            clock: Clock,
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .base = baseObservable.BaseObservable.init(
                    allocator,
                    DebugNameData.init(null, "throttled", null),
                    location,
                    .{
                        .context = self,
                        .on_first_observer_added = onFirstObserverAdded,
                        .on_last_observer_removed = onLastObserverRemoved,
                    },
                ),
                .source = source,
                .throttle_ms = throttle_ms,
                .clock = clock,
            };
            self.base.self_handle = self.erased();
            logging.handleObservableCreated(self.erased(), location);
            return self;
        }

        pub fn observable(self: *Self) Observable(T) {
            return .{ .erased = self.erased() };
        }

        pub fn attachWindow(self: *Self, queue: *@import("../../windowDispatch.zig").Queue) void {
            self.timer.attachWindow(queue);
        }

        pub fn tick(self: *Self, now_ms: i64) bool {
            return self.timer.tick(now_ms);
        }

        pub fn hasPending(self: *const Self) bool {
            return self.timer.isScheduled();
        }

        fn onFirstObserverAdded(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.autorun_observer != null) return;
            const Runner = struct {
                fn run(run_self: *Self, reader: *autorunModule.AutorunReader) anyerror!void {
                    const value = reader.read(T, run_self.source);
                    if (!run_self.has_value) {
                        run_self.has_value = true;
                        run_self.last_value = value;
                        logging.handleObservableUpdated(run_self.erased());
                        return;
                    }
                    if (run_self.timer.isScheduled()) return;
                    run_self.timer.scheduleAt(
                        run_self.clock.now(run_self.io) + @as(i64, @intCast(run_self.throttle_ms)),
                        fireTimer,
                        run_self,
                    );
                }
            };
            self.autorun_observer = autorunModule.autorun(self.allocator, self, Runner.run, null) catch |err| {
                deps.onUnexpectedError(err, "throttledObservable autorun");
                return;
            };
        }

        fn onLastObserverRemoved(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            if (self.autorun_observer) |observer| {
                observer.destroy();
                self.autorun_observer = null;
            }
            self.timer.cancel();
            self.has_value = false;
        }

        fn fireTimer(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const value = self.source.get();
            if (self.has_value and deps.strictEqualsValue(T, self.last_value, value)) return;
            self.has_value = true;
            self.last_value = value;
            logging.handleObservableUpdated(self.erased());
            const VisitCtx = struct {
                observable: ErasedObservable,
                tx: base.ITransaction,
                fn visit(ctx: @This(), observer: *const IObserver) void {
                    ctx.tx.updateObserver(observer, ctx.observable);
                    observer.handleChange(ctx.observable, null);
                }
            };
            if (observableFromEvent.global_transaction) |existing| {
                baseObservable.forEachObserver(
                    self.allocator,
                    &self.base.observers,
                    VisitCtx{ .observable = self.erased(), .tx = existing },
                    VisitCtx.visit,
                );
            } else {
                var tx = transactionModule.TransactionImpl.init(self.allocator, "throttledObservable");
                defer tx.deinit();
                defer tx.finish();
                baseObservable.forEachObserver(
                    self.allocator,
                    &self.base.observers,
                    VisitCtx{ .observable = self.erased(), .tx = tx.interface() },
                    VisitCtx.visit,
                );
            }
        }

        pub fn get(self: *Self) T {
            if (self.has_value) return self.last_value;
            return self.source.get();
        }

        fn erased(self: *Self) base.ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            onLastObserverRemoved(self);
            self.base.deinit();
            self.allocator.destroy(self);
        }

        const vtable = base.ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = reportNoop,
            .add_observer = addObserverThunk,
            .remove_observer = removeObserverThunk,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugState,
            .destroy = destroyThunk,
        };

        fn cast(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn getInto(context: *anyopaque, out: *anyopaque) void {
            const self = cast(context);
            const target: *T = @ptrCast(@alignCast(out));
            target.* = self.get();
        }

        fn reportNoop(_: *anyopaque) void {}

        fn addObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.addObserver(observer);
        }

        fn removeObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.removeObserver(observer);
        }

        fn debugNameThunk(_: *anyopaque) []const u8 {
            return "throttled";
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .from_event;
        }

        fn debugState(_: *anyopaque) []const u8 {
            return "upToDate";
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

pub fn debouncedObservable(
    comptime T: type,
    allocator: Allocator,
    io: std.Io,
    source: Observable(T),
    delay_ms: u64,
    clock: Clock,
    location: ?DebugLocation,
) !*DebouncedObservable(T) {
    return DebouncedObservable(T).init(allocator, io, source, delay_ms, null, null, clock, location);
}

pub fn throttledObservable(
    comptime T: type,
    allocator: Allocator,
    io: std.Io,
    source: Observable(T),
    throttle_ms: u64,
    clock: Clock,
    location: ?DebugLocation,
) !*ThrottledObservable(T) {
    return ThrottledObservable(T).init(allocator, io, source, throttle_ms, clock, location);
}

/// Caches mapped array items by key so referentially equal inputs are not
/// mapped again. The cache and per-item disposable stores are released when the
/// last observer is removed or the derived is destroyed.
pub fn mapObservableArrayCached(
    comptime TIn: type,
    comptime TOut: type,
    comptime TKey: type,
    allocator: Allocator,
    owner: ?*const DebugOwner,
    items: Observable([]const TIn),
    map_context: anytype,
    comptime map_fn: fn (@TypeOf(map_context), TIn, *DisposableStore) anyerror!TOut,
    key_context: anytype,
    comptime key_fn: fn (@TypeOf(key_context), TIn) TKey,
    location: ?DebugLocation,
) !*derived.Derived([]TOut, void, void) {
    const State = struct {
        allocator: Allocator,
        items: Observable([]const TIn),
        map_context: @TypeOf(map_context),
        key_context: @TypeOf(key_context),
        cache: deps.KeyMap(TKey, Entry) = .{},
        derived_ptr: ?*derived.Derived([]TOut, void, void) = null,
        unobserved_result: ?[]TOut = null,
        destroyed: bool = false,

        const Entry = struct {
            out: TOut,
            store: DisposableStore,
        };

        fn deinit(run_state: *@This()) void {
            if (run_state.unobserved_result) |slice| {
                run_state.allocator.free(slice);
                run_state.unobserved_result = null;
            }
            var iterator = run_state.cache.valueIterator();
            while (iterator.next()) |entry| entry.store.deinit();
            run_state.cache.deinit(run_state.allocator);
        }
    };
    const state = try allocator.create(State);
    var state_owned = true;
    errdefer if (state_owned) allocator.destroy(state);
    state.* = .{
        .allocator = allocator,
        .items = items,
        .map_context = map_context,
        .key_context = key_context,
    };

    const Compute = struct {
        fn compute(run_state: *State, reader: *derived.DerivedReader(void)) ![]TOut {
            if (run_state.unobserved_result) |prev| {
                run_state.allocator.free(prev);
                run_state.unobserved_result = null;
            }
            const source_items = run_state.items.read(reader);
            var seen = deps.KeySet(TKey){};
            defer seen.deinit(run_state.allocator);
            var output = ArrayList(TOut).init(run_state.allocator);
            errdefer output.deinit();

            for (source_items) |item| {
                const key = key_fn(run_state.key_context, item);
                try seen.put(run_state.allocator, key, {});
                if (run_state.cache.get(key)) |entry| {
                    try output.append(entry.out);
                } else {
                    var store = DisposableStore.init(run_state.allocator);
                    const out = map_fn(run_state.map_context, item, &store) catch |err| {
                        store.deinit();
                        return err;
                    };
                    run_state.cache.put(run_state.allocator, key, .{ .out = out, .store = store }) catch |err| {
                        store.deinit();
                        return err;
                    };
                    output.append(out) catch |err| {
                        if (run_state.cache.fetchRemove(key)) |removed| {
                            var removed_store = removed.value.store;
                            removed_store.deinit();
                        }
                        return err;
                    };
                }
            }

            var keys_to_remove = ArrayList(TKey).init(run_state.allocator);
            defer keys_to_remove.deinit();
            var iterator = run_state.cache.iterator();
            while (iterator.next()) |entry| {
                if (!seen.contains(entry.key_ptr.*)) try keys_to_remove.append(entry.key_ptr.*);
            }
            for (keys_to_remove.items) |key| {
                if (run_state.cache.fetchRemove(key)) |removed| {
                    var store = removed.value.store;
                    store.deinit();
                }
            }

            const owned_slice = try output.toOwnedSlice();
            if (run_state.derived_ptr) |d| {
                if (!d.base.hasObservers()) {
                    run_state.unobserved_result = owned_slice;
                }
            }
            return owned_slice;
        }
    };
    const DisposeOutput = struct {
        fn dispose(_: ?*anyopaque, allocator_of_output: Allocator, output: []TOut) void {
            allocator_of_output.free(output);
        }
    };
    const LastObserverRemoved = struct {
        fn removed(run_state: *State) void {
            if (run_state.destroyed) return;
            var iterator = run_state.cache.valueIterator();
            while (iterator.next()) |entry| entry.store.deinit();
            run_state.cache.clearRetainingCapacity();
        }
    };
    const Destroy = struct {
        fn destroy(run_state: *State) void {
            run_state.destroyed = true;
            State.deinit(run_state);
            run_state.allocator.destroy(run_state);
        }
    };
    const result = try derived.derivedOpts(
        []TOut,
        allocator,
        .{
            .owner = owner,
            .dispose_value = DisposeOutput.dispose,
            .on_last_observer_removed = deps.callback(State, LastObserverRemoved.removed),
            .on_last_observer_context = state,
            .on_destroy = deps.callback(State, Destroy.destroy),
            .on_destroy_context = state,
        },
        state,
        Compute.compute,
        location,
    );
    state_owned = false;
    state.derived_ptr = result;
    return result;
}

/// Port of `wasEventTriggeredRecently`: true after the event fires and false
/// again once the timeout deadline elapses.
pub fn WasEventTriggeredRecently(comptime TArgs: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        io: std.Io,
        emitter: *event.Emitter(TArgs),
        timeout_ms: u64,
        clock: Clock,
        value: *observableValueModule.ObservableValue(bool, void),
        timer: deadlineTimer.DeadlineTimer = .{},
        subscription: ?event.SignalSubscription = null,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            io: std.Io,
            emitter: *event.Emitter(TArgs),
            timeout_ms: u64,
            clock: Clock,
        ) !*Self {
            const value = try observableValueModule.observableValue(bool, void, allocator, "triggeredRecently", false, null);
            errdefer value.destroy();
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .emitter = emitter,
                .timeout_ms = timeout_ms,
                .clock = clock,
                .value = value,
            };
            self.subscription = try emitter.listenDisposable(self, onEvent);
            return self;
        }

        fn onEvent(_: TArgs, self: *Self) anyerror!void {
            self.value.set(true, null, null);
            self.timer.scheduleAt(
                self.clock.now(self.io) + @as(i64, @intCast(self.timeout_ms)),
                onTimeout,
                self,
            );
        }

        fn onTimeout(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.value.set(false, null, null);
        }

        pub fn observable(self: *Self) Observable(bool) {
            return self.value.observable();
        }

        pub fn attachWindow(self: *Self, queue: *@import("../../windowDispatch.zig").Queue) void {
            self.timer.attachWindow(queue);
        }

        pub fn tick(self: *Self, now_ms: i64) bool {
            return self.timer.tick(now_ms);
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            if (self.subscription) |subscription| subscription.dispose();
            self.subscription = null;
            self.timer.cancel();
            self.value.destroy();
            self.allocator.destroy(self);
        }
    };
}

pub fn wasEventTriggeredRecently(
    comptime TArgs: type,
    allocator: Allocator,
    io: std.Io,
    emitter: *event.Emitter(TArgs),
    timeout_ms: u64,
    clock: Clock,
) !*WasEventTriggeredRecently(TArgs) {
    return WasEventTriggeredRecently(TArgs).init(allocator, io, emitter, timeout_ms, clock);
}

/// Port of upstream `derivedObservableWithWritableCache`.
pub fn WritableCachedDerived(comptime T: type) type {
    return struct {
        const Self = @This();

        const State = struct {
            allocator: Allocator,
            context: *anyopaque,
            signal: *observableSignalModule.ObservableSignal(void),
            compute_fn: *const fn (
                context: *anyopaque,
                reader: *derived.DerivedReader(void),
                last_value: ?T,
            ) anyerror!T,
            last_value: ?T = null,

            fn destroy(raw_state: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(raw_state));
                self.allocator.destroy(self);
            }
        };

        allocator: Allocator,
        state: *State,
        signal: *observableSignalModule.ObservableSignal(void),
        derived_observable: *derived.Derived(T, void, void),
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            owner: ?*const DebugOwner,
            context: anytype,
            comptime compute_fn: fn (@TypeOf(context), *derived.DerivedReader(void), ?T) anyerror!T,
            location: ?DebugLocation,
        ) !*Self {
            const state = try allocator.create(State);
            var state_owned = true;
            errdefer if (state_owned) allocator.destroy(state);
            const signal = try observableSignalModule.observableSignal(void, allocator, "derivedObservableWithWritableCache", location);
            errdefer signal.destroy();
            state.* = .{
                .allocator = allocator,
                .context = @ptrCast(@alignCast(context)),
                .signal = signal,
                .compute_fn = struct {
                    fn call(
                        raw_context: *anyopaque,
                        reader: *derived.DerivedReader(void),
                        last_value: ?T,
                    ) anyerror!T {
                        const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                        return compute_fn(typed, reader, last_value);
                    }
                }.call,
            };
            const Compute = struct {
                fn compute(run_state: *State, reader: *derived.DerivedReader(void)) !T {
                    _ = reader.read(void, run_state.signal.observable());
                    const value = try run_state.compute_fn(run_state.context, reader, run_state.last_value);
                    run_state.last_value = value;
                    return value;
                }
            };
            const derived_observable = try derived.derivedOpts(
                T,
                allocator,
                .{
                    .owner = owner,
                    .on_destroy = State.destroy,
                    .on_destroy_context = state,
                },
                state,
                Compute.compute,
                location,
            );
            state_owned = false;
            errdefer derived_observable.destroy();
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .state = state,
                .signal = signal,
                .derived_observable = derived_observable,
            };
            return self;
        }

        pub fn observable(self: *Self) Observable(T) {
            return self.derived_observable.observable();
        }

        pub fn clearCache(self: *Self, tx: ?base.ITransaction) void {
            self.state.last_value = null;
            self.signal.trigger(tx, null);
        }

        pub fn setCache(self: *Self, value: ?T, tx: ?base.ITransaction) void {
            self.state.last_value = value;
            self.signal.trigger(tx, null);
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.derived_observable.destroy();
            self.signal.destroy();
            self.allocator.destroy(self);
        }
    };
}

pub fn derivedObservableWithWritableCache(
    comptime T: type,
    allocator: Allocator,
    owner: ?*const DebugOwner,
    context: anytype,
    comptime compute_fn: fn (@TypeOf(context), *derived.DerivedReader(void), ?T) anyerror!T,
    location: ?DebugLocation,
) !*WritableCachedDerived(T) {
    return WritableCachedDerived(T).init(allocator, owner, context, compute_fn, location);
}

/// Returns whether `value` is an `Observable(T)` handle.
pub fn isObservable(comptime T: type, value: anytype) bool {
    return @TypeOf(value) == Observable(T);
}

/// Port of upstream `debouncedObservable2`: derived debouncer that holds off
/// even the initial value until the delay elapses (unless `delay == 0`) and
/// resets its cached value when unobserved.
pub fn DebouncedObservable2(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        io: std.Io,
        source: Observable(T),
        signal: *observableSignalModule.ObservableSignal(void),
        derived_observable: *derived.Derived(?T, void, void),
        delay_ms: u64,
        delay_context: ?*anyopaque,
        delay_fn: ?*const fn (context: ?*anyopaque, current_value: ?T, new_value: T) u64,
        clock: Clock,
        timer: deadlineTimer.DeadlineTimer = .{},
        current_value: ?T = null,
        pending_value: ?T = null,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            io: std.Io,
            source: Observable(T),
            delay_ms: u64,
            delay_context: ?*anyopaque,
            delay_fn: ?*const fn (context: ?*anyopaque, current_value: ?T, new_value: T) u64,
            clock: Clock,
            location: ?DebugLocation,
        ) !*Self {
            const signal = try observableSignalModule.observableSignal(void, allocator, "handleTimeout", location);
            errdefer signal.destroy();
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .source = source,
                .signal = signal,
                .derived_observable = undefined,
                .delay_ms = delay_ms,
                .delay_context = delay_context,
                .delay_fn = delay_fn,
                .clock = clock,
            };
            const Compute = struct {
                fn compute(run_self: *Self, reader: *derived.DerivedReader(void)) !?T {
                    const val = run_self.source.read(reader);
                    run_self.signal.observable().read(reader);
                    const changed = if (run_self.current_value) |cur| !deps.strictEqualsValue(T, cur, val) else true;
                    if (changed) {
                        const duration = if (run_self.delay_fn) |dfn|
                            dfn(run_self.delay_context, run_self.current_value, val)
                        else
                            run_self.delay_ms;
                        run_self.timer.cancel();
                        if (duration == 0) {
                            run_self.pending_value = null;
                            run_self.current_value = val;
                            return val;
                        }
                        run_self.pending_value = val;
                        run_self.timer.scheduleAt(
                            run_self.clock.now(run_self.io) + @as(i64, @intCast(duration)),
                            onTimeout,
                            run_self,
                        );
                    }
                    return run_self.current_value;
                }
            };
            const OnLastObserverRemoved = struct {
                fn removed(run_self: *Self) void {
                    run_self.timer.cancel();
                    run_self.pending_value = null;
                    run_self.current_value = null;
                }
            };
            self.derived_observable = try derived.derivedOpts(
                ?T,
                allocator,
                .{
                    .on_last_observer_removed = deps.callback(Self, OnLastObserverRemoved.removed),
                    .on_last_observer_context = self,
                },
                self,
                Compute.compute,
                location,
            );
            return self;
        }

        fn onTimeout(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            const val = self.pending_value orelse return;
            self.pending_value = null;
            self.current_value = val;
            self.signal.trigger(null, null);
        }

        pub fn observable(self: *Self) Observable(?T) {
            return self.derived_observable.observable();
        }

        pub fn attachWindow(self: *Self, queue: *@import("../../windowDispatch.zig").Queue) void {
            self.timer.attachWindow(queue);
        }

        pub fn tick(self: *Self, now_ms: i64) bool {
            return self.timer.tick(now_ms);
        }

        pub fn hasPending(self: *const Self) bool {
            return self.timer.isScheduled();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.timer.cancel();
            self.derived_observable.destroy();
            self.signal.destroy();
            self.allocator.destroy(self);
        }
    };
}

/// Upstream `debouncedObservable2`: derived debouncer that debounces even the
/// initial value until the timer fires.
pub fn debouncedObservable2(
    comptime T: type,
    allocator: Allocator,
    io: std.Io,
    source: Observable(T),
    delay_ms: u64,
    clock: Clock,
    location: ?DebugLocation,
) !*DebouncedObservable2(T) {
    return DebouncedObservable2(T).init(allocator, io, source, delay_ms, null, null, clock, location);
}
