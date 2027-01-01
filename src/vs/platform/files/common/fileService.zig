// Terminal disk-backed subset of `src/vs/platform/files/common/fileService.ts`.
// The full provider/event/etag machinery is not ported; this service exposes
// synchronous path operations used by the terminal editor/file plumbing.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const files = @import("./files.zig");
const buffer_mod = @import("../../../base/common/buffer.zig");
const VSBuffer = buffer_mod.VSBuffer;

pub const DiskFileService = struct {
    allocator: Allocator,
    io: Io,
    onDidChange: @import("../../../base/common/event.zig").Emitter(files.FileChange),

    pub fn init(allocator: Allocator, io: Io) DiskFileService {
        return .{
            .allocator = allocator,
            .io = io,
            .onDidChange = @import("../../../base/common/event.zig").Emitter(files.FileChange).init(allocator),
        };
    }

    pub fn deinit(self: *DiskFileService) void {
        self.onDidChange.deinit();
    }

    pub fn listen(self: *DiskFileService, context: anytype, callback: fn (files.FileChange, @TypeOf(context)) anyerror!void) !usize {
        return self.onDidChange.listen(context, callback);
    }

    fn notify(self: *DiskFileService, resource: []const u8, change_type: files.FileChangeType) void {
        self.onDidChange.fire(.{ .resource = resource, .type = change_type }) catch {};
    }

    pub fn exists(self: *DiskFileService, path: []const u8) bool {
        _ = Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch return false;
        return true;
    }

    pub fn existsFile(self: *DiskFileService, path: []const u8) bool {
        const info = self.stat(path) catch return false;
        return info.isFile();
    }

    pub fn existsDirectory(self: *DiskFileService, path: []const u8) bool {
        const info = self.stat(path) catch return false;
        return info.isDirectory();
    }

    pub fn stat(self: *DiskFileService, path: []const u8) !files.FileStat {
        const info = try Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false });
        const type_flags: u8 = switch (info.kind) {
            .file => files.FileType.File,
            .directory => files.FileType.Directory,
            .sym_link => files.FileType.SymbolicLink,
            else => files.FileType.Unknown,
        };
        return .{
            .resource = path,
            .name = std.fs.path.basename(path),
            .type = type_flags,
            .size = info.size,
            .mtime = if (info.mtime.nanoseconds > 0) @intCast(info.mtime.nanoseconds) else 0,
            .ctime = if (info.ctime.nanoseconds > 0) @intCast(info.ctime.nanoseconds) else 0,
        };
    }

    pub fn readFile(self: *DiskFileService, path: []const u8) !VSBuffer {
        const bytes = try Io.Dir.cwd().readFileAlloc(self.io, path, self.allocator, .unlimited);
        return .{ .bytes = bytes };
    }

    /// Read the metadata and bytes from the same open file. A concurrent
    /// replacement must never pair old contents with the new file's version.
    pub fn readFileWithVersion(self: *DiskFileService, path: []const u8) !struct { bytes: []u8, version: files.FileVersion } {
        const file = try Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        const stat_before_read = try file.stat(self.io);
        var reader = file.reader(self.io, &.{});
        const bytes = reader.interface.allocRemaining(self.allocator, .unlimited) catch |err| switch (err) {
            error.ReadFailed => return reader.err.?,
            else => return err,
        };
        return .{ .bytes = bytes, .version = files.FileVersion.fromContents(stat_before_read, bytes) };
    }

    /// Port of readFileStream for the synchronous disk provider. The worker
    /// owns the open handle until the consumer drains the reader or fails.
    /// Version checks cover the raw bytes, before text decoding.
    pub fn readFileStream(self: *DiskFileService, path: []const u8, consumer: anytype) !files.FileVersion {
        const file = try Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);
        const metadata = try file.stat(self.io);
        var source = file.reader(self.io, &.{});
        var hashed = source.interface.hashed(std.hash.Wyhash.init(0), &.{});
        consumer.consume(&hashed.reader) catch |err| {
            if (err == error.ReadFailed) return source.err orelse error.ReadFailed;
            return err;
        };
        return .{ .mtime = metadata.mtime, .size = hashed.hasher.total_len, .content_hash = hashed.hasher.final() };
    }

    /// Writes a file, creating missing parent directories.
    pub fn writeFileEnsuringParents(self: *DiskFileService, path: []const u8, data: VSBuffer) !void {
        const parent = std.fs.path.dirname(path) orelse return self.writeFile(path, data);
        try self.ensureDirectory(parent);
        try self.writeFile(path, data);
    }

    fn ensureDirectory(self: *DiskFileService, path: []const u8) !void {
        if (path.len == 0 or std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, ".")) return;
        if (self.exists(path)) return;
        if (std.fs.path.dirname(path)) |parent| try self.ensureDirectory(parent);
        try self.createDirectory(path);
    }

    pub fn writeFile(self: *DiskFileService, path: []const u8, data: VSBuffer) !void {
        const existed = self.exists(path);
        try Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = data.bytes });
        self.notify(path, if (existed) .UPDATED else .ADDED);
    }

    pub fn deleteFile(self: *DiskFileService, path: []const u8) !void {
        try Io.Dir.cwd().deleteFile(self.io, path);
        self.notify(path, .DELETED);
    }

    pub fn rename(self: *DiskFileService, from: []const u8, to: []const u8) !void {
        try Io.Dir.cwd().rename(from, Io.Dir.cwd(), to, self.io);
        self.notify(from, .DELETED);
        self.notify(to, .ADDED);
    }

    pub fn createDirectory(self: *DiskFileService, path: []const u8) !void {
        try Io.Dir.createDirAbsolute(self.io, path, .default_dir);
    }

    pub fn deleteDirectory(self: *DiskFileService, path: []const u8) !void {
        try Io.Dir.deleteDirAbsolute(self.io, path);
    }

    pub const DirEntry = struct {
        name: []u8,
        type: u8,
    };

    /// Lists a directory; the caller frees names and the slice with
    /// `allocator.free`/`freeDirectory`.
    pub fn readDirectory(self: *DiskFileService, path: []const u8, allocator: Allocator) ![]DirEntry {
        var dir = try Io.Dir.openDirAbsolute(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);
        var entries: std.ArrayList(DirEntry) = .empty;
        errdefer {
            for (entries.items) |entry| allocator.free(entry.name);
            entries.deinit(allocator);
        }
        var iterator = dir.iterate();
        while (try iterator.next(self.io)) |entry| {
            const type_flags: u8 = switch (entry.kind) {
                .file => files.FileType.File,
                .directory => files.FileType.Directory,
                .sym_link => files.FileType.SymbolicLink,
                else => files.FileType.Unknown,
            };
            try entries.append(allocator, .{ .name = try allocator.dupe(u8, entry.name), .type = type_flags });
        }
        return entries.toOwnedSlice(allocator);
    }

    pub fn freeDirectory(allocator: Allocator, entries: []DirEntry) void {
        for (entries) |entry| allocator.free(entry.name);
        allocator.free(entries);
    }

    /// Deletes a file, or a directory tree when `recursive` is true.
    pub fn delete(self: *DiskFileService, path: []const u8, recursive: bool) !void {
        const info = try self.stat(path);
        if (!info.isDirectory()) return self.deleteFile(path);
        if (!recursive) return self.deleteDirectory(path);
        const entries = try self.readDirectory(path, self.allocator);
        defer DiskFileService.freeDirectory(self.allocator, entries);
        for (entries) |entry| {
            const child = try std.fs.path.join(self.allocator, &.{ path, entry.name });
            defer self.allocator.free(child);
            try self.delete(child, true);
        }
        try self.deleteDirectory(path);
    }

    pub fn copy(self: *DiskFileService, from: []const u8, to: []const u8) !void {
        const info = try self.stat(from);
        if (info.isDirectory()) {
            try self.createDirectory(to);
            const entries = try self.readDirectory(from, self.allocator);
            defer DiskFileService.freeDirectory(self.allocator, entries);
            for (entries) |entry| {
                const source_child = try std.fs.path.join(self.allocator, &.{ from, entry.name });
                defer self.allocator.free(source_child);
                const target_child = try std.fs.path.join(self.allocator, &.{ to, entry.name });
                defer self.allocator.free(target_child);
                try self.copy(source_child, target_child);
            }
            return;
        }
        var data = try self.readFile(from);
        defer data.deinit(self.allocator);
        try self.writeFile(to, data);
    }
};

test "DiskFileService reads, writes, stats and removes files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..root_len];
    const path = try std.fs.path.join(allocator, &.{ root, "hello.txt" });
    defer allocator.free(path);
    const copy_path = try std.fs.path.join(allocator, &.{ root, "copy.txt" });
    defer allocator.free(copy_path);

    var service = DiskFileService.init(allocator, io);
    defer service.deinit();
    const Listener = struct {
        fn onChange(change: files.FileChange, changes: *std.ArrayList(files.FileChangeType)) anyerror!void {
            try changes.append(allocator, change.type);
        }
    };
    var changes: std.ArrayList(files.FileChangeType) = .empty;
    defer changes.deinit(allocator);
    _ = try service.listen(&changes, Listener.onChange);
    try std.testing.expect(!service.exists(path));
    var data = try VSBuffer.fromString(allocator, "hello");
    defer data.deinit(allocator);
    try service.writeFile(path, data);
    try std.testing.expect(service.exists(path));
    try std.testing.expect(service.existsFile(path));
    try std.testing.expect(!service.existsDirectory(path));
    const stat = try service.stat(path);
    try std.testing.expect(stat.isFile());
    try std.testing.expectEqual(@as(u64, 5), stat.size);
    try std.testing.expect(stat.mtime > 0);

    var read = try service.readFile(path);
    defer read.deinit(allocator);
    const text = try read.toString(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("hello", text);

    try service.copy(path, copy_path);
    try std.testing.expect(service.exists(copy_path));
    try service.rename(copy_path, path);
    try service.deleteFile(path);
    try std.testing.expect(!service.exists(path));
    try std.testing.expect(changes.items.len >= 4);
}

test "DiskFileService lists directories" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &path_buffer);
    const root = path_buffer[0..root_len];
    const dir = try std.fs.path.join(allocator, &.{ root, "sub" });
    defer allocator.free(dir);
    const file = try std.fs.path.join(allocator, &.{ dir, "a.txt" });
    defer allocator.free(file);

    var service = DiskFileService.init(allocator, io);
    try service.createDirectory(dir);
    var data = try VSBuffer.fromString(allocator, "a");
    defer data.deinit(allocator);
    try service.writeFile(file, data);

    const entries = try service.readDirectory(dir, allocator);
    defer DiskFileService.freeDirectory(allocator, entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqualStrings("a.txt", entries[0].name);
    try std.testing.expect(files.FileType.isFile(entries[0].type));

    try service.delete(dir, true);
    try std.testing.expect(!service.exists(dir));
}

test "DiskFileService reports missing files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var service = DiskFileService.init(allocator, io);
    try std.testing.expectError(error.FileNotFound, service.stat("/definitely/not/here"));
}

test "DiskFileService copies directory trees" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..root_len];
    const source = try std.fs.path.join(allocator, &.{ root, "source" });
    defer allocator.free(source);
    const target = try std.fs.path.join(allocator, &.{ root, "target" });
    defer allocator.free(target);
    const source_file = try std.fs.path.join(allocator, &.{ source, "a.txt" });
    defer allocator.free(source_file);
    const target_file = try std.fs.path.join(allocator, &.{ target, "a.txt" });
    defer allocator.free(target_file);

    var service = DiskFileService.init(allocator, io);
    defer service.deinit();
    try service.createDirectory(source);
    var data = try VSBuffer.fromString(allocator, "tree");
    defer data.deinit(allocator);
    try service.writeFile(source_file, data);
    try service.copy(source, target);
    try std.testing.expect(service.exists(target_file));
    var copied = try service.readFile(target_file);
    defer copied.deinit(allocator);
    const text = try copied.toString(allocator);
    defer allocator.free(text);
    try std.testing.expectEqualStrings("tree", text);
}

test "DiskFileService creates parent directories when writing" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &buffer);
    const root = buffer[0..root_len];
    const path = try std.fs.path.join(allocator, &.{ root, "a", "b", "c.txt" });
    defer allocator.free(path);
    var service = DiskFileService.init(allocator, io);
    defer service.deinit();
    var data = try VSBuffer.fromString(allocator, "nested");
    defer data.deinit(allocator);
    try service.writeFileEnsuringParents(path, data);
    try std.testing.expect(service.exists(path));
}

// ---------------------------------------------------------------------------
// Provider-backed FileService
// (port of the provider-registry subset of upstream `fileService.ts`)
// ---------------------------------------------------------------------------

pub const FileOperationEvent = struct {
    operation: files.FileOperation,
    resource: []const u8,
    target: ?files.FileStat = null,
};

/// A `FileService` that dispatches operations to registered
/// `IFileSystemProvider`s. Resources are `scheme:/path` strings (the terminal
/// substitution for `URI`); providers see the `/path` part. Operations are
/// synchronous and the service enforces the provider's `Readonly` capability.
pub const ProviderFileService = struct {
    allocator: Allocator,
    providers: std.StringHashMap(files.IFileSystemProvider),
    registrations: std.ArrayList(*ProviderRegistration),
    on_did_files_change: @import("../../../base/common/event.zig").Emitter(files.FileChangesEvent),
    on_did_run_operation: @import("../../../base/common/event.zig").Emitter(FileOperationEvent),

    active_watchers: std.StringHashMap(*ActiveWatch),
    on_did_watch_error: Emitter([]const u8),
    internal_changes: Emitter(files.FileChangesEvent),
    next_correlation: u32 = 0,

    const Emitter = @import("../../../base/common/event.zig").Emitter;
    const IDisposable = @import("../../../base/common/lifecycle.zig").IDisposable;
    const ActiveWatch = struct {
        allocator: Allocator,
        service: ?*ProviderFileService,
        registration: *ProviderRegistration,
        key: []const u8,
        resource: []const u8,
        disposable: IDisposable,
        count: usize = 0,
        correlation: ?u32,
        listener: ?usize = null,
        changes: Emitter(files.FileChangesEvent),

        fn forward(event: files.FileChangesEvent, self: *ActiveWatch) !void {
            if (!event.correlates(self.correlation.?)) return;
            // A subscriber can dispose its watch while receiving its last event.
            self.count += 1;
            defer self.release();
            try self.changes.fire(event);
        }

        fn detach(self: *ActiveWatch) void {
            const service = self.service orelse return;
            if (self.listener) |id| service.internal_changes.unlisten(id);
            self.service = null;
            _ = service.active_watchers.remove(self.key);
            self.disposable.dispose();
        }

        fn release(self: *ActiveWatch) void {
            self.count -= 1;
            if (self.count != 0) return;
            self.detach();
            const a = self.allocator;
            a.free(self.key);
            self.changes.deinit();
            a.free(self.resource);
            a.destroy(self);
        }
    };

    const ProviderRegistration = struct {
        error_listener: ?usize = null,

        service: *ProviderFileService,
        scheme: []u8,
        provider: files.IFileSystemProvider,

        fn watchError(message: []const u8, self: *ProviderRegistration) !void {
            try self.service.on_did_watch_error.fire(message);
        }

        fn dispose(self: *ProviderRegistration) void {
            const service = self.service;
            _ = service.providers.remove(self.scheme);
            for (service.registrations.items, 0..) |registration, index| {
                if (registration == self) {
                    _ = service.registrations.orderedRemove(index);
                    break;
                }
            }
            self.destroy();
        }

        fn destroy(self: *ProviderRegistration) void {
            const a = self.service.allocator;
            if (self.error_listener) |id| self.provider.on_did_watch_error.?.unlisten(id);
            var it = self.service.active_watchers.valueIterator();
            while (it.next()) |entry| {
                if (entry.*.registration == self) {
                    entry.*.detach();
                    it = self.service.active_watchers.valueIterator();
                }
            }
            self.provider.removeChangeListener(.{ .context = self, .callback = providerChanged });
            a.free(self.scheme);
            a.destroy(self);
        }
    };

    pub fn init(allocator: Allocator) ProviderFileService {
        return .{
            .allocator = allocator,
            .providers = std.StringHashMap(files.IFileSystemProvider).init(allocator),
            .registrations = .empty,
            .active_watchers = .init(allocator),
            .on_did_watch_error = .init(allocator),
            .internal_changes = .init(allocator),
            .on_did_files_change = @import("../../../base/common/event.zig").Emitter(files.FileChangesEvent).init(allocator),
            .on_did_run_operation = @import("../../../base/common/event.zig").Emitter(FileOperationEvent).init(allocator),
        };
    }

    pub fn deinit(self: *ProviderFileService) void {
        for (self.registrations.items) |registration| registration.destroy();
        self.active_watchers.deinit();
        self.internal_changes.deinit();
        self.on_did_watch_error.deinit();
        self.registrations.deinit(self.allocator);
        self.providers.deinit();
        self.on_did_files_change.deinit();
        self.on_did_run_operation.deinit();
    }

    pub fn registerProvider(self: *ProviderFileService, scheme: []const u8, provider: files.IFileSystemProvider) !@import("../../../base/common/lifecycle.zig").IDisposable {
        if (self.providers.contains(scheme)) return error.ProviderAlreadyRegistered;
        const registration = try self.allocator.create(ProviderRegistration);
        errdefer self.allocator.destroy(registration);
        registration.* = .{
            .service = self,
            .scheme = try self.allocator.dupe(u8, scheme),
            .provider = provider,
        };
        errdefer self.allocator.free(registration.scheme);
        try self.providers.put(registration.scheme, provider);
        errdefer _ = self.providers.remove(registration.scheme);
        if (provider.on_did_watch_error) |errors| registration.error_listener = try errors.listen(registration, ProviderRegistration.watchError);
        errdefer if (registration.error_listener) |id| provider.on_did_watch_error.?.unlisten(id);
        try self.registrations.append(self.allocator, registration);
        provider.addChangeListener(.{ .context = registration, .callback = providerChanged });
        return @import("../../../base/common/lifecycle.zig").IDisposable.from(ProviderRegistration, registration, ProviderRegistration.dispose);
    }

    fn doWatch(context: *anyopaque, resource: std.Uri, requested: files.IWatchOptions, private: bool) !files.FileWatch {
        const self: *ProviderFileService = @ptrCast(@alignCast(context));
        const provider = self.providers.get(resource.scheme) orelse return error.ProviderUnavailable;
        var options = requested;
        if (private) {
            options.correlation_id = self.next_correlation;
            self.next_correlation +%= 1;
        }
        const a = self.allocator;
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const encoded = try uri_util.encodedResource(arena, resource);
        var comparison = if (std.ascii.eqlIgnoreCase(resource.scheme, "file")) try uri_util.fileUriComponents(arena, resource, .serialized) else resource;
        if (provider.getCapabilities() & files.FileSystemProviderCapabilities.PathCaseSensitive == 0) {
            comparison.path = .{ .raw = try std.ascii.allocLowerString(arena, try uri_util.path(comparison, arena)) };
        }
        const key = try std.json.Stringify.valueAlloc(arena, .{ try uri_util.resourceKey(arena, comparison), options }, .{});
        const entry = self.active_watchers.get(key) orelse blk: {
            const registration = for (self.registrations.items) |registered| {
                if (std.mem.eql(u8, registered.scheme, resource.scheme)) break registered;
            } else return error.ProviderUnavailable;
            const active = try a.create(ActiveWatch);
            errdefer a.destroy(active);
            const owned_key = try a.dupe(u8, key);
            errdefer a.free(owned_key);
            const owned_resource = try a.dupe(u8, encoded);
            errdefer a.free(owned_resource);
            try self.active_watchers.ensureUnusedCapacity(1);
            const path = if (provider.change_resources_are_uris) encoded else try uri_util.fsPath(resource, arena);
            const disposable = try provider.watch(provider.context, path, options);
            active.* = .{ .service = self, .allocator = a, .registration = registration, .key = owned_key, .resource = owned_resource, .disposable = disposable, .correlation = options.correlation_id, .changes = .init(a) };
            errdefer disposable.dispose();
            if (options.correlation_id != null) active.listener = try self.internal_changes.listen(active, ActiveWatch.forward);
            self.active_watchers.putAssumeCapacity(owned_key, active);
            break :blk active;
        };
        entry.count += 1;
        return .{ .resource = entry.resource, .disposable = .from(ActiveWatch, entry, ActiveWatch.release), .on_did_change = if (entry.correlation != null) &entry.changes else null };
    }

    pub fn interface(self: *ProviderFileService) files.IFileService {
        const Adapter = struct {
            fn register(context: *anyopaque, scheme: []const u8, provider: files.IFileSystemProvider) !@import("../../../base/common/lifecycle.zig").IDisposable {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                return service.registerProvider(scheme, provider);
            }
            fn has(context: *anyopaque, resource: std.Uri) bool {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                return service.providers.contains(resource.scheme);
            }
            fn capabilities(context: *anyopaque, resource: std.Uri) u32 {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                const provider = service.providers.get(resource.scheme) orelse return 0;
                return provider.getCapabilities();
            }
            fn capture(context: *anyopaque, resource: std.Uri) !?files.FileReadRequest {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                return service.captureRead(resource);
            }
            fn stat(context: *anyopaque, resource: std.Uri) !files.IStat {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                return service.statUri(resource);
            }
            fn read(context: *anyopaque, allocator: Allocator, resource: std.Uri) ![]u8 {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                return service.readFileUri(allocator, resource);
            }
            fn readDirectory(context: *anyopaque, allocator: Allocator, resource: std.Uri) ![]files.DirectoryEntry {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                return service.readDirectoryUri(allocator, resource);
            }
            fn write(context: *anyopaque, resource: std.Uri, contents: []const u8, options: files.IFileWriteOptions) !void {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                try service.writeFileUri(resource, contents, options);
            }
            fn createFolder(context: *anyopaque, resource: std.Uri) !void {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                try service.createFolderUri(resource);
            }
            fn del(context: *anyopaque, resource: std.Uri, options: files.IFileDeleteOptions) !void {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                try service.deleteUri(resource, options);
            }
            fn move(context: *anyopaque, from: std.Uri, to: std.Uri, overwrite: bool) !void {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                try service.moveUri(from, to, overwrite);
            }
            fn copy(context: *anyopaque, from: std.Uri, to: std.Uri, overwrite: bool) !void {
                const service: *ProviderFileService = @ptrCast(@alignCast(context));
                try service.copyUri(from, to, overwrite);
            }
        };
        return .{
            .context = self,
            .register_provider = Adapter.register,
            .has_provider = Adapter.has,
            .capabilities = Adapter.capabilities,
            .capture_read = Adapter.capture,
            .stat_uri = Adapter.stat,
            .read_uri = Adapter.read,
            .read_directory_uri = Adapter.readDirectory,
            .write_uri = Adapter.write,
            .create_folder_uri = Adapter.createFolder,
            .delete_uri = Adapter.del,
            .move_uri = Adapter.move,
            .copy_uri = Adapter.copy,
            .on_did_files_change = &self.on_did_files_change,
            .on_did_watch_error = &self.on_did_watch_error,
            .watch_uri = doWatch,
        };
    }

    pub fn captureRead(self: *ProviderFileService, resource: std.Uri) !?files.FileReadRequest {
        const provider = self.providers.get(resource.scheme) orelse return null;
        const capture = provider.capture_read_uri orelse return null;
        return try capture(provider.context, resource);
    }

    pub fn statUri(self: *ProviderFileService, resource: std.Uri) !files.IStat {
        const provider = self.providers.get(resource.scheme) orelse return error.ProviderUnavailable;
        if (provider.stat_uri) |statFn| return statFn(provider.context, resource);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const path = try @import("../../../base/common/stdUri.zig").fsPath(resource, arena.allocator());
        return provider.getStat(path);
    }

    // Resource operations decode the URI only at the provider boundary,
    // preserving escaped filenames and scheme identity across the service.
    const uri_util = @import("../../../base/common/stdUri.zig");

    pub fn readFileUri(self: *ProviderFileService, allocator: Allocator, resource: std.Uri) ![]u8 {
        const provider = self.providers.get(resource.scheme) orelse return error.ProviderUnavailable;
        if (try self.captureRead(resource)) |request| {
            defer request.destroy(request.context);
            const data = try request.read(request.context, allocator);
            errdefer allocator.free(data);
            if (request.complete) |publish| try publish(request.context);
            return data;
        }
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const path = try uri_util.fsPath(resource, arena.allocator());
        const data = try provider.readFile(path);
        defer self.allocator.free(data);
        return allocator.dupe(u8, data);
    }

    pub fn readDirectoryUri(self: *ProviderFileService, allocator: Allocator, resource: std.Uri) ![]files.DirectoryEntry {
        const provider = self.providers.get(resource.scheme) orelse return error.ProviderUnavailable;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const path = try uri_util.fsPath(resource, arena.allocator());
        const entries = try provider.getDirectoryEntries(path);
        defer self.allocator.free(entries);
        const result = try allocator.alloc(files.DirectoryEntry, entries.len);
        errdefer allocator.free(result);
        var count: usize = 0;
        errdefer for (result[0..count]) |entry| allocator.free(entry.name);
        for (entries, result) |entry, *target| {
            target.* = .{ .name = try allocator.dupe(u8, entry.name), .type = entry.type };
            count += 1;
        }
        return result;
    }

    fn readOwnedDirectory(self: *ProviderFileService, provider: files.IFileSystemProvider, path: []const u8) ![]files.DirectoryEntry {
        const borrowed = try provider.getDirectoryEntries(path);
        defer self.allocator.free(borrowed);
        const result = try self.allocator.alloc(files.DirectoryEntry, borrowed.len);
        errdefer self.allocator.free(result);
        var count: usize = 0;
        errdefer for (result[0..count]) |entry| self.allocator.free(entry.name);
        for (borrowed, result) |entry, *target| {
            target.* = .{ .name = try self.allocator.dupe(u8, entry.name), .type = entry.type };
            count += 1;
        }
        return result;
    }

    fn freeOwnedDirectory(self: *ProviderFileService, entries: []files.DirectoryEntry) void {
        for (entries) |entry| self.allocator.free(entry.name);
        self.allocator.free(entries);
    }

    fn mkdirp(provider: files.IFileSystemProvider, path: []const u8) !void {
        if (provider.getStat(path)) |stat_info| {
            if (!files.FileType.isDirectory(stat_info.type)) return error.FileNotADirectory;
            return;
        } else |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        }
        if (std.fs.path.dirname(path)) |parent| if (parent.len > 0 and !std.mem.eql(u8, parent, path)) try mkdirp(provider, parent);
        provider.makeDirectory(path) catch |err| switch (err) {
            // Another asynchronous operation may have created this directory
            // after our initial stat. Match mkdirp's existing-directory rule.
            error.FileExists => {
                const info = try provider.getStat(path);
                if (!files.FileType.isDirectory(info.type)) return error.FileNotADirectory;
            },
            else => return err,
        };
    }

    pub fn writeFileUri(self: *ProviderFileService, resource: std.Uri, content: []const u8, options: files.IFileWriteOptions) !void {
        const provider = self.providers.get(resource.scheme) orelse return error.ProviderUnavailable;
        try ensureWritable(provider);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const path = try uri_util.fsPath(resource, arena.allocator());
        if (options.create) if (std.fs.path.dirname(path)) |parent| if (parent.len > 0) try mkdirp(provider, parent);
        try provider.writeFile(path, content, options);
        try self.fireUriOperation(.WRITE, resource, resource);
    }

    pub fn createFolderUri(self: *ProviderFileService, resource: std.Uri) !void {
        const provider = self.providers.get(resource.scheme) orelse return error.ProviderUnavailable;
        try ensureWritable(provider);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        try mkdirp(provider, try uri_util.fsPath(resource, arena.allocator()));
        try self.fireUriOperation(.CREATE, resource, resource);
    }

    pub fn deleteUri(self: *ProviderFileService, resource: std.Uri, options: files.IFileDeleteOptions) !void {
        const provider = self.providers.get(resource.scheme) orelse return error.ProviderUnavailable;
        try ensureWritable(provider);
        if (options.useTrash and provider.getCapabilities() & files.FileSystemProviderCapabilities.Trash == 0) return error.TrashUnavailable;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        try provider.deleteResource(try uri_util.fsPath(resource, arena.allocator()), options);
        try self.fireUriOperation(.DELETE, resource, null);
    }

    pub fn moveUri(self: *ProviderFileService, from: std.Uri, to: std.Uri, overwrite: bool) !void {
        const source = self.providers.get(from.scheme) orelse return error.ProviderUnavailable;
        const target = self.providers.get(to.scheme) orelse return error.ProviderUnavailable;
        try ensureWritable(source);
        try ensureWritable(target);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const old_path = try uri_util.fsPath(from, a);
        const new_path = try uri_util.fsPath(to, a);
        if (std.fs.path.dirname(new_path)) |parent| if (parent.len > 0) try mkdirp(target, parent);
        if (source.context == target.context) {
            try source.renameResource(old_path, new_path, .{ .overwrite = overwrite });
        } else {
            try self.copyResource(source, old_path, target, new_path, overwrite);
            try source.deleteResource(old_path, .{ .recursive = true });
        }
        try self.fireUriOperation(.MOVE, from, to);
    }

    pub fn copyUri(self: *ProviderFileService, from: std.Uri, to: std.Uri, overwrite: bool) !void {
        const source = self.providers.get(from.scheme) orelse return error.ProviderUnavailable;
        const target = self.providers.get(to.scheme) orelse return error.ProviderUnavailable;
        try ensureWritable(target);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const old_path = try uri_util.fsPath(from, a);
        const new_path = try uri_util.fsPath(to, a);
        if (std.fs.path.dirname(new_path)) |parent| if (parent.len > 0) try mkdirp(target, parent);
        try self.copyResource(source, old_path, target, new_path, overwrite);
        try self.fireUriOperation(.COPY, from, to);
    }

    fn fireUriOperation(self: *ProviderFileService, operation: files.FileOperation, source: std.Uri, target_uri: ?std.Uri) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const encoded = try uri_util.encodedResource(a, source);
        const target: ?files.FileStat = if (target_uri) |uri| blk: {
            const stat_info = self.statUri(uri) catch break :blk null;
            break :blk .{
                .resource = try uri_util.encodedResource(a, uri),
                .name = resourceBasename(try uri_util.fsPath(uri, a)),
                .type = stat_info.type,
                .size = stat_info.size,
                .ctime = @intCast(@max(0, stat_info.ctime)),
                .mtime = @intCast(@max(0, stat_info.mtime)),
            };
        } else null;
        try self.on_did_run_operation.fire(.{ .operation = operation, .resource = encoded, .target = target });
    }

    pub fn listenFilesChange(self: *ProviderFileService, context: anytype, callback: fn (files.FileChangesEvent, @TypeOf(context)) anyerror!void) !usize {
        return self.on_did_files_change.listen(context, callback);
    }

    pub fn listenOperation(self: *ProviderFileService, context: anytype, callback: fn (FileOperationEvent, @TypeOf(context)) anyerror!void) !usize {
        return self.on_did_run_operation.listen(context, callback);
    }

    const ParsedResource = struct { scheme: []const u8, path: []const u8 };

    /// URI-style resource paths use `/`, but Windows disk resources are
    /// native paths with `\\`. `std.fs.path.basename` reads a leading `//`
    /// as a UNC server and returns an empty name, so split on both
    /// separators and ignore empty trailing components instead.
    fn resourceBasename(path: []const u8) []const u8 {
        var end = path.len;
        while (end > 0 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
        var start = end;
        while (start > 0 and path[start - 1] != '/' and path[start - 1] != '\\') start -= 1;
        return path[start..end];
    }

    fn parseResource(resource: []const u8) ?ParsedResource {
        // A resource is `scheme:path`. Do not require `/` after the colon:
        // on Windows a native path is `file:C:\...`, and the disk provider
        // consumes that path unchanged.
        const separator = std.mem.indexOfScalar(u8, resource, ':') orelse return null;
        if (separator == 0) return null;
        var path = resource[separator + 1 ..];
        // URI-style resources may repeat the leading slash (`inmemory://x`).
        // Keep exactly one: Windows path helpers read `//x` as a UNC server
        // with no share and report an empty basename.
        var leading: usize = 0;
        while (leading < path.len and path[leading] == '/') leading += 1;
        if (leading > 1) path = path[leading - 1 ..];
        return .{ .scheme = resource[0..separator], .path = path };
    }

    fn providerFor(self: *ProviderFileService, resource: []const u8) ?struct { parsed: ParsedResource, provider: files.IFileSystemProvider } {
        const parsed = parseResource(resource) orelse return null;
        const provider = self.providers.get(parsed.scheme) orelse return null;
        return .{ .parsed = parsed, .provider = provider };
    }

    fn ensureWritable(provider: files.IFileSystemProvider) files.FileSystemProviderError!void {
        if (provider.getCapabilities() & files.FileSystemProviderCapabilities.Readonly != 0) return error.FileReadonly;
    }

    pub fn exists(self: *ProviderFileService, resource: []const u8) bool {
        const found = self.providerFor(resource) orelse return false;
        if (found.provider.stat_uri != null) {
            _ = self.statUri(std.Uri.parse(resource) catch return false) catch return false;
        } else {
            _ = found.provider.getStat(found.parsed.path) catch return false;
        }
        return true;
    }

    pub fn stat(self: *ProviderFileService, resource: []const u8) !files.FileStat {
        const found = self.providerFor(resource) orelse return error.ProviderUnavailable;
        const typed = if (found.provider.stat_uri != null) try std.Uri.parse(resource) else null;
        const stat_info = if (typed) |uri| try self.statUri(uri) else try found.provider.getStat(found.parsed.path);
        const path = if (typed) |uri| switch (uri.path) {
            .raw => |value| value,
            .percent_encoded => |value| value,
        } else found.parsed.path;
        return .{
            .resource = resource,
            .name = resourceBasename(path),
            .type = stat_info.type,
            .size = stat_info.size,
            .mtime = @intCast(@max(stat_info.mtime, 0)),
            .ctime = @intCast(@max(stat_info.ctime, 0)),
        };
    }

    /// Resolves a resource. Directory stats include their direct children;
    /// `resolve_to` narrows the children to the named descendant directories
    /// (which are resolved with their own children, matching upstream
    /// `resolveTo`).
    pub fn resolve(self: *ProviderFileService, allocator: Allocator, resource: []const u8, resolve_to: ?[]const []const u8) !files.FileStat {
        const found = self.providerFor(resource) orelse return error.ProviderUnavailable;
        return resolveResource(self, allocator, resource, found.provider, found.parsed.path, resolve_to);
    }

    fn resolveResource(
        self: *ProviderFileService,
        allocator: Allocator,
        resource: []const u8,
        provider: files.IFileSystemProvider,
        path: []const u8,
        resolve_to: ?[]const []const u8,
    ) !files.FileStat {
        const stat_info = try provider.getStat(path);
        var result = files.FileStat{
            .resource = try allocator.dupe(u8, resource),
            .name = try allocator.dupe(u8, resourceBasename(path)),
            .type = stat_info.type,
            .size = stat_info.size,
            .mtime = @intCast(@max(stat_info.mtime, 0)),
            .ctime = @intCast(@max(stat_info.ctime, 0)),
        };
        if (!files.FileType.isDirectory(stat_info.type)) return result;

        if (resolve_to) |targets| {
            var children: std.ArrayList(files.FileStat) = .empty;
            for (targets) |target| {
                const name = resourceBasename(target);
                const child_resource = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ resource, name });
                const child_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ path, name });
                const child = try resolveResource(self, allocator, child_resource, provider, child_path, null);
                try children.append(allocator, child);
            }
            result.children = try children.toOwnedSlice(allocator);
            return result;
        }

        const entries = try self.readOwnedDirectory(provider, path);
        defer self.freeOwnedDirectory(entries);
        var children: std.ArrayList(files.FileStat) = .empty;
        for (entries) |entry| {
            const child_resource = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ resource, entry.name });
            const child_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ path, entry.name });
            const child = try resolveResource(self, allocator, child_resource, provider, child_path, null);
            try children.append(allocator, child);
        }
        result.children = try children.toOwnedSlice(allocator);
        return result;
    }

    pub fn freeResolved(self: *ProviderFileService, allocator: Allocator, resolved: *files.FileStat) void {
        allocator.free(resolved.resource);
        allocator.free(resolved.name);
        if (resolved.children) |children| {
            const mutable = @constCast(children);
            for (mutable) |*child| self.freeResolved(allocator, child);
            allocator.free(children);
        }
        resolved.children = null;
    }

    pub fn readFile(self: *ProviderFileService, allocator: Allocator, resource: []const u8, position: usize) !VSBuffer {
        const found = self.providerFor(resource) orelse return error.ProviderUnavailable;
        if (found.provider.capture_read_uri != null) {
            const request = (try self.captureRead(try std.Uri.parse(resource))) orelse return error.ProviderUnavailable;
            defer request.destroy(request.context);
            const result = request.read(request.context, allocator);
            if (request.complete) |publish| publish(request.context) catch |err| {
                if (result) |bytes| {
                    allocator.free(bytes);
                    return err;
                } else |_| {}
            };
            const bytes = try result;
            if (position == 0) return .{ .bytes = bytes };
            defer allocator.free(bytes);
            return .{ .bytes = try allocator.dupe(u8, bytes[@min(position, bytes.len)..]) };
        }
        const data = try found.provider.readFile(found.parsed.path);
        defer self.allocator.free(data);
        const value = if (position < data.len) data[position..] else data[data.len..];
        return .{ .bytes = try allocator.dupe(u8, value) };
    }

    pub fn writeFile(self: *ProviderFileService, resource: []const u8, content: []const u8, options: files.IFileWriteOptions) !void {
        const found = self.providerFor(resource) orelse return error.ProviderUnavailable;
        try ensureWritable(found.provider);
        try found.provider.writeFile(found.parsed.path, content, options);
        try self.fireOperation(.WRITE, resource);
    }

    pub fn createFolder(self: *ProviderFileService, resource: []const u8) !files.FileStat {
        const found = self.providerFor(resource) orelse return error.ProviderUnavailable;
        try ensureWritable(found.provider);

        var prefix: std.ArrayList(u8) = .empty;
        defer prefix.deinit(self.allocator);
        if (found.parsed.path.len > 0 and found.parsed.path[0] == '/') try prefix.append(self.allocator, '/');
        var iterator = std.mem.splitScalar(u8, found.parsed.path, '/');
        var first = true;
        while (iterator.next()) |component| {
            if (component.len == 0) continue;
            if (!first and prefix.items[prefix.items.len - 1] != '/') try prefix.append(self.allocator, '/');
            try prefix.appendSlice(self.allocator, component);
            first = false;
            _ = found.provider.getStat(prefix.items) catch {
                try found.provider.makeDirectory(prefix.items);
            };
        }

        const stat_info = try self.stat(resource);
        try self.on_did_run_operation.fire(.{ .operation = .CREATE, .resource = resource, .target = stat_info });
        return stat_info;
    }

    pub fn del(self: *ProviderFileService, resource: []const u8) !void {
        const found = self.providerFor(resource) orelse return error.ProviderUnavailable;
        try ensureWritable(found.provider);
        try self.deleteRecursive(found.provider, found.parsed.path);
        try self.fireOperation(.DELETE, resource);
    }

    fn deleteRecursive(self: *ProviderFileService, provider: files.IFileSystemProvider, path: []const u8) !void {
        const stat_info = provider.getStat(path) catch return;
        if (files.FileType.isDirectory(stat_info.type)) {
            const entries = try self.readOwnedDirectory(provider, path);
            defer self.freeOwnedDirectory(entries);
            for (entries) |entry| {
                const child = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ path, entry.name });
                defer self.allocator.free(child);
                try self.deleteRecursive(provider, child);
            }
        }
        try provider.deleteResource(path, .{ .recursive = true });
    }

    pub fn move(self: *ProviderFileService, from: []const u8, to: []const u8, overwrite: bool) !void {
        const source = self.providerFor(from) orelse return error.ProviderUnavailable;
        const target = self.providerFor(to) orelse return error.ProviderUnavailable;
        try ensureWritable(source.provider);
        try source.provider.renameResource(source.parsed.path, target.parsed.path, .{ .overwrite = overwrite });
        try self.fireOperation(.MOVE, to);
    }

    pub fn copy(self: *ProviderFileService, from: []const u8, to: []const u8, overwrite: bool) !void {
        const source = self.providerFor(from) orelse return error.ProviderUnavailable;
        const target = self.providerFor(to) orelse return error.ProviderUnavailable;
        try ensureWritable(target.provider);
        try self.copyResource(source.provider, source.parsed.path, target.provider, target.parsed.path, overwrite);
        try self.fireOperation(.COPY, to);
    }

    fn copyResource(
        self: *ProviderFileService,
        source: files.IFileSystemProvider,
        from: []const u8,
        target: files.IFileSystemProvider,
        to: []const u8,
        overwrite: bool,
    ) !void {
        const stat_info = source.getStat(from) catch return error.FileNotFound;
        if (files.FileType.isDirectory(stat_info.type)) {
            target.makeDirectory(to) catch |err| switch (err) {
                error.FileExists => {},
                else => return err,
            };
            const entries = try self.readOwnedDirectory(source, from);
            defer self.freeOwnedDirectory(entries);
            for (entries) |entry| {
                const child_from = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ from, entry.name });
                defer self.allocator.free(child_from);
                const child_to = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ to, entry.name });
                defer self.allocator.free(child_to);
                try self.copyResource(source, child_from, target, child_to, overwrite);
            }
            return;
        }
        const data = try source.readFile(from);
        defer self.allocator.free(data);
        try target.writeFile(to, data, .{ .create = true, .overwrite = overwrite });
    }

    fn fireOperation(self: *ProviderFileService, operation: files.FileOperation, resource: []const u8) !void {
        const target = self.stat(resource) catch null;
        var target_copy: ?files.FileStat = null;
        if (target) |value| {
            target_copy = value;
            target_copy.?.resource = resource;
            target_copy.?.name = resourceBasename(resource);
        }
        try self.on_did_run_operation.fire(.{ .operation = operation, .resource = resource, .target = target_copy });
    }

    fn providerChanged(context: *anyopaque, changes: []const files.IFileChange) void {
        const registration: *ProviderRegistration = @ptrCast(@alignCast(context));
        const service = registration.service;
        var scratch = std.heap.ArenaAllocator.init(service.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        // Native watcher batches can contain several correlations. Preserve the
        // event order within each correlation and keep private watches isolated.
        var batches = std.AutoArrayHashMapUnmanaged(?u32, std.ArrayList(files.FileChange)).empty;
        for (changes) |change| {
            const resource = if (registration.provider.change_resources_are_uris) change.resource else if (std.mem.eql(u8, registration.scheme, "file"))
                uri_util.encodedResource(arena, .{ .scheme = "file", .path = .{ .raw = change.resource } }) catch return
            else
                std.fmt.allocPrint(arena, "{s}:{s}", .{ registration.scheme, change.resource }) catch return;
            const slot = batches.getOrPut(arena, change.cId) catch return;
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            slot.value_ptr.append(arena, .{ .type = change.type, .resource = resource, .cId = change.cId }) catch return;
        }
        const ignore_case = registration.provider.getCapabilities() & files.FileSystemProviderCapabilities.PathCaseSensitive == 0;
        for (batches.values()) |batch| {
            var event = files.FileChangesEvent.init(arena, batch.items, ignore_case) catch return;
            defer event.deinit();
            const emitter = if (event.hasCorrelation()) &service.internal_changes else &service.on_did_files_change;
            emitter.fire(event) catch {};
        }
    }
};

test "ProviderFileService parses schemes and normalizes leading URI slashes" {
    const uri = ProviderFileService.parseResource("inmemory://folder/file.txt").?;
    try std.testing.expectEqualStrings("inmemory", uri.scheme);
    try std.testing.expectEqualStrings("/folder/file.txt", uri.path);

    // A Windows disk resource keeps its native path unchanged.
    const disk = ProviderFileService.parseResource("file:C:\\temp\\file.txt").?;
    try std.testing.expectEqualStrings("file", disk.scheme);
    try std.testing.expectEqualStrings("C:\\temp\\file.txt", disk.path);

    try std.testing.expect(ProviderFileService.parseResource("no-scheme") == null);
}

test "ProviderFileService: capture full URI and retain independent read after unregister" {
    const a = std.testing.allocator;
    const MemoryProvider = @import("inMemoryFilesystemProvider.zig").InMemoryFileSystemProvider;
    const Encoded = "virtual://host/path%23name?revision=one%20two";
    const uri = try std.Uri.parse(Encoded);
    const Request = struct {
        query: []u8,
        fn capture(_: *anyopaque, resource: std.Uri) !files.FileReadRequest {
            const scratch = std.heap.page_allocator;
            var arena = std.heap.ArenaAllocator.init(scratch);
            defer arena.deinit();
            const temporary = arena.allocator();
            const uri_util = @import("../../../base/common/stdUri.zig");
            try std.testing.expectEqualStrings("host", try uri_util.authority(resource, temporary));
            try std.testing.expectEqualStrings("/path#name", try uri_util.path(resource, temporary));
            const self = try scratch.create(@This());
            errdefer scratch.destroy(self);
            self.* = .{ .query = try scratch.dupe(u8, try uri_util.query(resource, temporary)) };
            return .{ .context = self, .read = read, .destroy = destroy };
        }

        fn read(context: *anyopaque, allocator: Allocator) ![]u8 {
            const self: *@This() = @ptrCast(@alignCast(context));
            return allocator.dupe(u8, self.query);
        }

        fn destroy(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            std.heap.page_allocator.free(self.query);
            std.heap.page_allocator.destroy(self);
        }

        fn stat(_: *anyopaque, resource: std.Uri) files.FileSystemProviderError!files.IStat {
            if (resource.query == null or resource.host == null) return error.Unknown;
            return .{ .type = files.FileType.File, .size = 16, .mtime = 1, .ctime = 0 };
        }
    };
    const ChangeSink = struct {
        received: bool = false,
        fn event(change: files.FileChangesEvent, self: *@This()) !void {
            try std.testing.expectEqual(@as(usize, 1), change.raw_updated.len);
            try std.testing.expectEqualStrings(Encoded, change.raw_updated[0]);
            self.received = true;
        }
    };
    var provider = try MemoryProvider.init(a, std.testing.io);
    defer provider.deinit();
    var service = ProviderFileService.init(a);
    defer service.deinit();
    var api = provider.interface();
    api.capture_read_uri = Request.capture;
    api.stat_uri = Request.stat;
    api.change_resources_are_uris = true;
    const service_api = service.interface();
    const registration = try service_api.registerProvider("virtual", api);
    try std.testing.expect(service_api.hasProvider(uri));
    try std.testing.expectError(error.ProviderAlreadyRegistered, service_api.registerProvider("virtual", api));
    try std.testing.expectEqual(@as(u64, 16), (try service_api.stat(uri)).size);

    var sink: ChangeSink = .{};
    _ = try service.listenFilesChange(&sink, ChangeSink.event);
    ProviderFileService.providerChanged(service.registrations.items[0], &.{.{ .type = .UPDATED, .resource = Encoded }});
    try std.testing.expect(sink.received);
    const captured = (try service_api.captureRead(uri)).?;
    defer captured.destroy(captured.context);
    registration.dispose();
    try std.testing.expect(!service_api.hasProvider(uri));
    try std.testing.expectEqual(@as(usize, 0), service.registrations.items.len);
    const bytes = try captured.read(captured.context, a);
    defer a.free(bytes);
    try std.testing.expectEqualStrings("revision=one two", bytes);
}

test "registered watches isolate provider lifetimes, private changes and errors" {
    const a = std.testing.allocator;
    const Memory = @import("inMemoryFilesystemProvider.zig").InMemoryFileSystemProvider;
    const Counts = struct {
        memory: Memory,
        starts: usize = 0,
        stops: usize = 0,
        public: usize = 0,
        private: usize = 0,
        errors: usize = 0,
        fn watch(ctx: *anyopaque, _: []const u8, _: files.IWatchOptions) files.FileSystemProviderError!ProviderFileService.IDisposable {
            const memory: *Memory = @ptrCast(@alignCast(ctx));
            const self: *@This() = @fieldParentPtr("memory", memory);
            self.starts += 1;
            return .from(@This(), self, stop);
        }
        fn stop(self: *@This()) void {
            self.stops += 1;
        }
        fn global(event: files.FileChangesEvent, self: *@This()) !void {
            try std.testing.expect(!event.hasCorrelation());
            try std.testing.expect(event.contains("mem:/visible", &.{}));
            self.public += event.changes.len;
        }
        fn correlated(event: files.FileChangesEvent, self: *@This()) !void {
            try std.testing.expect(event.correlates(17));
            try std.testing.expect(event.contains("mem:/private", &.{}));
            self.private += event.changes.len;
        }
        fn onError(message: []const u8, self: *@This()) !void {
            try std.testing.expectEqualStrings("ETERM", message);
            self.errors += 1;
        }
    };
    var counts = Counts{ .memory = try Memory.init(a, std.testing.io) };
    defer counts.memory.deinit();
    var errors = ProviderFileService.Emitter([]const u8).init(a);
    defer errors.deinit();
    var provider = counts.memory.interface();
    provider.watch = Counts.watch;
    provider.on_did_watch_error = &errors;
    counts.memory.capabilities &= ~files.FileSystemProviderCapabilities.PathCaseSensitive;
    var service = ProviderFileService.init(a);
    defer service.deinit();
    const api = service.interface();
    const registration = try api.registerProvider("mem", provider);
    const first = try api.watch(try std.Uri.parse("mem:/root"), .{});
    const second = try api.watch(try std.Uri.parse("mem:/ROOT"), .{});
    try std.testing.expectEqual(@as(usize, 1), counts.starts);
    first.dispose();
    try std.testing.expectEqual(@as(usize, 0), counts.stops);
    _ = try api.on_did_files_change.listen(&counts, Counts.global);
    const private = try api.watch(try std.Uri.parse("mem:/private"), .{ .correlation_id = 17 });
    _ = try private.on_did_change.?.listen(&counts, Counts.correlated);
    _ = try api.on_did_watch_error.listen(&counts, Counts.onError);
    ProviderFileService.providerChanged(service.registrations.items[0], &.{
        .{ .resource = "/private", .type = .ADDED, .cId = 17 }, .{ .resource = "/visible", .type = .UPDATED },
    });
    try errors.fire("ETERM");
    try std.testing.expectEqual(@as(usize, 1), counts.public);
    try std.testing.expectEqual(@as(usize, 1), counts.private);
    try std.testing.expectEqual(@as(usize, 1), counts.errors);
    private.dispose();
    registration.dispose();
    try errors.fire("ETERM");
    try std.testing.expectEqual(@as(usize, 1), counts.errors);
    try std.testing.expectEqual(@as(usize, 2), counts.stops);
    const replacement = try api.registerProvider("mem", provider);
    defer replacement.dispose();
    const third = try api.watch(try std.Uri.parse("mem:/root"), .{});
    second.dispose();
    try std.testing.expectEqual(@as(usize, 2), counts.stops);
    third.dispose();
    try std.testing.expectEqual(@as(usize, 3), counts.stops);
}
