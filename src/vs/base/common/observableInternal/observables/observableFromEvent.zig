// Port of `src/vs/base/common/observableInternal/observables/observableFromEvent.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const base = @import("../base.zig");
const baseObservable = @import("../observables/baseObservable.zig");
const deps = @import("../commonFacade/deps.zig");
const event = @import("../../event.zig");
const DebugNameData = @import("../debugName.zig").DebugNameData;
const DebugOwner = @import("../debugName.zig").DebugOwner;
const DebugLocation = @import("../debugLocation.zig").DebugLocation;
const logging = @import("../logging/logging.zig");
const transaction = @import("../transaction.zig");

const Observable = base.Observable;
const ErasedObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const ITransaction = base.ITransaction;
const BaseObservable = baseObservable.BaseObservable;
const Emitter = event.Emitter;
const SignalSubscription = event.SignalSubscription;

pub fn FromEventOptions(comptime T: type) type {
    return struct {
        owner: ?*const DebugOwner = null,
        debug_name: ?[]const u8 = null,
        equality: deps.EqualityComparer(T) = deps.strictEquals(T),
        dispose_value: ?*const fn (context: ?*anyopaque, allocator: Allocator, value: T) void = null,
        get_transaction_ctx: ?*anyopaque = null,
        get_transaction: ?*const fn (context: *anyopaque) ?ITransaction = null,
    };
}

pub fn FromEventObservable(comptime TArgs: type, comptime T: type) type {
    return struct {
        const Self = @This();

        /// Upstream `FromEventObservable.globalTransaction` is static per
        /// instantiation.
        var global_transaction: ?ITransaction = null;

        allocator: Allocator,
        base: BaseObservable,
        emitter: *Emitter(TArgs),
        get_value_ctx: *anyopaque,
        get_value_fn: *const fn (context: *anyopaque, args: ?TArgs) anyerror!T,
        equality: deps.EqualityComparer(T),
        dispose_value: ?*const fn (context: ?*anyopaque, allocator: Allocator, value: T) void,
        get_transaction_ctx: ?*anyopaque,
        get_transaction_fn: ?*const fn (context: *anyopaque) ?ITransaction,
        value: T = undefined,
        has_value: bool = false,
        subscription: ?SignalSubscription = null,
        destroyed: bool = false,

        pub fn init(
            allocator: Allocator,
            options: FromEventOptions(T),
            emitter: *Emitter(TArgs),
            get_value_ctx: anytype,
            comptime get_value_fn: fn (@TypeOf(get_value_ctx), ?TArgs) anyerror!T,
            location: ?DebugLocation,
        ) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{
                .allocator = allocator,
                .base = BaseObservable.init(
                    allocator,
                    DebugNameData.init(options.owner, options.debug_name, null),
                    location,
                    .{
                        .context = self,
                        .on_first_observer_added = onFirstObserverAddedHook,
                        .on_last_observer_removed = onLastObserverRemovedHook,
                    },
                ),
                .emitter = emitter,
                .get_value_ctx = @ptrCast(@alignCast(get_value_ctx)),
                .get_value_fn = struct {
                    fn call(context: *anyopaque, args: ?TArgs) anyerror!T {
                        const typed_ctx: @TypeOf(get_value_ctx) = @ptrCast(@alignCast(context));
                        return get_value_fn(typed_ctx, args);
                    }
                }.call,
                .equality = options.equality,
                .dispose_value = options.dispose_value,
                .get_transaction_ctx = options.get_transaction_ctx,
                .get_transaction_fn = options.get_transaction,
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
            if (self.has_value) {
                if (self.dispose_value) |dispose| dispose(null, self.allocator, self.value);
                self.has_value = false;
            }
            self.base.deinit();
            self.allocator.destroy(self);
        }

        pub fn observable(self: *Self) Observable(T) {
            return .{ .erased = self.erased() };
        }

        fn erased(self: *Self) ErasedObservable {
            return .{ .context = self, .vtable = &vtable };
        }

        fn onFirstObserverAddedHook(context: *anyopaque) void {
            cast(context).onFirstObserverAdded();
        }

        fn onLastObserverRemovedHook(context: *anyopaque) void {
            cast(context).onLastObserverRemoved();
        }

        pub fn debugName(self: *const Self) []const u8 {
            const name = self.base.debug_name_data.getDebugName("");
            if (name.len > 0) return name;
            return "From Event";
        }

        fn getTransaction(self: *Self) ?ITransaction {
            if (self.get_transaction_fn) |getter| return getter(self.get_transaction_ctx.?);
            return global_transaction;
        }

        fn onFirstObserverAdded(self: *Self) void {
            if (self.subscription == null) {
                self.subscription = self.emitter.listenDisposable(self, handleEvent) catch |err| {
                    deps.onUnexpectedError(err, "observableFromEvent subscribe");
                    return;
                };
            }
        }

        fn onLastObserverRemoved(self: *Self) void {
            if (self.subscription) |subscription| subscription.dispose();
            self.subscription = null;
            if (self.has_value) {
                if (self.dispose_value) |dispose| dispose(null, self.allocator, self.value);
                self.has_value = false;
            }
        }

        fn handleEvent(args: TArgs, self: *Self) anyerror!void {
            try self.updateFromArgs(args);
        }

        fn updateFromArgs(self: *Self, args: ?TArgs) anyerror!void {
            const new_value = try self.get_value_fn(self.get_value_ctx, args);
            const old_value = self.value;
            const had_value = self.has_value;

            const did_change = !had_value or !self.equality(old_value, new_value);
            var did_run_transaction = false;

            if (did_change) {
                if (had_value) {
                    if (self.dispose_value) |dispose| dispose(null, self.allocator, old_value);
                }
                self.value = new_value;
                self.has_value = true;

                if (had_value) {
                    did_run_transaction = true;
                    const tx_holder: ?ITransaction = self.getTransaction();
                    const SubCtx = struct {
                        self: *Self,
                    };
                    const run = struct {
                        fn call(ctx: SubCtx, tx: ITransaction) anyerror!void {
                            logging.handleObservableUpdated(ctx.self.erased());
                            var index: usize = 0;
                            while (index < ctx.self.base.observers.items.len) {
                                const observer = ctx.self.base.observers.items[index];
                                tx.updateObserver(observer, ctx.self.erased());
                                observer.handleChange(ctx.self.erased(), null);
                                if (index < ctx.self.base.observers.items.len and ctx.self.base.observers.items[index].sameAs(observer)) {
                                    index += 1;
                                }
                            }
                        }
                    };
                    if (tx_holder) |existing| {
                        try run.call(.{ .self = self }, existing);
                    } else {
                        var local = transaction.TransactionImpl.init(self.allocator, self.debugName());
                        defer local.deinit();
                        defer local.finish();
                        try run.call(.{ .self = self }, local.interface());
                    }
                }
            }

            if (!did_run_transaction) {
                logging.handleObservableUpdated(self.erased());
            }
        }

        pub fn get(self: *Self) T {
            if (self.subscription != null) {
                if (!self.has_value) {
                    self.updateFromArgs(null) catch |err| {
                        deps.onBugIndicatingError(err, "observableFromEvent initial value");
                    };
                }
                return self.value;
            }
            return self.get_value_fn(self.get_value_ctx, null) catch |err| {
                deps.onBugIndicatingError(err, "observableFromEvent getValue");
                @panic("observableFromEvent getValue failed");
            };
        }

        /// Batches all event deliveries inside `run` into the given
        /// transaction.
        pub fn batchEventsGlobally(tx: ITransaction, context: anytype, comptime run: fn (@TypeOf(context)) anyerror!void) !void {
            var did_set = false;
            if (global_transaction == null) {
                global_transaction = tx;
                did_set = true;
            }
            defer if (did_set) {
                global_transaction = null;
            };
            try run(context);
        }

        const vtable = ErasedObservable.VTable{
            .get_into = getInto,
            .report_changes = noop,
            .add_observer = addObserverThunk,
            .remove_observer = removeObserverThunk,
            .debug_name = debugNameThunk,
            .debug_kind = debugKind,
            .debug_state = debugStateThunk,
            .debug_value = debugValueThunk,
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
            return .from_event;
        }

        fn debugStateThunk(context: *anyopaque) []const u8 {
            return if (cast(context).has_value) "upToDate" else "initial";
        }

        fn debugValueThunk(context: *anyopaque, allocator: Allocator) ?[]const u8 {
            const self = cast(context);
            if (!self.has_value) return null;
            return baseObservable.debugFormatValue(allocator, T, self.value);
        }

        fn destroyThunk(context: *anyopaque) void {
            cast(context).destroy();
        }
    };
}

pub fn observableFromEvent(
    comptime TArgs: type,
    comptime T: type,
    allocator: Allocator,
    emitter: *Emitter(TArgs),
    get_value_ctx: anytype,
    comptime get_value_fn: fn (@TypeOf(get_value_ctx), ?TArgs) anyerror!T,
    location: ?DebugLocation,
) !*FromEventObservable(TArgs, T) {
    return FromEventObservable(TArgs, T).init(
        allocator,
        .{},
        emitter,
        get_value_ctx,
        get_value_fn,
        location,
    );
}

pub fn observableFromEventOpts(
    comptime TArgs: type,
    comptime T: type,
    allocator: Allocator,
    options: FromEventOptions(T),
    emitter: *Emitter(TArgs),
    get_value_ctx: anytype,
    comptime get_value_fn: fn (@TypeOf(get_value_ctx), ?TArgs) anyerror!T,
    location: ?DebugLocation,
) !*FromEventObservable(TArgs, T) {
    return FromEventObservable(TArgs, T).init(
        allocator,
        options,
        emitter,
        get_value_ctx,
        get_value_fn,
        location,
    );
}
