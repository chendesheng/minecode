// Cross-worker messaging primitives modelled after the Node.js
// `worker_threads` API: immutable zero-copy sharing (`Shared`, `SharedSlice`),
// mutable ownership transfer (`Transfer`, `OwnedBuffer`), and
// `MessageChannel` / `MessagePort` / `Worker` built on `std.Io.Queue`.
//
// `MessagePort.postMessage` is non-blocking like its JavaScript counterpart.
// The `std.Io.Queue` ring buffer is the zero-allocation fast path; messages
// that do not fit spill into a strict-FIFO overflow deque instead of blocking
// the sender, so two-way channels cannot deadlock. `postMessageBlocking` opts
// into the queue's bounded backpressure for streaming producers.
//
// This module is standalone: it only depends on `worker_io.zig` and the Zig
// standard library.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const WorkerIo = @import("worker_io.zig").WorkerIo;

pub const ChannelOptions = struct {
    capacity: usize = 64,
};

pub const PostError = error{ Closed, OutOfMemory };
pub const ReceiveTimeoutError = error{ Timeout, Closed, Canceled };

// --- Comptime cleanup detection -------------------------------------------

fn isContainer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => true,
        else => false,
    };
}

fn hasDeinitWithAllocator(comptime T: type) bool {
    comptime {
        if (!isContainer(T) or !@hasDecl(T, "deinit")) return false;
        const params = switch (@typeInfo(@TypeOf(T.deinit))) {
            .@"fn" => |info| info.param_types,
            else => return false,
        };
        if (params.len != 2) return false;
        if (params[0].? != *T) return false;
        return params[1].? == Allocator;
    }
}

fn hasDeinitSelf(comptime T: type) bool {
    comptime {
        if (!isContainer(T) or !@hasDecl(T, "deinit")) return false;
        const params = switch (@typeInfo(@TypeOf(T.deinit))) {
            .@"fn" => |info| info.param_types,
            else => return false,
        };
        if (params.len != 1) return false;
        return params[0].? == *T;
    }
}

fn hasReleaseSelf(comptime T: type) bool {
    comptime {
        if (!isContainer(T) or !@hasDecl(T, "release")) return false;
        const params = switch (@typeInfo(@TypeOf(T.release))) {
            .@"fn" => |info| info.param_types,
            else => return false,
        };
        if (params.len != 1) return false;
        return params[0].? == *T;
    }
}

fn hasSelfCleanup(comptime T: type) bool {
    return hasDeinitSelf(T) or hasReleaseSelf(T);
}

fn hasCleanup(comptime T: type) bool {
    return hasDeinitWithAllocator(T) or hasSelfCleanup(T);
}

/// Destroys one held value with the type's comptime-detected cleanup method.
/// Types without a `deinit`/`release` method are treated as plain data.
pub fn destroyValue(comptime T: type, allocator: Allocator, value: *T) void {
    if (comptime hasDeinitWithAllocator(T)) {
        T.deinit(value, allocator);
    } else if (comptime hasDeinitSelf(T)) {
        T.deinit(value);
    } else if (comptime hasReleaseSelf(T)) {
        T.release(value);
    }
}

fn DeinitCall(comptime T: type) type {
    return struct {
        fn withAllocator(value: *T, allocator: Allocator) void {
            T.deinit(value, allocator);
        }
        fn self(value: *T, _: Allocator) void {
            T.deinit(value);
        }
        fn release(value: *T, _: Allocator) void {
            T.release(value);
        }
    };
}

fn detectDeinit(comptime T: type) ?*const fn (*T, Allocator) void {
    if (comptime hasDeinitWithAllocator(T)) return &DeinitCall(T).withAllocator;
    if (comptime hasDeinitSelf(T)) return &DeinitCall(T).self;
    if (comptime hasReleaseSelf(T)) return &DeinitCall(T).release;
    return null;
}

// --- Shared immutable values ----------------------------------------------

/// Atomic refcounted immutable pointer. `retain()` is one atomic increment and
/// no allocation or copy; the value is read-only while shared.
pub fn Shared(comptime T: type) type {
    return struct {
        const Self = @This();

        const Inner = struct {
            allocator: Allocator,
            refs: std.atomic.Value(usize),
            value: T,
            deinit_fn: ?*const fn (*T, Allocator) void,
        };

        inner: ?*Inner = null,

        pub const empty: Self = .{};

        pub fn init(allocator: Allocator, value: T) Allocator.Error!Self {
            return initWithDeinit(allocator, value, detectDeinit(T));
        }

        pub fn initWithDeinit(
            allocator: Allocator,
            value: T,
            deinit_fn: ?*const fn (*T, Allocator) void,
        ) Allocator.Error!Self {
            const inner = try allocator.create(Inner);
            inner.* = .{
                .allocator = allocator,
                .refs = .init(1),
                .value = value,
                .deinit_fn = deinit_fn,
            };
            return .{ .inner = inner };
        }

        pub fn isValid(self: Self) bool {
            return self.inner != null;
        }

        /// Immutable access safe to share across any number of threads.
        pub fn get(self: Self) *const T {
            return &self.inner.?.value;
        }

        /// Adds a reference. Zero allocations, zero copies.
        pub fn retain(self: Self) Self {
            if (self.inner) |inner| _ = inner.refs.fetchAdd(1, .monotonic);
            return self;
        }

        pub const clone = retain;

        /// Drops one reference and runs the cleanup hook on the last release.
        pub fn release(self: *Self) void {
            const inner = self.inner orelse return;
            self.inner = null;
            if (inner.refs.fetchSub(1, .acq_rel) == 1) {
                if (inner.deinit_fn) |deinit_fn| deinit_fn(&inner.value, inner.allocator);
                inner.allocator.destroy(inner);
            }
        }

        pub const deinit = release;

        pub fn isUnique(self: *const Self) bool {
            const inner = self.inner orelse return false;
            return inner.refs.load(.acquire) == 1;
        }

        pub fn refCount(self: *const Self) usize {
            const inner = self.inner orelse return 0;
            return inner.refs.load(.acquire);
        }

        /// Mutable access only while uniquely owned. The caller must ensure no
        /// other thread can `retain`/`release` concurrently.
        pub fn tryMut(self: *Self) ?*T {
            if (!self.isUnique()) return null;
            return &self.inner.?.value;
        }

        /// Takes the value out without running the cleanup hook when uniquely
        /// owned.
        pub fn tryIntoOwned(self: *Self) ?T {
            if (!self.isUnique()) return null;
            const inner = self.inner.?;
            const value = inner.value;
            self.inner = null;
            inner.allocator.destroy(inner);
            return value;
        }
    };
}

// --- Shared immutable slices ----------------------------------------------

/// Single-allocation contiguous immutable slice. The refcount header sits
/// immediately before the aligned payload, so a slice costs exactly one
/// allocation and sharing it costs one atomic increment.
pub fn SharedSlice(comptime T: type) type {
    return struct {
        const Self = @This();

        const Header = struct {
            allocator: Allocator,
            refs: std.atomic.Value(usize),
            len: usize,
            total_bytes: usize,
            alignment: std.mem.Alignment,
        };

        fn payloadOffset() usize {
            return std.mem.alignForward(usize, @sizeOf(Header), @alignOf(T));
        }

        fn allocationAlignment() std.mem.Alignment {
            return .fromByteUnits(@max(@alignOf(Header), @alignOf(T)));
        }

        header: ?*Header = null,

        pub const empty: Self = .{};

        pub const Builder = struct {
            value: Self,
            writable_items: []T,
            frozen: bool = false,

            pub fn writable(self: *Builder) []T {
                return self.writable_items;
            }

            pub fn freeze(self: *Builder) Self {
                std.debug.assert(!self.frozen);
                self.frozen = true;
                return self.value;
            }

            pub fn deinit(self: *Builder) void {
                if (self.frozen) return;
                self.frozen = true;
                var value = self.value;
                value.release();
            }
        };

        /// Allocates an uninitialized immutable slice builder. `len == 0`
        /// returns the zero-allocation sentinel.
        pub fn alloc(allocator: Allocator, item_count: usize) Allocator.Error!Builder {
            if (item_count == 0) return .{ .value = .empty, .writable_items = &.{} };

            const offset = payloadOffset();
            const payload_bytes = std.math.mul(usize, item_count, @sizeOf(T)) catch return error.OutOfMemory;
            const total = std.math.add(usize, offset, payload_bytes) catch return error.OutOfMemory;
            const alignment = allocationAlignment();
            const raw = allocator.rawAlloc(total, alignment, @returnAddress()) orelse return error.OutOfMemory;
            const header: *Header = @ptrCast(@alignCast(raw));
            header.* = .{
                .allocator = allocator,
                .refs = .init(1),
                .len = item_count,
                .total_bytes = total,
                .alignment = alignment,
            };
            const base: [*]u8 = @ptrCast(header);
            const payload: [*]T = @ptrCast(@alignCast(base + offset));
            return .{
                .value = .{ .header = header },
                .writable_items = payload[0..item_count],
            };
        }

        pub fn dupe(allocator: Allocator, source: []const T) Allocator.Error!Self {
            if (source.len == 0) return .empty;
            var builder = try alloc(allocator, source.len);
            @memcpy(builder.writable(), source);
            return builder.freeze();
        }

        pub fn slice(self: Self) []const T {
            const header = self.header orelse return &.{};
            const base: [*]const u8 = @ptrCast(header);
            const payload: [*]const T = @ptrCast(@alignCast(base + payloadOffset()));
            return payload[0..header.len];
        }

        pub fn len(self: Self) usize {
            return if (self.header) |header| header.len else 0;
        }

        pub fn isValid(self: Self) bool {
            return self.header != null;
        }

        pub fn retain(self: Self) Self {
            if (self.header) |header| _ = header.refs.fetchAdd(1, .monotonic);
            return self;
        }

        pub const clone = retain;

        pub fn release(self: *Self) void {
            const header = self.header orelse return;
            self.header = null;
            if (header.refs.fetchSub(1, .acq_rel) == 1) {
                const allocator = header.allocator;
                const total = header.total_bytes;
                const alignment = header.alignment;
                const base: [*]u8 = @ptrCast(header);
                allocator.rawFree(base[0..total], alignment, @returnAddress());
            }
        }

        pub const deinit = release;

        pub fn isUnique(self: *const Self) bool {
            const header = self.header orelse return false;
            return header.refs.load(.acquire) == 1;
        }

        pub fn refCount(self: *const Self) usize {
            const header = self.header orelse return 0;
            return header.refs.load(.acquire);
        }

        /// Mutable access only while uniquely owned.
        pub fn tryMut(self: *Self) ?[]T {
            if (!self.isUnique()) return null;
            const header = self.header.?;
            const base: [*]u8 = @ptrCast(header);
            const payload: [*]T = @ptrCast(@alignCast(base + payloadOffset()));
            return payload[0..header.len];
        }
    };
}

pub const SharedBytes = SharedSlice(u8);

// --- Mutable ownership transfer -------------------------------------------

/// Inline move wrapper mirroring a JavaScript transferable: `.move()`/`.take()`
/// detach the sender so `defer deinit` never double-frees after a transfer.
pub fn Transfer(comptime T: type) type {
    return struct {
        const Self = @This();

        value: ?T = null,

        pub const empty: Self = .{};

        pub fn init(value: T) Self {
            return .{ .value = value };
        }

        pub fn isDetached(self: *const Self) bool {
            return self.value == null;
        }

        /// Detaches `self` and returns a new wrapper owning the value.
        pub fn move(self: *Self) Self {
            const value = self.value orelse return .empty;
            self.value = null;
            return .{ .value = value };
        }

        /// Detaches `self` and returns the mutable value.
        pub fn take(self: *Self) T {
            const value = self.value.?;
            self.value = null;
            return value;
        }

        pub fn getMut(self: *Self) ?*T {
            return if (self.value) |*value| value else null;
        }

        pub fn get(self: *const Self) ?*const T {
            return if (self.value) |*value| value else null;
        }

        /// Destroys the still-held value; no-op once detached.
        pub fn deinit(self: *Self, allocator: Allocator) void {
            if (self.value) |*value| {
                destroyValue(T, allocator, value);
                self.value = null;
            }
        }

        /// Destroys the still-held value using `T`'s allocator-free cleanup
        /// (`deinit(*T)` or `release(*T)`); no-op once detached.
        pub fn deinitSelf(self: *Self) void {
            if (self.value) |*value| {
                if (comptime hasDeinitSelf(T)) {
                    T.deinit(value);
                } else if (comptime hasReleaseSelf(T)) {
                    T.release(value);
                }
                self.value = null;
            }
        }
    };
}

// --- Owned mutable buffers ------------------------------------------------

/// Self-describing mutable buffer that can be transferred between threads and
/// grown/freed by its new owner.
pub fn OwnedBuffer(comptime T: type) type {
    return struct {
        const Self = @This();
        const List = std.ArrayListUnmanaged(T);

        allocator: Allocator,
        list: List = .empty,

        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn fromOwnedSlice(allocator: Allocator, slice: []T) Self {
            return .{ .allocator = allocator, .list = List.fromOwnedSlice(slice) };
        }

        pub fn fromArrayList(allocator: Allocator, list: List) Self {
            return .{ .allocator = allocator, .list = list };
        }

        pub fn dupe(allocator: Allocator, source: []const T) Allocator.Error!Self {
            const copy = try allocator.dupe(T, source);
            return .{ .allocator = allocator, .list = List.fromOwnedSlice(copy) };
        }

        pub fn items(self: *const Self) []T {
            return self.list.items;
        }

        pub fn writable(self: *Self) []T {
            return self.list.items;
        }

        pub fn toOwnedSlice(self: *Self) Allocator.Error![]T {
            return self.list.toOwnedSlice(self.allocator);
        }

        pub fn deinit(self: *Self) void {
            self.list.deinit(self.allocator);
            self.* = undefined;
        }
    };
}

pub const OwnedBytes = OwnedBuffer(u8);

// --- One-way channel ------------------------------------------------------

fn VoidChannel(comptime capacity: usize) type {
    _ = capacity;
    return struct {
        const Self = @This();

        allocator: Allocator = undefined,
        state_mutex: Io.Mutex = .init,
        readable_cond: Io.Condition = .init,
        closed: std.atomic.Value(bool) = .init(false),
        wake: ?WorkerIo.Wake = null,
        initialized: bool = false,

        pub fn initInPlace(self: *Self, allocator: Allocator) void {
            self.* = .{ .allocator = allocator };
            self.initialized = true;
        }

        pub fn post(self: *Self, io: Io, _: void) PostError!void {
            _ = self;
            _ = io;
            return error.Closed;
        }

        pub fn postBlocking(self: *Self, io: Io, _: void) (Io.QueueClosedError || Io.Cancelable)!void {
            _ = self;
            _ = io;
            return error.Closed;
        }

        pub fn receive(self: *Self, io: Io) (Io.QueueClosedError || Io.Cancelable)!void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            defer self.state_mutex.unlock(backing);
            while (!self.closed.load(.acquire)) {
                self.readable_cond.wait(io, &self.state_mutex) catch |err| return err;
            }
            return error.Closed;
        }

        pub fn tryReceive(self: *Self, io: Io) Io.QueueClosedError!?void {
            _ = io;
            if (self.closed.load(.acquire)) return error.Closed;
            return null;
        }

        pub fn receiveBatch(self: *Self, io: Io, _: []void) Io.QueueClosedError!usize {
            _ = self.receive(io) catch |err| return err;
            return 0;
        }

        pub fn receiveTimeout(self: *Self, io: Io, timeout: Io.Duration) ReceiveTimeoutError!void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            defer self.state_mutex.unlock(backing);
            if (self.closed.load(.acquire)) return error.Closed;
            if (timeout.nanoseconds <= 0) return error.Timeout;
            self.readable_cond.waitTimeout(io, &self.state_mutex, .{
                .duration = .{ .raw = timeout, .clock = .awake },
            }) catch |err| switch (err) {
                error.Timeout => return error.Timeout,
                error.Canceled => return error.Canceled,
            };
            if (self.closed.load(.acquire)) return error.Closed;
            return error.Timeout;
        }

        pub fn setWake(self: *Self, io: Io, wake: ?WorkerIo.Wake) void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            self.wake = wake;
            const notify_now = self.closed.load(.acquire);
            self.state_mutex.unlock(backing);
            if (notify_now) if (wake) |w| w.notify(w.context);
        }

        pub fn pendingCount(self: *const Self) usize {
            _ = self;
            return 0;
        }

        pub fn hasPending(self: *const Self) bool {
            _ = self;
            return false;
        }

        pub fn isClosed(self: *const Self) bool {
            return self.closed.load(.acquire);
        }

        pub fn close(self: *Self, io: Io) void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            self.closed.store(true, .release);
            self.readable_cond.broadcast(backing);
            const wake = self.wake;
            self.state_mutex.unlock(backing);
            if (wake) |w| w.notify(w.context);
        }

        pub fn deinit(self: *Self, io: Io) void {
            self.close(io);
            self.initialized = false;
        }

        pub fn destroyMessage(self: *Self, _: *void) void {
            _ = self;
        }
    };
}

fn OneWayChannel(comptime T: type, comptime capacity: usize) type {
    comptime std.debug.assert(capacity >= 1);
    return struct {
        const Self = @This();

        const Pop = union(enum) {
            item: T,
            empty,
            closed,
        };

        allocator: Allocator = undefined,
        buffer: [capacity]T = undefined,
        queue: Io.Queue(T) = undefined,
        state_mutex: Io.Mutex = .init,
        overflow: std.ArrayListUnmanaged(T) = .empty,
        overflow_head: usize = 0,
        has_overflow: std.atomic.Value(bool) = .init(false),
        overflow_drained: Io.Condition = .init,
        readable_cond: Io.Condition = .init,
        closing: bool = false,
        closed: std.atomic.Value(bool) = .init(false),
        pending_count: std.atomic.Value(usize) = .init(0),
        wake: ?WorkerIo.Wake = null,
        initialized: bool = false,

        pub fn initInPlace(self: *Self, allocator: Allocator) void {
            self.* = .{
                .allocator = allocator,
                .queue = Io.Queue(T).init(&self.buffer),
            };
            self.initialized = true;
        }

        fn overflowEmptyLocked(self: *const Self) bool {
            return self.overflow_head >= self.overflow.items.len;
        }

        fn compactOverflowLocked(self: *Self) void {
            if (self.overflow_head == 0) return;
            if (self.overflow_head >= self.overflow.items.len) {
                self.overflow.clearRetainingCapacity();
                self.overflow_head = 0;
                self.has_overflow.store(false, .release);
                return;
            }
            if (self.overflow_head * 2 >= self.overflow.items.len) {
                const remaining = self.overflow.items.len - self.overflow_head;
                std.mem.copyForwards(T, self.overflow.items[0..remaining], self.overflow.items[self.overflow_head..]);
                self.overflow.items.len = remaining;
                self.overflow_head = 0;
            }
        }

        fn notifyLocked(self: *Self, io: Io) void {
            self.readable_cond.broadcast(io);
            if (self.wake) |wake| wake.notify(wake.context);
        }

        /// Moves as many pending overflow items as fit into the ring buffer.
        fn refillLocked(self: *Self, backing: Io) void {
            if (self.closing) return;
            while (!self.overflowEmptyLocked()) {
                const added = self.queue.putUncancelable(backing, self.overflow.items[self.overflow_head..], 0) catch return;
                if (added == 0) return;
                self.overflow_head += added;
                self.compactOverflowLocked();
                if (self.overflowEmptyLocked()) {
                    self.has_overflow.store(false, .release);
                    self.overflow_drained.broadcast(backing);
                    return;
                }
            }
        }

        fn destroyPoppedLocked(self: *Self, value: *T) void {
            destroyValue(T, self.allocator, value);
        }

        /// Pops the next ring item, or the next overflow item once the ring is
        /// drained and the queue is closed (close never reorders buffered
        /// messages).
        fn tryPopLocked(self: *Self, backing: Io) Pop {
            var buffer: [1]T = undefined;
            const result = self.queue.getUncancelable(backing, &buffer, 0);
            if (result) |count| {
                if (count == 1) {
                    _ = self.pending_count.fetchSub(1, .acq_rel);
                    return .{ .item = buffer[0] };
                }
            } else |_| {
                if (!self.overflowEmptyLocked()) {
                    const item = self.overflow.items[self.overflow_head];
                    self.overflow_head += 1;
                    self.compactOverflowLocked();
                    _ = self.pending_count.fetchSub(1, .acq_rel);
                    return .{ .item = item };
                }
                return .closed;
            }
            if (!self.overflowEmptyLocked()) {
                // The ring is empty but an earlier post could not be moved
                // because the queue was closed in between.
                const item = self.overflow.items[self.overflow_head];
                self.overflow_head += 1;
                self.compactOverflowLocked();
                _ = self.pending_count.fetchSub(1, .acq_rel);
                return .{ .item = item };
            }
            return .empty;
        }

        pub fn post(self: *Self, io: Io, message: T) PostError!void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            defer self.state_mutex.unlock(backing);
            if (self.closing) return error.Closed;

            if (!self.has_overflow.load(.acquire)) {
                _ = self.pending_count.fetchAdd(1, .acq_rel);
                if (self.queue.putUncancelable(backing, &.{message}, 0)) |count| {
                    if (count == 1) {
                        self.notifyLocked(backing);
                        return;
                    }
                    _ = self.pending_count.fetchSub(1, .acq_rel);
                } else |_| {
                    _ = self.pending_count.fetchSub(1, .acq_rel);
                    return error.Closed;
                }
            }

            self.overflow.append(self.allocator, message) catch return error.OutOfMemory;
            _ = self.pending_count.fetchAdd(1, .acq_rel);
            self.has_overflow.store(true, .release);
            self.notifyLocked(backing);
        }

        /// Blocks until the queue has room (bounded backpressure). Wakes with
        /// `error.Closed` on close or `error.Canceled` on fiber cancellation.
        pub fn postBlocking(self: *Self, io: Io, message: T) (Io.QueueClosedError || Io.Cancelable)!void {
            const backing = WorkerIo.backingIo(io);
            var locked = false;
            while (true) {
                if (!locked) {
                    self.state_mutex.lockUncancelable(backing);
                    locked = true;
                }
                if (self.closing) {
                    self.state_mutex.unlock(backing);
                    return error.Closed;
                }

                if (!self.has_overflow.load(.acquire)) {
                    // Fast path: reserve the accounting slot before making the
                    // message visible so a concurrent consumer cannot
                    // decrement below zero.
                    _ = self.pending_count.fetchAdd(1, .acq_rel);
                    if (self.queue.putUncancelable(backing, &.{message}, 0)) |count| {
                        if (count == 1) {
                            self.notifyLocked(backing);
                            self.state_mutex.unlock(backing);
                            return;
                        }
                        // Keep the accounting reservation: the blocking queue
                        // insert below will make the message visible.
                    } else |_| {
                        _ = self.pending_count.fetchSub(1, .acq_rel);
                        self.state_mutex.unlock(backing);
                        return error.Closed;
                    }

                    // The ring is full. Release the state lock before waiting
                    // on the queue so close()/the consumer can make progress.
                    self.state_mutex.unlock(backing);
                    locked = false;
                    self.queue.putOne(io, message) catch |err| {
                        _ = self.pending_count.fetchSub(1, .acq_rel);
                        return err;
                    };
                    self.state_mutex.lockUncancelable(backing);
                    self.notifyLocked(backing);
                    self.state_mutex.unlock(backing);
                    return;
                }

                // Older overflowed messages must drain before this producer is
                // allowed to enter the queue, preserving FIFO order.
                self.overflow_drained.wait(io, &self.state_mutex) catch |err| switch (err) {
                    error.Canceled => {
                        self.state_mutex.unlock(backing);
                        return error.Canceled;
                    },
                };
            }
        }

        pub fn receive(self: *Self, io: Io) (Io.QueueClosedError || Io.Cancelable)!T {
            const backing = WorkerIo.backingIo(io);
            while (true) {
                self.state_mutex.lockUncancelable(backing);
                self.refillLocked(backing);
                switch (self.tryPopLocked(backing)) {
                    .item => |item| {
                        self.state_mutex.unlock(backing);
                        return item;
                    },
                    .closed => {
                        self.state_mutex.unlock(backing);
                        return error.Closed;
                    },
                    .empty => {},
                }
                self.state_mutex.unlock(backing);

                const item = self.queue.getOne(io) catch |err| return err;
                self.state_mutex.lockUncancelable(backing);
                _ = self.pending_count.fetchSub(1, .acq_rel);
                self.refillLocked(backing);
                self.state_mutex.unlock(backing);
                return item;
            }
        }

        pub fn tryReceive(self: *Self, io: Io) Io.QueueClosedError!?T {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            defer self.state_mutex.unlock(backing);
            self.refillLocked(backing);
            return switch (self.tryPopLocked(backing)) {
                .item => |item| item,
                .closed => error.Closed,
                .empty => null,
            };
        }

        pub fn receiveBatch(self: *Self, io: Io, buffer: []T) (Io.QueueClosedError || Io.Cancelable)!usize {
            if (buffer.len == 0) return 0;
            buffer[0] = try self.receive(io);
            var count: usize = 1;
            while (count < buffer.len) {
                const maybe_next = self.tryReceive(io) catch |err| switch (err) {
                    error.Closed => break,
                };
                const next = maybe_next orelse break;
                buffer[count] = next;
                count += 1;
            }
            return count;
        }

        pub fn receiveTimeout(self: *Self, io: Io, timeout: Io.Duration) ReceiveTimeoutError!T {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            while (true) {
                self.refillLocked(backing);
                switch (self.tryPopLocked(backing)) {
                    .item => |item| {
                        self.state_mutex.unlock(backing);
                        return item;
                    },
                    .closed => {
                        self.state_mutex.unlock(backing);
                        return error.Closed;
                    },
                    .empty => {},
                }
                if (timeout.nanoseconds <= 0) {
                    self.state_mutex.unlock(backing);
                    return error.Timeout;
                }
                self.readable_cond.waitTimeout(io, &self.state_mutex, .{
                    .duration = .{ .raw = timeout, .clock = .awake },
                }) catch |err| switch (err) {
                    error.Canceled => {
                        self.state_mutex.unlock(backing);
                        return error.Canceled;
                    },
                    error.Timeout => {
                        // Re-check once under the lock so a message that raced
                        // the deadline is still delivered.
                        self.refillLocked(backing);
                        switch (self.tryPopLocked(backing)) {
                            .item => |item| {
                                self.state_mutex.unlock(backing);
                                return item;
                            },
                            .closed => {
                                self.state_mutex.unlock(backing);
                                return error.Closed;
                            },
                            .empty => {
                                self.state_mutex.unlock(backing);
                                return error.Timeout;
                            },
                        }
                    },
                };
            }
        }

        pub fn setWake(self: *Self, io: Io, wake: ?WorkerIo.Wake) void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            self.wake = wake;
            const notify_now = self.closed.load(.acquire) or self.pending_count.load(.acquire) > 0;
            self.state_mutex.unlock(backing);
            if (notify_now) if (wake) |value| value.notify(value.context);
        }

        pub fn pendingCount(self: *const Self) usize {
            return self.pending_count.load(.acquire);
        }

        pub fn hasPending(self: *const Self) bool {
            return self.pending_count.load(.acquire) > 0;
        }

        pub fn isClosed(self: *const Self) bool {
            return self.closed.load(.acquire);
        }

        /// Closes the writing side. Buffered messages remain readable before
        /// `error.Closed` is observed.
        pub fn close(self: *Self, io: Io) void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            if (!self.closing) {
                self.closing = true;
                self.closed.store(true, .release);
                self.queue.close(backing);
                self.overflow_drained.broadcast(backing);
                self.notifyLocked(backing);
            }
            self.state_mutex.unlock(backing);
        }

        /// Drains and destroys all unread messages, then frees the overflow
        /// storage. The caller must ensure no concurrent senders/receivers.
        pub fn deinit(self: *Self, io: Io) void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            if (!self.closing) {
                self.closing = true;
                self.closed.store(true, .release);
                self.queue.close(backing);
                self.overflow_drained.broadcast(backing);
            }
            self.state_mutex.unlock(backing);

            var buffer: [1]T = undefined;
            while (true) {
                const count = self.queue.getUncancelable(backing, &buffer, 0) catch break;
                if (count == 0) break;
                self.destroyPoppedLocked(&buffer[0]);
            }
            for (self.overflow.items[self.overflow_head..]) |*item| {
                self.destroyPoppedLocked(item);
            }
            self.overflow.deinit(self.allocator);
            self.overflow = .empty;
            self.overflow_head = 0;
            self.has_overflow.store(false, .release);
            self.pending_count.store(0, .release);
            self.initialized = false;
        }

        pub fn destroyMessage(self: *Self, message: *T) void {
            self.destroyPoppedLocked(message);
        }
    };
}

fn ChannelFor(comptime T: type, comptime capacity: usize) type {
    if (T == void) return VoidChannel(capacity);
    return OneWayChannel(T, capacity);
}

// --- Ports and channels ---------------------------------------------------

pub fn MessagePort(comptime Send: type, comptime Recv: type, comptime options: ChannelOptions) type {
    return struct {
        const Self = @This();
        const SendChannel = ChannelFor(Send, options.capacity);
        const RecvChannel = ChannelFor(Recv, options.capacity);

        send: *SendChannel,
        recv: *RecvChannel,

        pub fn postMessage(self: *Self, io: Io, message: Send) PostError!void {
            try self.send.post(io, message);
        }

        /// Non-blocking fire-and-forget send. On failure the message is
        /// destroyed automatically instead of leaking.
        pub fn postMessageOrDrop(self: *Self, io: Io, message: Send) bool {
            self.send.post(io, message) catch {
                var owned = message;
                self.send.destroyMessage(&owned);
                return false;
            };
            return true;
        }

        pub fn postMessageBlocking(self: *Self, io: Io, message: Send) (Io.QueueClosedError || Io.Cancelable)!void {
            try self.send.postBlocking(io, message);
        }

        pub fn receive(self: *Self, io: Io) (Io.QueueClosedError || Io.Cancelable)!Recv {
            return self.recv.receive(io);
        }

        pub fn tryReceive(self: *Self, io: Io) Io.QueueClosedError!?Recv {
            return self.recv.tryReceive(io);
        }

        pub fn receiveBatch(self: *Self, io: Io, buffer: []Recv) (Io.QueueClosedError || Io.Cancelable)!usize {
            return self.recv.receiveBatch(io, buffer);
        }

        pub fn receiveTimeout(self: *Self, io: Io, timeout: Io.Duration) ReceiveTimeoutError!Recv {
            return self.recv.receiveTimeout(io, timeout);
        }

        pub fn setWake(self: *Self, io: Io, wake: ?WorkerIo.Wake) void {
            self.recv.setWake(io, wake);
        }

        pub fn pendingCount(self: *Self) usize {
            return self.recv.pendingCount();
        }

        pub fn hasPending(self: *Self) bool {
            return self.recv.hasPending();
        }

        pub fn outgoingPendingCount(self: *Self) usize {
            return self.send.pendingCount();
        }

        pub fn isClosed(self: *Self) bool {
            return self.recv.isClosed();
        }

        pub fn isOutgoingClosed(self: *Self) bool {
            return self.send.isClosed();
        }

        pub fn close(self: *Self, io: Io) void {
            self.send.close(io);
        }

        pub fn closeIncoming(self: *Self, io: Io) void {
            self.recv.close(io);
        }

        pub fn closeBoth(self: *Self, io: Io) void {
            self.send.close(io);
            self.recv.close(io);
        }
    };
}

pub fn MessageChannel(comptime Port1ToPort2: type, comptime Port2ToPort1: type, comptime options: ChannelOptions) type {
    comptime std.debug.assert(options.capacity >= 1);
    return struct {
        const Self = @This();

        pub const Port1 = MessagePort(Port1ToPort2, Port2ToPort1, options);
        pub const Port2 = MessagePort(Port2ToPort1, Port1ToPort2, options);

        channel12: ChannelFor(Port1ToPort2, options.capacity) = undefined,
        channel21: ChannelFor(Port2ToPort1, options.capacity) = undefined,
        allocator: Allocator = undefined,
        initialized: bool = false,

        /// Initializes at a stable address: the queues reference the inline
        /// ring buffers inside both channels.
        pub fn initInPlace(self: *Self, allocator: Allocator) void {
            self.allocator = allocator;
            self.channel12.initInPlace(allocator);
            self.channel21.initInPlace(allocator);
            self.initialized = true;
        }

        pub fn create(allocator: Allocator) Allocator.Error!*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            self.* = .{};
            self.initInPlace(allocator);
            return self;
        }

        pub fn port1(self: *Self) Port1 {
            return .{ .send = &self.channel12, .recv = &self.channel21 };
        }

        pub fn port2(self: *Self) Port2 {
            return .{ .send = &self.channel21, .recv = &self.channel12 };
        }

        pub fn close(self: *Self, io: Io) void {
            self.channel12.close(io);
            self.channel21.close(io);
        }

        pub fn deinit(self: *Self, io: Io) void {
            self.channel12.deinit(io);
            self.channel21.deinit(io);
            self.initialized = false;
        }

        pub fn destroy(self: *Self, io: Io) void {
            const allocator = self.allocator;
            self.deinit(io);
            allocator.destroy(self);
        }
    };
}

pub fn SymmetricMessageChannel(comptime T: type, comptime options: ChannelOptions) type {
    return MessageChannel(T, T, options);
}

// --- Worker ---------------------------------------------------------------

/// A `MessageChannel` plus a dedicated `WorkerIo.Thread`. The worker hooks
/// match `WorkerIo.Thread`'s contract, with an added `parent_port` parameter
/// in `setup`:
///
/// ```
/// pub const State = struct { ... };
/// pub fn setup(state: *State, context: Context, io: Io, parent_port: ParentPort) !void;
/// pub fn run(state: *State) void;
/// pub fn teardown(state: *State) void; // optional
/// ```
pub fn Worker(comptime MainToWorker: type, comptime WorkerToMain: type, comptime options: ChannelOptions) type {
    return struct {
        const Self = @This();

        pub const Channel = MessageChannel(MainToWorker, WorkerToMain, options);
        pub const MainPort = Channel.Port1;
        pub const ParentPort = Channel.Port2;

        channel: *Channel,
        allocator: Allocator,
        thread: WorkerIo.Thread = .{},

        fn Runner(comptime Hooks: type) type {
            return struct {
                const RunnerSelf = @This();
                const SetupInfo = @typeInfo(@TypeOf(Hooks.setup)).@"fn";
                const Context = SetupInfo.param_types[1].?;
                const SetupReturn = SetupInfo.return_type.?;

                pub const State = struct {
                    user: Hooks.State = undefined,
                    io: Io = undefined,
                    parent_port: ParentPort = undefined,
                };

                context: Context,
                channel: *Channel,

                pub fn setup(state: *State, runner: RunnerSelf, io: Io) SetupReturn {
                    state.io = io;
                    state.parent_port = runner.channel.port2();
                    if (comptime switch (@typeInfo(SetupReturn)) {
                        .error_union => true,
                        else => false,
                    }) {
                        return Hooks.setup(&state.user, runner.context, io, state.parent_port);
                    } else {
                        Hooks.setup(&state.user, runner.context, io, state.parent_port);
                    }
                }

                pub fn run(state: *State) void {
                    Hooks.run(&state.user);
                }

                pub fn teardown(state: *State) void {
                    if (@hasDecl(Hooks, "teardown")) Hooks.teardown(&state.user);
                    // Closing the worker->main direction lets the main side
                    // observe EOF once every buffered result is consumed.
                    state.parent_port.close(state.io);
                }
            };
        }

        pub fn start(comptime Hooks: type, allocator: Allocator, backing_io: Io, context: anytype) !*Self {
            const self = try allocator.create(Self);
            errdefer allocator.destroy(self);
            const channel = try Channel.create(allocator);
            errdefer channel.destroy(backing_io);
            self.* = .{
                .channel = channel,
                .allocator = allocator,
            };
            const HooksRunner = Runner(Hooks);
            self.thread = WorkerIo.Thread.start(HooksRunner, allocator, backing_io, HooksRunner{
                .context = context,
                .channel = channel,
            }) catch |err| return err;
            return self;
        }

        pub fn port(self: *Self) MainPort {
            return self.channel.port1();
        }

        pub fn postMessage(self: *Self, io: Io, message: MainToWorker) PostError!void {
            var main_port = self.port();
            try main_port.postMessage(io, message);
        }

        pub fn postMessageOrDrop(self: *Self, io: Io, message: MainToWorker) bool {
            var main_port = self.port();
            return main_port.postMessageOrDrop(io, message);
        }

        pub fn receive(self: *Self, io: Io) (Io.QueueClosedError || Io.Cancelable)!WorkerToMain {
            var main_port = self.port();
            return main_port.receive(io);
        }

        pub fn tryReceive(self: *Self, io: Io) Io.QueueClosedError!?WorkerToMain {
            var main_port = self.port();
            return main_port.tryReceive(io);
        }

        pub fn receiveBatch(self: *Self, io: Io, buffer: []WorkerToMain) (Io.QueueClosedError || Io.Cancelable)!usize {
            var main_port = self.port();
            return main_port.receiveBatch(io, buffer);
        }

        pub fn receiveTimeout(self: *Self, io: Io, timeout: Io.Duration) ReceiveTimeoutError!WorkerToMain {
            var main_port = self.port();
            return main_port.receiveTimeout(io, timeout);
        }

        pub fn setWake(self: *Self, io: Io, wake: ?WorkerIo.Wake) void {
            var main_port = self.port();
            main_port.setWake(io, wake);
        }

        pub fn pendingCount(self: *Self) usize {
            var main_port = self.port();
            return main_port.pendingCount();
        }

        pub fn hasPending(self: *Self) bool {
            var main_port = self.port();
            return main_port.hasPending();
        }

        pub fn outgoingPendingCount(self: *Self) usize {
            var main_port = self.port();
            return main_port.outgoingPendingCount();
        }

        pub fn isClosed(self: *Self) bool {
            var main_port = self.port();
            return main_port.isClosed();
        }

        pub fn threadId(self: *Self) u64 {
            return self.thread.threadId();
        }

        pub fn isRunning(self: *Self) bool {
            return self.thread.isRunning();
        }

        /// Closes the main->worker direction; buffered commands still run.
        pub fn close(self: *Self, io: Io) void {
            var main_port = self.port();
            main_port.close(io);
        }

        /// Detaches the wake callback, closes the main->worker port, joins the
        /// worker, drains/destroys any unread messages and frees the channel.
        pub fn terminate(self: *Self, io: Io) void {
            const allocator = self.allocator;
            self.setWake(io, null);
            self.close(io);
            self.thread.join();
            self.channel.destroy(io);
            allocator.destroy(self);
        }
    };
}

test "message_channel cleanup detection binds to type methods" {
    const WithAllocator = struct {
        freed: bool = false,
        pub fn deinit(self: *@This(), allocator: Allocator) void {
            _ = allocator;
            self.freed = true;
        }
    };
    var value: WithAllocator = .{};
    destroyValue(WithAllocator, std.testing.allocator, &value);
    try std.testing.expect(value.freed);

    const WithSelf = struct {
        freed: bool = false,
        pub fn deinit(self: *@This()) void {
            self.freed = true;
        }
    };
    var self_value: WithSelf = .{};
    destroyValue(WithSelf, std.testing.allocator, &self_value);
    try std.testing.expect(self_value.freed);
}
