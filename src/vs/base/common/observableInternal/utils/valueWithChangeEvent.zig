// Port of `src/vs/base/common/observableInternal/utils/valueWithChangeEvent.ts`.
//
// Adaptation: VS Code exposes `IValueWithChangeEvent<T>` with an `Event<void>`.
// The Zig contract uses an explicit listener callback plus a disposable
// subscription, because events are emitter/listener based.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../base.zig");
const baseObservable = @import("../observables/baseObservable.zig");
const observableFromEvent = @import("../observables/observableFromEvent.zig");
const deps = @import("../commonFacade/deps.zig");
const event = @import("../../event.zig");
const logging = @import("../logging/logging.zig");
const transactionModule = @import("../transaction.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugOwner = @import("../debugName.zig").DebugOwner;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const IDisposable = deps.IDisposable;
const BaseObservable = baseObservable.BaseObservable;

/// Port of upstream `IValueWithChangeEvent<T>`.
pub fn IValueWithChangeEvent(comptime T: type) type {
    return struct {
        context: *anyopaque,
        value_fn: *const fn (context: *anyopaque) T,
        on_did_change_fn: *const fn (
            context: *anyopaque,
            listener_context: ?*anyopaque,
            listener: *const fn (context: ?*anyopaque) anyerror!void,
        ) anyerror!IDisposable,

        pub fn value(self: @This()) T {
            return self.value_fn(self.context);
        }

        pub fn onDidChange(
            self: @This(),
            listener_context: anytype,
            comptime listener: fn (@TypeOf(listener_context)) anyerror!void,
        ) !IDisposable {
            const Context = @TypeOf(listener_context);
            return self.on_did_change_fn(
                self.context,
                switch (@typeInfo(Context)) {
                    .void => null,
                    else => @ptrCast(@alignCast(@constCast(listener_context))),
                },
                struct {
                    fn call(raw_context: ?*anyopaque) anyerror!void {
                        switch (@typeInfo(Context)) {
                            .void => return listener({}),
                            else => {
                                const typed: Context = @ptrCast(@alignCast(raw_context.?));
                                return listener(typed);
                            },
                        }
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

        pub fn interface(self: *Self) IValueWithChangeEvent(T) {
            return .{
                .context = self,
                .value_fn = valueThunk,
                .on_did_change_fn = onDidChangeThunk,
            };
        }

        fn valueThunk(context: *anyopaque) T {
            const self: *Self = @ptrCast(@alignCast(context));
            return self.value();
        }

        fn onDidChangeThunk(
            context: *anyopaque,
            listener_context: ?*anyopaque,
            listener: *const fn (context: ?*anyopaque) anyerror!void,
        ) anyerror!IDisposable {
            const self: *Self = @ptrCast(@alignCast(context));
            const Ctx = struct {
                ctx: ?*anyopaque,
                fn_ptr: *const fn (?*anyopaque) anyerror!void,
            };
            const holder = try self.allocator.create(Ctx);
            errdefer self.allocator.destroy(holder);
            holder.* = .{ .ctx = listener_context, .fn_ptr = listener };

            const Adapter = struct {
                allocator: Allocator,
                holder: *Ctx,
                inner: IDisposable,
                disposed: bool = false,

                fn onEvent(h: *Ctx) anyerror!void {
                    return h.fn_ptr(h.ctx);
                }

                fn dispose(raw: *anyopaque) void {
                    const a: *@This() = @ptrCast(@alignCast(raw));
                    if (a.disposed) return;
                    a.disposed = true;
                    a.inner.dispose();
                    a.allocator.destroy(a.holder);
                    a.allocator.destroy(a);
                }
            };
            const adapter = try self.allocator.create(Adapter);
            errdefer self.allocator.destroy(adapter);
            const inner = try event.fromObservableLight(T, self.allocator, self.observable, holder, Adapter.onEvent);
            adapter.* = .{
                .allocator = self.allocator,
                .holder = holder,
                .inner = inner,
            };
            return .{ .context = adapter, .disposeFn = Adapter.dispose };
        }

        pub fn onDidChange(
            self: *Self,
            listener_context: anytype,
            comptime listener: fn (@TypeOf(listener_context)) anyerror!void,
        ) !IDisposable {
            return event.fromObservableLight(T, self.allocator, self.observable, listener_context, listener);
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.allocator.destroy(self);
        }
    };
}

/// Port of upstream `observableFromValueWithChangeEvent`.
/// Subscribes lazily to `source.onDidChange` only while observed, and reads
/// `source.value()` directly when unobserved.
pub fn ObservableFromValueWithChangeEvent(comptime T: type) type {
    return struct {
        const Self = @This();

        allocator: Allocator,
        base: BaseObservable,
        source: IValueWithChangeEvent(T),
        subscription: IDisposable = .none,
        cached_value: T = undefined,
        has_value: bool = false,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            owner: ?*const DebugOwner,
            source: IValueWithChangeEvent(T),
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .base = BaseObservable.init(
                    allocator,
                    DebugNameData.init(owner, "valueWithChangeEvent", null),
                    location,
                    .{
                        .context = self,
                        .on_first_observer_added = onFirstObserverAddedHook,
                        .on_last_observer_removed = onLastObserverRemovedHook,
                    },
                ),
                .source = source,
            };
            self.base.self_handle = self.erased();
            logging.handleObservableCreated(self.erased(), location);
            return self;
        }

        fn onFirstObserverAddedHook(context: *anyopaque) void {
            cast(context).onFirstObserverAdded();
        }

        fn onLastObserverRemovedHook(context: *anyopaque) void {
            cast(context).onLastObserverRemoved();
        }

        fn onFirstObserverAdded(self: *Self) void {
            if (!self.subscription.isNone()) return;
            self.subscription = self.source.onDidChange(self, Self.onChange) catch |err| {
                deps.onUnexpectedError(err, "observableFromValueWithChangeEvent subscribe");
                return;
            };
        }

        fn onLastObserverRemoved(self: *Self) void {
            if (!self.subscription.isNone()) {
                self.subscription.dispose();
                self.subscription = .none;
            }
            self.has_value = false;
        }

        fn onChange(self: *Self) !void {
            const new_value = self.source.value();
            const old_value = self.cached_value;
            const had_value = self.has_value;

            const did_change = !had_value or !deps.strictEqualsValue(T, old_value, new_value);
            if (!did_change) {
                logging.handleObservableUpdated(self.erased());
                return;
            }
            self.cached_value = new_value;
            self.has_value = true;
            if (!had_value) {
                logging.handleObservableUpdated(self.erased());
                return;
            }

            logging.handleObservableUpdated(self.erased());
            const VisitCtx = struct {
                observable: ErasedObservable,
                tx: base.ITransaction,
                fn visit(ctx: @This(), observer: *const IObserver) void {
                    ctx.tx.updateObserver(observer, ctx.observable);
                    observer.handleChange(ctx.observable, null);
                }
            };
            if (observableFromEvent.global_transaction) |existing| {
                baseObservable.forEachObserver(
                    self.allocator,
                    &self.base.observers,
                    VisitCtx{ .observable = self.erased(), .tx = existing },
                    VisitCtx.visit,
                );
            } else {
                var tx = transactionModule.TransactionImpl.init(self.allocator, self.debugName());
                defer tx.deinit();
                defer tx.finish();
                baseObservable.forEachObserver(
                    self.allocator,
                    &self.base.observers,
                    VisitCtx{ .observable = self.erased(), .tx = tx.interface() },
                    VisitCtx.visit,
                );
            }
        }

        pub fn get(self: *Self) T {
            if (!self.subscription.isNone()) {
                if (!self.has_value) {
                    self.cached_value = self.source.value();
                    self.has_value = true;
                }
                return self.cached_value;
            }
            return self.source.value();
        }

        pub fn observable(self: *Self) Observable(T) {
            return .{ .erased = self.erased() };
        }

        fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        pub fn debugName(self: *const Self) []const u8 {
            return self.base.debugName("valueWithChangeEvent");
        }

        pub fn destroy(self: *Self) void {
            if (self.destroyed) return;
            self.destroyed = true;
            self.onLastObserverRemoved();
            self.base.deinit();
            self.allocator.destroy(self);
        }

        const vtable = ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = reportChangesThunk,
            .add_observer = addObserverThunk,
            .remove_observer = removeObserverThunk,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugStateThunk,
            .debug_value = debugValueThunk,
            .debug_observers = debugObserversThunk,
            .destroy = destroyThunk,
        };

        fn cast(context: *anyopaque) *Self {
            return @ptrCast(@alignCast(context));
        }

        fn getInto(context: *anyopaque, out: *anyopaque) void {
            const self = cast(context);
            const target: *T = @ptrCast(@alignCast(out));
            target.* = self.get();
        }

        fn reportChangesThunk(context: *anyopaque) void {
            _ = cast(context).get();
        }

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
            return .from_event;
        }

        fn debugStateThunk(context: *anyopaque) []const u8 {
            return if (cast(context).has_value) "upToDate" else "initial";
        }

        fn debugValueThunk(context: *anyopaque, allocator: Allocator) ?[]const u8 {
            const self = cast(context);
            if (!self.has_value) return null;
            return baseObservable.debugFormatValue(allocator, T, self.cached_value);
        }

        fn debugObserversThunk(context: *anyopaque, allocator: Allocator) ?[]*const IObserver {
            return cast(context).base.debugGetObservers(allocator);
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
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
    return ObservableFromValueWithChangeEvent(T).init(allocator, owner, source, null);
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
