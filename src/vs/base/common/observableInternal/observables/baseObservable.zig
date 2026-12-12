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
    formatted_debug_name: ?[]u8 = null,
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
        const formatted = if (debug_name_data.hasOwnerPrefixAndName())
            debug_name_data.formatDebugName(allocator, "") catch null
        else
            null;
        return .{
            .allocator = allocator,
            .observers = ArrayList(*const IObserver).init(allocator),
            .hooks = hooks,
            .debug_name_data = debug_name_data,
            .formatted_debug_name = formatted,
            .location = location,
        };
    }

    pub fn debugName(self: *const BaseObservable, fallback: []const u8) []const u8 {
        if (self.formatted_debug_name) |formatted| return formatted;
        return self.debug_name_data.getDebugName(fallback);
    }

    pub fn deinit(self: *BaseObservable) void {
        // A live observable with observers must be detached before the owner
        // releases it; otherwise the observers would keep dangling pointers.
        std.debug.assert(self.observers.items.len == 0);
        if (self.formatted_debug_name) |formatted| self.allocator.free(formatted);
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

fn wasObserverVisited(
    stack_visited: []const *const IObserver,
    heap_visited: ?ArrayList(*const IObserver),
    observer: *const IObserver,
) bool {
    for (stack_visited) |item| {
        if (item.sameAs(observer)) return true;
    }
    if (heap_visited) |list| {
        for (list.items) |item| {
            if (item.sameAs(observer)) return true;
        }
    }
    return false;
}

/// Iterates observers with JavaScript `Set` semantics: newly added observers
/// are visited in the same pass, while removing an earlier or current observer
/// never skips unvisited observers.
pub fn forEachObserver(
    allocator: Allocator,
    observers: *const ArrayList(*const IObserver),
    context: anytype,
    comptime visit: fn (@TypeOf(context), *const IObserver) void,
) void {
    var stack_visited: [32]*const IObserver = undefined;
    var stack_len: usize = 0;
    var heap_visited: ?ArrayList(*const IObserver) = null;
    defer if (heap_visited) |*list| list.deinit();

    var index: usize = 0;
    var last_visited: ?*const IObserver = null;
    while (true) {
        var next_observer: ?*const IObserver = null;
        const aligned_with_cursor = last_visited == null or
            (index > 0 and index - 1 < observers.items.len and observers.items[index - 1].sameAs(last_visited.?));
        if (aligned_with_cursor and index < observers.items.len and
            !wasObserverVisited(stack_visited[0..stack_len], heap_visited, observers.items[index]))
        {
            next_observer = observers.items[index];
            index += 1;
        } else {
            var scan: usize = 0;
            while (scan < observers.items.len) : (scan += 1) {
                const candidate = observers.items[scan];
                if (!wasObserverVisited(stack_visited[0..stack_len], heap_visited, candidate)) {
                    next_observer = candidate;
                    index = scan + 1;
                    break;
                }
            }
        }
        const observer = next_observer orelse break;
        last_visited = observer;
        if (stack_len < stack_visited.len) {
            stack_visited[stack_len] = observer;
            stack_len += 1;
        } else {
            if (heap_visited == null) {
                heap_visited = ArrayList(*const IObserver).init(allocator);
            }
            heap_visited.?.append(observer) catch |err| {
                deps.onUnexpectedError(err, "observable visited observer list");
            };
        }
        visit(context, observer);
    }
}

pub fn notifyChange(
    observers: *const ArrayList(*const IObserver),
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
    forEachObserver(observers.allocator, observers, Ctx{ .observable = observable, .change = change }, Ctx.visit);
}

pub fn notifyPossibleChange(
    observers: *const ArrayList(*const IObserver),
    observable: ErasedObservable,
) void {
    const Ctx = struct {
        observable: ErasedObservable,
        fn visit(ctx: @This(), observer: *const IObserver) void {
            observer.handlePossibleChange(ctx.observable);
        }
    };
    forEachObserver(observers.allocator, observers, Ctx{ .observable = observable }, Ctx.visit);
}

pub fn notifyBeginUpdate(
    observers: *const ArrayList(*const IObserver),
    observable: ErasedObservable,
) void {
    const Ctx = struct {
        observable: ErasedObservable,
        fn visit(ctx: @This(), observer: *const IObserver) void {
            observer.beginUpdate(ctx.observable);
        }
    };
    forEachObserver(observers.allocator, observers, Ctx{ .observable = observable }, Ctx.visit);
}

pub fn notifyEndUpdate(
    observers: *const ArrayList(*const IObserver),
    observable: ErasedObservable,
) void {
    const Ctx = struct {
        observable: ErasedObservable,
        fn visit(ctx: @This(), observer: *const IObserver) void {
            observer.endUpdate(ctx.observable);
        }
    };
    forEachObserver(observers.allocator, observers, Ctx{ .observable = observable }, Ctx.visit);
}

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
