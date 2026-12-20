// Port of `src/vs/base/common/observableInternal/reactions/autorun.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const autorunImpl = @import("autorunImpl.zig");
const changeTracker = @import("../changeTracker.zig");
const transaction = @import("../transaction.zig");
const deps = @import("../commonFacade/deps.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugOwner = @import("../debugName.zig").DebugOwner;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

const Observable = base.Observable;
const IReader = base.IReader;
const IReaderWithStore = base.IReaderWithStore;
const ITransaction = base.ITransaction;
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

        fn destroy(raw_state: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw_state));
            self.allocator.destroy(self);
        }
    };
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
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
    return autorunOpts(allocator, .{
        .on_destroy = State.destroy,
        .on_destroy_context = state,
    }, state, Adapter.run);
}

/// Handle for an autorun that owns a disposable store cleared before each run.
pub fn StoredAutorun(comptime TChangeSummary: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        observer: *AutorunObserver(TChangeSummary),
        store: *DisposableStore,
        state_context: *anyopaque,
        destroy_state: *const fn (context: *anyopaque) void,
        destroyed: bool = false,

        pub fn dispose(self: *Self) void {
            self.observer.dispose();
            self.store.dispose();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.observer.destroy();
            self.store.deinit();
            self.allocator.destroy(self.store);
            self.destroy_state(self.state_context);
            self.allocator.destroy(self);
        }
    };
}

/// Port of `autorunWithStore`. The store is cleared before each run and
/// disposed with the returned handle.
pub fn autorunWithStore(
    allocator: Allocator,
    context: anytype,
    comptime run_fn: fn (@TypeOf(context), *AutorunReader, *DisposableStore) anyerror!void,
) !*StoredAutorun(void) {
    const State = struct {
        allocator: Allocator,
        context: @TypeOf(context),
        store: *DisposableStore,
        fn destroy(raw_state: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw_state));
            self.allocator.destroy(self);
        }
    };
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    const store = try allocator.create(DisposableStore);
    errdefer allocator.destroy(store);
    store.* = DisposableStore.init(allocator);
    state.* = .{ .allocator = allocator, .context = context, .store = store };

    const Adapter = struct {
        fn run(run_state: *State, reader: *AutorunReader) anyerror!void {
            run_state.store.clear();
            try run_fn(run_state.context, reader, run_state.store);
        }
    };
    const observer = try autorun(allocator, state, Adapter.run, null);
    errdefer observer.destroy();

    const handle = try allocator.create(StoredAutorun(void));
    handle.* = .{
        .allocator = allocator,
        .observer = observer,
        .store = state.store,
        .state_context = state,
        .destroy_state = State.destroy,
    };
    return handle;
}

/// Port of `autorunWithStoreHandleChanges`: a change-tracked autorun with a
/// store cleared before each run.
pub fn autorunWithStoreHandleChanges(
    comptime TChangeSummary: type,
    allocator: Allocator,
    options: AutorunOptions(TChangeSummary),
    tracker: changeTracker.IChangeTracker(TChangeSummary),
    context: anytype,
    comptime run_fn: fn (
        @TypeOf(context),
        *AutorunReader,
        *TChangeSummary,
        *DisposableStore,
    ) anyerror!void,
) !*StoredAutorun(TChangeSummary) {
    const State = struct {
        allocator: Allocator,
        context: @TypeOf(context),
        store: *DisposableStore,
        fn destroy(raw_state: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw_state));
            self.allocator.destroy(self);
        }
    };
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    const store = try allocator.create(DisposableStore);
    errdefer allocator.destroy(store);
    store.* = DisposableStore.init(allocator);
    state.* = .{ .allocator = allocator, .context = context, .store = store };

    const Adapter = struct {
        fn run(
            run_state: *State,
            reader: *AutorunReader,
            summary: *TChangeSummary,
        ) anyerror!void {
            run_state.store.clear();
            try run_fn(run_state.context, reader, summary, run_state.store);
        }
    };
    const observer = try AutorunObserver(TChangeSummary).init(
        allocator,
        options,
        state,
        Adapter.run,
        tracker,
        options.location,
    );
    errdefer observer.destroy();

    const handle = try allocator.create(StoredAutorun(TChangeSummary));
    handle.* = .{
        .allocator = allocator,
        .observer = observer,
        .store = state.store,
        .state_context = state,
        .destroy_state = State.destroy,
    };
    return handle;
}

test "autorun module compiles" {
    try std.testing.expect(true);
}

/// Port of `autorunPerKeyedItem`: runs `setup` once per stable key, updates a
/// per-key observable when the item value changes, and disposes the key store
/// when the item disappears. Keys use `std.AutoHashMapUnmanaged`.
pub fn PerKeyedAutorun(comptime TIn: type, comptime TKey: type) type {
    return struct {
        const Self = @This();
        const ObservableValue = @import("../observables/observableValue.zig").ObservableValue;

        pub const Cell = struct {
            value: *ObservableValue(TIn, void),
            store: *DisposableStore,
            key: TKey,
        };

        const Addition = struct {
            key: TKey,
            cell: Cell,
        };

        allocator: Allocator,
        items: Observable([]const TIn),
        observer: *AutorunObserver(void),
        context: *anyopaque,
        key_fn: *const fn (context: *anyopaque, item: TIn) TKey,
        setup_fn: *const fn (
            context: *anyopaque,
            key: TKey,
            value: Observable(TIn),
            store: *DisposableStore,
        ) anyerror!void,
        cells: deps.OrderedKeyMap(TKey, Cell) = .{},
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            items: Observable([]const TIn),
            context: anytype,
            comptime key_fn: fn (@TypeOf(context), TIn) TKey,
            comptime setup: fn (
                @TypeOf(context),
                TKey,
                Observable(TIn),
                *DisposableStore,
            ) anyerror!void,
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .items = items,
                .observer = undefined,
                .context = @ptrCast(@alignCast(context)),
                .key_fn = struct {
                    fn call(raw_context: *anyopaque, item: TIn) TKey {
                        const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                        return key_fn(typed, item);
                    }
                }.call,
                .setup_fn = struct {
                    fn call(
                        raw_context: *anyopaque,
                        key: TKey,
                        value: Observable(TIn),
                        store: *DisposableStore,
                    ) anyerror!void {
                        const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                        return setup(typed, key, value, store);
                    }
                }.call,
            };
            const Runner = struct {
                fn run(run_self: *Self, reader: *AutorunReader) anyerror!void {
                    const current_items = reader.read([]const TIn, run_self.items);
                    var seen = deps.KeySet(TKey){};
                    defer seen.deinit(run_self.allocator);
                    var additions: std.ArrayList(Addition) = .empty;
                    defer additions.deinit(run_self.allocator);

                    const Tx = struct {
                        self: *Self,
                        current_items: []const TIn,
                        seen: *deps.KeySet(TKey),
                        additions: *std.ArrayList(Addition),
                        fn run(ctx: *@This(), tx: ITransaction) anyerror!void {
                            for (ctx.current_items) |item| {
                                const key = ctx.self.key_fn(ctx.self.context, item);
                                try ctx.seen.put(ctx.self.allocator, key, {});
                                if (ctx.self.cells.get(key)) |cell| {
                                    cell.value.set(item, tx, null);
                                } else {
                                    const value = try ObservableValue(TIn, void).init(
                                        ctx.self.allocator,
                                        .init(null, "keyedItem", null),
                                        item,
                                        deps.strictEquals(TIn),
                                        null,
                                    );
                                    errdefer value.destroy();
                                    const store = try ctx.self.allocator.create(DisposableStore);
                                    errdefer ctx.self.allocator.destroy(store);
                                    store.* = DisposableStore.init(ctx.self.allocator);
                                    errdefer store.deinit();
                                    const cell = Cell{ .value = value, .store = store, .key = key };
                                    try ctx.self.cells.put(ctx.self.allocator, key, cell);
                                    errdefer _ = ctx.self.cells.orderedRemove(key);
                                    try ctx.additions.append(ctx.self.allocator, .{ .key = key, .cell = cell });
                                }
                            }
                            // Upstream disposes removed cells inside the
                            // transaction, before it notifies the remaining
                            // per-key observables.
                            if (ctx.seen.count() < ctx.self.cells.count()) {
                                var removals: std.ArrayList(TKey) = .empty;
                                defer removals.deinit(ctx.self.allocator);
                                for (ctx.self.cells.keys()) |key| {
                                    if (!ctx.seen.contains(key)) try removals.append(ctx.self.allocator, key);
                                }
                                for (removals.items) |key| {
                                    if (ctx.self.cells.fetchOrderedRemove(key)) |removed| {
                                        removed.value.store.deinit();
                                        ctx.self.allocator.destroy(removed.value.store);
                                        removed.value.value.destroy();
                                    }
                                }
                            }
                        }
                    };
                    var tx_ctx = Tx{
                        .self = run_self,
                        .current_items = current_items,
                        .seen = &seen,
                        .additions = &additions,
                    };
                    try transaction.transaction(run_self.allocator, &tx_ctx, "keyed items", Tx.run);

                    for (additions.items) |addition| {
                        try run_self.setup_fn(
                            run_self.context,
                            addition.key,
                            addition.cell.value.observable(),
                            addition.cell.store,
                        );
                    }
                }
            };
            self.observer = try autorun(allocator, self, Runner.run, location);
            return self;
        }

        pub fn dispose(self: *Self) void {
            self.observer.dispose();
            for (self.cells.values()) |cell| {
                cell.store.deinit();
                self.allocator.destroy(cell.store);
                cell.value.destroy();
            }
            self.cells.clearRetainingCapacity();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.observer.destroy();
            for (self.cells.values()) |cell| {
                cell.store.deinit();
                self.allocator.destroy(cell.store);
                cell.value.destroy();
            }
            self.cells.deinit(self.allocator);
            self.allocator.destroy(self);
        }
    };
}

pub fn autorunPerKeyedItem(
    comptime TIn: type,
    comptime TKey: type,
    allocator: Allocator,
    items: Observable([]const TIn),
    context: anytype,
    comptime key_fn: fn (@TypeOf(context), TIn) TKey,
    comptime setup: fn (
        @TypeOf(context),
        TKey,
        Observable(TIn),
        *DisposableStore,
    ) anyerror!void,
    location: ?DebugLocation,
) !*PerKeyedAutorun(TIn, TKey) {
    return PerKeyedAutorun(TIn, TKey).init(allocator, items, context, key_fn, setup, location);
}

/// Port of `autorunIterableDelta`: reports added and removed values by a stable
/// key after each run. Values are shallow copies; callers own any memory inside
/// them.
pub fn IterableDeltaAutorun(comptime T: type, comptime TKey: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        context: *anyopaque,
        get_value: *const fn (context: *anyopaque, reader: *const base.IReader) anyerror![]const T,
        key_fn: *const fn (context: *anyopaque, value: T) TKey,
        handler: *const fn (
            context: *anyopaque,
            added: []const T,
            removed: []const T,
        ) anyerror!void,
        last_values: deps.OrderedKeyMap(TKey, T) = .{},
        observer: *AutorunObserver(void),
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            context: anytype,
            comptime get_value: fn (@TypeOf(context), *const base.IReader) anyerror![]const T,
            comptime key_fn: fn (@TypeOf(context), T) TKey,
            comptime handler: fn (@TypeOf(context), added: []const T, removed: []const T) anyerror!void,
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .context = @ptrCast(@alignCast(context)),
                .get_value = struct {
                    fn call(raw_context: *anyopaque, reader: *const base.IReader) anyerror![]const T {
                        const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                        return get_value(typed, reader);
                    }
                }.call,
                .key_fn = struct {
                    fn call(raw_context: *anyopaque, value: T) TKey {
                        const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                        return key_fn(typed, value);
                    }
                }.call,
                .handler = struct {
                    fn call(
                        raw_context: *anyopaque,
                        added: []const T,
                        removed: []const T,
                    ) anyerror!void {
                        const typed: @TypeOf(context) = @ptrCast(@alignCast(raw_context));
                        return handler(typed, added, removed);
                    }
                }.call,
                .observer = undefined,
            };
            const Runner = struct {
                fn run(run_self: *Self, reader: *AutorunReader) anyerror!void {
                    const current = try run_self.get_value(run_self.context, &reader.reader);
                    var new_values = deps.OrderedKeyMap(TKey, T){};
                    defer new_values.deinit(run_self.allocator);
                    var removed: std.ArrayList(T) = .empty;
                    defer removed.deinit(run_self.allocator);
                    var seen = deps.KeySet(TKey){};
                    defer seen.deinit(run_self.allocator);

                    for (current) |value| {
                        const key = run_self.key_fn(run_self.context, value);
                        try seen.put(run_self.allocator, key, {});
                        if (!run_self.last_values.contains(key)) {
                            try new_values.put(run_self.allocator, key, value);
                        }
                    }
                    var new_iter = new_values.iterator();
                    while (new_iter.next()) |entry| {
                        try run_self.last_values.put(run_self.allocator, entry.key_ptr.*, entry.value_ptr.*);
                    }
                    if (seen.count() < run_self.last_values.count()) {
                        var removed_keys: std.ArrayList(TKey) = .empty;
                        defer removed_keys.deinit(run_self.allocator);
                        var iterator = run_self.last_values.iterator();
                        while (iterator.next()) |entry| {
                            if (!seen.contains(entry.key_ptr.*)) {
                                try removed_keys.append(run_self.allocator, entry.key_ptr.*);
                                try removed.append(run_self.allocator, entry.value_ptr.*);
                            }
                        }
                        for (removed_keys.items) |key| {
                            _ = run_self.last_values.orderedRemove(key);
                        }
                    }
                    if (new_values.count() > 0 or removed.items.len > 0) {
                        try run_self.handler(run_self.context, new_values.values(), removed.items);
                    }
                }
            };
            self.observer = try autorun(allocator, self, Runner.run, location);
            return self;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.observer.destroy();
            self.last_values.deinit(self.allocator);
            self.allocator.destroy(self);
        }
    };
}

pub fn autorunIterableDelta(
    comptime T: type,
    comptime TKey: type,
    allocator: Allocator,
    context: anytype,
    comptime get_value: fn (@TypeOf(context), *const base.IReader) anyerror![]const T,
    comptime key_fn: fn (@TypeOf(context), T) TKey,
    comptime handler: fn (@TypeOf(context), added: []const T, removed: []const T) anyerror!void,
    location: ?DebugLocation,
) !*IterableDeltaAutorun(T, TKey) {
    return IterableDeltaAutorun(T, TKey).init(allocator, context, get_value, key_fn, handler, location);
}

const SelfDisposableState = struct {
    observer: ?*AutorunObserver(void) = null,
    dispose_sync: bool = false,
    store: ?*DisposableStore = null,
    registered_disposable: IDisposable = .none,

    fn dispose(context: *anyopaque) void {
        const self: *SelfDisposableState = @ptrCast(@alignCast(context));
        if (self.observer) |observer| {
            if (self.store) |store| {
                _ = store.deleteAndLeak(self.registered_disposable);
                self.registered_disposable = .none;
                observer.requestDestroyWhenIdle();
            } else {
                observer.dispose();
            }
        } else {
            self.dispose_sync = true;
        }
    }
};

/// Port of `autorunSelfDisposable`: the reader exposes `dispose()`, which
/// cancels the autorun, including when called during the first run.
pub fn autorunSelfDisposable(
    allocator: Allocator,
    context: anytype,
    comptime run_fn: fn (@TypeOf(context), *AutorunReader) anyerror!void,
    location: ?DebugLocation,
) !*AutorunObserver(void) {
    const State = struct {
        allocator: Allocator,
        context: @TypeOf(context),
        disposable: SelfDisposableState = .{},
        fn destroy(raw_state: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw_state));
            self.allocator.destroy(self);
        }
    };
    const state = try allocator.create(State);
    errdefer allocator.destroy(state);
    state.* = .{ .allocator = allocator, .context = context };

    const Adapter = struct {
        fn run(run_state: *State, reader: *AutorunReader, summary: *void) anyerror!void {
            _ = summary;
            return run_fn(run_state.context, reader);
        }
    };
    var options = AutorunOptions(void){ .location = location };
    options.reader_dispose_fn = SelfDisposableState.dispose;
    options.reader_dispose_context = &state.disposable;
    options.on_destroy = State.destroy;
    options.on_destroy_context = state;
    const observer = try AutorunObserver(void).init(
        allocator,
        options,
        state,
        Adapter.run,
        null,
        location,
    );
    state.disposable.observer = observer;
    if (state.disposable.dispose_sync) {
        observer.dispose();
    }
    return observer;
}

/// Port of `registerAutorunSelfDisposable`: registers a self-disposable
/// autorun in a store. The store owns and releases the observer.
pub fn registerAutorunSelfDisposable(
    store: *DisposableStore,
    context: anytype,
    comptime run_fn: fn (@TypeOf(context), *AutorunReader) anyerror!void,
    location: ?DebugLocation,
) !void {
    const State = struct {
        allocator: Allocator,
        context: @TypeOf(context),
        disposable: SelfDisposableState,
        fn destroy(raw_state: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(raw_state));
            self.allocator.destroy(self);
        }
    };
    const state = try store.allocator.create(State);
    var state_owned = true;
    errdefer if (state_owned) store.allocator.destroy(state);
    state.* = .{
        .allocator = store.allocator,
        .context = context,
        .disposable = .{ .store = store },
    };

    const Adapter = struct {
        fn run(run_state: *State, reader: *AutorunReader, summary: *void) anyerror!void {
            _ = summary;
            return run_fn(run_state.context, reader);
        }
    };
    var options = AutorunOptions(void){ .location = location };
    options.reader_dispose_fn = SelfDisposableState.dispose;
    options.reader_dispose_context = &state.disposable;
    options.on_destroy = State.destroy;
    options.on_destroy_context = state;
    const observer = try AutorunObserver(void).init(
        store.allocator,
        options,
        state,
        Adapter.run,
        null,
        location,
    );
    state_owned = false;
    state.disposable.observer = observer;
    if (state.disposable.dispose_sync) {
        observer.destroy();
        return;
    }
    const Helper = struct {
        fn dispose(observer_to_dispose: *AutorunObserver(void)) void {
            observer_to_dispose.destroy();
        }
    };
    const registration = base.IDisposable.from(AutorunObserver(void), observer, Helper.dispose);
    state.disposable.registered_disposable = registration;
    store.add(registration);
}
