// Port of `src/vs/base/parts/storage/common/storage.ts`.
//
// Terminal adaptation: the promise-based API is synchronous. The upstream
// 100 ms `ThrottledDelayer` is kept as a deadline: an owner that supplies a
// `Clock` polls `poll`/`nextTimeout`, otherwise pending writes flush
// immediately. `whenFlushed`/promise sequencing is not needed by the
// synchronous `IStorageService` port. `MigratingStorage` (only used by the
// application-shared storage fallback) and the JS-only
// `isStorageItemsChangeEvent` guard are not ported.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../common/event.zig").Emitter;

pub const StorageHint = enum {
    /// The storage does not exist on disk yet (avoids an initial load).
    storage_does_not_exist,
    /// The storage is backed by memory only.
    storage_in_memory,
};

pub const IStorageOptions = struct {
    hint: ?StorageHint = null,
};

/// Owned string map: keys and values are allocated with the storage allocator.
pub const StringMap = std.StringHashMap([]u8);
/// Owned key set.
pub const KeySet = std.StringHashMap(void);

pub const IUpdateRequest = struct {
    /// Borrowed for the duration of the update.
    insert: ?*const StringMap = null,
    /// Borrowed for the duration of the update.
    delete: ?*const KeySet = null,
};

pub const IStorageItemsChangeEvent = struct {
    /// Borrowed for the duration of the event.
    changed: ?*const StringMap = null,
    /// Borrowed for the duration of the event.
    deleted: ?*const KeySet = null,
};

pub const IStorageDatabase = struct {
    context: *anyopaque,
    /// Upstream `Event.None` when the database has no external clients.
    on_did_change_items_external: ?*Emitter(IStorageItemsChangeEvent) = null,

    get_items: *const fn (*anyopaque, Allocator) anyerror!StringMap,
    update_items: *const fn (*anyopaque, IUpdateRequest) anyerror!void,
    optimize: *const fn (*anyopaque) anyerror!void,
    close: *const fn (*anyopaque, ?Recovery) anyerror!void,

    /// Upstream `close(recovery?: () => Map<string, string>)`.
    pub const Recovery = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque, Allocator) anyerror!StringMap,
    };
};

pub const IStorageChangeEvent = struct {
    /// Borrowed for the duration of the event.
    key: []const u8,
    /// The change came from another client (or sync/profiles).
    external: bool = false,
};

pub const StorageValue = union(enum) {
    string: []const u8,
    boolean: bool,
    number: f64,
    /// Storing null/undefined removes the key (upstream `isUndefinedOrNull`).
    null_value,
    undefined_value,
    object: std.json.Value,
};

pub const StorageState = enum { none, initialized, closed };

pub const Clock = struct {
    context: *anyopaque,
    now: *const fn (*anyopaque) i64,
};

pub const Storage = struct {
    const Self = @This();

    const DEFAULT_FLUSH_DELAY: i64 = 100;

    allocator: Allocator,
    database: IStorageDatabase,
    options: IStorageOptions,
    clock: ?Clock = null,
    state: StorageState = .none,
    cache: StringMap,
    pending_inserts: StringMap,
    pending_deletes: KeySet,
    /// Upstream flush delayer deadline.
    deadline_ms: ?i64 = null,
    on_did_change_storage: Emitter(IStorageChangeEvent),
    external_subscription: ?Emitter(IStorageItemsChangeEvent).ListenerId = null,

    pub fn create(allocator: Allocator, database: IStorageDatabase, options: IStorageOptions, clock: ?Clock) !Storage {
        var storage = Self{
            .allocator = allocator,
            .database = database,
            .options = options,
            .clock = clock,
            .cache = StringMap.init(allocator),
            .pending_inserts = StringMap.init(allocator),
            .pending_deletes = KeySet.init(allocator),
            .on_did_change_storage = Emitter(IStorageChangeEvent).init(allocator),
        };
        errdefer storage.freeState();
        return storage;
    }

    pub fn deinit(self: *Self) void {
        if (self.database.on_did_change_items_external) |emitter| {
            if (self.external_subscription) |id| emitter.unlisten(id);
        }
        self.external_subscription = null;
        self.freeState();
        self.* = undefined;
    }

    fn freeState(self: *Self) void {
        freeStringMap(self.allocator, &self.cache);
        freeStringMap(self.allocator, &self.pending_inserts);
        freeKeySet(self.allocator, &self.pending_deletes);
        self.on_did_change_storage.deinit();
    }

    fn registerListeners(self: *Self) void {
        const emitter = self.database.on_did_change_items_external orelse return;
        self.external_subscription = emitter.listen(self, onDidChangeItemsExternal) catch null;
    }

    fn onDidChangeItemsExternal(event: IStorageItemsChangeEvent, self: *Self) !void {
        // Upstream pauses the change emitter and replays the events once the
        // external values are applied to the cache. Collect first, emit after.
        var changed_keys = std.array_list.Managed([]const u8).init(self.allocator);
        defer changed_keys.deinit();
        if (event.changed) |changed| {
            var iterator = changed.iterator();
            while (iterator.next()) |entry| {
                if (self.state == .closed) return;
                if (self.acceptExternal(entry.key_ptr.*, entry.value_ptr.*)) {
                    try changed_keys.append(entry.key_ptr.*);
                }
            }
        }
        if (event.deleted) |deleted| {
            var iterator = deleted.iterator();
            while (iterator.next()) |entry| {
                if (self.state == .closed) return;
                if (self.acceptExternal(entry.key_ptr.*, null)) {
                    try changed_keys.append(entry.key_ptr.*);
                }
            }
        }
        for (changed_keys.items) |key| {
            try self.on_did_change_storage.fire(.{ .key = key, .external = true });
        }
    }

    fn acceptExternal(self: *Self, key: []const u8, value: ?[]const u8) bool {
        if (self.state == .closed) return false;
        if (value) |new_value| {
            if (self.cache.get(key)) |current| {
                if (std.mem.eql(u8, current, new_value)) return false;
                const owned = self.allocator.dupe(u8, new_value) catch return false;
                self.allocator.free(current);
                self.cache.getEntry(key).?.value_ptr.* = owned;
                return true;
            }
            const owned_key = self.allocator.dupe(u8, key) catch return false;
            const owned_value = self.allocator.dupe(u8, new_value) catch {
                self.allocator.free(owned_key);
                return false;
            };
            self.cache.put(owned_key, owned_value) catch {
                self.allocator.free(owned_key);
                self.allocator.free(owned_value);
                return false;
            };
            return true;
        }
        if (self.cache.fetchRemove(key)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value);
            return true;
        }
        return false;
    }

    pub fn items(self: *const Self) *const StringMap {
        return &self.cache;
    }

    pub fn size(self: *const Self) usize {
        return self.cache.count();
    }

    pub fn init(self: *Self) !void {
        if (self.state != .none) return;
        // Listeners must be registered once the storage lives at its final
        // address; `create` returns by value, so this cannot happen there.
        self.registerListeners();
        self.state = .initialized;
        if (self.options.hint == .storage_does_not_exist) return;
        self.cache = try self.database.get_items(self.database.context, self.allocator);
    }

    pub fn get(self: *const Self, key: []const u8) ?[]const u8 {
        return self.cache.get(key);
    }

    pub fn getBoolean(self: *const Self, key: []const u8) ?bool {
        const value = self.get(key) orelse return null;
        return std.mem.eql(u8, value, "true");
    }

    pub fn getNumber(self: *const Self, key: []const u8) ?f64 {
        const value = self.get(key) orelse return null;
        // Upstream uses `parseInt(value, 10)`.
        const parsed = std.fmt.parseInt(i64, value, 10) catch return null;
        return @floatFromInt(parsed);
    }

    /// Parsed JSON object; the caller owns the result and must call `deinit`.
    pub fn getObject(self: *const Self, allocator: Allocator, key: []const u8) !?std.json.Parsed(std.json.Value) {
        const value = self.get(key) orelse return null;
        return try std.json.parseFromSlice(std.json.Value, allocator, value, .{});
    }

    pub fn set(self: *Self, key: []const u8, value: StorageValue, external: bool) !void {
        if (self.state == .closed) return;

        // Undefined/null remove the key.
        switch (value) {
            .null_value, .undefined_value => return self.delete(key, external),
            else => {},
        }

        const value_str = try serializeValue(self.allocator, value);
        var value_owned = true;
        errdefer if (value_owned) self.allocator.free(value_str);

        // Return early if the value is already set.
        if (self.cache.get(key)) |current| {
            if (std.mem.eql(u8, current, value_str)) {
                self.allocator.free(value_str);
                return;
            }
        }

        try self.setCache(key, value_str);
        value_owned = false; // the cache owns the value now
        try self.setPendingInsert(key, value_str);
        self.removePendingDelete(key);

        try self.on_did_change_storage.fire(.{ .key = key, .external = external });
        try self.doFlush(DEFAULT_FLUSH_DELAY);
    }

    pub fn delete(self: *Self, key: []const u8, external: bool) !void {
        if (self.state == .closed) return;

        const removed = self.cache.fetchRemove(key) orelse return;
        self.allocator.free(removed.key);
        self.allocator.free(removed.value);

        try self.setPendingDelete(key);
        self.removePendingInsert(key);

        try self.on_did_change_storage.fire(.{ .key = key, .external = external });
        try self.doFlush(DEFAULT_FLUSH_DELAY);
    }

    pub fn optimize(self: *Self) !void {
        if (self.state == .closed) return;
        try self.flushPending();
        try self.database.optimize(self.database.context);
    }

    pub fn close(self: *Self) !void {
        if (self.state == .closed) return;
        self.state = .closed;
        // Always try to flush, then close even when flushing fails so that the
        // database is not left open. Recovery hands our cache to the database.
        self.flushPending() catch {};
        try self.database.close(self.database.context, .{ .context = self, .run = recoveryItems });
    }

    fn recoveryItems(context: *anyopaque, allocator: Allocator) anyerror!StringMap {
        const self: *Self = @ptrCast(@alignCast(context));
        return try cloneStringMap(allocator, &self.cache);
    }

    pub fn hasPending(self: *const Self) bool {
        return self.pending_inserts.count() > 0 or self.pending_deletes.count() > 0;
    }

    /// Synchronous `flush(delay)`: the owner calls this before shutdown.
    pub fn flush(self: *Self) !void {
        self.deadline_ms = null;
        try self.flushPending();
    }

    /// Runs the delayed flush once its deadline passed. Returns whether a
    /// flush ran (upstream `ThrottledDelayer.poll`).
    pub fn poll(self: *Self, now_ms: i64) !bool {
        const deadline = self.deadline_ms orelse return false;
        if (now_ms < deadline) return false;
        self.deadline_ms = null;
        try self.flushPending();
        return true;
    }

    pub fn nextTimeout(self: *const Self, now_ms: i64) ?u32 {
        const deadline = self.deadline_ms orelse return null;
        if (deadline <= now_ms) return 0;
        const remaining = deadline - now_ms;
        if (remaining > std.math.maxInt(u32)) return std.math.maxInt(u32);
        return @intCast(remaining);
    }

    pub fn isInMemory(self: *const Self) bool {
        return self.options.hint == .storage_in_memory;
    }

    fn flushPending(self: *Self) !void {
        if (!self.hasPending()) return;

        var inserts = self.pending_inserts;
        var deletes = self.pending_deletes;
        self.pending_inserts = StringMap.init(self.allocator);
        self.pending_deletes = KeySet.init(self.allocator);
        defer freeStringMap(self.allocator, &inserts);
        defer freeKeySet(self.allocator, &deletes);

        try self.database.update_items(self.database.context, .{ .insert = &inserts, .delete = &deletes });
    }

    fn doFlush(self: *Self, delay_ms: i64) !void {
        if (self.options.hint == .storage_in_memory) return self.flushPending();
        if (self.clock) |clock| {
            self.deadline_ms = clock.now(clock.context) + delay_ms;
            return;
        }
        try self.flushPending();
    }

    fn setCache(self: *Self, key: []const u8, value: []u8) !void {
        if (self.cache.getEntry(key)) |entry| {
            self.allocator.free(entry.value_ptr.*);
            entry.value_ptr.* = value;
            return;
        }
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        try self.cache.put(owned_key, value);
    }

    fn setPendingInsert(self: *Self, key: []const u8, value: []const u8) !void {
        if (self.pending_inserts.getEntry(key)) |entry| {
            self.allocator.free(entry.value_ptr.*);
            entry.value_ptr.* = try self.allocator.dupe(u8, value);
            return;
        }
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        const owned_value = try self.allocator.dupe(u8, value);
        errdefer self.allocator.free(owned_value);
        try self.pending_inserts.put(owned_key, owned_value);
    }

    fn removePendingInsert(self: *Self, key: []const u8) void {
        if (self.pending_inserts.fetchRemove(key)) |removed| {
            self.allocator.free(removed.key);
            self.allocator.free(removed.value);
        }
    }

    fn setPendingDelete(self: *Self, key: []const u8) !void {
        if (self.pending_deletes.contains(key)) return;
        try self.pending_deletes.put(try self.allocator.dupe(u8, key), {});
    }

    fn removePendingDelete(self: *Self, key: []const u8) void {
        if (self.pending_deletes.fetchRemove(key)) |removed| self.allocator.free(removed.key);
    }
};

pub const InMemoryStorageDatabase = struct {
    allocator: Allocator,
    items: StringMap,

    pub fn init(allocator: Allocator) InMemoryStorageDatabase {
        return .{ .allocator = allocator, .items = StringMap.init(allocator) };
    }

    pub fn deinit(self: *InMemoryStorageDatabase) void {
        freeStringMap(self.allocator, &self.items);
    }

    pub fn interface(self: *InMemoryStorageDatabase) IStorageDatabase {
        return .{
            .context = self,
            .on_did_change_items_external = null,
            .get_items = getItems,
            .update_items = updateItems,
            .optimize = optimize,
            .close = close,
        };
    }

    fn getItems(context: *anyopaque, allocator: Allocator) anyerror!StringMap {
        const self: *InMemoryStorageDatabase = @ptrCast(@alignCast(context));
        return try cloneStringMap(allocator, &self.items);
    }

    fn updateItems(context: *anyopaque, request: IUpdateRequest) anyerror!void {
        const self: *InMemoryStorageDatabase = @ptrCast(@alignCast(context));
        if (request.insert) |insert| {
            var iterator = insert.iterator();
            while (iterator.next()) |entry| {
                if (self.items.getEntry(entry.key_ptr.*)) |existing| {
                    self.allocator.free(existing.value_ptr.*);
                    existing.value_ptr.* = try self.allocator.dupe(u8, entry.value_ptr.*);
                } else {
                    const owned_key = try self.allocator.dupe(u8, entry.key_ptr.*);
                    errdefer self.allocator.free(owned_key);
                    const owned_value = try self.allocator.dupe(u8, entry.value_ptr.*);
                    errdefer self.allocator.free(owned_value);
                    try self.items.put(owned_key, owned_value);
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
    }

    fn optimize(_: *anyopaque) anyerror!void {}
    fn close(_: *anyopaque, _: ?IStorageDatabase.Recovery) anyerror!void {}
};

fn serializeValue(allocator: Allocator, value: StorageValue) ![]u8 {
    return switch (value) {
        .string => |text| allocator.dupe(u8, text),
        .number => |number| std.fmt.allocPrint(allocator, "{d}", .{number}),
        .boolean => |boolean| allocator.dupe(u8, if (boolean) "true" else "false"),
        .null_value, .undefined_value => unreachable,
        .object => |object| blk: {
            var out: std.Io.Writer.Allocating = .init(allocator);
            errdefer out.deinit();
            try std.json.Stringify.value(object, .{}, &out.writer);
            break :blk try out.toOwnedSlice();
        },
    };
}

pub fn freeStringMap(allocator: Allocator, map: *StringMap) void {
    var iterator = map.iterator();
    while (iterator.next()) |entry| {
        allocator.free(entry.key_ptr.*);
        allocator.free(entry.value_ptr.*);
    }
    map.deinit();
}

pub fn freeKeySet(allocator: Allocator, set: *KeySet) void {
    var iterator = set.iterator();
    while (iterator.next()) |entry| allocator.free(entry.key_ptr.*);
    set.deinit();
}

pub fn cloneStringMap(allocator: Allocator, source: *const StringMap) !StringMap {
    var copy = StringMap.init(allocator);
    errdefer freeStringMap(allocator, &copy);
    var iterator = source.iterator();
    while (iterator.next()) |entry| {
        const owned_key = try allocator.dupe(u8, entry.key_ptr.*);
        errdefer allocator.free(owned_key);
        const owned_value = try allocator.dupe(u8, entry.value_ptr.*);
        errdefer allocator.free(owned_value);
        try copy.put(owned_key, owned_value);
    }
    return copy;
}
