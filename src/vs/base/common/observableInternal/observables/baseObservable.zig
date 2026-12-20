// Port of `src/vs/base/common/observableInternal/observables/baseObservable.ts`.
//
// `BaseObservable` only owns the observer list and the observer lifecycle
// hooks; concrete observables embed it and expose their own `Observable(T)`
// handle. The upstream `ConvenientObservable` methods (`read`, `map`,
// `flatten`, `keepObserved`, `recomputeInitiallyAndOnChange`) are provided on
// the typed handle in `base.zig` and `utils/utils.zig`.
// Adaptation of consoleObservableLogger.ts's formatValue: summarize complex
// Zig types before erasing them. Recursive `{any}` formatting would generate
// printers for entire editor object graphs even when logging is disabled.
const std = @import("std");
const utf16 = @import("../../utf16Position.zig");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const deps = @import("../commonFacade/deps.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const logging = @import("../logging/logging.zig");

pub const IObserver = base.IObserver;
pub const ITransaction = base.ITransaction;
pub const ErasedObservable = base.ErasedObservable;

pub const ObserverHooks = struct {
    context: *anyopaque,
    on_first_observer_added: *const fn (context: *anyopaque) void = noop,
    on_last_observer_removed: *const fn (context: *anyopaque) void = noop,

    fn noop(_: *anyopaque) void {}
};

/// Insertion-ordered dependency set used by `Derived` and `AutorunObserver`.
/// Stores up to 4 dependencies inline without heap allocation, then upgrades to
/// an `AutoArrayHashMapUnmanaged` keyed by `observable.context`. Removals via
/// `markRemoved` tombstone entries in O(1) while preserving insertion order for
/// remaining dependencies until `clearRetainingCapacity`.
pub const DependencySet = struct {
    const inline_capacity = 4;
    const Map = std.AutoArrayHashMapUnmanaged(*anyopaque, ?ErasedObservable);

    inline_items: [inline_capacity]ErasedObservable = undefined,
    inline_len: u8 = 0,
    overflow: ?Map = null,
    live_count: usize = 0,

    pub const empty: DependencySet = .{};

    pub fn deinit(self: *DependencySet, allocator: Allocator) void {
        if (self.overflow) |*map| map.deinit(allocator);
        self.* = .empty;
    }

    pub fn liveCount(self: *const DependencySet) usize {
        return self.live_count;
    }

    pub fn isEmpty(self: *const DependencySet) bool {
        return self.live_count == 0;
    }

    pub fn slotCount(self: *const DependencySet) usize {
        if (self.overflow) |map| return map.count();
        return self.inline_len;
    }

    pub fn atOrNull(self: *const DependencySet, index: usize) ?ErasedObservable {
        if (self.overflow) |map| return map.values()[index];
        return self.inline_items[index];
    }

    pub fn contains(self: *const DependencySet, observable: ErasedObservable) bool {
        if (self.live_count == 0) return false;
        if (self.overflow) |map| {
            const slot = map.get(observable.context) orelse return false;
            return slot != null;
        }
        for (self.inline_items[0..self.inline_len]) |item| {
            if (item.context == observable.context) return true;
        }
        return false;
    }

    pub fn add(self: *DependencySet, allocator: Allocator, observable: ErasedObservable) Allocator.Error!void {
        if (self.overflow) |*map| {
            const gop = try map.getOrPut(allocator, observable.context);
            if (!gop.found_existing or gop.value_ptr.* == null) {
                gop.value_ptr.* = observable;
                self.live_count += 1;
            }
            return;
        }
        for (self.inline_items[0..self.inline_len]) |item| {
            if (item.context == observable.context) return;
        }
        if (self.inline_len < inline_capacity) {
            self.inline_items[self.inline_len] = observable;
            self.inline_len += 1;
            self.live_count += 1;
            return;
        }
        var map: Map = .{};
        try map.ensureTotalCapacity(allocator, inline_capacity * 2);
        for (self.inline_items[0..self.inline_len]) |item| {
            map.putAssumeCapacityNoClobber(item.context, item);
        }
        map.putAssumeCapacityNoClobber(observable.context, observable);
        self.overflow = map;
        self.inline_len = 0;
        self.live_count += 1;
    }

    pub fn markRemoved(self: *DependencySet, observable: ErasedObservable) void {
        if (self.live_count == 0) return;
        if (self.overflow) |*map| {
            if (map.getPtr(observable.context)) |slot| {
                if (slot.* != null) {
                    slot.* = null;
                    self.live_count -= 1;
                }
            }
            return;
        }
        var i: usize = 0;
        while (i < self.inline_len) : (i += 1) {
            if (self.inline_items[i].context == observable.context) {
                var j = i;
                while (j + 1 < self.inline_len) : (j += 1) {
                    self.inline_items[j] = self.inline_items[j + 1];
                }
                self.inline_len -= 1;
                self.live_count -= 1;
                return;
            }
        }
    }

    pub fn clearRetainingCapacity(self: *DependencySet) void {
        if (self.overflow) |*map| map.clearRetainingCapacity();
        self.inline_len = 0;
        self.live_count = 0;
    }

    pub fn removeObserverAllAndClear(self: *DependencySet, observer: *const IObserver) void {
        if (self.live_count == 0) {
            self.clearRetainingCapacity();
            return;
        }
        if (self.overflow) |*map| {
            var index: usize = 0;
            while (index < map.count()) : (index += 1) {
                if (map.values()[index]) |dependency| {
                    dependency.removeObserver(observer);
                }
            }
            map.clearRetainingCapacity();
        } else {
            var index: usize = 0;
            while (index < self.inline_len) : (index += 1) {
                self.inline_items[index].removeObserver(observer);
            }
            self.inline_len = 0;
        }
        self.live_count = 0;
    }

    pub fn dupeLive(self: *const DependencySet, allocator: Allocator) ?[]ErasedObservable {
        if (self.live_count == 0) return null;
        if (self.overflow) |map| {
            const out = allocator.alloc(ErasedObservable, self.live_count) catch return null;
            var written: usize = 0;
            for (map.values()) |slot| {
                if (slot) |dep| {
                    out[written] = dep;
                    written += 1;
                }
            }
            return out[0..written];
        }
        return allocator.dupe(ErasedObservable, self.inline_items[0..self.inline_len]) catch null;
    }
};

/// Shared observer bookkeeping. Observers are kept in insertion order to match
/// JavaScript `Set` iteration; removal preserves the order of the rest.
/// Up to 4 observers are stored inline with zero heap allocation; larger sets
/// upgrade to an `AutoArrayHashMapUnmanaged` keyed by `observer.context`.
pub const BaseObservable = struct {
    const inline_observer_capacity = 4;
    const ObserverMap = std.AutoArrayHashMapUnmanaged(*anyopaque, *const IObserver);

    const IterCursor = struct {
        index: usize,
        prev: ?*IterCursor,
    };

    allocator: Allocator,
    inline_observers: [inline_observer_capacity]*const IObserver = undefined,
    inline_len: u8 = 0,
    overflow_observers: ?ObserverMap = null,
    active_iter: ?*IterCursor = null,
    hooks: ObserverHooks,
    debug_name_data: DebugNameData,
    formatted_debug_name: ?[]u8 = null,
    location: ?DebugLocation,
    /// Erased handle of the concrete observable, assigned by the concrete
    /// constructor once the concrete pointer is stable. Used for logging.
    self_handle: ?ErasedObservable = null,

    pub fn init(
        allocator: Allocator,
        debug_name_data: DebugNameData,
        location: ?DebugLocation,
        hooks: ObserverHooks,
    ) BaseObservable {
        return .{
            .allocator = allocator,
            .hooks = hooks,
            .debug_name_data = debug_name_data,
            .location = location,
        };
    }

    pub fn debugName(self: *BaseObservable, fallback: []const u8) []const u8 {
        if (self.formatted_debug_name) |formatted| return formatted;
        if (self.debug_name_data.hasOwnerPrefixAndName()) {
            if (self.debug_name_data.formatDebugName(self.allocator, "")) |formatted| {
                self.formatted_debug_name = formatted;
                return formatted;
            } else |_| {}
        }
        return self.debug_name_data.getDebugName(fallback);
    }

    pub fn deinit(self: *BaseObservable) void {
        // A live observable with observers must be detached before the owner
        // releases it; otherwise the observers would keep dangling pointers.
        std.debug.assert(self.observerCount() == 0);
        if (self.formatted_debug_name) |formatted| self.allocator.free(formatted);
        if (self.overflow_observers) |*map| map.deinit(self.allocator);
    }

    pub fn observerCount(self: *const BaseObservable) usize {
        if (self.overflow_observers) |map| return map.count();
        return self.inline_len;
    }

    pub fn hasObservers(self: *const BaseObservable) bool {
        return self.observerCount() > 0;
    }

    pub fn hasObserver(self: *const BaseObservable, observer: *const IObserver) bool {
        if (self.overflow_observers) |map| return map.contains(observer.context);
        for (self.inline_observers[0..self.inline_len]) |existing| {
            if (existing.context == observer.context) return true;
        }
        return false;
    }

    fn observerSlice(self: *const BaseObservable) []const *const IObserver {
        if (self.overflow_observers) |map| return map.values();
        return self.inline_observers[0..self.inline_len];
    }

    fn observerAt(self: *const BaseObservable, index: usize) *const IObserver {
        if (self.overflow_observers) |map| return map.values()[index];
        return self.inline_observers[index];
    }

    fn adjustCursorsOnRemove(self: *BaseObservable, removed_index: usize) void {
        var cursor = self.active_iter;
        while (cursor) |active| : (cursor = active.prev) {
            if (removed_index < active.index) {
                active.index -= 1;
            }
        }
    }

    /// Adds `observer` if not already registered and returns whether it was
    /// newly inserted.
    pub fn addObserverEx(self: *BaseObservable, observer: *const IObserver) bool {
        if (self.overflow_observers) |*map| {
            const was_empty = map.count() == 0;
            const gop = map.getOrPut(self.allocator, observer.context) catch |err| {
                deps.onUnexpectedError(err, "observable observer list");
                return false;
            };
            if (gop.found_existing) return false;
            gop.value_ptr.* = observer;
            if (was_empty) self.hooks.on_first_observer_added(self.hooks.context);
            if (self.self_handle) |handle| logging.handleListenerCountChanged(handle, map.count());
            return true;
        }
        for (self.inline_observers[0..self.inline_len]) |existing| {
            if (existing.context == observer.context) return false;
        }
        const was_empty = self.inline_len == 0;
        if (self.inline_len < inline_observer_capacity) {
            self.inline_observers[self.inline_len] = observer;
            self.inline_len += 1;
        } else {
            var map: ObserverMap = .{};
            map.ensureTotalCapacity(self.allocator, inline_observer_capacity * 2) catch |err| {
                deps.onUnexpectedError(err, "observable observer list");
                return false;
            };
            for (self.inline_observers[0..self.inline_len]) |existing| {
                map.putAssumeCapacityNoClobber(existing.context, existing);
            }
            map.putAssumeCapacityNoClobber(observer.context, observer);
            self.overflow_observers = map;
            self.inline_len = 0;
        }
        if (was_empty) self.hooks.on_first_observer_added(self.hooks.context);
        if (self.self_handle) |handle| logging.handleListenerCountChanged(handle, self.observerCount());
        return true;
    }

    pub fn addObserver(self: *BaseObservable, observer: *const IObserver) void {
        _ = self.addObserverEx(observer);
    }

    /// Removes `observer` if registered and returns whether it was present.
    pub fn removeObserverEx(self: *BaseObservable, observer: *const IObserver) bool {
        if (self.overflow_observers) |*map| {
            const index = map.getIndex(observer.context) orelse return false;
            map.orderedRemoveAt(index);
            self.adjustCursorsOnRemove(index);
            const remaining = map.count();
            if (remaining == 0) self.hooks.on_last_observer_removed(self.hooks.context);
            if (self.self_handle) |handle| logging.handleListenerCountChanged(handle, remaining);
            return true;
        }
        var index: usize = 0;
        while (index < self.inline_len) : (index += 1) {
            if (self.inline_observers[index].context == observer.context) {
                var j = index;
                while (j + 1 < self.inline_len) : (j += 1) {
                    self.inline_observers[j] = self.inline_observers[j + 1];
                }
                self.inline_len -= 1;
                self.adjustCursorsOnRemove(index);
                if (self.inline_len == 0) self.hooks.on_last_observer_removed(self.hooks.context);
                if (self.self_handle) |handle| logging.handleListenerCountChanged(handle, self.inline_len);
                return true;
            }
        }
        return false;
    }

    pub fn removeObserver(self: *BaseObservable, observer: *const IObserver) void {
        _ = self.removeObserverEx(observer);
    }

    /// Iterates observers in insertion order with exact JavaScript `Set`
    /// semantics: newly added observers are visited in the same pass, while
    /// removing earlier or current observers never skips unvisited observers.
    /// Runs in O(N) time with zero heap allocations.
    pub fn forEachObserver(
        self: *BaseObservable,
        context: anytype,
        comptime visit: fn (@TypeOf(context), *const IObserver) void,
    ) void {
        if (self.observerCount() == 0) return;
        var cursor = IterCursor{ .index = 0, .prev = self.active_iter };
        self.active_iter = &cursor;
        defer self.active_iter = cursor.prev;
        while (cursor.index < self.observerCount()) {
            const observer = self.observerAt(cursor.index);
            cursor.index += 1;
            visit(context, observer);
        }
    }

    /// Snapshots the current observers and iterates the snapshot so mutations
    /// during `endUpdate` (like `[...this._observers]` upstream) do not visit
    /// newly added observers or skip shifted ones. Uses a 32-slot stack buffer
    /// before falling back to heap allocation.
    pub fn forEachObserverSnapshot(
        self: *const BaseObservable,
        context: anytype,
        comptime visit: fn (@TypeOf(context), *const IObserver) void,
    ) void {
        const slice = self.observerSlice();
        if (slice.len == 0) return;
        if (slice.len == 1) {
            visit(context, slice[0]);
            return;
        }
        if (slice.len <= 32) {
            var stack_buf: [32]*const IObserver = undefined;
            const copy = stack_buf[0..slice.len];
            @memcpy(copy, slice);
            for (copy) |observer| visit(context, observer);
            return;
        }
        const duped = self.allocator.dupe(*const IObserver, slice) catch |err| {
            deps.onUnexpectedError(err, "observable observer snapshot");
            return;
        };
        defer self.allocator.free(duped);
        for (duped) |observer| visit(context, observer);
    }

    pub fn notifyChange(
        self: *BaseObservable,
        observable: ErasedObservable,
        change: ?*const anyopaque,
    ) void {
        const Ctx = struct {
            observable: ErasedObservable,
            change: ?*const anyopaque,
            fn visit(ctx: @This(), observer: *const IObserver) void {
                observer.handleChange(ctx.observable, ctx.change);
            }
        };
        self.forEachObserver(Ctx{ .observable = observable, .change = change }, Ctx.visit);
    }

    pub fn notifyPossibleChange(
        self: *BaseObservable,
        observable: ErasedObservable,
    ) void {
        const Ctx = struct {
            observable: ErasedObservable,
            fn visit(ctx: @This(), observer: *const IObserver) void {
                observer.handlePossibleChange(ctx.observable);
            }
        };
        self.forEachObserver(Ctx{ .observable = observable }, Ctx.visit);
    }

    pub fn notifyBeginUpdate(
        self: *BaseObservable,
        observable: ErasedObservable,
    ) void {
        const Ctx = struct {
            observable: ErasedObservable,
            fn visit(ctx: @This(), observer: *const IObserver) void {
                observer.beginUpdate(ctx.observable);
            }
        };
        self.forEachObserver(Ctx{ .observable = observable }, Ctx.visit);
    }

    pub fn notifyEndUpdate(
        self: *BaseObservable,
        observable: ErasedObservable,
    ) void {
        const Ctx = struct {
            observable: ErasedObservable,
            fn visit(ctx: @This(), observer: *const IObserver) void {
                observer.endUpdate(ctx.observable);
            }
        };
        self.forEachObserver(Ctx{ .observable = observable }, Ctx.visit);
    }

    /// Standard transaction notification loop used by value, signal, and event
    /// observables: registers each observer in `tx` and delivers `handleChange`.
    pub fn notifyTransactionChange(
        self: *BaseObservable,
        tx: ITransaction,
        observable: ErasedObservable,
        change: ?*const anyopaque,
    ) void {
        const Ctx = struct {
            observable: ErasedObservable,
            tx: ITransaction,
            change: ?*const anyopaque,
            fn visit(ctx: @This(), observer: *const IObserver) void {
                ctx.tx.updateObserver(observer, ctx.observable);
                observer.handleChange(ctx.observable, ctx.change);
            }
        };
        self.forEachObserver(Ctx{
            .observable = observable,
            .tx = tx,
            .change = change,
        }, Ctx.visit);
    }

    pub fn debugGetObservers(self: *const BaseObservable, allocator: Allocator) ?[]*const IObserver {
        const slice = self.observerSlice();
        if (slice.len == 0) return null;
        return allocator.dupe(*const IObserver, slice) catch null;
    }
};

/// Creates an owned string for debug output. Never returns a borrowed slice;
/// callers free non-null results with the same allocator.
pub fn debugFormatValue(
    allocator: Allocator,
    comptime T: type,
    value: T,
) ?[]const u8 {
    switch (@typeInfo(T)) {
        .optional => |opt| return if (value) |payload|
            debugFormatValue(allocator, opt.child, payload)
        else
            allocator.dupe(u8, "null") catch null,
        .error_union => |eu| return if (value) |payload|
            debugFormatValue(allocator, eu.payload, payload)
        else |err|
            debugFormatValue(allocator, anyerror, err),
        .pointer => |ptr| {
            if (ptr.size == .slice) {
                if (ptr.child == u8) return debugString(allocator, value);
                return debugCount(allocator, value.len);
            }
            if (ptr.size == .one and @typeInfo(ptr.child) == .array)
                return debugCount(allocator, @typeInfo(ptr.child).array.len);
            return allocator.dupe(u8, comptime debugObjectName(ptr.child)) catch null;
        },
        .array => |array| return debugCount(allocator, array.len),
        .vector => |vector| return debugCount(allocator, vector.len),
        .@"struct", .@"union" => return allocator.dupe(u8, comptime debugObjectName(T)) catch null,
        else => return std.fmt.allocPrint(allocator, "{any}", .{value}) catch null,
    }
}

fn debugObjectName(comptime T: type) []const u8 {
    const name = @typeName(T);
    const base_name = name[0 .. std.mem.indexOfScalar(u8, name, '(') orelse name.len];
    const start = if (std.mem.lastIndexOfScalar(u8, base_name, '.')) |dot| dot + 1 else 0;
    return base_name[start..] ++ "(...)";
}

fn debugCount(allocator: Allocator, len: usize) ?[]const u8 {
    return std.fmt.allocPrint(allocator, "[{d} items]", .{len}) catch null;
}

fn debugString(allocator: Allocator, text: []const u8) ?[]const u8 {
    // debugGetDependencyGraph.ts passes 50 UTF-16 units to formatValue.
    const limit = 50;
    const max_units = limit - 2;
    // One UTF-16 unit occupies at most three UTF-8 bytes. Avoid scanning long strings.
    if (text.len <= max_units * 3 and utf16.utf16OffsetForColumn(text, text.len + 1) - 1 <= max_units)
        return std.fmt.allocPrint(allocator, "{q}", .{text}) catch null;
    const end = utf16.columnForUtf16Offset(text, (limit - 7) + 1) - 1;
    return std.fmt.allocPrint(allocator, "{q}+...", .{text[0..end]}) catch null;
}
