// Port of `src/vs/base/common/observableInternal/experimental/utils.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const baseObservable = @import("../observables/baseObservable.zig");
const derivedModule = @import("../observables/derived.zig");
const observableFromEvent = @import("../observables/observableFromEvent.zig");
const autorunModule = @import("../reactions/autorun.zig");
const deps = @import("../commonFacade/deps.zig");
const logging = @import("../logging/logging.zig");
const transactionModule = @import("../transaction.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugOwner = @import("../debugName.zig").DebugOwner;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const BaseObservable = baseObservable.BaseObservable;
const Derived = derivedModule.Derived;

/// Port of upstream `derivedConstOnceDefined`: once the compute function
/// returns a non-null value it is cached and dependencies are no longer read.
pub fn derivedConstOnceDefined(
    comptime T: type,
    allocator: Allocator,
    owner: ?*const DebugOwner,
    context: anytype,
    comptime compute_fn: fn (@TypeOf(context), *derivedModule.DerivedReader(void)) anyerror!?T,
) !*Derived(?T, void, void) {
    const State = struct {
        allocator: Allocator,
        context: @TypeOf(context),
        last_value: ?T = null,
    };
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    state.* = .{ .allocator = allocator, .context = context };
    const Compute = struct {
        fn compute(run_state: *State, reader: *derivedModule.DerivedReader(void)) !?T {
            if (run_state.last_value) |value| return value;
            const value = try compute_fn(run_state.context, reader);
            run_state.last_value = value;
            return value;
        }
    };
    const Destroy = struct {
        fn destroy(run_state: *State) void {
            run_state.allocator.destroy(run_state);
        }
    };
    return derivedModule.derivedOpts(
        ?T,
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

/// Port of upstream `latestChangedValue`: holds the value of the observable
/// that changed last. Subscribes lazily when observed; when unobserved,
/// reads the last observable directly. When multiple observables change in one
/// transaction, the last one wins.
pub fn LatestChangedValue(comptime T: type) type {
    return struct {
        const Self = @This();
        const Context = struct {
            owner: *Self,
            observable: Observable(T),
        };

        allocator: Allocator,
        base: BaseObservable,
        observables: []Observable(T),
        has_last_changed_value: bool = false,
        last_changed_value: T = undefined,
        has_value: bool = false,
        cached_value: T = undefined,
        initializing: bool = false,
        contexts: ?[]Context = null,
        watchers: ?[]*autorunModule.AutorunObserver(void) = null,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            observables: []const Observable(T),
        ) !*Self {
            if (observables.len == 0) return error.BugIndicatingError;
            const duped = try allocator.dupe(Observable(T), observables);
            errdefer allocator.free(duped);
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .base = BaseObservable.init(
                    allocator,
                    DebugNameData.init(null, "latestChangedValue", null),
                    null,
                    .{
                        .context = self,
                        .on_first_observer_added = onFirstObserverAddedHook,
                        .on_last_observer_removed = onLastObserverRemovedHook,
                    },
                ),
                .observables = duped,
            };
            self.base.self_handle = self.erased();
            logging.handleObservableCreated(self.erased(), null);
            return self;
        }

        fn onFirstObserverAddedHook(context: *anyopaque) void {
            cast(context).onFirstObserverAdded();
        }

        fn onLastObserverRemovedHook(context: *anyopaque) void {
            cast(context).onLastObserverRemoved();
        }

        fn onFirstObserverAdded(self: *Self) void {
            if (self.watchers != null) return;
            const contexts = self.allocator.alloc(Context, self.observables.len) catch |err| {
                deps.onUnexpectedError(err, "latestChangedValue contexts");
                return;
            };
            const watchers = self.allocator.alloc(*autorunModule.AutorunObserver(void), self.observables.len) catch |err| {
                self.allocator.free(contexts);
                deps.onUnexpectedError(err, "latestChangedValue watchers");
                return;
            };
            self.contexts = contexts;
            self.watchers = watchers;

            const Run = struct {
                fn run(context: *Context, reader: *autorunModule.AutorunReader) anyerror!void {
                    const value = reader.read(T, context.observable);
                    context.owner.has_last_changed_value = true;
                    context.owner.last_changed_value = value;
                    if (!context.owner.initializing) {
                        context.owner.publishUpdate(value);
                    }
                }
            };

            self.initializing = true;
            var initialized: usize = 0;
            for (self.observables, 0..) |source_observable, index| {
                contexts[index] = .{ .owner = self, .observable = source_observable };
                watchers[index] = autorunModule.autorun(self.allocator, &contexts[index], Run.run, null) catch |err| {
                    self.initializing = false;
                    for (watchers[0..initialized]) |w| w.destroy();
                    self.allocator.free(watchers);
                    self.allocator.free(contexts);
                    self.watchers = null;
                    self.contexts = null;
                    self.has_last_changed_value = false;
                    deps.onUnexpectedError(err, "latestChangedValue autorun");
                    return;
                };
                initialized += 1;
            }
            self.initializing = false;
            if (self.has_last_changed_value) {
                self.cached_value = self.last_changed_value;
                self.has_value = true;
                logging.handleObservableUpdated(self.erased());
            }
        }

        fn onLastObserverRemoved(self: *Self) void {
            if (self.watchers) |watchers| {
                for (watchers) |watcher| watcher.destroy();
                self.allocator.free(watchers);
                self.watchers = null;
            }
            if (self.contexts) |contexts| {
                self.allocator.free(contexts);
                self.contexts = null;
            }
            self.has_last_changed_value = false;
            self.has_value = false;
        }

        fn publishUpdate(self: *Self, new_value: T) void {
            const had_value = self.has_value;
            const did_change = !had_value or !deps.strictEqualsValue(T, self.cached_value, new_value);
            if (!did_change) {
                logging.handleObservableUpdated(self.erased());
                return;
            }
            self.cached_value = new_value;
            self.has_value = true;
            logging.handleObservableUpdated(self.erased());
            if (!had_value) return;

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
                var tx = transactionModule.TransactionImpl.init(self.allocator, self.debugName());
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
            if (self.watchers != null) {
                if (self.has_last_changed_value) return self.last_changed_value;
            }
            return self.observables[self.observables.len - 1].get();
        }

        pub fn observable(self: *Self) Observable(T) {
            return .{ .erased = self.erased() };
        }

        fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        pub fn debugName(self: *const Self) []const u8 {
            return self.base.debugName("latestChangedValue");
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.onLastObserverRemoved();
            self.base.deinit();
            self.allocator.free(self.observables);
            self.allocator.destroy(self);
        }

        const vtable = ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = reportChangesThunk,
            .add_observer = addObserverThunk,
            .remove_observer = removeObserverThunk,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugStateThunk,
            .debug_value = debugValueThunk,
            .debug_observers = debugObserversThunk,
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

        fn reportChangesThunk(context: *anyopaque) void {
            _ = cast(context).get();
        }

        fn addObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.addObserver(observer);
        }

        fn removeObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.removeObserver(observer);
        }

        fn debugNameThunk(context: *anyopaque) []const u8 {
            return cast(context).debugName();
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .from_event;
        }

        fn debugStateThunk(context: *anyopaque) []const u8 {
            return if (cast(context).has_value) "upToDate" else "initial";
        }

        fn debugValueThunk(context: *anyopaque, allocator: Allocator) ?[]const u8 {
            const self = cast(context);
            if (!self.has_value) return null;
            return baseObservable.debugFormatValue(allocator, T, self.cached_value);
        }

        fn debugObserversThunk(context: *anyopaque, allocator: Allocator) ?[]*const IObserver {
            return cast(context).base.debugGetObservers(allocator);
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

pub fn latestChangedValue(
    comptime T: type,
    allocator: Allocator,
    observables: []const Observable(T),
) !*LatestChangedValue(T) {
    return LatestChangedValue(T).init(allocator, observables);
}

test "latestChangedValue keeps the last changed value while observed and resets when unobserved" {
    const observableValue = @import("../observables/observableValue.zig");
    const utils = @import("../utils/utils.zig");
    const a = std.testing.allocator;
    const first = try observableValue.observableValue(i32, void, a, "first", 1, null);
    const second = try observableValue.observableValue(i32, void, a, "second", 2, null);
    defer first.destroy();
    defer second.destroy();
    const list = [_]Observable(i32){ first.observable(), second.observable() };
    const latest = try latestChangedValue(i32, a, &list);
    defer latest.destroy();

    // Unobserved: always reads the last observable.
    try std.testing.expectEqual(@as(i32, 2), latest.observable().get());
    first.set(99, null, null);
    try std.testing.expectEqual(@as(i32, 2), latest.observable().get());

    const keep = try utils.keepObserved(i32, a, latest.observable());
    try std.testing.expectEqual(@as(i32, 2), latest.observable().get());
    first.set(10, null, null);
    try std.testing.expectEqual(@as(i32, 10), latest.observable().get());
    keep.destroy();

    // After unsubscribing, resets to the last observable.
    try std.testing.expectEqual(@as(i32, 2), latest.observable().get());
}
