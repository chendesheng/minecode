// Port of the local collection ownership in
// src/vs/workbench/contrib/terminal/common/environmentVariableService.ts.
// Collections retain their upstream serializable map alongside the portable
// process-creation mutators, so the same extension host state can be restored.
const std = @import("std");
const collection = @import("../../../../platform/terminal/common/environmentVariableCollection.zig");
const EnvVar = @import("../../../../platform/terminal/common/terminal.zig").EnvVar;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const Allocator = std.mem.Allocator;
pub const Mutator = collection.Mutator;

pub const EnvironmentVariableService = struct {
    allocator: Allocator,
    collections: std.StringArrayHashMapUnmanaged(Collection) = .empty,
    on_did_change_collections: Emitter(void),

    pub const Collection = struct {
        storage: std.heap.ArenaAllocator,
        persistent: bool,
        mutators: []const Mutator,
        serialized: []const u8,
    };

    pub fn init(a: Allocator) EnvironmentVariableService {
        return .{ .allocator = a, .on_did_change_collections = .init(a) };
    }

    pub fn deinit(self: *EnvironmentVariableService) void {
        for (self.collections.keys(), self.collections.values()) |key, *value| {
            self.allocator.free(key);
            value.storage.deinit();
        }
        self.collections.deinit(self.allocator);
        self.on_did_change_collections.deinit();
    }

    pub fn set(self: *EnvironmentVariableService, id: []const u8, persistent: bool, mutators: []const Mutator, serialized: []const u8) !void {
        var storage = std.heap.ArenaAllocator.init(self.allocator);
        errdefer storage.deinit();
        const a = storage.allocator();
        const owned = try a.alloc(Mutator, mutators.len);
        for (mutators, owned) |input, *output| {
            output.* = input;
            output.key = try a.dupe(u8, input.key);
            output.variable = try a.dupe(u8, input.variable);
            output.value = try a.dupe(u8, input.value);
        }
        const owned_serialized = try a.dupe(u8, serialized);
        const entry = try self.collections.getOrPut(self.allocator, id);
        if (entry.found_existing) {
            entry.value_ptr.storage.deinit();
        } else {
            entry.key_ptr.* = self.allocator.dupe(u8, id) catch |err| {
                _ = self.collections.orderedRemove(id);
                return err;
            };
        }
        entry.value_ptr.* = .{ .storage = storage, .persistent = persistent, .mutators = owned, .serialized = owned_serialized };
        self.on_did_change_collections.fire({}) catch {};
    }

    pub fn delete(self: *EnvironmentVariableService, id: []const u8) void {
        const entry = self.collections.fetchOrderedRemove(id) orelse return;
        self.allocator.free(entry.key);
        var storage = entry.value.storage;
        storage.deinit();
        self.on_did_change_collections.fire({}) catch {};
    }

    pub fn apply(self: *EnvironmentVariableService, a: Allocator, env: *std.ArrayList(EnvVar), inherit: ?collection.InheritedEnvironment, workspace_index: ?usize) !void {
        const slices = try a.alloc([]const Mutator, self.collections.count());
        for (self.collections.values(), slices) |value, *target| target.* = value.mutators;
        try collection.apply(a, slices, env, inherit, workspace_index);
    }
};
