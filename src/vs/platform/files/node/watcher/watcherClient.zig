// Port of `AbstractWatcherClient`/`AbstractUniversalWatcherClient` from
// `src/vs/platform/files/common/watcher.ts` and the watcher-process split in
// `src/vs/platform/files/node/watcher/watcherClient.ts` /
// `watcherMain.ts`.
//
// Terminal adaptation: there is no Electron utility process, so the watcher
// side runs on a dedicated worker thread. The client contract is the upstream
// one: `watch` copies the request list and returns without waiting for the
// recursive scan. Worker events wake the window, which delivers each batch
// to the registered listeners. Restart-on-error keeps upstream's five-attempt limit and
// its `No space left on device` / `EMFILE` exceptions.
//
// The watcher implementation itself (the in-process `UniversalWatcher`) is
// unchanged; only its thread changes. On stop, the client cooperatively
// cancels an in-progress recursive scan so quitting does not wait for a large
// tree walk to finish.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const common = @import("../../common/watcher.zig");
const files = @import("../../common/files.zig");
const event = @import("../../../../base/common/event.zig");
const Emitter = event.Emitter;
const UniversalWatcher = @import("./watcher.zig").UniversalWatcher;

const FileChange = files.FileChange;
const ILogMessage = common.ILogMessage;
const LogMessageType = common.LogMessageType;
const IWatcherErrorEvent = common.IWatcherErrorEvent;
const WatchRequest = common.WatchRequest;

pub const MAX_RESTARTS: usize = 5;
const queue_allocator = std.heap.smp_allocator;
const is_windows = @import("builtin").os.tag == .windows;
const HANDLE = std.os.windows.HANDLE;
extern "kernel32" fn CreateEventW(?*anyopaque, std.os.windows.BOOL, std.os.windows.BOOL, ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(HANDLE) callconv(.winapi) std.os.windows.BOOL;
extern "kernel32" fn WaitForMultipleObjects(u32, [*]const HANDLE, std.os.windows.BOOL, u32) callconv(.winapi) u32;

/// Mirrors the error delivered by upstream `onDidError`.
pub const WatcherError = struct {
    message: []const u8,
    failed_request: bool,
};

const ChangeBatch = struct {
    items: []FileChange,
};

const LogItem = struct {
    type: LogMessageType,
    message: []u8,
};

const ErrorItem = struct {
    message: []u8,
    failed_request: bool,
};

pub const UniversalWatcherClient = struct {
    allocator: Allocator,
    io_state: std.Io.Threaded,
    io: Io,

    mutex: Io.Mutex = .init,
    control: if (is_windows) HANDLE else [2]std.posix.fd_t,
    has_requests: bool = false,
    thread: ?std.Thread = null,

    stop_requested: bool = false,
    pending_requests: ?*common.OwnedRequests = null,
    restart_requested: bool = false,
    restart_count: usize = 0,
    verbose_logging: bool = false,
    verbose_dirty: bool = false,
    watch_ready: bool = false,
    delivery: @import("../../../../base/common/windowDispatch.zig").Task = .{},
    scan_cancel: std.atomic.Value(bool) = .init(false),

    changes: std.array_list.Managed(ChangeBatch),
    logs: std.array_list.Managed(LogItem),
    errors: std.array_list.Managed(ErrorItem),

    on_change: Emitter([]const FileChange),
    on_log: Emitter(ILogMessage),
    on_error: Emitter(WatcherError),

    pub fn init(allocator: Allocator) !*UniversalWatcherClient {
        const self = try allocator.create(UniversalWatcherClient);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .io_state = undefined,
            .control = if (is_windows) CreateEventW(null, .FALSE, .FALSE, null) orelse return error.WakeupFailed else try Io.Threaded.pipe2(.{ .NONBLOCK = true, .CLOEXEC = true }),
            .io = undefined,
            .changes = std.array_list.Managed(ChangeBatch).init(queue_allocator),
            .logs = std.array_list.Managed(LogItem).init(queue_allocator),
            .errors = std.array_list.Managed(ErrorItem).init(queue_allocator),
            .on_change = Emitter([]const FileChange).init(allocator),
            .on_log = Emitter(ILogMessage).init(allocator),
            .on_error = Emitter(WatcherError).init(allocator),
        };
        errdefer self.closeControl();
        errdefer {
            self.changes.deinit();
            self.logs.deinit();
            self.errors.deinit();
            self.on_change.deinit();
            self.on_log.deinit();
            self.on_error.deinit();
        }

        self.io_state = std.Io.Threaded.init(std.heap.page_allocator, .{});
        self.io = self.io_state.io();
        errdefer self.io_state.deinit();

        self.thread = try std.Thread.spawn(.{}, workerMain, .{self});
        return self;
    }

    pub fn deinit(self: *UniversalWatcherClient) void {
        self.stop();
        self.delivery.schedule(null);
        self.freeQueued();
        self.changes.deinit();
        self.logs.deinit();
        self.errors.deinit();
        self.on_change.deinit();
        self.on_log.deinit();
        self.on_error.deinit();
        self.io_state.deinit();
        self.closeControl();
        self.allocator.destroy(self);
    }

    /// Signals the worker to stop without blocking the caller. Pair with
    /// `stop()` / `deinit()` to join the thread. Idempotent.
    pub fn requestStop(self: *UniversalWatcherClient) void {
        self.mutex.lockUncancelable(self.io);
        self.stop_requested = true;
        self.scan_cancel.store(true, .release);
        self.wake();
        self.mutex.unlock(self.io);
    }

    /// Asks the worker to stop and joins it. Idempotent.
    pub fn stop(self: *UniversalWatcherClient) void {
        self.requestStop();

        if (self.thread) |thread| {
            thread.join();
            self.thread = null;
        }

        if (self.pending_requests) |requests| {
            requests.deinit();
            self.pending_requests = null;
        }
    }

    /// Upstream `AbstractWatcherClient.watch`: the request list is sent to the
    /// watcher and this call does not wait for the recursive scan.
    pub fn watch(self: *UniversalWatcherClient, requests: []const WatchRequest) !void {
        const owned = try common.copyRequests(queue_allocator, requests);
        errdefer owned.deinit();

        self.mutex.lockUncancelable(self.io);
        if (self.stop_requested) {
            self.mutex.unlock(self.io);
            return error.WatcherStopped;
        }
        self.has_requests = requests.len != 0;
        if (self.pending_requests) |old| old.deinit();
        self.pending_requests = owned;
        self.watch_ready = false;
        self.wake();
        self.mutex.unlock(self.io);
    }

    pub fn setVerboseLogging(self: *UniversalWatcherClient, enabled: bool) void {
        self.mutex.lockUncancelable(self.io);
        self.verbose_logging = enabled;
        self.verbose_dirty = true;
        self.wake();
        self.mutex.unlock(self.io);
    }

    /// True after the worker has applied the current request list.
    pub fn isReady(self: *UniversalWatcherClient) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.watch_ready;
    }

    pub fn attachWindow(self: *UniversalWatcherClient, window: *@import("../../../../base/common/windowDispatch.zig").Queue) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.delivery.cancel();
        self.delivery = .{ .queue = window, .context = self, .run = deliver, .progress = true };
        if (self.changes.items.len != 0 or self.logs.items.len != 0 or self.errors.items.len != 0) self.delivery.post();
    }

    fn deliver(ctx: *anyopaque, _: i64, _: bool) bool {
        const self: *UniversalWatcherClient = @ptrCast(@alignCast(ctx));
        return self.poll();
    }

    pub fn hasQueuedEvents(self: *UniversalWatcherClient) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.changes.items.len > 0 or self.logs.items.len > 0 or self.errors.items.len > 0;
    }

    /// Drains the worker queues on the main thread and fires the upstream
    /// callbacks. Returns true when anything was delivered.
    pub fn poll(self: *UniversalWatcherClient) bool {
        var change_batches = std.array_list.Managed(ChangeBatch).init(queue_allocator);
        defer change_batches.deinit();
        var logs = std.array_list.Managed(LogItem).init(queue_allocator);
        defer logs.deinit();
        var errors = std.array_list.Managed(ErrorItem).init(queue_allocator);
        defer errors.deinit();

        self.mutex.lockUncancelable(self.io);
        std.mem.swap(@TypeOf(change_batches), &change_batches, &self.changes);
        std.mem.swap(@TypeOf(logs), &logs, &self.logs);
        std.mem.swap(@TypeOf(errors), &errors, &self.errors);
        self.mutex.unlock(self.io);

        var delivered = false;
        for (change_batches.items) |*batch| {
            defer {
                for (batch.items) |change| queue_allocator.free(@constCast(change.resource));
                queue_allocator.free(batch.items);
            }
            if (batch.items.len == 0) continue;
            delivered = true;
            self.on_change.fire(batch.items) catch {};
        }
        for (logs.items) |*item| {
            defer queue_allocator.free(item.message);
            delivered = true;
            self.on_log.fire(.{ .type = item.type, .message = item.message }) catch {};
        }
        for (errors.items) |*item| {
            defer queue_allocator.free(item.message);
            delivered = true;
            self.on_error.fire(.{ .message = item.message, .failed_request = item.failed_request }) catch {};
            self.handleError(item.message, item.failed_request);
        }
        return delivered;
    }

    fn handleError(self: *UniversalWatcherClient, message: []const u8, failed_request: bool) void {
        self.mutex.lockUncancelable(self.io);
        const restarting = self.has_requests and !self.stop_requested and self.restart_count < MAX_RESTARTS and canRestart(message, failed_request);
        if (restarting) {
            self.restart_count += 1;
            self.restart_requested = true;
            self.wake();
        }
        self.mutex.unlock(self.io);
        const text = std.fmt.allocPrint(self.allocator, "[File Watcher (universal)] {s}{s}", .{ if (restarting) "restarting after unexpected error: " else "", message }) catch return;
        defer self.allocator.free(text);
        self.on_log.fire(.{ .type = .@"error", .message = text }) catch {};
    }

    fn wake(self: *UniversalWatcherClient) void {
        if (is_windows) {
            _ = SetEvent(self.control);
        } else {
            while (std.posix.errno(std.c.write(self.control[1], "W", 1)) == .INTR) {}
        }
    }

    fn closeControl(self: *UniversalWatcherClient) void {
        if (is_windows) std.os.windows.CloseHandle(self.control) else for (self.control) |fd| Io.Threaded.closeFd(fd);
    }

    fn wait(self: *UniversalWatcherClient, watcher: ?*UniversalWatcher, timeout: ?u32) void {
        if (is_windows) {
            var handles: [3]HANDLE = undefined;
            handles[0] = self.control;
            var count: usize = 1;
            if (watcher) |w| {
                for ([_]*@import("parcel/watcherLib/root.zig").Lib{ w.recursive_lib, w.non_recursive_lib }) |lib| {
                    const handle = lib.waitHandle();
                    if (handle == .handle and (count == 1 or handles[1] != handle.handle)) {
                        handles[count] = handle.handle;
                        count += 1;
                    }
                }
            }
            _ = WaitForMultipleObjects(@intCast(count), &handles, .FALSE, timeout orelse 0xffffffff);
        } else {
            var fds: [3]std.posix.pollfd = undefined;
            fds[0] = .{ .fd = self.control[0], .events = std.posix.POLL.IN, .revents = 0 };
            var count: usize = 1;
            if (watcher) |w| {
                for ([_]*@import("parcel/watcherLib/root.zig").Lib{ w.recursive_lib, w.non_recursive_lib }) |lib| {
                    const handle = lib.waitHandle();
                    if (handle == .fd and (count == 1 or fds[1].fd != handle.fd)) {
                        fds[count] = .{ .fd = handle.fd, .events = std.posix.POLL.IN, .revents = 0 };
                        count += 1;
                    }
                }
            }
            _ = std.posix.poll(fds[0..count], if (timeout) |ms| @intCast(@min(ms, std.math.maxInt(i32))) else -1) catch return;
            if (fds[0].revents != 0) {
                var buf: [128]u8 = undefined;
                while ((std.posix.read(self.control[0], &buf) catch 0) != 0) {}
            }
        }
    }

    fn canRestart(message: []const u8, failed_request: bool) bool {
        // A failing request must not restart the whole watcher: from a large
        // number of requests some can fail, and restarting would only retry
        // them all. This mirrors upstream `AbstractWatcherClient.canRestart`.
        if (failed_request) return false;
        if (std.mem.indexOf(u8, message, "No space left on device") != null) return false;
        if (std.mem.indexOf(u8, message, "EMFILE") != null) return false;
        return true;
    }

    fn freeQueued(self: *UniversalWatcherClient) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (self.changes.items) |*batch| {
            for (batch.items) |change| queue_allocator.free(@constCast(change.resource));
            queue_allocator.free(batch.items);
        }
        self.changes.clearRetainingCapacity();
        for (self.logs.items) |item| queue_allocator.free(item.message);
        self.logs.clearRetainingCapacity();
        for (self.errors.items) |item| queue_allocator.free(item.message);
        self.errors.clearRetainingCapacity();
    }

    fn pushChanges(self: *UniversalWatcherClient, changes: []const FileChange) void {
        if (changes.len == 0) return;
        const items = queue_allocator.alloc(FileChange, changes.len) catch return;
        var copied: usize = 0;
        while (copied < changes.len) : (copied += 1) {
            const resource = queue_allocator.dupe(u8, changes[copied].resource) catch {
                for (items[0..copied]) |item| queue_allocator.free(@constCast(item.resource));
                queue_allocator.free(items);
                return;
            };
            items[copied] = .{
                .type = changes[copied].type,
                .resource = resource,
                .cId = changes[copied].cId,
            };
        }

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.changes.append(.{ .items = items }) catch {
            for (items) |item| queue_allocator.free(@constCast(item.resource));
            queue_allocator.free(items);
            return;
        };
        self.delivery.post();
    }

    fn pushLog(self: *UniversalWatcherClient, message: ILogMessage) void {
        const copy = queue_allocator.dupe(u8, message.message) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.logs.append(.{ .type = message.type, .message = copy }) catch {
            queue_allocator.free(copy);
            return;
        };
        self.delivery.post();
    }

    fn pushError(self: *UniversalWatcherClient, comptime fmt: []const u8, args: anytype, failed_request: bool) void {
        const copy = std.fmt.allocPrint(queue_allocator, fmt, args) catch return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.errors.append(.{ .message = copy, .failed_request = failed_request }) catch {
            queue_allocator.free(copy);
            return;
        };
        self.delivery.post();
    }

    fn onWorkerChanges(changes: []const FileChange, self: *UniversalWatcherClient) !void {
        self.pushChanges(changes);
    }

    fn onWorkerLog(message: ILogMessage, self: *UniversalWatcherClient) !void {
        self.pushLog(message);
    }

    fn onWorkerError(watcher_error: IWatcherErrorEvent, self: *UniversalWatcherClient) !void {
        self.pushError("{s}", .{watcher_error.@"error"}, watcher_error.request != null);
    }
};

fn workerMain(self: *UniversalWatcherClient) void {
    var watcher: ?*UniversalWatcher = null;
    defer if (watcher) |value| value.deinit();

    var current: ?*common.OwnedRequests = null;
    defer if (current) |value| value.deinit();
    var applied = false;

    while (true) {
        self.mutex.lockUncancelable(self.io);
        if (self.stop_requested) {
            self.mutex.unlock(self.io);
            return;
        }
        const pending = self.pending_requests;
        self.pending_requests = null;
        const restart = self.restart_requested;
        self.restart_requested = false;
        const verbose = self.verbose_logging;
        const verbose_dirty = self.verbose_dirty;
        self.verbose_dirty = false;
        self.mutex.unlock(self.io);

        if (pending) |requests| {
            if (current) |old| old.deinit();
            current = requests;
            applied = false;
        }
        if (restart) {
            if (watcher) |value| {
                value.deinit();
                watcher = null;
            }
            applied = false;
        }

        const creating = watcher == null;
        if (creating) {
            // The watcher worker owns its tree and event batches. Give it a
            // dedicated allocator, like the upstream watcher process has its
            // own heap: the Debug allocator's stack-trace capture and lock
            // would otherwise dominate a large recursive scan and contend
            // with the UI thread. Client queues also cross threads.
            watcher = UniversalWatcher.init(std.heap.smp_allocator, self.io) catch |err| {
                self.pushError("failed to create file watcher (ETERM): {s}", .{@errorName(err)}, false);
                self.wait(null, null);
                continue;
            };
            watcher.?.setCancelFlag(&self.scan_cancel);
            _ = watcher.?.on_change.listen(self, UniversalWatcherClient.onWorkerChanges) catch {};
            _ = watcher.?.on_log.listen(self, UniversalWatcherClient.onWorkerLog) catch {};
            _ = watcher.?.on_error.listen(self, UniversalWatcherClient.onWorkerError) catch {};
            self.pushLog(.{ .type = .info, .message = "[File Watcher (universal)] started" });
            applied = false;
        }

        if (creating or verbose_dirty) watcher.?.setVerboseLogging(verbose);

        if (!applied and current != null) {
            // Clear the shutdown cancellation only when the worker is not
            // already stopping. A stop that races with this store sets the
            // flag again and aborts the scan.
            self.mutex.lockUncancelable(self.io);
            if (self.stop_requested) {
                self.mutex.unlock(self.io);
                continue;
            }
            self.scan_cancel.store(false, .release);
            self.mutex.unlock(self.io);

            var applied_ok = true;
            watcher.?.watch(current.?.requests) catch |err| {
                applied_ok = false;
                self.pushError("file watcher failed to watch (EUNKNOWN): {s}", .{@errorName(err)}, false);
            };
            applied = true;
            self.mutex.lockUncancelable(self.io);
            self.watch_ready = applied_ok and self.pending_requests == null;
            self.mutex.unlock(self.io);
        }

        _ = watcher.?.poll(nowMs(self.io)) catch |err| {
            self.pushError("file watcher poll failed (EUNKNOWN): {s}", .{@errorName(err)}, false);
        };

        self.wait(watcher, watcher.?.nextTimeout(nowMs(self.io)));
    }
}

fn nowMs(io: Io) i64 {
    return @import("../../../../base/common/async.zig").monotonicNowMs(io);
}

test "watcher client keeps long errors, logs failures and rejects watches after stop" {
    const a = std.testing.allocator;
    const client = try UniversalWatcherClient.init(a);
    defer client.deinit();
    const Probe = struct {
        length: usize = 0,
        logged: bool = false,
        fn onError(e: WatcherError, self: *@This()) !void {
            self.length = e.message.len;
        }
        fn onLog(e: ILogMessage, self: *@This()) !void {
            if (e.type == .@"error" and std.mem.indexOf(u8, e.message, "[File Watcher (universal)]") != null) self.logged = true;
        }
    };
    var probe = Probe{};
    _ = try client.on_error.listen(&probe, Probe.onError);
    _ = try client.on_log.listen(&probe, Probe.onLog);
    var long: [2058]u8 = undefined;
    @memset(&long, 'x');
    @memcpy(long[2048..], "(EUNKNOWN)");
    client.pushError("{s}", .{&long}, false);
    _ = client.poll();
    try std.testing.expectEqual(long.len, probe.length);
    try std.testing.expect(probe.logged);
    try std.testing.expectEqual(@as(usize, 0), client.restart_count);
    client.stop();
    try std.testing.expectError(error.WatcherStopped, client.watch(&.{}));
}

test "watcher client retains verbose traces after restarting an active watcher" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const client = try UniversalWatcherClient.init(a);
    defer client.deinit();
    const Probe = struct {
        starts: usize = 0,
        fn log(message: ILogMessage, self: *@This()) !void {
            if (message.type == .trace and std.mem.indexOf(u8, message.message, "[File Watcher (node.js)] Started watching") != null) self.starts += 1;
        }
    };
    var probe = Probe{};
    _ = try client.on_log.listen(&probe, Probe.log);
    client.setVerboseLogging(true);
    try client.watch(&.{.{ .path = root, .recursive = false }});
    for (1..3) |expected| {
        const deadline = nowMs(io) + 5000;
        while (probe.starts < expected and nowMs(io) < deadline) {
            _ = client.poll();
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        try std.testing.expectEqual(expected, probe.starts);
        if (expected == 1) client.pushError("unexpected watcher failure (EUNKNOWN)", .{}, false);
    }
    try std.testing.expectEqual(@as(usize, 1), client.restart_count);
}
