// Port of strict service lookup, singleton construction, descriptor creation
// and invokeFunction from `src/vs/platform/instantiation/common/instantiationService.ts`.
// Factories request dependencies explicitly through a scoped ServicesAccessor;
// SyncDescriptor values carry their factory because Zig has no decorators or
// runtime constructor reflection. Declared descriptor `dependencies` are the
// explicit replacement for decorator metadata: they are created first unless
// the dependency is registered as a delayed descriptor, matching the upstream
// proxy boundary. Zig service values have no runtime property lookup, so the
// JavaScript proxy's early event subscriptions and idle activation remain
// unported; a delayed descriptor is simply constructed on first lookup.
const std = @import("std");
const api = @import("instantiation.zig");
const collection = @import("serviceCollection.zig");
const descriptors = @import("descriptors.zig");
const ServicesAccessor = api.ServicesAccessor;
pub const instantiation_service_id = api.ServiceIdentifier(InstantiationService, "instantiationService");

pub const Options = struct {
    /// Upstream `_strict`: unknown services become errors instead of a traced
    /// warning. Zig always returns `error.UnknownService` because it has no
    /// `undefined` pointer to hand out and no console warning channel.
    strict: bool = false,
};

pub const InstantiationService = struct {
    allocator: std.mem.Allocator,
    services: *collection.ServiceCollection,
    parent: ?*InstantiationService = null,
    children: std.ArrayList(*InstantiationService) = .empty,
    owned: std.ArrayList(Owned) = .empty,
    creating: std.StringHashMapUnmanaged(void) = .empty,
    current: ?*const Scope = null,
    serial: usize = 0,
    strict: bool = false,
    disposed: bool = false,

    const Owned = struct {
        instance: *anyopaque,
        dispose: *const fn (std.mem.Allocator, *anyopaque, *const anyopaque) void,
        context: *const anyopaque,
    };
    const Scope = struct { serial: usize, previous: ?*const Scope };
    const Found = struct { service: *InstantiationService, entry: *const collection.Entry };

    pub fn init(self: *InstantiationService, allocator: std.mem.Allocator, services: *collection.ServiceCollection) !void {
        return self.initWithOptions(allocator, services, .{});
    }

    pub fn initWithOptions(self: *InstantiationService, allocator: std.mem.Allocator, services: *collection.ServiceCollection, options: Options) !void {
        self.* = .{ .allocator = allocator, .services = services, .strict = options.strict };
        _ = try services.set(instantiation_service_id, self);
    }

    // As in upstream, a child overrides services locally and resolves other
    // services in the collection where their descriptor was registered.
    pub fn createChild(self: *InstantiationService, services: *collection.ServiceCollection) !*InstantiationService {
        if (self.disposed) return error.ServiceDisposed;
        try self.children.ensureUnusedCapacity(self.allocator, 1);
        const child = try self.allocator.create(InstantiationService);
        errdefer self.allocator.destroy(child);
        try child.initWithOptions(self.allocator, services, .{ .strict = self.strict });
        child.parent = self;
        self.children.appendAssumeCapacity(child);
        return child;
    }

    pub fn isDisposed(self: *const InstantiationService) bool {
        return self.disposed;
    }

    pub fn deinit(self: *InstantiationService) void {
        if (self.disposed) return;
        self.disposed = true;
        while (self.children.pop()) |child| {
            child.deinit();
            self.allocator.destroy(child);
        }
        self.children.deinit(self.allocator);
        while (self.owned.pop()) |entry| entry.dispose(self.allocator, entry.instance, entry.context);
        self.owned.deinit(self.allocator);
        self.creating.deinit(self.allocator);
    }

    fn InvokeResult(comptime func: anytype) type {
        const result = @typeInfo(@TypeOf(func)).@"fn".return_type.?;
        return switch (@typeInfo(result)) {
            .error_union => |info| (info.error_set || error{ServiceDisposed})!info.payload,
            else => error{ServiceDisposed}!result,
        };
    }

    pub fn invokeFunction(self: *InstantiationService, comptime func: anytype, args: anytype) InvokeResult(func) {
        if (self.disposed) return error.ServiceDisposed;
        self.serial += 1;
        const scope = Scope{ .serial = self.serial, .previous = self.current };
        self.current = &scope;
        defer self.current = scope.previous;
        return @call(.auto, func, .{ServicesAccessor{ .context = self, .scope = scope.serial, .resolve = resolve }} ++ args);
    }

    fn resolve(context: *anyopaque, serial: usize, id: []const u8, value_type: []const u8) !*anyopaque {
        const self: *InstantiationService = @ptrCast(@alignCast(context));
        var scope = self.current;
        while (scope) |frame| : (scope = frame.previous) {
            if (frame.serial == serial) return self.getOrCreate(id, value_type);
        }
        return error.AccessorOutsideInvocation;
    }

    /// Typed creation from a descriptor. This is the Zig form of
    /// `createInstance(ctorOrDescriptor, ...)`: static arguments are captured
    /// by the descriptor's factory and service dependencies are resolved
    /// through the scoped accessor passed to it.
    pub fn createInstance(self: *InstantiationService, comptime T: type, descriptor: descriptors.SyncDescriptor(T)) !*T {
        if (self.disposed) return error.ServiceDisposed;
        // `createInstance(ctor, ...)` resolves the constructor's declared
        // dependencies before construction. Zig factories take their accessor
        // explicitly, so apply the same declared-dependency order first.
        try self.ensureDependencies(descriptor.erased());
        const Helper = struct {
            fn create(accessor: ServicesAccessor, service: *InstantiationService, value: descriptors.SyncDescriptor(T)) !*T {
                return value.create(service.allocator, accessor);
            }
        };
        return self.invokeFunction(Helper.create, .{ self, descriptor });
    }

    fn findEntry(self: *InstantiationService, id: []const u8) ?Found {
        if (self.services.entries.getPtr(id)) |entry| return .{ .service = self, .entry = entry };
        if (self.parent) |parent| return parent.findEntry(id);
        return null;
    }

    fn getOrCreate(self: *InstantiationService, id: []const u8, value_type: []const u8) anyerror!*anyopaque {
        const found = self.findEntry(id) orelse return error.UnknownService;
        if (!std.mem.eql(u8, found.entry.value_type, value_type)) return error.ServiceTypeMismatch;
        switch (found.entry.value) {
            .instance => |instance| return instance,
            .descriptor => |descriptor| return found.service.instantiate(id, descriptor),
        }
    }

    fn instantiate(self: *InstantiationService, id: []const u8, descriptor: descriptors.Descriptor) anyerror!*anyopaque {
        const active = try self.creating.getOrPut(self.allocator, id);
        if (active.found_existing) return error.CyclicServiceDependency;
        defer _ = self.creating.remove(id);

        try self.ensureDependencies(descriptor);

        const instance = try self.invokeFunction(makeInstance, .{ self.allocator, descriptor });
        errdefer descriptor.dispose(self.allocator, instance);
        try self.owned.append(self.allocator, .{
            .instance = instance,
            .dispose = descriptor.dispose_fn,
            .context = descriptor.context,
        });
        const entry = self.services.entries.getPtr(id) orelse return error.UnknownService;
        entry.value = .{ .instance = instance };
        return instance;
    }

    /// Creates declared eager dependencies in declaration order. Delayed
    /// descriptors are left for the consumer's first accessor.get, matching
    /// the upstream delayed-service proxy boundary.
    fn ensureDependencies(self: *InstantiationService, descriptor: descriptors.Descriptor) !void {
        for (descriptor.dependencies) |dependency| {
            const found = self.findEntry(dependency.id) orelse {
                if (self.strict) return error.UnknownService;
                continue;
            };
            if (!std.mem.eql(u8, found.entry.value_type, dependency.value_type)) {
                if (self.strict) return error.ServiceTypeMismatch;
                continue;
            }
            switch (found.entry.value) {
                .instance => {},
                .descriptor => |dependency_descriptor| {
                    if (dependency_descriptor.supports_delayed_instantiation) continue;
                    _ = try self.getOrCreate(dependency.id, dependency.value_type);
                },
            }
        }
    }

    fn makeInstance(accessor: ServicesAccessor, allocator: std.mem.Allocator, descriptor: descriptors.Descriptor) !*anyopaque {
        return descriptor.create(allocator, accessor);
    }
};
