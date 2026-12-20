// Port of `src/vs/platform/instantiation/common/descriptors.ts`.
//
// Zig has no runtime `new (...args)` or decorator metadata. A descriptor
// therefore carries the explicitly typed factory and disposal functions that
// the constructor and its decorators would express in TypeScript. Static
// arguments are captured by the factory function instead of stored in an
// `unknown[]`. The erased `Descriptor` is a plain value type storing the
// type-erased function pointers directly (no heap-allocated holder); only
// non-empty `dependencies` slices are duplicated into allocator-owned storage.
const std = @import("std");
const api = @import("instantiation.zig");
const ServicesAccessor = api.ServicesAccessor;
const ServiceKey = api.ServiceKey;
const TypeId = api.TypeId;

/// Explicit replacement for the constructor parameter decorators that
/// upstream reads with `_util.getServiceDependencies`. Declared dependencies
/// are resolved in declaration order before the descriptor's factory runs.
/// Dependencies naming a delayed descriptor are not pre-created: the consumer
/// resolves them on first use, which keeps upstream's delayed activation.
pub const Dependency = struct {
    id: []const u8,
    hash: u64,
    value_type: TypeId,

    pub fn serviceKey(self: Dependency) ServiceKey {
        return .{ .id = self.id, .hash = self.hash };
    }
};

pub fn dependency(comptime Id: type) Dependency {
    return .{ .id = Id.id, .hash = Id.key.hash, .value_type = Id.value_type };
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

        /// Returns a non-owning erased view of this descriptor. Calling
        /// `destroy` on the returned view is a safe no-op.
        pub fn erased(self: @This()) Descriptor {
            return erase(T, self, self.dependencies, false);
        }
    };
}

/// Type-erased descriptor stored by the service collection and the singleton
/// registry. Stores the underlying typed factory/dispose function pointers
/// directly alongside static comptime adapters, avoiding per-descriptor heap
/// allocations.
pub const Descriptor = struct {
    create_target: *const anyopaque,
    dispose_target: *const anyopaque,
    create_fn: *const fn (std.mem.Allocator, ServicesAccessor, *const anyopaque) anyerror!*anyopaque,
    dispose_fn: *const fn (std.mem.Allocator, *anyopaque, *const anyopaque) void,
    value_type: TypeId,
    supports_delayed_instantiation: bool,
    dependencies: []const Dependency,
    owns_dependencies: bool = false,

    pub fn create(self: Descriptor, allocator: std.mem.Allocator, accessor: ServicesAccessor) anyerror!*anyopaque {
        return self.create_fn(allocator, accessor, self.create_target);
    }

    pub fn dispose(self: Descriptor, allocator: std.mem.Allocator, instance: *anyopaque) void {
        self.dispose_fn(allocator, instance, self.dispose_target);
    }

    /// Duplicates any non-empty dependency slice so the returned descriptor
    /// owns its storage independently of the source collection or registry.
    pub fn clone(self: Descriptor, allocator: std.mem.Allocator) !Descriptor {
        var copy = self;
        if (self.dependencies.len > 0) {
            copy.dependencies = try allocator.dupe(Dependency, self.dependencies);
            copy.owns_dependencies = true;
        } else {
            copy.dependencies = &.{};
            copy.owns_dependencies = false;
        }
        return copy;
    }

    pub fn destroy(self: Descriptor, allocator: std.mem.Allocator) void {
        if (self.owns_dependencies and self.dependencies.len > 0) {
            allocator.free(self.dependencies);
        }
    }
};

/// Returns an erased `Descriptor` whose non-empty `dependencies` slice is
/// duplicated into allocator-owned storage. Release with `Descriptor.destroy`
/// (or hand it to a service collection, which takes ownership).
pub fn createOwned(comptime T: type, descriptor: SyncDescriptor(T), allocator: std.mem.Allocator) !Descriptor {
    if (descriptor.dependencies.len > 0) {
        // Registration can supply a temporary stack array. Duplicate the slice
        // so it outlives the caller's stack frame.
        const deps = try allocator.dupe(Dependency, descriptor.dependencies);
        return erase(T, descriptor, deps, true);
    }
    return erase(T, descriptor, &.{}, false);
}

fn erase(comptime T: type, descriptor: SyncDescriptor(T), deps: []const Dependency, owns_dependencies: bool) Descriptor {
    const CreateFn = *const fn (std.mem.Allocator, ServicesAccessor) anyerror!*T;
    const DisposeFn = *const fn (std.mem.Allocator, *T) void;
    const Adapter = struct {
        fn create(allocator: std.mem.Allocator, accessor: ServicesAccessor, target: *const anyopaque) anyerror!*anyopaque {
            const func: CreateFn = @ptrCast(@alignCast(target));
            const value = try func(allocator, accessor);
            return @ptrCast(value);
        }

        fn dispose(allocator: std.mem.Allocator, instance: *anyopaque, target: *const anyopaque) void {
            const func: DisposeFn = @ptrCast(@alignCast(target));
            func(allocator, @ptrCast(@alignCast(instance)));
        }
    };

    return .{
        .create_target = @ptrCast(descriptor.create),
        .dispose_target = @ptrCast(descriptor.dispose),
        .create_fn = Adapter.create,
        .dispose_fn = Adapter.dispose,
        .value_type = api.typeId(T),
        .supports_delayed_instantiation = descriptor.supports_delayed_instantiation,
        .dependencies = deps,
        .owns_dependencies = owns_dependencies,
    };
}
