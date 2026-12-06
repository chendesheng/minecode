// Port of `src/vs/base/common/observableInternal/logging/consoleObservableLogger.ts`.
//
// Adaptation: the upstream logger writes to the browser/devtools console and
// formats typed old/new values. The terminal logger writes to stderr through
// `std.debug.print` and formats the current value using the erased debug
// introspection vtable. It is opt-in through `logging.addLogger` or
// `logObservableToConsole`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const logging = @import("logging.zig");
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

const ErasedObservable = base.ErasedObservable;

pub const ConsoleObservableLogger = struct {
    logger_vtable: *const logging.IObservableLogger.VTable,
    indentation: usize = 0,
    filtered_objects: ?std.ArrayList(*anyopaque) = null,

    pub fn init() ConsoleObservableLogger {
        return .{ .logger_vtable = &vtable_impl };
    }

    pub fn deinit(self: *ConsoleObservableLogger, allocator: Allocator) void {
        if (self.filtered_objects) |*list| list.deinit(allocator);
    }

    pub fn logger(self: *ConsoleObservableLogger) logging.IObservableLogger {
        return .{ .context = self, .vtable = self.logger_vtable };
    }

    pub fn addFilteredObj(self: *ConsoleObservableLogger, allocator: Allocator, obj: *anyopaque) void {
        if (self.filtered_objects == null) {
            self.filtered_objects = .empty;
        }
        self.filtered_objects.?.append(allocator, obj) catch {};
    }

    fn isIncluded(self: *const ConsoleObservableLogger, obj: *anyopaque) bool {
        const list = self.filtered_objects orelse return true;
        for (list.items) |item| {
            if (item == obj) return true;
        }
        return false;
    }

    fn printIndent(self: *const ConsoleObservableLogger) void {
        var i: usize = 0;
        while (i < self.indentation) : (i += 1) {
            std.debug.print("  ", .{});
        }
    }

    const vtable_impl = logging.IObservableLogger.VTable{
        .handle_observable_created = observableCreated,
        .handle_listener_count_changed = listenerCountChanged,
        .handle_observable_updated = observableUpdated,
        .handle_autorun_created = autorunCreated,
        .handle_autorun_disposed = autorunDisposed,
        .handle_autorun_dependency_changed = autorunDependencyChanged,
        .handle_autorun_started = autorunStarted,
        .handle_autorun_finished = autorunFinished,
        .handle_derived_dependency_changed = derivedDependencyChanged,
        .handle_derived_cleared = derivedCleared,
        .handle_begin_transaction = beginTransaction,
        .handle_end_transaction = endTransaction,
    };

    fn cast(context: *anyopaque) *ConsoleObservableLogger {
        return @ptrCast(@alignCast(context));
    }

    fn observableCreated(context: *anyopaque, observable: ErasedObservable, location: ?DebugLocation) void {
        _ = location;
        const self = cast(context);
        if (!self.isIncluded(observable.context)) return;
        self.printIndent();
        std.debug.print("[observable] created {s} ({s})\n", .{ observable.debugName(), @tagName(observable.debugKind()) });
    }

    fn listenerCountChanged(context: *anyopaque, observable: ErasedObservable, count: usize) void {
        const self = cast(context);
        if (!self.isIncluded(observable.context)) return;
        self.printIndent();
        std.debug.print("[observable] {s} listeners={d}\n", .{ observable.debugName(), count });
    }

    fn observableUpdated(context: *anyopaque, observable: ErasedObservable) void {
        const self = cast(context);
        if (!self.isIncluded(observable.context)) return;
        self.printIndent();
        if (observable.debugValue(std.heap.page_allocator)) |value| {
            defer std.heap.page_allocator.free(value);
            std.debug.print("[observable] updated {s}: {s}\n", .{ observable.debugName(), value });
        } else {
            std.debug.print("[observable] updated {s}\n", .{observable.debugName()});
        }
    }

    fn autorunCreated(context: *anyopaque, autorun: ErasedObservable, location: ?DebugLocation) void {
        _ = location;
        const self = cast(context);
        if (!self.isIncluded(autorun.context)) return;
        self.printIndent();
        std.debug.print("[observable] autorun created {s}\n", .{autorun.debugName()});
    }

    fn autorunDisposed(context: *anyopaque, autorun: ErasedObservable) void {
        const self = cast(context);
        if (!self.isIncluded(autorun.context)) return;
        self.printIndent();
        std.debug.print("[observable] autorun disposed {s}\n", .{autorun.debugName()});
    }

    fn autorunDependencyChanged(context: *anyopaque, autorun: ErasedObservable, observable: ErasedObservable, _: ?*const anyopaque) void {
        const self = cast(context);
        if (!self.isIncluded(autorun.context) and !self.isIncluded(observable.context)) return;
        self.printIndent();
        std.debug.print("[observable] {s} dependency changed: {s}\n", .{ autorun.debugName(), observable.debugName() });
    }

    fn autorunStarted(context: *anyopaque, autorun: ErasedObservable) void {
        const self = cast(context);
        if (self.isIncluded(autorun.context)) {
            self.printIndent();
            std.debug.print("[observable] autorun start {s}\n", .{autorun.debugName()});
        }
        self.indentation += 1;
    }

    fn autorunFinished(context: *anyopaque, autorun: ErasedObservable) void {
        const self = cast(context);
        if (self.indentation > 0) self.indentation -= 1;
        if (self.isIncluded(autorun.context)) {
            self.printIndent();
            std.debug.print("[observable] autorun finish {s}\n", .{autorun.debugName()});
        }
    }

    fn derivedDependencyChanged(context: *anyopaque, derived: ErasedObservable, observable: ErasedObservable, _: ?*const anyopaque) void {
        const self = cast(context);
        if (!self.isIncluded(derived.context) and !self.isIncluded(observable.context)) return;
        self.printIndent();
        std.debug.print("[observable] {s} derived dependency changed: {s}\n", .{ derived.debugName(), observable.debugName() });
    }

    fn derivedCleared(context: *anyopaque, observable: ErasedObservable) void {
        const self = cast(context);
        if (!self.isIncluded(observable.context)) return;
        self.printIndent();
        std.debug.print("[observable] {s} cleared\n", .{observable.debugName()});
    }

    fn beginTransaction(context: *anyopaque, name: ?[]const u8) void {
        const self = cast(context);
        if (self.filtered_objects == null) {
            self.printIndent();
            std.debug.print("[observable] transaction begin {s}\n", .{name orelse "(anonymous)"});
        }
        self.indentation += 1;
    }

    fn endTransaction(context: *anyopaque, name: ?[]const u8) void {
        const self = cast(context);
        if (self.indentation > 0) self.indentation -= 1;
        if (self.filtered_objects == null) {
            self.printIndent();
            std.debug.print("[observable] transaction end {s}\n", .{name orelse "(anonymous)"});
        }
    }
};

var console_logger_singleton: ?*ConsoleObservableLogger = null;
var console_logger_handle: logging.IObservableLogger = undefined;

/// Port of `logObservableToConsole`, used by `observable.log()`. Registers a
/// filtered singleton `ConsoleObservableLogger` so future updates to `observable`
/// are logged.
pub fn logObservableToConsole(observable: ErasedObservable) void {
    const allocator = std.heap.page_allocator;
    if (console_logger_singleton == null) {
        const instance = allocator.create(ConsoleObservableLogger) catch return;
        instance.* = ConsoleObservableLogger.init();
        console_logger_handle = instance.logger();
        console_logger_singleton = instance;
        logging.addLogger(&console_logger_handle);
    }
    console_logger_singleton.?.addFilteredObj(allocator, observable.context);
}
