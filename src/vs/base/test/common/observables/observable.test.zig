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
            std.debug.assert(self.base.observers.items.len == 0);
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
// Skipped: `bug: fromObservableLight doesnt subscribe` — `Event.fromObservableLight`
// is not ported yet; there is no Event-from-observable adapter in this tree.
//
// Skipped: `bug: Event.fromObservable always should get events` — `Event.fromObservable`
// is not ported yet; there is no Event-from-observable adapter in this tree.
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
//
// Skipped: `observableReducer / main` — `experimental/reducer.zig` cannot be
// instantiated yet: `ReducerOptions` has no `update` or `owner` field while
// `ObservableReducer.init` reads both, so the reducer API is not expressible
// from a test. Recorded as an implementation gap.
//
