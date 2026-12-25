// Port of the buffered ProtocolWriter in `src/vs/base/parts/ipc/common/ipc.net.ts`.
// Native socket/pipe writes may block. The producer owns framing; this writer
// appends framed bytes into a double-buffered queue and an owned worker Io task
// swaps and coalesces pending writes into contiguous sink writes without
// per-frame allocations. Closing the underlying transport interrupts the
// detached writer before join.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const max_retained_capacity: usize = 1024 * 1024;

pub const ProtocolWriter = struct {
    allocator: Allocator,
    io: Io,
    sink: Sink,
    mutex: Io.Mutex = .init,
    available: Io.Condition = .init,
    drained: Io.Event = .is_set,
    pending: std.ArrayList(u8) = .empty,
    writing: std.ArrayList(u8) = .empty,
    worker: ?Io.Future(void) = null,
    stopped: bool = false,

    pub const Sink = struct {
        context: *anyopaque,
        write: *const fn (*anyopaque, []const u8) anyerror!void,
        failed: *const fn (*anyopaque) void,
    };

    pub fn start(self: *ProtocolWriter) !void {
        self.worker = try self.io.concurrent(run, .{self});
    }

    /// Copies the producer's borrowed frame into the pending buffer before
    /// returning. Multiple frames queued while the sink is busy coalesce into a
    /// single contiguous write. No transport I/O runs on the caller's thread.
    pub fn write(self: *ProtocolWriter, header: []const u8, body: []const u8) !void {
        const total = try std.math.add(usize, header.len, body.len);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.stopped) return error.BrokenPipe;
        try self.pending.ensureUnusedCapacity(self.allocator, total);
        self.pending.appendSliceAssumeCapacity(header);
        self.pending.appendSliceAssumeCapacity(body);
        self.drained.reset();
        self.available.signal(self.io);
    }

    /// Used only during transport disposal. A failed or stalled peer cannot
    /// indefinitely hold the window on exit.
    pub fn flush(self: *ProtocolWriter, timeout: Io.Timeout) void {
        self.drained.waitTimeout(self.io, timeout) catch {};
    }

    /// No new frames may be submitted. A native transport shutdown then
    /// releases any in-flight write before deinit joins the thread.
    pub fn stop(self: *ProtocolWriter) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.stopped = true;
        self.drained.set(self.io);
        self.available.broadcast(self.io);
    }

    pub fn deinit(self: *ProtocolWriter) void {
        self.stop();
        if (self.worker) |*worker| worker.await(self.io);
        self.worker = null;
        self.pending.deinit(self.allocator);
        self.writing.deinit(self.allocator);
    }

    fn takeBatch(self: *ProtocolWriter) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (self.pending.items.len == 0 and !self.stopped)
            self.available.waitUncancelable(self.io, &self.mutex);
        if (self.stopped) return false;
        self.writing.clearRetainingCapacity();
        std.mem.swap(std.ArrayList(u8), &self.pending, &self.writing);
        return true;
    }

    fn run(self: *ProtocolWriter) void {
        while (self.takeBatch()) {
            self.sink.write(self.sink.context, self.writing.items) catch {
                self.stop();
                self.sink.failed(self.sink.context);
                return;
            };
            if (self.writing.capacity > max_retained_capacity) {
                self.writing.clearAndFree(self.allocator);
            } else {
                self.writing.clearRetainingCapacity();
            }
            self.mutex.lockUncancelable(self.io);
            if (self.pending.items.len == 0) self.drained.set(self.io);
            self.mutex.unlock(self.io);
        }
    }
};
