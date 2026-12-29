// Port of `src/vs/platform/storage/common/storage.ts`.
//
// Terminal adaptations: each scope keeps a `base/parts/storage` `Storage`
// cache over an `IStorageDatabase`. WORKSPACE uses its per-folder
// `state.vscdb`; PROFILE and APPLICATION use `state.vscdb` and
// `application.state.vscdb` in the profile's global storage and import the
// terminal's former JSON files once. APPLICATION_SHARED uses a separate
// sharedStorage/state.vscdb under the terminal's user data directory.
// Desktop windows subscribe to application, shared and profile changes via
// storageIpc. Workspace storage stays local. The native database commits
// synchronously. Profile switching and the idle flush scheduler are omitted.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../base/common/event.zig").Emitter;
const base_storage = @import("../../../base/parts/storage/common/storage.zig");
const sqlite_storage = @import("../../../base/parts/storage/node/storage.zig");
const ipc = @import("storageIpc.zig");

/// The native profile uses the ordered folder resources to identify a workspace.
pub fn workspaceFolderStatePath(allocator: Allocator, root: []const u8, folders: []const @import("../../workspace/common/workspace.zig").WorkspaceFolder, filename: []const u8) ![]u8 {
    var hash = std.hash.Wyhash.init(0);
    for (folders) |folder| {
        hash.update(folder.resource);
        hash.update(&.{0});
    }
    var key: [16]u8 = undefined;
    const id = try std.fmt.bufPrint(&key, "{x:0>16}", .{hash.final()});
    return std.fs.path.join(allocator, &.{ root, id, filename });
}

/// State file for a window's workspace, or null when the window has no
/// workspace identity. A folder workspace uses the ordered folder resources as
/// its identity; an empty window uses its `--session` file so a restored window
/// keeps its own state under `<user-data-dir>/User/workspaceStorage/<id>/`.
pub fn workspaceStatePath(
    allocator: Allocator,
    io: std.Io,
    profile: []const u8,
    folders: []const @import("../../workspace/common/workspace.zig").WorkspaceFolder,
    session: ?[]const u8,
    filename: []const u8,
) !?[]u8 {
    if (folders.len > 0) {
        const root = try std.fs.path.join(allocator, &.{ profile, "User", "workspaceStorage" });
        defer allocator.free(root);
        return try workspaceFolderStatePath(allocator, root, folders, filename);
    }
    const session_path = session orelse return null;
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", allocator);
    defer allocator.free(absolute);
    const resolved = try std.fs.path.resolve(allocator, &.{ absolute, session_path });
    defer allocator.free(resolved);
    var key: [16]u8 = undefined;
    const id = try std.fmt.bufPrint(&key, "{x:0>16}", .{std.hash.Wyhash.hash(0, resolved)});
    return try std.fs.path.join(allocator, &.{ profile, "User", "workspaceStorage", id, filename });
}

/// Native file adapter for machine-local workspace and profile state.
pub fn readStateFile(comptime T: type, allocator: Allocator, io: std.Io, path: []const u8) !?std.json.Parsed(T) {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer allocator.free(bytes);
    return try std.json.parseFromSlice(T, allocator, bytes, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
}

pub fn writeStateFile(allocator: Allocator, io: std.Io, path: []const u8, value: anytype) !void {
    const bytes = try std.json.Stringify.valueAlloc(allocator, value, .{});
    defer allocator.free(bytes);
    try writeStateFileRaw(io, path, bytes);
}

/// Writes an already-serialized state value atomically. Profile-state adapters
/// that project a raw storage value (for example the extension enablement
/// keys) use this instead of re-serializing.
pub fn writeStateFileRaw(io: std.Io, path: []const u8, bytes: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    if (std.fs.path.dirname(path)) |dir| try cwd.createDirPath(io, dir);
    var atomic = try cwd.createFileAtomic(io, path, .{ .replace = true });
    defer atomic.deinit(io);
    try atomic.file.writeStreamingAll(io, bytes);
    try atomic.replace(io);
}

pub const StorageScope = enum(i8) {
    application_shared = -2,
    application = -1,
    profile = 0,
    workspace = 1,
};

pub const StorageTarget = enum { user, machine };

pub const WillSaveStateReason = enum { none, shutdown };

pub const StorageValue = union(enum) {
    string: []const u8,
    number: f64,
    boolean: bool,
    /// Storing `null`/`undefined` removes the key (upstream
    /// `isUndefinedOrNull`).
    null_value,
    undefined_value,
    object: std.json.Value,
};

pub const IStorageEntry = struct {
    key: []const u8,
    value: StorageValue,
    scope: StorageScope,
    target: StorageTarget,
};

pub const IStorageValueChangeEvent = struct {
    scope: StorageScope,
    /// Borrowed for the duration of the change callback.
    key: []const u8,
    target: ?StorageTarget,
    external: bool,
};

pub const IStorageTargetChangeEvent = struct {
    scope: StorageScope,
};

pub const IWillSaveStateEvent = struct {
    reason: WillSaveStateReason,
};

/// Portable state-flush subset of IStorageService.
pub const storage_service_id = @import("../../instantiation/common/instantiation.zig").ServiceIdentifier(IStorageService, "storageService");

pub const IStorageService = struct {
    context: *anyopaque,
    flush_fn: *const fn (*anyopaque, WillSaveStateReason) anyerror!void,
    on_will_save_state: *Emitter(IWillSaveStateEvent),
    on_did_change_value: ?*Emitter(IStorageValueChangeEvent) = null,
    get_fn: ?*const fn (*anyopaque, []const u8, StorageScope, ?[]const u8) ?[]const u8 = null,
    store_fn: ?*const fn (*anyopaque, []const u8, StorageValue, StorageScope, StorageTarget) anyerror!void = null,
    remove_fn: ?*const fn (*anyopaque, []const u8, StorageScope) void = null,

    pub fn get(self: IStorageService, key: []const u8, scope: StorageScope, fallback: ?[]const u8) ?[]const u8 {
        if (self.get_fn) |read| return read(self.context, key, scope, fallback);
        return fallback;
    }

    pub fn store(self: IStorageService, key: []const u8, value: StorageValue, scope: StorageScope, target: StorageTarget) !void {
        if (self.store_fn) |write| try write(self.context, key, value, scope, target);
    }

    pub fn remove(self: IStorageService, key: []const u8, scope: StorageScope) void {
        if (self.remove_fn) |erase| erase(self.context, key, scope);
    }

    pub fn flush(self: IStorageService, reason: WillSaveStateReason) !void {
        try self.flush_fn(self.context, reason);
    }
};

pub const ParsedObject = std.json.Parsed(std.json.Value);

/// Upstream `IS_NEW_KEY` / `TARGET_KEY` rows.
pub const is_new_key = "__$__isNewStorageMarker";
pub const target_key = "__$__targetStorageMarker";

pub const StorageService = struct {
    const Self = @This();

    allocator: Allocator,
    /// A stable borrowed handle for service collections. Scope replacement
    /// does not change the emitter or the identity of the service.
    api: IStorageService = undefined,
    scopes: [4]ScopeStorage,
    channel_factory: ?ipc.Channel.Factory = null,
    key_targets: [4]?std.StringHashMap(StorageTarget) = .{ null, null, null, null },
    onDidChangeValue: Emitter(IStorageValueChangeEvent),
    onDidChangeTarget: Emitter(IStorageTargetChangeEvent),
    onWillSaveState: Emitter(IWillSaveStateEvent),
    filters: std.ArrayList(*ValueFilter),
    filter_ids: std.AutoHashMap(usize, FilterHandle),
    pending_events: std.ArrayList(PendingEvent),
    paused: usize = 0,
    initialized: bool = false,
    attached: [4]bool = .{ false, false, false, false },

    const PendingEvent = union(enum) {
        value: IStorageValueChangeEvent,
        target: IStorageTargetChangeEvent,
    };

    const ScopeListener = struct {
        service: *StorageService,
        scope: StorageScope,
    };

    const ScopeStorage = struct {
        storage: *base_storage.Storage,
        database: Database,
        client: ?*ipc.BaseProfileAwareStorageDatabaseClient,
        listener: *ScopeListener,

        const Database = union(enum) {
            in_memory: *base_storage.InMemoryStorageDatabase,
            sqlite: *sqlite_storage.SQLiteStorageDatabase,
        };

        fn deinit(self: *ScopeStorage, allocator: Allocator) void {
            self.storage.close() catch {};
            self.storage.deinit();
            allocator.destroy(self.storage);
            if (self.client) |client| client.deinit();
            switch (self.database) {
                .in_memory => |database| {
                    database.deinit();
                    allocator.destroy(database);
                },
                .sqlite => |database| {
                    database.deinit();
                    allocator.destroy(database);
                },
            }
            allocator.destroy(self.listener);
            self.* = undefined;
        }
    };

    pub const ValueListener = struct {
        context: *anyopaque,
        callback: *const fn (event: IStorageValueChangeEvent, context: *anyopaque) anyerror!void,
    };

    const FilterHandle = struct {
        filter: *ValueFilter,
    };

    const ValueFilter = struct {
        scope: StorageScope,
        key: ?[]u8,
        listener: ValueListener,
    };

    pub fn init(allocator: Allocator) !*StorageService {
        const self = try allocator.create(StorageService);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .scopes = undefined,
            .onDidChangeValue = Emitter(IStorageValueChangeEvent).init(allocator),
            .onDidChangeTarget = Emitter(IStorageTargetChangeEvent).init(allocator),
            .onWillSaveState = Emitter(IWillSaveStateEvent).init(allocator),
            .filters = .empty,
            .filter_ids = std.AutoHashMap(usize, FilterHandle).init(allocator),
            .pending_events = .empty,
        };
        self.api = self.interface();
        var created: usize = 0;
        errdefer {
            for (self.scopes[0..created]) |*scope| scope.deinit(allocator);
            self.onDidChangeValue.deinit();
            self.onDidChangeTarget.deinit();
            self.onWillSaveState.deinit();
            self.filters.deinit(self.allocator);
            self.filter_ids.deinit();
            self.pending_events.deinit(self.allocator);
        }
        for (0..4) |index| {
            const scope = scopeFromIndex(index);
            self.scopes[index] = try self.createScopeStorage(scope, .{ .in_memory = try self.createInMemoryDatabase() });
            created += 1;
        }
        return self;
    }

    pub fn deinit(self: *Self) void {
        for (&self.scopes) |*scope| scope.deinit(self.allocator);
        for (0..4) |index| self.invalidateTargetsIndex(index);
        var filters = self.filters.items;
        while (filters.len > 0) {
            const filter = filters[0];
            if (filter.key) |key| self.allocator.free(key);
            self.allocator.destroy(filter);
            _ = self.filters.orderedRemove(0);
            filters = self.filters.items;
        }
        self.filters.deinit(self.allocator);
        self.filter_ids.deinit();
        self.pending_events.deinit(self.allocator);
        self.onDidChangeValue.deinit();
        self.onDidChangeTarget.deinit();
        self.onWillSaveState.deinit();
        const allocator = self.allocator;
        self.* = undefined;
        allocator.destroy(self);
    }

    fn scopeFromIndex(index: usize) StorageScope {
        return @fromBackingInt(@intCast(@as(i8, @intCast(index)) - 2));
    }

    fn scopeIndex(scope: StorageScope) usize {
        return switch (scope) {
            .application_shared => 0,
            .application => 1,
            .profile => 2,
            .workspace => 3,
        };
    }

    fn storageFor(self: *Self, scope: StorageScope) *base_storage.Storage {
        return self.scopes[scopeIndex(scope)].storage;
    }

    fn createInMemoryDatabase(self: *Self) !*base_storage.InMemoryStorageDatabase {
        const database = try self.allocator.create(base_storage.InMemoryStorageDatabase);
        database.* = base_storage.InMemoryStorageDatabase.init(self.allocator);
        return database;
    }

    fn databaseInterface(database: ScopeStorage.Database) base_storage.IStorageDatabase {
        return switch (database) {
            .in_memory => |value| value.interface(),
            .sqlite => |value| value.interface(),
        };
    }

    fn createScopeStorage(self: *Self, scope: StorageScope, database: ScopeStorage.Database) !ScopeStorage {
        const listener = try self.allocator.create(ScopeListener);
        errdefer self.allocator.destroy(listener);
        listener.* = .{ .service = self, .scope = scope };

        const storage = try self.allocator.create(base_storage.Storage);
        errdefer self.allocator.destroy(storage);
        var client: ?*ipc.BaseProfileAwareStorageDatabaseClient = null;
        if (self.channel_factory) |factory| {
            if (scope != .workspace and database == .sqlite and !database.sqlite.isInMemory()) {
                client = ipc.BaseProfileAwareStorageDatabaseClient.create(self.allocator, database.sqlite, factory) catch |err| blk: {
                    std.log.scoped(.storage).warn("Storage notifications unavailable: {s}", .{@errorName(err)});
                    break :blk null;
                };
            }
        }
        errdefer if (client) |value| value.deinit();
        storage.* = try base_storage.Storage.create(self.allocator, if (client) |value| value.interface() else databaseInterface(database), .{}, null);
        errdefer storage.deinit();
        try storage.init();
        _ = try storage.on_did_change_storage.listen(listener, onStorageChange);
        return .{ .storage = storage, .database = database, .listener = listener, .client = client };
    }

    pub fn listenForStorageChanges(self: *Self, window: *@import("../../../base/common/windowDispatch.zig").Queue, files: @import("../../files/common/files.zig").IFileService) void {
        for (&self.scopes) |*scope| {
            if (scope.client) |client| client.listen(window, files) catch |err|
                std.log.scoped(.storage).warn("Cannot subscribe to storage changes: {s}", .{@errorName(err)});
        }
    }

    pub fn stopListening(self: *Self) void {
        for (&self.scopes) |*scope| {
            if (scope.client) |client| client.stop();
        }
    }

    fn onStorageChange(event: base_storage.IStorageChangeEvent, listener: *ScopeListener) anyerror!void {
        try listener.service.emitDidChangeValue(listener.scope, event);
    }

    fn replaceScope(self: *Self, scope: StorageScope, database: ScopeStorage.Database) !void {
        const replacement = try self.createScopeStorage(scope, database);
        errdefer {
            var storage = replacement;
            storage.deinit(self.allocator);
        }
        const index = scopeIndex(scope);
        var previous = self.scopes[index];
        previous.deinit(self.allocator);
        self.invalidateTargetsIndex(index);
        self.scopes[index] = replacement;
        self.updateIsNew(scope);
    }

    /// Upstream `prepareWorkspaceStorageFolder` and `updateIsNew`.
    fn updateIsNew(self: *Self, scope: StorageScope) void {
        const storage = self.storageFor(scope);
        const first_open = storage.getBoolean(is_new_key);
        if (first_open == null) {
            storage.set(is_new_key, .{ .boolean = true }, false) catch {};
        } else if (first_open.?) {
            storage.set(is_new_key, .{ .boolean = false }, false) catch {};
        }
    }

    fn openScopeDatabase(self: *Self, io: std.Io, path: []const u8) !*sqlite_storage.SQLiteStorageDatabase {
        if (std.fs.path.dirname(path)) |directory| try std.Io.Dir.cwd().createDirPath(io, directory);
        const database = try self.allocator.create(sqlite_storage.SQLiteStorageDatabase);
        errdefer self.allocator.destroy(database);
        database.* = try sqlite_storage.SQLiteStorageDatabase.open(self.allocator, io, path, .{ .busy_timeout_ms = 2000 });
        return database;
    }

    /// Install machine-local persistence before contributions start.
    pub fn attachProfileStorage(self: *Self, io: std.Io, path: []const u8) !void {
        const index = scopeIndex(.profile);
        if (self.attached[index]) return error.ProfileStorageAlreadyAttached;
        const database = try self.openScopeDatabase(io, path);
        errdefer {
            database.deinit();
            self.allocator.destroy(database);
        }
        try self.replaceScope(.profile, .{ .sqlite = database });
        self.attached[index] = true;
        // One-time import of the terminal's former JSON state file.
        self.importLegacyStorageJson(io, .profile, path, "storage.state.json") catch {};
    }

    /// APPLICATION values have independent machine-local storage, shared by
    /// all profiles rather than serialized into a particular user profile.
    pub fn attachApplicationStorage(self: *Self, io: std.Io, path: []const u8) !void {
        const index = scopeIndex(.application);
        if (self.attached[index]) return error.ApplicationStorageAlreadyAttached;
        const database = try self.openScopeDatabase(io, path);
        errdefer {
            database.deinit();
            self.allocator.destroy(database);
        }
        try self.replaceScope(.application, .{ .sqlite = database });
        self.attached[index] = true;
        self.importLegacyStorageJson(io, .application, path, "application.state.json") catch {};
    }

    /// ApplicationSharedStorageMain uses its own database across workspaces.
    pub fn attachApplicationSharedStorage(self: *Self, io: std.Io, path: []const u8) !void {
        const index = scopeIndex(.application_shared);
        if (self.attached[index]) return error.ApplicationSharedStorageAlreadyAttached;
        const database = try self.openScopeDatabase(io, path);
        errdefer {
            database.deinit();
            self.allocator.destroy(database);
        }
        try self.replaceScope(.application_shared, .{ .sqlite = database });
        self.attached[index] = true;
    }

    /// Workspace values are persisted in the per-workspace SQLite database
    /// (`<profile>/User/workspaceStorage/<id>/state.vscdb`), like upstream's
    /// `StorageScope.WORKSPACE` storage.
    pub fn attachWorkspaceStorage(self: *Self, io: std.Io, path: []const u8) !void {
        const index = scopeIndex(.workspace);
        if (self.attached[index]) return error.WorkspaceStorageAlreadyAttached;
        // Upstream `prepareWorkspaceStorageFolder` creates the folder before
        // the database is opened; SQLite does not create parent directories.
        if (std.fs.path.dirname(path)) |directory| try std.Io.Dir.cwd().createDirPath(io, directory);
        const database = try self.allocator.create(sqlite_storage.SQLiteStorageDatabase);
        errdefer self.allocator.destroy(database);
        database.* = try sqlite_storage.SQLiteStorageDatabase.open(self.allocator, io, path, .{});
        errdefer database.deinit();
        try self.replaceScope(.workspace, .{ .sqlite = database });
        self.attached[index] = true;
    }

    /// Terminal adaptation for upstream `MigratingStorage`: the former JSON
    /// state files are imported once into the scope's SQLite database. The
    /// legacy file is renamed afterwards so deleted keys cannot resurrect.
    fn importLegacyStorageJson(self: *Self, io: std.Io, scope: StorageScope, sqlite_path: []const u8, legacy_name: []const u8) !void {
        const directory = std.fs.path.dirname(sqlite_path) orelse return;
        const legacy_path = try std.fs.path.join(self.allocator, &.{ directory, legacy_name });
        defer self.allocator.free(legacy_path);
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, legacy_path, self.allocator, .limited(64 * 1024 * 1024)) catch return;
        defer self.allocator.free(bytes);

        const Entry = struct { key: []const u8, value: []const u8, target: ?u32 = null };
        const parsed = std.json.parseFromSlice([]Entry, self.allocator, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return;
        defer parsed.deinit();

        var targets: std.Io.Writer.Allocating = .init(self.allocator);
        defer targets.deinit();
        var has_targets = false;
        for (parsed.value) |entry| {
            try self.storageFor(scope).set(entry.key, .{ .string = entry.value }, false);
            if (entry.target) |target| {
                try targets.writer.writeByte(if (has_targets) ',' else '{');
                has_targets = true;
                try std.json.Stringify.value(entry.key, .{}, &targets.writer);
                try targets.writer.print(":{d}", .{target});
            }
        }
        if (has_targets) {
            try targets.writer.writeByte('}');
            if (self.storageFor(scope).get(target_key) == null) {
                try self.storageFor(scope).set(target_key, .{ .string = targets.written() }, false);
            }
            // The cached target map was loaded before the import; reload it now
            // that the TARGET_KEY row exists.
            self.invalidateTargets(scope);
        }

        const migrated_path = try std.fmt.allocPrint(self.allocator, "{s}.migrated", .{legacy_path});
        defer self.allocator.free(migrated_path);
        std.Io.Dir.cwd().rename(legacy_path, std.Io.Dir.cwd(), migrated_path, io) catch {};
    }

    /// Upstream `initialize`: the terminal attaches its concrete databases
    /// before startup, so only the new-storage markers remain.
    pub fn initialize(self: *Self) void {
        if (self.initialized) return;
        self.initialized = true;
        for (0..4) |index| self.updateIsNew(scopeFromIndex(index));
    }

    pub fn get(self: *Self, key: []const u8, scope: StorageScope, fallback: ?[]const u8) ?[]const u8 {
        return self.storageFor(scope).get(key) orelse fallback;
    }

    pub fn getBoolean(self: *Self, key: []const u8, scope: StorageScope, fallback: ?bool) ?bool {
        return self.storageFor(scope).getBoolean(key) orelse fallback;
    }

    pub fn getNumber(self: *Self, key: []const u8, scope: StorageScope, fallback: ?f64) ?f64 {
        return self.storageFor(scope).getNumber(key) orelse fallback;
    }

    /// Parsed JSON object; the caller owns the result and must call `deinit`.
    pub fn getObject(self: *Self, allocator: Allocator, key: []const u8, scope: StorageScope) !?ParsedObject {
        const value = self.storageFor(scope).get(key) orelse return null;
        return try std.json.parseFromSlice(std.json.Value, allocator, value, .{});
    }

    pub fn store(self: *Self, key: []const u8, value: StorageValue, scope: StorageScope, target: StorageTarget) !void {
        self.pauseEmitters();
        defer self.resumeEmitters();
        return self.storeInternal(key, value, scope, target, false);
    }

    pub fn storeAll(self: *Self, entries: []const IStorageEntry, external: bool) !void {
        self.pauseEmitters();
        defer self.resumeEmitters();
        for (entries) |entry| try self.storeInternal(entry.key, entry.value, entry.scope, entry.target, external);
    }

    fn storeInternal(self: *Self, key: []const u8, value: StorageValue, scope: StorageScope, target: StorageTarget, external: bool) !void {
        switch (value) {
            .null_value, .undefined_value => return self.removeInternal(key, scope, external),
            else => {},
        }
        try self.updateKeyTarget(key, scope, target, external);
        try self.storageFor(scope).set(key, toBaseStorageValue(value), external);
    }

    pub fn remove(self: *Self, key: []const u8, scope: StorageScope) void {
        self.pauseEmitters();
        defer self.resumeEmitters();
        self.removeInternal(key, scope, false) catch {};
    }

    fn removeInternal(self: *Self, key: []const u8, scope: StorageScope, external: bool) !void {
        // `key` may be borrowed from `keys()`, which returns the target map's
        // slices; keep the removed target key alive until the value is deleted.
        const removed_target_key = try self.removeKeyTarget(key, scope, external);
        defer if (removed_target_key) |owned| self.allocator.free(owned);
        try self.storageFor(scope).delete(key, external);
    }

    /// Removes the key from the target map, writes TARGET_KEY and hands the
    /// owned target key back to the caller (which must free it).
    fn removeKeyTarget(self: *Self, key: []const u8, scope: StorageScope, external: bool) !?[]const u8 {
        const targets = try self.keyTargets(scope);
        const removed = targets.fetchRemove(key) orelse return null;
        const serialized = try serializeTargets(self.allocator, targets);
        defer self.allocator.free(serialized);
        try self.storageFor(scope).set(target_key, .{ .string = serialized }, external);
        return removed.key;
    }

    fn pauseEmitters(self: *Self) void {
        self.paused += 1;
    }

    fn resumeEmitters(self: *Self) void {
        std.debug.assert(self.paused > 0);
        self.paused -= 1;
        if (self.paused != 0) return;
        for (self.pending_events.items) |event| {
            switch (event) {
                .value => |value| self.onDidChangeValue.fire(value) catch {},
                .target => |target| self.onDidChangeTarget.fire(target) catch {},
            }
        }
        self.pending_events.clearRetainingCapacity();
    }

    fn fireValue(self: *Self, event: IStorageValueChangeEvent) !void {
        if (self.paused > 0) {
            try self.pending_events.append(self.allocator, .{ .value = event });
            return;
        }
        try self.onDidChangeValue.fire(event);
    }

    fn fireTarget(self: *Self, event: IStorageTargetChangeEvent) !void {
        if (self.paused > 0) {
            try self.pending_events.append(self.allocator, .{ .target = event });
            return;
        }
        try self.onDidChangeTarget.fire(event);
    }

    /// Upstream `emitDidChangeValue`: the target row is a target change, all
    /// other rows are value changes carrying the cached target.
    fn emitDidChangeValue(self: *Self, scope: StorageScope, event: base_storage.IStorageChangeEvent) !void {
        if (std.mem.eql(u8, event.key, target_key)) {
            // Our own target writes already updated the cached map; only an
            // external TARGET_KEY change can invalidate it. Keeping the cache
            // also keeps `keys()` slices valid while callers remove entries.
            if (event.external) self.invalidateTargets(scope);
            try self.fireTarget(.{ .scope = scope });
            return;
        }
        const targets = try self.keyTargets(scope);
        try self.fireValue(.{
            .scope = scope,
            .key = event.key,
            .target = targets.get(event.key),
            .external = event.external,
        });
    }

    fn keyTargets(self: *Self, scope: StorageScope) !*std.StringHashMap(StorageTarget) {
        const index = scopeIndex(scope);
        if (self.key_targets[index] == null) {
            self.key_targets[index] = try self.loadKeyTargets(scope);
        }
        return &self.key_targets[index].?;
    }

    fn loadKeyTargets(self: *Self, scope: StorageScope) !std.StringHashMap(StorageTarget) {
        var targets = std.StringHashMap(StorageTarget).init(self.allocator);
        errdefer freeTargetMap(self.allocator, &targets);
        const raw = self.storageFor(scope).get(target_key) orelse return targets;
        const parsed = std.json.parseFromSlice(std.json.Value, self.allocator, raw, .{}) catch return targets;
        defer parsed.deinit();
        if (parsed.value != .object) return targets;
        var iterator = parsed.value.object.iterator();
        while (iterator.next()) |entry| {
            const target: StorageTarget = switch (entry.value_ptr.*) {
                .integer => |value| if (value == 0) .user else .machine,
                .float => |value| if (value == 0) .user else .machine,
                else => continue,
            };
            const key = try self.allocator.dupe(u8, entry.key_ptr.*);
            errdefer self.allocator.free(key);
            try targets.put(key, target);
        }
        return targets;
    }

    fn updateKeyTarget(self: *Self, key: []const u8, scope: StorageScope, target: ?StorageTarget, external: bool) !void {
        const targets = try self.keyTargets(scope);
        if (target) |wanted| {
            if (targets.get(key)) |existing| {
                if (existing == wanted) return;
            }
            if (targets.getEntry(key)) |entry| {
                entry.value_ptr.* = wanted;
            } else {
                const owned_key = try self.allocator.dupe(u8, key);
                errdefer self.allocator.free(owned_key);
                try targets.put(owned_key, wanted);
            }
        } else {
            // Removal is handled by `removeKeyTarget` so a caller-borrowed key
            // stays valid until the value row is deleted.
            unreachable;
        }
        const serialized = try serializeTargets(self.allocator, targets);
        defer self.allocator.free(serialized);
        try self.storageFor(scope).set(target_key, .{ .string = serialized }, external);
    }

    fn invalidateTargets(self: *Self, scope: StorageScope) void {
        self.invalidateTargetsIndex(scopeIndex(scope));
    }

    fn invalidateTargetsIndex(self: *Self, index: usize) void {
        if (self.key_targets[index]) |*targets| freeTargetMap(self.allocator, targets);
        self.key_targets[index] = null;
    }

    /// Returns keys with the given target; the caller frees the returned slice.
    pub fn keys(self: *Self, allocator: Allocator, scope: StorageScope, target: StorageTarget) ![]const []const u8 {
        var result: std.ArrayList([]const u8) = .empty;
        errdefer result.deinit(allocator);
        const targets = try self.keyTargets(scope);
        var iterator = targets.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.* == target) try result.append(allocator, entry.key_ptr.*);
        }
        return result.toOwnedSlice(allocator);
    }

    /// Registers a scoped/key-filtered listener (upstream
    /// `onDidChangeValue(scope, key)`); returns an id for
    /// `unlistenDidChangeValue`.
    pub fn listenDidChangeValue(self: *Self, scope: StorageScope, key: ?[]const u8, listener: ValueListener) !usize {
        const filter = try self.allocator.create(ValueFilter);
        errdefer self.allocator.destroy(filter);
        filter.* = .{
            .scope = scope,
            .key = if (key) |value| try self.allocator.dupe(u8, value) else null,
            .listener = listener,
        };
        errdefer if (filter.key) |value| self.allocator.free(value);
        try self.filters.append(self.allocator, filter);
        const id = try self.onDidChangeValue.listen(filter, filterEvent);
        try self.filter_ids.put(id, .{ .filter = filter });
        return id;
    }

    pub fn unlistenDidChangeValue(self: *Self, id: usize) void {
        const filter_id = self.filter_ids.get(id) orelse return;
        const filter = filter_id.filter;
        _ = self.filter_ids.remove(id);
        self.onDidChangeValue.unlisten(id);
        for (self.filters.items, 0..) |entry, index| {
            if (entry == filter) {
                _ = self.filters.orderedRemove(index);
                break;
            }
        }
        if (filter.key) |key| self.allocator.free(key);
        self.allocator.destroy(filter);
    }

    fn filterEvent(event: IStorageValueChangeEvent, filter: *ValueFilter) anyerror!void {
        if (event.scope != filter.scope) return;
        if (filter.key) |key| {
            if (!std.mem.eql(u8, event.key, key)) return;
        }
        try filter.listener.callback(event, filter.listener.context);
    }

    pub fn isNew(self: *Self, scope: StorageScope) bool {
        return self.getBoolean(is_new_key, scope, false) orelse false;
    }

    pub fn hasPendingUpdate(self: *Self) bool {
        for (&self.scopes) |*scope| {
            if (scope.storage.hasPending()) return true;
        }
        return false;
    }

    pub fn optimize(self: *Self, scope: StorageScope) !void {
        try self.flush(.none);
        try self.storageFor(scope).optimize();
    }

    pub fn interface(self: *Self) IStorageService {
        return .{
            .context = self,
            .flush_fn = struct {
                fn flush(context: *anyopaque, reason: WillSaveStateReason) !void {
                    const service: *StorageService = @ptrCast(@alignCast(context));
                    try service.flush(reason);
                }
            }.flush,
            .on_will_save_state = &self.onWillSaveState,
            .on_did_change_value = &self.onDidChangeValue,
            .get_fn = struct {
                fn get(context: *anyopaque, key: []const u8, scope: StorageScope, fallback: ?[]const u8) ?[]const u8 {
                    const service: *StorageService = @ptrCast(@alignCast(context));
                    return service.get(key, scope, fallback);
                }
            }.get,
            .store_fn = struct {
                fn store(context: *anyopaque, key: []const u8, value: StorageValue, scope: StorageScope, target: StorageTarget) !void {
                    const service: *StorageService = @ptrCast(@alignCast(context));
                    try service.store(key, value, scope, target);
                }
            }.store,
            .remove_fn = struct {
                fn remove(context: *anyopaque, key: []const u8, scope: StorageScope) void {
                    const service: *StorageService = @ptrCast(@alignCast(context));
                    service.remove(key, scope);
                }
            }.remove,
        };
    }

    /// Upstream `flush(reason)` plus the concrete service's `close()`:
    /// `SHUTDOWN` flushes all scopes as soon as possible.
    pub fn flush(self: *Self, reason: WillSaveStateReason) !void {
        try self.onWillSaveState.fire(.{ .reason = reason });
        for (&self.scopes) |*scope| try scope.storage.flush();
    }

    pub fn close(self: *Self) !void {
        try self.onWillSaveState.fire(.{ .reason = .shutdown });
        for (&self.scopes) |*scope| try scope.storage.close();
    }
};

fn serializeTargets(allocator: Allocator, targets: *std.StringHashMap(StorageTarget)) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    try out.writer.writeByte('{');
    var first = true;
    var iterator = targets.iterator();
    while (iterator.next()) |entry| {
        if (!first) try out.writer.writeByte(',');
        first = false;
        try std.json.Stringify.value(entry.key_ptr.*, .{}, &out.writer);
        try out.writer.print(":{d}", .{@backingInt(entry.value_ptr.*)});
    }
    try out.writer.writeByte('}');
    return out.toOwnedSlice();
}

fn freeTargetMap(allocator: Allocator, targets: *std.StringHashMap(StorageTarget)) void {
    var iterator = targets.iterator();
    while (iterator.next()) |entry| allocator.free(entry.key_ptr.*);
    targets.deinit();
}

fn toBaseStorageValue(value: StorageValue) base_storage.StorageValue {
    return switch (value) {
        .string => |text| .{ .string = text },
        .boolean => |boolean| .{ .boolean = boolean },
        .number => |number| .{ .number = number },
        .object => |object| .{ .object = object },
        .null_value => .null_value,
        .undefined_value => .undefined_value,
    };
}

const TestListener = struct {
    events: std.ArrayList(IStorageValueChangeEvent),
    target_events: std.ArrayList(IStorageTargetChangeEvent),

    fn valueEvent(event: IStorageValueChangeEvent, context: *TestListener) anyerror!void {
        try context.events.append(std.testing.allocator, event);
    }
    fn targetEvent(event: IStorageTargetChangeEvent, context: *TestListener) anyerror!void {
        try context.target_events.append(std.testing.allocator, event);
    }
};

test "storage get/store/remove across scopes and targets" {
    const allocator = std.testing.allocator;
    const storage = try StorageService.init(allocator);
    defer storage.deinit();

    try std.testing.expectEqualStrings("fallback", storage.get("missing", .workspace, "fallback").?);
    try std.testing.expect(storage.getNumber("missing", .workspace, 5).? == 5);
    try std.testing.expect(storage.getBoolean("missing", .workspace, true).?);

    try storage.store("key", .{ .string = "value" }, .workspace, .machine);
    try std.testing.expectEqualStrings("value", storage.get("key", .workspace, null).?);

    try storage.store("bool", .{ .boolean = false }, .profile, .user);
    try std.testing.expect(!storage.getBoolean("bool", .profile, null).?);

    try storage.storeAll(&.{
        .{ .key = "number", .value = .{ .number = 4 }, .scope = .application, .target = .machine },
        .{ .key = "null", .value = .null_value, .scope = .application, .target = .machine },
    }, false);
    try std.testing.expectEqualStrings("4", storage.get("number", .application, null).?);
    // Storing null removes the key; the fallback is returned instead.
    try std.testing.expect(storage.get("null", .application, null) == null);
    try std.testing.expectEqualStrings("null", storage.get("null", .application, "null").?);

    const object = try storage.getObject(allocator, "number", .application);
    try std.testing.expectEqual(@as(i64, 4), object.?.value.integer);
    object.?.deinit();

    storage.remove("key", .workspace);
    try std.testing.expect(storage.get("key", .workspace, null) == null);
}

test "storage emits scoped value and target events" {
    const allocator = std.testing.allocator;
    const storage = try StorageService.init(allocator);
    defer storage.deinit();

    var listener = TestListener{
        .events = .empty,
        .target_events = .empty,
    };
    defer listener.events.deinit(allocator);
    defer listener.target_events.deinit(allocator);
    _ = try storage.onDidChangeValue.listen(&listener, TestListener.valueEvent);
    _ = try storage.onDidChangeTarget.listen(&listener, TestListener.targetEvent);

    try storage.store("one", .{ .string = "1" }, .workspace, .machine);
    try std.testing.expectEqual(@as(usize, 1), listener.events.items.len);
    try std.testing.expectEqual(StorageScope.workspace, listener.events.items[0].scope);
    try std.testing.expectEqual(StorageTarget.machine, listener.events.items[0].target.?);
    try std.testing.expectEqual(@as(usize, 1), listener.target_events.items.len);

    // Same key/target keeps the target and only emits a value change.
    try storage.store("one", .{ .string = "2" }, .workspace, .machine);
    try std.testing.expectEqual(@as(usize, 2), listener.events.items.len);
    try std.testing.expectEqual(@as(usize, 1), listener.target_events.items.len);

    try storage.store("one", .{ .string = "3" }, .profile, .machine);
    try std.testing.expectEqual(StorageScope.profile, listener.events.items[2].scope);

    storage.remove("one", .workspace);
    try std.testing.expectEqual(@as(usize, 4), listener.events.items.len);
    try std.testing.expect(listener.events.items[3].target == null);
}

test "storage keys group by target" {
    const allocator = std.testing.allocator;
    const storage = try StorageService.init(allocator);
    defer storage.deinit();

    try storage.store("a", .{ .string = "1" }, .workspace, .user);
    try storage.store("b", .{ .string = "2" }, .workspace, .machine);
    try storage.store("c", .{ .string = "3" }, .workspace, .user);

    const user_keys = try storage.keys(allocator, .workspace, .user);
    defer allocator.free(user_keys);
    try std.testing.expectEqual(@as(usize, 2), user_keys.len);

    const machine_keys = try storage.keys(allocator, .workspace, .machine);
    defer allocator.free(machine_keys);
    try std.testing.expectEqual(@as(usize, 1), machine_keys.len);
    try std.testing.expectEqualStrings("b", machine_keys[0]);
}

test "application storage is independent of the profile and restores on startup" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(io, &buffer);
    const path = try std.fs.path.join(allocator, &.{ buffer[0..length], "application.json" });
    defer allocator.free(path);
    {
        const storage = try StorageService.init(allocator);
        defer storage.deinit();
        try storage.attachApplicationStorage(io, path);
        try storage.store("shared", .{ .string = "application" }, .application, .user);
        try storage.store("shared", .{ .string = "profile" }, .profile, .user);
        try storage.flush(.shutdown);
    }
    {
        const storage = try StorageService.init(allocator);
        defer storage.deinit();
        try storage.attachApplicationStorage(io, path);
        try std.testing.expectEqualStrings("application", storage.get("shared", .application, null).?);
        try std.testing.expect(storage.get("shared", .profile, null) == null);
        storage.remove("shared", .application);
        try storage.flush(.shutdown);
    }
    const storage = try StorageService.init(allocator);
    defer storage.deinit();
    try storage.attachApplicationStorage(io, path);
    try std.testing.expect(storage.get("shared", .application, null) == null);
}
