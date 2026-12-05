// Port of representative cases from
// `src/vs/platform/files/test/node/nodejsWatcher.test.ts`, adapted to the
// terminal's poll-driven inotify implementation.

const std = @import("std");
const files = @import("../../common/files.zig");
const nodejs_mod = @import("../../node/watcher/nodejs/nodejsWatcherLib.zig");

const Recorder = struct {
    changes: std.array_list.Managed(files.FileChange),

    fn onChange(changes: []const files.FileChange, self: *Recorder) !void {
        for (changes) |change| try self.changes.append(change);
    }
};

fn nowMs() i64 {
    return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
}

fn waitFor(allocator: std.mem.Allocator, io: std.Io, watcher: *nodejs_mod.NodeJSWatcher, recorder: *Recorder, count: usize) !void {
    const deadline = nowMs() + 3000;
    while (nowMs() < deadline and recorder.changes.items.len < count) {
        _ = try watcher.poll(nowMs());
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    _ = allocator;
}

test "nodejs watcher: file update and atomic save" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var file = try tmp.dir.createFile(io, "settings.json", .{});
    try file.writeStreamingAll(io, "{}");
    file.close(io);

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const path = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "settings.json" });
    defer allocator.free(path);

    var watcher = try nodejs_mod.NodeJSWatcher.init(allocator, io, .{});
    defer watcher.deinit();
    var recorder = Recorder{ .changes = std.array_list.Managed(files.FileChange).init(allocator) };
    defer recorder.changes.deinit();
    _ = try watcher.on_change.listen(&recorder, Recorder.onChange);

    try watcher.watch(&.{.{ .path = path, .recursive = false }});

    var write = try tmp.dir.createFile(io, "settings.json", .{ .truncate = true });
    try write.writeStreamingAll(io, "{\"a\":1}");
    write.close(io);
    try waitFor(allocator, io, watcher, &recorder, 1);
    try std.testing.expect(recorder.changes.items.len >= 1);

    // Delete and recreate, the atomic-save shape used by many editors.
    try tmp.dir.deleteFile(io, "settings.json");
    var recreated = try tmp.dir.createFile(io, "settings.json", .{});
    try recreated.writeStreamingAll(io, "{\"a\":2}");
    recreated.close(io);
    try waitFor(allocator, io, watcher, &recorder, 2);
    try std.testing.expect(recorder.changes.items.len >= 2);
}

test "nodejs watcher: folder events, correlation and filter" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = try allocator.dupe(u8, path_buffer[0..root_len]);
    defer allocator.free(root);

    var watcher = try nodejs_mod.NodeJSWatcher.init(allocator, io, .{});
    defer watcher.deinit();
    var recorder = Recorder{ .changes = std.array_list.Managed(files.FileChange).init(allocator) };
    defer recorder.changes.deinit();
    _ = try watcher.on_change.listen(&recorder, Recorder.onChange);

    try watcher.watch(&.{.{
        .path = root,
        .recursive = false,
        .correlationId = 42,
        .filter = files.FileChangeFilter.ADDED,
    }});

    var file = try tmp.dir.createFile(io, "created.txt", .{});
    file.close(io);
    try waitFor(allocator, io, watcher, &recorder, 1);
    try std.testing.expect(recorder.changes.items.len >= 1);
    try std.testing.expectEqual(@as(?u32, 42), recorder.changes.items[0].cId);
    try std.testing.expectEqual(files.FileChangeType.ADDED, recorder.changes.items[0].type);
}

test "nodejs watcher: missing file is suspended and resumes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const path = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "missing.json" });
    defer allocator.free(path);

    var watcher = try nodejs_mod.NodeJSWatcher.init(allocator, io, .{});
    defer watcher.deinit();
    watcher.base.suspended_polling_interval_ms = 25;

    var recorder = Recorder{ .changes = std.array_list.Managed(files.FileChange).init(allocator) };
    defer recorder.changes.deinit();
    _ = try watcher.on_change.listen(&recorder, Recorder.onChange);

    try watcher.watch(&.{.{ .path = path, .recursive = false }});
    try std.testing.expect(watcher.isSuspended(&.{ .path = path, .recursive = false }) == .suspended_polling);

    var created = try tmp.dir.createFile(io, "missing.json", .{});
    try created.writeStreamingAll(io, "{}");
    created.close(io);

    try waitFor(allocator, io, watcher, &recorder, 1);
    try std.testing.expect(recorder.changes.items.len >= 1);
    try std.testing.expectEqual(files.FileChangeType.ADDED, recorder.changes.items[0].type);
}

const ContentsRecorder = struct {
    allocator: std.mem.Allocator,
    data: std.ArrayList(u8),
    ready: bool = false,

    fn onData(ctx: *anyopaque, chunk: []const u8) void {
        const self: *ContentsRecorder = @ptrCast(@alignCast(ctx));
        self.data.appendSlice(self.allocator, chunk) catch {};
    }
    fn onReady(ctx: *anyopaque) void {
        const self: *ContentsRecorder = @ptrCast(@alignCast(ctx));
        self.ready = true;
    }
};

test "watchFileContents: delivers appended data" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "log.txt", .{});
    try file.writeStreamingAll(io, "one");
    file.close(io);

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const path = try std.fs.path.join(allocator, &.{ path_buffer[0..root_len], "log.txt" });
    defer allocator.free(path);

    var recorder = ContentsRecorder{ .allocator = allocator, .data = .empty };
    defer recorder.data.deinit(allocator);
    var handle = try nodejs_mod.watchFileContents(
        allocator,
        io,
        path,
        &recorder,
        ContentsRecorder.onData,
        &recorder,
        ContentsRecorder.onReady,
        8,
    );
    defer handle.deinit();
    try std.testing.expect(recorder.ready);

    var append = try tmp.dir.createFile(io, "log.txt", .{ .truncate = false });
    try append.writePositionalAll(io, "two", 3);
    append.close(io);

    const deadline = nowMs() + 3000;
    while (nowMs() < deadline and recorder.data.items.len < 6) {
        _ = try handle.poll(nowMs());
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
    try std.testing.expectEqualStrings("onetwo", recorder.data.items);
}

test "nodejs watcher follows file and folder symlinks and emits the requested paths" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // symlink creation requires an OS privilege
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/file", .data = "a" });
    try tmp.dir.symLink(io, "real", "folder", .{ .is_directory = true });
    try tmp.dir.symLink(io, "real/file", "alias", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const folder = try std.fs.path.join(a, &.{ root, "folder" });
    defer a.free(folder);
    const alias = try std.fs.path.join(a, &.{ root, "alias" });
    defer a.free(alias);
    const folder_child = try std.fs.path.join(a, &.{ folder, "file" });
    defer a.free(folder_child);
    const Probe = struct {
        file: []const u8,
        child: []const u8,
        saw_file: bool = false,
        saw_dir: bool = false,
        fn update(events: []const files.FileChange, self: *@This()) !void {
            for (events) |e| {
                if (std.mem.eql(u8, e.resource, self.file)) self.saw_file = true;
                if (std.mem.eql(u8, e.resource, self.child)) self.saw_dir = true;
            }
        }
    };
    var probe = Probe{ .file = alias, .child = folder_child };
    const w = try nodejs_mod.NodeJSWatcher.init(a, io, .{});
    defer w.deinit();
    _ = try w.on_change.listen(&probe, Probe.update);
    try w.watch(&.{ .{ .path = alias, .recursive = false }, .{ .path = folder, .recursive = false } });
    try tmp.dir.writeFile(io, .{ .sub_path = "real/file", .data = "after" });
    const deadline = nowMs() + 3000;
    while (nowMs() < deadline and !(probe.saw_dir and probe.saw_file)) {
        _ = try w.poll(nowMs());
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expect(probe.saw_dir and probe.saw_file);
}
