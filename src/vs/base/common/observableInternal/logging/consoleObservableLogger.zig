// Port of `src/vs/base/common/observableInternal/logging/consoleObservableLogger.ts`.
//
// Adaptation: the upstream logger writes to the browser/devtools console and
// formats typed old/new values. The terminal logger writes to stderr through
// `std.debug.print` and formats the current value using the erased debug
// introspection vtable. It is opt-in through `logging.addLogger`; the library
// never enables it by default.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const logging = @import("logging.zig");
const debugGraph = @import("debugGetDependencyGraph.zig");
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

const ErasedObservable = base.ErasedObservable;

pub const ConsoleObservableLogger = struct {
    context: *anyopaque = undefined,
    logger_vtable: *const logging.IObservableLogger.VTable,

    pub fn init() ConsoleObservableLogger {
        return .{ .logger_vtable = &vtable_impl };
    }

    pub fn logger(self: *ConsoleObservableLogger) logging.IObservableLogger {
        return .{ .context = self, .vtable = self.logger_vtable };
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

    fn observableCreated(_: *anyopaque, observable: ErasedObservable, location: ?DebugLocation) void {
        _ = location;
        std.debug.print("[observable] created {s} ({s})\n", .{ observable.debugName(), @tagName(observable.debugKind()) });
    }

    fn listenerCountChanged(_: *anyopaque, observable: ErasedObservable, count: usize) void {
        std.debug.print("[observable] {s} listeners={d}\n", .{ observable.debugName(), count });
    }

    fn observableUpdated(_: *anyopaque, observable: ErasedObservable) void {
        std.debug.print("[observable] updated {s}\n", .{observable.debugName()});
    }

    fn autorunCreated(_: *anyopaque, autorun: ErasedObservable, location: ?DebugLocation) void {
        _ = location;
        std.debug.print("[observable] autorun created {s}\n", .{autorun.debugName()});
    }

    fn autorunDisposed(_: *anyopaque, autorun: ErasedObservable) void {
        std.debug.print("[observable] autorun disposed {s}\n", .{autorun.debugName()});
    }

    fn autorunDependencyChanged(_: *anyopaque, autorun: ErasedObservable, observable: ErasedObservable, _: ?*const anyopaque) void {
        std.debug.print("[observable] {s} dependency changed: {s}\n", .{ autorun.debugName(), observable.debugName() });
    }

    fn autorunStarted(_: *anyopaque, autorun: ErasedObservable) void {
        std.debug.print("[observable] autorun start {s}\n", .{autorun.debugName()});
    }

    fn autorunFinished(_: *anyopaque, autorun: ErasedObservable) void {
        std.debug.print("[observable] autorun finish {s}\n", .{autorun.debugName()});
    }

    fn derivedDependencyChanged(_: *anyopaque, derived: ErasedObservable, observable: ErasedObservable, _: ?*const anyopaque) void {
        std.debug.print("[observable] {s} derived dependency changed: {s}\n", .{ derived.debugName(), observable.debugName() });
    }

    fn derivedCleared(_: *anyopaque, observable: ErasedObservable) void {
        std.debug.print("[observable] {s} cleared\n", .{observable.debugName()});
    }

    fn beginTransaction(_: *anyopaque, name: ?[]const u8) void {
        std.debug.print("[observable] transaction begin {s}\n", .{name orelse "(anonymous)"});
    }

    fn endTransaction(_: *anyopaque, name: ?[]const u8) void {
        std.debug.print("[observable] transaction end {s}\n", .{name orelse "(anonymous)"});
    }
};

/// Port of `logObservableToConsole`, used by `observable.log()`.
pub fn logObservableToConsole(observable: ErasedObservable) void {
    const allocator = std.heap.page_allocator;
    const graph = debugGraph.debugGetObservableGraph(allocator, observable, .{}) catch return;
    defer allocator.free(graph);
    std.debug.print("{s}\n", .{graph});
}
