// Port of `src/vs/base/common/observableInternal/logging/logging.ts`.
//
// Adaptation: upstream loggers receive concrete `ObservableValue`, `Derived`,
// `AutorunObserver` and `TransactionImpl` instances plus typed old/new values.
// The Zig logger receives the `ErasedObservable` graph node and the debug
// location; value and dependency details are read through the debug
// introspection vtable when a logger needs them. The global logger registry is
// an upstream-shaped host hook (`addLogger`/`getLogger`), not feature state.
const std = @import("std");
const base = @import("../base.zig");
const ErasedObservable = base.ErasedObservable;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

pub const IObservableLogger = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        handle_observable_created: *const fn (context: *anyopaque, observable: ErasedObservable, location: ?DebugLocation) void,
        handle_listener_count_changed: *const fn (context: *anyopaque, observable: ErasedObservable, new_count: usize) void,
        handle_observable_updated: *const fn (context: *anyopaque, observable: ErasedObservable) void,
        handle_autorun_created: *const fn (context: *anyopaque, autorun: ErasedObservable, location: ?DebugLocation) void,
        handle_autorun_disposed: *const fn (context: *anyopaque, autorun: ErasedObservable) void,
        handle_autorun_dependency_changed: *const fn (context: *anyopaque, autorun: ErasedObservable, observable: ErasedObservable, change: ?*const anyopaque) void,
        handle_autorun_started: *const fn (context: *anyopaque, autorun: ErasedObservable) void,
        handle_autorun_finished: *const fn (context: *anyopaque, autorun: ErasedObservable) void,
        handle_derived_dependency_changed: *const fn (context: *anyopaque, derived: ErasedObservable, observable: ErasedObservable, change: ?*const anyopaque) void,
        handle_derived_cleared: *const fn (context: *anyopaque, observable: ErasedObservable) void,
        handle_begin_transaction: *const fn (context: *anyopaque, debug_name: ?[]const u8) void,
        handle_end_transaction: *const fn (context: *anyopaque, debug_name: ?[]const u8) void,
    };
};

const ComposedLogger = struct {
    loggers: std.array_list.Managed(*const IObservableLogger),

    fn add(self: *ComposedLogger, logger: *const IObservableLogger) void {
        self.loggers.append(logger) catch |err| {
            std.log.err("observable logger list: {s}", .{@errorName(err)});
        };
    }
};

var composed_logger: ?*ComposedLogger = null;

pub fn addLogger(logger: *const IObservableLogger) void {
    if (composed_logger) |composed| {
        composed.add(logger);
        return;
    }
    const composed = std.heap.page_allocator.create(ComposedLogger) catch {
        std.log.err("could not register observable logger", .{});
        return;
    };
    composed.* = .{ .loggers = std.array_list.Managed(*const IObservableLogger).init(std.heap.page_allocator) };
    composed.add(logger);
    composed_logger = composed;
}

pub fn getLogger() ?*const ComposedLogger {
    return composed_logger;
}

/// Upstream `logObservable` is used by `observable.log()`. The console printer
/// is registered by the facade; without one the call is a no-op.
var log_observable_fn: ?*const fn (observable: ErasedObservable) void = null;

pub fn setLogObservableFn(function: ?*const fn (observable: ErasedObservable) void) void {
    log_observable_fn = function;
}

pub fn logObservable(observable: ErasedObservable) void {
    if (log_observable_fn) |fn_ptr| fn_ptr(observable);
}

pub fn handleObservableCreated(observable: ErasedObservable, location: ?DebugLocation) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_observable_created(logger.context, observable, location);
    }
}

pub fn handleListenerCountChanged(observable: ErasedObservable, new_count: usize) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_listener_count_changed(logger.context, observable, new_count);
    }
}

pub fn handleObservableUpdated(observable: ErasedObservable) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_observable_updated(logger.context, observable);
    }
}

pub fn handleAutorunCreated(autorun: ErasedObservable, location: ?DebugLocation) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_autorun_created(logger.context, autorun, location);
    }
}

pub fn handleAutorunDisposed(autorun: ErasedObservable) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_autorun_disposed(logger.context, autorun);
    }
}

pub fn handleAutorunDependencyChanged(autorun: ErasedObservable, observable: ErasedObservable, change: ?*const anyopaque) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_autorun_dependency_changed(logger.context, autorun, observable, change);
    }
}

pub fn handleAutorunStarted(autorun: ErasedObservable) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_autorun_started(logger.context, autorun);
    }
}

pub fn handleAutorunFinished(autorun: ErasedObservable) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_autorun_finished(logger.context, autorun);
    }
}

pub fn handleDerivedDependencyChanged(derived: ErasedObservable, observable: ErasedObservable, change: ?*const anyopaque) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_derived_dependency_changed(logger.context, derived, observable, change);
    }
}

pub fn handleDerivedCleared(observable: ErasedObservable) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_derived_cleared(logger.context, observable);
    }
}

pub fn handleBeginTransaction(debug_name: ?[]const u8) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_begin_transaction(logger.context, debug_name);
    }
}

pub fn handleEndTransaction(debug_name: ?[]const u8) void {
    if (composed_logger) |composed| {
        for (composed.loggers.items) |logger| logger.vtable.handle_end_transaction(logger.context, debug_name);
    }
}
