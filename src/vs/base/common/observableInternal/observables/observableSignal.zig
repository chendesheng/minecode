// Port of `src/vs/base/common/observableInternal/observables/observableSignal.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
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

/// A signal carries no value; triggering it invalidates observers. It can
/// carry a change delta that is passed to observers.
pub fn ObservableSignal(comptime TChange: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        base: BaseObservable,
        debug_name: []const u8,
        location: ?DebugLocation,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            name: []const u8,
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .base = BaseObservable.init(
                    allocator,
                    DebugNameData.init(null, name, null),
                    location,
                    .{ .context = self },
                ),
                .debug_name = name,
                .location = location,
            };
            self.base.self_handle = self.erased();
            logging.handleObservableCreated(self.erased(), location);
            return self;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            std.debug.assert(self.base.observers.items.len == 0);
            self.base.deinit();
            self.allocator.destroy(self);
        }

        pub fn observable(self: *Self) Observable(void) {
            return .{ .erased = self.erased() };
        }

        fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        pub fn debugName(self: *const Self) []const u8 {
            return self.debug_name;
        }

        pub fn trigger(self: *Self, tx: ?ITransaction, change: ?TChange) void {
            if (tx == null) {
                var local = transaction.TransactionImpl.init(self.allocator, self.debug_name);
                self.trigger(local.interface(), change);
                local.finish();
                local.deinit();
                return;
            }
            var change_value = change;
            const change_ptr: ?*const anyopaque = if (change_value) |*c| @ptrCast(c) else null;
            var index: usize = 0;
            while (index < self.base.observers.items.len) {
                const observer = self.base.observers.items[index];
                tx.?.updateObserver(observer, self.erased());
                observer.handleChange(self.erased(), change_ptr);
                if (index < self.base.observers.items.len and self.base.observers.items[index].sameAs(observer)) {
                    index += 1;
                }
            }
        }

        const vtable = ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = noop,
            .add_observer = addObserverThunk,
            .remove_observer = removeObserverThunk,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugState,
            .destroy = destroyThunk,
        };

        fn cast(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn getInto(_: *anyopaque, _: *anyopaque) void {}

        fn noop(_: *anyopaque) void {}

        fn addObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.addObserver(observer);
        }

        fn removeObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.removeObserver(observer);
        }

        fn debugNameThunk(context: *anyopaque) []const u8 {
            return cast(context).debugName();
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .signal;
        }

        fn debugState(_: *anyopaque) []const u8 {
            return "upToDate";
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

pub fn observableSignal(
    comptime TChange: type,
    allocator: Allocator,
    name: []const u8,
    location: ?DebugLocation,
) !*ObservableSignal(TChange) {
    return ObservableSignal(TChange).init(allocator, name, location);
}

test "observableSignal triggers observers" {
    const signal = try observableSignal(void, std.testing.allocator, "signal", null);
    defer signal.destroy();
    signal.trigger(null, null);
}
