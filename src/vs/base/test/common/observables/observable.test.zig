// Port of `src/vs/base/test/common/observables/observable.test.ts`.
//
// Zig adaptations, kept behaviorally equivalent to the upstream assertions:
//  * `LoggingObservableValue` extends the internal `BaseObservable`, like the
//    upstream test helper. Zig observables expose their contract through an
//    explicit `ErasedObservable` vtable, so the test value forwards to a
//    `BaseObservable` and logs `get`/`set`/first/last observer.
//  * `ensureNoDisposablesAreLeakedInTestSuite` is not needed: every observable,
//    derived and autorun is destroyed explicitly and `std.testing.allocator`
//    reports leaks.
//  * `recordChanges` exists but requires one homogeneous change type for all
//    entries; `derivedHandleChanges` mixes `SignalMessage` and string changes,
//    so the tests keep small local `IChangeTracker` implementations with the
//    same summaries.
//  * `autorunPerKeyedItem` keys by enum instead of string: its auto hash map
//    cannot hash slices.
//  * `waitForState` settles a native `Promise(T)`; continuations are driven by
//    `windowDispatch.Queue.dispatch(0)` instead of `await`.
//  * JavaScript's `JSON.stringify` of object changes/debug names is replaced by
//    explicit Zig formatting; `[object Object]` is not a portable value.
//  * Skipped cases are documented next to the test that would contain them.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ob = @import("../../../common/observable.zig");
const promise = @import("../../../common/promise.zig");
const baseObservable = @import("../../../common/observableInternal/observables/baseObservable.zig");
const base = @import("../../../common/observableInternal/base.zig");
const deps = @import("../../../common/observableInternal/commonFacade/deps.zig");
const event = @import("../../../common/event.zig");
const lifecycle = @import("../../../common/lifecycle.zig");
const cancellation = @import("../../../common/cancellation.zig");
const windowDispatch = @import("../../../common/windowDispatch.zig");

const ITransaction = ob.ITransaction;
const ErasedObservable = ob.ErasedObservable;

/// Upstream `Log`. Entries own their message storage in an arena so dynamically
/// formatted entries live as long as the test.
const Log = struct {
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList([]const u8),

    fn init(allocator: Allocator) Log {
        return .{
            .arena = std.heap.ArenaAllocator.init(allocator),
            .entries = .empty,
        };
    }

    fn deinit(self: *Log) void {
        self.entries.deinit(self.arena.child_allocator);
        self.arena.deinit();
    }

    fn log(self: *Log, comptime fmt: []const u8, args: anytype) void {
        self.entries.append(self.arena.child_allocator, self.format(fmt, args)) catch @panic("observable test log append failed");
    }

    fn format(self: *Log, comptime fmt: []const u8, args: anytype) []const u8 {
        return std.fmt.allocPrint(self.arena.allocator(), fmt, args) catch @panic("observable test log allocation failed");
    }

    fn getAndClearEntries(self: *Log) []const []const u8 {
        // The returned slice is only valid until the next `log` call.
        return self.entries.items;
    }

    fn clear(self: *Log) void {
        self.entries.clearRetainingCapacity();
    }
};

fn expectEntries(log: *Log, expected: []const []const u8) !void {
    const actual = log.getAndClearEntries();
    if (actual.len != expected.len) {
        std.debug.print("expected {d} log entries, got {d}\n", .{ expected.len, actual.len });
        for (actual, 0..) |entry, index| std.debug.print("  actual[{d}] = {s}\n", .{ index, entry });
    }
    try std.testing.expectEqual(expected.len, actual.len);
    for (expected, actual, 0..) |want, got, index| {
        std.testing.expectEqualStrings(want, got) catch |err| {
            std.debug.print("log entry {d} mismatch\n", .{index});
            return err;
        };
    }
    log.clear();
}

/// Port of the upstream `LoggingObservableValue<T, TChange>` test helper.
/// Upstream subclasses `BaseObservable`; the Zig port forwards to one and adds
/// the logging `get`/`set` behavior.
fn LoggingObservableValue(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        base: baseObservable.BaseObservable,
        value: T,
        debug_name: []const u8,
        logger: *Log,
        destroyed: bool = false,

        fn init(allocator: Allocator, debug_name: []const u8, initial_value: T, logger: *Log) !*Self {
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .base = baseObservable.BaseObservable.init(
                    allocator,
                    ob.DebugNameData.init(null, debug_name, null),
                    null,
                    .{
                        .context = self,
                        .on_first_observer_added = onFirstObserverAdded,
                        .on_last_observer_removed = onLastObserverRemoved,
                    },
                ),
                .value = initial_value,
                .debug_name = debug_name,
                .logger = logger,
            };
            return self;
        }

        fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            std.debug.assert(self.base.observerCount() == 0);
            self.base.deinit();
            self.allocator.destroy(self);
        }

        fn observable(self: *Self) ob.Observable(T) {
            return .{ .erased = self.erased() };
        }

        fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        fn get(self: *Self) T {
            self.logger.log("{s}.get", .{self.debug_name});
            return self.value;
        }

        fn set(self: *Self, value: T, tx: ?ITransaction) void {
            if (ob.strictEquals(T)(self.value, value)) return;

            if (tx) |existing| {
                self.setImpl(value, existing);
                return;
            }

            const Ctx = struct {
                self: *Self,
                value: T,
                fn run(context: *@This(), transaction: ITransaction) anyerror!void {
                    context.self.setImpl(context.value, transaction);
                }
            };
            var ctx = Ctx{ .self = self, .value = value };
            var name_buffer: [160]u8 = undefined;
            const name = std.fmt.bufPrint(&name_buffer, "Setting {s}", .{self.debug_name}) catch "Setting observable";
            ob.transaction(self.allocator, &ctx, name, Ctx.run) catch @panic("observable test set transaction failed");
        }

        fn setImpl(self: *Self, value: T, tx: ITransaction) void {
            const has_format = switch (@typeInfo(T)) {
                .@"struct", .@"enum", .@"union", .@"opaque" => @hasDecl(T, "format"),
                else => false,
            };
            if (comptime has_format) {
                self.logger.log("{s}.set (value {f})", .{ self.debug_name, value });
            } else {
                self.logger.log("{s}.set (value {})", .{ self.debug_name, value });
            }
            self.value = value;
            self.base.notifyTransactionChange(tx, self.erased(), null);
        }

        fn onFirstObserverAdded(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.logger.log("{s}.firstObserverAdded", .{self.debug_name});
        }

        fn onLastObserverRemoved(context: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(context));
            self.logger.log("{s}.lastObserverRemoved", .{self.debug_name});
        }

        const vtable = ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = reportChanges,
            .add_observer = addObserver,
            .remove_observer = removeObserver,
            .debug_name = debugName,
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

        fn reportChanges(context: *anyopaque) void {
            _ = cast(context).get();
        }

        fn addObserver(context: *anyopaque, observer: *const ob.IObserver) void {
            cast(context).base.addObserver(observer);
        }

        fn removeObserver(context: *anyopaque, observer: *const ob.IObserver) void {
            cast(context).base.removeObserver(observer);
        }

        fn debugName(context: *anyopaque) []const u8 {
            return cast(context).debug_name;
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .observable_value;
        }

        fn debugState(_: *anyopaque) []const u8 {
            return "upToDate";
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

test "observables tutorial: observable + autorun" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try ob.observableValue(i32, void, allocator, "myObservable", 0, null);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *ob.ObservableValue(i32, void),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.log.log("myAutorun.run(myObservable: {d})", .{reader.read(i32, context.my_observable.observable())});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };
    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer autorun_disposable.destroy();

    // The autorun runs immediately.
    try expectEntries(&log, &.{"myAutorun.run(myObservable: 0)"});

    // Setting the observable re-runs the autorun.
    my_observable.set(1, null, null);
    try expectEntries(&log, &.{"myAutorun.run(myObservable: 1)"});

    // Setting the same value does not re-run it.
    my_observable.set(1, null, null);
    try expectEntries(&log, &.{});

    // Transactions batch autorun runs.
    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_observable.set(2, tx, null);
            try expectEntries(context.log, &.{});

            context.my_observable.set(3, tx, null);
            try expectEntries(context.log, &.{});
        }
    }.run);
    // Only at the end of the transaction the autorun re-runs.
    try expectEntries(&log, &.{"myAutorun.run(myObservable: 3)"});
}

test "observables tutorial: derived + autorun" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const observable1 = try ob.observableValue(i32, void, allocator, "myObservable1", 0, null);
    defer observable1.destroy();
    const observable2 = try ob.observableValue(i32, void, allocator, "myObservable2", 0, null);
    defer observable2.destroy();

    const Ctx = struct {
        log: *Log,
        observable1: *ob.ObservableValue(i32, void),
        observable2: *ob.ObservableValue(i32, void),
        my_derived: ?*ob.Derived(i32, void, void) = null,

        fn compute(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, context.observable1.observable());
            const value2 = reader.read(i32, context.observable2.observable());
            const sum = value1 + value2;
            context.log.log("myDerived.recompute: {d} + {d} = {d}", .{ value1, value2, sum });
            return sum;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.log.log("myAutorun(myDerived: {d})", .{reader.read(i32, context.my_derived.?.observable())});
        }
    };
    var ctx = Ctx{ .log = &log, .observable1 = observable1, .observable2 = observable2 };
    const my_derived = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer my_derived.destroy();
    ctx.my_derived = my_derived;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    // Autorun runs immediately.
    try expectEntries(&log, &.{
        "myDerived.recompute: 0 + 0 = 0",
        "myAutorun(myDerived: 0)",
    });

    observable1.set(1, null, null);
    // and on changes...
    try expectEntries(&log, &.{
        "myDerived.recompute: 1 + 0 = 1",
        "myAutorun(myDerived: 1)",
    });

    observable2.set(1, null, null);
    // ... of any dependency.
    try expectEntries(&log, &.{
        "myDerived.recompute: 1 + 1 = 2",
        "myAutorun(myDerived: 2)",
    });

    // Now we change multiple observables in a transaction to batch process the effects.
    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.observable1.set(5, tx, null);
            try expectEntries(context.log, &.{});

            context.observable2.set(5, tx, null);
            try expectEntries(context.log, &.{});
        }
    }.run);
    // When changing multiple observables in a transaction, deriveds are only
    // recomputed on demand.
    try expectEntries(&log, &.{
        "myDerived.recompute: 5 + 5 = 10",
        "myAutorun(myDerived: 10)",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.observable1.set(6, tx, null);
            try expectEntries(context.log, &.{});

            context.observable2.set(4, tx, null);
            try expectEntries(context.log, &.{});
        }
    }.run);
    // Now the autorun didn't run again, because its dependency changed from 10
    // to 10 (= no change).
    try expectEntries(&log, &.{"myDerived.recompute: 6 + 4 = 10"});
}

test "observables tutorial: read during transaction" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const observable1 = try ob.observableValue(i32, void, allocator, "myObservable1", 0, null);
    defer observable1.destroy();
    const observable2 = try ob.observableValue(i32, void, allocator, "myObservable2", 0, null);
    defer observable2.destroy();

    const Ctx = struct {
        log: *Log,
        observable1: *ob.ObservableValue(i32, void),
        observable2: *ob.ObservableValue(i32, void),
        my_derived: ?*ob.Derived(i32, void, void) = null,

        fn compute(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, context.observable1.observable());
            const value2 = reader.read(i32, context.observable2.observable());
            const sum = value1 + value2;
            context.log.log("myDerived.recompute: {d} + {d} = {d}", .{ value1, value2, sum });
            return sum;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.log.log("myAutorun(myDerived: {d})", .{reader.read(i32, context.my_derived.?.observable())});
        }
    };
    var ctx = Ctx{ .log = &log, .observable1 = observable1, .observable2 = observable2 };
    const my_derived = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer my_derived.destroy();
    ctx.my_derived = my_derived;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    // autorun runs immediately
    try expectEntries(&log, &.{
        "myDerived.recompute: 0 + 0 = 0",
        "myAutorun(myDerived: 0)",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.observable1.set(-10, tx, null);
            try expectEntries(context.log, &.{});

            // This forces a (sync) recomputation of the current value!
            _ = context.my_derived.?.get();
            try expectEntries(context.log, &.{"myDerived.recompute: -10 + 0 = -10"});

            context.observable2.set(10, tx, null);
            try expectEntries(context.log, &.{});
        }
    }.run);
    // This autorun runs again, because its dependency changed from 0 to -10 and
    // then back to 0.
    try expectEntries(&log, &.{
        "myDerived.recompute: -10 + 10 = 0",
        "myAutorun(myDerived: 0)",
    });
}

test "observables tutorial: get without observers" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const observable1 = try ob.observableValue(i32, void, allocator, "myObservableValue1", 0, null);
    defer observable1.destroy();

    const Ctx = struct {
        log: *Log,
        observable1: *ob.ObservableValue(i32, void),
        computed1: ?*ob.Derived(i32, void, void) = null,
        computed2: ?*ob.Derived(i32, void, void) = null,
        computed3: ?*ob.Derived(i32, void, void) = null,

        fn compute1(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, context.observable1.observable());
            const result = @mod(value1, 3);
            context.log.log("recompute1: {d} % 3 = {d}", .{ value1, result });
            return result;
        }

        fn compute2(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, context.computed1.?.observable());
            const result = value1 * 2;
            context.log.log("recompute2: {d} * 2 = {d}", .{ value1, result });
            return result;
        }

        fn compute3(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, context.computed1.?.observable());
            const result = value1 * 3;
            context.log.log("recompute3: {d} * 3 = {d}", .{ value1, result });
            return result;
        }

        fn computeSum(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, context.computed2.?.observable());
            const value2 = reader.read(i32, context.computed3.?.observable());
            const result = value1 + value2;
            context.log.log("recompute4: {d} + {d} = {d}", .{ value1, value2, result });
            return result;
        }
    };
    var ctx = Ctx{ .log = &log, .observable1 = observable1 };

    const computed1 = try ob.derived(i32, allocator, &ctx, Ctx.compute1, null);
    defer computed1.destroy();
    ctx.computed1 = computed1;
    const computed2 = try ob.derived(i32, allocator, &ctx, Ctx.compute2, null);
    defer computed2.destroy();
    ctx.computed2 = computed2;
    const computed3 = try ob.derived(i32, allocator, &ctx, Ctx.compute3, null);
    defer computed3.destroy();
    ctx.computed3 = computed3;
    const computed_sum = try ob.derived(i32, allocator, &ctx, Ctx.computeSum, null);
    defer computed_sum.destroy();

    try expectEntries(&log, &.{});

    observable1.set(1, null, null);
    try expectEntries(&log, &.{});

    // And now read the computed that depends on all the others.
    log.log("value: {d}", .{computed_sum.get()});
    try expectEntries(&log, &.{
        "recompute1: 1 % 3 = 1",
        "recompute2: 1 * 2 = 2",
        "recompute3: 1 * 3 = 3",
        "recompute4: 2 + 3 = 5",
        "value: 5",
    });

    log.log("value: {d}", .{computed_sum.get()});
    // Because there are no observers, the derived values are not cached (!),
    // but computed from scratch.
    try expectEntries(&log, &.{
        "recompute1: 1 % 3 = 1",
        "recompute2: 1 * 2 = 2",
        "recompute3: 1 * 3 = 3",
        "recompute4: 2 + 3 = 5",
        "value: 5",
    });

    // Use keepObserved to keep the cache.
    const keep_alive = try ob.keepObserved(i32, allocator, computed_sum.observable());
    defer keep_alive.destroy();
    log.log("value: {d}", .{computed_sum.get()});
    try expectEntries(&log, &.{
        "recompute1: 1 % 3 = 1",
        "recompute2: 1 * 2 = 2",
        "recompute3: 1 * 3 = 3",
        "recompute4: 2 + 3 = 5",
        "value: 5",
    });

    log.log("value: {d}", .{computed_sum.get()});
    // Tada, no recomputations!
    try expectEntries(&log, &.{"value: 5"});

    observable1.set(2, null, null);
    // The keepObserved does not force deriveds to be recomputed! They are still
    // lazy.
    try expectEntries(&log, &.{});

    log.log("value: {d}", .{computed_sum.get()});
    // Those deriveds are recomputed on demand, i.e. when someone reads them.
    try expectEntries(&log, &.{
        "recompute1: 2 % 3 = 2",
        "recompute2: 2 * 2 = 4",
        "recompute3: 2 * 3 = 6",
        "recompute4: 4 + 6 = 10",
        "value: 10",
    });
    log.log("value: {d}", .{computed_sum.get()});
    // ... and then cached again
    try expectEntries(&log, &.{"value: 10"});

    // Don't forget to dispose the keepAlive to prevent memory leaks!
    keep_alive.dispose();

    log.log("value: {d}", .{computed_sum.get()});
    // Which disables the cache again
    try expectEntries(&log, &.{
        "recompute1: 2 % 3 = 2",
        "recompute2: 2 * 2 = 4",
        "recompute3: 2 * 3 = 6",
        "recompute4: 4 + 6 = 10",
        "value: 10",
    });

    log.log("value: {d}", .{computed_sum.get()});
    try expectEntries(&log, &.{
        "recompute1: 2 % 3 = 2",
        "recompute2: 2 * 2 = 4",
        "recompute3: 2 * 3 = 6",
        "recompute4: 4 + 6 = 10",
        "value: 10",
    });
}

const SignalMessage = struct { msg: []const u8 };

/// Local stand-in for upstream `recordChanges({ signal })`: the summary collects
/// the `msg` of every change to the tracked signal.
const SignalMsgsTracker = struct {
    const Self = @This();
    const Summary = struct {
        allocator: Allocator,
        msgs: std.ArrayList([]const u8),
    };

    allocator: Allocator,
    signal: ob.Observable(void),

    fn create(self: Self) Summary {
        return .{
            .allocator = self.allocator,
            .msgs = .empty,
        };
    }

    fn createSummary(context: *anyopaque, previous: ?*const Summary) Summary {
        _ = previous;
        const self: *Self = @ptrCast(@alignCast(context));
        return create(self.*);
    }

    fn handleChange(context: *anyopaque, change_context: ob.IChangeContext, summary: *Summary) anyerror!bool {
        const self: *Self = @ptrCast(@alignCast(context));
        if (change_context.didChange(self.signal.erased)) {
            if (change_context.changeAs(SignalMessage)) |change| {
                try summary.msgs.append(summary.allocator, change.msg);
            }
        }
        return true;
    }

    fn beforeUpdate(context: *anyopaque, reader: *const ob.IReader, summary: *Summary) anyerror!void {
        _ = summary;
        const self: *Self = @ptrCast(@alignCast(context));
        _ = reader.read(void, self.signal);
    }

    fn destroySummary(_: *anyopaque, summary: *Summary) void {
        summary.msgs.deinit(summary.allocator);
    }

    fn interface(self: *Self) ob.IChangeTracker(Summary) {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = ob.IChangeTracker(Summary).VTable{
        .create_change_summary = createSummary,
        .handle_change = handleChange,
        .before_update = beforeUpdate,
        .destroy_change_summary = destroySummary,
    };
};

test "observables tutorial: autorun that receives deltas of signals" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const signal = try ob.observableSignal(SignalMessage, allocator, "signal", null);
    defer signal.destroy();

    var tracker = SignalMsgsTracker{ .allocator = allocator, .signal = signal.observable() };

    const Ctx = struct {
        log: *Log,
        signal: *ob.ObservableSignal(SignalMessage),

        fn run(context: *@This(), reader: *ob.AutorunReader, summary: *SignalMsgsTracker.Summary) anyerror!void {
            // When handling the change, make sure to read the signal!
            _ = reader.read(void, context.signal.observable());
            var buffer: std.ArrayList(u8) = .empty;
            for (summary.msgs.items, 0..) |msg, index| {
                if (index > 0) buffer.appendSlice(context.log.arena.allocator(), ", ") catch @panic("log join failed");
                buffer.appendSlice(context.log.arena.allocator(), msg) catch @panic("log join failed");
            }
            context.log.log("msgs: {s}", .{buffer.items});
        }
    };
    var ctx = Ctx{ .log = &log, .signal = signal };

    const disposable = try ob.autorunHandleChanges(SignalMsgsTracker.Summary, allocator, .{}, tracker.interface(), &ctx, Ctx.run);
    defer disposable.destroy();

    signal.trigger(null, .{ .msg = "foobar" });

    const TransactionCtx = struct {
        signal: *ob.ObservableSignal(SignalMessage),

        fn run(context: *@This(), tx: ITransaction) anyerror!void {
            // You can batch triggering signals. No delta information is lost!
            context.signal.trigger(tx, .{ .msg = "hello" });
            context.signal.trigger(tx, .{ .msg = "world" });
        }
    };
    var transaction_ctx = TransactionCtx{ .signal = signal };
    try ob.transaction(allocator, &transaction_ctx, null, TransactionCtx.run);

    try expectEntries(&log, &.{
        "msgs: ",
        "msgs: foobar",
        "msgs: hello, world",
    });
}

test "observables topological order" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable1 = try ob.observableValue(i32, void, allocator, "myObservable1", 0, null);
    defer my_observable1.destroy();
    const my_observable2 = try ob.observableValue(i32, void, allocator, "myObservable2", 0, null);
    defer my_observable2.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable1: *ob.ObservableValue(i32, void),
        my_observable2: *ob.ObservableValue(i32, void),
        computed1: ?*ob.Derived(i32, void, void) = null,
        computed2: ?*ob.Derived(i32, void, void) = null,
        computed3: ?*ob.Derived(i32, void, void) = null,

        fn compute1(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, context.my_observable1.observable());
            const value2 = reader.read(i32, context.my_observable2.observable());
            const sum = value1 + value2;
            context.log.log("myComputed1.recompute(myObservable1: {d} + myObservable2: {d} = {d})", .{ value1, value2, sum });
            return sum;
        }

        fn compute2(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, context.computed1.?.observable());
            const value2 = reader.read(i32, context.my_observable1.observable());
            const value3 = reader.read(i32, context.my_observable2.observable());
            const sum = value1 + value2 + value3;
            context.log.log("myComputed2.recompute(myComputed1: {d} + myObservable1: {d} + myObservable2: {d} = {d})", .{ value1, value2, value3, sum });
            return sum;
        }

        fn compute3(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value1 = reader.read(i32, context.computed2.?.observable());
            const value2 = reader.read(i32, context.my_observable1.observable());
            const value3 = reader.read(i32, context.my_observable2.observable());
            const sum = value1 + value2 + value3;
            context.log.log("myComputed3.recompute(myComputed2: {d} + myObservable1: {d} + myObservable2: {d} = {d})", .{ value1, value2, value3, sum });
            return sum;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.log.log("myAutorun.run(myComputed3: {d})", .{reader.read(i32, context.computed3.?.observable())});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable1 = my_observable1, .my_observable2 = my_observable2 };

    const my_computed1 = try ob.derived(i32, allocator, &ctx, Ctx.compute1, null);
    defer my_computed1.destroy();
    ctx.computed1 = my_computed1;
    const my_computed2 = try ob.derived(i32, allocator, &ctx, Ctx.compute2, null);
    defer my_computed2.destroy();
    ctx.computed2 = my_computed2;
    const my_computed3 = try ob.derived(i32, allocator, &ctx, Ctx.compute3, null);
    defer my_computed3.destroy();
    ctx.computed3 = my_computed3;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "myComputed1.recompute(myObservable1: 0 + myObservable2: 0 = 0)",
        "myComputed2.recompute(myComputed1: 0 + myObservable1: 0 + myObservable2: 0 = 0)",
        "myComputed3.recompute(myComputed2: 0 + myObservable1: 0 + myObservable2: 0 = 0)",
        "myAutorun.run(myComputed3: 0)",
    });

    my_observable1.set(1, null, null);
    try expectEntries(&log, &.{
        "myComputed1.recompute(myObservable1: 1 + myObservable2: 0 = 1)",
        "myComputed2.recompute(myComputed1: 1 + myObservable1: 1 + myObservable2: 0 = 2)",
        "myComputed3.recompute(myComputed2: 2 + myObservable1: 1 + myObservable2: 0 = 3)",
        "myAutorun.run(myComputed3: 3)",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_observable1.set(2, tx, null);
            _ = context.computed2.?.get();
            try expectEntries(context.log, &.{
                "myComputed1.recompute(myObservable1: 2 + myObservable2: 0 = 2)",
                "myComputed2.recompute(myComputed1: 2 + myObservable1: 2 + myObservable2: 0 = 4)",
            });

            context.my_observable1.set(3, tx, null);
            _ = context.computed2.?.get();
            try expectEntries(context.log, &.{
                "myComputed1.recompute(myObservable1: 3 + myObservable2: 0 = 3)",
                "myComputed2.recompute(myComputed1: 3 + myObservable1: 3 + myObservable2: 0 = 6)",
            });
        }
    }.run);
    try expectEntries(&log, &.{
        "myComputed3.recompute(myComputed2: 6 + myObservable1: 3 + myObservable2: 0 = 9)",
        "myAutorun.run(myComputed3: 9)",
    });
}

/// Port of the upstream `from event` `init()` helper. Subscription logging is
/// derived from the emitter listener count: the Zig `observableFromEvent`
/// subscribes the emitter itself, so the test records the subscription when the
/// first computed value is requested and the unsubscription when the listener
/// count drops back to zero.
const FromEventHarness = struct {
    log: *Log,
    emitter: event.Emitter(void),
    value: ?i32 = 0,
    next_handler_id: usize = 0,
    active_handler_id: ?usize = null,
    subscription_logged: bool = false,

    fn init(allocator: Allocator, log: *Log) FromEventHarness {
        return .{ .log = log, .emitter = event.Emitter(void).init(allocator) };
    }

    fn deinit(self: *FromEventHarness) void {
        self.emitter.deinit();
    }

    fn getValue(self: *FromEventHarness, _: ?void) anyerror!?i32 {
        if (!self.subscription_logged and self.emitter.listenerCount() > 0) {
            self.subscription_logged = true;
            self.active_handler_id = self.next_handler_id;
            self.next_handler_id += 1;
            self.log.log("subscribed handler {d}", .{self.active_handler_id.?});
        }
        if (self.value) |value| {
            self.log.log("compute value {d}", .{value});
        } else {
            self.log.log("compute value undefined", .{});
        }
        return self.value;
    }

    fn setValue(self: *FromEventHarness, new_value: ?i32) void {
        self.value = new_value;
        self.emitter.fire({}) catch @panic("from event harness fire failed");
        self.syncSubscription();
    }

    fn syncSubscription(self: *FromEventHarness) void {
        if (self.emitter.listenerCount() == 0 and self.subscription_logged) {
            self.subscription_logged = false;
            const id = self.active_handler_id.?;
            self.active_handler_id = null;
            self.log.log("unsubscribed handler {d}", .{id});
        }
    }
};

fn logOptionalI32(log: *Log, comptime prefix: []const u8, value: ?i32) void {
    if (value) |unwrapped| {
        log.log(prefix ++ " {d}", .{unwrapped});
    } else {
        log.log(prefix ++ " undefined", .{});
    }
}

test "observables from event: Handle undefined" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    var harness = FromEventHarness.init(allocator, &log);
    defer harness.deinit();
    const observable_instance = try ob.observableFromEvent(void, ?i32, allocator, &harness.emitter, &harness, FromEventHarness.getValue, null);
    defer observable_instance.destroy();

    const Ctx = struct {
        log: *Log,
        handle: ob.Observable(?i32),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            _ = reader.read(?i32, context.handle);
            logOptionalI32(context.log, "autorun, value:", reader.read(?i32, context.handle));
        }
    };
    var ctx = Ctx{ .log = &log, .handle = observable_instance.observable() };

    harness.setValue(null);

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "subscribed handler 0",
        "compute value undefined",
        "autorun, value: undefined",
    });

    harness.setValue(1);

    try expectEntries(&log, &.{
        "compute value 1",
        "autorun, value: 1",
    });

    autorun_disposable.dispose();
    harness.syncSubscription();

    try expectEntries(&log, &.{"unsubscribed handler 0"});
}

test "observables from event: basic" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    var harness = FromEventHarness.init(allocator, &log);
    defer harness.deinit();
    const observable_instance = try ob.observableFromEvent(void, ?i32, allocator, &harness.emitter, &harness, FromEventHarness.getValue, null);
    defer observable_instance.destroy();

    const should_read_observable = try ob.observableValue(bool, void, allocator, "shouldReadObservable", true, null);
    defer should_read_observable.destroy();

    const Ctx = struct {
        log: *Log,
        handle: ob.Observable(?i32),
        should_read_observable: *ob.ObservableValue(bool, void),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            if (reader.read(bool, context.should_read_observable.observable())) {
                _ = reader.read(?i32, context.handle);
                logOptionalI32(context.log, "autorun, should read: true, value:", reader.read(?i32, context.handle));
            } else {
                context.log.log("autorun, should read: false", .{});
            }
        }
    };
    var ctx = Ctx{
        .log = &log,
        .handle = observable_instance.observable(),
        .should_read_observable = should_read_observable,
    };

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "subscribed handler 0",
        "compute value 0",
        "autorun, should read: true, value: 0",
    });

    // Cached get
    logOptionalI32(&log, "get value:", observable_instance.get());
    try expectEntries(&log, &.{"get value: 0"});

    harness.setValue(1);
    // Trigger autorun, no unsub/sub
    try expectEntries(&log, &.{
        "compute value 1",
        "autorun, should read: true, value: 1",
    });

    // Unsubscribe when not read
    should_read_observable.set(false, null, null);
    harness.syncSubscription();
    try expectEntries(&log, &.{
        "autorun, should read: false",
        "unsubscribed handler 0",
    });

    should_read_observable.set(true, null, null);
    harness.syncSubscription();
    try expectEntries(&log, &.{
        "subscribed handler 1",
        "compute value 1",
        "autorun, should read: true, value: 1",
    });

    autorun_disposable.dispose();
    harness.syncSubscription();
    try expectEntries(&log, &.{"unsubscribed handler 1"});
}

test "observables from event: get without observers" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    var harness = FromEventHarness.init(allocator, &log);
    defer harness.deinit();
    const observable_instance = try ob.observableFromEvent(void, ?i32, allocator, &harness.emitter, &harness, FromEventHarness.getValue, null);
    defer observable_instance.destroy();

    try expectEntries(&log, &.{});

    logOptionalI32(&log, "get value:", observable_instance.get());
    // Not cached or subscribed
    try expectEntries(&log, &.{
        "compute value 0",
        "get value: 0",
    });

    logOptionalI32(&log, "get value:", observable_instance.get());
    // Still not cached or subscribed
    try expectEntries(&log, &.{
        "compute value 0",
        "get value: 0",
    });
}

test "observables from event: last observer removed while handling event" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    var harness = FromEventHarness.init(allocator, &log);
    defer harness.deinit();
    const observable_instance = try ob.observableFromEvent(void, ?i32, allocator, &harness.emitter, &harness, FromEventHarness.getValue, null);
    defer observable_instance.destroy();

    const FirstCtx = struct {
        handle: ob.Observable(?i32),
        first_value: ?i32 = null,
        first_observer: ?*ob.AutorunObserver(void) = null,

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.first_value = reader.read(?i32, context.handle);
            if (context.first_value != null and context.first_value.? == 1) {
                context.first_observer.?.dispose();
            }
        }
    };
    var first_ctx = FirstCtx{ .handle = observable_instance.observable() };
    const first_observer = try ob.autorun(allocator, &first_ctx, FirstCtx.run, null);
    defer first_observer.destroy();
    first_ctx.first_observer = first_observer;

    try std.testing.expectEqual(@as(?i32, 0), first_ctx.first_value);
    try expectEntries(&log, &.{
        "subscribed handler 0",
        "compute value 0",
    });

    harness.setValue(1);
    try std.testing.expectEqual(@as(?i32, 1), first_ctx.first_value);
    try expectEntries(&log, &.{
        "compute value 1",
        "unsubscribed handler 0",
    });

    const SecondCtx = struct {
        handle: ob.Observable(?i32),
        second_value: ?i32 = null,

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.second_value = reader.read(?i32, context.handle);
        }
    };
    var second_ctx = SecondCtx{ .handle = observable_instance.observable() };
    const second_observer = try ob.autorun(allocator, &second_ctx, SecondCtx.run, null);
    defer second_observer.destroy();

    try std.testing.expectEqual(@as(?i32, 1), second_ctx.second_value);
    try expectEntries(&log, &.{
        "subscribed handler 1",
        "compute value 1",
    });

    second_observer.dispose();
    harness.syncSubscription();
    try expectEntries(&log, &.{"unsubscribed handler 1"});
}

test "observables reading derived in transaction unsubscribes unnecessary observables" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const should_read_observable = try ob.observableValue(bool, void, allocator, "shouldReadMyObs1", true, null);
    defer should_read_observable.destroy();
    const my_obs1 = try LoggingObservableValue(i32).init(allocator, "myObs1", 0, &log);
    defer my_obs1.destroy();

    const Ctx = struct {
        log: *Log,
        should_read_observable: *ob.ObservableValue(bool, void),
        my_obs1: *LoggingObservableValue(i32),
        my_computed: ?*ob.Derived(i32, void, void) = null,

        fn compute(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            context.log.log("myComputed.recompute", .{});
            if (reader.read(bool, context.should_read_observable.observable())) {
                return reader.read(i32, context.my_obs1.observable());
            }
            return 1;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const value = reader.read(i32, context.my_computed.?.observable());
            context.log.log("myAutorun: {d}", .{value});
        }
    };
    var ctx = Ctx{
        .log = &log,
        .should_read_observable = should_read_observable,
        .my_obs1 = my_obs1,
    };
    const my_computed = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer my_computed.destroy();
    ctx.my_computed = my_computed;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "myComputed.recompute",
        "myObs1.firstObserverAdded",
        "myObs1.get",
        "myAutorun: 0",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_obs1.set(1, tx);
            try expectEntries(context.log, &.{"myObs1.set (value 1)"});

            context.should_read_observable.set(false, tx, null);
            try expectEntries(context.log, &.{});

            _ = context.my_computed.?.get();
            try expectEntries(context.log, &.{
                "myComputed.recompute",
                "myObs1.lastObserverRemoved",
            });
        }
    }.run);
    try expectEntries(&log, &.{"myAutorun: 1"});
}

test "observables avoid recomputation of deriveds that are no longer read" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_obs_should_read = try LoggingObservableValue(bool).init(allocator, "myObsShouldRead", true, &log);
    defer my_obs_should_read.destroy();
    const my_obs1 = try LoggingObservableValue(i32).init(allocator, "myObs1", 0, &log);
    defer my_obs1.destroy();

    const Ctx = struct {
        log: *Log,
        my_obs_should_read: *LoggingObservableValue(bool),
        my_obs1: *LoggingObservableValue(i32),
        my_computed1: ?*ob.Derived(i32, void, void) = null,

        fn compute1(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const my_obs1_val = reader.read(i32, context.my_obs1.observable());
            const result = @mod(my_obs1_val, 10);
            context.log.log("myComputed1(myObs1: {d}): Computed {d}", .{ my_obs1_val, result });
            return my_obs1_val;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const should_read = reader.read(bool, context.my_obs_should_read.observable());
            if (should_read) {
                const value = reader.read(i32, context.my_computed1.?.observable());
                context.log.log("myAutorun(shouldRead: true, myComputed1: {d}): run", .{value});
            } else {
                context.log.log("myAutorun(shouldRead: false): run", .{});
            }
        }
    };
    var ctx = Ctx{
        .log = &log,
        .my_obs_should_read = my_obs_should_read,
        .my_obs1 = my_obs1,
    };
    const my_computed1 = try ob.derived(i32, allocator, &ctx, Ctx.compute1, null);
    defer my_computed1.destroy();
    ctx.my_computed1 = my_computed1;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "myObsShouldRead.firstObserverAdded",
        "myObsShouldRead.get",
        "myObs1.firstObserverAdded",
        "myObs1.get",
        "myComputed1(myObs1: 0): Computed 0",
        "myAutorun(shouldRead: true, myComputed1: 0): run",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_obs_should_read.set(false, tx);
            context.my_obs1.set(1, tx);
            try expectEntries(context.log, &.{
                "myObsShouldRead.set (value false)",
                "myObs1.set (value 1)",
            });
        }
    }.run);
    // myComputed1 should not be recomputed here, even though its dependency
    // myObs1 changed!
    try expectEntries(&log, &.{
        "myObsShouldRead.get",
        "myAutorun(shouldRead: false): run",
        "myObs1.lastObserverRemoved",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_obs_should_read.set(true, tx);
            try expectEntries(context.log, &.{"myObsShouldRead.set (value true)"});
        }
    }.run);
    try expectEntries(&log, &.{
        "myObsShouldRead.get",
        "myObs1.firstObserverAdded",
        "myObs1.get",
        "myComputed1(myObs1: 1): Computed 1",
        "myAutorun(shouldRead: true, myComputed1: 1): run",
    });
}

test "observables autorun rerun on neutral change: autorun reruns on neutral observable double change" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try ob.observableValue(i32, void, allocator, "myObservable", 0, null);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *ob.ObservableValue(i32, void),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.log.log("myAutorun.run(myObservable: {d})", .{reader.read(i32, context.my_observable.observable())});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{"myAutorun.run(myObservable: 0)"});

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_observable.set(2, tx, null);
            try expectEntries(context.log, &.{});

            context.my_observable.set(0, tx, null);
            try expectEntries(context.log, &.{});
        }
    }.run);
    try expectEntries(&log, &.{"myAutorun.run(myObservable: 0)"});
}

test "observables autorun rerun on neutral change: autorun does not rerun on indirect neutral observable double change" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try ob.observableValue(i32, void, allocator, "myObservable", 0, null);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *ob.ObservableValue(i32, void),
        my_derived: ?*ob.Derived(i32, void, void) = null,

        fn compute(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value = reader.read(i32, context.my_observable.observable());
            context.log.log("myDerived.read(myObservable: {d})", .{value});
            return value;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.log.log("myAutorun.run(myDerived: {d})", .{reader.read(i32, context.my_derived.?.observable())});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };
    const my_derived = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer my_derived.destroy();
    ctx.my_derived = my_derived;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "myDerived.read(myObservable: 0)",
        "myAutorun.run(myDerived: 0)",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_observable.set(2, tx, null);
            try expectEntries(context.log, &.{});

            context.my_observable.set(0, tx, null);
            try expectEntries(context.log, &.{});
        }
    }.run);
    try expectEntries(&log, &.{"myDerived.read(myObservable: 0)"});
}

test "observables autorun rerun on neutral change: autorun reruns on indirect neutral observable double change when changes propagate" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try ob.observableValue(i32, void, allocator, "myObservable", 0, null);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *ob.ObservableValue(i32, void),
        my_derived: ?*ob.Derived(i32, void, void) = null,

        fn compute(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value = reader.read(i32, context.my_observable.observable());
            context.log.log("myDerived.read(myObservable: {d})", .{value});
            return value;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.log.log("myAutorun.run(myDerived: {d})", .{reader.read(i32, context.my_derived.?.observable())});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };
    const my_derived = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer my_derived.destroy();
    ctx.my_derived = my_derived;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "myDerived.read(myObservable: 0)",
        "myAutorun.run(myDerived: 0)",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_observable.set(2, tx, null);
            try expectEntries(context.log, &.{});

            // This marks the auto-run as changed.
            _ = context.my_derived.?.get();
            try expectEntries(context.log, &.{"myDerived.read(myObservable: 2)"});

            context.my_observable.set(0, tx, null);
            try expectEntries(context.log, &.{});
        }
    }.run);
    try expectEntries(&log, &.{
        "myDerived.read(myObservable: 0)",
        "myAutorun.run(myDerived: 0)",
    });
}

test "observables bug: fromObservableLight doesnt subscribe" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try LoggingObservableValue(i32).init(allocator, "myObservable", 0, &log);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *LoggingObservableValue(i32),
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const val = self.my_observable.observable().read(reader);
            self.log.log("myDerived.computed(myObservable2: {d})", .{val});
            return @mod(val, 10);
        }
        fn onEvent(self: *@This()) anyerror!void {
            self.log.log("event fired", .{});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };
    const my_derived = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer my_derived.destroy();

    log.log("event created", .{});
    var sub = try event.fromObservableLight(i32, allocator, my_derived.observable(), &ctx, Ctx.onEvent);
    defer sub.dispose();

    my_observable.set(1, null);

    try expectEntries(&log, &.{
        "event created",
        "myObservable.firstObserverAdded",
        "myObservable.get",
        "myDerived.computed(myObservable2: 0)",
        "myObservable.set (value 1)",
        "myObservable.get",
        "myDerived.computed(myObservable2: 1)",
        "event fired",
    });
}

test "observables bug: Event.fromObservable always should get events" {
    const allocator = std.testing.allocator;
    var emitter = event.Emitter(i32).init(allocator);
    defer emitter.deinit();
    var log = Log.init(allocator);
    defer log.deinit();

    const State = struct {
        i: i32 = 0,
        log: *Log,
        fn getValue(self: *@This(), _: ?i32) anyerror!i32 {
            return self.i;
        }
        fn onEvent(val: i32, self: *@This()) anyerror!void {
            self.log.log("event fired {d}", .{val});
        }
    };
    var state = State{ .log = &log };
    const obs = try ob.observableFromEvent(i32, i32, allocator, &emitter, &state, State.getValue, null);
    defer obs.destroy();

    state.i += 1;
    try emitter.fire(1);

    const evt2 = try event.fromObservable(i32, allocator, obs.observable(), null);
    defer evt2.destroy();
    const sub = try evt2.listenDisposable(&state, State.onEvent);
    defer sub.dispose();

    state.i += 1;
    try emitter.fire(2);
    try expectEntries(&log, &.{"event fired 2"});

    state.i += 1;
    try emitter.fire(3);
    try expectEntries(&log, &.{"event fired 3"});
}

test "observables self-disposing autorun" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const observable1 = try LoggingObservableValue(i32).init(allocator, "myObservable1", 0, &log);
    defer observable1.destroy();
    const my_observable2 = try LoggingObservableValue(i32).init(allocator, "myObservable2", 0, &log);
    defer my_observable2.destroy();
    const my_observable3 = try LoggingObservableValue(i32).init(allocator, "myObservable3", 0, &log);
    defer my_observable3.destroy();

    const Ctx = struct {
        log: *Log,
        observable1: *LoggingObservableValue(i32),
        my_observable2: *LoggingObservableValue(i32),
        my_observable3: *LoggingObservableValue(i32),
        autorun_observer: ?*ob.AutorunObserver(void) = null,

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            if (reader.read(i32, context.observable1.observable()) >= 2) {
                try expectEntries(context.log, &.{
                    "myObservable1.set (value 2)",
                    "myObservable1.get",
                });

                _ = reader.read(i32, context.my_observable2.observable());
                // First time this observable is read
                try expectEntries(context.log, &.{
                    "myObservable2.firstObserverAdded",
                    "myObservable2.get",
                });

                // Disposing removes all observers
                context.autorun_observer.?.dispose();
                try expectEntries(context.log, &.{
                    "myObservable1.lastObserverRemoved",
                    "myObservable2.lastObserverRemoved",
                });

                _ = reader.read(i32, context.my_observable3.observable());
                // This does not subscribe the observable, because the autorun
                // is disposed
                try expectEntries(context.log, &.{"myObservable3.get"});
            }
        }
    };
    var ctx = Ctx{
        .log = &log,
        .observable1 = observable1,
        .my_observable2 = my_observable2,
        .my_observable3 = my_observable3,
    };

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer autorun_disposable.destroy();
    ctx.autorun_observer = autorun_disposable;

    try expectEntries(&log, &.{
        "myObservable1.firstObserverAdded",
        "myObservable1.get",
    });

    observable1.set(1, null);
    try expectEntries(&log, &.{
        "myObservable1.set (value 1)",
        "myObservable1.get",
    });

    observable1.set(2, null);
    // See asserts in the autorun
    try expectEntries(&log, &.{});
}

test "observables changing observables in endUpdate" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable1 = try LoggingObservableValue(i32).init(allocator, "myObservable1", 0, &log);
    defer my_observable1.destroy();
    const my_observable2 = try LoggingObservableValue(i32).init(allocator, "myObservable2", 0, &log);
    defer my_observable2.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable1: *LoggingObservableValue(i32),
        my_observable2: *LoggingObservableValue(i32),
        my_derived1: ?*ob.Derived(i32, void, void) = null,
        my_derived2: ?*ob.Derived(i32, void, void) = null,

        fn computeDerived1(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value = reader.read(i32, context.my_observable1.observable());
            context.log.log("myDerived1.read(myObservable: {d})", .{value});
            return value;
        }

        fn computeDerived2(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value = reader.read(i32, context.my_observable2.observable());
            if (value == 1) {
                _ = reader.read(i32, context.my_derived1.?.observable());
            }
            context.log.log("myDerived2.read(myObservable: {d})", .{value});
            return value;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const derived1_value = reader.read(i32, context.my_derived1.?.observable());
            const derived2_value = reader.read(i32, context.my_derived2.?.observable());
            context.log.log("myAutorun.run(myDerived1: {d}, myDerived2: {d})", .{ derived1_value, derived2_value });
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable1 = my_observable1, .my_observable2 = my_observable2 };
    const my_derived1 = try ob.derived(i32, allocator, &ctx, Ctx.computeDerived1, null);
    defer my_derived1.destroy();
    ctx.my_derived1 = my_derived1;
    const my_derived2 = try ob.derived(i32, allocator, &ctx, Ctx.computeDerived2, null);
    defer my_derived2.destroy();
    ctx.my_derived2 = my_derived2;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_observable2.set(1, tx);
            // end update of this observable will trigger endUpdate of myDerived1
            // and the autorun will add myDerived2 as observer to myDerived1
            context.my_observable1.set(1, tx);
        }
    }.run);
}

test "observables set dependency in derived" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try LoggingObservableValue(i32).init(allocator, "myObservable", 0, &log);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *LoggingObservableValue(i32),
        my_computed: ?*ob.Derived(i32, void, void) = null,

        fn compute(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            var value = reader.read(i32, context.my_observable.observable());
            const orig_value = value;
            context.log.log("myComputed(myObservable: {d}): start computing", .{orig_value});
            if (@mod(value, 3) != 0) {
                value += 1;
                context.my_observable.set(value, null);
            }
            context.log.log("myComputed(myObservable: {d}): finished computing", .{orig_value});
            return value;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const value = reader.read(i32, context.my_computed.?.observable());
            context.log.log("myAutorun(myComputed: {d})", .{value});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };
    const my_computed = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer my_computed.destroy();
    ctx.my_computed = my_computed;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "myObservable.firstObserverAdded",
        "myObservable.get",
        "myComputed(myObservable: 0): start computing",
        "myComputed(myObservable: 0): finished computing",
        "myAutorun(myComputed: 0)",
    });

    my_observable.set(1, null);
    try expectEntries(&log, &.{
        "myObservable.set (value 1)",
        "myObservable.get",
        "myComputed(myObservable: 1): start computing",
        "myObservable.set (value 2)",
        "myComputed(myObservable: 1): finished computing",
        "myObservable.get",
        "myComputed(myObservable: 2): start computing",
        "myObservable.set (value 3)",
        "myComputed(myObservable: 2): finished computing",
        "myObservable.get",
        "myComputed(myObservable: 3): start computing",
        "myComputed(myObservable: 3): finished computing",
        "myAutorun(myComputed: 3)",
    });
}

test "observables set dependency in autorun" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try LoggingObservableValue(i32).init(allocator, "myObservable", 0, &log);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *LoggingObservableValue(i32),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const value = reader.read(i32, context.my_observable.observable());
            context.log.log("myAutorun(myObservable: {d}): start", .{value});
            if (value != 0 and value < 4) {
                context.my_observable.set(value + 1, null);
            }
            context.log.log("myAutorun(myObservable: {d}): end", .{value});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "myObservable.firstObserverAdded",
        "myObservable.get",
        "myAutorun(myObservable: 0): start",
        "myAutorun(myObservable: 0): end",
    });

    my_observable.set(1, null);
    try expectEntries(&log, &.{
        "myObservable.set (value 1)",
        "myObservable.get",
        "myAutorun(myObservable: 1): start",
        "myObservable.set (value 2)",
        "myAutorun(myObservable: 1): end",
        "myObservable.get",
        "myAutorun(myObservable: 2): start",
        "myObservable.set (value 3)",
        "myAutorun(myObservable: 2): end",
        "myObservable.get",
        "myAutorun(myObservable: 3): start",
        "myObservable.set (value 4)",
        "myAutorun(myObservable: 3): end",
        "myObservable.get",
        "myAutorun(myObservable: 4): start",
        "myAutorun(myObservable: 4): end",
    });
}

test "observables get in transaction between sets" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try LoggingObservableValue(i32).init(allocator, "myObservable", 0, &log);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *LoggingObservableValue(i32),
        my_derived1: ?*ob.Derived(i32, void, void) = null,
        my_derived2: ?*ob.Derived(i32, void, void) = null,

        fn computeDerived1(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value = reader.read(i32, context.my_observable.observable());
            context.log.log("myDerived1(myObservable: {d}): start computing", .{value});
            return value;
        }

        fn computeDerived2(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value = reader.read(i32, context.my_derived1.?.observable());
            context.log.log("myDerived2(myDerived1: {d}): start computing", .{value});
            return value;
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const value = reader.read(i32, context.my_derived2.?.observable());
            context.log.log("myAutorun(myDerived2: {d})", .{value});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };
    const my_derived1 = try ob.derived(i32, allocator, &ctx, Ctx.computeDerived1, null);
    defer my_derived1.destroy();
    ctx.my_derived1 = my_derived1;
    const my_derived2 = try ob.derived(i32, allocator, &ctx, Ctx.computeDerived2, null);
    defer my_derived2.destroy();
    ctx.my_derived2 = my_derived2;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "myObservable.firstObserverAdded",
        "myObservable.get",
        "myDerived1(myObservable: 0): start computing",
        "myDerived2(myDerived1: 0): start computing",
        "myAutorun(myDerived2: 0)",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_observable.set(1, tx);
            try expectEntries(context.log, &.{"myObservable.set (value 1)"});

            _ = context.my_derived2.?.get();
            try expectEntries(context.log, &.{
                "myObservable.get",
                "myDerived1(myObservable: 1): start computing",
                "myDerived2(myDerived1: 1): start computing",
            });

            context.my_observable.set(2, tx);
            try expectEntries(context.log, &.{"myObservable.set (value 2)"});
        }
    }.run);
    try expectEntries(&log, &.{
        "myObservable.get",
        "myDerived1(myObservable: 2): start computing",
        "myDerived2(myDerived1: 2): start computing",
        "myAutorun(myDerived2: 2)",
    });
}

test "observables bug: Dont reset states" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable1 = try LoggingObservableValue(i32).init(allocator, "myObservable1", 0, &log);
    defer my_observable1.destroy();
    const my_observable2 = try LoggingObservableValue(i32).init(allocator, "myObservable2", 0, &log);
    defer my_observable2.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable1: *LoggingObservableValue(i32),
        my_observable2: *LoggingObservableValue(i32),
        my_derived2: ?*ob.Derived(i32, void, void) = null,
        my_derived3: ?*ob.Derived([]const u8, void, void) = null,

        fn computeDerived2(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            const value = reader.read(i32, context.my_observable2.observable());
            context.log.log("myDerived2.computed(myObservable2: {d})", .{value});
            return @mod(value, 10);
        }

        fn computeDerived3(context: *@This(), reader: *ob.DerivedReader(void)) anyerror![]const u8 {
            const value1 = reader.read(i32, context.my_observable1.observable());
            const value2 = reader.read(i32, context.my_derived2.?.observable());
            context.log.log("myDerived3.computed(myDerived1: {d}, myDerived2: {d})", .{ value1, value2 });
            return context.log.format("{d} + {d}", .{ value1, value2 });
        }

        fn autorunRun(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const value = reader.read([]const u8, context.my_derived3.?.observable());
            context.log.log("myAutorun(myDerived3: {s})", .{value});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable1 = my_observable1, .my_observable2 = my_observable2 };
    const my_derived2 = try ob.derived(i32, allocator, &ctx, Ctx.computeDerived2, null);
    defer my_derived2.destroy();
    ctx.my_derived2 = my_derived2;
    const my_derived3 = try ob.derived([]const u8, allocator, &ctx, Ctx.computeDerived3, null);
    defer my_derived3.destroy();
    ctx.my_derived3 = my_derived3;

    const autorun_disposable = try ob.autorun(allocator, &ctx, Ctx.autorunRun, null);
    defer autorun_disposable.destroy();

    try expectEntries(&log, &.{
        "myObservable1.firstObserverAdded",
        "myObservable1.get",
        "myObservable2.firstObserverAdded",
        "myObservable2.get",
        "myDerived2.computed(myObservable2: 0)",
        "myDerived3.computed(myDerived1: 0, myDerived2: 0)",
        "myAutorun(myDerived3: 0 + 0)",
    });

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            // Mark myDerived 3 as stale
            context.my_observable1.set(1, tx);
            try expectEntries(context.log, &.{"myObservable1.set (value 1)"});

            // This is a non-change. myDerived3 should not be marked as
            // possibly-dependency-changed!
            context.my_observable2.set(10, tx);
            try expectEntries(context.log, &.{"myObservable2.set (value 10)"});
        }
    }.run);
    try expectEntries(&log, &.{
        "myObservable1.get",
        "myObservable2.get",
        "myDerived2.computed(myObservable2: 10)",
        "myDerived3.computed(myDerived1: 1, myDerived2: 0)",
        "myAutorun(myDerived3: 1 + 0)",
    });
}

test "observables bug: Add observable in endUpdate" {
    const allocator = std.testing.allocator;

    const my_observable1 = try ob.observableValue(i32, void, allocator, "myObservable1", 0, null);
    defer my_observable1.destroy();
    const my_observable2 = try ob.observableValue(i32, void, allocator, "myObservable2", 0, null);
    defer my_observable2.destroy();

    const voidEquality = struct {
        fn equals(_: void, _: void) bool {
            return true;
        }
    }.equals;

    const Ctx = struct {
        my_observable1: *ob.ObservableValue(i32, void),
        my_observable2: *ob.ObservableValue(i32, void),
        my_derived1: ?*ob.Derived(i32, void, void) = null,
        my_derived2: ?*ob.Derived(i32, void, void) = null,
        my_derived_a1: ?*ob.Derived(void, void, void) = null,

        fn computeDerived1(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            return reader.read(i32, context.my_observable1.observable());
        }

        fn computeDerived2(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            return reader.read(i32, context.my_observable2.observable());
        }

        fn computeDerivedA1(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!void {
            const d1 = reader.read(i32, context.my_derived1.?.observable());
            if (d1 == 1) {
                // This adds an observer while myDerived is still in update mode.
                // When myDerived exits update mode, the observer shouldn't
                // receive more endUpdate than beginUpdate calls.
                _ = reader.read(i32, context.my_derived2.?.observable());
            }
        }

        fn autorun1Run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            _ = reader.read(void, context.my_derived_a1.?.observable());
        }

        fn autorun2Run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            _ = reader.read(i32, context.my_derived2.?.observable());
        }
    };
    var ctx = Ctx{ .my_observable1 = my_observable1, .my_observable2 = my_observable2 };
    const my_derived1 = try ob.derived(i32, allocator, &ctx, Ctx.computeDerived1, null);
    defer my_derived1.destroy();
    ctx.my_derived1 = my_derived1;
    const my_derived2 = try ob.derived(i32, allocator, &ctx, Ctx.computeDerived2, null);
    defer my_derived2.destroy();
    ctx.my_derived2 = my_derived2;
    const my_derived_a1 = try ob.derivedOpts(void, allocator, .{ .equality = voidEquality }, &ctx, Ctx.computeDerivedA1, null);
    defer my_derived_a1.destroy();
    ctx.my_derived_a1 = my_derived_a1;

    const autorun1 = try ob.autorun(allocator, &ctx, Ctx.autorun1Run, null);
    defer autorun1.destroy();
    const autorun2 = try ob.autorun(allocator, &ctx, Ctx.autorun2Run, null);
    defer autorun2.destroy();

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_observable1.set(1, tx, null);
            context.my_observable2.set(1, tx, null);
        }
    }.run);
}

test "observables dont run autorun after dispose" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try LoggingObservableValue(i32).init(allocator, "myObservable", 0, &log);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *LoggingObservableValue(i32),
        autorun_observer: ?*ob.AutorunObserver(void) = null,

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const value = reader.read(i32, context.my_observable.observable());
            context.log.log("autorun, myObservable:{d}", .{value});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };

    const disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer disposable.destroy();
    ctx.autorun_observer = disposable;

    try ob.transaction(allocator, &ctx, null, struct {
        fn run(context: *Ctx, tx: ITransaction) anyerror!void {
            context.my_observable.set(1, tx);
            context.autorun_observer.?.dispose();
        }
    }.run);

    try expectEntries(&log, &.{
        "myObservable.firstObserverAdded",
        "myObservable.get",
        "autorun, myObservable:0",
        "myObservable.set (value 1)",
        "myObservable.lastObserverRemoved",
    });
}

const WaitStateKind = enum { initializing, ready, @"error" };
const WaitState = struct {
    state: WaitStateKind,

    // Upstream logs `JSON.stringify` for resolved states and `[object Object]`
    // when a state is set; the Zig test keeps the structural JSON form.
    pub fn format(self: WaitState, writer: anytype) !void {
        try writer.print("{{\"state\":\"{s}\"}}", .{@tagName(self.state)});
    }
};

fn waitStateIsReady(_: void, state: WaitState) bool {
    return state.state == .ready;
}

fn waitStateIsError(_: void, state: WaitState) bool {
    return state.state == .@"error";
}

test "observables waitForState: resolve" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try LoggingObservableValue(WaitState).init(allocator, "myObservable", .{ .state = .initializing }, &log);
    defer my_observable.destroy();

    var queue: windowDispatch.Queue = .{ .io = std.testing.io };
    const waiter = try ob.waitForStateWithError(WaitState, allocator, std.testing.io, my_observable.observable(), {}, waitStateIsReady, {}, waitStateIsError);
    defer waiter.destroy();

    const ResolveCtx = struct {
        log: *Log,

        fn onFulfilled(context: *@This(), _: *promise.Promise(WaitState), state: promise.PromiseResult(WaitState)) anyerror!void {
            switch (state) {
                .fulfilled => |value| context.log.log("resolved {f}", .{value}),
                else => {},
            }
        }
    };
    var resolve_ctx = ResolveCtx{ .log = &log };
    var subscription = try waiter.getPromise().then(&queue, &resolve_ctx, ResolveCtx.onFulfilled);
    defer subscription.dispose();

    try expectEntries(&log, &.{
        "myObservable.firstObserverAdded",
        "myObservable.get",
    });

    my_observable.set(.{ .state = .ready }, null);

    try expectEntries(&log, &.{
        "myObservable.set (value {\"state\":\"ready\"})",
        "myObservable.get",
        "myObservable.lastObserverRemoved",
    });

    _ = queue.dispatch(0);

    try expectEntries(&log, &.{"resolved {\"state\":\"ready\"}"});
}

test "observables waitForState: resolveImmediate" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try LoggingObservableValue(WaitState).init(allocator, "myObservable", .{ .state = .ready }, &log);
    defer my_observable.destroy();

    var queue: windowDispatch.Queue = .{ .io = std.testing.io };
    const waiter = try ob.waitForStateWithError(WaitState, allocator, std.testing.io, my_observable.observable(), {}, waitStateIsReady, {}, waitStateIsError);
    defer waiter.destroy();

    const ResolveCtx = struct {
        log: *Log,

        fn onFulfilled(context: *@This(), _: *promise.Promise(WaitState), state: promise.PromiseResult(WaitState)) anyerror!void {
            switch (state) {
                .fulfilled => |value| context.log.log("resolved {f}", .{value}),
                else => {},
            }
        }
    };
    var resolve_ctx = ResolveCtx{ .log = &log };
    var subscription = try waiter.getPromise().then(&queue, &resolve_ctx, ResolveCtx.onFulfilled);
    defer subscription.dispose();

    try expectEntries(&log, &.{
        "myObservable.firstObserverAdded",
        "myObservable.get",
        "myObservable.lastObserverRemoved",
    });

    my_observable.set(.{ .state = .@"error" }, null);

    try expectEntries(&log, &.{
        "myObservable.set (value {\"state\":\"error\"})",
    });

    _ = queue.dispatch(0);

    try expectEntries(&log, &.{"resolved {\"state\":\"ready\"}"});
}

test "observables waitForState: reject" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try LoggingObservableValue(WaitState).init(allocator, "myObservable", .{ .state = .initializing }, &log);
    defer my_observable.destroy();

    var queue: windowDispatch.Queue = .{ .io = std.testing.io };
    const waiter = try ob.waitForStateWithError(WaitState, allocator, std.testing.io, my_observable.observable(), {}, waitStateIsReady, {}, waitStateIsError);
    defer waiter.destroy();

    const RejectCtx = struct {
        log: *Log,
        waiter: *ob.WaitForState(WaitState),

        fn onRejected(context: *@This(), _: *promise.Promise(WaitState), _: promise.PromiseResult(WaitState)) anyerror!void {
            context.log.log("rejected {f}", .{context.waiter.failedState().?});
        }
    };
    var reject_ctx = RejectCtx{ .log = &log, .waiter = waiter };
    var subscription = try waiter.getPromise().catch_(&queue, &reject_ctx, RejectCtx.onRejected);
    defer subscription.dispose();

    try expectEntries(&log, &.{
        "myObservable.firstObserverAdded",
        "myObservable.get",
    });

    my_observable.set(.{ .state = .@"error" }, null);

    try expectEntries(&log, &.{
        "myObservable.set (value {\"state\":\"error\"})",
        "myObservable.get",
        "myObservable.lastObserverRemoved",
    });

    _ = queue.dispatch(0);

    try expectEntries(&log, &.{"rejected {\"state\":\"error\"}"});
}

const DisposableValue = struct {
    id: usize,
    log: *Log,
};

fn disposeDisposableValue(_: ?*anyopaque, _: Allocator, value: DisposableValue) void {
    value.log.log("disposed {d}", .{value.id});
}

test "observables waitForState: derived as lazy" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    var i: usize = 0;
    const Ctx = struct {
        log: *Log,
        i: *usize,

        fn compute(context: *@This(), _: *ob.DerivedReader(void)) anyerror!DisposableValue {
            const id = context.i.*;
            context.i.* += 1;
            context.log.log("myDerived {d}", .{id});
            return .{ .id = id, .log = context.log };
        }
    };
    var ctx = Ctx{ .log = &log, .i = &i };
    const d = try ob.derivedDisposable(DisposableValue, allocator, &ctx, Ctx.compute, disposeDisposableValue, null);
    defer d.destroy();

    _ = d.get();
    try expectEntries(&log, &.{ "myDerived 0", "disposed 0" });
    _ = d.get();
    try expectEntries(&log, &.{ "myDerived 1", "disposed 1" });

    // `d.keepObserved(store)` upstream; the Zig helper returns the keep-alive
    // observer which is disposed like the store entry.
    const keep_alive = try ob.keepObserved(DisposableValue, allocator, d.observable());
    defer keep_alive.destroy();
    try expectEntries(&log, &.{});
    _ = d.get();
    try expectEntries(&log, &.{"myDerived 2"});
    _ = d.get();
    try expectEntries(&log, &.{});

    keep_alive.dispose();

    try expectEntries(&log, &.{"disposed 2"});
}

const ObservableMessageChange = struct { message: []const u8 };

test "observables observableValue" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable1 = try ob.observableValue(i32, void, allocator, "myObservable1", 0, null);
    defer my_observable1.destroy();
    const my_observable2 = try ob.observableValue(i32, ObservableMessageChange, allocator, "myObservable2", 0, null);
    defer my_observable2.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable1: *ob.ObservableValue(i32, void),
        my_observable2: *ob.ObservableValue(i32, ObservableMessageChange),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const value1 = reader.read(i32, context.my_observable1.observable());
            const value2 = reader.read(i32, context.my_observable2.observable());
            context.log.log("autorun, myObservable1:{d}, myObservable2:{d}", .{ value1, value2 });
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable1 = my_observable1, .my_observable2 = my_observable2 };

    const disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer disposable.destroy();

    try expectEntries(&log, &.{"autorun, myObservable1:0, myObservable2:0"});

    // Doesn't trigger the autorun, because no delta was provided and the value
    // did not change
    my_observable1.set(0, null, null);

    try expectEntries(&log, &.{});

    // Triggers the autorun. The value did not change, but a delta value was
    // provided
    my_observable2.set(0, null, .{ .message = "change1" });

    try expectEntries(&log, &.{"autorun, myObservable1:0, myObservable2:0"});
}

var g_unexpected_error_log: ?*Log = null;

fn testUnexpectedErrorHandler(err: anyerror, message: []const u8) void {
    _ = message;
    if (g_unexpected_error_log) |log| log.log("error: {s}", .{@errorName(err)});
}

test "observables autorun error handling: immediate throw" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    deps.setUnexpectedErrorHandler(testUnexpectedErrorHandler);
    defer deps.setUnexpectedErrorHandler(null);
    g_unexpected_error_log = &log;
    defer g_unexpected_error_log = null;

    const my_observable = try LoggingObservableValue(i32).init(allocator, "myObservable", 0, &log);
    defer my_observable.destroy();

    const Ctx = struct {
        my_observable: *LoggingObservableValue(i32),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            _ = reader.read(i32, context.my_observable.observable());
            return error.foobar;
        }
    };
    var ctx = Ctx{ .my_observable = my_observable };

    const disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer disposable.destroy();

    try expectEntries(&log, &.{
        "myObservable.firstObserverAdded",
        "myObservable.get",
        "error: foobar",
    });

    my_observable.set(1, null);

    try expectEntries(&log, &.{
        "myObservable.set (value 1)",
        "myObservable.get",
        "error: foobar",
    });
}

test "observables autorun error handling: late throw" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    deps.setUnexpectedErrorHandler(testUnexpectedErrorHandler);
    defer deps.setUnexpectedErrorHandler(null);
    g_unexpected_error_log = &log;
    defer g_unexpected_error_log = null;

    const my_observable = try LoggingObservableValue(i32).init(allocator, "myObservable", 0, &log);
    defer my_observable.destroy();

    const Ctx = struct {
        my_observable: *LoggingObservableValue(i32),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            const value = reader.read(i32, context.my_observable.observable());
            if (value >= 1) {
                return error.foobar;
            }
        }
    };
    var ctx = Ctx{ .my_observable = my_observable };

    const disposable = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer disposable.destroy();

    try expectEntries(&log, &.{
        "myObservable.firstObserverAdded",
        "myObservable.get",
    });

    my_observable.set(1, null);

    try expectEntries(&log, &.{
        "myObservable.set (value 1)",
        "myObservable.get",
        "error: foobar",
    });

    my_observable.set(2, null);

    try expectEntries(&log, &.{
        "myObservable.set (value 2)",
        "myObservable.get",
        "error: foobar",
    });
}

test "observables recomputeInitiallyAndOnChange should work when a dependency sets an observable" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable = try LoggingObservableValue(i32).init(allocator, "myObservable", 0, &log);
    defer my_observable.destroy();

    const Ctx = struct {
        log: *Log,
        my_observable: *LoggingObservableValue(i32),
        should_update: bool = true,

        fn compute(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
            context.log.log("myDerived.computed start", .{});

            const value = reader.read(i32, context.my_observable.observable());

            if (context.should_update) {
                context.should_update = false;
                context.my_observable.set(1, null);
            }

            context.log.log("myDerived.computed end", .{});

            return value;
        }

        fn onValue(context: *anyopaque, value: i32) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.log.log("recomputeInitiallyAndOnChange, myDerived: {d}", .{value});
        }
    };
    var ctx = Ctx{ .log = &log, .my_observable = my_observable };

    const my_derived = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer my_derived.destroy();

    try expectEntries(&log, &.{});

    const keep_alive = try ob.recomputeInitiallyAndOnChange(i32, allocator, my_derived.observable(), Ctx.onValue, @ptrCast(&ctx));
    defer keep_alive.destroy();

    try expectEntries(&log, &.{
        "myDerived.computed start",
        "myObservable.firstObserverAdded",
        "myObservable.get",
        "myObservable.set (value 1)",
        "myDerived.computed end",
        "myDerived.computed start",
        "myObservable.get",
        "myDerived.computed end",
        "recomputeInitiallyAndOnChange, myDerived: 1",
    });

    _ = my_derived.get();
    try expectEntries(&log, &.{});
}

fn DerivedWithStore(comptime delayed: bool) type {
    return struct {
        const Holder = struct {
            allocator: Allocator,
            log: *Log,
            value: i32,
        };

        fn disposeHolder(holder: *Holder) void {
            holder.log.log("computed1: {d} disposed", .{holder.value});
            holder.allocator.destroy(holder);
        }

        const Ctx = struct {
            allocator: Allocator,
            log: *Log,
            observable1: *ob.ObservableValue(i32, void),

            fn compute(context: *@This(), reader: *ob.DerivedReader(void)) anyerror!i32 {
                const value = reader.read(i32, context.observable1.observable());
                context.log.log("computed {d}", .{value});
                const holder = try context.allocator.create(Holder);
                holder.* = .{ .allocator = context.allocator, .log = context.log, .value = value };
                const store = if (delayed) reader.delayedStore() else reader.store();
                store.add(lifecycle.IDisposable.from(Holder, holder, disposeHolder));
                return value;
            }
        };
    };
}

test "observables disposableStores: derived with store" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const observable1 = try ob.observableValue(i32, void, allocator, "myObservableValue1", 0, null);
    defer observable1.destroy();

    const Helper = DerivedWithStore(false);
    var ctx = Helper.Ctx{ .allocator = allocator, .log = &log, .observable1 = observable1 };

    const computed1 = try ob.derived(i32, allocator, &ctx, Helper.Ctx.compute, null);
    defer computed1.destroy();

    const AutorunCtx = struct {
        log: *Log,
        computed1: *ob.Derived(i32, void, void),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.log.log("a: {d}", .{reader.read(i32, context.computed1.observable())});
        }
    };
    var autorun_ctx = AutorunCtx{ .log = &log, .computed1 = computed1 };
    const a = try ob.autorun(allocator, &autorun_ctx, AutorunCtx.run, null);
    defer a.destroy();

    try expectEntries(&log, &.{ "computed 0", "a: 0" });

    observable1.set(1, null, null);

    try expectEntries(&log, &.{ "computed1: 0 disposed", "computed 1", "a: 1" });

    a.dispose();

    try expectEntries(&log, &.{"computed1: 1 disposed"});
}

test "observables disposableStores: derived with delayedStore" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const observable1 = try ob.observableValue(i32, void, allocator, "myObservableValue1", 0, null);
    defer observable1.destroy();

    const Helper = DerivedWithStore(true);
    var ctx = Helper.Ctx{ .allocator = allocator, .log = &log, .observable1 = observable1 };

    const computed1 = try ob.derived(i32, allocator, &ctx, Helper.Ctx.compute, null);
    defer computed1.destroy();

    const AutorunCtx = struct {
        log: *Log,
        computed1: *ob.Derived(i32, void, void),

        fn run(context: *@This(), reader: *ob.AutorunReader) anyerror!void {
            context.log.log("a: {d}", .{reader.read(i32, context.computed1.observable())});
        }
    };
    var autorun_ctx = AutorunCtx{ .log = &log, .computed1 = computed1 };
    const a = try ob.autorun(allocator, &autorun_ctx, AutorunCtx.run, null);
    defer a.destroy();

    try expectEntries(&log, &.{ "computed 0", "a: 0" });

    observable1.set(1, null, null);

    try expectEntries(&log, &.{ "computed 1", "computed1: 0 disposed", "a: 1" });

    a.dispose();

    try expectEntries(&log, &.{"computed1: 1 disposed"});
}

const DerivedChangeKey = enum { signal1, signal2Derived };

const DerivedChangeEntry = struct {
    key: DerivedChangeKey,
    message: []const u8,
};

/// Local stand-in for upstream `recordChanges({ signal1, signal2Derived })`.
const DerivedChangesTracker = struct {
    const Self = @This();
    const Summary = struct {
        allocator: Allocator,
        changes: std.array_list.Managed(DerivedChangeEntry),
    };

    allocator: Allocator,
    signal1: ob.Observable(void),
    signal2_derived: ob.Observable(void),

    fn createSummary(context: *anyopaque, previous: ?*const Summary) Summary {
        _ = previous;
        const self: *Self = @ptrCast(@alignCast(context));
        return .{
            .allocator = self.allocator,
            .changes = std.array_list.Managed(DerivedChangeEntry).init(self.allocator),
        };
    }

    fn handleChange(context: *anyopaque, change_context: ob.IChangeContext, summary: *Summary) anyerror!bool {
        const self: *Self = @ptrCast(@alignCast(context));
        if (change_context.didChange(self.signal1.erased)) {
            if (change_context.changeAs(SignalMessage)) |change| {
                try summary.changes.append(.{ .key = .signal1, .message = change.msg });
            }
        }
        if (change_context.didChange(self.signal2_derived.erased)) {
            if (change_context.changeAs([]const u8)) |change| {
                try summary.changes.append(.{ .key = .signal2Derived, .message = change.* });
            }
        }
        return true;
    }

    fn beforeUpdate(context: *anyopaque, reader: *const ob.IReader, summary: *Summary) anyerror!void {
        _ = summary;
        const self: *Self = @ptrCast(@alignCast(context));
        _ = reader.read(void, self.signal1);
        _ = reader.read(void, self.signal2_derived);
    }

    fn destroySummary(_: *anyopaque, summary: *Summary) void {
        summary.changes.deinit();
    }

    fn interface(self: *Self) ob.IChangeTracker(Summary) {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = ob.IChangeTracker(Summary).VTable{
        .create_change_summary = createSummary,
        .handle_change = handleChange,
        .before_update = beforeUpdate,
        .destroy_change_summary = destroySummary,
    };
};

/// Local stand-in for upstream `recordChanges({ signal2 })`: one tracked signal.
const SingleSignalTracker = struct {
    const Self = @This();
    const Summary = struct {
        allocator: Allocator,
        changes: std.array_list.Managed(SignalMessage),
    };

    allocator: Allocator,
    signal2: ob.Observable(void),

    fn createSummary(context: *anyopaque, previous: ?*const Summary) Summary {
        _ = previous;
        const self: *Self = @ptrCast(@alignCast(context));
        return .{
            .allocator = self.allocator,
            .changes = std.array_list.Managed(SignalMessage).init(self.allocator),
        };
    }

    fn handleChange(context: *anyopaque, change_context: ob.IChangeContext, summary: *Summary) anyerror!bool {
        const self: *Self = @ptrCast(@alignCast(context));
        if (change_context.didChange(self.signal2.erased)) {
            if (change_context.changeAs(SignalMessage)) |change| {
                try summary.changes.append(change.*);
            }
        }
        return true;
    }

    fn beforeUpdate(context: *anyopaque, reader: *const ob.IReader, summary: *Summary) anyerror!void {
        _ = summary;
        const self: *Self = @ptrCast(@alignCast(context));
        _ = reader.read(void, self.signal2);
    }

    fn destroySummary(_: *anyopaque, summary: *Summary) void {
        summary.changes.deinit();
    }

    fn interface(self: *Self) ob.IChangeTracker(Summary) {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = ob.IChangeTracker(Summary).VTable{
        .create_change_summary = createSummary,
        .handle_change = handleChange,
        .before_update = beforeUpdate,
        .destroy_change_summary = destroySummary,
    };
};

test "observables derivedHandleChanges with reportChanges" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();

    const signal1 = try ob.observableSignal(SignalMessage, allocator, "signal1", null);
    defer signal1.destroy();
    const signal2 = try ob.observableSignal(SignalMessage, allocator, "signal2", null);
    defer signal2.destroy();

    const Ctx = struct {
        log: *Log,
        signal2_derived: ?*ob.Derived(void, SingleSignalTracker.Summary, SignalMessage) = null,

        fn computeSignal2Derived(context: *@This(), reader: *ob.DerivedReader(SignalMessage), summary: *SingleSignalTracker.Summary) anyerror!void {
            for (summary.changes.items) |change| {
                reader.reportChange(.{ .msg = context.log.format("{s} (derived)", .{change.msg}) });
            }
        }

        fn computeCombined(context: *@This(), reader: *ob.DerivedReader([]const u8), summary: *DerivedChangesTracker.Summary) anyerror!void {
            var buffer: std.ArrayList(u8) = .empty;
            for (summary.changes.items, 0..) |entry, index| {
                if (index > 0) try buffer.appendSlice(context.log.arena.allocator(), ", ");
                try buffer.appendSlice(context.log.arena.allocator(), @tagName(entry.key));
                try buffer.appendSlice(context.log.arena.allocator(), ": ");
                try buffer.appendSlice(context.log.arena.allocator(), entry.message);
            }
            reader.reportChange(buffer.items);
        }

        fn onChange(context: *@This(), _: void, _: void, deltas: []const []const u8) anyerror!void {
            var buffer: std.ArrayList(u8) = .empty;
            try buffer.append(context.log.arena.allocator(), '[');
            for (deltas, 0..) |delta, index| {
                if (index > 0) try buffer.append(context.log.arena.allocator(), ',');
                try buffer.append(context.log.arena.allocator(), '"');
                try buffer.appendSlice(context.log.arena.allocator(), delta);
                try buffer.append(context.log.arena.allocator(), '"');
            }
            try buffer.append(context.log.arena.allocator(), ']');
            context.log.log("runOnChange {s}", .{buffer.items});
        }
    };
    var ctx = Ctx{ .log = &log };

    var single_tracker = SingleSignalTracker{ .allocator = allocator, .signal2 = signal2.observable() };
    const signal2_derived = try ob.derivedHandleChanges(
        void,
        SingleSignalTracker.Summary,
        SignalMessage,
        allocator,
        .{},
        single_tracker.interface(),
        &ctx,
        Ctx.computeSignal2Derived,
        null,
    );
    defer signal2_derived.destroy();
    ctx.signal2_derived = signal2_derived;

    var tracker = DerivedChangesTracker{
        .allocator = allocator,
        .signal1 = signal1.observable(),
        .signal2_derived = signal2_derived.observable(),
    };
    const d = try ob.derivedHandleChanges(
        void,
        DerivedChangesTracker.Summary,
        []const u8,
        allocator,
        .{},
        tracker.interface(),
        &ctx,
        Ctx.computeCombined,
        null,
    );
    defer d.destroy();

    const run_on_change = try ob.runOnChange(void, []const u8, allocator, d.observable(), &ctx, Ctx.onChange);
    defer run_on_change.destroy();

    try expectEntries(&log, &.{});

    const TransactionCtx = struct {
        signal1: *ob.ObservableSignal(SignalMessage),
        signal2: *ob.ObservableSignal(SignalMessage),

        fn run(context: *@This(), tx: ITransaction) anyerror!void {
            context.signal1.trigger(tx, .{ .msg = "foo" });
            context.signal2.trigger(tx, .{ .msg = "bar" });
        }
    };
    var transaction_ctx = TransactionCtx{ .signal1 = signal1, .signal2 = signal2 };
    try ob.transaction(allocator, &transaction_ctx, null, TransactionCtx.run);

    try expectEntries(&log, &.{
        "runOnChange [\"signal1: foo, signal2Derived: bar (derived)\"]",
    });

    const SecondTransactionCtx = struct {
        signal2: *ob.ObservableSignal(SignalMessage),

        fn run(context: *@This(), tx: ITransaction) anyerror!void {
            context.signal2.trigger(tx, .{ .msg = "baz" });
        }
    };
    var second_transaction_ctx = SecondTransactionCtx{ .signal2 = signal2 };
    try ob.transaction(allocator, &second_transaction_ctx, null, SecondTransactionCtx.run);

    try expectEntries(&log, &.{
        "runOnChange [\"signal2Derived: baz (derived)\"]",
    });
}

// Adaptation: upstream keys are strings and its Map accepts objects. The Zig
// `PerKeyedAutorun` uses `std.AutoHashMapUnmanaged`, which cannot hash slices,
// so the tests key by enum and log `@tagName(key)`.
const KeyedItemId = enum { a, b };
const KeyedItem = struct { id: KeyedItemId, v: i32 };

const KeyedItemAutorunMode = enum { named_value, key_value, bare_value };

/// Per-key autorun added to a keyed item's store.
const KeyedItemAutorun = struct {
    allocator: Allocator,
    log: *Log,
    key: KeyedItemId,
    value: ob.Observable(*const KeyedItem),
    mode: KeyedItemAutorunMode,
    observer: *ob.AutorunObserver(void) = undefined,

    fn run(self: *@This(), reader: *ob.AutorunReader) anyerror!void {
        const item = reader.read(*const KeyedItem, self.value);
        switch (self.mode) {
            .named_value => self.log.log("autorun({s}): v={d}", .{ @tagName(self.key), item.v }),
            .key_value => self.log.log("{s}={d}", .{ @tagName(self.key), item.v }),
            .bare_value => self.log.log("v={d}", .{item.v}),
        }
    }
};

fn destroyKeyedItemAutorun(self: *KeyedItemAutorun) void {
    self.observer.destroy();
    self.allocator.destroy(self);
}

const KeyedItemDispose = struct {
    allocator: Allocator,
    log: *Log,
    key: KeyedItemId,

    fn dispose(self: *@This()) void {
        self.log.log("dispose({s})", .{@tagName(self.key)});
        self.allocator.destroy(self);
    }
};

fn newKeyedItem(allocator: Allocator, id: KeyedItemId, v: i32) !*const KeyedItem {
    const item = try allocator.create(KeyedItem);
    item.* = .{ .id = id, .v = v };
    return item;
}

test "observables autorunPerKeyedItem: runs setup once per key, fires per-key observable on in-place value change, disposes on removal" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const items = try ob.observableValue([]const *const KeyedItem, void, allocator, "items", &.{}, null);
    defer items.destroy();

    const Ctx = struct {
        allocator: Allocator,
        log: *Log,

        fn keyFn(_: *@This(), item: *const KeyedItem) KeyedItemId {
            return item.id;
        }

        fn setup(self: *@This(), key: KeyedItemId, value: ob.Observable(*const KeyedItem), store: *lifecycle.DisposableStore) anyerror!void {
            self.log.log("setup({s})", .{@tagName(key)});
            const key_dispose = try self.allocator.create(KeyedItemDispose);
            key_dispose.* = .{ .allocator = self.allocator, .log = self.log, .key = key };
            store.add(lifecycle.IDisposable.from(KeyedItemDispose, key_dispose, KeyedItemDispose.dispose));

            const holder = try self.allocator.create(KeyedItemAutorun);
            holder.* = .{
                .allocator = self.allocator,
                .log = self.log,
                .key = key,
                .value = value,
                .mode = .named_value,
            };
            holder.observer = try ob.autorun(self.allocator, holder, KeyedItemAutorun.run, null);
            store.add(lifecycle.IDisposable.from(KeyedItemAutorun, holder, destroyKeyedItemAutorun));
        }
    };
    var ctx = Ctx{ .allocator = allocator, .log = &log };

    var per_keyed: ?*ob.PerKeyedAutorun(*const KeyedItem, KeyedItemId) = try ob.autorunPerKeyedItem(*const KeyedItem, KeyedItemId, allocator, items.observable(), &ctx, Ctx.keyFn, Ctx.setup, null);
    defer if (per_keyed) |keyed| keyed.destroy();

    try expectEntries(&log, &.{});

    const a1 = try newKeyedItem(arena.allocator(), .a, 1);
    const b1 = try newKeyedItem(arena.allocator(), .b, 1);
    const first = [_]*const KeyedItem{ a1, b1 };
    items.set(&first, null, null);
    try expectEntries(&log, &.{
        "setup(a)",
        "autorun(a): v=1",
        "setup(b)",
        "autorun(b): v=1",
    });

    // In-place value change on `a` (same key, new immutable object) -> its
    // per-key observable fires. `b` is also a new object literal here, so its
    // observable fires too: identity comparison, not deep-equality.
    const a2 = try newKeyedItem(arena.allocator(), .a, 2);
    const b2 = try newKeyedItem(arena.allocator(), .b, 1);
    const second = [_]*const KeyedItem{ a2, b2 };
    items.set(&second, null, null);
    try expectEntries(&log, &.{
        "autorun(a): v=2",
        "autorun(b): v=1",
    });

    // Remove `a`: its store is disposed; `b` survives (its observable also
    // fires because the new array contains a fresh object literal for `b`).
    const b3 = try newKeyedItem(arena.allocator(), .b, 1);
    const third = [_]*const KeyedItem{b3};
    items.set(&third, null, null);
    try expectEntries(&log, &.{
        "dispose(a)",
        "autorun(b): v=1",
    });

    // Add `a` back: setup runs again from scratch. `b` fires once more because
    // the new array literal contains a fresh `b` object.
    const b4 = try newKeyedItem(arena.allocator(), .b, 1);
    const a9 = try newKeyedItem(arena.allocator(), .a, 9);
    const fourth = [_]*const KeyedItem{ b4, a9 };
    items.set(&fourth, null, null);
    try expectEntries(&log, &.{
        "autorun(b): v=1",
        "setup(a)",
        "autorun(a): v=9",
    });

    // Disposing the autorun disposes all remaining per-key stores.
    per_keyed.?.destroy();
    per_keyed = null;
    const remaining = log.getAndClearEntries();
    std.mem.sort([]const u8, @constCast(remaining), {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);
    try std.testing.expectEqual(@as(usize, 2), remaining.len);
    try std.testing.expectEqualStrings("dispose(a)", remaining[0]);
    try std.testing.expectEqualStrings("dispose(b)", remaining[1]);
}

test "observables autorunPerKeyedItem: batches per-key value updates atomically across one items change" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const items = try ob.observableValue([]const *const KeyedItem, void, allocator, "items", &.{}, null);
    defer items.destroy();

    const Ctx = struct {
        allocator: Allocator,
        log: *Log,

        fn keyFn(_: *@This(), item: *const KeyedItem) KeyedItemId {
            return item.id;
        }

        fn setup(self: *@This(), key: KeyedItemId, value: ob.Observable(*const KeyedItem), store: *lifecycle.DisposableStore) anyerror!void {
            const holder = try self.allocator.create(KeyedItemAutorun);
            holder.* = .{
                .allocator = self.allocator,
                .log = self.log,
                .key = key,
                .value = value,
                .mode = .key_value,
            };
            holder.observer = try ob.autorun(self.allocator, holder, KeyedItemAutorun.run, null);
            store.add(lifecycle.IDisposable.from(KeyedItemAutorun, holder, destroyKeyedItemAutorun));
        }
    };
    var ctx = Ctx{ .allocator = allocator, .log = &log };

    const a0 = try newKeyedItem(arena.allocator(), .a, 0);
    const b0 = try newKeyedItem(arena.allocator(), .b, 0);
    const initial = [_]*const KeyedItem{ a0, b0 };
    items.set(&initial, null, null);

    const per_keyed = try ob.autorunPerKeyedItem(*const KeyedItem, KeyedItemId, allocator, items.observable(), &ctx, Ctx.keyFn, Ctx.setup, null);
    defer per_keyed.destroy();
    try expectEntries(&log, &.{ "a=0", "b=0" });

    // Single upstream change updates both keys; per-key autoruns each fire once
    // with the post-change values.
    const a1 = try newKeyedItem(arena.allocator(), .a, 1);
    const b2 = try newKeyedItem(arena.allocator(), .b, 2);
    const changed = [_]*const KeyedItem{ a1, b2 };
    items.set(&changed, null, null);
    try expectEntries(&log, &.{ "a=1", "b=2" });
}

test "observables autorunPerKeyedItem: does not fire per-key observable when same item identity is reused" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const a = try newKeyedItem(arena.allocator(), .a, 1);
    const initial = [_]*const KeyedItem{a};
    const items = try ob.observableValue([]const *const KeyedItem, void, allocator, "items", &initial, null);
    defer items.destroy();

    const Ctx = struct {
        allocator: Allocator,
        log: *Log,

        fn keyFn(_: *@This(), item: *const KeyedItem) KeyedItemId {
            return item.id;
        }

        fn setup(self: *@This(), key: KeyedItemId, value: ob.Observable(*const KeyedItem), store: *lifecycle.DisposableStore) anyerror!void {
            _ = key;
            const holder = try self.allocator.create(KeyedItemAutorun);
            holder.* = .{
                .allocator = self.allocator,
                .log = self.log,
                .key = .a,
                .value = value,
                .mode = .bare_value,
            };
            holder.observer = try ob.autorun(self.allocator, holder, KeyedItemAutorun.run, null);
            store.add(lifecycle.IDisposable.from(KeyedItemAutorun, holder, destroyKeyedItemAutorun));
        }
    };
    var ctx = Ctx{ .allocator = allocator, .log = &log };

    const per_keyed = try ob.autorunPerKeyedItem(*const KeyedItem, KeyedItemId, allocator, items.observable(), &ctx, Ctx.keyFn, Ctx.setup, null);
    defer per_keyed.destroy();
    try expectEntries(&log, &.{"v=1"});

    // Same array shape, same item identity -> no value change, no autorun fire.
    const same = [_]*const KeyedItem{a};
    items.set(&same, null, null);
    try expectEntries(&log, &.{});
}

const TurnPartId = enum { p1, p2 };
const TurnPart = struct { id: TurnPartId, content: []const u8 };
const ActiveTurn = struct { id: []const u8, parts: []const *const TurnPart };
const SessionState = struct { active: ?*const ActiveTurn = null };

const TurnPartAutorun = struct {
    allocator: Allocator,
    log: *Log,
    part_id: TurnPartId,
    value: ob.Observable(*const TurnPart),
    observer: *ob.AutorunObserver(void) = undefined,

    fn run(self: *@This(), reader: *ob.AutorunReader) anyerror!void {
        const part = reader.read(*const TurnPart, self.value);
        self.log.log("{s}={d}", .{ @tagName(self.part_id), part.content.len });
    }
};

fn destroyTurnPartAutorun(self: *TurnPartAutorun) void {
    self.observer.destroy();
    self.allocator.destroy(self);
}

test "observables autorunPerKeyedItem: per-key setup fires when items derived through observableFromEvent chain updates" {
    const allocator = std.testing.allocator;
    var log = Log.init(allocator);
    defer log.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const Harness = struct {
        state: ?SessionState = null,

        fn getState(self: *@This(), _: ?SessionState) anyerror!?SessionState {
            return self.state;
        }
    };
    var harness = Harness{};
    var emitter = event.Emitter(SessionState).init(allocator);
    defer emitter.deinit();

    const session_state = try ob.observableFromEvent(SessionState, ?SessionState, allocator, &emitter, &harness, Harness.getState, null);
    defer session_state.destroy();

    const Ctx = struct {
        allocator: Allocator,
        log: *Log,
        session_state: *ob.FromEventObservable(SessionState, ?SessionState),
        turn: ?*ob.Derived(?*const ActiveTurn, void, void) = null,
        parts: ?*ob.Derived([]const *const TurnPart, void, void) = null,

        fn computeTurn(self: *@This(), reader: *ob.DerivedReader(void)) anyerror!?*const ActiveTurn {
            const state = reader.read(?SessionState, self.session_state.observable()) orelse return null;
            return state.active;
        }

        fn computeParts(self: *@This(), reader: *ob.DerivedReader(void)) anyerror![]const *const TurnPart {
            const turn = reader.read(?*const ActiveTurn, self.turn.?.observable());
            return if (turn) |active| active.parts else &.{};
        }

        fn keyFn(_: *@This(), part: *const TurnPart) TurnPartId {
            return part.id;
        }

        fn setup(self: *@This(), key: TurnPartId, value: ob.Observable(*const TurnPart), store: *lifecycle.DisposableStore) anyerror!void {
            self.log.log("setup({s})", .{@tagName(key)});
            const holder = try self.allocator.create(TurnPartAutorun);
            holder.* = .{
                .allocator = self.allocator,
                .log = self.log,
                .part_id = key,
                .value = value,
            };
            holder.observer = try ob.autorun(self.allocator, holder, TurnPartAutorun.run, null);
            store.add(lifecycle.IDisposable.from(TurnPartAutorun, holder, destroyTurnPartAutorun));
        }
    };
    var ctx = Ctx{ .allocator = allocator, .log = &log, .session_state = session_state };

    const turn = try ob.derived(?*const ActiveTurn, allocator, &ctx, Ctx.computeTurn, null);
    defer turn.destroy();
    ctx.turn = turn;
    const parts = try ob.derived([]const *const TurnPart, allocator, &ctx, Ctx.computeParts, null);
    defer parts.destroy();
    ctx.parts = parts;

    const per_keyed = try ob.autorunPerKeyedItem(*const TurnPart, TurnPartId, allocator, parts.observable(), &ctx, Ctx.keyFn, Ctx.setup, null);
    defer per_keyed.destroy();

    try expectEntries(&log, &.{});

    const makeTurn = struct {
        fn call(arena_allocator: Allocator, id: []const u8, part_ids: []const TurnPartId, contents: []const []const u8) !*const ActiveTurn {
            const parts_slice = try arena_allocator.alloc(*const TurnPart, part_ids.len);
            for (part_ids, contents, 0..) |part_id, content, index| {
                const part = try arena_allocator.create(TurnPart);
                part.* = .{ .id = part_id, .content = content };
                parts_slice[index] = part;
            }
            const turn_value = try arena_allocator.create(ActiveTurn);
            turn_value.* = .{ .id = id, .parts = parts_slice };
            return turn_value;
        }
    }.call;

    // First state with one part — same shape as a turn starting with content.
    const state1 = SessionState{ .active = try makeTurn(arena.allocator(), "t1", &.{.p1}, &.{"hello"}) };
    harness.state = state1;
    try emitter.fire(state1);
    try expectEntries(&log, &.{ "setup(p1)", "p1=5" });

    // Append more content to p1.
    const state2 = SessionState{ .active = try makeTurn(arena.allocator(), "t1", &.{.p1}, &.{"hello world"}) };
    harness.state = state2;
    try emitter.fire(state2);
    try expectEntries(&log, &.{"p1=11"});

    // Add a new part p2. p1 also fires because the new array literal allocates
    // a fresh object for it (identity differs even though content is the same).
    const state3 = SessionState{ .active = try makeTurn(arena.allocator(), "t1", &.{ .p1, .p2 }, &.{ "hello world", "reasoning" }) };
    harness.state = state3;
    try emitter.fire(state3);
    try expectEntries(&log, &.{ "p1=11", "setup(p2)", "p2=9" });
}

// Skipped upstream tests (see the per-case reasons):
//
// Skipped: `prevent invalid usage / reading outside of compute function / derived`
// and `... / autorun` — the Zig readers panic when used outside their compute
// function (`@panic` in `ensureReaderValid`/`ensureNoRunning`), and Zig has no
// in-process `assert.throws`/panic catching. The upstream tests only assert that
// a misuse throws, so they cannot be expressed without a subprocess panic test.
//
// Skipped: `prevent invalid usage / catches cyclic dependencies` — upstream
// marks this test `test.skip`; the Zig implementation reports the cycle through
// `onBugIndicatingError` but the test is disabled at the pinned commit.

test "observables observableReducer: main" {
    const allocator = std.testing.allocator;
    var disp_store = lifecycle.DisposableStore.init(allocator);
    defer disp_store.deinit();
    var log = Log.init(allocator);
    defer log.deinit();

    const my_observable1 = try ob.observableValue(i32, i32, allocator, "myObservable1", 5, null);
    defer my_observable1.destroy();
    const my_observable2 = try ob.observableValue(i32, i32, allocator, "myObservable2", 9, null);
    defer my_observable2.destroy();

    const SumEntries = struct {
        myObservable1: ob.Observable(i32),
        myObservable2: ob.Observable(i32),
    };
    const sum_tracker = try ob.recordChanges(SumEntries, i32, allocator, .{
        .myObservable1 = my_observable1.observable(),
        .myObservable2 = my_observable2.observable(),
    });
    defer sum_tracker.destroy();

    const ReducerCtx = struct {
        log: *Log,
        obs1: *ob.ObservableValue(i32, i32),
        obs2: *ob.ObservableValue(i32, i32),

        fn initial(self: *@This()) i32 {
            self.log.log("createInitial", .{});
            return self.obs1.get() + self.obs2.get();
        }
        fn disposeFinal(self: *@This(), value: i32) void {
            self.log.log("disposeFinal {d}", .{value});
        }
        fn update(
            self: *@This(),
            reader: *ob.DerivedReader(i32),
            previous_value: i32,
            summary_ptr: **ob.RecordChangesSummary(SumEntries, i32),
        ) anyerror!i32 {
            const summary = summary_ptr.*;
            var out: std.Io.Writer.Allocating = .init(self.log.arena.allocator());
            const writer = &out.writer;
            try writer.writeAll("update {\"changes\":[");
            for (summary.changes.items, 0..) |item, idx| {
                if (idx > 0) try writer.writeByte(',');
                try writer.print("{{\"key\":\"{s}\",\"change\":{?d}}}", .{ item.key, item.change });
            }
            try writer.print("],\"myObservable1\":{d},\"myObservable2\":{d}}}", .{
                summary.value(i32, "myObservable1").?,
                summary.value(i32, "myObservable2").?,
            });
            self.log.log("{s}", .{out.written()});
            var delta: i32 = 0;
            for (summary.changes.items) |item| {
                delta += item.change.?;
            }
            reader.reportChange(delta);
            const result_value = previous_value + delta;
            self.log.log("update -> {d}", .{result_value});
            return result_value;
        }
    };
    var reducer_ctx = ReducerCtx{ .log = &log, .obs1 = my_observable1, .obs2 = my_observable2 };
    const sum = try ob.observableReducer(
        i32,
        *ob.RecordChangesSummary(SumEntries, i32),
        i32,
        allocator,
        &reducer_ctx,
        .{},
        ReducerCtx.initial,
        ReducerCtx.update,
        ReducerCtx.disposeFinal,
        sum_tracker.handle(),
        null,
    );
    defer sum.destroy();

    try expectEntries(&log, &.{});

    const AutorunEntries = struct {
        sum: ob.Observable(i32),
    };
    const ar_tracker = try ob.recordChanges(AutorunEntries, i32, allocator, .{
        .sum = sum.observable(),
    });
    defer ar_tracker.destroy();

    const ArCtx = struct {
        log: *Log,
        fn run(
            self: *@This(),
            _: *ob.AutorunReader,
            summary_ptr: **ob.RecordChangesSummary(AutorunEntries, i32),
            _: *lifecycle.DisposableStore,
        ) anyerror!void {
            const summary = summary_ptr.*;
            var out: std.Io.Writer.Allocating = .init(self.log.arena.allocator());
            const writer = &out.writer;
            try writer.writeAll("autorun {\"changes\":[");
            for (summary.changes.items, 0..) |item, idx| {
                if (idx > 0) try writer.writeByte(',');
                try writer.print("{{\"key\":\"{s}\",\"change\":{?d}}}", .{ item.key, item.change });
            }
            try writer.print("],\"sum\":{d}}}", .{summary.value(i32, "sum").?});
            self.log.log("{s}", .{out.written()});
        }
    };
    var ar_ctx = ArCtx{ .log = &log };
    const stored_ar = try ob.autorunWithStoreHandleChanges(
        *ob.RecordChangesSummary(AutorunEntries, i32),
        allocator,
        .{},
        ar_tracker.handle(),
        &ar_ctx,
        ArCtx.run,
    );
    const StoreHelper = struct {
        fn destroyStored(target: *ob.StoredAutorun(*ob.RecordChangesSummary(AutorunEntries, i32))) void {
            target.destroy();
        }
    };
    disp_store.add(lifecycle.IDisposable.from(
        ob.StoredAutorun(*ob.RecordChangesSummary(AutorunEntries, i32)),
        stored_ar,
        StoreHelper.destroyStored,
    ));

    try expectEntries(&log, &.{
        "createInitial",
        "update {\"changes\":[],\"myObservable1\":5,\"myObservable2\":9}",
        "update -> 14",
        "autorun {\"changes\":[],\"sum\":14}",
    });

    const Tx1 = struct {
        obs1: *ob.ObservableValue(i32, i32),
        obs2: *ob.ObservableValue(i32, i32),
        fn run(self: *@This(), tx: ITransaction) !void {
            self.obs1.set(self.obs1.get() + 1, tx, 1);
            self.obs2.set(self.obs2.get() + 3, tx, 3);
        }
    };
    var tx1 = Tx1{ .obs1 = my_observable1, .obs2 = my_observable2 };
    try ob.transaction(allocator, &tx1, null, Tx1.run);

    try expectEntries(&log, &.{
        "update {\"changes\":[{\"key\":\"myObservable1\",\"change\":1},{\"key\":\"myObservable2\",\"change\":3}],\"myObservable1\":6,\"myObservable2\":12}",
        "update -> 18",
        "autorun {\"changes\":[{\"key\":\"sum\",\"change\":4}],\"sum\":18}",
    });

    const Tx2 = struct {
        obs1: *ob.ObservableValue(i32, i32),
        obs2: *ob.ObservableValue(i32, i32),
        sum: @TypeOf(sum),
        log: *Log,
        fn run(self: *@This(), tx: ITransaction) !void {
            self.obs1.set(self.obs1.get() + 1, tx, 1);
            const s = self.sum.observable().get();
            self.log.log("sum.get() {d}", .{s});
            self.obs2.set(self.obs2.get() + 3, tx, 3);
        }
    };
    var tx2 = Tx2{ .obs1 = my_observable1, .obs2 = my_observable2, .sum = sum, .log = &log };
    try ob.transaction(allocator, &tx2, null, Tx2.run);

    try expectEntries(&log, &.{
        "update {\"changes\":[{\"key\":\"myObservable1\",\"change\":1}],\"myObservable1\":7,\"myObservable2\":12}",
        "update -> 19",
        "sum.get() 19",
        "update {\"changes\":[{\"key\":\"myObservable2\",\"change\":3}],\"myObservable1\":7,\"myObservable2\":15}",
        "update -> 22",
        "autorun {\"changes\":[{\"key\":\"sum\",\"change\":1}],\"sum\":22}",
    });

    disp_store.dispose();

    try expectEntries(&log, &.{"disposeFinal 22"});
}

test "observables regression: globalTransaction joins reentrant calls during finish" {
    const allocator = std.testing.allocator;
    const obs1 = try ob.observableValue(i32, void, allocator, "obs1", 0, null);
    defer obs1.destroy();
    const obs2 = try ob.observableValue(i32, void, allocator, "obs2", 0, null);
    defer obs2.destroy();

    const State = struct {
        allocator: Allocator,
        obs1: *ob.ObservableValue(i32, void),
        obs2: *ob.ObservableValue(i32, void),
        triggered_reentrant: bool = false,
        obs2_runs: usize = 0,
        fn onObs1(self: *@This(), reader: *ob.AutorunReader) !void {
            const v = self.obs1.observable().read(reader);
            if (v == 1 and !self.triggered_reentrant) {
                self.triggered_reentrant = true;
                try ob.globalTransaction(self.allocator, self, struct {
                    fn inner(ctx: *@TypeOf(self.*), tx: ITransaction) !void {
                        ctx.obs2.set(1, tx, null);
                        ctx.obs2.set(2, tx, null);
                    }
                }.inner);
            }
        }
        fn onObs2(self: *@This(), reader: *ob.AutorunReader) !void {
            _ = self.obs2.observable().read(reader);
            self.obs2_runs += 1;
        }
    };
    var state = State{ .allocator = allocator, .obs1 = obs1, .obs2 = obs2 };
    const ar1 = try ob.autorun(allocator, &state, State.onObs1, null);
    defer ar1.destroy();
    const ar2 = try ob.autorun(allocator, &state, State.onObs2, null);
    defer ar2.destroy();

    try ob.globalTransaction(allocator, &state, struct {
        fn outer(ctx: *State, tx: ITransaction) !void {
            ctx.obs1.set(1, tx, null);
        }
    }.outer);
    try std.testing.expectEqual(@as(usize, 2), state.obs2_runs);
    try std.testing.expectEqual(@as(i32, 2), obs2.get());
}

test "observables regression: strictEqualsValue for strings vs sameStorageValue disposal" {
    const allocator = std.testing.allocator;
    const Disposer = struct {
        fn freeStr(_: ?*anyopaque, a: Allocator, val: []const u8) void {
            a.free(val);
        }
    };
    const s1 = try allocator.dupe(u8, "same");
    const val = try ob.disposableObservableValue([]const u8, i32, allocator, "str", s1, Disposer.freeStr, null);
    defer val.destroy();

    var changes: usize = 0;
    const Ctx = struct {
        val: *ob.ObservableValue([]const u8, i32),
        changes: *usize,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            _ = self.val.observable().read(reader);
            self.changes.* += 1;
        }
    };
    var ctx = Ctx{ .val = val, .changes = &changes };
    const ar = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer ar.destroy();
    try std.testing.expectEqual(@as(usize, 1), changes);

    // Distinct buffer with equal content suppresses update when change == null.
    const s2 = try allocator.dupe(u8, "same");
    defer allocator.free(s2);
    val.set(s2, null, null);
    try std.testing.expectEqual(@as(usize, 1), changes);

    // With explicit change reason, distinct equal buffer is adopted and old buffer is freed.
    const s3 = try allocator.dupe(u8, "same");
    val.set(s3, null, 42);
    try std.testing.expectEqual(@as(usize, 2), changes);
}

test "observables regression: autorunDelta, autorunWithStore, PerKeyedAutorun.dispose, registerAutorunSelfDisposable" {
    const allocator = std.testing.allocator;
    const v = try ob.observableValue(i32, void, allocator, "v", 0, null);
    defer v.destroy();

    var delta_sum: i32 = 0;
    const DeltaCtx = struct {
        sum: *i32,
        fn onDelta(self: *@This(), last: ?i32, new: i32) !void {
            if (last) |l| self.sum.* += new - l;
        }
    };
    var dctx = DeltaCtx{ .sum = &delta_sum };
    const delta_ar = try ob.autorunDelta(i32, allocator, v.observable(), &dctx, DeltaCtx.onDelta);
    defer delta_ar.destroy();

    const StoreCtx = struct {
        v: *ob.ObservableValue(i32, void),
        runs: usize = 0,
        fn run(self: *@This(), reader: *ob.AutorunReader, store: *lifecycle.DisposableStore) !void {
            _ = self.v.observable().read(reader);
            self.runs += 1;
            const buf = try allocator.create(i32);
            const H = struct {
                fn free(ptr: *i32) void {
                    allocator.destroy(ptr);
                }
            };
            store.add(lifecycle.IDisposable.from(i32, buf, H.free));
        }
    };
    var sctx = StoreCtx{ .v = v };
    const stored = try ob.autorunWithStore(allocator, &sctx, StoreCtx.run);
    defer stored.destroy();

    v.set(1, null, null);
    v.set(2, null, null);
    v.set(3, null, null);
    try std.testing.expectEqual(@as(i32, 3), delta_sum);
    try std.testing.expectEqual(@as(usize, 4), sctx.runs);
    stored.dispose();

    // PerKeyedAutorun.dispose releases per-key stores before destroy().
    const items = try ob.observableValue([]const i32, void, allocator, "items", &.{ 1, 2 }, null);
    defer items.destroy();
    var keyed_disposals: usize = 0;
    const KeyedCtx = struct {
        disposals: *usize,
        fn key(_: *@This(), item: i32) i32 {
            return item;
        }
        fn setup(self: *@This(), _: i32, _: ob.Observable(i32), store: *lifecycle.DisposableStore) !void {
            store.add(lifecycle.IDisposable.from(usize, self.disposals, struct {
                fn d(count: *usize) void {
                    count.* += 1;
                }
            }.d));
        }
    };
    var kctx = KeyedCtx{ .disposals = &keyed_disposals };
    const keyed = try ob.autorunPerKeyedItem(i32, i32, allocator, items.observable(), &kctx, KeyedCtx.key, KeyedCtx.setup, null);
    defer keyed.destroy();
    keyed.dispose();
    try std.testing.expectEqual(@as(usize, 2), keyed_disposals);

    // registerAutorunSelfDisposable: sync first-run dispose and later-run dispose.
    var disp_store = lifecycle.DisposableStore.init(allocator);
    defer disp_store.deinit();
    var sync_runs: usize = 0;
    try ob.registerAutorunSelfDisposable(&disp_store, &sync_runs, struct {
        fn run(runs: *usize, reader: *ob.AutorunReader) !void {
            runs.* += 1;
            reader.dispose();
        }
    }.run, null);
    try std.testing.expectEqual(@as(usize, 1), sync_runs);
    try std.testing.expectEqual(@as(usize, 0), disp_store.size());

    const LaterCtx = struct {
        v: *ob.ObservableValue(i32, void),
        runs: usize = 0,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            self.runs += 1;
            if (self.v.observable().read(reader) >= 5) reader.dispose();
        }
    };
    var lctx = LaterCtx{ .v = v };
    try ob.registerAutorunSelfDisposable(&disp_store, &lctx, LaterCtx.run, null);
    try std.testing.expectEqual(@as(usize, 1), disp_store.size());
    v.set(5, null, null);
    try std.testing.expectEqual(@as(usize, 2), lctx.runs);
    try std.testing.expectEqual(@as(usize, 0), disp_store.size());
}

test "observables regression: cross-type batchEventsGlobally, getTransaction fallback, dispose_value, reportChanges" {
    const allocator = std.testing.allocator;
    var e1 = event.Emitter(i32).init(allocator);
    defer e1.deinit();
    var e2 = event.Emitter(bool).init(allocator);
    defer e2.deinit();

    const H = struct {
        val1: i32 = 0,
        val2: bool = false,
        runs: usize = 0,
        fn get1(self: *@This(), _: ?i32) !i32 {
            return self.val1;
        }
        fn get2(self: *@This(), _: ?bool) !bool {
            return self.val2;
        }
        fn getTx(_: ?*anyopaque) ?ITransaction {
            return null;
        }
    };
    var h = H{};
    const o1 = try ob.observableFromEventOpts(i32, i32, allocator, .{ .get_transaction = H.getTx }, &e1, &h, H.get1, null);
    defer o1.destroy();
    const o2 = try ob.observableFromEvent(bool, bool, allocator, &e2, &h, H.get2, null);
    defer o2.destroy();

    const ArCtx = struct {
        o1: ob.Observable(i32),
        o2: ob.Observable(bool),
        runs: *usize,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            _ = self.o1.read(reader);
            _ = self.o2.read(reader);
            self.runs.* += 1;
        }
    };
    var ar_ctx = ArCtx{ .o1 = o1.observable(), .o2 = o2.observable(), .runs = &h.runs };
    const ar = try ob.autorun(allocator, &ar_ctx, ArCtx.run, null);
    defer ar.destroy();
    try std.testing.expectEqual(@as(usize, 1), h.runs);

    const BatchCtx = struct {
        h: *H,
        e1: *event.Emitter(i32),
        e2: *event.Emitter(bool),
        fn run(ctx: *@This(), tx: ITransaction) !void {
            try ob.batchEventsGlobally(tx, ctx, struct {
                fn batch(b: *@TypeOf(ctx.*)) !void {
                    b.h.val1 = 10;
                    try b.e1.fire(10);
                    b.h.val2 = true;
                    try b.e2.fire(true);
                }
            }.batch);
        }
    };
    var batch_ctx = BatchCtx{ .h = &h, .e1 = &e1, .e2 = &e2 };
    try ob.transaction(allocator, &batch_ctx, null, BatchCtx.run);
    try std.testing.expectEqual(@as(usize, 2), h.runs);

    // Verify dispose_value frees unchanged new_value and replaced old_value without leaking.
    var str_emitter = event.Emitter([]const u8).init(allocator);
    defer str_emitter.deinit();
    const StrH = struct {
        allocator: Allocator,
        text: []const u8 = "a",
        fn get(self: *@This(), _: ?[]const u8) ![]const u8 {
            return self.allocator.dupe(u8, self.text);
        }
        fn free(_: ?*anyopaque, a: Allocator, v: []const u8) void {
            a.free(v);
        }
    };
    var sh = StrH{ .allocator = allocator };
    const so = try ob.observableFromEventOpts([]const u8, []const u8, allocator, .{
        .dispose_value = StrH.free,
    }, &str_emitter, &sh, StrH.get, null);
    defer so.destroy();
    const keep_s = try ob.keepObserved([]const u8, allocator, so.observable());
    defer keep_s.destroy();
    so.observable().reportChanges();
    try std.testing.expectEqualStrings("a", so.observable().get());
    try str_emitter.fire("a"); // unchanged: new_value must be disposed
    sh.text = "b";
    try str_emitter.fire("b"); // changed: old_value must be disposed
    try std.testing.expectEqualStrings("b", so.observable().get());
}

test "observables regression: changeTracker records null changes and rejects reserved changes key" {
    const allocator = std.testing.allocator;
    const v = try ob.observableValue(i32, i32, allocator, "v", 0, null);
    defer v.destroy();

    const Entries = struct { v: ob.Observable(i32) };
    const tracker = try ob.recordChanges(Entries, i32, allocator, .{ .v = v.observable() });
    defer tracker.destroy();

    var recorded: usize = 0;
    const Ctx = struct {
        recorded: *usize,
        fn run(self: *@This(), _: *ob.AutorunReader, summary_ptr: **ob.RecordChangesSummary(Entries, i32)) !void {
            self.recorded.* = summary_ptr.*.changes.items.len;
        }
    };
    var ctx = Ctx{ .recorded = &recorded };
    const ar = try ob.autorunHandleChanges(*ob.RecordChangesSummary(Entries, i32), allocator, .{}, tracker.handle(), &ctx, Ctx.run);
    defer ar.destroy();

    v.set(1, null, null);
    try std.testing.expectEqual(@as(usize, 1), recorded);

    const BadEntries = struct { changes: ob.Observable(i32) };
    const bad = try ob.recordChanges(BadEntries, i32, allocator, .{ .changes = v.observable() });
    defer bad.destroy();
    var mutable_summary = bad.handle().createChangeSummary(null);
    defer bad.handle().destroyChangeSummary(&mutable_summary);
    var dummy_reader_ctx: u8 = 0;
    const dummy_reader = ob.IReader{
        .context = &dummy_reader_ctx,
        .vtable = &.{ .read_observable = struct {
            fn read(_: *anyopaque, _: ErasedObservable, _: *anyopaque) void {}
        }.read },
    };
    try std.testing.expectError(error.BugIndicatingError, bad.handle().beforeUpdate(&dummy_reader, &mutable_summary));
}

test "observables regression: ObservableMap and ObservableSet preserve insertion order and notify" {
    const allocator = std.testing.allocator;
    const map = try ob.ObservableMap([]const u8, []const u8).init(allocator);
    defer map.destroy();
    const set = try ob.ObservableSet(i32).init(allocator);
    defer set.destroy();

    var notifications: usize = 0;
    const Ctx = struct {
        map: *ob.ObservableMap([]const u8, []const u8),
        set: *ob.ObservableSet(i32),
        notifications: *usize,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            _ = self.map.observable().read(reader);
            _ = self.set.observable().read(reader);
            self.notifications.* += 1;
        }
    };
    var ctx = Ctx{ .map = map, .set = set, .notifications = &notifications };
    const ar = try ob.autorun(allocator, &ctx, Ctx.run, null);
    defer ar.destroy();
    try std.testing.expectEqual(@as(usize, 1), notifications);

    try map.set("b", "1", null);
    try map.set("a", "2", null);
    try map.set("c", "3", null);
    const same_val = try allocator.dupe(u8, "2");
    defer allocator.free(same_val);
    try map.set("a", same_val, null); // suppressed by strictEqualsValue
    try std.testing.expectEqual(@as(usize, 4), notifications);
    try std.testing.expect(map.delete("a", null));
    try std.testing.expectEqualStrings("b", map.keys()[0]);
    try std.testing.expectEqualStrings("c", map.keys()[1]);

    try set.add(30, null);
    try set.add(10, null);
    try set.add(20, null);
    try set.add(10, null); // suppressed
    try std.testing.expectEqualSlices(i32, &.{ 30, 10, 20 }, set.keys());
}

test "observables regression: ObservableLazyPromise, ObservableResolvedPromise, ObservablePromise.getResolvedValue" {
    const allocator = std.testing.allocator;
    var queue: windowDispatch.Queue = .{ .io = std.testing.io };

    const shared = try promise.Promise(i32).init(allocator, std.testing.io, .{});
    const op = try ob.ObservablePromise(i32).init(allocator, std.testing.io, &queue, shared);
    defer op.destroy();
    // Pending resolvedValue returns null without panicking.
    try std.testing.expectEqual(@as(?i32, null), op.getResolvedValue().get());

    const LazyCtx = struct {
        fail: bool,
        fn compute(self: *@This()) !i32 {
            if (self.fail) return error.Boom;
            return 99;
        }
    };
    var lazy_ctx = LazyCtx{ .fail = false };
    const lazy_p = try ob.ObservableLazyPromise(i32).init(allocator, std.testing.io, &queue, &lazy_ctx, LazyCtx.compute);
    defer lazy_p.destroy();
    try std.testing.expectEqual(@as(?ob.PromiseResult(i32), null), lazy_p.getCachedResult().get());
    _ = try lazy_p.getPromise();
    // Ensure background task settles and queue delivers.
    while (lazy_p.getCachedResult().get() == null) {
        _ = queue.dispatch(0);
    }
    try std.testing.expectEqual(@as(i32, 99), lazy_p.getCachedResult().get().?.fulfilled);

    // ObservableResolvedPromise handles rejection and resets is_resolving.
    var err_log = Log.init(allocator);
    defer err_log.deinit();
    deps.setUnexpectedErrorHandler(testUnexpectedErrorHandler);
    defer deps.setUnexpectedErrorHandler(null);
    g_unexpected_error_log = &err_log;
    defer g_unexpected_error_log = null;

    const rej_shared = try promise.Promise(i32).init(allocator, std.testing.io, .{});
    const rej_op = try ob.ObservablePromise(i32).init(allocator, std.testing.io, &queue, rej_shared);
    defer rej_op.destroy();
    const src = try ob.observableValue(*ob.ObservablePromise(i32), void, allocator, "src", rej_op, null);
    defer src.destroy();
    var disp_store = lifecycle.DisposableStore.init(allocator);
    defer disp_store.deinit();
    const resolved = try ob.ObservableResolvedPromise(i32).init(allocator, src.observable(), 7, &disp_store);
    try std.testing.expect(resolved.getIsResolving().get());
    _ = rej_shared.reject(error.Boom);
    _ = queue.dispatch(0);
    try std.testing.expect(!resolved.getIsResolving().get());
    try std.testing.expectEqual(@as(i32, 7), resolved.getLastResolved().get());
    try expectEntries(&err_log, &.{"error: Boom"});
}

test "observables regression: derivedWithCancellationToken and waitForState already-matched + cancelled" {
    const allocator = std.testing.allocator;
    const dep = try ob.observableValue(i32, void, allocator, "dep", 1, null);
    defer dep.destroy();

    const CancelCtx = struct {
        dep: ob.Observable(i32),
        tokens: std.array_list.Managed(cancellation.CancellationToken),
        fn compute(self: *@This(), reader: *ob.IReader, token: cancellation.CancellationToken) !i32 {
            try self.tokens.append(token);
            return self.dep.read(reader) * 10;
        }
    };
    var cctx = CancelCtx{
        .dep = dep.observable(),
        .tokens = std.array_list.Managed(cancellation.CancellationToken).init(allocator),
    };
    defer cctx.tokens.deinit();
    const d = try ob.derivedWithCancellationToken(i32, allocator, &cctx, CancelCtx.compute, null);
    defer d.destroy();
    const keep = try ob.keepObserved(i32, allocator, d.observable());
    defer keep.destroy();

    try std.testing.expectEqual(@as(i32, 10), d.get());
    try std.testing.expect(!cctx.tokens.items[0].isCancellationRequested());
    dep.set(2, null, null);
    try std.testing.expectEqual(@as(i32, 20), d.get());
    try std.testing.expect(cctx.tokens.items[0].isCancellationRequested());
    try std.testing.expect(!cctx.tokens.items[1].isCancellationRequested());

    // waitForState: already-matched predicate wins over already-cancelled token.
    var cts = try cancellation.CancellationTokenSource.init(allocator);
    defer cts.deinit();
    cts.cancel();
    const waiter = try ob.waitForStateCancelable(
        i32,
        allocator,
        std.testing.io,
        dep.observable(),
        {},
        struct {
            fn pred(_: void, val: i32) bool {
                return val == 2;
            }
        }.pred,
        {},
        struct {
            fn isErr(_: void, _: i32) bool {
                return false;
            }
        }.isErr,
        try cts.token(),
    );
    defer waiter.destroy();
    try std.testing.expect(waiter.isSettled());
    try std.testing.expect(!waiter.isRejected());
}

test "observables regression: debounced delay=0, debouncedObservable2, KeepAlive null ctx, mapObservableArrayCached strings & unobserved" {
    const allocator = std.testing.allocator;
    var now_ms: i64 = 0;
    const ClockFn = struct {
        fn now(ctx: ?*anyopaque) i64 {
            const ptr: *i64 = @ptrCast(@alignCast(ctx.?));
            return ptr.*;
        }
    };
    const clock = ob.Clock{ .context = &now_ms, .now_fn = ClockFn.now };
    const src = try ob.observableValue(i32, void, allocator, "src", 0, null);
    defer src.destroy();

    const DelayCtx = struct {
        fn delay(_: ?*anyopaque, _: ?i32, new_val: i32) u64 {
            return if (new_val == 99) 0 else 100;
        }
    };
    const deb = try ob.DebouncedObservable(i32).init(allocator, std.testing.io, src.observable(), 100, null, DelayCtx.delay, clock, null);
    defer deb.destroy();
    const keep_deb = try ob.keepObserved(i32, allocator, deb.observable());
    defer keep_deb.destroy();

    src.set(1, null, null);
    try std.testing.expect(deb.hasPending());
    src.set(99, null, null); // delay == 0 must cancel pending timer
    try std.testing.expect(!deb.hasPending());
    try std.testing.expectEqual(@as(i32, 99), deb.observable().get());
    now_ms = 200;
    try std.testing.expect(!deb.tick(now_ms));

    // debouncedObservable2 debounces initial value and resets on last observer removed.
    const deb2 = try ob.debouncedObservable2(i32, allocator, std.testing.io, src.observable(), 50, clock, null);
    defer deb2.destroy();
    const keep_deb2 = try ob.keepObserved(?i32, allocator, deb2.observable());
    try std.testing.expectEqual(@as(?i32, null), deb2.observable().get());
    now_ms = 250;
    try std.testing.expect(deb2.tick(now_ms));
    try std.testing.expectEqual(@as(?i32, 99), deb2.observable().get());
    keep_deb2.destroy();
    const keep_deb2_again = try ob.keepObserved(?i32, allocator, deb2.observable());
    defer keep_deb2_again.destroy();
    try std.testing.expectEqual(@as(?i32, null), deb2.observable().get());

    // KeepAliveObserver with null handle_value_context.
    const keep_null = try ob.recomputeInitiallyAndOnChange(i32, allocator, src.observable(), struct {
        fn onVal(_: *anyopaque, _: i32) void {}
    }.onVal, null);
    defer keep_null.destroy();

    // mapObservableArrayCached with []const u8 keys and unobserved get().
    const arr = try ob.observableValue([]const []const u8, void, allocator, "arr", &.{ "a", "b" }, null);
    defer arr.destroy();
    const mapped = try ob.mapObservableArrayCached(
        []const u8,
        usize,
        []const u8,
        allocator,
        null,
        arr.observable(),
        {},
        struct {
            fn map(_: void, item: []const u8, _: *lifecycle.DisposableStore) !usize {
                return item.len;
            }
        }.map,
        {},
        struct {
            fn key(_: void, item: []const u8) []const u8 {
                return item;
            }
        }.key,
        null,
    );
    defer mapped.destroy();
    try std.testing.expectEqual(@as(usize, 2), mapped.get().len);
    try std.testing.expectEqual(@as(usize, 2), mapped.get().len);
}

test "observables regression: ValueWithChangeEventFromObservable Derived coalescing & TotalTrueTime.fireWhenTimeIncreasedBy" {
    const allocator = std.testing.allocator;
    const valueWithChangeEvent = @import("../../../common/observableInternal/utils/valueWithChangeEvent.zig");
    const experimentalTime = @import("../../../common/observableInternal/experimental/time.zig");

    const v1 = try ob.observableValue(i32, void, allocator, "v1", 1, null);
    defer v1.destroy();
    const v2 = try ob.observableValue(i32, void, allocator, "v2", 2, null);
    defer v2.destroy();

    const SumCtx = struct {
        v1: ob.Observable(i32),
        v2: ob.Observable(i32),
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i32 {
            return self.v1.read(reader) + self.v2.read(reader);
        }
    };
    var sctx = SumCtx{ .v1 = v1.observable(), .v2 = v2.observable() };
    const sum_derived = try ob.derived(i32, allocator, &sctx, SumCtx.compute, null);
    defer sum_derived.destroy();

    const vwce = try valueWithChangeEvent.ValueWithChangeEventFromObservable(i32).init(allocator, sum_derived.observable());
    defer vwce.destroy();
    const lazy_obs = try valueWithChangeEvent.observableFromValueWithChangeEvent(i32, allocator, null, vwce.interface());
    defer lazy_obs.destroy();

    var fire_count: usize = 0;
    const sub = try vwce.onDidChange(&fire_count, struct {
        fn changed(c: *usize) !void {
            c.* += 1;
        }
    }.changed);
    defer sub.dispose();

    const TxCtx = struct {
        v1: *ob.ObservableValue(i32, void),
        v2: *ob.ObservableValue(i32, void),
        fn run(self: *@This(), tx: ITransaction) !void {
            self.v1.set(10, tx, null);
            self.v2.set(20, tx, null);
        }
    };
    var tx_ctx = TxCtx{ .v1 = v1, .v2 = v2 };
    try ob.transaction(allocator, &tx_ctx, null, TxCtx.run);
    try std.testing.expectEqual(@as(usize, 1), fire_count);
    try std.testing.expectEqual(@as(i32, 30), lazy_obs.get());

    // TotalTrueTime.fireWhenTimeIncreasedBy across toggles.
    var now_ms: i64 = 0;
    const ClockFn = struct {
        fn now(ctx: ?*anyopaque) i64 {
            const ptr: *i64 = @ptrCast(@alignCast(ctx.?));
            return ptr.*;
        }
    };
    const flag = try ob.observableValue(bool, void, allocator, "flag", false, null);
    defer flag.destroy();
    const ttt = try experimentalTime.TotalTrueTime.init(allocator, std.testing.io, flag.observable(), .{
        .context = &now_ms,
        .now_fn = ClockFn.now,
    });
    defer ttt.destroy();
    var fired_time: usize = 0;
    const fwt = try ttt.fireWhenTimeIncreasedBy(100, &fired_time, struct {
        fn cb(c: *usize) void {
            c.* += 1;
        }
    }.cb);
    defer fwt.destroy();

    now_ms = 10;
    flag.set(true, null, null);
    now_ms = 50; // 40ms accumulated
    flag.set(false, null, null);
    try std.testing.expectEqual(@as(usize, 0), fired_time);
    now_ms = 200;
    flag.set(true, null, null);
    now_ms = 260; // +60ms = 100ms total
    try std.testing.expect(fwt.tick(now_ms));
    try std.testing.expectEqual(@as(usize, 1), fired_time);
}

test "regression: reentrant destroy of AutorunObserver and registerAutorunSelfDisposable" {
    const allocator = std.testing.allocator;

    // 1. Direct destroy() called from inside autorun on update.
    {
        const v = try ob.observableValue(i32, void, allocator, "v", 0, null);
        defer v.destroy();

        const Ctx = struct {
            v: *ob.ObservableValue(i32, void),
            ar: ?*ob.AutorunObserver(void) = null,
            runs: usize = 0,
            fn run(self: *@This(), reader: *ob.AutorunReader) !void {
                const val = reader.read(i32, self.v.observable());
                self.runs += 1;
                if (val == 1) {
                    self.ar.?.destroy();
                    self.ar = null;
                }
            }
        };
        var ctx = Ctx{ .v = v };
        ctx.ar = try ob.autorun(allocator, &ctx, Ctx.run, null);
        v.set(1, null, null);
        v.set(2, null, null);
        try std.testing.expectEqual(@as(usize, 2), ctx.runs);
        try std.testing.expect(ctx.ar == null);
    }

    // 2. Disposing the owning DisposableStore of registerAutorunSelfDisposable from inside its run callback.
    {
        const v = try ob.observableValue(i32, void, allocator, "v", 0, null);
        defer v.destroy();

        var store = lifecycle.DisposableStore.init(allocator);
        defer store.deinit();

        const Ctx = struct {
            v: *ob.ObservableValue(i32, void),
            store: *lifecycle.DisposableStore,
            runs: usize = 0,
            fn run(self: *@This(), reader: *ob.AutorunReader) !void {
                const val = reader.read(i32, self.v.observable());
                self.runs += 1;
                if (val == 1) {
                    self.store.clear();
                }
            }
        };
        var ctx = Ctx{ .v = v, .store = &store };
        try ob.registerAutorunSelfDisposable(&store, &ctx, Ctx.run, null);
        v.set(1, null, null);
        v.set(2, null, null);
        try std.testing.expectEqual(@as(usize, 2), ctx.runs);
    }

    // 3. DebouncedObservable(delay=0): downstream observer unsubscribes during deliver().
    {
        var now_ms: i64 = 0;
        const ClockFn = struct {
            fn now(ctx: ?*anyopaque) i64 {
                const ptr: *i64 = @ptrCast(@alignCast(ctx.?));
                return ptr.*;
            }
        };
        const source = try ob.observableValue(i32, void, allocator, "source", 0, null);
        defer source.destroy();
        const deb = try ob.debouncedObservable(i32, allocator, std.testing.io, source.observable(), 0, .{
            .context = &now_ms,
            .now_fn = ClockFn.now,
        }, null);
        defer deb.destroy();

        const Ctx = struct {
            deb: ob.Observable(i32),
            ar: ?*ob.AutorunObserver(void) = null,
            seen: i32 = -1,
            fn run(self: *@This(), reader: *ob.AutorunReader) !void {
                self.seen = reader.read(i32, self.deb);
                if (self.seen == 1) {
                    self.ar.?.destroy();
                    self.ar = null;
                }
            }
        };
        var ctx = Ctx{ .deb = deb.observable() };
        ctx.ar = try ob.autorun(allocator, &ctx, Ctx.run, null);
        source.set(1, null, null);
        source.set(2, null, null);
        try std.testing.expectEqual(@as(i32, 1), ctx.seen);
        try std.testing.expect(ctx.ar == null);
    }

    // 4. LatestChangedValue: downstream observer unsubscribes during publishUpdate().
    {
        const a = try ob.observableValue(i32, void, allocator, "a", 1, null);
        defer a.destroy();
        const b = try ob.observableValue(i32, void, allocator, "b", 2, null);
        defer b.destroy();
        const latest = try ob.latestChangedValue(i32, allocator, &.{ a.observable(), b.observable() });
        defer latest.destroy();

        const Ctx = struct {
            latest: ob.Observable(i32),
            ar: ?*ob.AutorunObserver(void) = null,
            seen: i32 = -1,
            fn run(self: *@This(), reader: *ob.AutorunReader) !void {
                self.seen = reader.read(i32, self.latest);
                if (self.seen == 10) {
                    self.ar.?.destroy();
                    self.ar = null;
                }
            }
        };
        var ctx = Ctx{ .latest = latest.observable() };
        ctx.ar = try ob.autorun(allocator, &ctx, Ctx.run, null);
        a.set(10, null, null);
        b.set(20, null, null);
        try std.testing.expectEqual(@as(i32, 10), ctx.seen);
        try std.testing.expect(ctx.ar == null);
    }

    // 5. Derived destroyed during its own endUpdate when its last observer detaches and destroys it.
    {
        const v = try ob.observableValue(i32, void, allocator, "v", 0, null);
        defer v.destroy();

        const DeriveCtx = struct {
            v: *ob.ObservableValue(i32, void),
            fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i32 {
                return reader.read(i32, self.v.observable()) * 2;
            }
        };
        var d_ctx = DeriveCtx{ .v = v };
        const d = try ob.derived(i32, allocator, &d_ctx, DeriveCtx.compute, null);

        const ArCtx = struct {
            d: ?*ob.Derived(i32, void, void),
            ar: ?*ob.AutorunObserver(void) = null,
            last: i32 = 0,
            fn run(self: *@This(), reader: *ob.AutorunReader) !void {
                self.last = reader.read(i32, self.d.?.observable());
                if (self.last == 2) {
                    self.ar.?.dispose();
                    self.d.?.destroy();
                    self.d = null;
                }
            }
        };
        var ar_ctx = ArCtx{ .d = d };
        ar_ctx.ar = try ob.autorun(allocator, &ar_ctx, ArCtx.run, null);
        defer ar_ctx.ar.?.destroy();

        v.set(1, null, null);
        try std.testing.expectEqual(@as(i32, 2), ar_ctx.last);
        try std.testing.expect(ar_ctx.d == null);
    }
}

test "regression: BaseObservable.forEachObserver JS Set semantics across inline/overflow mutations" {
    const allocator = std.testing.allocator;
    var base_obs = baseObservable.BaseObservable.init(
        allocator,
        ob.DebugNameData.init(null, "set-semantics", null),
        null,
        .{ .context = undefined },
    );
    defer base_obs.deinit();

    const Probe = struct {
        id: usize,
        observer: ob.IObserver = undefined,
        fn init(self: *@This(), id: usize) void {
            self.id = id;
            self.observer = .{
                .context = self,
                .vtable = &.{
                    .begin_update = noop,
                    .end_update = noop,
                    .handle_possible_change = noop,
                    .handle_change = noopChange,
                },
            };
        }
        fn noop(_: *anyopaque, _: ErasedObservable) void {}
        fn noopChange(_: *anyopaque, _: ErasedObservable, _: ?*const anyopaque) void {}
    };

    var probes: [8]Probe = undefined;
    for (&probes, 0..) |*p, i| p.init(i);
    for (0..4) |i| base_obs.addObserver(&probes[i].observer);

    // During pass:
    // - probe 0 removes itself -> probe 1 must NOT be skipped
    // - probe 1 adds probe 4 and probe 5 (promoting inline [4] -> overflow map mid-pass!)
    // - probe 2 removes earlier probe 1 (already visited) and removes later probe 3 (must NOT be visited)
    // - probe 4 removes and re-adds probe 0 (JS Set semantics: probe 0 IS visited again at end)
    const VisitCtx = struct {
        base_obs: *baseObservable.BaseObservable,
        probes: *[8]Probe,
        visited: std.ArrayList(usize),
        allocator: Allocator,
        readded_zero: bool = false,
        fn visit(ctx: *@This(), observer: *const ob.IObserver) void {
            const p: *Probe = @ptrCast(@alignCast(observer.context));
            ctx.visited.append(ctx.allocator, p.id) catch unreachable;
            switch (p.id) {
                0 => {
                    if (!ctx.readded_zero) {
                        ctx.base_obs.removeObserver(&ctx.probes[0].observer);
                    }
                },
                1 => {
                    ctx.base_obs.addObserver(&ctx.probes[4].observer);
                    ctx.base_obs.addObserver(&ctx.probes[5].observer);
                },
                2 => {
                    ctx.base_obs.removeObserver(&ctx.probes[1].observer);
                    ctx.base_obs.removeObserver(&ctx.probes[3].observer);
                },
                4 => {
                    ctx.readded_zero = true;
                    ctx.base_obs.addObserver(&ctx.probes[0].observer);
                },
                else => {},
            }
        }
    };
    var vctx = VisitCtx{
        .base_obs = &base_obs,
        .probes = &probes,
        .visited = .empty,
        .allocator = allocator,
    };
    defer vctx.visited.deinit(allocator);

    base_obs.forEachObserver(&vctx, VisitCtx.visit);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1, 2, 4, 5, 0 }, vctx.visited.items);

    // Clean up remaining observers before base_obs.deinit().
    for (&probes) |*p| base_obs.removeObserver(&p.observer);
}

test "regression: Derived.onLastObserverRemoved during recompute does not leak dangling observers" {
    const allocator = std.testing.allocator;
    const dep_a = try ob.observableValue(i32, void, allocator, "depA", 1, null);
    defer dep_a.destroy();
    const dep_b = try ob.observableValue(i32, void, allocator, "depB", 2, null);
    defer dep_b.destroy();

    const Ctx = struct {
        dep_a: *ob.ObservableValue(i32, void),
        dep_b: *ob.ObservableValue(i32, void),
        keep: ?*ob.KeepAliveObserver(i32) = null,
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i32 {
            const a = reader.read(i32, self.dep_a.observable());
            if (a == 1) {
                return a + reader.read(i32, self.dep_b.observable());
            }
            // Drop the last observer mid-recompute while dep_b is still in
            // dependencies_to_be_removed.
            if (self.keep) |keep| {
                keep.dispose();
                self.keep = null;
            }
            return a;
        }
    };
    var ctx = Ctx{ .dep_a = dep_a, .dep_b = dep_b };
    const d = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer d.destroy();

    const keep = try ob.keepObserved(i32, allocator, d.observable());
    defer keep.destroy();
    ctx.keep = keep;

    try std.testing.expectEqual(@as(i32, 3), d.get());
    dep_a.set(2, null, null);
    try std.testing.expectEqual(@as(i32, 2), d.get());
    // Both dep_a and dep_b must have 0 observers when defer destroy() runs.
    try std.testing.expectEqual(@as(usize, 0), dep_a.base.observerCount());
    try std.testing.expectEqual(@as(usize, 0), dep_b.base.observerCount());
}

test "regression: wide Derived (100 dependencies) preserves insertion order across dynamic updates" {
    const allocator = std.testing.allocator;
    const count = 100;
    var sources: [count]*ob.ObservableValue(i32, void) = undefined;
    for (0..count) |i| {
        sources[i] = try ob.observableValue(i32, void, allocator, "s", @intCast(i), null);
    }
    defer for (sources) |s| s.destroy();

    const Ctx = struct {
        sources: []*ob.ObservableValue(i32, void),
        even_only: bool = false,
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i32 {
            var sum: i32 = 0;
            for (self.sources, 0..) |s, i| {
                if (self.even_only and (i % 2 == 1)) continue;
                sum += reader.read(i32, s.observable());
            }
            return sum;
        }
    };
    var ctx = Ctx{ .sources = &sources };
    const d = try ob.derived(i32, allocator, &ctx, Ctx.compute, null);
    defer d.destroy();
    const keep = try ob.keepObserved(i32, allocator, d.observable());
    defer keep.destroy();

    try std.testing.expectEqual(@as(i32, 4950), d.get());
    {
        const deps_list = d.debugDependencies(allocator).?;
        defer allocator.free(deps_list);
        try std.testing.expectEqual(@as(usize, count), deps_list.len);
        for (deps_list, 0..) |dep, i| {
            try std.testing.expect(dep.sameAs(sources[i].erased()));
        }
    }

    // Shrink to even indices only; odd sources must be cleanly unsubscribed.
    ctx.even_only = true;
    sources[0].set(10, null, null);
    try std.testing.expectEqual(@as(i32, 2460), d.get());
    for (sources, 0..) |s, i| {
        const expected: usize = if (i % 2 == 0) 1 else 0;
        try std.testing.expectEqual(expected, s.base.observerCount());
    }
    {
        const deps_list = d.debugDependencies(allocator).?;
        defer allocator.free(deps_list);
        try std.testing.expectEqual(@as(usize, 50), deps_list.len);
        for (deps_list, 0..) |dep, idx| {
            try std.testing.expect(dep.sameAs(sources[idx * 2].erased()));
        }
    }
}

test "regression: autorunIterableDelta, PerKeyedAutorun, and mapObservableArrayCached preserve insertion order on removal" {
    const allocator = std.testing.allocator;

    // 1. autorunIterableDelta removed order matches insertion order.
    {
        const list_obs = try ob.observableValue([]const i32, void, allocator, "items", &.{ 30, 10, 20, 40 }, null);
        defer list_obs.destroy();

        const Ctx = struct {
            obs: *ob.ObservableValue([]const i32, void),
            removed_log: std.ArrayList(i32) = .empty,
            allocator: Allocator,
            fn getValue(self: *@This(), reader: *const ob.IReader) ![]const i32 {
                return self.obs.observable().read(reader);
            }
            fn keyFn(_: *@This(), item: i32) i32 {
                return item;
            }
            fn onDelta(self: *@This(), _: []const i32, removed: []const i32) !void {
                try self.removed_log.appendSlice(self.allocator, removed);
            }
        };
        var ctx = Ctx{ .obs = list_obs, .allocator = allocator };
        defer ctx.removed_log.deinit(allocator);
        const ar = try ob.autorunIterableDelta(i32, i32, allocator, &ctx, Ctx.getValue, Ctx.keyFn, Ctx.onDelta, null);
        defer ar.destroy();

        list_obs.set(&.{10}, null, null);
        try std.testing.expectEqualSlices(i32, &.{ 30, 20, 40 }, ctx.removed_log.items);
    }

    // 2. PerKeyedAutorun disposes removed keys in insertion order.
    {
        const list_obs = try ob.observableValue([]const i32, void, allocator, "items", &.{ 30, 10, 20, 40 }, null);
        defer list_obs.destroy();

        const Record = struct {
            log: *std.ArrayList(i32),
            allocator: Allocator,
            key: i32,
            fn dispose(self: *@This()) void {
                self.log.append(self.allocator, self.key) catch unreachable;
                self.allocator.destroy(self);
            }
        };
        const Ctx = struct {
            allocator: Allocator,
            disposed: std.ArrayList(i32) = .empty,
            fn keyFn(_: *@This(), item: i32) i32 {
                return item;
            }
            fn setup(self: *@This(), key: i32, _: ob.Observable(i32), store: *lifecycle.DisposableStore) !void {
                const rec = try self.allocator.create(Record);
                rec.* = .{ .log = &self.disposed, .allocator = self.allocator, .key = key };
                store.add(lifecycle.IDisposable.from(Record, rec, Record.dispose));
            }
        };
        var ctx = Ctx{ .allocator = allocator };
        defer ctx.disposed.deinit(allocator);
        const keyed = try ob.autorunPerKeyedItem(i32, i32, allocator, list_obs.observable(), &ctx, Ctx.keyFn, Ctx.setup, null);
        defer keyed.destroy();

        list_obs.set(&.{10}, null, null);
        try std.testing.expectEqualSlices(i32, &.{ 30, 20, 40 }, ctx.disposed.items);
    }

    // 3. mapObservableArrayCached disposes removed keys in insertion order.
    {
        const list_obs = try ob.observableValue([]const i32, void, allocator, "items", &.{ 30, 10, 20, 40 }, null);
        defer list_obs.destroy();

        const Record = struct {
            log: *std.ArrayList(i32),
            allocator: Allocator,
            key: i32,
            fn dispose(self: *@This()) void {
                self.log.append(self.allocator, self.key) catch unreachable;
                self.allocator.destroy(self);
            }
        };
        const Ctx = struct {
            allocator: Allocator,
            disposed: std.ArrayList(i32) = .empty,
            fn mapFn(self: *@This(), item: i32, store: *lifecycle.DisposableStore) !i32 {
                const rec = try self.allocator.create(Record);
                rec.* = .{ .log = &self.disposed, .allocator = self.allocator, .key = item };
                store.add(lifecycle.IDisposable.from(Record, rec, Record.dispose));
                return item * 2;
            }
            fn keyFn(_: *@This(), item: i32) i32 {
                return item;
            }
        };
        var ctx = Ctx{ .allocator = allocator };
        defer ctx.disposed.deinit(allocator);
        const mapped = try ob.mapObservableArrayCached(i32, i32, i32, allocator, null, list_obs.observable(), &ctx, Ctx.mapFn, &ctx, Ctx.keyFn, null);
        defer mapped.destroy();
        const keep = try ob.keepObserved([]i32, allocator, mapped.observable());
        defer keep.destroy();

        _ = mapped.get();
        list_obs.set(&.{10}, null, null);
        _ = mapped.get();
        try std.testing.expectEqualSlices(i32, &.{ 30, 20, 40 }, ctx.disposed.items);
    }
}

test "regression: zero heap allocations in steady-state hot paths" {
    const CountingAllocator = struct {
        child: Allocator,
        allocs: usize = 0,

        fn allocator(self: *@This()) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = alloc,
                    .resize = resize,
                    .remap = remap,
                    .free = free,
                },
            };
        }

        fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocs += 1;
            return self.child.rawAlloc(len, alignment, ret_addr);
        }

        fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    var counter = CountingAllocator{ .child = std.testing.allocator };
    const a = counter.allocator();

    // 1. ObservableValue -> Derived -> Autorun + RunOnChange + RecordChanges.
    const v = try ob.observableValue(i64, i64, a, "v", 0, null);
    defer v.destroy();

    const DeriveCtx = struct {
        v: *ob.ObservableValue(i64, i64),
        fn compute(self: *@This(), reader: *ob.DerivedReader(void)) !i64 {
            return reader.read(i64, self.v.observable()) + 1;
        }
    };
    var d_ctx = DeriveCtx{ .v = v };
    const d = try ob.derived(i64, a, &d_ctx, DeriveCtx.compute, null);
    defer d.destroy();

    const ArCtx = struct {
        d: ob.Observable(i64),
        last: i64 = 0,
        fn run(self: *@This(), reader: *ob.AutorunReader) !void {
            self.last = reader.read(i64, self.d);
        }
    };
    var ar_ctx = ArCtx{ .d = d.observable() };
    const ar = try ob.autorun(a, &ar_ctx, ArCtx.run, null);
    defer ar.destroy();

    const RocCtx = struct {
        sum: i64 = 0,
        fn cb(self: *@This(), val: i64, prev: i64, deltas: []const i64) !void {
            self.sum += val - prev + @as(i64, @intCast(deltas.len));
        }
    };
    var roc_ctx = RocCtx{};
    const roc = try ob.runOnChange(i64, i64, a, v.observable(), &roc_ctx, RocCtx.cb);
    defer roc.destroy();

    const Entries = struct { v: ob.Observable(i64) };
    const tracker = try ob.recordChanges(Entries, i64, a, .{ .v = v.observable() });
    defer tracker.destroy();
    const RecCtx = struct {
        last: i64 = 0,
        fn run(self: *@This(), _: *ob.AutorunReader, summary_ptr: **ob.RecordChangesSummary(Entries, i64)) !void {
            self.last = summary_ptr.*.value(i64, "v") orelse 0;
        }
    };
    var rec_ctx = RecCtx{};
    const rec_ar = try ob.autorunHandleChanges(
        *ob.RecordChangesSummary(Entries, i64),
        a,
        .{},
        tracker.handle(),
        &rec_ctx,
        RecCtx.run,
    );
    defer rec_ar.destroy();

    // Warmup one update so reusable summary/change buffers reach steady state.
    v.set(1, null, 1);
    v.set(2, null, 1);

    const before = counter.allocs;
    for (3..50) |i| {
        v.set(@intCast(i), null, 1);
    }
    try std.testing.expectEqual(before, counter.allocs);
    try std.testing.expectEqual(@as(i64, 50), ar_ctx.last);
    try std.testing.expectEqual(@as(i64, 49), rec_ctx.last);
}
