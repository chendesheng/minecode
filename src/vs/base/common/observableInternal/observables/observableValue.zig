// Port of `src/vs/base/common/observableInternal/observables/observableValue.ts`.
//
// Ownership adaptation: JavaScript observables and their values are garbage
// collected. The Zig value owns `T`; an optional `dispose_value` callback lets
// the owner release heap-backed values when they are replaced or when the
// observable is destroyed. The callback runs after observers were notified, so
// reactions observe the new value before the old one is released.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const baseObservable = @import("baseObservable.zig");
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

pub fn EqualityComparer(comptime T: type) type {
    return deps.EqualityComparer(T);
}

pub fn ObservableValue(comptime T: type, comptime TChange: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        base: BaseObservable,
        value: T,
        equality: EqualityComparer(T),
        dispose_value: ?*const fn (context: ?*anyopaque, allocator: Allocator, value: T) void,
        dispose_value_context: ?*anyopaque = null,
        disposed: bool = false,

        pub fn init(
            allocator: Allocator,
            debug_name_data: DebugNameData,
            initial_value: T,
            equality: EqualityComparer(T),
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .base = BaseObservable.init(
                    allocator,
                    debug_name_data,
                    location,
                    .{ .context = self },
                ),
                .value = initial_value,
                .equality = equality,
                .dispose_value = null,
            };
            self.base.self_handle = self.erased();
            logging.handleObservableCreated(self.erased(), location);
            return self;
        }

        pub fn destroy(self: *Self) void {
            if (self.disposed) return;
            self.disposed = true;
            std.debug.assert(self.base.observers.items.len == 0);
            if (self.dispose_value) |dispose| dispose(self.dispose_value_context, self.allocator, self.value);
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
            return self.base.debugName("ObservableValue");
        }

        pub fn get(self: *const Self) T {
            return self.value;
        }

        pub fn read(self: *const Self, reader: ?*const base.IReader) T {
            return self.observableConst().read(reader);
        }

        fn observableConst(self: *const Self) Observable(T) {
            return .{ .erased = .{ .context = @constCast(self), .vtable = &vtable } };
        }

        /// Port of upstream `set`. Equality suppression only applies when no
        /// explicit change reason is given.
        pub fn set(self: *Self, value: T, tx: ?ITransaction, change: ?TChange) void {
            if (change == null and self.equality(self.value, value)) return;

            if (tx) |existing| {
                const old_value = self.setImpl(value, existing, change);
                self.disposeOldValue(old_value, value);
            } else {
                var local = transaction.TransactionImpl.init(
                    self.allocator,
                    self.base.debugName("ObservableValue"),
                );
                const old_value = self.setImpl(value, local.interface(), change);
                local.finish();
                local.deinit();
                self.disposeOldValue(old_value, value);
            }
        }

        fn disposeOldValue(self: *Self, old_value: T, new_value: T) void {
            const dispose = self.dispose_value orelse return;
            if (deps.sameStorageValue(T, old_value, new_value)) return;
            dispose(self.dispose_value_context, self.allocator, old_value);
        }

        fn setImpl(self: *Self, value: T, tx: ITransaction, change: ?TChange) T {
            const old_value = self.value;
            self.value = value;
            logging.handleObservableUpdated(self.erased());

            var change_value = change;
            const change_ptr: ?*const anyopaque = if (change_value) |*c| @ptrCast(c) else null;
            const Ctx = struct {
                observable: ErasedObservable,
                tx: ITransaction,
                change_ptr: ?*const anyopaque,
                fn visit(ctx: @This(), observer: *const IObserver) void {
                    ctx.tx.updateObserver(observer, ctx.observable);
                    observer.handleChange(ctx.observable, ctx.change_ptr);
                }
            };
            baseObservable.forEachObserver(
                self.allocator,
                &self.base.observers,
                Ctx{ .observable = self.erased(), .tx = tx, .change_ptr = change_ptr },
                Ctx.visit,
            );
            return old_value;
        }

        pub fn addObserver(self: *Self, observer: *const IObserver) void {
            self.base.addObserver(observer);
        }

        pub fn removeObserver(self: *Self, observer: *const IObserver) void {
            self.base.removeObserver(observer);
        }

        pub fn reportChanges(self: *Self) void {
            _ = self.get();
        }

        pub fn debugValue(self: *const Self, allocator: Allocator) ?[]const u8 {
            return baseObservable.debugFormatValue(allocator, T, self.value);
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
            target.* = self.value;
        }

        fn reportChangesThunk(context: *anyopaque) void {
            cast(context).reportChanges();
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
            return .observable_value;
        }

        fn debugState(_: *anyopaque) []const u8 {
            return "upToDate";
        }

        fn debugValueThunk(context: *anyopaque, allocator: Allocator) ?[]const u8 {
            return cast(context).debugValue(allocator);
        }

        fn debugObserversThunk(context: *anyopaque, allocator: Allocator) ?[]*const IObserver {
            return cast(context).debugObservers(allocator);
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

/// Convenience constructor matching upstream `observableValue(name, value)`.
pub fn observableValue(
    comptime T: type,
    comptime TChange: type,
    allocator: Allocator,
    name: []const u8,
    initial_value: T,
    location: ?DebugLocation,
) !*ObservableValue(T, TChange) {
    return ObservableValue(T, TChange).init(
        allocator,
        DebugNameData.init(null, name, null),
        initial_value,
        deps.strictEquals(T),
        location,
    );
}

/// A disposable observable. Replacing or destroying the value invokes the
/// supplied disposer, mirroring upstream `disposableObservableValue`.
pub fn disposableObservableValue(
    comptime T: type,
    comptime TChange: type,
    allocator: Allocator,
    name: []const u8,
    initial_value: T,
    dispose_fn: *const fn (context: ?*anyopaque, allocator: Allocator, value: T) void,
    location: ?DebugLocation,
) !*ObservableValue(T, TChange) {
    const observable = try observableValue(T, TChange, allocator, name, initial_value, location);
    observable.dispose_value = dispose_fn;
    return observable;
}
