// Port of `src/vs/platform/instantiation/common/descriptors.ts`.
//
// Zig has no runtime `new (...args)` or decorator metadata. A descriptor
// therefore carries the explicitly typed factory and disposal functions that
// the constructor and its decorators would express in TypeScript. Static
// arguments are captured by the factory function instead of stored in an
// `unknown[]`. The erased view is what a `ServiceCollection` stores; it keeps
// the descriptor value behind a stable, owned context so function pointers do
// not need closures.
const std = @import("std");
const ServicesAccessor = @import("instantiation.zig").ServicesAccessor;

/// Explicit replacement for the constructor parameter decorators that
/// upstream reads with `_util.getServiceDependencies`. Declared dependencies
/// are resolved in declaration order before the descriptor's factory runs.
/// Dependencies naming a delayed descriptor are not pre-created: the consumer
/// resolves them on first use, which keeps upstream's delayed activation.
pub const Dependency = struct {
    id: []const u8,
    value_type: []const u8,
};

pub fn dependency(comptime Id: type) Dependency {
    return .{ .id = Id.id, .value_type = @typeName(Id.Value) };
}

pub fn SyncDescriptor(comptime T: type) type {
    return struct {
        pub const Value = T;

        create: *const fn (std.mem.Allocator, ServicesAccessor) anyerror!*T,
        dispose: *const fn (std.mem.Allocator, *T) void,
        /// Corresponds to `SyncDescriptor.supportsDelayedInstantiation`.
        /// Delayed descriptors are not pre-created when another descriptor
        /// declares them as an eager dependency; they are constructed on the
        /// first service lookup by the consumer.
        supports_delayed_instantiation: bool = false,
        dependencies: []const Dependency = &.{},

        pub fn erased(self: *const @This()) Descriptor {
            return erase(T, self);
        }
    };
}

/// Type-erased descriptor stored by the service collection and the singleton
/// registry. The callbacks receive the descriptor context explicitly, which
/// is the Zig replacement for JavaScript closures.
pub const Descriptor = struct {
    context: *const anyopaque,
    create_fn: *const fn (std.mem.Allocator, ServicesAccessor, *const anyopaque) anyerror!*anyopaque,
    dispose_fn: *const fn (std.mem.Allocator, *anyopaque, *const anyopaque) void,
    clone_fn: *const fn (std.mem.Allocator, *const anyopaque) anyerror!Descriptor,
    destroy_fn: *const fn (std.mem.Allocator, *const anyopaque) void,
    value_type: []const u8,
    supports_delayed_instantiation: bool,
    dependencies: []const Dependency,

    pub fn create(self: Descriptor, allocator: std.mem.Allocator, accessor: ServicesAccessor) anyerror!*anyopaque {
        return self.create_fn(allocator, accessor, self.context);
    }

    pub fn dispose(self: Descriptor, allocator: std.mem.Allocator, instance: *anyopaque) void {
        self.dispose_fn(allocator, instance, self.context);
    }

    /// Duplicates the descriptor value and returns a descriptor that owns the
    /// duplicate. `ServiceCollection.clone` uses this to keep each collection
    /// independent of the other collection's lifetime.
    pub fn clone(self: Descriptor, allocator: std.mem.Allocator) !Descriptor {
        return self.clone_fn(allocator, self.context);
    }

    pub fn destroy(self: Descriptor, allocator: std.mem.Allocator) void {
        self.destroy_fn(allocator, self.context);
    }
};

/// Copies `descriptor` into allocator-owned storage and returns its erased
/// view. Release the result with `Descriptor.destroy` (or hand it to a service
/// collection, which takes ownership).
pub fn createOwned(comptime T: type, descriptor: SyncDescriptor(T), allocator: std.mem.Allocator) !Descriptor {
    const holder = try allocator.create(SyncDescriptor(T));
    errdefer allocator.destroy(holder);
    errdefer allocator.destroy(holder);
    holder.* = descriptor;
    // Registration can supply a temporary array. Only the identifiers and
    // type names inside it have static storage from dependency(Id).
    holder.dependencies = try allocator.dupe(Dependency, descriptor.dependencies);
    return erase(T, holder);
}

fn erase(comptime T: type, descriptor: *const SyncDescriptor(T)) Descriptor {
    const Adapter = struct {
        fn create(allocator: std.mem.Allocator, accessor: ServicesAccessor, context: *const anyopaque) anyerror!*anyopaque {
            const self: *const SyncDescriptor(T) = @ptrCast(@alignCast(context));
            const value = try self.create(allocator, accessor);
            return @ptrCast(value);
        }

        fn dispose(allocator: std.mem.Allocator, instance: *anyopaque, context: *const anyopaque) void {
            const self: *const SyncDescriptor(T) = @ptrCast(@alignCast(context));
            self.dispose(allocator, @ptrCast(@alignCast(instance)));
        }

        fn clone(allocator: std.mem.Allocator, context: *const anyopaque) anyerror!Descriptor {
            const self: *const SyncDescriptor(T) = @ptrCast(@alignCast(context));
            return createOwned(T, self.*, allocator);
        }

        fn destroy(allocator: std.mem.Allocator, context: *const anyopaque) void {
            const self: *const SyncDescriptor(T) = @ptrCast(@alignCast(context));
            allocator.free(self.dependencies);
            allocator.destroy(self);
        }
    };

    return .{
        .context = descriptor,
        .create_fn = Adapter.create,
        .dispose_fn = Adapter.dispose,
        .clone_fn = Adapter.clone,
        .destroy_fn = Adapter.destroy,
        .value_type = @typeName(T),
        .supports_delayed_instantiation = descriptor.supports_delayed_instantiation,
        .dependencies = descriptor.dependencies,
    };
}
