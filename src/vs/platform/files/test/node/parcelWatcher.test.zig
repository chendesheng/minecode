// Port of the active deduplication cases in
// `src/vs/platform/files/test/node/parcelWatcher.test.ts`, plus Linux/macOS
// integration coverage for the Zig parcel-watcher port.

const std = @import("std");
const common = @import("../../common/watcher.zig");
const parcel = @import("../../node/watcher/parcel/parcelWatcher.zig");
const universal_mod = @import("../../node/watcher/watcher.zig");
const files = @import("../../common/files.zig");

fn request(path: []const u8) common.WatchRequest {
    return .{ .path = path, .recursive = true };
}

test "parcel dedup: uncorrelated same-root keeps broad watcher" {
    const allocator = std.testing.allocator;
    const broad = request("/workspace");
    const narrow = common.WatchRequest{
        .path = "/workspace",
        .recursive = true,
        .includes = &.{.{ .string = "mcp/*.mjs" }},
    };
    inline for (.{ &[_]common.WatchRequest{ broad, narrow }, &[_]common.WatchRequest{ narrow, broad } }) |input| {
        var deduped = try parcel.deduplicateRequestList(allocator, std.testing.io, input, false);
        defer deduped.deinit();
        try std.testing.expectEqual(@as(usize, 1), deduped.requests.len);
        try std.testing.expectEqualStrings("/workspace", deduped.requests[0].path);
        try std.testing.expectEqual(@as(usize, 0), deduped.requests[0].includes.len);
    }
}

test "parcel dedup: same-root combines narrow includes and intersects excludes" {
    const allocator = std.testing.allocator;
    const first = common.WatchRequest{
        .path = "/workspace",
        .recursive = true,
        .excludes = &.{ "**/node_modules/**", "**/dist/**" },
        .includes = &.{.{ .string = "mcp/*.mjs" }},
    };
    const second = common.WatchRequest{
        .path = "/workspace",
        .recursive = true,
        .excludes = &.{"**/node_modules/**"},
        .includes = &.{.{ .string = ".custom/agents/*.md" }},
    };
    var deduped = try parcel.deduplicateRequestList(allocator, std.testing.io, &.{ first, second }, false);
    defer deduped.deinit();
    try std.testing.expectEqual(@as(usize, 1), deduped.requests.len);
    try std.testing.expectEqual(@as(usize, 2), deduped.requests[0].includes.len);
    try std.testing.expectEqual(@as(usize, 1), deduped.requests[0].excludes.len);
}

test "parcel dedup: different correlation ids stay separate" {
    const allocator = std.testing.allocator;
    const first = common.WatchRequest{ .path = "/workspace", .recursive = true, .correlationId = 1 };
    const second = common.WatchRequest{ .path = "/workspace", .recursive = true, .correlationId = 2 };
    var deduped = try parcel.deduplicateRequestList(allocator, std.testing.io, &.{ first, second }, false);
    defer deduped.deinit();
    try std.testing.expectEqual(@as(usize, 2), deduped.requests.len);
}

test "parcel dedup: child request of a watched parent is dropped" {
    const allocator = std.testing.allocator;
    const parent = request("/workspace");
    const child = request("/workspace/src");
    var deduped = try parcel.deduplicateRequestList(allocator, std.testing.io, &.{ parent, child }, false);
    defer deduped.deinit();
    try std.testing.expectEqual(@as(usize, 1), deduped.requests.len);
    try std.testing.expectEqualStrings("/workspace", deduped.requests[0].path);
}

test "universal watcher: recursive create/update/delete" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..root_len];

    var watcher = try universal_mod.UniversalWatcher.init(allocator, io);
    defer watcher.deinit();

    const Counter = struct {
        changes: std.array_list.Managed(files.FileChange),
        fn onChange(changes: []const files.FileChange, self: *@This()) !void {
            for (changes) |change| try self.changes.append(change);
        }
    };
    var counter = Counter{ .changes = std.array_list.Managed(files.FileChange).init(allocator) };
    defer counter.changes.deinit();
    _ = try watcher.on_change.listen(&counter, Counter.onChange);

    try watcher.watch(&.{.{ .path = root, .recursive = true }});

    var file = try tmp.dir.createFile(io, "a.txt", .{});
    try file.writeStreamingAll(io, "a");
    file.close(io);

    const deadline = nowMs() + 3000;
    while (nowMs() < deadline and counter.changes.items.len == 0) {
        _ = try watcher.poll(nowMs());
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(counter.changes.items.len > 0);
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
}

test "recursive polling preserves subscriptions, resumes missing children and reports the requested root" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir);
    const alias = if (@import("builtin").os.tag == .windows) "real" else blk: {
        try tmp.dir.symLink(io, "real", "alias", .{ .is_directory = true });
        break :blk "alias";
    };
    const root = try std.fs.path.join(a, &.{ dir, alias });
    defer a.free(root);
    const file = try std.fs.path.join(a, &.{ root, "child" });
    defer a.free(file);
    var w = try universal_mod.UniversalWatcher.init(a, io);
    defer w.deinit();
    const requests = [_]common.WatchRequest{
        .{ .path = root, .recursive = true, .pollingInterval = 25, .excludes = &.{"ignore"}, .correlationId = 1 },
        .{ .path = file, .recursive = false, .correlationId = 2 },
    };
    try w.watch(&requests);
    const instance = w.recursive.instances.items[0];
    const snapshot = try a.dupe(u8, instance.snapshot.?);
    defer a.free(snapshot);
    try std.testing.expectEqual(.suspended, w.isSuspended(&requests[1]));
    try w.watch(&requests);
    try std.testing.expectEqual(instance, w.recursive.instances.items[0]);
    const Probe = struct {
        file: []const u8,
        from_root: usize = 0,
        from_child: usize = 0,
        unexpected: bool = false,
        stats: bool = false,
        fn change(changes: []const files.FileChange, self: *@This()) !void {
            for (changes) |e| {
                if (!std.mem.eql(u8, e.resource, self.file)) self.unexpected = true;
                if (e.cId == 1) self.from_root += 1;
                if (e.cId == 2) self.from_child += 1;
            }
        }
        fn log(message: common.ILogMessage, self: *@This()) !void {
            if (std.mem.indexOf(u8, message.message, "I/O Handles Impact") != null) self.stats = true;
        }
    };
    var probe = Probe{ .file = file };
    _ = try w.on_change.listen(&probe, Probe.change);
    _ = try w.on_log.listen(&probe, Probe.log);
    w.setVerboseLogging(true);
    try std.testing.expect(probe.stats);
    try tmp.dir.writeFile(io, .{ .sub_path = "real/child", .data = "a" });
    try tmp.dir.writeFile(io, .{ .sub_path = "real/ignore", .data = "excluded" });
    const start = nowMs();
    for (1..15) |i| _ = try w.poll(start + @as(i64, @intCast(i)) * 25);
    try std.testing.expectEqual(@as(usize, 1), probe.from_root);
    try std.testing.expectEqual(@as(usize, 1), probe.from_child);
    try std.testing.expect(!probe.unexpected);
    try std.testing.expect(w.non_recursive.instances.items[0].reused != null);
    try tmp.dir.writeFile(io, .{ .sub_path = "real/child", .data = "updated" });
    for (15..32) |i| _ = try w.poll(start + @as(i64, @intCast(i)) * 25);
    try std.testing.expectEqual(@as(usize, 2), probe.from_child);
    try w.watch(requests[1..]);
    try std.testing.expectEqual(@as(?usize, null), w.non_recursive.instances.items[0].reused);
    try std.testing.expect(w.non_recursive.instances.items[0].subscription != null);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, snapshot, .{}));
}

test "recursive root deletion enters polling suspension and resumes on recreation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const root = try tmp.dir.realPathFileAlloc(io, "root", a);
    defer a.free(root);
    var w = try parcel.ParcelWatcher.init(a, io, .{});
    defer w.deinit();
    w.base.suspended_polling_interval_ms = 40;
    const req = common.WatchRequest{ .path = root, .recursive = true, .pollingInterval = 10 };
    try w.watch(&.{req});
    const Probe = struct {
        last: ?files.FileChangeType = null,
        fn update(events: []const files.FileChange, self: *@This()) !void {
            for (events) |e| self.last = e.type;
        }
    };
    var probe = Probe{};
    _ = try w.on_change.listen(&probe, Probe.update);
    try tmp.dir.deleteDir(io, "root");
    const start = nowMs();
    _ = try w.poll(start + 20);
    try std.testing.expectEqual(.suspended_polling, w.isSuspended(&req));
    try std.testing.expectEqual(files.FileChangeType.DELETED, probe.last.?);
    try w.watch(&.{req});
    try std.testing.expectEqual(.suspended_polling, w.isSuspended(&req));
    try tmp.dir.createDirPath(io, "root");
    _ = try w.poll(start + 100);
    try std.testing.expectEqual(files.FileChangeType.ADDED, probe.last.?);
    try std.testing.expectEqual(.active, w.isSuspended(&req));
}

test "native recursive watcher suspends on root deletion and restarts after recreation" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const root = try tmp.dir.realPathFileAlloc(io, "root", a);
    defer a.free(root);
    const watcher = try parcel.ParcelWatcher.init(a, io, .{});
    defer watcher.deinit();
    const req = request(root);
    try watcher.watch(&.{req});
    try tmp.dir.deleteDir(io, "root");
    const deadline = nowMs() + 5000;
    while (watcher.isSuspended(&req) == .active and nowMs() < deadline) {
        _ = try watcher.poll(nowMs());
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqual(.suspended_polling, watcher.isSuspended(&req));
    _ = try watcher.poll(nowMs() + 1000);
    try tmp.dir.createDirPath(io, "root");
    _ = try watcher.poll(nowMs() + 6000);
    try std.testing.expectEqual(.active, watcher.isSuspended(&req));
    try std.testing.expectEqual(@as(usize, 1), watcher.instances.items.len);
}
