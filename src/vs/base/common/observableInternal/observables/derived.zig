// Port of `src/vs/base/common/observableInternal/observables/derived.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const Observable = base.Observable;
const derivedImpl = @import("derivedImpl.zig");
const changeTracker = @import("../changeTracker.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const deps = @import("../commonFacade/deps.zig");

pub const Derived = derivedImpl.Derived;
pub const DerivedReader = derivedImpl.DerivedReader;
pub const DerivedOptions = derivedImpl.DerivedOptions;
pub const DerivedState = derivedImpl.DerivedState;

/// Creates an observable derived from other observables. The value is only
/// recomputed when needed.
pub fn derived(
    comptime T: type,
    allocator: Allocator,
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(void),
    ) anyerror!T,
    location: ?DebugLocation,
) !*Derived(T, void, void) {
    const Adapter = struct {
        fn compute(
            run_context: @TypeOf(context),
            reader: *DerivedReader(void),
            summary: *void,
        ) anyerror!T {
            _ = summary;
            return compute_fn(run_context, reader);
        }
    };
    return Derived(T, void, void).init(
        allocator,
        .{},
        context,
        Adapter.compute,
        null,
        location,
    );
}

/// Port of upstream `derivedOpts`.
pub fn derivedOpts(
    comptime T: type,
    allocator: Allocator,
    options: DerivedOptions(T),
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(void),
    ) anyerror!T,
    location: ?DebugLocation,
) !*Derived(T, void, void) {
    const Adapter = struct {
        fn compute(
            run_context: @TypeOf(context),
            reader: *DerivedReader(void),
            summary: *void,
        ) anyerror!T {
            _ = summary;
            return compute_fn(run_context, reader);
        }
    };
    return Derived(T, void, void).init(
        allocator,
        options,
        context,
        Adapter.compute,
        null,
        location,
    );
}

/// Port of upstream `derivedHandleChanges`.
pub fn derivedHandleChanges(
    comptime T: type,
    comptime TChangeSummary: type,
    comptime TChange: type,
    allocator: Allocator,
    options: DerivedOptions(T),
    tracker: changeTracker.IChangeTracker(TChangeSummary),
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(TChange),
        *TChangeSummary,
    ) anyerror!T,
    location: ?DebugLocation,
) !*Derived(T, TChangeSummary, TChange) {
    return Derived(T, TChangeSummary, TChange).init(
        allocator,
        options,
        context,
        compute_fn,
        tracker,
        location,
    );
}

/// Port of upstream `derivedWithStore` (deprecated upstream; the reader store
/// is the preferred form).
pub fn derivedWithStore(
    comptime T: type,
    allocator: Allocator,
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(void),
        *base.DisposableStore,
    ) anyerror!T,
    location: ?DebugLocation,
) !*Derived(T, void, void) {
    const Adapter = struct {
        fn compute(
            run_context: @TypeOf(context),
            reader: *DerivedReader(void),
            summary: *void,
        ) anyerror!T {
            _ = summary;
            return compute_fn(run_context, reader, reader.store());
        }
    };
    return Derived(T, void, void).init(
        allocator,
        .{},
        context,
        Adapter.compute,
        null,
        location,
    );
}

/// Creates a derived whose value is disposed when it is replaced or cleared.
pub fn derivedDisposable(
    comptime T: type,
    allocator: Allocator,
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(void),
    ) anyerror!T,
    dispose_fn: *const fn (context: ?*anyopaque, allocator: Allocator, value: T) void,
    location: ?DebugLocation,
) !*Derived(T, void, void) {
    const State = struct {
        allocator: Allocator,
        context: @TypeOf(context),
        compute_fn: *const fn (@TypeOf(context), *DerivedReader(void)) anyerror!T,
        dispose_fn: *const fn (context: ?*anyopaque, allocator: Allocator, value: T) void,
        pending: ?T = null,
    };
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    state.* = .{
        .allocator = allocator,
        .context = context,
        .compute_fn = compute_fn,
        .dispose_fn = dispose_fn,
    };
    const Compute = struct {
        fn compute(run_state: *State, reader: *DerivedReader(void)) !T {
            if (run_state.pending) |old_value| {
                run_state.pending = null;
                run_state.dispose_fn(null, run_state.allocator, old_value);
            }
            const value = try run_state.compute_fn(run_state.context, reader);
            run_state.pending = value;
            return value;
        }
    };
    const DisposePending = struct {
        fn dispose(run_state: *State) void {
            if (run_state.pending) |value| {
                run_state.dispose_fn(null, run_state.allocator, value);
                run_state.pending = null;
            }
        }
    };
    const Destroy = struct {
        fn destroy(run_state: *State) void {
            DisposePending.dispose(run_state);
            run_state.allocator.destroy(run_state);
        }
    };
    const Callbacks = struct {
        fn onLastObserverRemoved(run_state: *State) void {
            DisposePending.dispose(run_state);
        }

        fn onDestroy(run_state: *State) void {
            Destroy.destroy(run_state);
        }
    };
    return derivedOpts(
        T,
        allocator,
        .{
            .on_last_observer_removed = deps.callback(State, Callbacks.onLastObserverRemoved),
            .on_last_observer_context = state,
            .on_destroy = deps.callback(State, Callbacks.onDestroy),
            .on_destroy_context = state,
        },
        state,
        Compute.compute,
        location,
    );
}

test "derived module compiles" {
    try std.testing.expect(true);
}

/// A derived value with a typed `set` entry point. The concrete setter is
/// supplied by the caller and owns any extra state it needs.
pub fn DerivedWithSetter(comptime T: type, comptime TChangeSummary: type, comptime TChange: type) type {
    return struct {
        const Self = @This();
        const DerivedImpl = Derived(T, TChangeSummary, TChange);

        allocator: Allocator,
        derived: *DerivedImpl,
        set_context: *anyopaque,
        set_fn: *const fn (
            context: *anyopaque,
            value: T,
            transaction: ?base.ITransaction,
            change: ?TChange,
        ) anyerror!void,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            options: DerivedOptions(T),
            context: anytype,
            comptime compute_fn: fn (
                @TypeOf(context),
                *DerivedReader(TChange),
                *TChangeSummary,
            ) anyerror!T,
            tracker: ?changeTracker.IChangeTracker(TChangeSummary),
            set_context: anytype,
            comptime set_fn: fn (@TypeOf(set_context), T, ?base.ITransaction, ?TChange) anyerror!void,
            location: ?DebugLocation,
        ) !*Self {
            const Adapter = struct {
                fn compute(
                    run_context: @TypeOf(context),
                    reader: *DerivedReader(TChange),
                    summary: *TChangeSummary,
                ) anyerror!T {
                    return compute_fn(run_context, reader, summary);
                }
            };
            const derived_impl = try DerivedImpl.init(
                allocator,
                options,
                context,
                Adapter.compute,
                tracker,
                location,
            );
            errdefer derived_impl.destroy();
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .derived = derived_impl,
                .set_context = @ptrCast(@alignCast(set_context)),
                .set_fn = struct {
                    fn call(
                        raw_context: *anyopaque,
                        value: T,
                        transaction: ?base.ITransaction,
                        change: ?TChange,
                    ) anyerror!void {
                        const typed: @TypeOf(set_context) = @ptrCast(@alignCast(raw_context));
                        return set_fn(typed, value, transaction, change);
                    }
                }.call,
            };
            return self;
        }

        pub fn observable(self: *Self) Observable(T) {
            return self.derived.observable();
        }

        pub fn get(self: *Self) T {
            return self.derived.get();
        }

        pub fn set(self: *Self, value: T, tx: ?base.ITransaction, change: ?TChange) !void {
            return self.set_fn(self.set_context, value, tx, change);
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.derived.destroy();
            self.allocator.destroy(self);
        }
    };
}

/// Convenience constructor matching upstream `derivedWithSetter`.
pub fn derivedWithSetter(
    comptime T: type,
    comptime TChangeSummary: type,
    comptime TChange: type,
    allocator: Allocator,
    options: DerivedOptions(T),
    compute_context: anytype,
    comptime compute_fn: fn (
        @TypeOf(compute_context),
        *DerivedReader(TChange),
        *TChangeSummary,
    ) anyerror!T,
    set_context: anytype,
    comptime set_fn: fn (@TypeOf(set_context), T, ?base.ITransaction, ?TChange) anyerror!void,
    location: ?DebugLocation,
) !*DerivedWithSetter(T, TChangeSummary, TChange) {
    if (TChangeSummary != void) {
        @compileError("derivedWithSetter does not accept a change tracker; pass void for TChangeSummary or use DerivedWithSetter.init");
    }
    return DerivedWithSetter(T, TChangeSummary, TChange).init(
        allocator,
        options,
        compute_context,
        compute_fn,
        null,
        set_context,
        set_fn,
        location,
    );
}
