// Port of `src/vs/base/common/observableInternal/observables/observableValueOpts.ts`.
//
// Adaptation: the upstream function returns `ISettableObservable<T>` whichever
// concrete implementation it creates. Zig needs a tagged union so callers can
// hold both the eager and lazy variants behind one type.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const deps = @import("../commonFacade/deps.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugOwner = @import("../debugName.zig").DebugOwner;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const ObservableValue = @import("observableValue.zig").ObservableValue;
const LazyObservableValue = @import("lazyObservableValue.zig").LazyObservableValue;

const Observable = base.Observable;
const ITransaction = base.ITransaction;

pub fn ObservableValueOptions(comptime T: type) type {
    return struct {
        owner: ?*const DebugOwner = null,
        debug_name: ?[]const u8 = null,
        equals_fn: ?deps.EqualityComparer(T) = null,
        lazy: bool = false,
        dispose_value: ?*const fn (context: ?*anyopaque, allocator: Allocator, value: T) void = null,
        dispose_value_context: ?*anyopaque = null,
    };
}

pub fn SettableObservable(comptime T: type, comptime TChange: type) type {
    return union(enum) {
        value: *ObservableValue(T, TChange),
        lazy: *LazyObservableValue(T, TChange),

        pub fn observable(self: @This()) Observable(T) {
            return switch (self) {
                .value => |inner| inner.observable(),
                .lazy => |inner| inner.observable(),
            };
        }

        pub fn get(self: @This()) T {
            return switch (self) {
                .value => |inner| inner.get(),
                .lazy => |inner| inner.get(),
            };
        }

        pub fn set(self: @This(), value: T, tx: ?ITransaction, change: ?TChange) void {
            switch (self) {
                .value => |inner| inner.set(value, tx, change),
                .lazy => |inner| inner.set(value, tx, change),
            }
        }

        pub fn destroy(self: @This()) void {
            switch (self) {
                .value => |inner| inner.destroy(),
                .lazy => |inner| inner.destroy(),
            }
        }
    };
}

pub fn observableValueOpts(
    comptime T: type,
    comptime TChange: type,
    allocator: Allocator,
    options: ObservableValueOptions(T),
    initial_value: T,
    location: ?DebugLocation,
) !SettableObservable(T, TChange) {
    const debug_name_data = DebugNameData.init(options.owner, options.debug_name, null);
    const equality = options.equals_fn orelse deps.strictEquals(T);
    if (options.lazy) {
        const lazy = try LazyObservableValue(T, TChange).init(
            allocator,
            debug_name_data,
            initial_value,
            equality,
            location,
        );
        lazy.dispose_value = options.dispose_value;
        lazy.dispose_value_context = options.dispose_value_context;
        return .{ .lazy = lazy };
    }
    const eager = try ObservableValue(T, TChange).init(
        allocator,
        debug_name_data,
        initial_value,
        equality,
        location,
    );
    eager.dispose_value = options.dispose_value;
    eager.dispose_value_context = options.dispose_value_context;
    return .{ .value = eager };
}
