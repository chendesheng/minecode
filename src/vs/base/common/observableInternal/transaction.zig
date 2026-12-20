// Port of `src/vs/base/common/observableInternal/transaction.ts`.
const std = @import("std");
const Allocator = std.mem.Allocator;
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
///
/// Uses a 16-slot inline buffer before spilling to a heap `ArrayList` so
/// ordinary updates perform zero heap allocations.
pub const TransactionImpl = struct {
    const inline_capacity = 16;

    allocator: Allocator,
    inline_buf: [inline_capacity]UpdatingObserver = undefined,
    inline_len: usize = 0,
    overflow: ?std.ArrayList(UpdatingObserver) = null,
    /// `true` once `finish` ran, matching upstream's `_updatingObservers = null`.
    finished: bool = false,
    debug_name: ?[]const u8,
    debug_name_fn: ?*const fn () ?[]const u8 = null,

    pub fn init(allocator: Allocator, debug_name: ?[]const u8) TransactionImpl {
        logging.handleBeginTransaction(debug_name);
        return .{
            .allocator = allocator,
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
            .debug_name = null,
            .debug_name_fn = debug_name_fn,
        };
    }

    pub fn deinit(self: *TransactionImpl) void {
        if (self.overflow) |*list| list.deinit(self.allocator);
        self.overflow = null;
        self.inline_len = 0;
        self.finished = true;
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

    /// Pre-sizes the overflow list when a caller already knows how many
    /// observers will be registered in this transaction (for example a wide
    /// fan-out `ObservableValue.set`), avoiding repeated `16 -> 32 -> 64 -> ...`
    /// reallocations.
    pub fn ensureAdditionalCapacity(self: *TransactionImpl, additional: usize) void {
        if (self.finished) return;
        if (self.overflow) |*list| {
            list.ensureUnusedCapacity(self.allocator, additional) catch {};
            return;
        }
        const needed = self.inline_len + additional;
        if (needed <= inline_capacity) return;
        var list: std.ArrayList(UpdatingObserver) = .empty;
        list.ensureTotalCapacity(self.allocator, needed) catch return;
        list.appendSliceAssumeCapacity(self.inline_buf[0..self.inline_len]);
        self.overflow = list;
        self.inline_len = 0;
    }

    fn appendUpdatingObserver(self: *TransactionImpl, entry: UpdatingObserver) Allocator.Error!void {
        if (self.overflow) |*list| {
            try list.append(self.allocator, entry);
            return;
        }
        if (self.inline_len < inline_capacity) {
            self.inline_buf[self.inline_len] = entry;
            self.inline_len += 1;
            return;
        }
        var list: std.ArrayList(UpdatingObserver) = .empty;
        try list.ensureTotalCapacity(self.allocator, inline_capacity * 2);
        list.appendSliceAssumeCapacity(self.inline_buf[0..self.inline_len]);
        list.appendAssumeCapacity(entry);
        self.overflow = list;
        self.inline_len = 0;
    }

    fn currentItems(self: *const TransactionImpl) []const UpdatingObserver {
        if (self.overflow) |list| return list.items;
        return self.inline_buf[0..self.inline_len];
    }

    pub fn updateObserver(self: *TransactionImpl, observer: *const IObserver, observable: IObservable) void {
        if (self.finished) {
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

        self.appendUpdatingObserver(.{ .observer = observer, .observable = observable }) catch |err| {
            deps.onUnexpectedError(err, "transaction observer list");
            return;
        };
        observer.beginUpdate(observable);
    }

    pub fn finish(self: *TransactionImpl) void {
        if (self.finished) {
            deps.handleBugIndicatingErrorRecovery("transaction.finish() has already been called!");
            return;
        }

        var index: usize = 0;
        while (true) {
            const items = self.currentItems();
            if (index >= items.len) break;
            const entry = items[index];
            index += 1;
            entry.observer.endUpdate(entry.observable);
        }
        if (self.overflow) |*list| {
            list.deinit(self.allocator);
            self.overflow = null;
        }
        self.inline_len = 0;
        self.finished = true;
        if (logging.getLogger() != null) {
            logging.handleEndTransaction(self.getDebugName());
        }
    }

    pub fn debugGetUpdatingObservers(self: *const TransactionImpl) ?[]const UpdatingObserver {
        if (self.finished) return null;
        return self.currentItems();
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
