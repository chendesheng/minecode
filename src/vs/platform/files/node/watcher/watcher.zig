// Port of `src/vs/platform/files/node/watcher/watcher.ts` and the manager
// shape of `nodejsWatcher.ts`.
//
// The terminal uses one in-process `UniversalWatcher`: recursive requests go
// to `ParcelWatcher`, non-recursive requests to `NodeJSWatcher`. On Linux and
// Windows both share one parcel-watcher backend. On macOS with the FSEvents
// backend the recursive side gets its own `Lib`, while non-recursive requests
// stay on kqueue because FSEvents only supports directories.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const common = @import("../../common/watcher.zig");
const files = @import("../../common/files.zig");
const WatchRequest = common.WatchRequest;
const FileChange = files.FileChange;
const event = @import("../../../../base/common/event.zig");
const Emitter = event.Emitter;
const plib = @import("parcel/watcherLib/root.zig");
const parcel_mod = @import("parcel/parcelWatcher.zig");
const ParcelWatcher = parcel_mod.ParcelWatcher;
const nodejs_mod = @import("nodejs/nodejsWatcherLib.zig");
const NodeJSWatcher = nodejs_mod.NodeJSWatcher;

pub const UniversalWatcher = struct {
    allocator: Allocator,
    io: Io,
    recursive_lib: *plib.Lib,
    non_recursive_lib: *plib.Lib,
    recursive: *ParcelWatcher,
    non_recursive: *NodeJSWatcher,

    requests: ?*common.OwnedRequests = null,
    on_change: Emitter([]const FileChange),
    on_log: Emitter(common.ILogMessage),
    on_error: Emitter(common.IWatcherErrorEvent),

    pub fn init(allocator: Allocator, io: Io) !*UniversalWatcher {
        const self = try allocator.create(UniversalWatcher);
        errdefer allocator.destroy(self);

        const recursive_lib = try plib.Lib.init(allocator, io);
        errdefer recursive_lib.deinit();
        const split_backends = builtin.os.tag == .macos and build_options.fsevents;
        const non_recursive_lib = if (split_backends)
            try plib.Lib.initWithBackend(allocator, io, true)
        else
            recursive_lib;
        errdefer if (split_backends) non_recursive_lib.deinit();
        const recursive = try ParcelWatcher.initWithLib(allocator, io, recursive_lib, .{}, false);
        errdefer recursive.deinit();
        const non_recursive = try NodeJSWatcher.initWithLib(allocator, io, non_recursive_lib, .{}, false);
        errdefer non_recursive.deinit();

        non_recursive.base.recursive_watcher = recursive.asSubscribable();
        self.* = .{
            .allocator = allocator,
            .io = io,
            .recursive_lib = recursive_lib,
            .non_recursive_lib = non_recursive_lib,
            .recursive = recursive,
            .non_recursive = non_recursive,
            .on_change = Emitter([]const FileChange).init(allocator),
            .on_log = Emitter(common.ILogMessage).init(allocator),
            .on_error = Emitter(common.IWatcherErrorEvent).init(allocator),
        };

        _ = try recursive.on_change.listen(self, forwardChange);
        _ = try recursive.on_log.listen(self, forwardLog);
        _ = try recursive.on_error.listen(self, forwardError);
        _ = try non_recursive.on_change.listen(self, forwardChange);
        _ = try non_recursive.on_log.listen(self, forwardLog);
        return self;
    }

    pub fn deinit(self: *UniversalWatcher) void {
        if (self.requests) |owned| owned.deinit();
        self.non_recursive.deinit();
        self.recursive.deinit();
        self.on_change.deinit();
        self.on_log.deinit();
        self.on_error.deinit();
        if (self.non_recursive_lib != self.recursive_lib) self.non_recursive_lib.deinit();
        self.recursive_lib.deinit();
        self.allocator.destroy(self);
    }

    pub fn watch(self: *UniversalWatcher, requests: []const WatchRequest) !void {
        var recursive: std.ArrayList(WatchRequest) = .empty;
        defer recursive.deinit(self.allocator);
        var non_recursive: std.ArrayList(WatchRequest) = .empty;
        defer non_recursive.deinit(self.allocator);

        for (requests) |request| {
            if (request.recursive) {
                try recursive.append(self.allocator, request);
            } else {
                try non_recursive.append(self.allocator, request);
            }
        }

        const owned = try common.copyRequests(self.allocator, requests);
        if (self.requests) |previous| previous.deinit();
        self.requests = owned;
        self.recursive.base.failure_count = 0;
        const first = self.recursive.watch(recursive.items);
        self.non_recursive.watch(non_recursive.items) catch |err| {
            try first;
            return err;
        };
        try first;
    }

    pub fn stop(self: *UniversalWatcher) void {
        if (self.requests) |owned| owned.deinit();
        self.requests = null;
        self.non_recursive.stop();
        self.recursive.stop();
    }

    pub fn setVerboseLogging(self: *UniversalWatcher, enabled: bool) void {
        if (enabled) if (self.requests) |owned| {
            if (owned.requests.len > 0) {
                const text = @import("watcherStats.zig").computeStats(self.allocator, owned.requests, self.recursive.base.failure_count, self.recursive, self.non_recursive) catch null;
                if (text) |message| {
                    defer self.allocator.free(message);
                    self.log(.{ .type = .trace, .message = message });
                }
            }
        };
        self.recursive.setVerboseLogging(enabled);
        self.non_recursive.setVerboseLogging(enabled);
    }

    pub fn setCancelFlag(self: *UniversalWatcher, flag: ?*std.atomic.Value(bool)) void {
        self.recursive_lib.setCancelFlag(flag);
        if (self.non_recursive_lib != self.recursive_lib) self.non_recursive_lib.setCancelFlag(flag);
    }

    pub fn poll(self: *UniversalWatcher, now_ms: i64) !bool {
        self.non_recursive.base.clock_ms = now_ms;
        self.recursive.base.clock_ms = now_ms;
        var changed = false;
        if (try self.non_recursive.poll(now_ms)) changed = true;
        if (try self.recursive.poll(now_ms)) changed = true;
        return changed;
    }

    pub fn nextTimeout(self: *const UniversalWatcher, now_ms: i64) ?u32 {
        return common.minTimeout(self.recursive.nextTimeout(now_ms), self.non_recursive.nextTimeout(now_ms));
    }

    pub fn waitHandle(self: *const UniversalWatcher) plib.WaitHandle {
        return self.non_recursive_lib.waitHandle();
    }

    pub fn isSuspended(self: *const UniversalWatcher, request: *const WatchRequest) @import("baseWatcher.zig").SuspensionState {
        return if (request.recursive)
            self.recursive.isSuspended(request)
        else
            self.non_recursive.isSuspended(request);
    }

    pub fn log(self: *UniversalWatcher, message: common.ILogMessage) void {
        self.on_log.fire(message) catch {};
    }
};

fn forwardChange(changes: []const FileChange, self: *UniversalWatcher) !void {
    try self.on_change.fire(changes);
}

fn forwardLog(message: common.ILogMessage, self: *UniversalWatcher) !void {
    try self.on_log.fire(message);
}

fn forwardError(error_event: common.IWatcherErrorEvent, self: *UniversalWatcher) !void {
    try self.on_error.fire(error_event);
}
