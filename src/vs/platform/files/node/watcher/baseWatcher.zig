// Port of the portable behavior in
// `src/vs/platform/files/node/watcher/baseWatcher.ts`.
//
// Terminal adaptation: failed requests are retried from the explicit `poll`
// loop instead of `fs.watchFile`. The retry interval, request correlation and
// suspend/resume event shape follow upstream: a request that starts failing is
// suspended, and when the path exists again an ADDED event is emitted and the
// request is restarted.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const common = @import("../../common/watcher.zig");
const WatchRequest = common.WatchRequest;
const FileChange = @import("../../common/files.zig").FileChange;
const FileChangeType = @import("../../common/files.zig").FileChangeType;

pub const SuspensionState = enum { active, suspended, suspended_polling };

pub const StartRequestFn = *const fn (context: *anyopaque, request: *const WatchRequest) anyerror!void;
pub const StopRequestFn = *const fn (context: *anyopaque, request: *const WatchRequest) void;
pub const EmitChangesFn = *const fn (context: *anyopaque, changes: []const FileChange) void;

pub const BaseWatcher = struct {
    allocator: Allocator,
    io: Io,
    context: *anyopaque,
    start_request: StartRequestFn,
    stop_request: StopRequestFn,
    emit_changes: EmitChangesFn,

    correlated_requests: RequestMap,
    non_correlated_requests: RequestMap,
    recursive_watcher: ?common.IRecursiveWatcherWithSubscribe = null,
    update_watchers_delayer: @import("../../../../base/common/async.zig").ThrottledDelayer,
    suspended_polling_interval_ms: i64 = 5007,
    verbose_logging: bool = false,
    start_worker: ?StartWorker = null,
    failure_count: usize = 0,
    clock_ms: i64 = 0,

    const StartWorker = @import("../../../../base/common/async.zig").ThrottledWorker(*Entry, *BaseWatcher);
    const RequestMap = std.AutoHashMap(u32, *Entry);
    const Entry = struct {
        base: *BaseWatcher,
        owned: *common.OwnedRequests,
        active: bool = false,
        suspended: bool = false,
        path_not_found: bool = false,
        subscription: ?usize = null,
        next_retry_ms: i64 = 0,

        fn request(self: *Entry) *const WatchRequest {
            return &self.owned.requests[0];
        }
        fn detach(self: *Entry) void {
            if (self.subscription) |id| {
                self.subscription = null;
                const watcher = self.base.recursive_watcher.?;
                watcher.unsubscribe_path(watcher.context, id);
            }
        }
        fn deinit(self: *Entry) void {
            self.detach();
            if (self.active) self.base.stop_request(self.base.context, self.request());
            self.owned.deinit();
            self.base.allocator.destroy(self);
        }
    };

    pub fn init(
        allocator: Allocator,
        io: Io,
        context: *anyopaque,
        start_request: StartRequestFn,
        stop_request: StopRequestFn,
        emit_changes: EmitChangesFn,
    ) BaseWatcher {
        return .{
            .allocator = allocator,
            .io = io,
            .context = context,
            .start_request = start_request,
            .stop_request = stop_request,
            .emit_changes = emit_changes,
            .correlated_requests = .init(allocator),
            .non_correlated_requests = .init(allocator),
            .update_watchers_delayer = .init(context, undefined, 800),
        };
    }

    pub fn deinit(self: *BaseWatcher) void {
        self.stop();
        if (self.start_worker) |*worker| worker.deinit();
        self.correlated_requests.deinit();
        self.non_correlated_requests.deinit();
    }

    pub fn throttleStarts(self: *BaseWatcher) void {
        self.start_worker = .init(self.allocator, .{ .max_work_chunk_size = 100, .throttle_delay_ms = 100 }, self, startChunk);
    }

    fn startChunk(self: *BaseWatcher, entries: []*Entry) void {
        for (entries) |entry| self.startEntry(entry);
    }

    fn startEntry(self: *BaseWatcher, entry: *Entry) void {
        self.start_request(self.context, entry.request()) catch {
            self.requestFailed(entry.request(), self.clock_ms);
            return;
        };
        entry.active = true;
    }

    pub fn watch(self: *BaseWatcher, requests: []const WatchRequest, now_ms: i64) !void {
        self.clock_ms = now_ms;
        self.update_watchers_delayer.context = self;
        self.update_watchers_delayer.task = reconcile;
        var correlated = RequestMap.init(self.allocator);
        defer correlated.deinit();
        var uncorrelated = RequestMap.init(self.allocator);
        defer uncorrelated.deinit();
        var created: std.ArrayList(*Entry) = .empty;
        defer created.deinit(self.allocator);
        errdefer for (created.items) |entry| entry.deinit();
        try created.ensureTotalCapacity(self.allocator, requests.len);
        for (requests) |*req| {
            const id = req.correlationId orelse common.hashRequest(req);
            const next = if (req.correlationId != null) &correlated else &uncorrelated;
            const old = if (req.correlationId != null) &self.correlated_requests else &self.non_correlated_requests;
            const slot = try next.getOrPut(id);
            if (old.get(id)) |entry| {
                if (equalRequest(entry.request(), req)) {
                    slot.value_ptr.* = entry;
                    continue;
                }
            }
            const owned = try common.copyRequests(self.allocator, req[0..1]);
            errdefer owned.deinit();
            const entry = try self.allocator.create(Entry);
            entry.* = .{ .base = self, .owned = owned };
            created.appendAssumeCapacity(entry);
            slot.value_ptr.* = entry;
        }
        for (created.items) |entry| {
            const req = entry.request();
            const map = if (req.correlationId != null) &correlated else &uncorrelated;
            if (map.get(req.correlationId orelse common.hashRequest(req)).? != entry) entry.deinit();
        }
        self.clearPendingStarts();
        replaceRequests(&self.correlated_requests, &correlated);
        replaceRequests(&self.non_correlated_requests, &uncorrelated);
        self.update_watchers_delayer.cancel();
        self.updateWatchers();
    }

    fn replaceRequests(current: *RequestMap, next: *RequestMap) void {
        var it = current.iterator();
        while (it.next()) |item| {
            if (next.get(item.key_ptr.*) != item.value_ptr.*) item.value_ptr.*.deinit();
        }
        std.mem.swap(RequestMap, current, next);
    }

    fn reconcile(ctx: *anyopaque) void {
        const self: *BaseWatcher = @ptrCast(@alignCast(ctx));
        self.updateWatchers();
    }

    fn clearPendingStarts(self: *BaseWatcher) void {
        if (self.start_worker) |*worker| {
            worker.pending.clearRetainingCapacity();
            worker.deadline_ms = null;
        }
    }

    fn updateWatchers(self: *BaseWatcher) void {
        self.clearPendingStarts();
        var starts: std.ArrayList(*Entry) = .empty;
        defer starts.deinit(self.allocator);
        for ([_]*RequestMap{ &self.non_correlated_requests, &self.correlated_requests }) |map| {
            var it = map.valueIterator();
            while (it.next()) |ptr| {
                const entry = ptr.*;
                if (entry.suspended and entry.active) {
                    self.stop_request(self.context, entry.request());
                    entry.active = false;
                } else if (!entry.suspended and !entry.active) {
                    if (self.start_worker == null) self.startEntry(entry) else starts.append(self.allocator, entry) catch self.startEntry(entry);
                }
            }
        }
        if (self.start_worker) |*worker| if (starts.items.len > 0 and !worker.work(self.clock_ms, starts.items)) self.startChunk(starts.items);
        // Wait for all starts before looking for a recursive watch to reuse.
        for ([_]*RequestMap{ &self.non_correlated_requests, &self.correlated_requests }) |map| {
            var it = map.valueIterator();
            while (it.next()) |ptr| if (ptr.*.suspended and ptr.*.subscription == null) self.monitor(ptr.*);
        }
    }

    fn monitor(self: *BaseWatcher, entry: *Entry) void {
        if (self.recursive_watcher) |watcher| {
            entry.subscription = watcher.subscribe_path(watcher.context, entry.request().path, .{ .context = entry, .callback = onMonitored }) catch null;
        }
    }

    fn onMonitored(ctx: *anyopaque, failed: bool, change: ?FileChange) !void {
        const entry: *Entry = @ptrCast(@alignCast(ctx));
        if (failed) {
            entry.detach();
            entry.base.monitor(entry);
        } else if (change != null and change.?.type == .ADDED) entry.base.resumeEntry(entry);
    }

    fn lookup(self: *const BaseWatcher, request: *const WatchRequest) ?*Entry {
        if (request.correlationId) |id| return self.correlated_requests.get(id);
        return self.non_correlated_requests.get(common.hashRequest(request));
    }

    pub fn requestFailed(self: *BaseWatcher, request: *const WatchRequest, now_ms: i64) void {
        const entry = self.lookup(request) orelse return;
        if (entry.suspended) return;
        self.failure_count += 1;
        entry.suspended = true;
        entry.next_retry_ms = now_ms + self.suspended_polling_interval_ms;
        entry.path_not_found = self.pathMissing(request.path);
        self.update_watchers_delayer.trigger(now_ms, null);
    }

    fn pathMissing(self: *BaseWatcher, path: []const u8) bool {
        _ = Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = true }) catch |err| return err == error.FileNotFound or err == error.NotDir;
        return false;
    }

    fn resumeEntry(self: *BaseWatcher, entry: *Entry) void {
        entry.detach();
        if (entry.active) self.stop_request(self.context, entry.request());
        entry.active = false;
        entry.suspended = false;
        const request = entry.request();
        self.emit_changes(self.context, &.{.{ .type = .ADDED, .resource = request.path, .cId = request.correlationId }});
        self.update_watchers_delayer.trigger(self.clock_ms, 0);
    }

    pub fn poll(self: *BaseWatcher, now_ms: i64) !bool {
        self.clock_ms = now_ms;
        var changed = self.update_watchers_delayer.poll(now_ms);
        if (self.start_worker) |*worker| changed = worker.poll(now_ms) or changed;
        for ([_]*RequestMap{ &self.non_correlated_requests, &self.correlated_requests }) |map| {
            var it = map.valueIterator();
            while (it.next()) |ptr| {
                const entry = ptr.*;
                if (!entry.suspended or entry.subscription != null or now_ms < entry.next_retry_ms) continue;
                entry.next_retry_ms = now_ms + self.suspended_polling_interval_ms;
                const missing = self.pathMissing(entry.request().path);
                if (entry.path_not_found and !missing) {
                    self.resumeEntry(entry);
                    changed = true;
                }
                entry.path_not_found = missing;
            }
        }
        return self.update_watchers_delayer.poll(now_ms) or changed;
    }

    pub fn nextTimeout(self: *const BaseWatcher, now_ms: i64) ?u32 {
        var result = self.update_watchers_delayer.nextTimeout(now_ms);
        if (self.start_worker) |*worker| result = common.minTimeout(result, worker.nextTimeout(now_ms));
        for ([_]*const RequestMap{ &self.non_correlated_requests, &self.correlated_requests }) |map| {
            var it = map.valueIterator();
            while (it.next()) |ptr| {
                const entry = ptr.*;
                if (entry.suspended and entry.subscription == null) result = common.minTimeout(result, @intCast(std.math.clamp(entry.next_retry_ms - now_ms, 0, std.math.maxInt(u32))));
            }
        }
        return result;
    }

    pub fn isSuspended(self: *const BaseWatcher, request: *const WatchRequest) SuspensionState {
        const entry = self.lookup(request) orelse return .active;
        if (!entry.suspended) return .active;
        return if (entry.subscription == null) .suspended_polling else .suspended;
    }

    pub fn stop(self: *BaseWatcher) void {
        self.clearPendingStarts();
        self.update_watchers_delayer.cancel();
        for ([_]*RequestMap{ &self.non_correlated_requests, &self.correlated_requests }) |map| {
            while (map.count() != 0) {
                var it = map.iterator();
                const item = it.next().?;
                const entry = item.value_ptr.*;
                _ = map.remove(item.key_ptr.*);
                entry.deinit();
            }
        }
    }

    pub fn requestToString(self: *const BaseWatcher, request: *const WatchRequest, allocator: Allocator) ![]u8 {
        _ = self;
        return std.fmt.allocPrint(allocator, "{s} (excludes: {d}, includes: {d}, filter: {s}, correlationId: {?d})", .{
            request.path,
            request.excludes.len,
            request.includes.len,
            common.requestFilterToString(request.filter),
            request.correlationId,
        });
    }
};

fn equalRequest(a: *const WatchRequest, b: *const WatchRequest) bool {
    const glob = @import("../../../../base/common/glob.zig");
    return a.correlationId == b.correlationId and a.recursive == b.recursive and a.filter == b.filter and a.pollingInterval == b.pollingInterval and
        std.mem.eql(u8, a.path, b.path) and glob.patternsEquals([]const u8, a.excludes, b.excludes) and glob.patternsEquals(glob.Source, a.includes, b.includes);
}

// Translates a native event below the resolved watch root back to the public
// request namespace. The returned path is owned by the supplied allocator.
pub fn eventPath(allocator: Allocator, native: []const u8, real: []const u8, requested: []const u8) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const normalized = try normalizedPath(scratch.allocator(), native);
    const root = try normalizedPath(scratch.allocator(), real);
    if (normalized.len < root.len) return error.InvalidWatchPath;
    const suffix = std.mem.trimStart(u8, normalized[root.len..], std.fs.path.sep_str);
    const prefix = if (std.mem.eql(u8, requested, real)) root else requested;
    return if (suffix.len == 0) allocator.dupe(u8, prefix) else std.fs.path.join(allocator, &.{ prefix, suffix });
}

/// May borrow the input. Normalization scratch belongs to the caller's arena.
pub fn normalizedPath(arena: Allocator, path: []const u8) ![]const u8 {
    if (@import("builtin").os.tag == .macos and @import("build_options").fsevents and !allAscii(path)) return normalizeNFC(arena, path);
    return path;
}

test "macOS normalizes decomposed event roots before restoring the requested prefix" {
    if (@import("builtin").os.tag != .macos or !@import("build_options").fsevents) return error.SkipZigTest;
    const a = std.testing.allocator;
    const result = try eventPath(a, "/caf\u{65}\u{301}/re\u{301}sume\u{301}", "/café", "/alias");
    defer a.free(result);
    try std.testing.expectEqualStrings("/alias/résumé", result);
}

const CFRange = extern struct { location: isize, length: isize };
extern "c" fn CFStringCreateWithBytes(?*const anyopaque, [*]const u8, isize, u32, u8) ?*anyopaque;
extern "c" fn CFStringCreateMutableCopy(?*const anyopaque, isize, *anyopaque) ?*anyopaque;
extern "c" fn CFStringNormalize(*anyopaque, isize) void;
extern "c" fn CFStringGetLength(*anyopaque) isize;
extern "c" fn CFStringGetBytes(*anyopaque, CFRange, u32, u8, u8, ?[*]u8, isize, *isize) isize;
extern "c" fn CFRelease(*anyopaque) void;

fn normalizeNFC(arena: Allocator, path: []const u8) ![]const u8 {
    const utf8 = 0x08000100;
    const string = CFStringCreateWithBytes(null, path.ptr, @intCast(path.len), utf8, 0) orelse return path;
    defer CFRelease(string);
    const normalized = CFStringCreateMutableCopy(null, 0, string) orelse return error.OutOfMemory;
    defer CFRelease(normalized);
    CFStringNormalize(normalized, 2); // kCFStringNormalizationFormC
    const range = CFRange{ .location = 0, .length = CFStringGetLength(normalized) };
    var length: isize = 0;
    _ = CFStringGetBytes(normalized, range, utf8, 0, 0, null, 0, &length);
    const bytes = try arena.alloc(u8, @intCast(length));
    _ = CFStringGetBytes(normalized, range, utf8, 0, 0, bytes.ptr, length, &length);
    return bytes;
}

fn allAscii(path: []const u8) bool {
    for (path) |c| if (c >= 128) return false;
    return true;
}
