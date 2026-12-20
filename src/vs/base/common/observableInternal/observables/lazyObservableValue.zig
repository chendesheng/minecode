// Port of `src/vs/base/common/observableInternal/observables/lazyObservableValue.ts`.
//
// The lazy value owns `T` like `ObservableValue`; the optional disposer runs
// after the new value was published and observers were notified.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const base = @import("../base.zig");
const baseObservable = @import("../observables/baseObservable.zig");
const deps = @import("../commonFacade/deps.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const logging = @import("../logging/logging.zig");
const transaction = @import("../transaction.zig");

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const ITransaction = base.ITransaction;
const BaseObservable = baseObservable.BaseObservable;

pub fn LazyObservableValue(comptime T: type, comptime TChange: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        base: BaseObservable,
        value: T,
        equality: deps.EqualityComparer(T),
        dispose_value: ?*const fn (context: ?*anyopaque, allocator: Allocator, value: T) void,
        dispose_value_context: ?*anyopaque = null,
        is_up_to_date: bool = true,
        deltas: ArrayList(TChange),
        update_counter: usize = 0,
        tx_observer: IObserver = undefined,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            debug_name_data: DebugNameData,
            initial_value: T,
            equality: deps.EqualityComparer(T),
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .base = BaseObservable.init(allocator, debug_name_data, location, .{ .context = self }),
                .value = initial_value,
                .equality = equality,
                .dispose_value = null,
                .deltas = ArrayList(TChange).init(allocator),
            };
            self.tx_observer = .{ .context = self, .vtable = &tx_observer_vtable };
            self.base.self_handle = self.erased();
            logging.handleObservableCreated(self.erased(), location);
            return self;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            std.debug.assert(self.base.observerCount() == 0);
            if (self.dispose_value) |dispose| dispose(self.dispose_value_context, self.allocator, self.value);
            self.deltas.deinit();
            self.base.deinit();
            self.allocator.destroy(self);
        }

        pub fn observable(self: *Self) Observable(T) {
            return .{ .erased = self.erased() };
        }

        fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        pub fn debugName(self: *Self) []const u8 {
            return self.base.debugName("LazyObservableValue");
        }

        pub fn get(self: *Self) T {
            self.update();
            return self.value;
        }

        fn update(self: *Self) void {
            if (self.is_up_to_date) return;
            self.is_up_to_date = true;

            if (self.deltas.items.len > 0) {
                for (self.deltas.items) |change| {
                    logging.handleObservableUpdated(self.erased());
                    var change_value = change;
                    const change_ptr: ?*const anyopaque = @ptrCast(&change_value);
                    self.base.notifyChange(self.erased(), change_ptr);
                }
                self.deltas.clearRetainingCapacity();
            } else {
                logging.handleObservableUpdated(self.erased());
                self.base.notifyChange(self.erased(), null);
            }
        }

        fn beginUpdate(self: *Self) void {
            self.update_counter += 1;
            if (self.update_counter == 1) {
                self.base.notifyBeginUpdate(self.erased());
            }
        }

        fn endUpdate(self: *Self) void {
            if (self.update_counter == 0) {
                deps.onBugIndicatingError(error.BugIndicatingError, "LazyObservableValue update count underflow");
                return;
            }
            self.update_counter -= 1;
            if (self.update_counter == 0) {
                self.update();
                const Ctx = struct {
                    observable: ErasedObservable,
                    fn visit(ctx: @This(), observer: *const IObserver) void {
                        observer.endUpdate(ctx.observable);
                    }
                };
                // End update could change the observer list.
                self.base.forEachObserverSnapshot(Ctx{ .observable = self.erased() }, Ctx.visit);
            }
        }

        pub fn set(self: *Self, value: T, tx: ?ITransaction, change: ?TChange) void {
            if (change == null and self.equality(self.value, value)) return;

            const old_value = self.value;
            if (tx) |existing| {
                self.setImpl(value, existing, change);
                self.disposeOldValue(old_value, value);
            } else if (!self.base.hasObservers() and logging.getLogger() == null) {
                self.value = value;
                self.is_up_to_date = true;
                self.deltas.clearRetainingCapacity();
                self.disposeOldValue(old_value, value);
            } else {
                const tx_name = if (logging.getLogger() != null) self.debugName() else null;
                var local = transaction.TransactionImpl.init(self.allocator, tx_name);
                self.setImpl(value, local.interface(), change);
                local.finish();
                local.deinit();
                self.disposeOldValue(old_value, value);
            }
        }

        fn setImpl(self: *Self, value: T, tx: ITransaction, change: ?TChange) void {
            self.is_up_to_date = false;
            self.value = value;
            if (change) |delta| {
                self.deltas.append(delta) catch |err| {
                    deps.onUnexpectedError(err, "lazy observable delta list");
                };
            }
            tx.updateObserver(&self.tx_observer, self.erased());
            if (self.update_counter > 1) {
                self.base.notifyPossibleChange(self.erased());
            }
        }

        fn disposeOldValue(self: *Self, old_value: T, new_value: T) void {
            if (self.dispose_value) |dispose| {
                if (!deps.sameStorageValue(T, old_value, new_value)) dispose(self.dispose_value_context, self.allocator, old_value);
            }
        }

        pub fn addObserver(self: *Self, observer: *const IObserver) void {
            if (self.update_counter == 0) {
                self.base.addObserver(observer);
                return;
            }
            if (self.base.addObserverEx(observer)) {
                observer.beginUpdate(self.erased());
            }
        }

        pub fn removeObserver(self: *Self, observer: *const IObserver) void {
            if (self.update_counter == 0) {
                self.base.removeObserver(observer);
                return;
            }
            if (self.base.removeObserverEx(observer)) {
                observer.endUpdate(self.erased());
            }
        }

        const tx_observer_vtable = IObserver.VTable{
            .begin_update = beginUpdateThunk,
            .end_update = endUpdateThunk,
            .handle_possible_change = noopPossible,
            .handle_change = noopChange,
        };

        fn beginUpdateThunk(context: *anyopaque, _: ErasedObservable) void {
            cast(context).beginUpdate();
        }

        fn endUpdateThunk(context: *anyopaque, _: ErasedObservable) void {
            cast(context).endUpdate();
        }

        fn noopPossible(_: *anyopaque, _: ErasedObservable) void {}

        fn noopChange(_: *anyopaque, _: ErasedObservable, _: ?*const anyopaque) void {}

        const vtable = ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = reportChangesThunk,
            .add_observer = addObserverThunk,
            .remove_observer = removeObserverThunk,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugState,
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
            cast(context).addObserver(observer);
        }

        fn removeObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).removeObserver(observer);
        }

        fn debugNameThunk(context: *anyopaque) []const u8 {
            return cast(context).debugName();
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .lazy_observable_value;
        }

        fn debugState(context: *anyopaque) []const u8 {
            return if (cast(context).is_up_to_date) "upToDate" else "stale";
        }

        fn debugValueThunk(context: *anyopaque, allocator: Allocator) ?[]const u8 {
            return baseObservable.debugFormatValue(allocator, T, cast(context).value);
        }

        fn debugObserversThunk(context: *anyopaque, allocator: Allocator) ?[]*const IObserver {
            return cast(context).base.debugGetObservers(allocator);
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}
