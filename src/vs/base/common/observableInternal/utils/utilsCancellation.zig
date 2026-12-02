// Port of `src/vs/base/common/observableInternal/utils/utilsCancellation.ts`.
//
// Native adaptation: `waitForState` settles a shared `Promise(T)` instead of a
// JavaScript Promise. Callbacks are delivered through the owner
// `windowDispatch.Queue`, so even an immediately matching predicate settles
// asynchronously on the owning event loop. Success, error predicates and
// cancellation detach both the autorun and the cancellation subscription.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const autorun = @import("../reactions/autorun.zig");
const derived = @import("../observables/derived.zig");
const deps = @import("../commonFacade/deps.zig");
const cancellation = @import("../../cancellation.zig");
const promise = @import("../../promise.zig");
const dispatch = @import("../../windowDispatch.zig");

const Observable = base.Observable;
const IReader = base.IReader;
const AutorunObserver = autorun.AutorunObserver;
const AutorunReader = autorun.AutorunReader;
const CancellationToken = cancellation.CancellationToken;
const CancellationTokenSource = cancellation.CancellationTokenSource;
const IDisposable = deps.IDisposable;

pub const WaitForStateError = error{WaitForStateError};

/// One-shot reaction that settles a shared promise when the observable matches
/// the predicate, the error predicate matches, or the token is cancelled.
pub fn WaitForState(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        io: std.Io,
        promise: *promise.Promise(T),
        observable: Observable(T),
        predicate_ctx: *anyopaque,
        predicate_fn: *const fn (context: *anyopaque, state: T) bool,
        is_error_ctx: ?*anyopaque = null,
        is_error_fn: ?*const fn (context: *anyopaque, state: T) bool = null,
        autorun_observer: ?*AutorunObserver(void) = null,
        cancellation_subscription: IDisposable = .none,
        settled: bool = false,
        rejected: bool = false,
        failed_value: T = undefined,
        has_failed_value: bool = false,
        resolve_during_init: bool = false,
        disposed: bool = false,
        destroyed: bool = false,

        fn init(
            allocator: Allocator,
            io: std.Io,
            observable: Observable(T),
            predicate_ctx: anytype,
            comptime predicate_fn: fn (@TypeOf(predicate_ctx), T) bool,
            has_error: bool,
            is_error_ctx: anytype,
            is_error_fn: anytype,
            token: ?CancellationToken,
        ) !*Self {
            const promise_instance = try promise.Promise(T).init(allocator, io, .{});
            errdefer promise_instance.deinit();

            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .io = io,
                .promise = promise_instance,
                .observable = observable,
                .predicate_ctx = if (@TypeOf(predicate_ctx) == void) @ptrFromInt(@alignOf(usize)) else @ptrCast(@alignCast(predicate_ctx)),
                .predicate_fn = if (@TypeOf(predicate_ctx) == void) struct {
                    fn call(_: *anyopaque, state: T) bool {
                        return predicate_fn({}, state);
                    }
                }.call else struct {
                    fn call(context: *anyopaque, state: T) bool {
                        const typed: @TypeOf(predicate_ctx) = @ptrCast(@alignCast(context));
                        return predicate_fn(typed, state);
                    }
                }.call,
                .is_error_ctx = if (@TypeOf(is_error_ctx) == void) @ptrFromInt(@alignOf(usize)) else @ptrCast(@alignCast(is_error_ctx)),
                .is_error_fn = if (!has_error) null else if (@TypeOf(is_error_ctx) == void) struct {
                    fn call(_: *anyopaque, state: T) bool {
                        return is_error_fn({}, state);
                    }
                }.call else struct {
                    fn call(context: *anyopaque, state: T) bool {
                        const typed: @TypeOf(is_error_ctx) = @ptrCast(@alignCast(context));
                        return is_error_fn(typed, state);
                    }
                }.call,
            };

            if (token) |cancellation_token| {
                if (cancellation_token.isCancellationRequested()) {
                    self.settled = true;
                    self.rejected = true;
                    _ = promise_instance.reject(error.CancellationError);
                    return self;
                }
            }

            const Runner = struct {
                fn run(run_self: *Self, reader: *AutorunReader) anyerror!void {
                    if (run_self.settled) return;
                    const state = reader.read(T, run_self.observable);
                    if (run_self.is_error_fn) |is_error| {
                        if (is_error(run_self.is_error_ctx.?, state)) {
                            run_self.fail(state);
                            return;
                        }
                    }
                    if (!run_self.predicate_fn(run_self.predicate_ctx, state)) return;
                    run_self.succeed(state);
                }
            };
            self.autorun_observer = try autorun.autorun(allocator, self, Runner.run, null);
            if (self.settled) {
                self.resolve_during_init = true;
                self.autorun_observer.?.dispose();
            }

            if (!self.settled) {
                if (token) |cancellation_token| {
                    const Listener = struct {
                        fn onCancel(run_self: *Self) void {
                            run_self.cancel();
                        }
                    };
                    self.cancellation_subscription = cancellation_token.onCancellationRequested(
                        cancellation.CancellationListener.from(Self, self, Listener.onCancel),
                    ) catch |err| blk: {
                        deps.onUnexpectedError(err, "waitForState cancellation subscription");
                        break :blk IDisposable.none;
                    };
                    if (self.settled) {
                        self.cancellation_subscription.dispose();
                        self.cancellation_subscription = .none;
                    }
                }
            }

            return self;
        }

        fn succeed(self: *Self, state: T) void {
            if (self.settled) return;
            self.settled = true;
            self.rejected = false;
            _ = self.promise.resolve(state);
            self.detach();
        }

        fn fail(self: *Self, state: T) void {
            if (self.settled) return;
            self.settled = true;
            self.rejected = true;
            self.failed_value = state;
            self.has_failed_value = true;
            _ = self.promise.reject(WaitForStateError.WaitForStateError);
            self.detach();
        }

        fn cancel(self: *Self) void {
            if (self.settled) return;
            self.settled = true;
            self.rejected = true;
            _ = self.promise.reject(error.CancellationError);
            self.detach();
        }

        fn detach(self: *Self) void {
            if (self.autorun_observer) |observer| observer.dispose();
            if (!self.cancellation_subscription.isNone()) {
                self.cancellation_subscription.dispose();
                self.cancellation_subscription = .none;
            }
        }

        pub fn getPromise(self: *Self) *promise.Promise(T) {
            return self.promise;
        }

        pub fn isSettled(self: *const Self) bool {
            return self.settled;
        }

        pub fn isRejected(self: *const Self) bool {
            return self.rejected;
        }

        /// The state that matched the error predicate or the cancellation
        /// error reason. Only valid when `isRejected`.
        pub fn failedState(self: *const Self) ?T {
            return if (self.has_failed_value) self.failed_value else null;
        }

        pub fn dispose(self: *Self) void {
            if (self.disposed) return;
            self.disposed = true;
            self.detach();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.dispose();
            if (self.autorun_observer) |observer| {
                observer.destroy();
                self.autorun_observer = null;
            }
            self.promise.deinit();
            self.allocator.destroy(self);
        }
    };
}

pub fn waitForState(
    comptime T: type,
    allocator: Allocator,
    io: std.Io,
    observable: Observable(T),
    predicate_ctx: anytype,
    comptime predicate_fn: fn (@TypeOf(predicate_ctx), T) bool,
) !*WaitForState(T) {
    return WaitForState(T).init(allocator, io, observable, predicate_ctx, predicate_fn, false, {}, noError, null);
}

pub fn waitForStateWithError(
    comptime T: type,
    allocator: Allocator,
    io: std.Io,
    observable: Observable(T),
    predicate_ctx: anytype,
    comptime predicate_fn: fn (@TypeOf(predicate_ctx), T) bool,
    is_error_ctx: anytype,
    comptime is_error_fn: fn (@TypeOf(is_error_ctx), T) bool,
) !*WaitForState(T) {
    return WaitForState(T).init(allocator, io, observable, predicate_ctx, predicate_fn, true, is_error_ctx, is_error_fn, null);
}

pub fn waitForStateCancelable(
    comptime T: type,
    allocator: Allocator,
    io: std.Io,
    observable: Observable(T),
    predicate_ctx: anytype,
    comptime predicate_fn: fn (@TypeOf(predicate_ctx), T) bool,
    is_error_ctx: anytype,
    comptime is_error_fn: fn (@TypeOf(is_error_ctx), T) bool,
    token: CancellationToken,
) !*WaitForState(T) {
    return WaitForState(T).init(allocator, io, observable, predicate_ctx, predicate_fn, true, is_error_ctx, is_error_fn, token);
}

fn noError(_: void, _: anytype) bool {
    return false;
}

/// Port of `derivedWithCancellationToken`. A superseded computation's token is
/// cancelled; the source is disposed when the derived loses its last observer
/// or is destroyed.
pub fn derivedWithCancellationToken(
    comptime T: type,
    allocator: Allocator,
    context: anytype,
    comptime compute_fn: fn (@TypeOf(context), *IReader, *CancellationToken) anyerror!T,
    location: ?@import("../debugLocation.zig").DebugLocation,
) !*derived.Derived(T, void, void) {
    const State = struct {
        allocator: Allocator,
        context: @TypeOf(context),
        compute_fn: *const fn (@TypeOf(context), *IReader, *CancellationToken) anyerror!T,
        source: ?*CancellationTokenSource = null,
    };
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    state.* = .{ .allocator = allocator, .context = context, .compute_fn = compute_fn };

    const Compute = struct {
        fn compute(run_state: *State, reader: *derived.DerivedReader(void)) !T {
            if (run_state.source) |source| {
                source.dispose(true);
                run_state.source = null;
            }
            const source = try run_state.allocator.create(CancellationTokenSource);
            errdefer run_state.allocator.destroy(source);
            source.* = try CancellationTokenSource.init(run_state.allocator);
            const token = try source.token();
            run_state.source = source;
            return run_state.compute_fn(run_state.context, &reader.reader, &token);
        }
    };
    const LastObserverRemoved = struct {
        fn disposeSource(run_state: *State) void {
            if (run_state.source) |source| {
                source.dispose(false);
                run_state.allocator.destroy(source);
                run_state.source = null;
            }
        }
    };
    const Destroy = struct {
        fn destroy(run_state: *State) void {
            LastObserverRemoved.disposeSource(run_state);
            run_state.allocator.destroy(run_state);
        }
    };

    var owned = true;
    defer if (owned) allocator.destroy(state);
    const result = try derived.derivedOpts(
        T,
        allocator,
        .{
            .on_last_observer_removed = deps.callback(State, LastObserverRemoved.disposeSource),
            .on_last_observer_context = state,
            .on_destroy = deps.callback(State, Destroy.destroy),
            .on_destroy_context = state,
        },
        state,
        Compute.compute,
        location,
    );
    owned = false;
    return result;
}
