// Port of `src/vs/base/common/observableInternal/utils/valueWithChangeEvent.ts`.
//
// Adaptation: VS Code exposes `IValueWithChangeEvent<T>` with an `Event<void>`.
// The Zig contract uses an explicit listener callback plus a disposable
// subscription, because events are emitter/listener based.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const observableValueModule = @import("../observables/observableValue.zig");
const deps = @import("../commonFacade/deps.zig");
const DebugOwner = @import("../debugName.zig").DebugOwner;

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const IDisposable = deps.IDisposable;
const ObservableValue = observableValueModule.ObservableValue;

/// Port of upstream `IValueWithChangeEvent<T>`.
pub fn IValueWithChangeEvent(comptime T: type) type {
    return struct {
        context: *anyopaque,
        value_fn: *const fn (context: *anyopaque) T,
        on_did_change_fn: *const fn (
            context: *anyopaque,
            listener_context: *anyopaque,
            listener: *const fn (context: *anyopaque) anyerror!void,
        ) anyerror!IDisposable,

        pub fn value(self: @This()) T {
            return self.value_fn(self.context);
        }

        pub fn onDidChange(
            self: @This(),
            listener_context: anytype,
            comptime listener: fn (@TypeOf(listener_context)) anyerror!void,
        ) !IDisposable {
            return self.on_did_change_fn(
                self.context,
                @ptrCast(@alignCast(listener_context)),
                struct {
                    fn call(raw_context: *anyopaque) anyerror!void {
                        const typed: @TypeOf(listener_context) = @ptrCast(@alignCast(raw_context));
                        return listener(typed);
                    }
                }.call,
            );
        }
    };
}

/// Port of upstream `ValueWithChangeEventFromObservable`.
pub fn ValueWithChangeEventFromObservable(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        observable: Observable(T),
        destroyed: bool = false,

        pub fn init(allocator: Allocator, observable: Observable(T)) !*Self {
            const self = try allocator.create(Self);
            self.* = .{ .allocator = allocator, .observable = observable };
            return self;
        }

        pub fn value(self: *Self) T {
            return self.observable.get();
        }

        const Bridge = struct {
            allocator: Allocator,
            observable: Observable(T),
            listener_context: *anyopaque,
            listener: *const fn (context: *anyopaque) anyerror!void,
            observer: IObserver = undefined,

            fn handleChange(context: *anyopaque, _: ErasedObservable, _: ?*const anyopaque) void {
                const bridge: *@This() = @ptrCast(@alignCast(context));
                bridge.listener(bridge.listener_context) catch {};
            }

            fn handlePossibleChange(_: *anyopaque, _: ErasedObservable) void {}
            fn beginUpdate(_: *anyopaque, _: ErasedObservable) void {}
            fn endUpdate(_: *anyopaque, _: ErasedObservable) void {}

            fn dispose(context: *anyopaque) void {
                const bridge: *@This() = @ptrCast(@alignCast(context));
                bridge.disposeTyped();
            }

            fn disposeTyped(self: *@This()) void {
                self.observable.removeObserver(&self.observer);
                self.allocator.destroy(self);
            }
        };

        pub fn onDidChange(
            self: *Self,
            listener_context: anytype,
            comptime listener: fn (@TypeOf(listener_context)) anyerror!void,
        ) !IDisposable {
            const bridge = try self.allocator.create(Bridge);
            bridge.* = .{
                .allocator = self.allocator,
                .observable = self.observable,
                .listener_context = @ptrCast(@alignCast(listener_context)),
                .listener = struct {
                    fn call(raw_context: *anyopaque) anyerror!void {
                        const typed: @TypeOf(listener_context) = @ptrCast(@alignCast(raw_context));
                        return listener(typed);
                    }
                }.call,
            };
            bridge.observer = .{
                .context = bridge,
                .vtable = &observer_vtable,
            };
            self.observable.addObserver(&bridge.observer);
            return IDisposable.from(Bridge, bridge, Bridge.disposeTyped);
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.allocator.destroy(self);
        }

        const observer_vtable = IObserver.VTable{
            .begin_update = Bridge.beginUpdate,
            .end_update = Bridge.endUpdate,
            .handle_possible_change = Bridge.handlePossibleChange,
            .handle_change = Bridge.handleChange,
        };
    };
}

/// Port of upstream `observableFromValueWithChangeEvent`.
pub fn ObservableFromValueWithChangeEvent(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: Allocator,
        source: IValueWithChangeEvent(T),
        value: *ObservableValue(T, void),
        subscription: IDisposable,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            source: IValueWithChangeEvent(T),
        ) !*Self {
            const initial = source.value();
            const value = try ObservableValue(T, void).init(
                allocator,
                .init(null, "valueWithChangeEvent", null),
                initial,
                deps.strictEquals(T),
                null,
            );
            errdefer value.destroy();
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .source = source,
                .value = value,
                .subscription = .{},
            };
            self.subscription = try source.onDidChange(self, Self.onChange);
            return self;
        }

        fn onChange(self: *Self) !void {
            self.value.set(self.source.value(), null, null);
        }

        pub fn observable(self: *Self) Observable(T) {
            return self.value.observable();
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.subscription.dispose();
            self.value.destroy();
            self.allocator.destroy(self);
        }
    };
}

/// A value-with-change adapter whose change callback recomputes the value from
/// its source rather than reading a cached observable.
pub fn observableFromValueWithChangeEvent(
    comptime T: type,
    allocator: Allocator,
    owner: ?*const DebugOwner,
    source: IValueWithChangeEvent(T),
) !*ObservableFromValueWithChangeEvent(T) {
    _ = owner;
    return ObservableFromValueWithChangeEvent(T).init(allocator, source);
}

test "ValueWithChangeEventFromObservable forwards changes" {
    const observableValue = @import("../observables/observableValue.zig");
    const a = std.testing.allocator;
    const source = try observableValue.observableValue(i32, void, a, "source", 1, null);
    defer source.destroy();
    const adapter = try ValueWithChangeEventFromObservable(i32).init(a, source.observable());
    defer adapter.destroy();

    var seen: i32 = 0;
    const Ctx = struct {
        seen: *i32,
        fn changed(self: *@This()) !void {
            self.seen.* += 1;
        }
    };
    var ctx = Ctx{ .seen = &seen };
    var subscription = try adapter.onDidChange(&ctx, Ctx.changed);
    defer subscription.dispose();
    source.set(2, null, null);
    try std.testing.expectEqual(@as(i32, 1), seen);
}
