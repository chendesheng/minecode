// Port of `src/vs/base/common/observableInternal/utils/runOnChange.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const autorun = @import("../reactions/autorun.zig");
const changeTracker = @import("../changeTracker.zig");
const cancellation = @import("../../cancellation.zig");
const deps = @import("../commonFacade/deps.zig");

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const DisposableStore = base.DisposableStore;

pub fn RemoveUndefined(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .optional => |info| info.child,
        else => T,
    };
}

pub fn RunOnChange(comptime T: type, comptime TChange: type) type {
    return struct {
        const Self = @This();

        const Summary = struct {
            const inline_capacity = 4;

            allocator: Allocator,
            inline_deltas: [inline_capacity]TChange = undefined,
            inline_len: usize = 0,
            overflow: ?std.ArrayList(TChange) = null,
            did_change: bool = false,

            fn appendDelta(self: *@This(), delta: TChange) Allocator.Error!void {
                if (self.overflow) |*list| {
                    try list.append(self.allocator, delta);
                    return;
                }
                if (self.inline_len < inline_capacity) {
                    self.inline_deltas[self.inline_len] = delta;
                    self.inline_len += 1;
                    return;
                }
                var list: std.ArrayList(TChange) = .empty;
                try list.ensureTotalCapacity(self.allocator, inline_capacity * 2);
                list.appendSliceAssumeCapacity(self.inline_deltas[0..self.inline_len]);
                list.appendAssumeCapacity(delta);
                self.overflow = list;
                self.inline_len = 0;
            }

            fn deltasSlice(self: *const @This()) []const TChange {
                if (self.overflow) |list| return list.items;
                return self.inline_deltas[0..self.inline_len];
            }

            fn deinit(self: *@This()) void {
                if (self.overflow) |*list| list.deinit(self.allocator);
                self.overflow = null;
                self.inline_len = 0;
            }
        };

        const TrackerContext = struct {
            allocator: Allocator,
            observable: ErasedObservable,
        };

        const Tracker = changeTracker.IChangeTracker(Summary);

        allocator: Allocator,
        observable: Observable(T),
        previous_value: ?T = null,
        first_run: bool = true,
        callback_context: *anyopaque,
        callback: *const fn (
            context: *anyopaque,
            value: T,
            previous_value: T,
            deltas: []const TChange,
            store: *DisposableStore,
        ) anyerror!void,
        store: DisposableStore,
        tracker_context: TrackerContext,
        observer: *autorun.AutorunObserver(Summary),
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            observable: Observable(T),
            callback_context: anytype,
            comptime callback: fn (
                @TypeOf(callback_context),
                T,
                T,
                []const TChange,
                *DisposableStore,
            ) anyerror!void,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .observable = observable,
                .callback_context = @ptrCast(@alignCast(callback_context)),
                .callback = struct {
                    fn call(
                        raw_context: *anyopaque,
                        value: T,
                        previous_value: T,
                        deltas: []const TChange,
                        store: *DisposableStore,
                    ) anyerror!void {
                        const typed: @TypeOf(callback_context) = @ptrCast(@alignCast(raw_context));
                        return callback(typed, value, previous_value, deltas, store);
                    }
                }.call,
                .store = DisposableStore.init(allocator),
                .tracker_context = .{ .allocator = allocator, .observable = observable.erased },
                .observer = undefined,
            };

            const tracker = Tracker{
                .context = &self.tracker_context,
                .vtable = &tracker_vtable,
            };

            const Adapter = struct {
                fn run(run_self: *Self, reader: *autorun.AutorunReader, summary: *Summary) anyerror!void {
                    const value = reader.read(T, run_self.observable);
                    const previous_value = run_self.previous_value;
                    if (summary.did_change) {
                        run_self.previous_value = value;
                        run_self.store.clear();
                        try run_self.callback(
                            run_self.callback_context,
                            value,
                            previous_value.?,
                            summary.deltasSlice(),
                            &run_self.store,
                        );
                    }
                    if (run_self.first_run) {
                        run_self.first_run = false;
                        run_self.previous_value = value;
                    }
                }
            };
            self.observer = try autorun.autorunHandleChanges(
                Summary,
                allocator,
                .{},
                tracker,
                self,
                Adapter.run,
            );
            return self;
        }

        const tracker_vtable = Tracker.VTable{
            .create_change_summary = createSummary,
            .handle_change = handleChange,
            .destroy_change_summary = destroySummary,
        };

        fn createSummary(context: *anyopaque, previous: ?*const Summary) Summary {
            _ = previous;
            const tracker_context: *TrackerContext = @ptrCast(@alignCast(context));
            return .{ .allocator = tracker_context.allocator };
        }

        fn handleChange(context: *anyopaque, change_context: changeTracker.IChangeContext, summary: *Summary) anyerror!bool {
            const tracker_context: *TrackerContext = @ptrCast(@alignCast(context));
            if (change_context.didChange(tracker_context.observable)) {
                if (change_context.changeAs(TChange)) |change| {
                    try summary.appendDelta(change.*);
                }
                summary.did_change = true;
            }
            return true;
        }

        fn destroySummary(context: *anyopaque, summary: *Summary) void {
            _ = context;
            summary.deinit();
        }

        pub fn dispose(self: *Self) void {
            self.observer.dispose();
            self.store.dispose();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.observer.destroy();
            self.store.deinit();
            self.allocator.destroy(self);
        }
    };
}

/// Port of upstream `runOnChange`.
pub fn runOnChange(
    comptime T: type,
    comptime TChange: type,
    allocator: Allocator,
    observable: Observable(T),
    callback_context: anytype,
    comptime callback: fn (
        @TypeOf(callback_context),
        T,
        T,
        []const TChange,
    ) anyerror!void,
) !*RunOnChange(T, TChange) {
    const Adapter = struct {
        fn call(
            context: @TypeOf(callback_context),
            value: T,
            previous_value: T,
            deltas: []const TChange,
            store: *DisposableStore,
        ) anyerror!void {
            _ = store;
            return callback(context, value, previous_value, deltas);
        }
    };
    return RunOnChange(T, TChange).init(allocator, observable, callback_context, Adapter.call);
}

/// Port of upstream `runOnChangeWithStore`.
pub fn runOnChangeWithStore(
    comptime T: type,
    comptime TChange: type,
    allocator: Allocator,
    observable: Observable(T),
    callback_context: anytype,
    comptime callback: fn (
        @TypeOf(callback_context),
        T,
        T,
        []const TChange,
        *DisposableStore,
    ) anyerror!void,
) !*RunOnChange(T, TChange) {
    return RunOnChange(T, TChange).init(allocator, observable, callback_context, callback);
}

/// Port of upstream `runOnChangeWithCancellationToken`.
pub fn runOnChangeWithCancellationToken(
    comptime T: type,
    comptime TChange: type,
    allocator: Allocator,
    observable: Observable(T),
    callback_context: anytype,
    comptime callback: fn (
        @TypeOf(callback_context),
        T,
        T,
        []const TChange,
        cancellation.CancellationToken,
    ) anyerror!void,
) !*RunOnChange(T, TChange) {
    const Adapter = struct {
        fn call(
            context: @TypeOf(callback_context),
            value: T,
            previous_value: T,
            deltas: []const TChange,
            store: *DisposableStore,
        ) anyerror!void {
            const token = try cancellation.cancelOnDispose(store.allocator, store);
            return callback(context, value, previous_value, deltas, token);
        }
    };
    return RunOnChange(T, TChange).init(allocator, observable, callback_context, Adapter.call);
}
