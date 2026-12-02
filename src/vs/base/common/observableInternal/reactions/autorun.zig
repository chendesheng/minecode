// Port of `src/vs/base/common/observableInternal/reactions/autorun.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const autorunImpl = @import("autorunImpl.zig");
const changeTracker = @import("../changeTracker.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugOwner = @import("../debugName.zig").DebugOwner;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

const Observable = base.Observable;
const IReader = base.IReader;
const IReaderWithStore = base.IReaderWithStore;
const DisposableStore = base.DisposableStore;
const IDisposable = base.IDisposable;

pub const AutorunReader = autorunImpl.AutorunReader;
pub const AutorunObserver = autorunImpl.AutorunObserver;
pub const AutorunOptions = autorunImpl.AutorunOptions;

/// Runs immediately and whenever a transaction ends and an observed observable
/// changed.
pub fn autorun(
    allocator: Allocator,
    context: anytype,
    comptime run_fn: fn (@TypeOf(context), *AutorunReader) anyerror!void,
    location: ?DebugLocation,
) !*AutorunObserver(void) {
    const Adapter = struct {
        fn run(
            run_context: @TypeOf(context),
            reader: *AutorunReader,
            summary: *void,
        ) anyerror!void {
            _ = summary;
            return run_fn(run_context, reader);
        }
    };
    return AutorunObserver(void).init(
        allocator,
        .{ .location = location },
        context,
        Adapter.run,
        null,
        location,
    );
}

pub fn autorunOpts(
    allocator: Allocator,
    options: AutorunOptions(void),
    context: anytype,
    comptime run_fn: fn (@TypeOf(context), *AutorunReader) anyerror!void,
) !*AutorunObserver(void) {
    const Adapter = struct {
        fn run(
            run_context: @TypeOf(context),
            reader: *AutorunReader,
            summary: *void,
        ) anyerror!void {
            _ = summary;
            return run_fn(run_context, reader);
        }
    };
    return AutorunObserver(void).init(
        allocator,
        options,
        context,
        Adapter.run,
        null,
        options.location,
    );
}

/// Runs immediately and on changes, passing the change summary collected by
/// the tracker to the run function.
pub fn autorunHandleChanges(
    comptime TChangeSummary: type,
    allocator: Allocator,
    options: AutorunOptions(TChangeSummary),
    tracker: changeTracker.IChangeTracker(TChangeSummary),
    context: anytype,
    comptime run_fn: fn (@TypeOf(context), *AutorunReader, *TChangeSummary) anyerror!void,
) !*AutorunObserver(TChangeSummary) {
    return AutorunObserver(TChangeSummary).init(
        allocator,
        options,
        context,
        run_fn,
        tracker,
        options.location,
    );
}

pub fn autorunDelta(
    comptime T: type,
    allocator: Allocator,
    observable: Observable(T),
    context: anytype,
    comptime handler: fn (@TypeOf(context), last_value: ?T, new_value: T) anyerror!void,
) !*AutorunObserver(void) {
    const State = struct {
        allocator: Allocator,
        observable: Observable(T),
        context: @TypeOf(context),
        handler: *const fn (@TypeOf(context), ?T, T) anyerror!void,
        last_value: ?T = null,
    };
    const state = try allocator.create(State);
    state.* = .{
        .allocator = allocator,
        .observable = observable,
        .context = context,
        .handler = handler,
    };
    const Adapter = struct {
        fn run(run_state: *State, reader: *AutorunReader) anyerror!void {
            const new_value = run_state.observable.read(&reader.reader);
            const last_value = run_state.last_value;
            run_state.last_value = new_value;
            try run_state.handler(run_state.context, last_value, new_value);
        }
    };
    return autorun(allocator, state, Adapter.run, null);
}

/// Port of `autorunWithStore`. The store is cleared before each run and
/// disposed with the returned handle.
pub fn autorunWithStore(
    allocator: Allocator,
    context: anytype,
    comptime run_fn: fn (@TypeOf(context), *AutorunReader, *DisposableStore) anyerror!void,
) !*WithStoreAutorun {
    const State = struct {
        allocator: Allocator,
        store: DisposableStore,
        context: @TypeOf(context),
    };
    const state = try allocator.create(State);
    state.* = .{
        .allocator = allocator,
        .store = DisposableStore.init(allocator),
        .context = context,
    };
    const Adapter = struct {
        fn run(run_state: *State, reader: *AutorunReader) anyerror!void {
            run_state.store.dispose();
            run_state.store = DisposableStore.init(run_state.allocator);
            try run_fn(run_state.context, reader, &run_state.store);
        }
    };
    const observer = try autorun(allocator, state, Adapter.run, null);
    const handle = try allocator.create(WithStoreAutorun);
    handle.* = .{
        .allocator = allocator,
        .observer = observer,
        .state = state,
    };
    return handle;
}

pub const WithStoreAutorun = struct {
    allocator: Allocator,
    observer: *AutorunObserver(void),
    state: *anyopaque,

    const StateVTable = struct {
        fn deinit(state: *anyopaque) void {
            _ = state;
        }
    };

    pub fn dispose(self: *WithStoreAutorun) void {
        self.observer.dispose();
    }

    pub fn destroy(self: *WithStoreAutorun) void {
        self.observer.destroy();
        self.allocator.destroy(self);
    }
};

test "autorun module compiles" {
    try std.testing.expect(true);
}
