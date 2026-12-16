// Port of strict service lookup, singleton construction, descriptor creation
// and invokeFunction from `src/vs/platform/instantiation/common/instantiationService.ts`.
// Factories request dependencies explicitly through a scoped ServicesAccessor;
// SyncDescriptor values carry their factory because Zig has no decorators or
// runtime constructor reflection. Declared descriptor `dependencies` are the
// explicit replacement for decorator metadata: they are created first unless
// the dependency is registered as a delayed descriptor, matching the upstream
// proxy boundary. The window idle queue replaces GlobalIdleValue. A direct
// accessor.get requests the concrete instance and cancels pending idle work.
const std = @import("std");
const api = @import("instantiation.zig");
const dispatch = @import("../../../base/common/windowDispatch.zig");
const collection = @import("serviceCollection.zig");
const descriptors = @import("descriptors.zig");
const ServicesAccessor = api.ServicesAccessor;
const Subscription = @import("../../../base/common/event.zig").SignalSubscription;
pub const instantiation_service_id = api.ServiceIdentifier(InstantiationService, "instantiationService");

pub const Options = struct {
    /// Upstream `_strict`: unknown services become errors instead of a traced
    /// warning. Zig always returns `error.UnknownService` because it has no
    /// `undefined` pointer to hand out and no console warning channel.
    strict: bool = false,
    idle_queue: ?*dispatch.Queue = null,
};

/// Zig has no property proxy. A consumer takes a typed service reference
/// during injection, chooses the onDid/onWill subscription explicitly, and
/// calls get for an operation that needs the real instance.
pub fn DelayedService(comptime Id: type) type {
    return struct {
        owner: *InstantiationService,

        pub fn get(self: @This()) !*Id.Value {
            if (self.owner.disposed) return error.ServiceDisposed;
            return @ptrCast(@alignCast(try self.owner.getOrCreate(Id.id, @typeName(Id.Value))));
        }

        pub fn listen(self: @This(), context: anytype, comptime subscribe: fn (*Id.Value, @TypeOf(context)) anyerror!Subscription) !Subscription {
            if (self.owner.disposed) return error.ServiceDisposed;
            const pending = self.owner.delayed.get(Id.id) orelse return subscribe(try self.get(), context);
            if (pending.failure) |err| return err;
            const entry = self.owner.services.entries.get(Id.id) orelse return error.UnknownService;
            if (entry.value == .instance) return subscribe(try self.get(), context);
            const Adapter = struct {
                fn attach(instance: *anyopaque, raw: *anyopaque) !Subscription {
                    return subscribe(@ptrCast(@alignCast(instance)), @ptrCast(@alignCast(raw)));
                }
            };
            const index = pending.listeners.items.len;
            try pending.listeners.append(self.owner.allocator, .{ .context = context, .attach = Adapter.attach });
            return .{ .emitter = pending, .listener_id = index, .remove = InstantiationService.Delayed.remove };
        }
    };
}

pub const InstantiationService = struct {
    allocator: std.mem.Allocator,
    services: *collection.ServiceCollection,
    parent: ?*InstantiationService = null,
    children: std.ArrayList(*InstantiationService) = .empty,
    owned: std.ArrayList(Owned) = .empty,
    creating: std.StringHashMapUnmanaged(void) = .empty,
    idle_queue: ?*dispatch.Queue = null,
    delayed: std.StringHashMapUnmanaged(*Delayed) = .empty,
    current: ?*const Scope = null,
    serial: usize = 0,
    strict: bool = false,
    disposed: bool = false,

    // The queue borrows an intrusive task. Keep its address stable when
    // the descriptor map grows or a consumer scope goes away.
    const Delayed = struct {
        owner: *InstantiationService,
        id: []const u8,
        task: dispatch.Task,
        failure: ?anyerror = null,
        listeners: std.ArrayList(?EarlyListener) = .empty,

        const EarlyListener = struct {
            context: *anyopaque,
            attach: *const fn (*anyopaque, *anyopaque) anyerror!Subscription,
            subscription: ?Subscription = null,
        };

        fn remove(context: *anyopaque, index: usize) void {
            const self: *Delayed = @ptrCast(@alignCast(context));
            const listener = self.listeners.items[index] orelse return;
            self.listeners.items[index] = null;
            if (listener.subscription) |subscription| subscription.dispose();
        }

        fn detachListeners(self: *Delayed) void {
            for (0..self.listeners.items.len) |i| remove(self, i);
        }

        fn attachListeners(self: *Delayed, instance: *anyopaque) !void {
            for (0..self.listeners.items.len) |i| {
                const listener = self.listeners.items[i] orelse continue;
                const subscription = try listener.attach(instance, listener.context);
                if (self.listeners.items[i]) |*current| {
                    current.subscription = subscription;
                } else subscription.dispose();
            }
        }

        fn run(context: *anyopaque, _: i64, _: bool) bool {
            const self: *Delayed = @ptrCast(@alignCast(context));
            _ = self.activate() catch return false;
            return false;
        }

        fn activate(self: *Delayed) anyerror!*anyopaque {
            if (self.owner.disposed) return error.ServiceDisposed;
            if (self.failure) |err| return err;
            self.task.cancel();
            const entry = self.owner.services.entries.get(self.id) orelse return error.UnknownService;
            switch (entry.value) {
                .instance => |instance| return instance,
                .descriptor => |descriptor| {
                    // Like AbstractIdleValue, remember a deferred factory
                    // error and surface it when the consumer asks for it.
                    return self.owner.instantiate(self.id, descriptor) catch |err| {
                        self.failure = err;
                        return err;
                    };
                },
            }
        }
    };

    pub fn getDelayed(self: *InstantiationService, comptime Id: type) !DelayedService(Id) {
        if (self.disposed) return error.ServiceDisposed;
        const found = self.findEntry(Id.id) orelse return error.UnknownService;
        if (!std.mem.eql(u8, found.entry.value_type, @typeName(Id.Value))) return error.ServiceTypeMismatch;
        switch (found.entry.value) {
            .instance => {},
            .descriptor => |descriptor| {
                if (descriptor.supports_delayed_instantiation) {
                    _ = try found.service.delay(Id.id);
                } else {
                    _ = try found.service.instantiate(Id.id, descriptor);
                }
            },
        }
        return .{ .owner = found.service };
    }

    fn delay(self: *InstantiationService, id: []const u8) !*Delayed {
        if (self.delayed.get(id)) |pending| return pending;
        const pending = try self.allocator.create(Delayed);
        errdefer self.allocator.destroy(pending);
        pending.* = .{
            .owner = self,
            .id = id,
            .task = .{ .queue = self.idle_queue, .idle = true, .context = pending, .run = Delayed.run },
        };
        try self.delayed.put(self.allocator, id, pending);
        pending.task.schedule(std.math.maxInt(i64));
        return pending;
    }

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
        self.* = .{ .allocator = allocator, .services = services, .strict = options.strict, .idle_queue = options.idle_queue };
        _ = try services.set(instantiation_service_id, self);
    }

    // As in upstream, a child overrides services locally and resolves other
    // services in the collection where their descriptor was registered.
    pub fn createChild(self: *InstantiationService, services: *collection.ServiceCollection) !*InstantiationService {
        if (self.disposed) return error.ServiceDisposed;
        try self.children.ensureUnusedCapacity(self.allocator, 1);
        const child = try self.allocator.create(InstantiationService);
        errdefer self.allocator.destroy(child);
        try child.initWithOptions(self.allocator, services, .{ .strict = self.strict, .idle_queue = self.idle_queue });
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
        var pending = self.delayed.valueIterator();
        while (pending.next()) |entry| {
            entry.*.task.cancel();
            entry.*.detachListeners();
        }
        while (self.children.pop()) |child| {
            child.deinit();
            self.allocator.destroy(child);
        }
        self.children.deinit(self.allocator);
        while (self.owned.pop()) |entry| entry.dispose(self.allocator, entry.instance, entry.context);
        self.owned.deinit(self.allocator);
        self.creating.deinit(self.allocator);
        pending = self.delayed.valueIterator();
        while (pending.next()) |entry| {
            entry.*.listeners.deinit(self.allocator);
            self.allocator.destroy(entry.*);
        }
        self.delayed.deinit(self.allocator);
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
            .descriptor => |descriptor| {
                if (found.service.delayed.get(id)) |pending| return pending.activate();
                return found.service.instantiate(id, descriptor);
            },
        }
    }

    fn instantiate(self: *InstantiationService, id: []const u8, descriptor: descriptors.Descriptor) anyerror!*anyopaque {
        const active = try self.creating.getOrPut(self.allocator, id);
        if (active.found_existing) return error.CyclicServiceDependency;
        defer _ = self.creating.remove(id);

        try self.ensureDependencies(descriptor);

        const instance = try self.invokeFunction(makeInstance, .{ self.allocator, descriptor });
        errdefer descriptor.dispose(self.allocator, instance);
        const delayed = self.delayed.get(id);
        errdefer if (delayed) |pending| pending.detachListeners();
        if (delayed) |pending| try pending.attachListeners(instance);
        try self.owned.append(self.allocator, .{
            .instance = instance,
            .dispose = descriptor.dispose_fn,
            .context = descriptor.context,
        });
        const entry = self.services.entries.getPtr(id) orelse return error.UnknownService;
        entry.value = .{ .instance = instance };
        return instance;
    }

    /// Eager dependencies are ready before the consumer. Injection of a
    /// delayed dependency schedules it in the descriptor owner's scope.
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
                    if (dependency_descriptor.supports_delayed_instantiation) {
                        _ = try found.service.delay(dependency.id);
                        continue;
                    }
                    _ = try self.getOrCreate(dependency.id, dependency.value_type);
                },
            }
        }
    }

    fn makeInstance(accessor: ServicesAccessor, allocator: std.mem.Allocator, descriptor: descriptors.Descriptor) !*anyopaque {
        return descriptor.create(allocator, accessor);
    }
};
