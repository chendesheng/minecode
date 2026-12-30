// Port of `src/vs/platform/storage/electron-main/storageIpc.ts`.
//
// Standalone windows have no common Electron main process. Each database
// has a private IPC directory. A subscribed window owns a locked lifetime
// file and an inbox of JSON-encoded keys. Writers append after commit;
// native file notifications wake the subscriber's window dispatcher. As
// upstream, debounce per storage and resolve the final values only once.
// The inbox never contains storage values. No database polling or schema
// changes are needed. Workspace storage has no channel.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const files = @import("../../files/common/files.zig");
const dispatch = @import("../../../base/common/windowDispatch.zig");
const time = @import("../../../base/common/timeCompat.zig");
const base = @import("../../../base/parts/storage/common/storage.zig");
const ipc = @import("../common/storageIpc.zig");
const Subscription = @import("../../../base/common/event.zig").SignalSubscription;

pub const StorageDatabaseChannel = struct {
    const Self = @This();
    const storage_change_debounce_time = 100;
    const suffix = ".events";

    allocator: Allocator,
    io: Io,
    directory: Io.Dir,
    id: [32]u8,
    lifetime: Io.File,
    inbox: []const u8,
    initial: files.FileVersion,
    watch: ?files.FileWatch = null,
    subscription: ?Subscription = null,
    timer: dispatch.Task = undefined,
    client: *ipc.BaseProfileAwareStorageDatabaseClient = undefined,

    pub fn create(a: Allocator, io: Io, path: []const u8) !ipc.Channel {
        const canonical = try Io.Dir.cwd().realPathFileAlloc(io, path, a);
        defer a.free(canonical);
        const root = try std.fmt.allocPrint(a, "{s}.ipc", .{canonical});
        defer a.free(root);
        const dir = try Io.Dir.cwd().createDirPathOpen(io, root, .{
            .open_options = .{ .iterate = true, .follow_symlinks = false },
            .permissions = if (@import("builtin").os.tag == .windows) .default_dir else .fromMode(0o700),
        });
        errdefer dir.close(io);
        var random: [16]u8 = undefined;
        try io.randomSecure(&random);
        const id = std.fmt.bytesToHex(random, .lower);
        const lifetime = try dir.createFile(io, &id, .{ .exclusive = true, .lock = .exclusive });
        errdefer {
            lifetime.close(io);
            dir.deleteFile(io, &id) catch {};
        }
        const name = id ++ suffix.*;
        const inbox = try std.fs.path.join(a, &.{ root, &name });
        errdefer a.free(inbox);
        // Subscribe before the storage cache is loaded. initial_version
        // bridges the interval until the native watcher starts.
        // On Windows, stat needs read access to the inbox's attributes.
        const file = try dir.createFile(io, &name, .{ .exclusive = true, .read = true });
        errdefer dir.deleteFile(io, &name) catch {};
        defer file.close(io);
        const stat = try file.stat(io);
        const self = try a.create(Self);
        self.* = .{
            .allocator = a,
            .io = io,
            .directory = dir,
            .id = id,
            .lifetime = lifetime,
            .inbox = inbox,
            .initial = .{ .mtime = stat.mtime, .size = 0 },
        };
        return .{ .context = self, .listen = listen, .publish = publish, .stop = stop, .dispose = dispose };
    }

    fn listen(ctx: *anyopaque, window: *dispatch.Queue, service: files.IFileService, client: *ipc.BaseProfileAwareStorageDatabaseClient) !void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (self.watch != null) return;
        const watcher = try service.createWatcher(.{ .scheme = "file", .path = .{ .raw = self.inbox } }, .{ .initial_version = self.initial });
        errdefer watcher.dispose();
        const changes = watcher.on_did_change orelse return error.WatchUnavailable;
        self.timer = .{ .queue = window, .context = self, .run = deliver };
        self.client = client;
        self.subscription = try changes.listenDisposable(self, onDidChangeStorage);
        self.watch = watcher;
    }

    fn stop(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        if (self.watch) |watch| {
            self.timer.detach();
            self.subscription.?.dispose();
            self.subscription = null;
            watch.dispose();
            self.watch = null;
        }
    }

    fn dispose(ctx: *anyopaque) void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        stop(ctx);
        self.directory.deleteFile(self.io, std.fs.path.basename(self.inbox)) catch {};
        self.lifetime.close(self.io);
        self.directory.deleteFile(self.io, &self.id) catch {};
        self.directory.close(self.io);
        self.allocator.free(self.inbox);
        self.allocator.destroy(self);
    }

    fn publish(ctx: *anyopaque, request: base.IUpdateRequest) !void {
        const self: *Self = @ptrCast(@alignCast(ctx));
        var message: Io.Writer.Allocating = .init(self.allocator);
        defer message.deinit();
        var entries = self.directory.iterate();
        while (try entries.next(self.io)) |entry| {
            if (entry.kind != .file or entry.name.len != self.id.len + suffix.len or !std.mem.endsWith(u8, entry.name, suffix)) continue;
            const id = entry.name[0..self.id.len];
            if (std.mem.eql(u8, id, &self.id) or !isId(id)) continue;
            if (message.written().len == 0) {
                if (request.insert) |insert| try writeKeys(&message.writer, insert);
                if (request.delete) |delete| try writeKeys(&message.writer, delete);
            }
            self.send(id, entry.name, message.written()) catch |err| switch (err) {
                error.FileNotFound => continue, // subscriber closed concurrently
                else => std.log.scoped(.storage).warn("Cannot notify storage subscriber: {s}", .{@errorName(err)}),
            };
        }
    }

    fn isId(id: []const u8) bool {
        for (id) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }

    fn writeKeys(writer: *Io.Writer, map: anytype) !void {
        var keys = map.keyIterator();
        while (keys.next()) |key| {
            try std.json.Stringify.value(key.*, .{}, writer);
            try writer.writeByte('\n');
        }
    }

    fn send(self: *Self, id: []const u8, name: []const u8, bytes: []const u8) !void {
        const io = self.io;
        const owner = try self.directory.openFile(io, id, .{ .mode = .read_write, .follow_symlinks = false });
        defer owner.close(io);
        if (try owner.tryLock(io, .exclusive)) {
            // A crashed window left its subscription behind.
            self.directory.deleteFile(io, name) catch {};
            self.directory.deleteFile(io, id) catch {};
            return;
        }
        const file = try self.directory.openFile(io, name, .{ .mode = .read_write, .lock = .exclusive, .follow_symlinks = false });
        defer file.close(io);
        try file.writePositionalAll(io, bytes, try file.length(io));
    }

    fn onDidChangeStorage(_: files.FileChangesEvent, self: *Self) !void {
        self.timer.schedule(time.milliTimestamp(self.timer.queue.?.workerIo()) + storage_change_debounce_time);
    }

    fn deliver(ctx: *anyopaque, _: i64, _: bool) bool {
        const self: *Self = @ptrCast(@alignCast(ctx));
        self.deliverChanges() catch |err| std.log.scoped(.storage).warn("Cannot deliver storage changes: {s}", .{@errorName(err)});
        return false;
    }

    fn drain(self: *Self, a: Allocator) ![]const u8 {
        const name = std.fs.path.basename(self.inbox);
        // Truncation itself wakes the watcher. Avoid opening an empty inbox
        // for writing again (inotify also signals close-after-write).
        if ((try self.directory.statFile(self.io, name, .{ .follow_symlinks = false })).size == 0) return "";
        const file = try self.directory.openFile(self.io, name, .{ .mode = .read_write, .lock = .exclusive, .follow_symlinks = false });
        defer file.close(self.io);
        const len = try file.length(self.io);
        if (len == 0) return "";
        const bytes = try a.alloc(u8, @intCast(len));
        if (try file.readPositionalAll(self.io, bytes, 0) != len) return error.EndOfStream;
        try file.setLength(self.io, 0);
        return bytes;
    }

    fn deliverChanges(self: *Self) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var lines = std.mem.tokenizeScalar(u8, try self.drain(a), '\n');
        var keys: std.StringArrayHashMapUnmanaged(void) = .empty;
        while (lines.next()) |line| {
            const key = std.json.parseFromSliceLeaky([]const u8, a, line, .{}) catch continue;
            try keys.put(a, key, {});
        }
        if (keys.count() == 0) return;
        const items = try self.client.database.getItemsByKeys(a, keys.keys());
        try self.client.onDidChangeStorage(keys.keys(), &items);
    }
};
