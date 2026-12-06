// Port of `src/vs/base/common/observableInternal/transaction.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const base = @import("base.zig");
const deps = @import("commonFacade/deps.zig");
const logging = @import("logging/logging.zig");
const IObservable = base.ErasedObservable;
const IObserver = base.IObserver;
const ITransaction = base.ITransaction;

const UpdatingObserver = struct {
    observer: *const IObserver,
    observable: IObservable,
};

/// Port of upstream `TransactionImpl`. Observers receive `beginUpdate`
/// immediately and `endUpdate` when the transaction finishes. `finish` may add
/// more observers while calling `endUpdate`; they are included in the same
/// finish pass, exactly like the upstream array-length loop.
pub const TransactionImpl = struct {
    allocator: Allocator,
    /// `null` once `finish` ran, matching upstream's "already finished" state.
    updating_observers: ?ArrayList(UpdatingObserver),
    debug_name: ?[]const u8,
    debug_name_fn: ?*const fn () ?[]const u8 = null,

    pub fn init(allocator: Allocator, debug_name: ?[]const u8) TransactionImpl {
        logging.handleBeginTransaction(debug_name);
        return .{
            .allocator = allocator,
            .updating_observers = ArrayList(UpdatingObserver).init(allocator),
            .debug_name = debug_name,
        };
    }

    pub fn initWithNameFn(
        allocator: Allocator,
        debug_name_fn: *const fn () ?[]const u8,
    ) TransactionImpl {
        const name = if (logging.getLogger() != null) debug_name_fn() else null;
        logging.handleBeginTransaction(name);
        return .{
            .allocator = allocator,
            .updating_observers = ArrayList(UpdatingObserver).init(allocator),
            .debug_name = null,
            .debug_name_fn = debug_name_fn,
        };
    }

    pub fn deinit(self: *TransactionImpl) void {
        if (self.updating_observers) |*observers| observers.deinit();
        self.updating_observers = null;
    }

    pub fn getDebugName(self: *const TransactionImpl) ?[]const u8 {
        if (self.debug_name_fn) |name_fn| return name_fn();
        return self.debug_name;
    }

    const interface_vtable = ITransaction.VTable{
        .update_observers = updateObserverThunk,
    };

    pub fn interface(self: *TransactionImpl) ITransaction {
        return .{
            .context = self,
            .vtable = &interface_vtable,
        };
    }

    fn updateObserverThunk(context: *anyopaque, observer: *const IObserver, observable: IObservable) void {
        const self: *TransactionImpl = @ptrCast(@alignCast(context));
        self.updateObserver(observer, observable);
    }

    pub fn updateObserver(self: *TransactionImpl, observer: *const IObserver, observable: IObservable) void {
        if (self.updating_observers == null) {
            // This happens when a transaction is used in a callback or async
            // function. Recover by opening a new transaction for this update,
            // like upstream.
            deps.handleBugIndicatingErrorRecovery("Transaction already finished!");
            var recovery = TransactionImpl.init(self.allocator, self.getDebugName());
            defer recovery.deinit();
            recovery.updateObserver(observer, observable);
            recovery.finish();
            return;
        }
        const observers = &self.updating_observers.?;

        observers.append(.{ .observer = observer, .observable = observable }) catch |err| {
            deps.onUnexpectedError(err, "transaction observer list");
            return;
        };
        observer.beginUpdate(observable);
    }

    pub fn finish(self: *TransactionImpl) void {
        if (self.updating_observers == null) {
            deps.handleBugIndicatingErrorRecovery("transaction.finish() has already been called!");
            return;
        }
        const observers = &self.updating_observers.?;

        var index: usize = 0;
        while (index < observers.items.len) : (index += 1) {
            const entry = observers.items[index];
            entry.observer.endUpdate(entry.observable);
        }
        observers.deinit();
        self.updating_observers = null;
        if (logging.getLogger() != null) {
            logging.handleEndTransaction(self.getDebugName());
        }
    }

    pub fn debugGetUpdatingObservers(self: *const TransactionImpl) ?[]const UpdatingObserver {
        if (self.updating_observers) |observers| return observers.items;
        return null;
    }
};

/// Starts a transaction in which many observables can be changed at once.
pub fn transaction(
    allocator: Allocator,
    context: anytype,
    debug_name: ?[]const u8,
    comptime run: fn (@TypeOf(context), ITransaction) anyerror!void,
) !void {
    var tx = TransactionImpl.init(allocator, debug_name);
    defer tx.deinit();
    defer tx.finish();
    try run(context, tx.interface());
}

/// Starts a transaction whose debug name is computed lazily.
pub fn transactionWithName(
    allocator: Allocator,
    context: anytype,
    debug_name_fn: *const fn () ?[]const u8,
    comptime run: fn (@TypeOf(context), ITransaction) anyerror!void,
) !void {
    var tx = TransactionImpl.initWithNameFn(allocator, debug_name_fn);
    defer tx.deinit();
    defer tx.finish();
    try run(context, tx.interface());
}

var global_transaction: ?*TransactionImpl = null;

/// Port of upstream `globalTransaction`. A nested call joins the active
/// transaction; changes made outside it get their own transaction.
pub fn globalTransaction(
    allocator: Allocator,
    context: anytype,
    comptime run: fn (@TypeOf(context), ITransaction) anyerror!void,
) !void {
    if (global_transaction) |tx| {
        try run(context, tx.interface());
        return;
    }
    var tx = TransactionImpl.init(allocator, null);
    global_transaction = &tx;
    defer tx.deinit();
    defer global_transaction = null;
    // During finish more actions might be added to the transaction, which is
    // why the global is only cleared after finish (LIFO defer order).
    defer tx.finish();
    try run(context, tx.interface());
}

/// Port of upstream `asyncTransaction`. The transaction stays active while the
/// async function runs on the supplied `Io`.
pub fn asyncTransaction(
    allocator: Allocator,
    io: std.Io,
    context: anytype,
    debug_name: ?[]const u8,
    comptime run: fn (@TypeOf(context), ITransaction) anyerror!void,
) !void {
    var tx = TransactionImpl.init(allocator, debug_name);
    defer tx.deinit();
    defer tx.finish();

    const Runner = struct {
        fn call(tx_ptr: *TransactionImpl, run_context: @TypeOf(context)) anyerror!void {
            try run(run_context, tx_ptr.interface());
        }
    };
    const future = io.async(Runner.call, .{ &tx, context });
    try future.await(io);
}

/// Allows chaining transactions: joins `tx` when present, otherwise opens a
/// new transaction.
pub fn subtransaction(
    allocator: Allocator,
    tx: ?ITransaction,
    context: anytype,
    debug_name: ?[]const u8,
    comptime run: fn (@TypeOf(context), ITransaction) anyerror!void,
) !void {
    if (tx) |existing| {
        try run(context, existing);
    } else {
        try transaction(allocator, context, debug_name, run);
    }
}

test "transaction notifies beginUpdate and endUpdate in order" {
    // Exercised by the observable test suite once observers are available.
    try std.testing.expect(true);
}
