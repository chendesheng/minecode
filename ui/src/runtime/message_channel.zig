// Cross-worker messaging primitives modelled after the Node.js
// `worker_threads` API: immutable zero-copy sharing (`Shared`, `SharedSlice`),
// mutable ownership transfer (`Transfer`, `OwnedBuffer`), and
// `MessageChannel` / `MessagePort` / `Worker`.
//
// `MessagePort.postMessage` is non-blocking like its JavaScript counterpart.
// An inline single-lock ring buffer is the zero-allocation fast path; messages
// that do not fit spill into a strict-FIFO overflow deque instead of blocking
// the sender, so two-way channels cannot deadlock. `postMessageBlocking` opts
// into bounded backpressure for streaming producers. `WorkerIo` fibers park
// directly on the channel and wake onto their owner thread without spawning a
// backing pool task.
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

        const FiberWait = struct {
            channel: *Self,
            backing: Io,
            waiter: WorkerIo.FiberWaiter,
            list: *std.DoublyLinkedList,
            node: std.DoublyLinkedList.Node = .{},
            timer: WorkerIo.Timer = .{},
            linked: bool = true,
            canceled: bool = false,
            timed_out: bool = false,

            fn cancel(ctx: *anyopaque) void {
                const w: *@This() = @ptrCast(@alignCast(ctx));
                _ = w.timer.cancel();
                w.channel.state_mutex.lockUncancelable(w.backing);
                var to_wake: ?WorkerIo.FiberWaiter = null;
                if (w.linked) {
                    w.list.remove(&w.node);
                    w.linked = false;
                    w.canceled = true;
                    to_wake = w.waiter;
                }
                w.channel.state_mutex.unlock(w.backing);
                if (to_wake) |waiter| waiter.wake();
            }

            fn onTimeout(ctx: *anyopaque) void {
                const w: *@This() = @ptrCast(@alignCast(ctx));
                w.channel.state_mutex.lockUncancelable(w.backing);
                var to_wake: ?WorkerIo.FiberWaiter = null;
                if (w.linked) {
                    w.list.remove(&w.node);
                    w.linked = false;
                    w.timed_out = true;
                    to_wake = w.waiter;
                }
                w.channel.state_mutex.unlock(w.backing);
                if (to_wake) |waiter| waiter.wake();
            }
        };

        allocator: Allocator = undefined,
        buffer: [capacity]T = undefined,
        ring_head: usize = 0,
        ring_len: usize = 0,
        state_mutex: Io.Mutex = .init,
        overflow: std.ArrayListUnmanaged(T) = .empty,
        overflow_head: usize = 0,
        readable_cond: Io.Condition = .init,
        writable_cond: Io.Condition = .init,
        read_fiber_waiters: std.DoublyLinkedList = .{},
        write_fiber_waiters: std.DoublyLinkedList = .{},
        closing: bool = false,
        closed: std.atomic.Value(bool) = .init(false),
        pending_count: std.atomic.Value(usize) = .init(0),
        wake: ?WorkerIo.Wake = null,
        initialized: bool = false,

        pub fn initInPlace(self: *Self, allocator: Allocator) void {
            self.* = .{ .allocator = allocator };
            self.initialized = true;
        }

        inline fn overflowLenLocked(self: *const Self) usize {
            return self.overflow.items.len - self.overflow_head;
        }

        inline fn overflowEmptyLocked(self: *const Self) bool {
            return self.overflow_head >= self.overflow.items.len;
        }

        inline fn syncPendingLocked(self: *Self) void {
            self.pending_count.store(self.ring_len + self.overflowLenLocked(), .release);
        }

        fn compactOverflowLocked(self: *Self) void {
            if (self.overflow_head == 0) return;
            if (self.overflow_head >= self.overflow.items.len) {
                self.overflow.clearRetainingCapacity();
                self.overflow_head = 0;
                return;
            }
            if (self.overflow_head * 2 >= self.overflow.items.len) {
                const remaining = self.overflow.items.len - self.overflow_head;
                std.mem.copyForwards(T, self.overflow.items[0..remaining], self.overflow.items[self.overflow_head..]);
                self.overflow.items.len = remaining;
                self.overflow_head = 0;
            }
        }

        fn popFiberWaiterLocked(list: *std.DoublyLinkedList) ?WorkerIo.FiberWaiter {
            const node = list.popFirst() orelse return null;
            const wait: *FiberWait = @alignCast(@fieldParentPtr("node", node));
            wait.linked = false;
            return wait.waiter;
        }

        fn wakeAllFiberWaitersLocked(self: *Self, backing: Io, list: *std.DoublyLinkedList) void {
            while (popFiberWaiterLocked(list)) |waiter| {
                self.state_mutex.unlock(backing);
                waiter.wake();
                self.state_mutex.lockUncancelable(backing);
            }
        }

        fn parkFiberLocked(self: *Self, io: Io, backing: Io, waiter: WorkerIo.FiberWaiter, list: *std.DoublyLinkedList) Io.Cancelable!void {
            try io.checkCancel();
            var wait_node: FiberWait = .{
                .channel = self,
                .backing = backing,
                .waiter = waiter,
                .list = list,
            };
            list.append(&wait_node.node);
            WorkerIo.armPark(io, &wait_node, FiberWait.cancel);
            self.state_mutex.unlock(backing);
            WorkerIo.suspendParked(io);
            self.state_mutex.lockUncancelable(backing);
            if (wait_node.canceled) {
                try io.checkCancel();
            }
        }

        fn pushRingLocked(self: *Self, value: T) void {
            const idx = (self.ring_head + self.ring_len) % capacity;
            self.buffer[idx] = value;
            self.ring_len += 1;
        }

        fn popOneLocked(self: *Self) ?T {
            if (self.ring_len > 0) {
                const item = self.buffer[self.ring_head];
                self.ring_head += 1;
                if (self.ring_head == capacity) self.ring_head = 0;
                self.ring_len -= 1;
                if (!self.overflowEmptyLocked()) {
                    const next_item = self.overflow.items[self.overflow_head];
                    self.overflow_head += 1;
                    self.pushRingLocked(next_item);
                    self.compactOverflowLocked();
                }
                self.syncPendingLocked();
                return item;
            }
            if (!self.overflowEmptyLocked()) {
                const item = self.overflow.items[self.overflow_head];
                self.overflow_head += 1;
                self.compactOverflowLocked();
                self.syncPendingLocked();
                return item;
            }
            return null;
        }

        fn popBatchLocked(self: *Self, dst: []T) usize {
            var count: usize = 0;
            // Bulk copy directly from the inline ring buffer (at most 2 wraps).
            if (self.ring_len > 0 and count < dst.len) {
                const to_take = @min(self.ring_len, dst.len - count);
                const first = @min(to_take, capacity - self.ring_head);
                @memcpy(dst[count .. count + first], self.buffer[self.ring_head .. self.ring_head + first]);
                count += first;
                self.ring_head += first;
                if (self.ring_head == capacity) self.ring_head = 0;
                const second = to_take - first;
                if (second > 0) {
                    @memcpy(dst[count .. count + second], self.buffer[0..second]);
                    count += second;
                    self.ring_head = second;
                }
                self.ring_len -= to_take;
            }
            // Pull additional items directly from overflow if the caller asked
            // for more than was in the ring.
            if (count < dst.len and !self.overflowEmptyLocked()) {
                const avail = self.overflowLenLocked();
                const to_take = @min(avail, dst.len - count);
                @memcpy(dst[count .. count + to_take], self.overflow.items[self.overflow_head .. self.overflow_head + to_take]);
                self.overflow_head += to_take;
                count += to_take;
            }
            // Refill the ring from any remaining overflow items in bulk.
            if (!self.overflowEmptyLocked() and self.ring_len < capacity) {
                const to_move = @min(self.overflowLenLocked(), capacity - self.ring_len);
                const tail = (self.ring_head + self.ring_len) % capacity;
                const first = @min(to_move, capacity - tail);
                @memcpy(self.buffer[tail .. tail + first], self.overflow.items[self.overflow_head .. self.overflow_head + first]);
                self.overflow_head += first;
                const second = to_move - first;
                if (second > 0) {
                    @memcpy(self.buffer[0..second], self.overflow.items[self.overflow_head .. self.overflow_head + second]);
                    self.overflow_head += second;
                }
                self.ring_len += to_move;
            }
            if (count > 0) {
                self.compactOverflowLocked();
                self.syncPendingLocked();
            }
            return count;
        }

        fn wakeOneWriterLocked(self: *Self, backing: Io) ?WorkerIo.FiberWaiter {
            if (!self.overflowEmptyLocked() or self.ring_len >= capacity) return null;
            if (popFiberWaiterLocked(&self.write_fiber_waiters)) |waiter| return waiter;
            self.writable_cond.signal(backing);
            return null;
        }

        fn destroyPoppedLocked(self: *Self, value: *T) void {
            destroyValue(T, self.allocator, value);
        }

        pub fn post(self: *Self, io: Io, message: T) PostError!void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            if (self.closing) {
                self.state_mutex.unlock(backing);
                return error.Closed;
            }
            if (self.overflowEmptyLocked() and self.ring_len < capacity) {
                self.pushRingLocked(message);
            } else {
                self.overflow.append(self.allocator, message) catch {
                    self.state_mutex.unlock(backing);
                    return error.OutOfMemory;
                };
            }
            self.syncPendingLocked();
            const reader = popFiberWaiterLocked(&self.read_fiber_waiters);
            if (reader == null) self.readable_cond.signal(backing);
            if (self.wake) |wake| wake.notify(wake.context);
            self.state_mutex.unlock(backing);
            if (reader) |waiter| waiter.wake();
        }

        /// Blocks until the queue has room (bounded backpressure). Wakes with
        /// `error.Closed` on close or `error.Canceled` on fiber cancellation.
        pub fn postBlocking(self: *Self, io: Io, message: T) (Io.QueueClosedError || Io.Cancelable)!void {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            while (true) {
                if (self.closing) {
                    self.state_mutex.unlock(backing);
                    return error.Closed;
                }
                if (self.overflowEmptyLocked() and self.ring_len < capacity) {
                    self.pushRingLocked(message);
                    self.syncPendingLocked();
                    const reader = popFiberWaiterLocked(&self.read_fiber_waiters);
                    if (reader == null) self.readable_cond.signal(backing);
                    if (self.wake) |wake| wake.notify(wake.context);
                    self.state_mutex.unlock(backing);
                    if (reader) |waiter| waiter.wake();
                    return;
                }
                if (WorkerIo.currentWaiter(io)) |waiter| {
                    self.parkFiberLocked(io, backing, waiter, &self.write_fiber_waiters) catch |err| {
                        self.state_mutex.unlock(backing);
                        return err;
                    };
                } else {
                    self.writable_cond.wait(io, &self.state_mutex) catch |err| {
                        self.state_mutex.unlock(backing);
                        return err;
                    };
                }
            }
        }

        pub fn receive(self: *Self, io: Io) (Io.QueueClosedError || Io.Cancelable)!T {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            while (true) {
                if (self.popOneLocked()) |item| {
                    const writer = self.wakeOneWriterLocked(backing);
                    self.state_mutex.unlock(backing);
                    if (writer) |w| w.wake();
                    return item;
                }
                if (self.closing) {
                    self.state_mutex.unlock(backing);
                    return error.Closed;
                }
                if (WorkerIo.currentWaiter(io)) |waiter| {
                    self.parkFiberLocked(io, backing, waiter, &self.read_fiber_waiters) catch |err| {
                        self.state_mutex.unlock(backing);
                        return err;
                    };
                } else {
                    self.readable_cond.wait(io, &self.state_mutex) catch |err| {
                        self.state_mutex.unlock(backing);
                        return err;
                    };
                }
            }
        }

        pub fn tryReceive(self: *Self, io: Io) Io.QueueClosedError!?T {
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            if (self.popOneLocked()) |item| {
                const writer = self.wakeOneWriterLocked(backing);
                self.state_mutex.unlock(backing);
                if (writer) |w| w.wake();
                return item;
            }
            const is_closed = self.closing;
            self.state_mutex.unlock(backing);
            if (is_closed) return error.Closed;
            return null;
        }

        pub fn receiveBatch(self: *Self, io: Io, buffer: []T) (Io.QueueClosedError || Io.Cancelable)!usize {
            if (buffer.len == 0) return 0;
            const backing = WorkerIo.backingIo(io);
            self.state_mutex.lockUncancelable(backing);
            while (true) {
                const count = self.popBatchLocked(buffer);
                if (count > 0) {
                    var wake_buf: [16]WorkerIo.FiberWaiter = undefined;
                    var wake_count: usize = 0;
                    if (self.overflowEmptyLocked() and self.ring_len < capacity) {
                        var slots = capacity - self.ring_len;
                        while (slots > 0 and wake_count < wake_buf.len) {
                            const waiter = popFiberWaiterLocked(&self.write_fiber_waiters) orelse break;
                            wake_buf[wake_count] = waiter;
                            wake_count += 1;
                            slots -= 1;
                        }
                        if (slots > 0) {
                            if (self.write_fiber_waiters.first != null) {
                                self.wakeAllFiberWaitersLocked(backing, &self.write_fiber_waiters);
                            }
                            if (slots == 1) self.writable_cond.signal(backing) else self.writable_cond.broadcast(backing);
                        }
                    }
                    self.state_mutex.unlock(backing);
                    for (wake_buf[0..wake_count]) |waiter| waiter.wake();
                    return count;
                }
                if (self.closing) {
                    self.state_mutex.unlock(backing);
                    return error.Closed;
                }
                if (WorkerIo.currentWaiter(io)) |waiter| {
                    self.parkFiberLocked(io, backing, waiter, &self.read_fiber_waiters) catch |err| {
                        self.state_mutex.unlock(backing);
                        return err;
                    };
                } else {
                    self.readable_cond.wait(io, &self.state_mutex) catch |err| {
                        self.state_mutex.unlock(backing);
                        return err;
                    };
                }
            }
        }

        pub fn receiveTimeout(self: *Self, io: Io, timeout: Io.Duration) ReceiveTimeoutError!T {
            const backing = WorkerIo.backingIo(io);
            var start_now_ns: i96 = 0;
            const deadline_ns: ?i96 = if (timeout.nanoseconds > 0) blk: {
                start_now_ns = Io.Clock.awake.now(backing).toNanoseconds();
                break :blk start_now_ns + timeout.nanoseconds;
            } else null;
            var first_iter = true;
            self.state_mutex.lockUncancelable(backing);
            while (true) {
                if (self.popOneLocked()) |item| {
                    const writer = self.wakeOneWriterLocked(backing);
                    self.state_mutex.unlock(backing);
                    if (writer) |w| w.wake();
                    return item;
                }
                if (self.closing) {
                    self.state_mutex.unlock(backing);
                    return error.Closed;
                }
                const deadline = deadline_ns orelse {
                    self.state_mutex.unlock(backing);
                    return error.Timeout;
                };
                if (WorkerIo.currentWaiter(io)) |waiter| {
                    io.checkCancel() catch |err| {
                        self.state_mutex.unlock(backing);
                        return err;
                    };
                    const now_ns = if (first_iter) start_now_ns else Io.Clock.awake.now(backing).toNanoseconds();
                    first_iter = false;
                    if (now_ns >= deadline) {
                        self.state_mutex.unlock(backing);
                        return error.Timeout;
                    }
                    var wait_node: FiberWait = .{
                        .channel = self,
                        .backing = backing,
                        .waiter = waiter,
                        .list = &self.read_fiber_waiters,
                    };
                    if (wait_node.timer.startWithNow(io, deadline, now_ns, &wait_node, FiberWait.onTimeout)) |_| {
                        self.read_fiber_waiters.append(&wait_node.node);
                        WorkerIo.armPark(io, &wait_node, FiberWait.cancel);
                        self.state_mutex.unlock(backing);
                        WorkerIo.suspendParked(io);
                        _ = wait_node.timer.cancel();
                        self.state_mutex.lockUncancelable(backing);
                        if (wait_node.canceled) {
                            self.state_mutex.unlock(backing);
                            try io.checkCancel();
                            self.state_mutex.lockUncancelable(backing);
                            continue;
                        }
                        if (wait_node.timed_out) {
                            if (self.popOneLocked()) |item| {
                                const writer = self.wakeOneWriterLocked(backing);
                                self.state_mutex.unlock(backing);
                                if (writer) |w| w.wake();
                                return item;
                            }
                            const is_closed = self.closing;
                            self.state_mutex.unlock(backing);
                            return if (is_closed) error.Closed else error.Timeout;
                        }
                        continue;
                    } else |_| {}
                }
                self.readable_cond.waitTimeout(io, &self.state_mutex, .{
                    .deadline = .{ .raw = .fromNanoseconds(deadline), .clock = .awake },
                }) catch |err| switch (err) {
                    error.Canceled => {
                        self.state_mutex.unlock(backing);
                        return error.Canceled;
                    },
                    error.Timeout => {
                        // Re-check once under the lock so a message that raced
                        // the deadline is still delivered.
                        if (self.popOneLocked()) |item| {
                            const writer = self.wakeOneWriterLocked(backing);
                            self.state_mutex.unlock(backing);
                            if (writer) |w| w.wake();
                            return item;
                        }
                        const is_closed = self.closing;
                        self.state_mutex.unlock(backing);
                        return if (is_closed) error.Closed else error.Timeout;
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
                self.readable_cond.broadcast(backing);
                self.writable_cond.broadcast(backing);
                if (self.wake) |wake| wake.notify(wake.context);
                self.wakeAllFiberWaitersLocked(backing, &self.read_fiber_waiters);
                self.wakeAllFiberWaitersLocked(backing, &self.write_fiber_waiters);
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
                self.readable_cond.broadcast(backing);
                self.writable_cond.broadcast(backing);
                self.wakeAllFiberWaitersLocked(backing, &self.read_fiber_waiters);
                self.wakeAllFiberWaitersLocked(backing, &self.write_fiber_waiters);
            }
            self.state_mutex.unlock(backing);

            while (self.ring_len > 0) {
                self.destroyPoppedLocked(&self.buffer[self.ring_head]);
                self.ring_head += 1;
                if (self.ring_head == capacity) self.ring_head = 0;
                self.ring_len -= 1;
            }
            for (self.overflow.items[self.overflow_head..]) |*item| {
                self.destroyPoppedLocked(item);
            }
            self.overflow.deinit(self.allocator);
            self.overflow = .empty;
            self.overflow_head = 0;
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
