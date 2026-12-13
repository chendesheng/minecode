// Port of `src/vs/platform/files/node/watcher/watcherStats.ts`.
//
// Formatting and counts follow upstream: request totals, suspended/polling
// counts, watcher totals and the per-request details. The terminal prints this
// through the watcher log when verbose logging is enabled.

const std = @import("std");
const support_sort = @import("../../../../../support/sort.zig");
const Allocator = std.mem.Allocator;
const common = @import("../../common/watcher.zig");
const WatchRequest = common.WatchRequest;
const base_mod = @import("baseWatcher.zig");
const parcel_mod = @import("parcel/parcelWatcher.zig");
const ParcelWatcher = parcel_mod.ParcelWatcher;
const nodejs_mod = @import("nodejs/nodejsWatcherLib.zig");
const NodeJSWatcher = nodejs_mod.NodeJSWatcher;

pub fn computeStats(
    allocator: Allocator,
    requests: []const WatchRequest,
    failed_recursive_requests: usize,
    recursive: *const ParcelWatcher,
    non_recursive: *const NodeJSWatcher,
) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    defer output.deinit();
    const writer = &output.writer;

    const sorted = try allocator.dupe(WatchRequest, requests);
    defer allocator.free(sorted);
    support_sort.stable(WatchRequest, sorted, {}, struct {
        fn less(_: void, a: WatchRequest, b: WatchRequest) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.less);
    var recursive_polling: usize = 0;
    var non_recursive_polling: usize = 0;
    var recursive_total: usize = 0;
    var recursive_suspended: usize = 0;
    var non_recursive_total: usize = 0;
    var non_recursive_suspended: usize = 0;

    for (sorted) |request| {
        if (request.recursive) {
            recursive_total += 1;
            if (recursive.isSuspended(&request) == .suspended_polling) recursive_polling += 1;
            if (recursive.isSuspended(&request) != .active) recursive_suspended += 1;
        } else {
            non_recursive_total += 1;
            if (non_recursive.isSuspended(&request) == .suspended_polling) non_recursive_polling += 1;
            if (non_recursive.isSuspended(&request) != .active) non_recursive_suspended += 1;
        }
    }

    var recursive_active: usize = 0;
    var recursive_failed: usize = 0;
    var recursive_stopped: usize = 0;
    for (recursive.instances.items) |instance| {
        if (!instance.failed and !instance.stopped) recursive_active += 1;
        if (instance.failed) recursive_failed += 1;
        if (instance.stopped) recursive_stopped += 1;
    }

    var reused: usize = 0;
    var non_recursive_active: usize = 0;
    var non_recursive_failed: usize = 0;
    for (non_recursive.instances.items) |instance| {
        if (instance.reused != null) reused += 1 else if (!instance.failed) non_recursive_active += 1;
        if (instance.failed) non_recursive_failed += 1;
    }

    try writer.print(
        \\[File Watcher] request stats:
        \\
        \\[Summary]
        \\- Recursive Requests:     total: {d}, suspended: {d}, polling: {d}, failed: {d}
        \\- Non-Recursive Requests: total: {d}, suspended: {d}, polling: {d}
        \\- Recursive Watchers:     total: {d}, active: {d}, failed: {d}, stopped: {d}
        \\- Non-Recursive Watchers: total: {d}, active: {d}, failed: {d}, reusing: {d}
        \\- I/O Handles Impact:     total: {d}
        \\
    , .{
        recursive_total,      recursive_suspended,     recursive_polling,     failed_recursive_requests,
        non_recursive_total,  non_recursive_suspended, non_recursive_polling, recursive.instances.items.len,
        recursive_active,     recursive_failed,        recursive_stopped,     non_recursive.instances.items.len,
        non_recursive_active, non_recursive_failed,    reused,                recursive_polling + non_recursive_polling + recursive_active + non_recursive_active,
    });

    try writer.writeAll("\n[Recursive Requests]\n");
    for (sorted) |request| {
        if (!request.recursive) continue;
        try writeRequest(writer, &request, recursive.isSuspended(&request));
    }
    try writer.writeAll("\n[Non-Recursive Requests]\n");
    for (sorted) |request| {
        if (request.recursive) continue;
        try writeRequest(writer, &request, non_recursive.isSuspended(&request));
    }
    inline for (.{ recursive, non_recursive }, .{ true, false }) |watcher, is_recursive| {
        try writer.writeAll(if (is_recursive) "\n[Recursive Watchers]\n" else "\n[Non-Recursive Watchers]\n");
        const Instance = @TypeOf(watcher.instances.items[0]);
        const ordered = try allocator.dupe(Instance, watcher.instances.items);
        defer allocator.free(ordered);
        support_sort.stable(Instance, ordered, {}, struct {
            fn less(_: void, a: Instance, b: Instance) bool {
                return std.mem.lessThan(u8, a.request.path, b.request.path);
            }
        }.less);
        for (ordered) |instance| {
            if (instance.failed) try writer.writeAll(" [FAILED]");
            if (!is_recursive and instance.reused != null) try writer.writeAll(" [REUSING]");
            try writeRequest(writer, instance.request, watcher.isSuspended(instance.request));
        }
    }
    return try output.toOwnedSlice();
}

fn writeRequest(
    writer: *std.Io.Writer,
    request: *const WatchRequest,
    state: base_mod.SuspensionState,
) !void {
    const decoration = switch (state) {
        .active => "",
        .suspended => " [SUSPENDED]",
        .suspended_polling => " [SUSPENDED <polling>]",
    };
    try writer.print(" {s}{s} (excludes: {d}, includes: {d}, filter: {s}, correlationId: {?d})\n", .{
        request.path,
        decoration,
        request.excludes.len,
        request.includes.len,
        common.requestFilterToString(request.filter),
        request.correlationId,
    });
}
