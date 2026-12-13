// Port of `src/vs/platform/files/node/watcher/parcel/parcelWatcher.ts`.
//
// Terminal adaptation: the `@parcel/watcher` native addon is replaced by the
// in-tree Zig port in `parcel/watcherLib`. The request deduplication, include /
// exclude filtering, correlation ids, coalescing, root-deletion handling and
// suspend/resume behavior follow upstream.

const std = @import("std");
const support_sort = @import("../../../../../../support/sort.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const common = @import("../../../common/watcher.zig");
const files = @import("../../../common/files.zig");
const WatchRequest = common.WatchRequest;
const FileChange = files.FileChange;
const FileChangeType = files.FileChangeType;
const glob = @import("../../../../../base/common/glob.zig");
const event = @import("../../../../../base/common/event.zig");
const base_mod = @import("../baseWatcher.zig");
const BaseWatcher = base_mod.BaseWatcher;
const plib = @import("watcherLib/root.zig");
const timers = @import("../../../../../base/common/async.zig");
const Aggregator = timers.RunOnceWorker(FileChange, *Instance);
const Throttler = timers.ThrottledWorker(FileChange, *ParcelWatcher);
const Emitter = event.Emitter;

pub const Options = struct {
    ignored_case: bool = builtin.os.tag != .linux,
};

pub const Instance = struct {
    allocator: Allocator,
    watcher: *ParcelWatcher,
    request: *const WatchRequest,
    subscription: ?*plib.Subscription = null,
    aggregator: Aggregator,
    real_path: []const u8,
    arena: std.heap.ArenaAllocator,
    excludes: []const glob.Pattern,
    includes: []const glob.Pattern,
    has_includes: bool,
    poll_scheduler: ?timers.RunOnceScheduler(*Instance) = null,
    snapshot: ?[]const u8 = null,
    native_excludes: []const []const u8 = &.{},
    failed: bool = false,
    stopped: bool = false,

    pub fn deinit(self: *Instance) void {
        if (self.snapshot) |path| Io.Dir.cwd().deleteFile(self.watcher.io, path) catch {};
        if (self.subscription) |sub| sub.unsubscribe();
        for (self.aggregator.units.items) |change| self.allocator.free(change.resource);
        self.aggregator.deinit();
        self.arena.deinit();
        self.allocator.destroy(self);
    }

    fn include(self: *const Instance, path: []const u8) bool {
        if (!self.has_includes) return true;
        for (self.includes) |pattern| {
            if (pattern.matches(path)) return true;
        }
        return false;
    }

    fn exclude(self: *const Instance, path: []const u8) bool {
        for (self.excludes) |pattern| {
            if (pattern.matches(path)) return true;
        }
        return false;
    }

    fn handleEvents(self: *Instance, raw_events: []const plib.Event) void {
        if (self.stopped or self.failed) return;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        for (raw_events) |raw| {
            const path = base_mod.eventPath(scratch.allocator(), raw.path, self.real_path, self.request.path) catch continue;
            if (self.exclude(path) or !self.include(path)) continue;
            const change_type: FileChangeType = switch (raw.type) {
                .create => .ADDED,
                .update => .UPDATED,
                .delete => .DELETED,
            };
            self.enqueue(path, change_type);
        }
    }

    fn enqueue(self: *Instance, path: []const u8, kind: FileChangeType) void {
        const owned = self.allocator.dupe(u8, path) catch return;
        self.aggregator.work(self.watcher.base.clock_ms, .{ .type = kind, .resource = owned, .cId = self.request.correlationId }) catch self.allocator.free(owned);
    }

    fn handleChanges(self: *Instance, changes: []FileChange) void {
        defer for (changes) |change| self.allocator.free(change.resource);
        const coalesced = common.coalesceEventsWithCase(self.allocator, changes, self.watcher.ignore_case) catch return;
        defer self.allocator.free(coalesced);

        var filtered = std.array_list.Managed(FileChange).init(self.allocator);
        defer filtered.deinit();
        const filter: ?u8 = if (self.request.correlationId != null) self.request.filter else null;
        var root_deleted = false;
        for (coalesced) |change| {
            if (change.type == .DELETED and common.pathEqual(change.resource, self.request.path, self.watcher.ignore_case)) root_deleted = true;
            self.watcher.notify(self, change);
            if (common.isFiltered(change, filter)) continue;
            const path = self.allocator.dupe(u8, change.resource) catch break;
            filtered.append(.{ .resource = path, .type = change.type, .cId = change.cId }) catch {
                self.allocator.free(path);
                break;
            };
        }
        if (filtered.items.len != 0) {
            if (!self.watcher.throttler.work(self.watcher.base.clock_ms, filtered.items)) {
                for (filtered.items) |change| self.allocator.free(change.resource);
                self.watcher.on_log.fire(.{ .type = .warn, .message = "Started ignoring events due to too many file changes at once." }) catch {};
            } else if (self.watcher.verbose_logging and self.watcher.throttler.pendingCount() != 0) {
                self.watcher.on_log.fire(.{ .type = .trace, .message = "Started throttling file change events." }) catch {};
            }
        }
        if (root_deleted and !self.failed) self.fail();
    }

    fn pollSnapshot(self: *Instance) void {
        const opts: plib.Options = .{ .ignore = self.native_excludes };
        var events = self.watcher.lib.getEventsSince(self.real_path, self.snapshot.?, opts) catch |err| {
            if (err == error.FileNotFound or err == error.NotDir) {
                self.enqueue(self.request.path, .DELETED);
                _ = self.aggregator.flush(self.watcher.base.clock_ms);
                if (!self.failed) self.fail();
            } else {
                self.watcher.unexpectedError(@errorName(err), self.request);
                self.poll_scheduler.?.schedule(self.watcher.base.clock_ms, null);
            }
            return;
        };
        defer events.deinit();
        self.handleEvents(events.events);
        self.watcher.lib.writeSnapshot(self.real_path, self.snapshot.?, opts) catch |err| self.watcher.unexpectedError(@errorName(err), self.request);
        self.poll_scheduler.?.schedule(self.watcher.base.clock_ms, null);
    }

    fn fail(self: *Instance) void {
        self.failed = true;
        self.watcher.notifyFailure(self);
        self.watcher.base.requestFailed(self.request, self.watcher.base.clock_ms);
    }
};

pub const ParcelWatcher = struct {
    allocator: Allocator,
    io: Io,
    lib: *plib.Lib,
    throttler: Throttler,
    owns_lib: bool = true,
    base: BaseWatcher,
    instances: std.array_list.Managed(*Instance),
    ignore_case: bool,
    verbose_logging: bool = false,

    enospc_reported: bool = false,
    subscriptions: std.ArrayList(PathSubscription) = .empty,
    next_id: usize = 0,
    on_change: Emitter([]const FileChange),
    on_log: Emitter(common.ILogMessage),
    on_error: Emitter(common.IWatcherErrorEvent),

    const PathSubscription = struct { id: usize, path: []u8, instance: *Instance, callback: common.SubscriptionCallback };

    pub fn init(allocator: Allocator, io: Io, options: Options) !*ParcelWatcher {
        const lib = try plib.Lib.init(allocator, io);
        errdefer lib.deinit();
        return initWithLib(allocator, io, lib, options, true);
    }

    pub fn initWithLib(allocator: Allocator, io: Io, lib: *plib.Lib, options: Options, owns_lib: bool) !*ParcelWatcher {
        const self = try allocator.create(ParcelWatcher);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .lib = lib,
            .owns_lib = owns_lib,
            .throttler = .init(allocator, .{ .max_work_chunk_size = 500, .throttle_delay_ms = 200, .max_buffered_work = 30000 }, self, deliverChanges),
            .base = undefined,
            .instances = std.array_list.Managed(*Instance).init(allocator),
            .ignore_case = options.ignored_case,
            .on_change = Emitter([]const FileChange).init(allocator),
            .on_log = Emitter(common.ILogMessage).init(allocator),
            .on_error = Emitter(common.IWatcherErrorEvent).init(allocator),
        };
        self.base = BaseWatcher.init(
            allocator,
            io,
            self,
            startRequestCallback,
            stopRequestCallback,
            emitChangesCallback,
        );
        self.base.recursive_watcher = self.asSubscribable();
        return self;
    }

    pub fn deinit(self: *ParcelWatcher) void {
        self.base.deinit();
        for (self.throttler.pending.items) |change| self.allocator.free(change.resource);
        self.throttler.deinit();
        for (self.instances.items) |instance| instance.deinit();
        self.instances.deinit();
        self.subscriptions.deinit(self.allocator);
        self.on_change.deinit();
        self.on_log.deinit();
        self.on_error.deinit();
        if (self.owns_lib) self.lib.deinit();
        self.allocator.destroy(self);
    }

    /// Port of upstream `removeDuplicateRequests`.
    pub fn deduplicateRequests(self: *ParcelWatcher, allocator: Allocator, requests: []const WatchRequest) !*DedupedRequests {
        return deduplicate(allocator, self.io, requests, self.ignore_case, true);
    }

    pub fn watch(self: *ParcelWatcher, requests: []const WatchRequest) !void {
        var deduped = try self.deduplicateRequests(self.allocator, requests);
        defer deduped.deinit();
        try self.base.watch(deduped.requests, nowMs(self.io));
    }

    pub fn stop(self: *ParcelWatcher) void {
        for (self.throttler.pending.items) |change| self.allocator.free(change.resource);
        self.throttler.pending.clearRetainingCapacity();
        self.throttler.deadline_ms = null;
        self.base.stop();
        for (self.instances.items) |instance| instance.deinit();
        self.instances.clearRetainingCapacity();
    }

    pub fn setVerboseLogging(self: *ParcelWatcher, enabled: bool) void {
        self.verbose_logging = enabled;
        self.base.verbose_logging = enabled;
    }

    pub fn isSuspended(self: *const ParcelWatcher, request: *const WatchRequest) base_mod.SuspensionState {
        return self.base.isSuspended(request);
    }

    pub fn poll(self: *ParcelWatcher, now_ms: i64) !bool {
        self.base.clock_ms = now_ms;
        var worked = try self.lib.poll(now_ms);
        for (self.instances.items) |instance| {
            if (instance.poll_scheduler) |*scheduler| worked = scheduler.poll(now_ms) or worked;
            worked = instance.aggregator.poll(now_ms) or worked;
        }
        worked = self.throttler.poll(now_ms) or worked;
        return try self.base.poll(now_ms) or worked;
    }

    pub fn nextTimeout(self: *const ParcelWatcher, now_ms: i64) ?u32 {
        var result = common.minTimeout(self.base.nextTimeout(now_ms), self.lib.nextTimeout(now_ms));
        for (self.instances.items) |instance| {
            result = common.minTimeout(result, instance.aggregator.nextTimeout(now_ms));
            if (instance.poll_scheduler) |*scheduler| result = common.minTimeout(result, scheduler.nextTimeout(now_ms));
        }
        return common.minTimeout(result, self.throttler.nextTimeout(now_ms));
    }

    fn deliverChanges(self: *ParcelWatcher, changes: []FileChange) void {
        defer for (changes) |change| self.allocator.free(change.resource);
        self.on_change.fire(changes) catch {};
    }

    pub fn asSubscribable(self: *ParcelWatcher) common.IRecursiveWatcherWithSubscribe {
        return .{ .context = self, .subscribe_path = subscribe, .unsubscribe_path = unsubscribe };
    }

    fn subscribe(ctx: *anyopaque, path: []const u8, callback: common.SubscriptionCallback) !?usize {
        const self: *ParcelWatcher = @ptrCast(@alignCast(ctx));
        for (self.instances.items) |instance| {
            if (instance.failed or instance.stopped or instance.exclude(path) or !instance.include(path)) continue;
            if (!common.pathEqual(path, instance.request.path, self.ignore_case) and !files.isParent(path, instance.request.path, self.ignore_case)) continue;
            const owned = try self.allocator.dupe(u8, path);
            errdefer self.allocator.free(owned);
            const id = self.next_id;
            try self.subscriptions.append(self.allocator, .{ .id = id, .path = owned, .instance = instance, .callback = callback });
            self.next_id += 1;
            return id;
        }
        return null;
    }

    fn unsubscribe(ctx: *anyopaque, id: usize) void {
        const self: *ParcelWatcher = @ptrCast(@alignCast(ctx));
        for (self.subscriptions.items, 0..) |sub, i| if (sub.id == id) {
            self.allocator.free(self.subscriptions.orderedRemove(i).path);
            return;
        };
    }

    fn notify(self: *ParcelWatcher, instance: *Instance, change: FileChange) void {
        const end = self.next_id;
        var i: usize = 0;
        while (i < self.subscriptions.items.len) {
            const sub = self.subscriptions.items[i];
            if (sub.id >= end) break;
            if (sub.instance == instance and common.pathEqual(sub.path, change.resource, self.ignore_case)) sub.callback.callback(sub.callback.context, false, change) catch {};
            if (i < self.subscriptions.items.len and self.subscriptions.items[i].id == sub.id) i += 1;
        }
    }

    fn notifyFailure(self: *ParcelWatcher, instance: *Instance) void {
        var i: usize = 0;
        while (i < self.subscriptions.items.len) {
            const sub = self.subscriptions.items[i];
            if (sub.instance != instance) {
                i += 1;
                continue;
            }
            self.allocator.free(self.subscriptions.orderedRemove(i).path);
            sub.callback.callback(sub.callback.context, true, null) catch {};
        }
    }

    fn unexpectedError(self: *ParcelWatcher, message: []const u8, request: *const WatchRequest) void {
        if (std.mem.indexOf(u8, message, "File system must be re-scanned") != null or std.mem.indexOf(u8, message, "Buffer overflow") != null) {
            self.on_log.fire(.{ .type = .@"error", .message = message }) catch {};
            return;
        }
        const text = if (std.mem.indexOf(u8, message, "No space left on device") != null) blk: {
            if (self.enospc_reported) return;
            self.enospc_reported = true;
            break :blk self.allocator.dupe(u8, "Inotify limit reached (ENOSPC)") catch return;
        } else std.fmt.allocPrint(self.allocator, "Unexpected error: {s} (EUNKNOWN)", .{message}) catch return;
        defer self.allocator.free(text);
        self.on_log.fire(.{ .type = .@"error", .message = text }) catch {};
        self.on_error.fire(.{ .@"error" = text, .request = request }) catch {};
    }

    fn startRequest(self: *ParcelWatcher, request: *const WatchRequest) !void {
        for (self.instances.items) |instance| {
            if (sameRequest(instance.request, request)) return;
        }

        const instance = try self.allocator.create(Instance);
        errdefer self.allocator.destroy(instance);
        instance.* = .{
            .allocator = self.allocator,
            .watcher = self,
            .request = request,
            .aggregator = .init(self.allocator, instance, Instance.handleChanges, 75),
            .real_path = undefined,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
            .excludes = &.{},
            .includes = &.{},
            .has_includes = request.includes.len > 0,
        };
        errdefer instance.arena.deinit();

        const arena = instance.arena.allocator();
        if (request.excludes.len > 0) {
            const sources = try arena.alloc(glob.Source, request.excludes.len);
            for (request.excludes, 0..) |exclude, index| {
                sources[index] = .{ .string = exclude };
            }
            instance.excludes = try common.parseWatcherPatterns(arena, request.path, sources, self.ignore_case);
        }
        if (request.includes.len > 0) {
            instance.includes = try common.parseWatcherPatterns(arena, request.path, request.includes, self.ignore_case);
        }

        const stat = try Io.Dir.cwd().statFile(self.io, request.path, .{ .follow_symlinks = true });
        if (stat.kind != .directory) return error.NotDir;
        instance.real_path = try Io.Dir.cwd().realPathFileAlloc(self.io, request.path, arena);
        var native_excludes = std.array_list.Managed([]const u8).init(arena);
        for (request.excludes) |exclude| {
            if (files.isParent(exclude, request.path, self.ignore_case)) {
                try native_excludes.append(try base_mod.eventPath(arena, exclude, request.path, instance.real_path));
            } else try native_excludes.append(exclude);
        }
        if (builtin.os.tag == .macos) {
            if (std.c.getenv("HOME")) |home| try native_excludes.append(try std.fs.path.join(arena, &.{ std.mem.span(home), "Library", "Containers" }));
        }
        instance.native_excludes = native_excludes.items;
        errdefer if (instance.snapshot) |path| Io.Dir.cwd().deleteFile(self.io, path) catch {};
        if ((request.pollingInterval orelse 0) > 0) {
            const temp = if (std.c.getenv("TMPDIR") orelse std.c.getenv("TEMP") orelse std.c.getenv("TMP")) |env| std.mem.span(env) else if (builtin.os.tag == .windows) return error.TempDirectoryUnavailable else "/tmp";
            var nonce: [16]u8 = undefined;
            self.io.random(&nonce);
            const path = try std.fs.path.join(arena, &.{ temp, try std.fmt.allocPrint(arena, "minecode-watcher-{x}", .{&nonce}) });
            const file = try Io.Dir.cwd().createFile(self.io, path, .{ .exclusive = true, .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600) });
            file.close(self.io);
            instance.snapshot = path;
            try self.lib.writeSnapshot(instance.real_path, path, .{ .ignore = instance.native_excludes });
            instance.poll_scheduler = .init(instance, Instance.pollSnapshot, request.pollingInterval.?);
            instance.poll_scheduler.?.schedule(self.base.clock_ms, null);
        } else {
            instance.subscription = self.lib.subscribe(instance.real_path, .{ .context = instance, .call = subscriptionCallback }, .{ .ignore = instance.native_excludes }) catch |err| {
                self.unexpectedError(if (err == error.NoSpaceLeft) "No space left on device" else @errorName(err), request);
                return err;
            };
        }
        errdefer if (instance.subscription) |sub| sub.unsubscribe();
        try self.instances.append(instance);
    }

    fn stopRequest(self: *ParcelWatcher, request: *const WatchRequest) void {
        var index: usize = 0;
        while (index < self.instances.items.len) : (index += 1) {
            const instance = self.instances.items[index];
            if (!sameRequest(instance.request, request)) continue;
            instance.stopped = true;
            self.notifyFailure(instance);
            _ = self.instances.orderedRemove(index);
            instance.deinit();
            return;
        }
    }
};

fn subscriptionCallback(context: *anyopaque, error_message: ?[]const u8, events: []const plib.Event) anyerror!void {
    const instance: *Instance = @ptrCast(@alignCast(context));
    instance.handleEvents(events);
    if (error_message) |message| {
        if (std.mem.indexOf(u8, message, "watched path got deleted") != null) {
            _ = instance.aggregator.flush(instance.watcher.base.clock_ms);
            if (!instance.failed) instance.fail();
        } else instance.watcher.unexpectedError(message, instance.request);
    }
}

fn startRequestCallback(context: *anyopaque, request: *const WatchRequest) anyerror!void {
    const self: *ParcelWatcher = @ptrCast(@alignCast(context));
    return self.startRequest(request);
}

fn stopRequestCallback(context: *anyopaque, request: *const WatchRequest) void {
    const self: *ParcelWatcher = @ptrCast(@alignCast(context));
    self.stopRequest(request);
}

fn emitChangesCallback(context: *anyopaque, changes: []const FileChange) void {
    const self: *ParcelWatcher = @ptrCast(@alignCast(context));
    self.on_change.fire(changes) catch {};
}

pub const DedupedRequests = struct {
    allocator: Allocator,
    arena: std.heap.ArenaAllocator,
    requests: []WatchRequest,

    pub fn deinit(self: *DedupedRequests) void {
        self.arena.deinit();
        self.allocator.destroy(self);
    }
};
pub fn deduplicateRequestList(allocator: Allocator, io: Io, requests: []const WatchRequest, ignore_case: bool) !*DedupedRequests {
    return deduplicate(allocator, io, requests, ignore_case, false);
}

fn deduplicate(allocator: Allocator, io: Io, requests: []const WatchRequest, ignore_case: bool, validate: bool) !*DedupedRequests {
    const result = try allocator.create(DedupedRequests);
    errdefer allocator.destroy(result);
    result.* = .{
        .allocator = allocator,
        .arena = std.heap.ArenaAllocator.init(allocator),
        .requests = &.{},
    };
    errdefer result.arena.deinit();
    const arena = result.arena.allocator();

    const sorted = try arena.dupe(WatchRequest, requests);
    support_sort.stable(WatchRequest, sorted, {}, struct {
        fn lessThan(_: void, a: WatchRequest, b: WatchRequest) bool {
            return a.path.len < b.path.len;
        }
    }.lessThan);

    var selected = std.array_list.Managed(WatchRequest).init(arena);
    for (sorted) |request| {
        if (hasGlobstarExclude(request)) continue;

        var merged = false;
        for (selected.items) |*existing| {
            if (existing.correlationId != request.correlationId) continue;
            if (!common.pathEqual(existing.path, request.path, ignore_case)) continue;
            if (existing.correlationId != null) {
                existing.* = request;
                merged = true;
                break;
            }

            const broad = if (request.includes.len == 0) request else existing.*;
            var includes = std.array_list.Managed(glob.Source).init(arena);
            if (existing.includes.len > 0 and request.includes.len > 0) {
                for (existing.includes) |source| try includes.append(source);
                for (request.includes) |source| try includes.append(source);
            }
            var excludes: std.ArrayList([]const u8) = .empty;
            for (existing.excludes) |exclude| {
                if (containsString(request.excludes, exclude)) try excludes.append(arena, exclude);
            }
            existing.* = broad;
            existing.includes = if (includes.items.len > 0) try includes.toOwnedSlice() else &.{};
            existing.excludes = try excludes.toOwnedSlice(arena);
            merged = true;
            break;
        }
        if (merged) continue;

        var child_of_parent = false;
        for (selected.items) |existing| {
            if (existing.correlationId != request.correlationId) continue;
            if (!files.isParent(request.path, existing.path, ignore_case)) continue;
            const stat = Io.Dir.cwd().statFile(io, request.path, .{ .follow_symlinks = false }) catch null;
            if ((stat == null and !validate) or (stat != null and stat.?.kind == .directory)) {
                child_of_parent = true;
                break;
            }
        }
        if (child_of_parent) continue;
        try selected.append(request);
    }

    result.requests = try selected.toOwnedSlice();
    return result;
}

fn hasGlobstarExclude(request: WatchRequest) bool {
    for (request.excludes) |exclude| {
        if (std.mem.eql(u8, exclude, "**")) return true;
    }
    return false;
}

fn containsString(values: []const []const u8, needle: []const u8) bool {
    for (values) |value| {
        if (std.mem.eql(u8, value, needle)) return true;
    }
    return false;
}

pub fn sameRequest(a: *const WatchRequest, b: *const WatchRequest) bool {
    if (a.correlationId != b.correlationId) return false;
    if (a.recursive != b.recursive) return false;
    if (!std.mem.eql(u8, a.path, b.path)) return false;
    if (a.filter != b.filter) return false;
    return true;
}

pub fn nowMs(io: Io) i64 {
    return timers.monotonicNowMs(io);
}
