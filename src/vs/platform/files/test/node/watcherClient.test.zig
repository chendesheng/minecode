// Integration coverage for the async universal watcher client and the
// refcounted watch subset of `FileService`. The watcher runs on its worker
// thread, so `watch()` returns before the recursive scan completes; these
// tests exercise the queue handoff and the request refcounting.

const std = @import("std");
const files = @import("../../common/files.zig");
const client_mod = @import("../../node/watcher/watcherClient.zig");
const ProviderFileService = @import("../../common/fileService.zig").ProviderFileService;
const DiskFileSystemProvider = @import("../../node/diskFileSystemProvider.zig").DiskFileSystemProvider;

const Counter = struct {
    count: usize = 0,
    expected_uri: ?[]const u8 = null,

    fn onEvent(event: files.FileChangesEvent, self: *Counter) !void {
        if (self.expected_uri) |uri| {
            if (event.contains(uri, &.{.ADDED})) self.count += 1;
        } else self.count += event.changes.len;
    }

    fn onChange(changes: []const files.FileChange, self: *Counter) !void {
        self.count += changes.len;
    }
};

fn nowMs() i64 {
    return std.Io.Timestamp.now(std.testing.io, .real).toMilliseconds();
}

test "watcher client: deep changes arrive from the worker" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "deep/nested");
    var seed = try tmp.dir.createFile(io, "deep/nested/seed.txt", .{});
    seed.close(io);

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];

    var client = try client_mod.UniversalWatcherClient.init(allocator);
    defer client.deinit();

    var counter = Counter{};
    _ = try client.on_change.listen(&counter, Counter.onChange);

    try client.watch(&.{.{ .path = root, .recursive = true }});

    // Wait until the worker has applied the request; `watch()` only queues it.
    const ready_deadline = nowMs() + 3000;
    while (nowMs() < ready_deadline and !client.isReady()) {
        _ = client.poll();
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    counter.count = 0;

    var created = try tmp.dir.createFile(io, "deep/nested/changed.txt", .{});
    try created.writeStreamingAll(io, "changed");
    created.close(io);

    const deadline = nowMs() + 3000;
    while (nowMs() < deadline and counter.count == 0) {
        _ = client.poll();
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(counter.count > 0);
}

test "registered file service: identical requests share one watch" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];

    var disk = DiskFileSystemProvider.init(allocator, io);
    defer disk.deinit();
    var registry = ProviderFileService.init(allocator);
    defer registry.deinit();
    const service = registry.interface();
    const registration = try service.registerProvider("file", disk.interface());
    defer registration.dispose();
    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = root } };

    const first = try service.watch(uri, .{ .recursive = true });
    const second = try service.watch(uri, .{ .recursive = true });
    try std.testing.expectEqual(@as(usize, 1), disk.watches.items.len);

    const flat = try service.watch(uri, .{ .recursive = false, .includes = &.{.{ .string = "*.txt" }} });
    try std.testing.expectEqual(@as(usize, 2), disk.watches.items.len);
    first.dispose();
    try std.testing.expectEqual(@as(usize, 2), disk.watches.items.len);
    second.dispose();
    try std.testing.expectEqual(@as(usize, 1), disk.watches.items.len);
    flat.dispose();
    try std.testing.expectEqual(@as(usize, 0), disk.watches.items.len);
}

test "registered file service: changes reach the main-thread poll" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];

    var disk = DiskFileSystemProvider.init(allocator, io);
    defer disk.deinit();
    var registry = ProviderFileService.init(allocator);
    defer registry.deinit();
    const service = registry.interface();
    const registration = try service.registerProvider("file", disk.interface());
    defer registration.dispose();
    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = root } };

    const filename = "watched #%.txt";
    const child = try std.fs.path.join(allocator, &.{ root, filename });
    defer allocator.free(child);
    const encoded = try @import("../../../../base/common/stdUri.zig").encodedResource(allocator, .{ .scheme = "file", .path = .{ .raw = child } });
    defer allocator.free(encoded);
    var counter = Counter{ .expected_uri = encoded };
    _ = try service.on_did_files_change.listen(&counter, Counter.onEvent);
    const handle = try service.watch(uri, .{ .recursive = true });
    defer handle.dispose();

    const ready_deadline = nowMs() + 3000;
    while (nowMs() < ready_deadline and !disk.client.?.isReady()) {
        _ = disk.client.?.poll();
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    counter.count = 0;

    var created = try tmp.dir.createFile(io, filename, .{});
    try created.writeStreamingAll(io, "changed");
    created.close(io);

    const deadline = nowMs() + 3000;
    while (nowMs() < deadline and counter.count == 0) {
        _ = disk.client.?.poll();
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expect(counter.count > 0);
}

test "watcherClient: requestStop and DiskFileSystemProvider.beginStopWatcher are idempotent" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);

    var disk = DiskFileSystemProvider.init(allocator, io);
    defer disk.deinit();
    var registry = ProviderFileService.init(allocator);
    defer registry.deinit();
    const service = registry.interface();
    const registration = try service.registerProvider("file", disk.interface());
    defer registration.dispose();
    const uri: std.Uri = .{ .scheme = "file", .path = .{ .raw = root } };
    const handle = try service.watch(uri, .{ .recursive = true });

    disk.beginStopWatcher();
    disk.beginStopWatcher();
    // Disposing a watch after beginStopWatcher must not error or leak.
    handle.dispose();
    if (disk.client) |client| {
        client.requestStop();
        client.stop();
    }
}
