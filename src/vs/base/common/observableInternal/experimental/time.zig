// Port of `src/vs/base/common/observableInternal/experimental/time.ts`.
//
// Time is read from the owner clock (`io` real time by default, an explicit
// test clock when supplied). Deadlines use `DeadlineTimer` and are delivered by
// the owner queue or by a controlled `tick` in tests.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const observableValueModule = @import("../observables/observableValue.zig");
const autorunModule = @import("../reactions/autorun.zig");
const deps = @import("../commonFacade/deps.zig");
const deadlineTimer = @import("../../deadlineTimer.zig");
const dispatch = @import("../../windowDispatch.zig");
const utils = @import("../utils/utils.zig");

const Observable = base.Observable;
const ObservableValue = observableValueModule.ObservableValue;
const DisposableStore = base.DisposableStore;

/// Measures the total time an observable had the value `true`.
pub const TotalTrueTime = struct {
    allocator: Allocator,
    io: std.Io,
    value: Observable(bool),
    clock: utils.Clock,
    total_time: i64 = 0,
    start_time: ?i64 = null,
    watcher: *autorunModule.AutorunObserver(void),
    destroyed: bool = false,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        value: Observable(bool),
        clock: utils.Clock,
    ) !*TotalTrueTime {
        const self = try allocator.create(TotalTrueTime);
        const Watch = struct {
            fn run(run_self: *TotalTrueTime, reader: *autorunModule.AutorunReader) anyerror!void {
                const is_true = reader.read(bool, run_self.value);
                if (is_true) {
                    if (run_self.start_time == null) run_self.start_time = run_self.clock.now(run_self.io);
                } else if (run_self.start_time) |start| {
                    run_self.total_time += run_self.clock.now(run_self.io) - start;
                    run_self.start_time = null;
                }
            }
        };
        self.* = .{
            .allocator = allocator,
            .io = io,
            .value = value,
            .clock = clock,
            .watcher = undefined,
        };
        self.watcher = try autorunModule.autorun(allocator, self, Watch.run, null);
        return self;
    }

    pub fn totalTimeMs(self: *TotalTrueTime) i64 {
        if (self.start_time) |start| {
            return self.total_time + (self.clock.now(self.io) - start);
        }
        return self.total_time;
    }

    pub fn destroy(self: *TotalTrueTime) void {
        if (self.destroyed) return;
        self.destroyed = true;
        self.watcher.destroy();
        self.allocator.destroy(self);
    }
};

/// Returns an observable that is true when the input was true within the last
/// `time_ms` milliseconds.
pub const WasTrueRecently = struct {
    allocator: Allocator,
    io: std.Io,
    source: Observable(bool),
    time_ms: u64,
    clock: utils.Clock,
    value: *ObservableValue(bool, void),
    timer: deadlineTimer.DeadlineTimer = .{},
    watcher: *autorunModule.AutorunObserver(void),
    destroyed: bool = false,

    pub fn init(
        allocator: Allocator,
        io: std.Io,
        source: Observable(bool),
        time_ms: u64,
        clock: utils.Clock,
    ) !*WasTrueRecently {
        const value = try ObservableValue(bool, void).init(
            allocator,
            .init(null, "wasTrueRecently", null),
            false,
            deps.strictEquals(bool),
            null,
        );
        errdefer value.destroy();
        const self = try allocator.create(WasTrueRecently);
        errdefer allocator.destroy(self);
        const Watch = struct {
            fn run(run_self: *WasTrueRecently, reader: *autorunModule.AutorunReader) anyerror!void {
                const is_true = reader.read(bool, run_self.source);
                if (is_true) {
                    run_self.timer.cancel();
                    run_self.value.set(true, null, null);
                } else if (run_self.value.get()) {
                    run_self.timer.scheduleAt(
                        run_self.clock.now(run_self.io) + @as(i64, @intCast(run_self.time_ms)),
                        onTimeout,
                        run_self,
                    );
                }
            }
        };
        self.* = .{
            .allocator = allocator,
            .io = io,
            .source = source,
            .time_ms = time_ms,
            .clock = clock,
            .value = value,
            .watcher = undefined,
        };
        self.watcher = try autorunModule.autorun(allocator, self, Watch.run, null);
        return self;
    }

    fn onTimeout(context: *anyopaque) void {
        const self: *WasTrueRecently = @ptrCast(@alignCast(context));
        self.value.set(false, null, null);
    }

    pub fn observable(self: *WasTrueRecently) Observable(bool) {
        return self.value.observable();
    }

    pub fn attachWindow(self: *WasTrueRecently, queue: *dispatch.Queue) void {
        self.timer.attachWindow(queue);
    }

    pub fn tick(self: *WasTrueRecently, now_ms: i64) bool {
        return self.timer.tick(now_ms);
    }

    pub fn destroy(self: *WasTrueRecently) void {
        if (self.destroyed) return;
        self.destroyed = true;
        self.watcher.destroy();
        self.timer.cancel();
        self.value.destroy();
        self.allocator.destroy(self);
    }
};

/// Port of upstream `wasTrueRecently`; `store` owns the returned handle.
pub fn wasTrueRecently(
    allocator: Allocator,
    io: std.Io,
    source: Observable(bool),
    time_ms: u64,
    store: *DisposableStore,
    clock: utils.Clock,
) !*WasTrueRecently {
    const result = try WasTrueRecently.init(allocator, io, source, time_ms, clock);
    store.add(.{
        .context = result,
        .disposeFn = struct {
            fn dispose(context: *anyopaque) void {
                const typed: *WasTrueRecently = @ptrCast(@alignCast(context));
                typed.destroy();
            }
        }.dispose,
    });
    return result;
}

test "TotalTrueTime tracks true intervals" {
    const a = std.testing.allocator;
    const observableValue = @import("../observables/observableValue.zig");
    var now: i64 = 0;
    const ClockFn = struct {
        fn nowFn(context: ?*anyopaque) i64 {
            const value: *i64 = @ptrCast(@alignCast(context.?));
            return value.*;
        }
    };
    const clock = utils.Clock{ .context = &now, .now_fn = ClockFn.nowFn };
    const source = try observableValue.observableValue(bool, void, a, "flag", false, null);
    defer source.destroy();
    const timer = try TotalTrueTime.init(a, std.testing.io, source.observable(), clock);
    defer timer.destroy();
    now = 100;
    source.set(true, null, null);
    now = 250;
    source.set(false, null, null);
    try std.testing.expectEqual(@as(i64, 150), timer.totalTimeMs());
}

test "wasTrueRecently clears after the deadline" {
    const a = std.testing.allocator;
    const observableValue = @import("../observables/observableValue.zig");
    var now: i64 = 0;
    const ClockFn = struct {
        fn nowFn(context: ?*anyopaque) i64 {
            const value: *i64 = @ptrCast(@alignCast(context.?));
            return value.*;
        }
    };
    const clock = utils.Clock{ .context = &now, .now_fn = ClockFn.nowFn };
    const source = try observableValue.observableValue(bool, void, a, "flag", false, null);
    defer source.destroy();
    var store = DisposableStore.init(a);
    defer store.deinit();
    const recent = try wasTrueRecently(a, std.testing.io, source.observable(), 100, &store, clock);
    source.set(true, null, null);
    try std.testing.expect(recent.observable().get());
    source.set(false, null, null);
    now = 100;
    try std.testing.expect(recent.tick(now));
    try std.testing.expect(!recent.observable().get());
}
