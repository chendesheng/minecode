// Port of `src/vs/platform/instantiation/common/extensions.ts`.
//
// Upstream keeps the singleton registrations in a module-level array filled by
// side-effect imports. Zig has no module evaluation side effects and the
// repository forbids hidden global state, so the same descriptors live in an
// explicitly owned `SingletonRegistry` created by the composition root for
// each window. `registerSingleton` and `getSingletonServiceDescriptors` keep
// their upstream meaning; `apply` is the Zig equivalent of Workbench setting
// every registered descriptor into its service collection.
const std = @import("std");
const api = @import("instantiation.zig");
const descriptors = @import("descriptors.zig");
const ServiceCollection = @import("serviceCollection.zig").ServiceCollection;

pub const InstantiationType = enum(u8) {
    /// Instantiate this service as soon as a consumer depends on it.
    eager = 0,
    /// Instantiate this service on first use. The better registration for
    /// services that are not needed during startup.
    delayed = 1,
};

pub const SingletonDescriptor = struct {
    key: api.ServiceKey,
    descriptor: descriptors.Descriptor,
};

pub const SingletonRegistry = struct {
    allocator: std.mem.Allocator,
    entries: std.ArrayList(SingletonDescriptor) = .empty,

    pub fn init(allocator: std.mem.Allocator) SingletonRegistry {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *SingletonRegistry) void {
        for (self.entries.items) |entry| entry.descriptor.destroy(self.allocator);
        self.entries.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn registerSingleton(
        self: *SingletonRegistry,
        comptime Id: type,
        descriptor: descriptors.SyncDescriptor(Id.Value),
    ) !void {
        const owned = try descriptors.createOwned(Id.Value, descriptor, self.allocator);
        errdefer owned.destroy(self.allocator);
        try self.entries.append(self.allocator, .{ .key = Id.key, .descriptor = owned });
    }

    pub fn getSingletonServiceDescriptors(self: *const SingletonRegistry) []const SingletonDescriptor {
        return self.entries.items;
    }

    /// Copies every registered descriptor into the window's service
    /// collection. The registry remains usable for another independent
    /// window; the collection owns its own descriptor copies and instances.
    pub fn apply(self: *const SingletonRegistry, services: *ServiceCollection) !void {
        if (self.entries.items.len > 0) {
            try services.ensureUnusedCapacity(@intCast(self.entries.items.len));
        }
        for (self.entries.items) |entry| _ = try services.setErased(entry.key, entry.descriptor);
    }
};

pub fn registerSingleton(
    registry: *SingletonRegistry,
    comptime Id: type,
    descriptor: descriptors.SyncDescriptor(Id.Value),
) !void {
    return registry.registerSingleton(Id, descriptor);
}

pub fn getSingletonServiceDescriptors(registry: *const SingletonRegistry) []const SingletonDescriptor {
    return registry.getSingletonServiceDescriptors();
}

/// Convenience for the common `registerSingleton(id, ctor, type)` shape with
/// an explicit Zig factory. Equality to `.delayed` sets
/// `supports_delayed_instantiation`, matching `Boolean(...)` upstream.
pub fn registerSingletonType(
    registry: *SingletonRegistry,
    comptime Id: type,
    comptime instantiation_type: InstantiationType,
    comptime create: fn (std.mem.Allocator, api.ServicesAccessor) anyerror!*Id.Value,
    comptime dispose: fn (std.mem.Allocator, *Id.Value) void,
) !void {
    return registry.registerSingleton(Id, .{
        .create = create,
        .dispose = dispose,
        .supports_delayed_instantiation = instantiation_type == .delayed,
    });
}
