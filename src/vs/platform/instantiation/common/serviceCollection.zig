// Port of `src/vs/platform/instantiation/common/serviceCollection.ts`.
// The collection borrows registered instances and owns the descriptor values
// it is given. InstantiationService owns only the instances it creates from
// descriptors. `clone()` duplicates the descriptor values, matching the
// upstream guarantee that each instantiation service gets its own collection.
const std = @import("std");
const ServicesAccessor = @import("instantiation.zig").ServicesAccessor;
const descriptors = @import("descriptors.zig");

pub const Descriptor = descriptors.Descriptor;
pub fn SyncDescriptor(comptime T: type) type {
    return descriptors.SyncDescriptor(T);
}

/// Compatibility shape for callers that build an erased factory by hand. New
/// code registers a `SyncDescriptor` via `setDescriptor`.
pub const Factory = struct {
    create: *const fn (std.mem.Allocator, ServicesAccessor) anyerror!*anyopaque,
    dispose: *const fn (std.mem.Allocator, *anyopaque) void,
};

pub const Entry = struct {
    value_type: []const u8,
    value: union(enum) { instance: *anyopaque, descriptor: Descriptor },
};

pub const ServiceCollection = struct {
    allocator: std.mem.Allocator,
    entries: std.StringHashMap(Entry),
    owned_descriptors: std.ArrayList(Descriptor) = .empty,

    pub fn init(allocator: std.mem.Allocator) ServiceCollection {
        return .{ .allocator = allocator, .entries = .init(allocator) };
    }

    pub fn deinit(self: *ServiceCollection) void {
        while (self.owned_descriptors.pop()) |descriptor| descriptor.destroy(self.allocator);
        self.owned_descriptors.deinit(self.allocator);
        self.entries.deinit();
    }

    pub fn set(self: *ServiceCollection, comptime Id: type, instance: *Id.Value) !?Entry {
        return self.put(Id, .{ .instance = instance });
    }

    pub fn setDescriptor(self: *ServiceCollection, comptime Id: type, descriptor: descriptors.SyncDescriptor(Id.Value)) !?Entry {
        const owned = try descriptors.createOwned(Id.Value, descriptor, self.allocator);
        errdefer owned.destroy(self.allocator);
        try self.owned_descriptors.append(self.allocator, owned);
        errdefer _ = self.owned_descriptors.pop();
        return self.put(Id, .{ .descriptor = owned });
    }

    /// Registers an already erased descriptor by service identifier. The
    /// collection duplicates the descriptor so it can outlive the registry it
    /// came from.
    pub fn setErased(self: *ServiceCollection, id: []const u8, descriptor: Descriptor) !?Entry {
        const owned = try descriptor.clone(self.allocator);
        errdefer owned.destroy(self.allocator);
        try self.owned_descriptors.append(self.allocator, owned);
        errdefer _ = self.owned_descriptors.pop();
        return self.putId(id, owned.value_type, .{ .descriptor = owned });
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

    fn put(self: *ServiceCollection, comptime Id: type, value: @FieldType(Entry, "value")) !?Entry {
        return self.putId(Id.id, @typeName(Id.Value), value);
    }

    fn putId(self: *ServiceCollection, id: []const u8, value_type: []const u8, value: @FieldType(Entry, "value")) !?Entry {
        const entry = try self.entries.getOrPut(id);
        const previous = if (entry.found_existing) entry.value_ptr.* else null;
        if (previous) |old| {
            if (!std.mem.eql(u8, old.value_type, value_type)) return error.ServiceTypeMismatch;
        }
        entry.value_ptr.* = .{ .value_type = value_type, .value = value };
        return previous;
    }

    /// A native adapter can detach before the collection is destroyed.
    /// Drop only its borrowed binding, never a replacement or a descriptor.
    pub fn removeInstance(self: *ServiceCollection, comptime Id: type, instance: *Id.Value) void {
        const entry = self.get(Id) orelse return;
        if (entry.value == .instance and entry.value.instance == @as(*anyopaque, instance)) {
            _ = self.entries.remove(Id.id);
        }
    }

    pub fn has(self: *const ServiceCollection, comptime Id: type) bool {
        return self.entries.contains(Id.id);
    }

    pub fn get(self: *const ServiceCollection, comptime Id: type) ?Entry {
        return self.entries.get(Id.id);
    }

    /// A collection of the same services. Descriptor values are duplicated so
    /// disposing either collection leaves the other usable.
    pub fn clone(self: *const ServiceCollection) !ServiceCollection {
        var result = ServiceCollection.init(self.allocator);
        errdefer result.deinit();
        try result.entries.ensureUnusedCapacity(self.entries.count());
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            const key = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            switch (value.value) {
                .instance => try result.entries.put(key, value),
                .descriptor => |descriptor| {
                    const owned = try descriptor.clone(self.allocator);
                    errdefer owned.destroy(self.allocator);
                    try result.owned_descriptors.append(self.allocator, owned);
                    errdefer _ = result.owned_descriptors.pop();
                    try result.entries.put(key, .{ .value_type = value.value_type, .value = .{ .descriptor = owned } });
                },
            }
        }
        return result;
    }
};
