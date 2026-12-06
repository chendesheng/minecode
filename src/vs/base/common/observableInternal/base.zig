// Port of `src/vs/base/common/observableInternal/base.ts`.
//
// Adaptation: TypeScript's `IObservable<T>` is a class instance whose `get()`
// has the generic result type. Zig values cannot be stored in one erased
// container while keeping `get()` typed, so the port splits the contract in
// two:
//  * `Observable(T)` is the typed handle (upstream `IObservable<T>`). It
//    carries an `ErasedObservable` and knows `T` for `get`/`read`.
//  * `ErasedObservable` is what dependency tracking, observer notification and
//    the debug graph store. Identity is the concrete observable's address
//    (`context`), matching JavaScript object identity in the upstream `Set`s.
// Change payloads are erased pointers (`?*const anyopaque`); a change tracker
// casts them back using the observable's compile-time change type.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ArrayList = std.array_list.Managed;
const deps = @import("commonFacade/deps.zig");

pub const IDisposable = deps.IDisposable;
pub const DisposableStore = deps.DisposableStore;

pub const DebugOwner = @import("debugName.zig").DebugOwner;

pub const ObservableKind = enum {
    observable_value,
    lazy_observable_value,
    derived,
    autorun,
    from_event,
    signal,
    signal_from_event,
    const_observable,
    unknown,
};

/// Type-erased observable used by the dependency graph, transactions and
/// observers. The vtable functions all receive the concrete observable as
/// `context`.
pub const ErasedObservable = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        get_into: *const fn (context: *anyopaque, out: *anyopaque) void,
        report_changes: *const fn (context: *anyopaque) void,
        add_observer: *const fn (context: *anyopaque, observer: *const IObserver) void,
        remove_observer: *const fn (context: *anyopaque, observer: *const IObserver) void,
        debug_name: *const fn (context: *anyopaque) []const u8,
        debug_kind: *const fn (context: *anyopaque) ObservableKind,
        debug_state: *const fn (context: *anyopaque) []const u8,
        debug_value: ?*const fn (context: *anyopaque, allocator: Allocator) ?[]const u8 = null,
        debug_dependencies: ?*const fn (context: *anyopaque, allocator: Allocator) ?[]ErasedObservable = null,
        debug_observers: ?*const fn (context: *anyopaque, allocator: Allocator) ?[]*const IObserver = null,
        destroy: *const fn (context: *anyopaque) void,
    };

    /// JavaScript object identity. Two handles to the same concrete observable
    /// share their context pointer.
    pub fn sameAs(self: ErasedObservable, other: ErasedObservable) bool {
        return self.context == other.context;
    }

    pub fn getInto(self: ErasedObservable, out: *anyopaque) void {
        self.vtable.get_into(self.context, out);
    }

    pub fn reportChanges(self: ErasedObservable) void {
        self.vtable.report_changes(self.context);
    }

    pub fn addObserver(self: ErasedObservable, observer: *const IObserver) void {
        self.vtable.add_observer(self.context, observer);
    }

    pub fn removeObserver(self: ErasedObservable, observer: *const IObserver) void {
        self.vtable.remove_observer(self.context, observer);
    }

    pub fn debugName(self: ErasedObservable) []const u8 {
        return self.vtable.debug_name(self.context);
    }

    pub fn debugKind(self: ErasedObservable) ObservableKind {
        return self.vtable.debug_kind(self.context);
    }

    pub fn debugState(self: ErasedObservable) []const u8 {
        return self.vtable.debug_state(self.context);
    }

    pub fn debugValue(self: ErasedObservable, allocator: Allocator) ?[]const u8 {
        const format = self.vtable.debug_value orelse return null;
        return format(self.context, allocator);
    }

    pub fn debugDependencies(self: ErasedObservable, allocator: Allocator) ?[]ErasedObservable {
        const get = self.vtable.debug_dependencies orelse return null;
        return get(self.context, allocator);
    }

    pub fn debugObservers(self: ErasedObservable, allocator: Allocator) ?[]*const IObserver {
        const get = self.vtable.debug_observers orelse return null;
        return get(self.context, allocator);
    }

    pub fn destroy(self: ErasedObservable) void {
        self.vtable.destroy(self.context);
    }
};

/// Upstream `IObservable<T>`. A value type; copying the handle does not copy
/// the observable. The handle is valid as long as the concrete observable.
pub fn Observable(comptime T: type) type {
    return struct {
        erased: ErasedObservable,

        pub const ValueType = T;

        /// Returns the current value. The result is a shallow copy; owned
        /// memory inside `T` stays owned by the observable.
        pub fn get(self: @This()) T {
            var value: T = undefined;
            self.erased.vtable.get_into(self.erased.context, @ptrCast(&value));
            return value;
        }

        pub fn reportChanges(self: @This()) void {
            self.erased.reportChanges();
        }

        /// Reads through an `IReader`, a `DerivedReader`/`AutorunReader`
        /// wrapper, or `null` (untracked). The generic reader keeps the
        /// upstream call shape `observable.read(reader)`.
        pub fn read(self: @This(), reader: anytype) T {
            const ReaderType = @TypeOf(reader);
            const info = @typeInfo(ReaderType);
            if (info == .null) return self.get();
            if (info == .optional) {
                if (reader) |inner| return self.read(inner);
                return self.get();
            }
            if (info != .pointer) {
                @compileError("observable.read expects a reader pointer or null");
            }
            const Child = info.pointer.child;
            if (Child == IReader) {
                return reader.read(T, self);
            }
            if (@hasField(Child, "reader")) {
                return reader.reader.read(T, self);
            }
            @compileError("observable.read expects IReader, DerivedReader or AutorunReader");
        }

        pub fn addObserver(self: @This(), observer: *const IObserver) void {
            self.erased.addObserver(observer);
        }

        pub fn removeObserver(self: @This(), observer: *const IObserver) void {
            self.erased.removeObserver(observer);
        }

        pub fn debugName(self: @This()) []const u8 {
            return self.erased.debugName();
        }

        pub fn debugState(self: @This()) []const u8 {
            return self.erased.debugState();
        }

        pub fn sameAs(self: @This(), other: @This()) bool {
            return self.erased.sameAs(other.erased);
        }

        pub fn interface(self: @This()) ErasedObservable {
            return self.erased;
        }

        /// Destroys the concrete observable. The caller must own it and must
        /// have disposed all observers and dependent reactions first.
        pub fn destroy(self: @This()) void {
            self.erased.destroy();
        }
    };
}

/// Upstream `IObserver`. The concrete observer stores this handle in a stable
/// field; its address is the observer's identity.
pub const IObserver = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        begin_update: *const fn (context: *anyopaque, observable: ErasedObservable) void,
        end_update: *const fn (context: *anyopaque, observable: ErasedObservable) void,
        handle_possible_change: *const fn (context: *anyopaque, observable: ErasedObservable) void,
        handle_change: *const fn (context: *anyopaque, observable: ErasedObservable, change: ?*const anyopaque) void,
        as_erased_observable: ?*const fn (context: *anyopaque) ErasedObservable = null,
    };

    pub fn beginUpdate(self: IObserver, observable: ErasedObservable) void {
        self.vtable.begin_update(self.context, observable);
    }

    pub fn endUpdate(self: IObserver, observable: ErasedObservable) void {
        self.vtable.end_update(self.context, observable);
    }

    pub fn handlePossibleChange(self: IObserver, observable: ErasedObservable) void {
        self.vtable.handle_possible_change(self.context, observable);
    }

    pub fn handleChange(self: IObserver, observable: ErasedObservable, change: ?*const anyopaque) void {
        self.vtable.handle_change(self.context, observable, change);
    }

    pub fn sameAs(self: IObserver, other: *const IObserver) bool {
        return self.context == other.context;
    }

    pub fn erased(self: *const IObserver) ErasedObservable {
        if (self.vtable.as_erased_observable) |to_erased| {
            return to_erased(self.context);
        }
        return .{
            .context = self.context,
            .vtable = &ObserverObservableVTable.vtable,
        };
    }

    /// Debugger-only view of an observer as a graph node. Observer kinds that
    /// are not themselves observables do not expose a value; the graph prints
    /// their fallback metadata instead.
    const ObserverObservableVTable = struct {
        const vtable: ErasedObservable.VTable = .{
            .get_into = getInto,
            .report_changes = noopReport,
            .add_observer = noopAdd,
            .remove_observer = noopRemove,
            .debug_name = debugName,
            .debug_kind = debugKind,
            .debug_state = debugState,
            .destroy = noopDestroy,
        };

        fn getInto(_: *anyopaque, _: *anyopaque) void {}

        fn noopReport(_: *anyopaque) void {}

        fn noopAdd(_: *anyopaque, _: *const IObserver) void {}

        fn noopRemove(_: *anyopaque, _: *const IObserver) void {}

        fn debugName(_: *anyopaque) []const u8 {
            return "(observer)";
        }

        fn debugKind(_: *anyopaque) ObservableKind {
            return .unknown;
        }

        fn debugState(_: *anyopaque) []const u8 {
            return "upToDate";
        }

        fn noopDestroy(_: *anyopaque) void {}
    };
};

/// Upstream `IReader`. `read` copies the dependency's value into the caller's
/// stack and records the dependency on the concrete reader.
pub const IReader = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        read_observable: *const fn (
            context: *anyopaque,
            observable: ErasedObservable,
            out: *anyopaque,
        ) void,
    };

    pub fn read(self: *const IReader, comptime T: type, observable: Observable(T)) T {
        var value: T = undefined;
        self.vtable.read_observable(self.context, observable.erased, @ptrCast(&value));
        return value;
    }
};

/// Upstream `IReaderWithStore`.
pub const IReaderWithStore = struct {
    reader: IReader,
    context: *anyopaque,
    store_fn: *const fn (context: *anyopaque) *DisposableStore,
    delayed_store_fn: *const fn (context: *anyopaque) *DisposableStore,

    pub fn read(self: *const IReaderWithStore, comptime T: type, observable: Observable(T)) T {
        return self.reader.read(T, observable);
    }

    pub fn store(self: *const IReaderWithStore) *DisposableStore {
        return self.store_fn(self.context);
    }

    pub fn delayedStore(self: *const IReaderWithStore) *DisposableStore {
        return self.delayed_store_fn(self.context);
    }
};

pub const ITransaction = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        update_observers: *const fn (context: *anyopaque, observer: *const IObserver, observable: ErasedObservable) void,
    };

    pub fn updateObserver(self: ITransaction, observer: *const IObserver, observable: ErasedObservable) void {
        self.vtable.update_observers(self.context, observer, observable);
    }
};

/// Upstream `ISettable`.
pub fn ISettable(comptime T: type, comptime TChange: type) type {
    return struct {
        context: *anyopaque,
        set_fn: *const fn (context: *anyopaque, value: T, transaction: ?ITransaction, change: ?TChange) void,

        pub fn set(self: @This(), value: T, transaction: ?ITransaction, change: ?TChange) void {
            self.set_fn(self.context, value, transaction, change);
        }
    };
}

/// Upstream `handleBugIndicatingErrorRecovery` lives in deps.zig.
pub const handleBugIndicatingErrorRecovery = deps.handleBugIndicatingErrorRecovery;

test "ErasedObservable identity is the concrete context pointer" {
    var first: u8 = 0;
    var second: u8 = 0;
    const a: ErasedObservable = .{ .context = &first, .vtable = undefined };
    const b: ErasedObservable = .{ .context = &second, .vtable = undefined };
    try std.testing.expect(!a.sameAs(b));
    try std.testing.expect(a.sameAs(a));
}
