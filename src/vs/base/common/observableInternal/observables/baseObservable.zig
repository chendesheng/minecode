// Port of `src/vs/base/common/observableInternal/observables/baseObservable.ts`.
//
// `BaseObservable` only owns the observer list and the observer lifecycle
// hooks; concrete observables embed it and expose their own `Observable(T)`
// handle. The upstream `ConvenientObservable` methods (`read`, `map`,
// `flatten`, `keepObserved`, `recomputeInitiallyAndOnChange`) are provided on
// the typed handle in `base.zig` and `utils/utils.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const base = @import("../base.zig");
const deps = @import("../commonFacade/deps.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const logging = @import("../logging/logging.zig");

pub const IObserver = base.IObserver;
pub const ErasedObservable = base.ErasedObservable;

pub const ObserverHooks = struct {
    context: *anyopaque,
    on_first_observer_added: *const fn (context: *anyopaque) void = noop,
    on_last_observer_removed: *const fn (context: *anyopaque) void = noop,

    fn noop(_: *anyopaque) void {}
};

/// Shared observer bookkeeping. Observers are kept in insertion order to match
/// JavaScript `Set` iteration; removal preserves the order of the rest.
pub const BaseObservable = struct {
    allocator: Allocator,
    observers: ArrayList(*const IObserver),
    hooks: ObserverHooks,
    debug_name_data: DebugNameData,
    location: ?DebugLocation,
    /// Erased handle of the concrete observable, assigned by the concrete
    /// constructor once the concrete pointer is stable. Used for logging.
    self_handle: ?ErasedObservable = null,
    has_hooks: bool = true,

    pub fn init(
        allocator: Allocator,
        debug_name_data: DebugNameData,
        location: ?DebugLocation,
        hooks: ObserverHooks,
    ) BaseObservable {
        return .{
            .allocator = allocator,
            .observers = ArrayList(*const IObserver).init(allocator),
            .hooks = hooks,
            .debug_name_data = debug_name_data,
            .location = location,
        };
    }

    pub fn deinit(self: *BaseObservable) void {
        // A live observable with observers must be detached before the owner
        // releases it; otherwise the observers would keep dangling pointers.
        std.debug.assert(self.observers.items.len == 0);
        self.observers.deinit();
    }

    pub fn addObserver(self: *BaseObservable, observer: *const IObserver) void {
        for (self.observers.items) |existing| {
            if (existing.sameAs(observer)) return;
        }
        const was_empty = self.observers.items.len == 0;
        self.observers.append(observer) catch |err| {
            deps.onUnexpectedError(err, "observable observer list");
            return;
        };
        if (was_empty) self.hooks.on_first_observer_added(self.hooks.context);
        if (self.self_handle) |handle| logging.handleListenerCountChanged(handle, self.observers.items.len);
    }

    pub fn removeObserver(self: *BaseObservable, observer: *const IObserver) void {
        var index: usize = 0;
        while (index < self.observers.items.len) : (index += 1) {
            if (self.observers.items[index].sameAs(observer)) {
                _ = self.observers.orderedRemove(index);
                if (self.observers.items.len == 0) self.hooks.on_last_observer_removed(self.hooks.context);
                if (self.self_handle) |handle| logging.handleListenerCountChanged(handle, self.observers.items.len);
                return;
            }
        }
    }

    pub fn hasObservers(self: *const BaseObservable) bool {
        return self.observers.items.len > 0;
    }

    pub fn debugGetObservers(self: *const BaseObservable, allocator: Allocator) ?[]*const IObserver {
        if (self.observers.items.len == 0) return null;
        return allocator.dupe(*const IObserver, self.observers.items) catch null;
    }
};

/// Iterates observers while allowing each notified observer to remove itself
/// or add another observer, matching JavaScript `Set` iteration behavior.
pub fn notifyChange(
    observers: *const ArrayList(*const IObserver),
    observable: ErasedObservable,
    change: ?*const anyopaque,
) void {
    var index: usize = 0;
    while (index < observers.items.len) {
        const observer = observers.items[index];
        observer.handleChange(observable, change);
        if (index < observers.items.len and observers.items[index].sameAs(observer)) {
            index += 1;
        }
    }
}

pub fn notifyPossibleChange(
    observers: *const ArrayList(*const IObserver),
    observable: ErasedObservable,
) void {
    var index: usize = 0;
    while (index < observers.items.len) {
        const observer = observers.items[index];
        observer.handlePossibleChange(observable);
        if (index < observers.items.len and observers.items[index].sameAs(observer)) {
            index += 1;
        }
    }
}

pub fn notifyBeginUpdate(
    observers: *const ArrayList(*const IObserver),
    observable: ErasedObservable,
) void {
    var index: usize = 0;
    while (index < observers.items.len) {
        const observer = observers.items[index];
        observer.beginUpdate(observable);
        if (index < observers.items.len and observers.items[index].sameAs(observer)) {
            index += 1;
        }
    }
}

pub fn notifyEndUpdate(
    observers: *const ArrayList(*const IObserver),
    observable: ErasedObservable,
) void {
    var index: usize = 0;
    while (index < observers.items.len) {
        const observer = observers.items[index];
        observer.endUpdate(observable);
        if (index < observers.items.len and observers.items[index].sameAs(observer)) {
            index += 1;
        }
    }
}

/// Creates an owned string for debug output. Never returns a borrowed slice;
/// callers free non-null results with the same allocator.
pub fn debugFormatValue(
    allocator: Allocator,
    comptime T: type,
    value: T,
) ?[]const u8 {
    return std.fmt.allocPrint(allocator, "{any}", .{value}) catch null;
}
