// Terminal-only `IStorageDatabase` backed by an atomic JSON state file.
//
// Upstream stores PROFILE and APPLICATION state in `state.vscdb` (SQLite); the
// terminal profile keeps its existing JSON state files for those scopes. The
// file format is the storage library's key/value rows; the `target` column is
// only read from legacy files and migrated by the storage service into the
// `__$__targetStorageMarker` row.
const std = @import("std");
const Allocator = std.mem.Allocator;
const base = @import("../../../base/parts/storage/common/storage.zig");

pub const JsonStorageDatabase = struct {
    allocator: Allocator,
    io: std.Io,
    path: []u8,
    items: base.StringMap,
    /// Targets found in a legacy file (`[{ key, value, target }]`) so the
    /// storage service can migrate them into `TARGET_KEY`.
    legacy_targets: std.StringHashMap(u32),
    dirty: bool = false,

    const Entry = struct {
        key: []const u8,
        value: []const u8,
        target: ?u32 = null,
    };

    pub fn open(allocator: Allocator, io: std.Io, path: []const u8) !JsonStorageDatabase {
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        var self = JsonStorageDatabase{
            .allocator = allocator,
            .io = io,
            .path = owned_path,
            .items = base.StringMap.init(allocator),
            .legacy_targets = std.StringHashMap(u32).init(allocator),
        };
        errdefer self.clear();

        const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => return self,
            else => return err,
        };
        defer allocator.free(bytes);

        const parsed = std.json.parseFromSlice([]Entry, allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return self;
        defer parsed.deinit();
        for (parsed.value) |entry| {
            if (std.mem.eql(u8, entry.key, "__$__targetStorageMarker")) {
                // Written by a newer build; keep the row verbatim.
            } else if (entry.target) |target| {
                try self.legacy_targets.put(try allocator.dupe(u8, entry.key), target);
            }
            const key = try allocator.dupe(u8, entry.key);
            errdefer allocator.free(key);
            const value = try allocator.dupe(u8, entry.value);
            errdefer allocator.free(value);
            try self.items.put(key, value);
        }
        return self;
    }

    pub fn deinit(self: *JsonStorageDatabase) void {
        self.clear();
        self.allocator.free(self.path);
        self.* = undefined;
    }

    fn clear(self: *JsonStorageDatabase) void {
        base.freeStringMap(self.allocator, &self.items);
        var targets = self.legacy_targets.iterator();
        while (targets.next()) |entry| self.allocator.free(entry.key_ptr.*);
        self.legacy_targets.deinit();
    }

    /// Moves the legacy target map to the caller, which owns and frees it.
    pub fn takeLegacyTargets(self: *JsonStorageDatabase) std.StringHashMap(u32) {
        const targets = self.legacy_targets;
        self.legacy_targets = std.StringHashMap(u32).init(self.allocator);
        return targets;
    }

    pub fn interface(self: *JsonStorageDatabase) base.IStorageDatabase {
        return .{
            .context = self,
            .on_did_change_items_external = null,
            .get_items = getItems,
            .update_items = updateItems,
            .optimize = optimize,
            .close = close,
        };
    }

    fn getItems(context: *anyopaque, allocator: Allocator) anyerror!base.StringMap {
        const self: *JsonStorageDatabase = @ptrCast(@alignCast(context));
        return base.cloneStringMap(allocator, &self.items);
    }

    fn updateItems(context: *anyopaque, request: base.IUpdateRequest) anyerror!void {
        const self: *JsonStorageDatabase = @ptrCast(@alignCast(context));
        if (request.insert) |insert| {
            var iterator = insert.iterator();
            while (iterator.next()) |entry| {
                if (self.items.getEntry(entry.key_ptr.*)) |existing| {
                    self.allocator.free(existing.value_ptr.*);
                    existing.value_ptr.* = try self.allocator.dupe(u8, entry.value_ptr.*);
                } else {
                    const key = try self.allocator.dupe(u8, entry.key_ptr.*);
                    errdefer self.allocator.free(key);
                    const value = try self.allocator.dupe(u8, entry.value_ptr.*);
                    errdefer self.allocator.free(value);
                    try self.items.put(key, value);
                }
            }
        }
        if (request.delete) |delete| {
            var iterator = delete.iterator();
            while (iterator.next()) |entry| {
                if (self.items.fetchRemove(entry.key_ptr.*)) |removed| {
                    self.allocator.free(removed.key);
                    self.allocator.free(removed.value);
                }
            }
        }
        try self.persist();
    }

    fn optimize(_: *anyopaque) anyerror!void {}

    fn close(context: *anyopaque, recovery: ?base.IStorageDatabase.Recovery) anyerror!void {
        const self: *JsonStorageDatabase = @ptrCast(@alignCast(context));
        if (recovery) |restore| {
            base.freeStringMap(self.allocator, &self.items);
            self.items = try restore.run(restore.context, self.allocator);
            try self.persist();
            return;
        }
        try self.persist();
    }

    fn persist(self: *JsonStorageDatabase) !void {
        var entries = std.array_list.Managed(Entry).init(self.allocator);
        defer entries.deinit();
        var iterator = self.items.iterator();
        while (iterator.next()) |entry| {
            try entries.append(.{ .key = entry.key_ptr.*, .value = entry.value_ptr.* });
        }
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, entries.items, .{});
        defer self.allocator.free(bytes);
        if (std.fs.path.dirname(self.path)) |directory| try std.Io.Dir.cwd().createDirPath(self.io, directory);
        var atomic = try std.Io.Dir.cwd().createFileAtomic(self.io, self.path, .{ .replace = true });
        defer atomic.deinit(self.io);
        try atomic.file.writeStreamingAll(self.io, bytes);
        try atomic.replace(self.io);
    }
};
