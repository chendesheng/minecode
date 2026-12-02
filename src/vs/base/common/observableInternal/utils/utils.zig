// Port of `src/vs/base/common/observableInternal/utils/utils.ts`.
//
// Adaptations:
//  * JavaScript observables are garbage collected; `keepObserved` and
//    `recomputeInitiallyAndOnChange` return an explicit handle whose
//    `destroy` releases the observer.
//  * Timer-based helpers (`debouncedObservable`, `throttledObservable`,
//    `wasEventTriggeredRecently`) take a `TimerScheduler` supplied by the
//    owning event loop instead of JavaScript `setTimeout`.
//  * Promise helpers are host adapters; see `utils/promise.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const baseObservable = @import("../observables/baseObservable.zig");
const derived = @import("../observables/derived.zig");
const observableValueModule = @import("../observables/observableValue.zig");
const observableSignal = @import("../observables/observableSignal.zig");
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
    return derived.derivedOpts(
        void,
        allocator,
        .{
            .owner = owner,
            .equality = deps.alwaysFalse(void),
            .on_destroy = Destroy.destroy,
            .on_destroy_context = context,
        },
        context,
        Compute.compute,
        location,
    );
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
            .on_destroy = Destroy.destroy,
            .on_destroy_context = state,
        },
        state,
        Compute.compute,
        null,
    );
}

pub const TimerScheduler = struct {
    context: *anyopaque,
    set_timeout: *const fn (
        context: *anyopaque,
        delay_ms: u64,
        callback: *const fn (callback_context: *anyopaque) void,
        callback_context: *anyopaque,
    ) u64,
    clear_timeout: *const fn (context: *anyopaque, id: u64) void,

    pub fn setTimeout(
        self: @This(),
        delay_ms: u64,
        callback: *const fn (callback_context: *anyopaque) void,
        callback_context: *anyopaque,
    ) u64 {
        return self.set_timeout(self.context, delay_ms, callback, callback_context);
    }

    pub fn clearTimeout(self: @This(), id: u64) void {
        self.clear_timeout(self.context, id);
    }
};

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
                    handle(self.handle_value_context.?, value);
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
                        return;
                    }
                    const delay = if (run_self.delay_fn) |delay_fn|
                        delay_fn(run_self.delay_context, run_self.last_value, value)
                    else
                        run_self.delay_ms;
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
            self.has_value = true;
            self.last_value = value;
            var tx = transactionModule.TransactionImpl.init(self.allocator, "debouncedObservable");
            defer tx.deinit();
            defer tx.finish();
            var index: usize = 0;
            while (index < self.base.observers.items.len) {
                const observer = self.base.observers.items[index];
                tx.updateObserver(observer, self.erased());
                observer.handleChange(self.erased(), null);
                if (index < self.base.observers.items.len and self.base.observers.items[index].sameAs(observer)) {
                    index += 1;
                }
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
            self.has_value = true;
            self.last_value = value;
            var tx = transactionModule.TransactionImpl.init(self.allocator, "throttledObservable");
            defer tx.deinit();
            defer tx.finish();
            var index: usize = 0;
            while (index < self.base.observers.items.len) {
                const observer = self.base.observers.items[index];
                tx.updateObserver(observer, self.erased());
                observer.handleChange(self.erased(), null);
                if (index < self.base.observers.items.len and self.base.observers.items[index].sameAs(observer)) {
                    index += 1;
                }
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
