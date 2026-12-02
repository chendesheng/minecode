// Port of `src/vs/base/common/observableInternal/experimental/utils.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const derivedModule = @import("../observables/derived.zig");
const observableValueModule = @import("../observables/observableValue.zig");
const autorunModule = @import("../reactions/autorun.zig");
const deps = @import("../commonFacade/deps.zig");
const DebugOwner = @import("../debugName.zig").DebugOwner;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

const Observable = base.Observable;
const ObservableValue = observableValueModule.ObservableValue;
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
/// that changed last. When multiple observables change in one transaction, the
/// last one wins.
pub fn LatestChangedValue(comptime T: type) type {
    return struct {
        const Self = @This();
        const Context = struct {
            result: *ObservableValue(T, void),
            observable: Observable(T),
        };

        allocator: Allocator,
        result: *ObservableValue(T, void),
        contexts: []Context,
        watchers: []*autorunModule.AutorunObserver(void),
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            observables: []const Observable(T),
        ) !*Self {
            if (observables.len == 0) return error.BugIndicatingError;
            const result = try ObservableValue(T, void).init(
                allocator,
                .init(null, "latestChangedValue", null),
                observables[observables.len - 1].get(),
                deps.strictEquals(T),
                null,
            );
            errdefer result.destroy();
            const contexts = try allocator.alloc(Context, observables.len);
            errdefer allocator.free(contexts);
            const watchers = try allocator.alloc(*autorunModule.AutorunObserver(void), observables.len);
            errdefer allocator.free(watchers);

            const Run = struct {
                fn run(context: *Context, reader: *autorunModule.AutorunReader) anyerror!void {
                    const value = reader.read(T, context.observable);
                    context.result.set(value, null, null);
                }
            };

            var initialized: usize = 0;
            errdefer for (watchers[0..initialized]) |watcher| watcher.destroy();
            for (observables, 0..) |source_observable, index| {
                contexts[index] = .{ .result = result, .observable = source_observable };
                watchers[index] = try autorunModule.autorun(allocator, &contexts[index], Run.run, null);
                initialized += 1;
            }

            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .result = result,
                .contexts = contexts,
                .watchers = watchers,
            };
            return self;
        }

        pub fn observable(self: *Self) Observable(T) {
            return self.result.observable();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            for (self.watchers) |watcher| watcher.destroy();
            self.allocator.free(self.watchers);
            self.allocator.free(self.contexts);
            self.result.destroy();
            self.allocator.destroy(self);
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

test "latestChangedValue keeps the last changed value" {
    const observableValue = @import("../observables/observableValue.zig");
    const a = std.testing.allocator;
    const first = try observableValue.observableValue(i32, void, a, "first", 1, null);
    const second = try observableValue.observableValue(i32, void, a, "second", 2, null);
    defer first.destroy();
    defer second.destroy();
    const list = [_]Observable(i32){ first.observable(), second.observable() };
    const latest = try latestChangedValue(i32, a, &list);
    defer latest.destroy();
    try std.testing.expectEqual(@as(i32, 2), latest.observable().get());
    first.set(10, null, null);
    try std.testing.expectEqual(@as(i32, 10), latest.observable().get());
}
