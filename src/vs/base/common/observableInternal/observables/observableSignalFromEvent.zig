// Port of `src/vs/base/common/observableInternal/observables/observableSignalFromEvent.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const baseObservable = @import("../observables/baseObservable.zig");
const event = @import("../../event.zig");
const Deb = @import("../commonFacade/deps.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const logging = @import("../logging/logging.zig");
const transaction = @import("../transaction.zig");

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const BaseObservable = baseObservable.BaseObservable;
const Emitter = event.Emitter;
const SignalSubscription = event.SignalSubscription;

pub fn ObservableSignalFromEvent(comptime TArgs: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        base: BaseObservable,
        emitter: *Emitter(TArgs),
        subscription: ?SignalSubscription = null,
        debug_name_value: []const u8,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            name: []const u8,
            emitter: *Emitter(TArgs),
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .base = BaseObservable.init(
                    allocator,
                    DebugNameData.init(null, name, null),
                    location,
                    .{
                        .context = self,
                        .on_first_observer_added = onFirstObserverAddedHook,
                        .on_last_observer_removed = onLastObserverRemovedHook,
                    },
                ),
                .emitter = emitter,
                .debug_name_value = name,
            };
            self.base.self_handle = self.erased();
            logging.handleObservableCreated(self.erased(), location);
            return self;
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            if (self.subscription) |subscription| subscription.dispose();
            self.subscription = null;
            self.base.deinit();
            self.allocator.destroy(self);
        }

        pub fn observable(self: *Self) Observable(void) {
            return .{ .erased = self.erased() };
        }

        fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        pub fn debugName(self: *const Self) []const u8 {
            return self.debug_name_value;
        }

        fn onFirstObserverAdded(self: *Self) void {
            if (self.subscription == null) {
                self.subscription = self.emitter.listenDisposable(self, handleEvent) catch |err| {
                    Deb.onUnexpectedError(err, "observableSignalFromEvent subscribe");
                    return;
                };
            }
        }

        fn handleEvent(_: TArgs, self: *Self) anyerror!void {
            var tx = transaction.TransactionImpl.init(self.allocator, self.debug_name_value);
            defer tx.deinit();
            defer tx.finish();
            var index: usize = 0;
            while (index < self.base.observers.items.len) {
                const observer = self.base.observers.items[index];
                tx.updateObserver(observer, self.erased());
                observer.handleChange(self.erased(), null);
                if (index < self.base.observers.items.len and self.base.observers.items[index].sameAs(observer)) {
                    index += 1;
                }
            }
        }

        fn onLastObserverRemoved(self: *Self) void {
            if (self.subscription) |subscription| subscription.dispose();
            self.subscription = null;
        }

        fn onFirstObserverAddedHook(context: *anyopaque) void {
            cast(context).onFirstObserverAdded();
        }

        fn onLastObserverRemovedHook(context: *anyopaque) void {
            cast(context).onLastObserverRemoved();
        }

        const vtable = ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = noop,
            .add_observer = addObserverThunk,
            .remove_observer = removeObserverThunk,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugState,
            .destroy = destroyThunk,
        };

        fn cast(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn getInto(_: *anyopaque, _: *anyopaque) void {}

        fn noop(_: *anyopaque) void {}

        fn addObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.addObserver(observer);
        }

        fn removeObserverThunk(context: *anyopaque, observer: *const IObserver) void {
            cast(context).base.removeObserver(observer);
        }

        fn debugNameThunk(context: *anyopaque) []const u8 {
            return cast(context).debugName();
        }

        fn debugKind(_: *anyopaque) base.ObservableKind {
            return .signal_from_event;
        }

        fn debugState(_: *anyopaque) []const u8 {
            return "upToDate";
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

pub fn observableSignalFromEvent(
    comptime TArgs: type,
    allocator: Allocator,
    name: []const u8,
    emitter: *Emitter(TArgs),
    location: ?DebugLocation,
) !*ObservableSignalFromEvent(TArgs) {
    return ObservableSignalFromEvent(TArgs).init(allocator, name, emitter, location);
}
