// Port of `src/vs/base/common/observableInternal/reactions/autorunImpl.ts`.
//
// The upstream autorun state machine is translated literally, including the
// reentrancy iteration guard, dependency set swapping, change-summary
// lifecycle and the synchronous first run. Disposal is explicit: `dispose`
// detaches the reaction, `destroy` releases the observer object.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const base = @import("../base.zig");
const deps = @import("../commonFacade/deps.zig");
const changeTracker = @import("../changeTracker.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const logging = @import("../logging/logging.zig");
const transaction = @import("../transaction.zig");

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const IReader = base.IReader;
const IReaderWithStore = base.IReaderWithStore;
const DisposableStore = base.DisposableStore;

pub const AutorunState = enum(u8) {
    dependencies_might_have_changed = 1,
    stale = 2,
    up_to_date = 3,
};

pub fn autorunStateToString(state: AutorunState) []const u8 {
    return switch (state) {
        .dependencies_might_have_changed => "dependenciesMightHaveChanged",
        .stale => "stale",
        .up_to_date => "upToDate",
    };
}

/// Reader passed to an autorun run function. It exposes the store getters and
/// observable reads of upstream `IReaderWithStore`.
pub const AutorunReader = struct {
    reader: IReader,
    context: *anyopaque,
    store_fn: *const fn (context: *anyopaque) *DisposableStore,
    delayed_store_fn: *const fn (context: *anyopaque) *DisposableStore,
    dispose_fn: ?*const fn (context: *anyopaque) void = null,
    dispose_context: ?*anyopaque = null,

    pub fn read(self: *const @This(), comptime T: type, observable: Observable(T)) T {
        return self.reader.read(T, observable);
    }

    pub fn store(self: *const @This()) *DisposableStore {
        return self.store_fn(self.context);
    }

    pub fn delayedStore(self: *const @This()) *DisposableStore {
        return self.delayed_store_fn(self.context);
    }

    pub fn dispose(self: *const @This()) void {
        if (self.dispose_fn) |dispose_fn| dispose_fn(self.dispose_context.?);
    }

    pub fn withStore(self: *const @This()) IReaderWithStore {
        return .{
            .reader = self.reader,
            .context = self.context,
            .store_fn = self.store_fn,
            .delayed_store_fn = self.delayed_store_fn,
        };
    }
};

pub fn AutorunOptions(comptime TChangeSummary: type) type {
    _ = TChangeSummary;
    return struct {
        owner: ?*const @import("../debugName.zig").DebugOwner = null,
        debug_name: ?[]const u8 = null,
        location: ?DebugLocation = null,
        reader_dispose_fn: ?*const fn (context: *anyopaque) void = null,
        reader_dispose_context: ?*anyopaque = null,
        on_destroy: ?*const fn (context: *anyopaque) void = null,
        on_destroy_context: ?*anyopaque = null,
    };
}

pub fn AutorunObserver(comptime TChangeSummary: type) type {
    return struct {
        const Self = @This();
        const Tracker = changeTracker.IChangeTracker(TChangeSummary);
        const Reader = AutorunReader;

        allocator: Allocator,
        debug_name_data: DebugNameData,
        formatted_debug_name: ?[]u8 = null,
        location: ?DebugLocation,
        run_ctx: *anyopaque,
        run_fn: *const fn (
            context: *anyopaque,
            reader: *Reader,
            change_summary: *TChangeSummary,
        ) anyerror!void,
        tracker: ?Tracker,

        state: AutorunState = .stale,
        update_count: usize = 0,
        disposed: bool = false,
        destroyed: bool = false,
        destroy_on_idle: bool = false,
        is_running: bool = false,
        iteration: usize = 0,

        dependencies: std.ArrayList(ErasedObservable),
        dependencies_to_be_removed: std.ArrayList(ErasedObservable),
        change_summary: TChangeSummary,
        has_change_summary: bool = false,

        store: DisposableStore = undefined,
        store_initialized: bool = false,
        delayed_store: DisposableStore = undefined,
        delayed_store_initialized: bool = false,

        observer: IObserver = undefined,
        reader: IReader = undefined,
        reader_dispose_fn: ?*const fn (context: *anyopaque) void = null,
        reader_dispose_context: ?*anyopaque = null,
        on_destroy: ?*const fn (context: *anyopaque) void = null,
        on_destroy_context: ?*anyopaque = null,

        pub fn init(
            allocator: Allocator,
            options: AutorunOptions(TChangeSummary),
            run_ctx: anytype,
            comptime run_fn: fn (
                context: @TypeOf(run_ctx),
                reader: *Reader,
                change_summary: *TChangeSummary,
            ) anyerror!void,
            tracker: ?Tracker,
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            const debug_name_data = DebugNameData.init(options.owner, options.debug_name, null);
            const formatted = if (debug_name_data.hasOwnerPrefixAndName())
                try debug_name_data.formatDebugName(allocator, "")
            else
                null;
            errdefer if (formatted) |f| allocator.free(f);
            self.* = .{
                .allocator = allocator,
                .debug_name_data = debug_name_data,
                .formatted_debug_name = formatted,
                .location = location,
                .run_ctx = @ptrCast(@alignCast(run_ctx)),
                .run_fn = struct {
                    fn invoke(
                        context: *anyopaque,
                        reader: *Reader,
                        change_summary: *TChangeSummary,
                    ) anyerror!void {
                        const typed_ctx: @TypeOf(run_ctx) = @ptrCast(@alignCast(context));
                        return run_fn(typed_ctx, reader, change_summary);
                    }
                }.invoke,
                .tracker = tracker,
                .dependencies = .empty,
                .dependencies_to_be_removed = .empty,
                .change_summary = undefined,
                .reader_dispose_fn = options.reader_dispose_fn,
                .reader_dispose_context = options.reader_dispose_context,
                .on_destroy = options.on_destroy,
                .on_destroy_context = options.on_destroy_context,
            };
            if (tracker) |t| {
                self.change_summary = t.createChangeSummary(null);
                self.has_change_summary = true;
            }
            self.observer = .{ .context = self, .vtable = &observer_vtable };
            self.reader = .{ .context = self, .vtable = &reader_vtable };

            logging.handleAutorunCreated(self.erased(), location);
            self.run();

            return self;
        }

        pub fn dispose(self: *Self) void {
            if (self.disposed) return;
            self.disposed = true;
            for (self.dependencies.items) |dependency| dependency.removeObserver(&self.observer);
            self.dependencies.clearRetainingCapacity();
            self.disposeStores();
            logging.handleAutorunDisposed(self.erased());
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.dispose();
            self.destroyed = true;
            if (self.tracker) |tracker| {
                if (self.has_change_summary) tracker.destroyChangeSummary(&self.change_summary);
            }
            if (self.on_destroy) |callback| callback(self.on_destroy_context orelse @ptrCast(self));
            self.dependencies.deinit(self.allocator);
            self.dependencies_to_be_removed.deinit(self.allocator);
            if (self.formatted_debug_name) |formatted| self.allocator.free(formatted);
            self.allocator.destroy(self);
        }

        /// Disposes immediately and schedules `destroy()` once any active `run`
        /// or `endUpdate` finishes unwinding.
        pub fn requestDestroyWhenIdle(self: *Self) void {
            self.dispose();
            self.destroy_on_idle = true;
            if (!self.is_running and self.update_count == 0) {
                self.destroy();
            }
        }

        pub fn debugName(self: *const Self) []const u8 {
            if (self.formatted_debug_name) |formatted| return formatted;
            return self.debug_name_data.getDebugName("(anonymous)");
        }

        fn run(self: *Self) void {
            self.runImpl();
            if (self.destroy_on_idle and self.update_count == 0) {
                self.destroy();
            }
        }

        fn runImpl(self: *Self) void {
            const empty_set = self.dependencies_to_be_removed;
            self.dependencies_to_be_removed = self.dependencies;
            self.dependencies = empty_set;
            self.state = .up_to_date;

            var summary_ptr: *TChangeSummary = &self.change_summary;
            var previous: TChangeSummary = undefined;
            var discard_summary = false;
            var delayed_store_value: DisposableStore = undefined;
            var had_delayed_store = false;

            defer {
                if (!self.disposed) logging.handleAutorunFinished(self.erased());
                for (self.dependencies_to_be_removed.items) |dependency| dependency.removeObserver(&self.observer);
                self.dependencies_to_be_removed.clearRetainingCapacity();
            }

            if (self.disposed) return;
            logging.handleAutorunStarted(self.erased());

            if (self.delayed_store_initialized) {
                delayed_store_value = self.delayed_store;
                self.delayed_store_initialized = false;
                had_delayed_store = true;
            }

            self.is_running = true;
            if (self.tracker) |tracker| {
                tracker.beforeUpdate(&self.reader, summary_ptr) catch |err| {
                    deps.onBugIndicatingError(err, "autorun change tracker beforeUpdate");
                };
                previous = self.change_summary;
                self.change_summary = tracker.createChangeSummary(&previous);
                summary_ptr = &previous;
                discard_summary = true;
            }
            self.disposeStore();

            var reader = self.makeReader();
            self.run_fn(self.run_ctx, &reader, summary_ptr) catch |err| {
                deps.onBugIndicatingError(err, "autorun run");
            };
            self.is_running = false;

            if (had_delayed_store) delayed_store_value.deinit();
            if (discard_summary) {
                if (self.tracker) |tracker| tracker.destroyChangeSummary(summary_ptr);
            }
        }

        fn makeReader(self: *Self) Reader {
            return .{
                .reader = self.reader,
                .context = self,
                .store_fn = storeThunk,
                .delayed_store_fn = delayedStoreThunk,
                .dispose_fn = self.reader_dispose_fn,
                .dispose_context = self.reader_dispose_context,
            };
        }

        fn storeThunk(context: *anyopaque) *DisposableStore {
            return cast(context).getStore();
        }

        fn delayedStoreThunk(context: *anyopaque) *DisposableStore {
            return cast(context).getDelayedStore();
        }

        fn getStore(self: *Self) *DisposableStore {
            self.ensureNoRunning();
            if (self.disposed) @panic("Cannot access store after dispose");
            if (!self.store_initialized) {
                self.store = DisposableStore.init(self.allocator);
                self.store_initialized = true;
            }
            return &self.store;
        }

        fn getDelayedStore(self: *Self) *DisposableStore {
            self.ensureNoRunning();
            if (self.disposed) @panic("Cannot access store after dispose");
            if (!self.delayed_store_initialized) {
                self.delayed_store = DisposableStore.init(self.allocator);
                self.delayed_store_initialized = true;
            }
            return &self.delayed_store;
        }

        fn disposeStore(self: *Self) void {
            if (self.store_initialized) {
                self.store.deinit();
                self.store_initialized = false;
            }
        }

        fn disposeDelayedStore(self: *Self) void {
            if (self.delayed_store_initialized) {
                self.delayed_store.deinit();
                self.delayed_store_initialized = false;
            }
        }

        fn disposeStores(self: *Self) void {
            self.disposeStore();
            self.disposeDelayedStore();
        }

        fn ensureNoRunning(self: *Self) void {
            if (!self.is_running) {
                @panic("The reader object cannot be used outside its compute function!");
            }
        }

        // IObserver implementation

        pub fn beginUpdate(self: *Self, _: ErasedObservable) void {
            if (self.state == .up_to_date) {
                _ = self.checkIterations();
                self.state = .dependencies_might_have_changed;
            }
            self.update_count += 1;
        }

        pub fn endUpdate(self: *Self, _: ErasedObservable) void {
            if (self.update_count == 0) {
                deps.onBugIndicatingError(error.BugIndicatingError, "Autorun update count underflow");
                return;
            }
            if (self.update_count == 1) {
                self.iteration = 1;
                while (true) {
                    if (self.checkIterations()) {
                        self.update_count -= 1;
                        if (self.update_count == 0 and !self.is_running and self.destroy_on_idle) {
                            self.destroy();
                        }
                        return;
                    }
                    if (self.state == .dependencies_might_have_changed) {
                        self.state = .up_to_date;
                        var index: usize = 0;
                        while (index < self.dependencies.items.len) : (index += 1) {
                            const dependency = self.dependencies.items[index];
                            dependency.reportChanges();
                            if (self.state == .stale) break;
                        }
                    }
                    self.iteration += 1;
                    if (self.state != .up_to_date) {
                        self.runImpl();
                    }
                    if (self.state == .up_to_date) break;
                }
            }
            self.update_count -= 1;
            if (self.update_count == 0 and !self.is_running and self.destroy_on_idle) {
                self.destroy();
            }
        }

        pub fn handlePossibleChange(self: *Self, source: ErasedObservable) void {
            if (self.state == .up_to_date and self.isDependency(source)) {
                _ = self.checkIterations();
                self.state = .dependencies_might_have_changed;
            }
        }

        pub fn handleChange(self: *Self, source: ErasedObservable, change: ?*const anyopaque) void {
            if (self.isDependency(source)) {
                logging.handleAutorunDependencyChanged(self.erased(), source, change);

                var should_react: bool = true;
                if (self.tracker) |tracker| {
                    const change_context = changeTracker.IChangeContext{
                        .changed_observable = source,
                        .change = change,
                    };
                    should_react = tracker.handleChange(change_context, &self.change_summary) catch |err| blk: {
                        deps.onBugIndicatingError(err, "autorun change tracker handleChange");
                        break :blk false;
                    };
                }
                if (should_react) {
                    _ = self.checkIterations();
                    self.state = .stale;
                }
            }
        }

        fn isDependency(self: *Self, source: ErasedObservable) bool {
            return containsObservable(self.dependencies.items, source) and
                !containsObservable(self.dependencies_to_be_removed.items, source);
        }

        // IReader implementation

        fn readObservable(self: *Self, dependency: ErasedObservable, out: *anyopaque) void {
            self.ensureNoRunning();
            if (self.disposed) {
                dependency.getInto(out);
                return;
            }
            dependency.addObserver(&self.observer);
            dependency.getInto(out);
            if (!containsObservable(self.dependencies.items, dependency)) {
                self.dependencies.append(self.allocator, dependency) catch |err| {
                    deps.onUnexpectedError(err, "autorun dependency list");
                };
            }
            removeObservable(&self.dependencies_to_be_removed, dependency);
        }

        fn checkIterations(self: *Self) bool {
            if (self.iteration > 100) {
                deps.onBugIndicatingError(error.BugIndicatingError, "Autorun is stuck in an infinite update loop.");
                return true;
            }
            return false;
        }

        pub fn debugRerun(self: *Self) void {
            if (!self.is_running) {
                self.run();
            } else {
                self.state = .stale;
            }
        }

        pub fn debugDependencies(self: *const Self, allocator: Allocator) ?[]ErasedObservable {
            if (self.dependencies.items.len == 0) return null;
            return allocator.dupe(ErasedObservable, self.dependencies.items) catch null;
        }

        pub fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &observable_vtable };
        }

        const observer_vtable = IObserver.VTable{
            .begin_update = beginUpdateThunk,
            .end_update = endUpdateThunk,
            .handle_possible_change = handlePossibleChangeThunk,
            .handle_change = handleChangeThunk,
            .as_erased_observable = erasedThunk,
        };

        const reader_vtable = IReader.VTable{
            .read_observable = readObservableThunk,
        };

        const observable_vtable = ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = noop,
            .add_observer = noopAdd,
            .remove_observer = noopRemove,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugStateThunk,
            .debug_dependencies = debugDependenciesThunk,
            .destroy = destroyThunk,
        };

        fn cast(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn beginUpdateThunk(context: *anyopaque, observable: ErasedObservable) void {
            cast(context).beginUpdate(observable);
        }

        fn endUpdateThunk(context: *anyopaque, observable: ErasedObservable) void {
            cast(context).endUpdate(observable);
        }

        fn handlePossibleChangeThunk(context: *anyopaque, observable: ErasedObservable) void {
            cast(context).handlePossibleChange(observable);
        }

        fn handleChangeThunk(context: *anyopaque, dependency: ErasedObservable, change: ?*const anyopaque) void {
            cast(context).handleChange(dependency, change);
        }

        fn readObservableThunk(context: *anyopaque, dependency: ErasedObservable, out: *anyopaque) void {
            cast(context).readObservable(dependency, out);
        }

        fn erasedThunk(context: *anyopaque) ErasedObservable {
            return cast(context).erased();
        }

        fn getInto(_: *anyopaque, _: *anyopaque) void {}

        fn noop(_: *anyopaque) void {}

        fn noopAdd(_: *anyopaque, _: *const IObserver) void {}

        fn noopRemove(_: *anyopaque, _: *const IObserver) void {}

        fn debugNameThunk(context: *anyopaque) []const u8 {
            return cast(context).debugName();
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .autorun;
        }

        fn debugStateThunk(context: *anyopaque) []const u8 {
            return autorunStateToString(cast(context).state);
        }

        fn debugDependenciesThunk(context: *anyopaque, allocator: Allocator) ?[]ErasedObservable {
            return cast(context).debugDependencies(allocator);
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

pub fn containsObservable(items: []const ErasedObservable, observable: ErasedObservable) bool {
    for (items) |item| {
        if (item.sameAs(observable)) return true;
    }
    return false;
}

pub fn removeObservable(items: *std.ArrayList(ErasedObservable), observable: ErasedObservable) void {
    for (items.items, 0..) |item, index| {
        if (item.sameAs(observable)) {
            _ = items.orderedRemove(index);
            return;
        }
    }
}

test "AutorunState values match upstream" {
    try std.testing.expectEqual(@as(u8, 1), @backingInt(AutorunState.dependencies_might_have_changed));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(AutorunState.up_to_date));
}
