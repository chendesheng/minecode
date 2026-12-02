// Port of `src/vs/base/common/observableInternal/observables/derived.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const derivedImpl = @import("derivedImpl.zig");
const changeTracker = @import("../changeTracker.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const deps = @import("../commonFacade/deps.zig");

pub const Derived = derivedImpl.Derived;
pub const DerivedReader = derivedImpl.DerivedReader;
pub const DerivedOptions = derivedImpl.DerivedOptions;
pub const DerivedState = derivedImpl.DerivedState;

/// Creates an observable derived from other observables. The value is only
/// recomputed when needed.
pub fn derived(
    comptime T: type,
    allocator: Allocator,
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(void),
    ) anyerror!T,
    location: ?DebugLocation,
) !*Derived(T, void, void) {
    const Adapter = struct {
        fn compute(
            run_context: @TypeOf(context),
            reader: *DerivedReader(void),
            summary: *void,
        ) anyerror!T {
            _ = summary;
            return compute_fn(run_context, reader);
        }
    };
    return Derived(T, void, void).init(
        allocator,
        .{},
        context,
        Adapter.compute,
        null,
        location,
    );
}

/// Port of upstream `derivedOpts`.
pub fn derivedOpts(
    comptime T: type,
    allocator: Allocator,
    options: DerivedOptions(T),
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(void),
    ) anyerror!T,
    location: ?DebugLocation,
) !*Derived(T, void, void) {
    const Adapter = struct {
        fn compute(
            run_context: @TypeOf(context),
            reader: *DerivedReader(void),
            summary: *void,
        ) anyerror!T {
            _ = summary;
            return compute_fn(run_context, reader);
        }
    };
    return Derived(T, void, void).init(
        allocator,
        options,
        context,
        Adapter.compute,
        null,
        location,
    );
}

/// Port of upstream `derivedHandleChanges`.
pub fn derivedHandleChanges(
    comptime T: type,
    comptime TChangeSummary: type,
    comptime TChange: type,
    allocator: Allocator,
    options: DerivedOptions(T),
    tracker: changeTracker.IChangeTracker(TChangeSummary),
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(TChange),
        *TChangeSummary,
    ) anyerror!T,
    location: ?DebugLocation,
) !*Derived(T, TChangeSummary, TChange) {
    return Derived(T, TChangeSummary, TChange).init(
        allocator,
        options,
        context,
        compute_fn,
        tracker,
        location,
    );
}

/// Port of upstream `derivedWithStore` (deprecated upstream; the reader store
/// is the preferred form).
pub fn derivedWithStore(
    comptime T: type,
    allocator: Allocator,
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(void),
        *base.DisposableStore,
    ) anyerror!T,
    location: ?DebugLocation,
) !*Derived(T, void, void) {
    const Adapter = struct {
        fn compute(
            run_context: @TypeOf(context),
            reader: *DerivedReader(void),
            summary: *void,
        ) anyerror!T {
            _ = summary;
            return compute_fn(run_context, reader, reader.store());
        }
    };
    return Derived(T, void, void).init(
        allocator,
        .{},
        context,
        Adapter.compute,
        null,
        location,
    );
}

/// Creates a derived whose value is disposed when it is replaced or cleared.
pub fn derivedDisposable(
    comptime T: type,
    allocator: Allocator,
    context: anytype,
    comptime compute_fn: fn (
        @TypeOf(context),
        *DerivedReader(void),
    ) anyerror!T,
    decode_fn: *const fn (context: ?*anyopaque, allocator: Allocator, value: T) void,
    location: ?DebugLocation,
) !*Derived(T, void, void) {
    return derivedOpts(
        T,
        allocator,
        .{ .dispose_value = decode_fn },
        context,
        compute_fn,
        location,
    );
}

test "derived module compiles" {
    try std.testing.expect(true);
}
