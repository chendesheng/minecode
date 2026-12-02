// Port of `src/vs/base/common/observableInternal/observables/constObservable.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const deps = @import("../commonFacade/deps.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;

/// An efficient observable whose value never changes. It is not tracked by
/// readers (adding an observer is a no-op), exactly like upstream.
pub fn ConstObservable(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        value: T,
        debug_name_data: DebugNameData,
        destroyed: bool = false,

        pub fn init(allocator: Allocator, value: T) !*Self {
            const self = try allocator.create(Self);
            self.* = .{
                .allocator = allocator,
                .value = value,
                .debug_name_data = DebugNameData.init(null, null, null),
            };
            return self;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.allocator.destroy(self);
        }

        pub fn observable(self: *Self) Observable(T) {
            return .{ .erased = self.erased() };
        }

        fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        pub fn debugName(self: *const Self) []const u8 {
            return self.debug_name_data.getDebugName("Const");
        }

        const vtable = ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = noop,
            .add_observer = noopAdd,
            .remove_observer = noopRemove,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugState,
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

        fn noop(_: *anyopaque) void {}

        fn noopAdd(_: *anyopaque, _: *const IObserver) void {}

        fn noopRemove(_: *anyopaque, _: *const IObserver) void {}

        fn debugNameThunk(context: *anyopaque) []const u8 {
            return cast(context).debugName();
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .const_observable;
        }

        fn debugState(_: *anyopaque) []const u8 {
            return "upToDate";
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

pub fn constObservable(comptime T: type, allocator: Allocator, value: T) !Observable(T) {
    const concrete = try ConstObservable(T).init(allocator, value);
    return concrete.observable();
}

test "constObservable returns its value" {
    const observable = try constObservable(i32, std.testing.allocator, 42);
    defer observable.destroy();
    try std.testing.expectEqual(@as(i32, 42), observable.get());
}
