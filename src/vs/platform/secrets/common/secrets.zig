// Port of the portable subset of `src/vs/platform/secrets/common/secrets.ts`.
//
// The desktop implementation delegates to the OS keychain and the browser
// implementation to IndexedDB. The terminal keeps the same service/contract
// split but injects a host backend: `src/tui/secretStorage.zig` stores the
// values in a 0600 file. Values are scoped by their consumer (the extension
// id for `context.secrets`, or a workbench scope such as `core`) and are never
// written to logs.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Emitter = @import("../../../base/common/event.zig").Emitter;

pub const Change = struct {
    scope: []const u8,
    key: []const u8,
};

/// Host persistence boundary. `load` returns an owned JSON document or null
/// when no state has been written yet; `save` atomically replaces it.
pub const Backend = struct {
    context: *anyopaque,
    load: *const fn (*anyopaque, Allocator) anyerror!?[]u8,
    save: *const fn (*anyopaque, []const u8) anyerror!void,
};

const Entry = struct {
    scope: []u8,
    key: []u8,
    value: []u8,

    fn free(self: Entry, allocator: Allocator) void {
        allocator.free(self.scope);
        allocator.free(self.key);
        erase(allocator, self.value);
    }
};

fn erase(allocator: Allocator, value: []u8) void {
    @memset(@as([]volatile u8, value), 0);
    allocator.free(value);
}

const PersistedEntry = struct {
    scope: []const u8,
    key: []const u8,
    value: []const u8,
};

const Persisted = struct {
    version: u32 = 1,
    entries: []const PersistedEntry,
};

pub const SecretStorageService = struct {
    allocator: Allocator,
    backend: ?Backend,
    entries: std.ArrayList(Entry),
    loaded: bool = false,
    onDidChangeSecret: Emitter(Change),

    /// `backend` is null for in-memory test services. A corrupt or unreadable
    /// document is logged and treated as empty; it is not deleted, so the user
    /// can recover it manually instead of silently losing credentials.
    pub fn init(allocator: Allocator, backend: ?Backend) !*SecretStorageService {
        const self = try allocator.create(SecretStorageService);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .backend = backend,
            .entries = .empty,
            .onDidChangeSecret = Emitter(Change).init(allocator),
        };
        self.load();
        return self;
    }

    pub fn deinit(self: *SecretStorageService) void {
        for (self.entries.items) |entry| entry.free(self.allocator);
        self.entries.deinit(self.allocator);
        self.onDidChangeSecret.deinit();
        self.allocator.destroy(self);
    }

    fn load(self: *SecretStorageService) void {
        if (self.loaded) return;
        self.loaded = true;
        const backend = self.backend orelse return;
        const bytes = backend.load(backend.context, self.allocator) catch |err| {
            std.log.scoped(.secrets).warn("secret storage unreadable: {s}", .{@errorName(err)});
            return;
        } orelse return;
        defer erase(self.allocator, bytes);
        const parsed = std.json.parseFromSlice(Persisted, self.allocator, bytes, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = true,
        }) catch |err| {
            std.log.scoped(.secrets).warn("secret storage corrupt: {s}", .{@errorName(err)});
            return;
        };
        defer parsed.deinit();
        for (parsed.value.entries) |item| {
            const scope = self.allocator.dupe(u8, item.scope) catch continue;
            const key = self.allocator.dupe(u8, item.key) catch {
                self.allocator.free(scope);
                continue;
            };
            const value = self.allocator.dupe(u8, item.value) catch {
                self.allocator.free(scope);
                self.allocator.free(key);
                continue;
            };
            if (self.find(scope, key)) |index| {
                self.allocator.free(scope);
                self.allocator.free(key);
                erase(self.allocator, self.entries.items[index].value);
                self.entries.items[index].value = value;
            } else {
                self.entries.append(self.allocator, .{ .scope = scope, .key = key, .value = value }) catch {
                    self.allocator.free(scope);
                    self.allocator.free(key);
                    erase(self.allocator, value);
                };
            }
        }
    }

    fn find(self: *const SecretStorageService, scope: []const u8, key: []const u8) ?usize {
        for (self.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.scope, scope) and std.mem.eql(u8, entry.key, key)) return index;
        }
        return null;
    }

    pub fn get(self: *SecretStorageService, scope: []const u8, key: []const u8) ?[]const u8 {
        const index = self.find(scope, key) orelse return null;
        return self.entries.items[index].value;
    }

    pub fn set(self: *SecretStorageService, scope: []const u8, key: []const u8, value: []const u8) !void {
        const scope_copy = try self.allocator.dupe(u8, scope);
        errdefer self.allocator.free(scope_copy);
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        const value_copy = try self.allocator.dupe(u8, value);
        errdefer erase(self.allocator, value_copy);

        if (self.find(scope, key)) |index| {
            const previous = self.entries.items[index].value;
            self.entries.items[index].value = value_copy;
            self.persist() catch |err| {
                self.entries.items[index].value = previous;
                return err;
            };
            erase(self.allocator, previous);
            self.allocator.free(scope_copy);
            self.allocator.free(key_copy);
        } else {
            self.entries.append(self.allocator, .{ .scope = scope_copy, .key = key_copy, .value = value_copy }) catch |err| {
                return err;
            };
            self.persist() catch |err| {
                _ = self.entries.pop();
                return err;
            };
        }
        self.onDidChangeSecret.fire(.{ .scope = scope, .key = key }) catch |err| std.log.scoped(.secrets).warn("secret change listener failed: {s}", .{@errorName(err)});
    }

    pub fn remove(self: *SecretStorageService, scope: []const u8, key: []const u8) !void {
        const index = self.find(scope, key) orelse return;
        const entry = self.entries.orderedRemove(index);
        self.persist() catch |err| {
            self.entries.insert(self.allocator, index, entry) catch entry.free(self.allocator);
            return err;
        };
        entry.free(self.allocator);
        self.onDidChangeSecret.fire(.{ .scope = scope, .key = key }) catch |err| std.log.scoped(.secrets).warn("secret change listener failed: {s}", .{@errorName(err)});
    }

    /// Keys are borrowed from the service and are valid until the next
    /// mutation. Consumers serialize them in the calling arena.
    pub fn keys(self: *SecretStorageService, allocator: Allocator, scope: []const u8) ![]const []const u8 {
        var count: usize = 0;
        for (self.entries.items) |entry| {
            if (std.mem.eql(u8, entry.scope, scope)) count += 1;
        }
        const result = try allocator.alloc([]const u8, count);
        var cursor: usize = 0;
        for (self.entries.items) |entry| {
            if (!std.mem.eql(u8, entry.scope, scope)) continue;
            result[cursor] = entry.key;
            cursor += 1;
        }
        return result;
    }

    fn persist(self: *SecretStorageService) !void {
        const backend = self.backend orelse return;
        var list = try self.allocator.alloc(PersistedEntry, self.entries.items.len);
        defer self.allocator.free(list);
        for (self.entries.items, 0..) |entry, index| {
            list[index] = .{ .scope = entry.scope, .key = entry.key, .value = entry.value };
        }
        const bytes = try std.json.Stringify.valueAlloc(self.allocator, Persisted{ .entries = list }, .{});
        defer erase(self.allocator, bytes);
        try backend.save(backend.context, bytes);
    }
};

/// In-memory backend used by tests and by windows without a persistent
/// profile. It deliberately shares the file backend's JSON wire shape.
pub const MemoryBackend = struct {
    allocator: Allocator,
    document: ?[]u8 = null,

    pub fn init(allocator: Allocator) MemoryBackend {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MemoryBackend) void {
        if (self.document) |document| erase(self.allocator, document);
        self.document = null;
    }

    pub fn backend(self: *MemoryBackend) Backend {
        return .{ .context = self, .load = load, .save = save };
    }

    fn load(context: *anyopaque, allocator: Allocator) anyerror!?[]u8 {
        const self: *MemoryBackend = @ptrCast(@alignCast(context));
        return if (self.document) |document| try allocator.dupe(u8, document) else null;
    }

    fn save(context: *anyopaque, bytes: []const u8) anyerror!void {
        const self: *MemoryBackend = @ptrCast(@alignCast(context));
        const copy = try self.allocator.dupe(u8, bytes);
        if (self.document) |document| erase(self.allocator, document);
        self.document = copy;
    }
};
