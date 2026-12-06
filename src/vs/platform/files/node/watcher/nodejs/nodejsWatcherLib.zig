// Port of the non-recursive `NodeJSFileWatcherLibrary` behavior from
// `src/vs/platform/files/node/watcher/nodejs/nodejsWatcherLib.ts`.
//
// Terminal adaptation: Node's `fs.watch()` is replaced by the parcel watcher
// port running in non-recursive mode. A file request watches its parent
// directory and filters by basename; a folder request watches the folder.
// Atomic-save sequences are handled by the shared event coalescer.
// A visible editor can read a file before the worker subscribes. Compare its
// loaded version once after subscribing to catch writes during that interval.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const common = @import("../../../common/watcher.zig");
const files = @import("../../../common/files.zig");
const WatchRequest = common.WatchRequest;
const FileChange = files.FileChange;
const FileChangeType = files.FileChangeType;
const glob = @import("../../../../../base/common/glob.zig");
const event = @import("../../../../../base/common/event.zig");
const plib = @import("../parcel/watcherLib/root.zig");
const timers = @import("../../../../../base/common/async.zig");
const Aggregator = timers.RunOnceWorker(FileChange, *Instance);
const Throttler = timers.ThrottledWorker(FileChange, *NodeJSWatcher);
const Emitter = event.Emitter;

pub const Options = struct {
    ignore_case: bool = builtin.os.tag != .linux,
};

pub const Instance = struct {
    allocator: Allocator,
    watcher: *NodeJSWatcher,
    request: *const WatchRequest,
    subscription: ?*plib.Subscription = null,
    aggregator: Aggregator,
    real_path: []const u8,
    arena: std.heap.ArenaAllocator,
    excludes: []const glob.Pattern,
    includes: []const glob.Pattern,
    has_includes: bool,
    delete_deadline: ?i64 = null,
    reused: ?usize = null,
    watch_path: []u8,
    basename: []u8,
    watched_file: bool,
    failed: bool = false,
    stopped: bool = false,

    pub fn deinit(self: *Instance) void {
        if (self.reused) |id| {
            const recursive = self.watcher.base.recursive_watcher.?;
            recursive.unsubscribe_path(recursive.context, id);
        }
        if (self.subscription) |sub| sub.unsubscribe();
        for (self.aggregator.units.items) |change| self.allocator.free(change.resource);
        self.aggregator.deinit();
        self.arena.deinit();
        self.allocator.free(self.watch_path);
        self.allocator.free(self.basename);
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
            if (self.watched_file) {
                const base = @import("../baseWatcher.zig");
                const name = base.normalizedPath(scratch.allocator(), std.fs.path.basename(raw.path)) catch continue;
                const target = base.normalizedPath(scratch.allocator(), self.basename) catch continue;
                if (!common.pathEqual(name, target, self.watcher.ignore_case)) continue;
            }
            const path = if (self.watched_file) self.request.path else @import("../baseWatcher.zig").eventPath(scratch.allocator(), raw.path, self.real_path, self.request.path) catch continue;
            if (!self.watched_file and (self.exclude(path) or !self.include(path))) continue;
            const change_type: FileChangeType = switch (raw.type) {
                .create => .ADDED,
                .update => .UPDATED,
                .delete => .DELETED,
            };
            if (self.watched_file and change_type == .DELETED) {
                self.delete_deadline = self.watcher.base.clock_ms + 100;
                continue;
            }
            if (self.delete_deadline != null) {
                self.delete_deadline = null;
                self.enqueue(path, .UPDATED);
            } else self.enqueue(path, change_type);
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

    fn watchNative(self: *Instance) !void {
        if (builtin.os.tag == .macos and (common.pathEqual(self.watch_path, "/Volumes", true) or files.isParent(self.watch_path, "/Volumes", true))) {
            self.watcher.on_log.fire(.{ .type = .@"error", .message = "[File Watcher (node.js)] Refusing to watch a possibly network-mounted path under /Volumes" }) catch {};
            return error.NetworkShare;
        }
        self.subscription = try self.watcher.lib.subscribe(self.watch_path, .{ .context = self, .call = subscriptionCallback }, .{ .recursive = false, .target_basename = if (self.watched_file) self.basename else null });
    }

    fn fail(self: *Instance) void {
        self.failed = true;
        self.watcher.base.requestFailed(self.request, self.watcher.base.clock_ms);
    }
};

pub const NodeJSWatcher = struct {
    allocator: Allocator,
    io: Io,
    lib: *plib.Lib,
    throttler: Throttler,
    owns_lib: bool = true,
    base: BaseWatcher,
    instances: std.array_list.Managed(*Instance),
    ignore_case: bool,
    verbose_logging: bool = false,

    on_change: Emitter([]const FileChange),
    on_log: Emitter(common.ILogMessage),

    const BaseWatcher = @import("../baseWatcher.zig").BaseWatcher;

    pub fn init(allocator: Allocator, io: Io, options: Options) !*NodeJSWatcher {
        // FSEvents watches directories only; non-recursive file requests keep
        // the kqueue backend on macOS.
        const force_kqueue = builtin.os.tag == .macos and build_options.fsevents;
        const lib = try plib.Lib.initWithBackend(allocator, io, force_kqueue);
        errdefer lib.deinit();
        return initWithLib(allocator, io, lib, options, true);
    }

    pub fn initWithLib(allocator: Allocator, io: Io, lib: *plib.Lib, options: Options, owns_lib: bool) !*NodeJSWatcher {
        const self = try allocator.create(NodeJSWatcher);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .lib = lib,
            .owns_lib = owns_lib,
            .throttler = .init(allocator, .{ .max_work_chunk_size = 100, .throttle_delay_ms = 200, .max_buffered_work = 10000 }, self, deliverChanges),
            .base = undefined,
            .instances = std.array_list.Managed(*Instance).init(allocator),
            .ignore_case = options.ignore_case,
            .on_change = Emitter([]const FileChange).init(allocator),
            .on_log = Emitter(common.ILogMessage).init(allocator),
        };
        self.base = BaseWatcher.init(
            allocator,
            io,
            self,
            startRequestCallback,
            stopRequestCallback,
            emitChangesCallback,
        );
        self.base.throttleStarts();
        return self;
    }

    pub fn deinit(self: *NodeJSWatcher) void {
        self.base.deinit();
        for (self.throttler.pending.items) |change| self.allocator.free(change.resource);
        self.throttler.deinit();
        for (self.instances.items) |instance| instance.deinit();
        self.instances.deinit();
        self.on_change.deinit();
        self.on_log.deinit();
        if (self.owns_lib) self.lib.deinit();
        self.allocator.destroy(self);
    }

    pub fn watch(self: *NodeJSWatcher, requests: []const WatchRequest) !void {
        var unique = std.array_list.Managed(WatchRequest).init(self.allocator);
        defer unique.deinit();
        for (requests) |req| {
            for (unique.items) |*other| {
                if (req.correlationId == other.correlationId and common.pathEqual(req.path, other.path, self.ignore_case)) {
                    other.* = req;
                    break;
                }
            } else try unique.append(req);
        }
        try self.base.watch(unique.items, nowMs(self.io));
    }

    pub fn stop(self: *NodeJSWatcher) void {
        for (self.throttler.pending.items) |change| self.allocator.free(change.resource);
        self.throttler.pending.clearRetainingCapacity();
        self.throttler.deadline_ms = null;
        self.base.stop();
        for (self.instances.items) |instance| instance.deinit();
        self.instances.clearRetainingCapacity();
    }

    pub fn setVerboseLogging(self: *NodeJSWatcher, enabled: bool) void {
        self.verbose_logging = enabled;
        self.base.verbose_logging = enabled;
    }

    pub fn isSuspended(self: *const NodeJSWatcher, request: *const WatchRequest) @import("../baseWatcher.zig").SuspensionState {
        return self.base.isSuspended(request);
    }

    pub fn poll(self: *NodeJSWatcher, now_ms: i64) !bool {
        self.base.clock_ms = now_ms;
        var worked = try self.lib.poll(now_ms);
        for (self.instances.items) |instance| {
            if (instance.delete_deadline) |deadline| {
                if (now_ms >= deadline) {
                    instance.delete_deadline = null;
                    const exists = if (Io.Dir.cwd().statFile(self.io, instance.request.path, .{})) |_| true else |_| false;
                    instance.enqueue(instance.request.path, if (exists) .UPDATED else .DELETED);
                }
            }
            worked = instance.aggregator.poll(now_ms) or worked;
        }
        worked = self.throttler.poll(now_ms) or worked;
        return try self.base.poll(now_ms) or worked;
    }

    pub fn nextTimeout(self: *const NodeJSWatcher, now_ms: i64) ?u32 {
        var result = common.minTimeout(self.base.nextTimeout(now_ms), self.lib.nextTimeout(now_ms));
        for (self.instances.items) |instance| {
            result = common.minTimeout(result, instance.aggregator.nextTimeout(now_ms));
            if (instance.delete_deadline) |deadline| result = common.minTimeout(result, @intCast(std.math.clamp(deadline - now_ms, 0, std.math.maxInt(u32))));
        }
        return common.minTimeout(result, self.throttler.nextTimeout(now_ms));
    }

    fn deliverChanges(self: *NodeJSWatcher, changes: []FileChange) void {
        defer for (changes) |change| self.allocator.free(change.resource);
        self.on_change.fire(changes) catch {};
    }

    fn startRequest(self: *NodeJSWatcher, request: *const WatchRequest) !void {
        for (self.instances.items) |instance| {
            if (sameRequest(instance.request, request)) return;
        }

        const stat = try Io.Dir.cwd().statFile(self.io, request.path, .{ .follow_symlinks = true });
        const real_path = try Io.Dir.cwd().realPathFileAlloc(self.io, request.path, self.allocator);
        defer self.allocator.free(real_path);
        const is_dir = stat.kind == .directory;
        const watch_path = if (is_dir)
            try self.allocator.dupe(u8, real_path)
        else
            try self.allocator.dupe(u8, std.fs.path.dirname(real_path) orelse real_path);
        errdefer self.allocator.free(watch_path);
        const basename = try self.allocator.dupe(u8, std.fs.path.basename(real_path));
        errdefer self.allocator.free(basename);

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
            .watch_path = watch_path,
            .basename = basename,
            .watched_file = !is_dir,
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

        instance.real_path = watch_path;
        if (!is_dir) if (self.base.recursive_watcher) |recursive| {
            instance.reused = try recursive.subscribe_path(recursive.context, request.path, .{ .context = instance, .callback = onRecursive });
        };
        errdefer if (instance.reused) |id| {
            const recursive = self.base.recursive_watcher.?;
            recursive.unsubscribe_path(recursive.context, id);
        };
        if (instance.reused == null) try instance.watchNative();
        errdefer if (instance.subscription) |sub| sub.unsubscribe();
        try self.instances.append(instance);
        if (instance.watched_file) {
            if (request.initial_version) |version| {
                const current = Io.Dir.cwd().statFile(self.io, request.path, .{ .follow_symlinks = true }) catch |err| {
                    if (err == error.FileNotFound) instance.enqueue(request.path, .DELETED);
                    return;
                };
                if (version.mtime == null) {
                    instance.enqueue(request.path, .ADDED);
                } else if (current.size != version.size or !std.meta.eql(current.mtime, version.mtime.?)) {
                    instance.enqueue(request.path, .UPDATED);
                }
            }
        }
        if (self.verbose_logging) self.on_log.fire(.{ .type = .trace, .message = "[File Watcher (node.js)] Started watching" }) catch {};
    }

    fn onRecursive(ctx: *anyopaque, failed: bool, change: ?FileChange) !void {
        const instance: *Instance = @ptrCast(@alignCast(ctx));
        if (failed) {
            instance.reused = null;
            instance.watchNative() catch instance.fail();
        } else if (change) |value| {
            if (value.cId != null or instance.request.correlationId != null) instance.enqueue(instance.request.path, value.type);
        }
    }

    fn stopRequest(self: *NodeJSWatcher, request: *const WatchRequest) void {
        var index: usize = 0;
        while (index < self.instances.items.len) : (index += 1) {
            const instance = self.instances.items[index];
            if (!sameRequest(instance.request, request)) continue;
            instance.stopped = true;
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
        } else {
            instance.watcher.on_log.fire(.{ .type = .warn, .message = message }) catch {};
            if (std.mem.indexOf(u8, message, "Buffer overflow") == null) instance.fail();
        }
    }
}

fn startRequestCallback(context: *anyopaque, request: *const WatchRequest) anyerror!void {
    const self: *NodeJSWatcher = @ptrCast(@alignCast(context));
    return self.startRequest(request);
}

fn stopRequestCallback(context: *anyopaque, request: *const WatchRequest) void {
    const self: *NodeJSWatcher = @ptrCast(@alignCast(context));
    self.stopRequest(request);
}

fn emitChangesCallback(context: *anyopaque, changes: []const FileChange) void {
    const self: *NodeJSWatcher = @ptrCast(@alignCast(context));
    self.on_change.fire(changes) catch {};
}

pub fn sameRequest(a: *const WatchRequest, b: *const WatchRequest) bool {
    return a.correlationId == b.correlationId and
        a.recursive == b.recursive and
        a.filter == b.filter and
        std.mem.eql(u8, a.path, b.path);
}

pub fn nowMs(io: Io) i64 {
    return timers.monotonicNowMs(io);
}

pub const FileContentsHandle = struct {
    allocator: Allocator,
    io: Io,
    watcher: *NodeJSWatcher,
    file: Io.File,
    buffer: []u8,
    position: u64 = 0,
    on_data_context: *anyopaque,
    on_data: *const fn (context: *anyopaque, chunk: []const u8) void,

    pub fn poll(self: *FileContentsHandle, now_ms: i64) !bool {
        return self.watcher.poll(now_ms);
    }

    pub fn deinit(self: *FileContentsHandle) void {
        self.watcher.deinit();
        self.file.close(self.io);
        self.allocator.free(self.buffer);
        self.allocator.destroy(self);
    }
};

/// Port of upstream `watchFileContents`: call `on_ready` once the watcher is
/// attached, then deliver appended file contents through `on_data`.
pub fn watchFileContents(
    allocator: Allocator,
    io: Io,
    path: []const u8,
    on_data_context: *anyopaque,
    on_data: *const fn (context: *anyopaque, chunk: []const u8) void,
    on_ready_context: *anyopaque,
    on_ready: *const fn (context: *anyopaque) void,
    buffer_size: usize,
) !*FileContentsHandle {
    const handle = try allocator.create(FileContentsHandle);
    errdefer allocator.destroy(handle);
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    errdefer file.close(io);
    const buffer = try allocator.alloc(u8, @max(buffer_size, 1));
    errdefer allocator.free(buffer);

    const watcher = try NodeJSWatcher.init(allocator, io, .{});
    errdefer watcher.deinit();

    handle.* = .{
        .allocator = allocator,
        .io = io,
        .watcher = watcher,
        .file = file,
        .buffer = buffer,
        .on_data_context = on_data_context,
        .on_data = on_data,
    };
    _ = try watcher.on_change.listen(handle, fileContentsOnChange);
    try watcher.watch(&.{.{ .path = path, .recursive = false }});
    on_ready(on_ready_context);
    return handle;
}

fn fileContentsOnChange(changes: []const FileChange, handle: *FileContentsHandle) !void {
    for (changes) |change| {
        if (change.type != .UPDATED) continue;
        while (true) {
            const read = try handle.file.readPositionalAll(handle.io, handle.buffer, handle.position);
            if (read == 0) break;
            handle.position += read;
            handle.on_data(handle.on_data_context, handle.buffer[0..read]);
        }
        return;
    }
}
