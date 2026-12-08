// Terminal subset of
// `src/vs/workbench/services/workingCopy/common/workingCopyBackupService.ts`.
//
// The native host supplies a workspace backup directory. Atomic files hold
// content and metadata together; tests can use the in-memory implementation.
const std = @import("std");
const Allocator = std.mem.Allocator;

const backup_mod = @import("./workingCopyBackup.zig");
const WorkingCopyBackup = backup_mod.WorkingCopyBackup;
const WorkingCopyBackupIdentifier = backup_mod.WorkingCopyBackupIdentifier;
const Emitter = @import("../../../../base/common/event.zig").Emitter;

pub const WorkingCopyBackupService = struct {
    allocator: Allocator,
    entries: std.StringHashMap(Entry),
    on_did_change_backup: Emitter([]const u8),
    disk: ?struct { io: std.Io, root: []u8, lock: std.Io.File } = null,

    const Entry = struct {
        identifier: WorkingCopyBackupIdentifier,
        content: []u8,
        meta: ?[]u8,
        version: ?u64,
    };

    pub fn init(allocator: Allocator) WorkingCopyBackupService {
        return .{
            .allocator = allocator,
            .entries = std.StringHashMap(Entry).init(allocator),
            .on_did_change_backup = Emitter([]const u8).init(allocator),
        };
    }

    const Record = struct {
        identifier: WorkingCopyBackupIdentifier,
        content: []const u8,
        meta: ?[]const u8 = null,
        version: ?u64 = null,
    };

    pub fn initPersistent(allocator: Allocator, io: std.Io, root: []const u8) !WorkingCopyBackupService {
        var self = init(allocator);
        errdefer self.deinit();
        try std.Io.Dir.cwd().createDirPath(io, root);
        var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        const lock = try dir.createFile(io, "window.lock", .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
        errdefer lock.close(io);
        var iterator = dir.iterate();
        while (try iterator.next(io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".backup")) continue;
            const bytes = try dir.readFileAlloc(io, entry.name, allocator, .unlimited);
            defer allocator.free(bytes);
            const parsed = std.json.parseFromSlice(Record, allocator, bytes, .{}) catch |err| {
                std.log.err("Cannot read working copy backup {s}: {s}", .{ entry.name, @errorName(err) });
                continue;
            };
            defer parsed.deinit();
            const record = parsed.value;
            try self.put(record.identifier, record.content, record.meta, record.version);
        }
        self.disk = .{ .io = io, .root = try allocator.dupe(u8, root), .lock = lock };
        return self;
    }

    pub fn identifiers(self: *const WorkingCopyBackupService, allocator: Allocator) ![]WorkingCopyBackupIdentifier {
        const result = try allocator.alloc(WorkingCopyBackupIdentifier, self.entries.count());
        var iterator = self.entries.valueIterator();
        var i: usize = 0;
        // Caller supplies an arena for the identifier snapshot.
        while (iterator.next()) |entry| : (i += 1) {
            result[i] = .{ .resource = try allocator.dupe(u8, entry.identifier.resource), .type_id = try allocator.dupe(u8, entry.identifier.type_id) };
        }
        return result;
    }

    fn diskPath(self: *const WorkingCopyBackupService, identifier: WorkingCopyBackupIdentifier) ![]u8 {
        const key = try makeKey(self.allocator, identifier);
        defer self.allocator.free(key);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(key, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        const name = try std.fmt.allocPrint(self.allocator, "{s}.backup", .{&hex});
        defer self.allocator.free(name);
        return std.fs.path.join(self.allocator, &.{ self.disk.?.root, name });
    }

    pub fn deinit(self: *WorkingCopyBackupService) void {
        self.clear();
        self.entries.deinit();
        self.on_did_change_backup.deinit();
        if (self.disk) |disk| {
            disk.lock.close(disk.io);
            self.allocator.free(disk.root);
        }
    }

    fn clear(self: *WorkingCopyBackupService) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.value_ptr.content);
            if (entry.value_ptr.meta) |meta| self.allocator.free(meta);
            self.allocator.free(entry.value_ptr.identifier.resource);
            self.allocator.free(entry.value_ptr.identifier.type_id);
            self.allocator.free(entry.key_ptr.*);
        }
        self.entries.clearRetainingCapacity();
    }

    fn makeKey(allocator: Allocator, identifier: WorkingCopyBackupIdentifier) ![]u8 {
        return try std.fmt.allocPrint(allocator, "{s}\x00{s}", .{ identifier.type_id, identifier.resource });
    }

    pub fn backup(self: *WorkingCopyBackupService, identifier: WorkingCopyBackupIdentifier, content: []const u8, meta: ?[]const u8) !void {
        try self.backupVersion(identifier, content, meta, null);
    }

    pub fn backupVersion(self: *WorkingCopyBackupService, identifier: WorkingCopyBackupIdentifier, content: []const u8, meta: ?[]const u8, version: ?u64) !void {
        if (self.disk) |disk| {
            const path = try self.diskPath(identifier);
            defer self.allocator.free(path);
            const bytes = try std.json.Stringify.valueAlloc(self.allocator, Record{ .identifier = identifier, .content = content, .meta = meta, .version = version }, .{});
            defer self.allocator.free(bytes);
            const permissions: std.Io.File.Permissions = if (@hasDecl(std.Io.File.Permissions, "fromMode")) std.Io.File.Permissions.fromMode(0o600) else .default_file;
            var atomic = try std.Io.Dir.cwd().createFileAtomic(disk.io, path, .{ .replace = true, .permissions = permissions });
            defer atomic.deinit(disk.io);
            try atomic.file.writeStreamingAll(disk.io, bytes);
            try atomic.file.sync(disk.io);
            try atomic.replace(disk.io);
        }
        try self.put(identifier, content, meta, version);
        try self.on_did_change_backup.fire(identifier.resource);
    }

    fn put(self: *WorkingCopyBackupService, identifier: WorkingCopyBackupIdentifier, content: []const u8, meta: ?[]const u8, version: ?u64) !void {
        const key = try makeKey(self.allocator, identifier);
        errdefer self.allocator.free(key);
        const resource = try self.allocator.dupe(u8, identifier.resource);
        errdefer self.allocator.free(resource);
        const type_id = try self.allocator.dupe(u8, identifier.type_id);
        errdefer self.allocator.free(type_id);
        const bytes = try self.allocator.dupe(u8, content);
        errdefer self.allocator.free(bytes);
        const metadata = if (meta) |value| try self.allocator.dupe(u8, value) else null;
        errdefer if (metadata) |value| self.allocator.free(value);
        const entry: Entry = .{ .identifier = .{ .resource = resource, .type_id = type_id }, .content = bytes, .meta = metadata, .version = version };
        if (try self.entries.fetchPut(key, entry)) |old| {
            self.freeEntry(old.value);
            self.allocator.free(key);
        }
    }

    fn freeEntry(self: *WorkingCopyBackupService, entry: Entry) void {
        self.allocator.free(entry.identifier.resource);
        self.allocator.free(entry.identifier.type_id);
        self.allocator.free(entry.content);
        if (entry.meta) |meta| self.allocator.free(meta);
    }

    pub fn getBackup(self: *const WorkingCopyBackupService, identifier: WorkingCopyBackupIdentifier) ?WorkingCopyBackup {
        const key = makeKey(self.allocator, identifier) catch return null;
        defer self.allocator.free(key);
        const entry = self.entries.get(key) orelse return null;
        return .{ .content = entry.content, .meta = entry.meta, .version = entry.version };
    }

    pub fn hasBackup(self: *const WorkingCopyBackupService, identifier: WorkingCopyBackupIdentifier) bool {
        return self.getBackup(identifier) != null;
    }

    pub fn discardBackup(self: *WorkingCopyBackupService, identifier: WorkingCopyBackupIdentifier) void {
        self.discard(identifier) catch |err| std.log.err("Cannot discard working copy backup: {s}", .{@errorName(err)});
    }

    pub fn discard(self: *WorkingCopyBackupService, identifier: WorkingCopyBackupIdentifier) !void {
        if (self.disk) |disk| {
            const path = try self.diskPath(identifier);
            defer self.allocator.free(path);
            std.Io.Dir.cwd().deleteFile(disk.io, path) catch |err| if (err != error.FileNotFound) return err;
        }
        const key = makeKey(self.allocator, identifier) catch return;
        defer self.allocator.free(key);
        if (self.entries.fetchRemove(key)) |removed| {
            defer self.freeEntry(removed.value);
            defer self.allocator.free(removed.key);
            self.on_did_change_backup.fire(removed.value.identifier.resource) catch {};
        }
    }

    pub fn deleteBackups(self: *WorkingCopyBackupService, resource: []const u8) void {
        var keys: std.ArrayList([]u8) = .empty;
        defer {
            for (keys.items) |key| self.allocator.free(key);
            keys.deinit(self.allocator);
        }
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            if (std.mem.eql(u8, entry.value_ptr.identifier.resource, resource)) {
                const key = self.allocator.dupe(u8, entry.key_ptr.*) catch continue;
                keys.append(self.allocator, key) catch self.allocator.free(key);
            }
        }
        for (keys.items) |key| {
            if (self.entries.get(key)) |entry| self.discardBackup(entry.identifier);
        }
    }

    pub fn backupCount(self: *const WorkingCopyBackupService) usize {
        return self.entries.count();
    }
};
