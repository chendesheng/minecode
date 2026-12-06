// Port of `src/vs/base/common/observableInternal/experimental/reducer.ts`.
//
// The reducer is a derived value with a `set` entry point. The initial value,
// update callback and final disposer use one explicit Zig context; the derived
// owns the reducer state and releases it on destruction.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const derivedModule = @import("../observables/derived.zig");
const changeTracker = @import("../changeTracker.zig");
const deps = @import("../commonFacade/deps.zig");
const transactionModule = @import("../transaction.zig");
const DebugOwner = @import("../debugName.zig").DebugOwner;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

const Observable = base.Observable;
const ITransaction = base.ITransaction;
const Derived = derivedModule.Derived;
const DerivedReader = derivedModule.DerivedReader;

pub fn ReducerOptions(comptime T: type) type {
    return struct {
        owner: ?*const DebugOwner = null,
        debug_name: ?[]const u8 = null,
        initial_value: ?T = null,
        has_initial_value: bool = false,
        equality: deps.EqualityComparer(T) = deps.strictEquals(T),
    };
}

pub fn ObservableReducer(comptime T: type, comptime TChangeSummary: type, comptime TChange: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        derived_observable: *Derived(T, TChangeSummary, TChange),
        state: *State,
        destroyed: bool = false,

        const State = struct {
            allocator: Allocator,
            context: *anyopaque,
            update_fn: *const fn (
                context: *anyopaque,
                reader: *DerivedReader(TChange),
                previous_value: T,
                change_summary: *TChangeSummary,
            ) anyerror!T,
            initial_value: ?T,
            has_initial_value: bool,
            initial_fn: ?*const fn (context: *anyopaque) T,
            dispose_final: ?*const fn (context: *anyopaque, value: T) void,
            has_value: bool = false,
            previous_value: T = undefined,
        };

        pub fn init(
            allocator: Allocator,
            context: anytype,
            options: ReducerOptions(T),
            comptime initial_fn: ?*const fn (@TypeOf(context)) T,
            comptime update_fn: *const fn (
                @TypeOf(context),
                *DerivedReader(TChange),
                T,
                *TChangeSummary,
            ) anyerror!T,
            comptime dispose_fn: ?*const fn (@TypeOf(context), T) void,
            tracker: ?changeTracker.IChangeTracker(TChangeSummary),
            location: ?DebugLocation,
        ) !*Self {
            const StateType = State;
            const state = try allocator.create(StateType);
            var state_owned = true;
            errdefer if (state_owned) allocator.destroy(state);
            const UpdateThunk = struct {
                fn call(
                    raw_context: *anyopaque,
                    reader: *DerivedReader(TChange),
                    previous_value: T,
                    change_summary: *TChangeSummary,
                ) anyerror!T {
                    if (@TypeOf(context) == void) {
                        return update_fn({}, reader, previous_value, change_summary);
                    }
                    const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                    return update_fn(typed, reader, previous_value, change_summary);
                }
            };
            const InitialThunk = if (initial_fn == null) null else struct {
                fn call(raw_context: *anyopaque) T {
                    if (@TypeOf(context) == void) {
                        return initial_fn.?({});
                    }
                    const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                    return initial_fn.?(typed);
                }
            };
            const DisposeThunk = if (dispose_fn == null) null else struct {
                fn call(raw_context: *anyopaque, value: T) void {
                    if (@TypeOf(context) == void) {
                        dispose_fn.?({}, value);
                        return;
                    }
                    const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                    dispose_fn.?(typed, value);
                }
            };
            state.* = .{
                .allocator = allocator,
                .context = if (@TypeOf(context) == void) @ptrFromInt(@alignOf(usize)) else @ptrCast(@alignCast(context)),
                .update_fn = UpdateThunk.call,
                .initial_value = options.initial_value,
                .has_initial_value = options.has_initial_value,
                .initial_fn = if (initial_fn == null) null else InitialThunk.call,
                .dispose_final = if (dispose_fn == null) null else DisposeThunk.call,
            };

            const Compute = struct {
                fn compute(run_state: *State, reader: *DerivedReader(TChange), change_summary: *TChangeSummary) !T {
                    if (!run_state.has_value) {
                        run_state.previous_value = if (run_state.initial_fn) |initial_fn_ptr|
                            initial_fn_ptr(run_state.context)
                        else if (run_state.initial_value) |val|
                            val
                        else if (run_state.has_initial_value and @typeInfo(T) == .optional)
                            @as(T, null)
                        else
                            @panic("ObservableReducer requires initial_value or initial_fn");
                        run_state.has_value = true;
                    }
                    const value = try run_state.update_fn(
                        run_state.context,
                        reader,
                        run_state.previous_value,
                        change_summary,
                    );
                    run_state.previous_value = value;
                    return value;
                }
            };
            const LastObserverRemoved = struct {
                fn removed(run_state: *State) void {
                    if (!run_state.has_value) return;
                    if (run_state.dispose_final) |dispose| dispose(run_state.context, run_state.previous_value);
                    run_state.has_value = false;
                    run_state.previous_value = undefined;
                }
            };
            const Destroy = struct {
                fn destroy(run_state: *State) void {
                    LastObserverRemoved.removed(run_state);
                    run_state.allocator.destroy(run_state);
                }
            };

            const derived_observable = try Derived(T, TChangeSummary, TChange).init(
                allocator,
                .{
                    .owner = options.owner,
                    .debug_name = options.debug_name,
                    .equality = options.equality,
                    .on_last_observer_removed = deps.callback(State, LastObserverRemoved.removed),
                    .on_last_observer_context = state,
                    .on_destroy = deps.callback(State, Destroy.destroy),
                    .on_destroy_context = state,
                },
                state,
                Compute.compute,
                tracker,
                location,
            );
            state_owned = false;
            errdefer derived_observable.destroy();

            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .derived_observable = derived_observable,
                .state = state,
            };
            return self;
        }

        pub fn observable(self: *Self) Observable(T) {
            return self.derived_observable.observable();
        }

        pub fn settable(self: *Self) base.ISettable(T, TChange) {
            return .{
                .context = self,
                .set_fn = struct {
                    fn call(raw: *anyopaque, value: T, tx: ?ITransaction, change: ?TChange) void {
                        const typed: *Self = @ptrCast(@alignCast(raw));
                        typed.set(value, tx, change) catch |err| {
                            deps.onBugIndicatingError(err, "ObservableReducer.set");
                        };
                    }
                }.call,
            };
        }

        pub fn set(self: *Self, value: T, tx: ?ITransaction, change: ?TChange) !void {
            if (!self.state.has_value) return error.BugIndicatingError;
            if (tx) |existing| {
                self.state.previous_value = value;
                self.derived_observable.setValue(value, existing, change);
                return;
            }
            const Tx = struct {
                self: *Self,
                value: T,
                change: ?TChange,
                fn run(ctx: *@This(), transaction: ITransaction) anyerror!void {
                    ctx.self.state.previous_value = ctx.value;
                    ctx.self.derived_observable.setValue(ctx.value, transaction, ctx.change);
                }
            };
            var tx_ctx = Tx{ .self = self, .value = value, .change = change };
            try transactionModule.transaction(self.allocator, &tx_ctx, "observableReducer.set", Tx.run);
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.derived_observable.destroy();
            self.allocator.destroy(self);
        }
    };
}

/// Port of upstream `observableReducer`.
pub fn observableReducer(
    comptime T: type,
    comptime TChangeSummary: type,
    comptime TChange: type,
    allocator: Allocator,
    context: anytype,
    options: ReducerOptions(T),
    comptime initial_fn: ?*const fn (@TypeOf(context)) T,
    comptime update_fn: *const fn (
        @TypeOf(context),
        *DerivedReader(TChange),
        T,
        *TChangeSummary,
    ) anyerror!T,
    comptime dispose_fn: ?*const fn (@TypeOf(context), T) void,
    tracker: ?changeTracker.IChangeTracker(TChangeSummary),
    location: ?DebugLocation,
) !*ObservableReducer(T, TChangeSummary, TChange) {
    return ObservableReducer(T, TChangeSummary, TChange).init(
        allocator,
        context,
        options,
        initial_fn,
        update_fn,
        dispose_fn,
        tracker,
        location,
    );
}

/// Port of upstream `observableReducerSettable`.
pub const observableReducerSettable = observableReducer;
