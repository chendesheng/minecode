// Port of `src/vs/platform/instantiation/common/serviceCollection.ts`.
// The collection borrows registered instances and owns any non-empty
// dependency slices copied for its descriptors. InstantiationService owns
// only the instances it creates from descriptors. `clone()` duplicates
// non-empty dependency slices, matching the upstream guarantee that each
// instantiation service gets its own independent collection.
const std = @import("std");
const api = @import("instantiation.zig");
const ServicesAccessor = api.ServicesAccessor;
const ServiceKey = api.ServiceKey;
const TypeId = api.TypeId;
const descriptors = @import("descriptors.zig");

pub const Descriptor = descriptors.Descriptor;
pub fn SyncDescriptor(comptime T: type) type {
    return descriptors.SyncDescriptor(T);
}

pub const Entry = struct {
    value_type: TypeId,
    value: union(enum) { instance: *anyopaque, descriptor: Descriptor },

    pub fn matchesType(self: Entry, comptime Id: type) bool {
        return self.value_type == Id.value_type;
    }
};

pub const ServiceCollection = struct {
    allocator: std.mem.Allocator,
    entries: std.HashMapUnmanaged(ServiceKey, Entry, ServiceKey.HashContext, std.hash_map.default_max_load_percentage) = .empty,
    owned_dependencies: std.ArrayList([]const descriptors.Dependency) = .empty,

    pub fn init(allocator: std.mem.Allocator) ServiceCollection {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ServiceCollection) void {
        while (self.owned_dependencies.pop()) |deps| self.allocator.free(deps);
        self.owned_dependencies.deinit(self.allocator);
        self.entries.deinit(self.allocator);
    }

    pub fn ensureUnusedCapacity(self: *ServiceCollection, additional_count: u32) !void {
        return self.entries.ensureUnusedCapacity(self.allocator, additional_count);
    }

    pub fn set(self: *ServiceCollection, comptime Id: type, instance: *Id.Value) !?Entry {
        return self.putKey(Id.key, Id.value_type, .{ .instance = instance });
    }

    pub fn setDescriptor(self: *ServiceCollection, comptime Id: type, descriptor: descriptors.SyncDescriptor(Id.Value)) !?Entry {
        const owned = try descriptors.createOwned(Id.Value, descriptor, self.allocator);
        errdefer owned.destroy(self.allocator);
        if (owned.owns_dependencies) {
            try self.owned_dependencies.append(self.allocator, owned.dependencies);
        }
        errdefer if (owned.owns_dependencies) {
            _ = self.owned_dependencies.pop();
        };
        return self.putKey(Id.key, Id.value_type, .{ .descriptor = owned });
    }

    /// Registers an already erased descriptor by service key. The collection
    /// duplicates any non-empty dependency slice so it can outlive the
    /// registry it came from.
    pub fn setErased(self: *ServiceCollection, key: ServiceKey, descriptor: Descriptor) !?Entry {
        const owned = try descriptor.clone(self.allocator);
        errdefer owned.destroy(self.allocator);
        if (owned.owns_dependencies) {
            try self.owned_dependencies.append(self.allocator, owned.dependencies);
        }
        errdefer if (owned.owns_dependencies) {
            _ = self.owned_dependencies.pop();
        };
        return self.putKey(key, owned.value_type, .{ .descriptor = owned });
    }

    pub fn setFactory(
        self: *ServiceCollection,
        comptime Id: type,
        comptime create: fn (std.mem.Allocator, ServicesAccessor) anyerror!*Id.Value,
        comptime dispose: fn (std.mem.Allocator, *Id.Value) void,
    ) !?Entry {
        return self.setDescriptor(Id, .{
            .create = create,
            .dispose = dispose,
        });
    }

    fn putKey(self: *ServiceCollection, key: ServiceKey, value_type: TypeId, value: @FieldType(Entry, "value")) !?Entry {
        const gop = try self.entries.getOrPut(self.allocator, key);
        if (gop.found_existing) {
            const previous = gop.value_ptr.*;
            if (previous.value_type != value_type) return error.ServiceTypeMismatch;
            gop.value_ptr.* = .{ .value_type = value_type, .value = value };
            return previous;
        }
        gop.value_ptr.* = .{ .value_type = value_type, .value = value };
        return null;
    }

    pub fn remove(self: *ServiceCollection, comptime Id: type) bool {
        return self.entries.remove(Id.key);
    }

    /// A native adapter can detach before the collection is destroyed.
    /// Drop only its borrowed binding, never a replacement or a descriptor.
    pub fn removeInstance(self: *ServiceCollection, comptime Id: type, instance: *Id.Value) void {
        const entry = self.get(Id) orelse return;
        if (entry.value == .instance and entry.value.instance == @as(*anyopaque, instance)) {
            _ = self.entries.remove(Id.key);
        }
    }

    pub fn has(self: *const ServiceCollection, comptime Id: type) bool {
        return self.entries.contains(Id.key);
    }

    pub fn get(self: *const ServiceCollection, comptime Id: type) ?Entry {
        return self.entries.get(Id.key);
    }

    /// A collection of the same services. Non-empty descriptor dependency
    /// slices are duplicated so disposing either collection leaves the other
    /// usable.
    pub fn clone(self: *const ServiceCollection) !ServiceCollection {
        var result = ServiceCollection.init(self.allocator);
        errdefer result.deinit();
        try result.entries.ensureTotalCapacity(self.allocator, self.entries.count());
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            const key = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            switch (value.value) {
                .instance => result.entries.putAssumeCapacity(key, value),
                .descriptor => |descriptor| {
                    const owned = try descriptor.clone(self.allocator);
                    errdefer owned.destroy(self.allocator);
                    if (owned.owns_dependencies) {
                        try result.owned_dependencies.append(self.allocator, owned.dependencies);
                    }
                    result.entries.putAssumeCapacity(key, .{ .value_type = value.value_type, .value = .{ .descriptor = owned } });
                },
            }
        }
        return result;
    }
};
