// Port of `src/vs/base/common/observableInternal/observables/derivedImpl.ts`.
//
// The upstream state machine is translated literally: the derived is both an
// `IObserver` and an `IReader`, swaps its dependency set on every
// recomputation, and keeps the old dependencies observed until the new compute
// function finished. Change summaries are created and destroyed through the
// change tracker instead of the JavaScript garbage collector.
//
// Adaptation: when a compute function fails before producing its first value,
// upstream returns `undefined`; Zig cannot return an uninitialized `T`, so the
// failure is reported and a subsequent read panics with a clear message.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const base = @import("../base.zig");
const baseObservable = @import("baseObservable.zig");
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
const ITransaction = base.ITransaction;
const BaseObservable = baseObservable.BaseObservable;
const DisposableStore = base.DisposableStore;

pub const DerivedState = enum(u8) {
    /// Initial state, no previous value, recomputation needed.
    initial = 0,
    /// A dependency could have changed; ask them whether they changed.
    dependencies_might_have_changed = 1,
    /// A dependency changed and we need to recompute.
    stale = 2,
    /// No change reported, the cached value is up to date.
    up_to_date = 3,
};

pub fn derivedStateToString(state: DerivedState) []const u8 {
    return switch (state) {
        .initial => "initial",
        .dependencies_might_have_changed => "dependenciesMightHaveChanged",
        .stale => "stale",
        .up_to_date => "upToDate",
    };
}

/// Port of upstream `IDerivedReader<TChange>`.
pub fn DerivedReader(comptime TChange: type) type {
    return struct {
        reader: IReader,
        context: *anyopaque,
        report_change_fn: *const fn (context: *anyopaque, change: ?TChange) void,
        store_fn: *const fn (context: *anyopaque) *DisposableStore,
        delayed_store_fn: *const fn (context: *anyopaque) *DisposableStore,

        pub fn read(self: *const @This(), comptime T: type, observable: Observable(T)) T {
            return self.reader.read(T, observable);
        }

        /// Reports a change delta, or forces a change even when the new value
        /// equals the old value.
        pub fn reportChange(self: *const @This(), change: TChange) void {
            self.report_change_fn(self.context, change);
        }

        pub fn store(self: *const @This()) *DisposableStore {
            return self.store_fn(self.context);
        }

        pub fn delayedStore(self: *const @This()) *DisposableStore {
            return self.delayed_store_fn(self.context);
        }
    };
}

pub fn DerivedOptions(comptime T: type) type {
    return struct {
        owner: ?*const @import("../debugName.zig").DebugOwner = null,
        debug_name: ?[]const u8 = null,
        equality: deps.EqualityComparer(T) = deps.strictEquals(T),
        dispose_value: ?*const fn (context: ?*anyopaque, allocator: Allocator, value: T) void = null,
        dispose_value_context: ?*anyopaque = null,
        on_last_observer_removed: ?*const fn (context: *anyopaque) void = null,
        on_last_observer_context: ?*anyopaque = null,
        on_destroy: ?*const fn (context: *anyopaque) void = null,
        on_destroy_context: ?*anyopaque = null,
    };
}

pub fn Derived(comptime T: type, comptime TChangeSummary: type, comptime TChange: type) type {
    return struct {
        const Self = @This();
        const Tracker = changeTracker.IChangeTracker(TChangeSummary);

        allocator: Allocator,
        base: BaseObservable,
        debug_name_data: DebugNameData,
        location: ?DebugLocation,

        compute_ctx: *anyopaque,
        compute_fn: *const fn (
            context: *anyopaque,
            reader: *DerivedReader(TChange),
            change_summary: *TChangeSummary,
        ) anyerror!T,
        tracker: ?Tracker,
        handle_last_observer_removed: ?*const fn (context: *anyopaque) void,
        handle_last_observer_context: *anyopaque,
        handle_destroy: ?*const fn (context: *anyopaque) void,
        handle_destroy_context: ?*anyopaque,
        equality: deps.EqualityComparer(T),
        dispose_value: ?*const fn (context: ?*anyopaque, allocator: Allocator, value: T) void,
        dispose_value_context: ?*anyopaque,

        state: DerivedState = .initial,
        value: T = undefined,
        has_value: bool = false,
        update_count: usize = 0,
        is_updating: bool = false,
        is_computing: bool = false,
        did_report_change: bool = false,
        is_in_before_update: bool = false,
        is_reader_valid: bool = false,
        destroyed: bool = false,

        dependencies: ArrayList(ErasedObservable),
        dependencies_to_be_removed: ArrayList(ErasedObservable),
        change_summary: TChangeSummary,
        has_change_summary: bool = false,

        store: DisposableStore = undefined,
        store_initialized: bool = false,
        delayed_store: DisposableStore = undefined,
        delayed_store_initialized: bool = false,

        removed_observer_to_call_end_update_on: ?ArrayList(*const IObserver) = null,

        observer: IObserver = undefined,
        reader: IReader = undefined,

        pub fn init(
            allocator: Allocator,
            options: DerivedOptions(T),
            compute_ctx: anytype,
            comptime compute_fn: fn (
                context: @TypeOf(compute_ctx),
                reader: *DerivedReader(TChange),
                change_summary: *TChangeSummary,
            ) anyerror!T,
            tracker: ?Tracker,
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .base = BaseObservable.init(
                    allocator,
                    DebugNameData.init(options.owner, options.debug_name, null),
                    location,
                    .{
                        .context = self,
                        .on_last_observer_removed = onLastObserverRemovedHook,
                    },
                ),
                .debug_name_data = DebugNameData.init(options.owner, options.debug_name, null),
                .location = location,
                .compute_ctx = @ptrCast(@alignCast(compute_ctx)),
                .compute_fn = struct {
                    fn invoke(
                        context: *anyopaque,
                        reader: *DerivedReader(TChange),
                        change_summary: *TChangeSummary,
                    ) anyerror!T {
                        const typed_ctx: @TypeOf(compute_ctx) = @ptrCast(@alignCast(context));
                        return compute_fn(typed_ctx, reader, change_summary);
                    }
                }.invoke,
                .tracker = tracker,
                .handle_last_observer_removed = options.on_last_observer_removed,
                .handle_last_observer_context = options.on_last_observer_context orelse @ptrCast(self),
                .handle_destroy = options.on_destroy,
                .handle_destroy_context = options.on_destroy_context,
                .equality = options.equality,
                .dispose_value = options.dispose_value,
                .dispose_value_context = options.dispose_value_context,
                .dependencies = ArrayList(ErasedObservable).init(allocator),
                .dependencies_to_be_removed = ArrayList(ErasedObservable).init(allocator),
                .change_summary = undefined,
            };
            if (tracker) |t| {
                self.change_summary = t.createChangeSummary(null);
                self.has_change_summary = true;
            } else {
                self.change_summary = undefined;
            }
            self.observer = .{
                .context = self,
                .vtable = &observer_vtable,
            };
            self.reader = .{
                .context = self,
                .vtable = &reader_vtable,
            };
            self.base.self_handle = self.erased();
            logging.handleObservableCreated(self.erased(), location);
            return self;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            std.debug.assert(self.base.observers.items.len == 0);
            for (self.dependencies.items) |dependency| dependency.removeObserver(&self.observer);
            self.dependencies.clearRetainingCapacity();
            self.dependencies_to_be_removed.clearRetainingCapacity();
            if (self.removed_observer_to_call_end_update_on) |*removed| {
                removed.deinit();
                self.removed_observer_to_call_end_update_on = null;
            }
            self.disposeCachedValue();
            self.disposeStores();
            if (self.tracker) |tracker| {
                if (self.has_change_summary) tracker.destroyChangeSummary(&self.change_summary);
            }
            if (self.handle_destroy) |callback| callback(self.handle_destroy_context orelse @ptrCast(self));
            self.dependencies.deinit();
            self.dependencies_to_be_removed.deinit();
            self.base.deinit();
            self.allocator.destroy(self);
        }

        pub fn observable(self: *Self) Observable(T) {
            return .{ .erased = self.erased() };
        }

        pub fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        pub fn debugName(self: *const Self) []const u8 {
            return self.base.debug_name_data.getDebugName("(anonymous)");
        }

        pub fn get(self: *Self) T {
            if (self.base.observers.items.len == 0) {
                // Without observers nothing keeps the cache coherent; compute
                // from scratch and clean up the temporary subscriptions.
                self.is_reader_valid = true;
                defer {
                    self.is_reader_valid = false;
                    self.onLastObserverRemoved();
                }
                var summary: TChangeSummary = undefined;
                var has_summary = false;
                if (self.tracker) |tracker| {
                    summary = tracker.createChangeSummary(null);
                    has_summary = true;
                    tracker.beforeUpdate(&self.reader, &summary) catch |err| {
                        deps.onBugIndicatingError(err, "derived change tracker beforeUpdate");
                    };
                }
                defer if (has_summary) {
                    if (self.tracker) |tracker| tracker.destroyChangeSummary(&summary);
                };
                var reader = self.makeDerivedReader();
                const result = self.compute_fn(self.compute_ctx, &reader, &summary) catch |err| {
                    deps.onBugIndicatingError(err, "derived compute");
                    if (!self.has_value) {
                        @panic("Derived compute function failed before producing a value");
                    }
                    return self.value;
                };
                // The value is not cached without observers. Owners that need
                // to dispose the uncached result (for example
                // `derivedDisposable`) do so from `onLastObserverRemoved`.
                return result;
            }

            while (true) {
                if (self.state == .dependencies_might_have_changed) {
                    var index: usize = 0;
                    while (index < self.dependencies.items.len) : (index += 1) {
                        const dependency = self.dependencies.items[index];
                        dependency.reportChanges();
                        if (self.state == .stale) break;
                    }
                }
                if (self.state == .dependencies_might_have_changed) {
                    self.state = .up_to_date;
                }
                if (self.state != .up_to_date) {
                    self.recompute();
                }
                if (self.state == .up_to_date) break;
            }
            if (!self.has_value) {
                @panic("Derived has no value");
            }
            return self.value;
        }

        fn makeDerivedReader(self: *Self) DerivedReader(TChange) {
            return .{
                .reader = self.reader,
                .context = self,
                .report_change_fn = reportChangeThunk,
                .store_fn = storeThunk,
                .delayed_store_fn = delayedStoreThunk,
            };
        }

        fn reportChangeThunk(context: *anyopaque, change: ?TChange) void {
            const self = cast(context);
            self.reportChange(change);
        }

        fn storeThunk(context: *anyopaque) *DisposableStore {
            return cast(context).getStore();
        }

        fn delayedStoreThunk(context: *anyopaque) *DisposableStore {
            return cast(context).getDelayedStore();
        }

        fn recompute(self: *Self) void {
            var did_change = false;
            self.is_computing = true;
            self.did_report_change = false;

            const empty_set = self.dependencies_to_be_removed;
            self.dependencies_to_be_removed = self.dependencies;
            self.dependencies = empty_set;

            var old_value: T = undefined;
            var had_value = false;
            var compute_succeeded = false;

            defer {
                self.is_computing = false;
                if (!self.did_report_change and did_change) {
                    baseObservable.notifyChange(&self.base.observers, self.erased(), null);
                } else {
                    self.did_report_change = false;
                }
                if (compute_succeeded and had_value) {
                    if (self.dispose_value) |dispose| {
                        if (!deps.strictEqualsValue(T, old_value, self.value)) dispose(self.dispose_value_context, self.allocator, old_value);
                    }
                }
            }

            // Upstream sets `_isReaderValid` before `beforeUpdate`, because
            // change trackers read their observables through this reader.
            self.is_reader_valid = true;
            defer self.is_reader_valid = false;

            var summary_ptr: *TChangeSummary = &self.change_summary;
            var discard_summary = false;
            if (self.tracker) |tracker| {
                self.is_in_before_update = true;
                tracker.beforeUpdate(&self.reader, summary_ptr) catch |err| {
                    deps.onBugIndicatingError(err, "derived change tracker beforeUpdate");
                };
                self.is_in_before_update = false;
                var previous = self.change_summary;
                self.change_summary = tracker.createChangeSummary(&previous);
                // The previous summary is consumed by this compute run.
                summary_ptr = &previous;
                discard_summary = true;
            }

            had_value = self.has_value;
            old_value = self.value;
            self.state = .up_to_date;

            const delayed_store_was_initialized = self.delayed_store_initialized;
            var delayed_store_value: DisposableStore = undefined;
            if (delayed_store_was_initialized) {
                delayed_store_value = self.delayed_store;
                self.delayed_store_initialized = false;
            }

            self.disposeStore();

            var reader = self.makeDerivedReader();
            const computed = self.compute_fn(self.compute_ctx, &reader, summary_ptr) catch |err| {
                deps.onBugIndicatingError(err, "derived compute");
                self.cleanupDependenciesAfterCompute();
                if (delayed_store_was_initialized) {
                    delayed_store_value.deinit();
                }
                if (discard_summary) {
                    if (self.tracker) |tracker| tracker.destroyChangeSummary(summary_ptr);
                }
                return;
            };

            self.value = computed;
            self.has_value = true;
            compute_succeeded = true;

            self.cleanupDependenciesAfterCompute();
            if (delayed_store_was_initialized) delayed_store_value.deinit();
            if (discard_summary) {
                if (self.tracker) |tracker| tracker.destroyChangeSummary(summary_ptr);
            }

            did_change = self.did_report_change or (had_value and !self.equality(old_value, self.value));
            logging.handleObservableUpdated(self.erased());
        }

        fn cleanupDependenciesAfterCompute(self: *Self) void {
            for (self.dependencies_to_be_removed.items) |dependency| {
                dependency.removeObserver(&self.observer);
            }
            self.dependencies_to_be_removed.clearRetainingCapacity();
        }

        fn disposeCachedValue(self: *Self) void {
            if (!self.has_value) return;
            if (self.dispose_value) |dispose| dispose(self.dispose_value_context, self.allocator, self.value);
            self.has_value = false;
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

        fn getStore(self: *Self) *DisposableStore {
            if (!self.is_reader_valid) {
                @panic("The reader object cannot be used outside its compute function!");
            }
            if (!self.store_initialized) {
                self.store = DisposableStore.init(self.allocator);
                self.store_initialized = true;
            }
            return &self.store;
        }

        fn getDelayedStore(self: *Self) *DisposableStore {
            if (!self.is_reader_valid) {
                @panic("The reader object cannot be used outside its compute function!");
            }
            if (!self.delayed_store_initialized) {
                self.delayed_store = DisposableStore.init(self.allocator);
                self.delayed_store_initialized = true;
            }
            return &self.delayed_store;
        }

        fn onLastObserverRemoved(self: *Self) void {
            if (self.destroyed) return;
            self.state = .initial;
            self.disposeCachedValue();
            logging.handleDerivedCleared(self.erased());
            for (self.dependencies.items) |dependency| dependency.removeObserver(&self.observer);
            self.dependencies.clearRetainingCapacity();
            self.dependencies_to_be_removed.clearRetainingCapacity();
            self.disposeStores();
            if (self.handle_last_observer_removed) |callback| callback(self.handle_last_observer_context);
        }

        fn onLastObserverRemovedHook(context: *anyopaque) void {
            cast(context).onLastObserverRemoved();
        }

        // IObserver implementation

        pub fn beginUpdate(self: *Self, _: ErasedObservable) void {
            if (self.is_updating) {
                deps.onBugIndicatingError(error.BugIndicatingError, "Cyclic deriveds are not supported yet!");
                return;
            }
            self.update_count += 1;
            self.is_updating = true;
            defer self.is_updating = false;

            const propagate_begin_update = self.update_count == 1;
            if (self.state == .up_to_date) {
                self.state = .dependencies_might_have_changed;
                if (!propagate_begin_update) {
                    baseObservable.notifyPossibleChange(&self.base.observers, self.erased());
                }
            }
            if (propagate_begin_update) {
                baseObservable.notifyBeginUpdate(&self.base.observers, self.erased());
            }
        }

        pub fn endUpdate(self: *Self, _: ErasedObservable) void {
            if (self.update_count == 0) {
                deps.onBugIndicatingError(error.BugIndicatingError, "Derived update count underflow");
                return;
            }
            self.update_count -= 1;
            if (self.update_count == 0) {
                // End update could change the observer list.
                const observers = self.allocator.dupe(*const IObserver, self.base.observers.items) catch |err| {
                    deps.onUnexpectedError(err, "derived observer snapshot");
                    return;
                };
                defer self.allocator.free(observers);
                for (observers) |observer| observer.endUpdate(self.erased());

                if (self.removed_observer_to_call_end_update_on) |*removed| {
                    const removed_slice = self.allocator.dupe(*const IObserver, removed.items) catch |err| {
                        deps.onUnexpectedError(err, "derived removed observer snapshot");
                        return;
                    };
                    defer self.allocator.free(removed_slice);
                    removed.deinit();
                    self.removed_observer_to_call_end_update_on = null;
                    for (removed_slice) |observer| observer.endUpdate(self.erased());
                }
            }
        }

        pub fn handlePossibleChange(self: *Self, source: ErasedObservable) void {
            if (self.state == .up_to_date and
                containsObservable(self.dependencies.items, source) and
                !containsObservable(self.dependencies_to_be_removed.items, source))
            {
                self.state = .dependencies_might_have_changed;
                baseObservable.notifyPossibleChange(&self.base.observers, self.erased());
            }
        }

        pub fn handleChange(self: *Self, source: ErasedObservable, change: ?*const anyopaque) void {
            if ((containsObservable(self.dependencies.items, source) and
                !containsObservable(self.dependencies_to_be_removed.items, source)) or
                self.is_in_before_update)
            {
                logging.handleDerivedDependencyChanged(self.erased(), source, change);

                var should_react = false;
                if (self.tracker) |tracker| {
                    const change_context = changeTracker.IChangeContext{
                        .changed_observable = source,
                        .change = change,
                    };
                    should_react = tracker.handleChange(change_context, &self.change_summary) catch |err| blk: {
                        deps.onBugIndicatingError(err, "derived change tracker handleChange");
                        break :blk false;
                    };
                } else {
                    should_react = true;
                }

                const was_up_to_date = self.state == .up_to_date;
                if (should_react and (self.state == .dependencies_might_have_changed or was_up_to_date)) {
                    self.state = .stale;
                    if (was_up_to_date) {
                        baseObservable.notifyPossibleChange(&self.base.observers, self.erased());
                    }
                }
            }
        }

        // IReader implementation

        fn ensureReaderValid(self: *Self) void {
            if (!self.is_reader_valid) {
                @panic("The reader object cannot be used outside its compute function!");
            }
        }

        fn readObservable(self: *Self, dependency: ErasedObservable, out: *anyopaque) void {
            self.ensureReaderValid();

            // Subscribe before getting the value to enable caching.
            dependency.addObserver(&self.observer);
            dependency.getInto(out);
            if (!containsObservable(self.dependencies.items, dependency)) {
                self.dependencies.append(dependency) catch |err| {
                    deps.onUnexpectedError(err, "derived dependency list");
                };
            }
            removeObservable(&self.dependencies_to_be_removed, dependency);
        }

        pub fn reportChange(self: *Self, change: ?TChange) void {
            self.ensureReaderValid();
            self.did_report_change = true;
            var change_value = change;
            const change_ptr: ?*const anyopaque = if (change_value) |*c| @ptrCast(c) else null;
            baseObservable.notifyChange(&self.base.observers, self.erased(), change_ptr);
        }

        pub fn addObserver(self: *Self, observer: *const IObserver) void {
            const should_call_begin_update = !hasObserver(&self.base.observers, observer) and self.update_count > 0;
            self.base.addObserver(observer);
            if (should_call_begin_update) {
                var already_removed = false;
                if (self.removed_observer_to_call_end_update_on) |*removed| {
                    for (removed.items, 0..) |existing, index| {
                        if (existing.sameAs(observer)) {
                            _ = removed.orderedRemove(index);
                            already_removed = true;
                            break;
                        }
                    }
                }
                if (!already_removed) observer.beginUpdate(self.erased());
            }
        }

        pub fn removeObserver(self: *Self, observer: *const IObserver) void {
            if (hasObserver(&self.base.observers, observer) and self.update_count > 0) {
                if (self.removed_observer_to_call_end_update_on == null) {
                    self.removed_observer_to_call_end_update_on = ArrayList(*const IObserver).init(self.allocator);
                }
                self.removed_observer_to_call_end_update_on.?.append(observer) catch |err| {
                    deps.onUnexpectedError(err, "derived removed observer list");
                };
            }
            self.base.removeObserver(observer);
        }

        /// Port of upstream `Derived.setValue` used by `DerivedWithSetter`.
        pub fn setValue(self: *Self, new_value: T, tx: ITransaction, change: ?TChange) void {
            if (self.has_value and self.dispose_value) |dispose| {
                if (!deps.strictEqualsValue(T, self.value, new_value)) dispose(self.dispose_value_context, self.allocator, self.value);
            }
            self.value = new_value;
            self.has_value = true;
            var change_value = change;
            const change_ptr: ?*const anyopaque = if (change_value) |*c| @ptrCast(c) else null;
            var index: usize = 0;
            while (index < self.base.observers.items.len) {
                const observer = self.base.observers.items[index];
                tx.updateObserver(observer, self.erased());
                observer.handleChange(self.erased(), change_ptr);
                if (index < self.base.observers.items.len and self.base.observers.items[index].sameAs(observer)) {
                    index += 1;
                }
            }
        }

        pub fn debugRecompute(self: *Self) void {
            self.beginUpdate(self.erased());
            defer self.endUpdate(self.erased());
            if (!self.is_computing) {
                self.recompute();
            } else {
                self.state = .stale;
            }
        }

        pub fn debugValue(self: *const Self, allocator: Allocator) ?[]const u8 {
            if (!self.has_value) return null;
            return baseObservable.debugFormatValue(allocator, T, self.value);
        }

        pub fn debugDependencies(self: *const Self, allocator: Allocator) ?[]ErasedObservable {
            if (self.dependencies.items.len == 0) return null;
            return allocator.dupe(ErasedObservable, self.dependencies.items) catch null;
        }

        pub fn debugObservers(self: *const Self, allocator: Allocator) ?[]*const IObserver {
            return self.base.debugGetObservers(allocator);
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
            .debug_dependencies = debugDependenciesThunk,
            .debug_observers = debugObserversThunk,
            .destroy = destroyThunk,
        };

        const observer_vtable = IObserver.VTable{
            .begin_update = beginUpdateThunk,
            .end_update = endUpdateThunk,
            .handle_possible_change = handlePossibleChangeThunk,
            .handle_change = handleChangeThunk,
        };

        const reader_vtable = IReader.VTable{
            .read_observable = readObservableThunk,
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
            cast(context).addObserver(observer);
        }

        fn removeObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).removeObserver(observer);
        }

        fn debugNameThunk(context: *anyopaque) []const u8 {
            return cast(context).debugName();
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .derived;
        }

        fn debugStateThunk(context: *anyopaque) []const u8 {
            return derivedStateToString(cast(context).state);
        }

        fn debugValueThunk(context: *anyopaque, allocator: Allocator) ?[]const u8 {
            return cast(context).debugValue(allocator);
        }

        fn debugDependenciesThunk(context: *anyopaque, allocator: Allocator) ?[]ErasedObservable {
            return cast(context).debugDependencies(allocator);
        }

        fn debugObserversThunk(context: *anyopaque, allocator: Allocator) ?[]*const IObserver {
            return cast(context).debugObservers(allocator);
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }

        fn beginUpdateThunk(context: *anyopaque, dependency: ErasedObservable) void {
            cast(context).beginUpdate(dependency);
        }

        fn endUpdateThunk(context: *anyopaque, dependency: ErasedObservable) void {
            cast(context).endUpdate(dependency);
        }

        fn handlePossibleChangeThunk(context: *anyopaque, dependency: ErasedObservable) void {
            cast(context).handlePossibleChange(dependency);
        }

        fn handleChangeThunk(context: *anyopaque, dependency: ErasedObservable, change: ?*const anyopaque) void {
            cast(context).handleChange(dependency, change);
        }

        fn readObservableThunk(context: *anyopaque, dependency: ErasedObservable, out: *anyopaque) void {
            cast(context).readObservable(dependency, out);
        }
    };
}

pub fn containsObservable(items: []const ErasedObservable, observable: ErasedObservable) bool {
    for (items) |item| {
        if (item.sameAs(observable)) return true;
    }
    return false;
}

pub fn removeObservable(items: *ArrayList(ErasedObservable), observable: ErasedObservable) void {
    for (items.items, 0..) |item, index| {
        if (item.sameAs(observable)) {
            _ = items.orderedRemove(index);
            return;
        }
    }
}

fn hasObserver(items: *const ArrayList(*const IObserver), observer: *const IObserver) bool {
    for (items.items) |item| {
        if (item.sameAs(observer)) return true;
    }
    return false;
}

test "DerivedState values match upstream" {
    try std.testing.expectEqual(@as(u8, 0), @backingInt(DerivedState.initial));
    try std.testing.expectEqual(@as(u8, 3), @backingInt(DerivedState.up_to_date));
}
