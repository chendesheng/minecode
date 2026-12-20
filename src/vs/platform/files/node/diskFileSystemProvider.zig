// Terminal port of the disk provider in
// `src/vs/platform/files/node/diskFileSystemProvider.ts`.
//
// Terminal adaptation: resources are absolute path strings. Path operations
// invoked from a window fiber await detached DiskFileService work; provider
// state and events stay on the window. Standalone and legacy fd callers retain
// their synchronous contract. Native Git restores report the changed paths
// through the same provider event as watcher batches and native writes.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const files = @import("../common/files.zig");
const dispatch = @import("../../../base/common/windowDispatch.zig");
const disk_service_mod = @import("../common/fileService.zig");
const DiskFileService = disk_service_mod.DiskFileService;
const FileType = files.FileType;
const IStat = files.IStat;
const DirectoryEntry = files.DirectoryEntry;
const FileSystemProviderCapabilities = files.FileSystemProviderCapabilities;
const FileSystemProviderError = files.FileSystemProviderError;
const IFileChange = files.IFileChange;
const IFileChangeListener = files.IFileChangeListener;
const IFileDeleteOptions = files.IFileDeleteOptions;
const IFileOverwriteOptions = files.IFileOverwriteOptions;
const IFileWriteOptions = files.IFileWriteOptions;
const IFileOpenOptions = files.IFileOpenOptions;
const client_mod = @import("watcher/watcherClient.zig");
const watcher = @import("../common/watcher.zig");
const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;
const Emitter = @import("../../../base/common/event.zig").Emitter;
const IWatchOptions = files.IWatchOptions;
const IFileSystemProvider = files.IFileSystemProvider;

pub const DiskFileSystemProvider = struct {
    allocator: Allocator,
    io: Io,
    window: ?*dispatch.Queue = null,
    files: DiskFileService,
    fds: std.AutoHashMap(u32, Fd),
    next_fd: u32 = 0,
    listeners: std.ArrayList(IFileChangeListener),
    client: ?*client_mod.UniversalWatcherClient = null,
    watcher_stopping: bool = false,
    refresh_task: dispatch.Task = .{},
    watches: std.ArrayList(*WatchEntry) = .empty,
    on_did_watch_error: Emitter([]const u8),
    /// Names returned by the most recent `readdir`; valid until the next call.
    names_arena: std.heap.ArenaAllocator,

    const WatchEntry = struct {
        provider: *DiskFileSystemProvider,
        owned: *watcher.OwnedRequests,

        fn dispose(self: *WatchEntry) void {
            const provider = self.provider;
            const index = std.mem.indexOfScalar(*WatchEntry, provider.watches.items, self) orelse return;
            _ = provider.watches.orderedRemove(index);
            self.owned.deinit();
            provider.allocator.destroy(self);
            provider.refreshWatchers() catch |err| provider.on_did_watch_error.fire(@errorName(err)) catch {};
        }
    };

    const Fd = struct {
        file: Io.File,
        resource: []u8,
        append: bool,
        write: bool,
    };

    pub fn init(allocator: Allocator, io: Io) DiskFileSystemProvider {
        return .{
            .allocator = allocator,
            .io = io,
            .files = DiskFileService.init(allocator, io),
            .fds = std.AutoHashMap(u32, Fd).init(allocator),
            .listeners = .empty,
            .on_did_watch_error = .init(allocator),
            .names_arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    /// Signals the native watcher thread to stop without blocking. Pair with
    /// `deinit()` to join it.
    pub fn beginStopWatcher(self: *DiskFileSystemProvider) void {
        self.watcher_stopping = true;
        self.refresh_task.cancel();
        if (self.client) |client| client.requestStop();
    }

    pub fn deinit(self: *DiskFileSystemProvider) void {
        var iterator = self.fds.valueIterator();
        while (iterator.next()) |fd| {
            fd.file.close(self.io);
            self.allocator.free(fd.resource);
        }
        self.fds.deinit();
        self.listeners.deinit(self.allocator);
        self.refresh_task.cancel();
        if (self.client) |client| client.deinit();
        for (self.watches.items) |entry| {
            entry.owned.deinit();
            self.allocator.destroy(entry);
        }
        self.watches.deinit(self.allocator);
        self.on_did_watch_error.deinit();
        self.names_arena.deinit();
        self.files.deinit();
    }

    pub fn attachWindow(self: *DiskFileSystemProvider, window: *dispatch.Queue) void {
        const pending = self.refresh_task.at != null;
        self.refresh_task.cancel();
        self.window = window;
        self.refresh_task = .{ .queue = window, .context = self, .run = refreshOnWindow };
        if (pending) self.refresh_task.post();
        if (self.client) |client| client.attachWindow(window);
    }

    /// Only the copied allocator, backing Io and operation arguments enter the
    /// worker. In particular its temporary service has no window listeners.
    fn diskCall(self: *DiskFileSystemProvider, comptime operation: anytype, args: anytype) @typeInfo(@TypeOf(operation)).@"fn".return_type.? {
        const Result = @typeInfo(@TypeOf(operation)).@"fn".return_type.?;
        const Runner = struct {
            fn run(a: Allocator, io: Io, captured: @TypeOf(args)) Result {
                var disk = DiskFileService.init(a, io);
                defer disk.deinit();
                return @call(.auto, operation, .{&disk} ++ captured);
            }
        };
        if (self.window) |window| {
            if (@import("ui").WorkerIo.inFiber(window.io))
                return dispatch.workerCall(window.io, Runner.run, .{ self.allocator, self.io, args });
        }
        return Runner.run(self.allocator, self.io, args);
    }

    pub fn interface(self: *DiskFileSystemProvider) IFileSystemProvider {
        return .{
            .context = self,
            .capabilities = capabilitiesFn,
            .stat = statFn,
            .mkdir = mkdirFn,
            .readdir = readdirFn,
            .delete = deleteFn,
            .rename = renameFn,
            .read_file = readFileFn,
            .write_file = writeFileFn,
            .open = openFn,
            .close = closeFn,
            .read = readFn,
            .write = writeFn,
            .watch = watchFn,
            .on_did_watch_error = &self.on_did_watch_error,
            .add_change_listener = addChangeListenerFn,
            .remove_change_listener = removeChangeListenerFn,
        };
    }

    pub fn capabilities(_: *const DiskFileSystemProvider) u32 {
        return FileSystemProviderCapabilities.FileReadWrite |
            FileSystemProviderCapabilities.FileOpenReadWriteClose |
            FileSystemProviderCapabilities.FileFolderCopy |
            FileSystemProviderCapabilities.FileAppend |
            (if (@import("builtin").os.tag == .linux) FileSystemProviderCapabilities.PathCaseSensitive else 0);
    }

    pub fn stat(self: *DiskFileSystemProvider, resource: []const u8) FileSystemProviderError!IStat {
        const info = self.diskCall(DiskFileService.stat, .{resource}) catch |err| return mapError(err);
        return .{
            .type = info.type,
            .size = info.size,
            .mtime = @intCast(info.mtime),
            .ctime = @intCast(info.ctime),
        };
    }

    pub fn mkdir(self: *DiskFileSystemProvider, resource: []const u8) FileSystemProviderError!void {
        self.diskCall(DiskFileService.createDirectory, .{resource}) catch |err| return mapError(err);
        self.emitFileChanges(&.{.{ .type = .ADDED, .resource = resource }});
    }

    pub fn readdir(self: *DiskFileSystemProvider, resource: []const u8) FileSystemProviderError![]DirectoryEntry {
        const service_entries = self.diskCall(DiskFileService.readDirectory, .{ resource, self.allocator }) catch |err| return mapError(err);
        defer DiskFileService.freeDirectory(self.allocator, service_entries);
        // Only replace the borrowed-name arena after the detached read has
        // returned. Its immediate consumer copies the names before yielding.
        _ = self.names_arena.reset(.retain_capacity);
        const names_allocator = self.names_arena.allocator();

        const result = try self.allocator.alloc(DirectoryEntry, service_entries.len);
        errdefer self.allocator.free(result);
        for (service_entries, 0..) |entry, index| {
            result[index] = .{
                .name = try names_allocator.dupe(u8, entry.name),
                .type = entry.type,
            };
        }
        return result;
    }

    pub fn readFile(self: *DiskFileSystemProvider, resource: []const u8) FileSystemProviderError![]u8 {
        const data = self.diskCall(DiskFileService.readFile, .{resource}) catch |err| return mapError(err);
        return data.bytes;
    }

    pub fn writeFile(self: *DiskFileSystemProvider, resource: []const u8, content: []const u8, options: IFileWriteOptions) FileSystemProviderError!void {
        const existed = self.diskCall(writeFileDetached, .{ resource, content, options }) catch |err| return mapError(err);
        self.emitFileChanges(&.{.{ .type = if (existed) .UPDATED else .ADDED, .resource = resource }});
    }

    fn writeFileDetached(disk: *DiskFileService, resource: []const u8, content: []const u8, options: IFileWriteOptions) !bool {
        const exists = disk.exists(resource);
        if (!exists and !options.create) return error.FileNotFound;
        if (exists and options.create and !options.overwrite) return error.FileExists;
        if (options.append) {
            // std.Io does not yet expose append-open; write at the end.
            const file = if (options.create)
                try Io.Dir.cwd().createFile(disk.io, resource, .{ .truncate = false, .exclusive = !options.overwrite })
            else
                try Io.Dir.cwd().openFile(disk.io, resource, .{ .mode = .write_only });
            defer file.close(disk.io);
            // Only the ending offset is needed. On Windows querying full
            // metadata requires access not granted by a write-only handle;
            // FileStandardInformation (length) works without read access.
            const end = try file.length(disk.io);
            try file.writePositionalAll(disk.io, content, end);
        } else {
            try disk.writeFile(resource, .{ .bytes = @constCast(content) });
        }
        return exists;
    }

    pub fn delete(self: *DiskFileSystemProvider, resource: []const u8, options: IFileDeleteOptions) FileSystemProviderError!void {
        self.diskCall(DiskFileService.delete, .{ resource, options.recursive }) catch |err| return mapError(err);
        self.emitFileChanges(&.{.{ .type = .DELETED, .resource = resource }});
    }

    pub fn rename(self: *DiskFileSystemProvider, from: []const u8, to: []const u8, options: IFileOverwriteOptions) FileSystemProviderError!void {
        self.diskCall(renameDetached, .{ from, to, options }) catch |err| return mapError(err);
        self.emitFileChanges(&.{
            .{ .type = .DELETED, .resource = from },
            .{ .type = .ADDED, .resource = to },
        });
    }

    pub fn copy(self: *DiskFileSystemProvider, from: []const u8, to: []const u8, options: IFileOverwriteOptions) FileSystemProviderError!void {
        self.diskCall(copyDetached, .{ from, to, options }) catch |err| return mapError(err);
        self.emitFileChanges(&.{.{ .type = .ADDED, .resource = to }});
    }

    fn renameDetached(disk: *DiskFileService, from: []const u8, to: []const u8, options: IFileOverwriteOptions) !void {
        if (!options.overwrite and disk.exists(to)) return error.FileExists;
        try disk.rename(from, to);
    }

    fn copyDetached(disk: *DiskFileService, from: []const u8, to: []const u8, options: IFileOverwriteOptions) !void {
        if (!options.overwrite and disk.exists(to)) return error.FileExists;
        try disk.copy(from, to);
    }

    pub fn open(self: *DiskFileSystemProvider, resource: []const u8, options: IFileOpenOptions) FileSystemProviderError!u32 {
        const exists = self.files.exists(resource);
        if (!exists and !options.create) return error.FileNotFound;
        if (exists and options.create and !options.overwrite) return error.FileExists;
        if (!exists) {
            self.files.writeFile(resource, .{ .bytes = @constCast(&.{}) }) catch |err| return mapError(err);
            self.emitFileChanges(&.{.{ .type = .ADDED, .resource = resource }});
        }
        const file = Io.Dir.cwd().openFile(self.io, resource, .{ .mode = .read_write }) catch |err| return mapError(err);
        const fd = self.next_fd;
        self.next_fd += 1;
        self.fds.put(fd, .{
            .file = file,
            .resource = try self.allocator.dupe(u8, resource),
            .append = options.append,
            .write = options.create or options.append,
        }) catch return error.OutOfMemory;
        return fd;
    }

    pub fn close(self: *DiskFileSystemProvider, fd: u32) FileSystemProviderError!void {
        const info = self.fds.fetchRemove(fd) orelse return error.Unavailable;
        info.value.file.close(self.io);
        if (info.value.write) self.emitFileChanges(&.{.{ .type = .UPDATED, .resource = info.value.resource }});
        self.allocator.free(info.value.resource);
    }

    pub fn read(self: *DiskFileSystemProvider, fd: u32, position: usize, data: []u8, offset: usize, length: usize) FileSystemProviderError!usize {
        const info = self.fds.get(fd) orelse return error.Unavailable;
        if (offset + length > data.len) return error.Unknown;
        const count = Io.File.readPositional(info.file, self.io, &.{data[offset .. offset + length]}, position) catch |err| return mapError(err);
        return count;
    }

    pub fn write(self: *DiskFileSystemProvider, fd: u32, position: usize, data: []const u8, offset: usize, length: usize) FileSystemProviderError!usize {
        const info = self.fds.get(fd) orelse return error.Unavailable;
        if (offset + length > data.len) return error.Unknown;
        const write_position = if (info.append) blk: {
            const file_stat = info.file.stat(self.io) catch |err| return mapError(err);
            break :blk file_stat.size;
        } else position;
        Io.File.writePositionalAll(info.file, self.io, data[offset .. offset + length], write_position) catch |err| return mapError(err);
        return length;
    }

    pub fn watch(self: *DiskFileSystemProvider, resource: []const u8, options: IWatchOptions) !IDisposable {
        if (self.client == null) {
            const client = try client_mod.UniversalWatcherClient.init(self.allocator);
            errdefer client.deinit();
            _ = try client.on_change.listen(self, onWatcherChanges);
            _ = try client.on_log.listen(self, onWatcherLog);
            if (self.window) |window| client.attachWindow(window);
            self.client = client;
        }
        const owned = try watcher.copyRequests(self.allocator, &.{.{
            .path = resource,
            .recursive = options.recursive,
            .initial_version = options.initial_version,
            .excludes = options.excludes,
            .includes = options.includes,
            .filter = options.filter,
            .correlationId = options.correlation_id,
        }});
        errdefer owned.deinit();
        const entry = try self.allocator.create(WatchEntry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .provider = self, .owned = owned };
        try self.watches.append(self.allocator, entry);
        errdefer _ = self.watches.pop();
        try self.refreshWatchers();
        return .from(WatchEntry, entry, WatchEntry.dispose);
    }

    fn refreshWatchers(self: *DiskFileSystemProvider) !void {
        if (self.watcher_stopping) return;
        if (self.window) |window| {
            // AbstractDiskFileSystemProvider batches each turn, with a longer
            // delay while a large set of requests is still changing.
            const delay: i64 = if (self.watches.items.len > 200) 500 else 0;
            const now = @import("../../../base/common/timeCompat.zig").milliTimestamp(window.workerIo());
            self.refresh_task.schedule(now + delay);
        } else try self.doRefreshWatchers();
    }

    fn refreshOnWindow(context: *anyopaque, _: i64, _: bool) bool {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        self.doRefreshWatchers() catch |err| self.on_did_watch_error.fire(@errorName(err)) catch {};
        return true;
    }

    pub fn isWatchReady(self: *DiskFileSystemProvider) bool {
        return self.refresh_task.at == null and self.client != null and self.client.?.isReady();
    }

    fn doRefreshWatchers(self: *DiskFileSystemProvider) !void {
        const requests = try self.allocator.alloc(watcher.WatchRequest, self.watches.items.len);
        defer self.allocator.free(requests);
        for (self.watches.items, requests) |entry, *request| request.* = entry.owned.requests[0];
        try self.client.?.watch(requests);
    }

    fn onWatcherChanges(changes: []const IFileChange, self: *DiskFileSystemProvider) !void {
        self.emitFileChanges(changes);
    }

    fn onWatcherLog(message: watcher.ILogMessage, self: *DiskFileSystemProvider) !void {
        const log = std.log.scoped(.file_watcher);
        switch (message.type) {
            .trace, .debug => log.debug("{s}", .{message.message}),
            .info => log.info("{s}", .{message.message}),
            .warn => log.warn("{s}", .{message.message}),
            .@"error" => {
                try self.on_did_watch_error.fire(message.message);
                log.err("{s}", .{message.message});
            },
        }
    }

    pub fn addChangeListener(self: *DiskFileSystemProvider, listener: IFileChangeListener) void {
        self.listeners.append(self.allocator, listener) catch {};
    }

    pub fn removeChangeListener(self: *DiskFileSystemProvider, listener: IFileChangeListener) void {
        var index: usize = 0;
        while (index < self.listeners.items.len) : (index += 1) {
            const current = self.listeners.items[index];
            if (current.context == listener.context and current.callback == listener.callback) {
                _ = self.listeners.orderedRemove(index);
                return;
            }
        }
    }

    /// Native tools can modify files outside the provider. Publish those
    /// changes through the same event as watcher notifications.
    pub fn externalChanges(self: *DiskFileSystemProvider) IFileChangeListener {
        return .{ .context = self, .callback = onExternalChanges };
    }

    fn onExternalChanges(context: *anyopaque, changes: []const IFileChange) void {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        self.emitFileChanges(changes);
    }

    /// Borrow native paths for the duration of the synchronous change event.
    pub fn emitFileChanges(self: *DiskFileSystemProvider, changes: []const IFileChange) void {
        for (self.listeners.items) |listener| listener.callback(listener.context, changes);
    }

    fn mapError(err: anyerror) FileSystemProviderError {
        return switch (err) {
            error.FileNotFound => error.FileNotFound,
            error.PathAlreadyExists, error.FileExists => error.FileExists,
            error.IsDir => error.FileIsADirectory,
            error.NotDir => error.FileNotADirectory,
            error.AccessDenied => error.NoPermissions,
            error.OutOfMemory => error.OutOfMemory,
            else => error.Unknown,
        };
    }

    // --- interface adapters

    fn capabilitiesFn(context: *anyopaque) u32 {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.capabilities();
    }
    fn statFn(context: *anyopaque, resource: []const u8) FileSystemProviderError!IStat {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.stat(resource);
    }
    fn mkdirFn(context: *anyopaque, resource: []const u8) FileSystemProviderError!void {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.mkdir(resource);
    }
    fn readdirFn(context: *anyopaque, resource: []const u8) FileSystemProviderError![]DirectoryEntry {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.readdir(resource);
    }
    fn deleteFn(context: *anyopaque, resource: []const u8, options: IFileDeleteOptions) FileSystemProviderError!void {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.delete(resource, options);
    }
    fn renameFn(context: *anyopaque, from: []const u8, to: []const u8, options: IFileOverwriteOptions) FileSystemProviderError!void {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.rename(from, to, options);
    }
    fn readFileFn(context: *anyopaque, resource: []const u8) FileSystemProviderError![]u8 {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.readFile(resource);
    }
    fn writeFileFn(context: *anyopaque, resource: []const u8, content: []const u8, options: IFileWriteOptions) FileSystemProviderError!void {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.writeFile(resource, content, options);
    }
    fn openFn(context: *anyopaque, resource: []const u8, options: IFileOpenOptions) FileSystemProviderError!u32 {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.open(resource, options);
    }
    fn closeFn(context: *anyopaque, fd: u32) FileSystemProviderError!void {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.close(fd);
    }
    fn readFn(context: *anyopaque, fd: u32, position: usize, data: []u8, offset: usize, length: usize) FileSystemProviderError!usize {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.read(fd, position, data, offset, length);
    }
    fn writeFn(context: *anyopaque, fd: u32, position: usize, data: []const u8, offset: usize, length: usize) FileSystemProviderError!usize {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.write(fd, position, data, offset, length);
    }
    fn watchFn(context: *anyopaque, resource: []const u8, options: IWatchOptions) FileSystemProviderError!IDisposable {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        return self.watch(resource, options) catch |err| return mapError(err);
    }
    fn addChangeListenerFn(context: *anyopaque, listener: IFileChangeListener) void {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        self.addChangeListener(listener);
    }
    fn removeChangeListenerFn(context: *anyopaque, listener: IFileChangeListener) void {
        const self: *DiskFileSystemProvider = @ptrCast(@alignCast(context));
        self.removeChangeListener(listener);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "disk provider: reads, writes, lists, renames, copies and deletes" {
    const allocator = testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];

    var provider = DiskFileSystemProvider.init(allocator, io);
    defer provider.deinit();

    const folder = try std.fs.path.join(allocator, &.{ root, "folder" });
    defer allocator.free(folder);
    try provider.mkdir(folder);

    const file = try std.fs.path.join(allocator, &.{ folder, "file.txt" });
    defer allocator.free(file);
    try provider.writeFile(file, "hello", .{ .create = true, .overwrite = true });

    const data = try provider.readFile(file);
    defer allocator.free(data);
    try testing.expectEqualStrings("hello", data);

    try provider.writeFile(file, " world", .{ .create = true, .overwrite = true, .append = true });
    const appended = try provider.readFile(file);
    defer allocator.free(appended);
    try testing.expectEqualStrings("hello world", appended);

    const stat = try provider.stat(file);
    try testing.expect(FileType.isFile(stat.type));
    try testing.expectEqual(@as(u64, 11), stat.size);

    const entries = try provider.readdir(folder);
    defer allocator.free(entries);
    try testing.expectEqual(@as(usize, 1), entries.len);
    try testing.expectEqualStrings("file.txt", entries[0].name);

    const renamed = try std.fs.path.join(allocator, &.{ folder, "renamed.txt" });
    defer allocator.free(renamed);
    try provider.rename(file, renamed, .{ .overwrite = false });

    const copied = try std.fs.path.join(allocator, &.{ folder, "copy.txt" });
    defer allocator.free(copied);
    try provider.copy(renamed, copied, .{ .overwrite = false });
    const copied_data = try provider.readFile(copied);
    defer allocator.free(copied_data);
    try testing.expectEqualStrings("hello world", copied_data);

    try provider.delete(folder, .{ .recursive = true });
    try testing.expectError(error.FileNotFound, provider.stat(folder));
}

test "disk provider: fd read/write" {
    const allocator = testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const path = try std.fs.path.join(allocator, &.{ root_buffer[0..root_len], "fd.txt" });
    defer allocator.free(path);

    var provider = DiskFileSystemProvider.init(allocator, io);
    defer provider.deinit();

    const fd = try provider.open(path, .{ .create = true, .overwrite = false });
    _ = try provider.write(fd, 0, "abc", 0, 3);
    try provider.close(fd);

    const read_fd = try provider.open(path, .{ .create = false, .overwrite = false });
    var buffer: [8]u8 = undefined;
    const count = try provider.read(read_fd, 1, &buffer, 0, 8);
    try testing.expectEqual(@as(usize, 2), count);
    try testing.expectEqualStrings("bc", buffer[0..count]);
    try provider.close(read_fd);
}

test "disk provider: backs the provider file service" {
    const allocator = testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buffer);
    const root = root_buffer[0..root_len];

    var provider = DiskFileSystemProvider.init(allocator, io);
    defer provider.deinit();
    var service = @import("../common/fileService.zig").ProviderFileService.init(allocator);
    defer service.deinit();
    _ = try service.registerProvider("file", provider.interface());

    const folder_resource = try std.fmt.allocPrint(allocator, "file:{s}/nested/deep", .{root});
    defer allocator.free(folder_resource);
    _ = try service.createFolder(folder_resource);
    try testing.expect(service.exists(folder_resource));

    const file_resource = try std.fmt.allocPrint(allocator, "{s}/file.txt", .{folder_resource});
    defer allocator.free(file_resource);
    try service.writeFile(file_resource, "disk", .{ .create = true, .overwrite = true });
    var buffer = try service.readFile(allocator, file_resource, 0);
    defer buffer.deinit(allocator);
    try testing.expectEqualStrings("disk", buffer.bytes);
}

test "disk provider scopes native changes to the watched directory" {
    const a = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    const root = try tmp.dir.realPathFileAlloc(io, "root", a);
    defer a.free(root);
    var provider = DiskFileSystemProvider.init(a, io);
    defer provider.deinit();
    const Sink = struct {
        inside: bool = false,
        outside: bool = false,
        fn notify(ctx: *anyopaque, changes: []const files.IFileChange) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            for (changes) |change| {
                if (std.mem.endsWith(u8, change.resource, "inside.txt")) self.inside = true;
                if (std.mem.endsWith(u8, change.resource, "outside.txt")) self.outside = true;
            }
        }
    };
    var sink = Sink{};
    provider.addChangeListener(.{ .context = &sink, .callback = Sink.notify });
    const watch = try provider.watch(root, .{ .recursive = true });
    defer watch.dispose();
    const deadline = Io.Timestamp.now(io, .awake).toMilliseconds() + 5000;
    while (!provider.client.?.isReady() and Io.Timestamp.now(io, .awake).toMilliseconds() < deadline)
        try io.sleep(.fromMilliseconds(5), .awake);
    try testing.expect(provider.client.?.isReady());
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/inside.txt", .data = "" });
    while (!sink.inside and Io.Timestamp.now(io, .awake).toMilliseconds() < deadline) {
        _ = provider.client.?.poll();
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expect(sink.inside and !sink.outside);
}

test "DiskFileSystemProvider append does not allocate or rewrite the existing contents" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const a = std.testing.allocator;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const path = try std.fs.path.join(a, &.{ root, "channel.log" });
    defer a.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "channel.log", .data = "existing\n" });

    // The append must be independent of the size of the existing file and
    // must work without allocating a copy of it.
    var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = 0 });
    var provider = DiskFileSystemProvider.init(failing.allocator(), io);
    defer provider.deinit();
    try provider.writeFile(path, "new\n", .{ .create = true, .overwrite = true, .append = true });
    try provider.writeFile(path, "last\n", .{ .create = false, .overwrite = true, .append = true });
    const actual = try tmp.dir.readFileAlloc(io, "channel.log", a, .limited(1024));
    defer a.free(actual);
    try std.testing.expectEqualStrings("existing\nnew\nlast\n", actual);
}
