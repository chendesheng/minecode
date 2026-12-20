// Port of strict service lookup, singleton construction, descriptor creation
// and invokeFunction from `src/vs/platform/instantiation/common/instantiationService.ts`.
//
// Intentional Zig adaptations:
// - Factories request dependencies explicitly through a scoped ServicesAccessor;
//   SyncDescriptor values carry their factory because Zig has no decorators or
//   runtime constructor reflection.
// - Declared descriptor `dependencies` replace decorator metadata and are
//   resolved bottom-up via stack-framed DFS (`ActiveInstantiation`) rather than
//   allocating a per-instantiation `Graph` (`graph.ts`). Dev-only `_globalGraph`
//   and `Trace` diagnostics, along with JS `StrictServiceCollection` static-arg
//   padding checks, are omitted.
// - `DelayedService(Id)` and the window idle queue replace JavaScript `Proxy`
//   and `GlobalIdleValue`. A direct `accessor.get` requests the concrete
//   instance and cancels pending idle work.
// - `destroy()` and `createChildWithStore()` provide O(1) parent detachment
//   and immediate memory reclamation alongside idempotent `deinit()`.
const std = @import("std");
const api = @import("instantiation.zig");
const dispatch = @import("../../../base/common/windowDispatch.zig");
const lifecycle = @import("../../../base/common/lifecycle.zig");
const collection = @import("serviceCollection.zig");
const descriptors = @import("descriptors.zig");
const ServicesAccessor = api.ServicesAccessor;
const ServiceKey = api.ServiceKey;
const TypeId = api.TypeId;
const Subscription = @import("../../../base/common/event.zig").SignalSubscription;

pub const instantiation_service_id = api.ServiceIdentifier(InstantiationService, "instantiationService");

pub const Options = struct {
    /// Upstream `_strict`: unknown declared dependencies become errors before
    /// the consumer factory runs. Direct `accessor.get` always returns
    /// `error.UnknownService` because Zig has no `undefined` pointer.
    strict: bool = false,
    idle_queue: ?*dispatch.Queue = null,
};

/// Zig has no property proxy. A consumer takes a typed service reference
/// during injection, chooses the onDid/onWill subscription explicitly, and
/// calls `get` for an operation that needs the real instance. Once materialized
/// (or when already instantiated), `get` and `listen` bypass hash map lookups.
pub fn DelayedService(comptime Id: type) type {
    return struct {
        owner: *InstantiationService,
        state: union(enum) {
            unresolved,
            instance: *Id.Value,
            pending: *InstantiationService.Delayed,
        } = .unresolved,

        pub fn get(self: @This()) !*Id.Value {
            if (self.owner.disposed) return error.ServiceDisposed;
            return switch (self.state) {
                .unresolved => @ptrCast(@alignCast(try self.owner.getOrCreate(Id.key, Id.value_type))),
                .instance => |inst| inst,
                .pending => |pending| {
                    if (pending.instance) |inst| return @ptrCast(@alignCast(inst));
                    return @ptrCast(@alignCast(try pending.activate()));
                },
            };
        }

        pub fn listen(self: @This(), context: anytype, comptime subscribe: fn (*Id.Value, @TypeOf(context)) anyerror!Subscription) !Subscription {
            if (self.owner.disposed) return error.ServiceDisposed;
            const pending = switch (self.state) {
                .unresolved => self.owner.delayed.get(Id.key) orelse return subscribe(try self.get(), context),
                .instance => |inst| return subscribe(inst, context),
                .pending => |p| p,
            };
            if (pending.instance) |inst| return subscribe(@ptrCast(@alignCast(inst)), context);
            if (pending.failure) |err| return err;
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
    first_child: ?*InstantiationService = null,
    prev_sibling: ?*InstantiationService = null,
    next_sibling: ?*InstantiationService = null,
    store: ?*lifecycle.DisposableStore = null,
    owned: std.ArrayList(Owned) = .empty,
    active_instantiations: ?*const ActiveInstantiation = null,
    idle_queue: ?*dispatch.Queue = null,
    delayed: std.HashMapUnmanaged(ServiceKey, *Delayed, ServiceKey.HashContext, std.hash_map.default_max_load_percentage) = .empty,
    current: ?*const Scope = null,
    serial: usize = 0,
    strict: bool = false,
    disposed: bool = false,

    // The queue and DelayedService references borrow this stable heap address.
    const Delayed = struct {
        owner: *InstantiationService,
        key: ServiceKey,
        task: dispatch.Task,
        instance: ?*anyopaque = null,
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
            if (self.instance) |inst| return inst;
            if (self.failure) |err| return err;
            self.task.cancel();
            const entry = self.owner.services.entries.get(self.key) orelse return error.UnknownService;
            switch (entry.value) {
                .instance => |instance| {
                    self.instance = instance;
                    return instance;
                },
                .descriptor => |descriptor| {
                    // Like AbstractIdleValue, remember a deferred factory
                    // error and surface it when the consumer asks for it.
                    return self.owner.instantiate(self.key, descriptor) catch |err| {
                        self.failure = err;
                        return err;
                    };
                },
            }
        }
    };

    const Owned = struct {
        instance: *anyopaque,
        dispose: *const fn (std.mem.Allocator, *anyopaque, *const anyopaque) void,
        dispose_target: *const anyopaque,
    };
    const Scope = struct { serial: usize, previous: ?*const Scope };
    const ActiveInstantiation = struct { key: ServiceKey, previous: ?*const ActiveInstantiation };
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
        return self.createChildWithStore(services, null);
    }

    /// Mirrors upstream `createChild(services, store?: DisposableStore)`.
    /// When `store` is supplied, disposing `store` detaches and frees the child
    /// immediately; if the parent is disposed first, the child is safely
    /// unlinked from `store` before being freed.
    pub fn createChildWithStore(self: *InstantiationService, services: *collection.ServiceCollection, store: ?*lifecycle.DisposableStore) !*InstantiationService {
        if (self.disposed) return error.ServiceDisposed;
        if (store) |s| {
            if (s.isDisposed) return error.ServiceDisposed;
            try s.disposables.ensureUnusedCapacity(self.allocator, 1);
        }
        const child = try self.allocator.create(InstantiationService);
        errdefer self.allocator.destroy(child);
        try child.initWithOptions(self.allocator, services, .{ .strict = self.strict, .idle_queue = self.idle_queue });
        errdefer child.deinit();
        self.attachChild(child);
        if (store) |s| {
            child.store = s;
            s.add(child.disposableHandle());
        }
        return child;
    }

    fn attachChild(self: *InstantiationService, child: *InstantiationService) void {
        child.parent = self;
        child.prev_sibling = null;
        child.next_sibling = self.first_child;
        if (self.first_child) |head| head.prev_sibling = child;
        self.first_child = child;
    }

    fn detachFromParent(self: *InstantiationService) void {
        const parent = self.parent orelse return;
        if (self.prev_sibling) |prev| {
            prev.next_sibling = self.next_sibling;
        } else if (parent.first_child == self) {
            parent.first_child = self.next_sibling;
        }
        if (self.next_sibling) |next| {
            next.prev_sibling = self.prev_sibling;
        }
        self.parent = null;
        self.prev_sibling = null;
        self.next_sibling = null;
    }

    fn destroyFromStore(self: *InstantiationService) void {
        self.store = null;
        self.destroy();
    }

    fn disposableHandle(self: *InstantiationService) lifecycle.IDisposable {
        return lifecycle.IDisposable.from(InstantiationService, self, destroyFromStore);
    }

    /// Detaches a heap-allocated child from its parent and optional
    /// `DisposableStore`, disposes its owned services and children, and frees
    /// the child allocation immediately.
    pub fn destroy(self: *InstantiationService) void {
        const allocator = self.allocator;
        if (self.store) |s| {
            self.store = null;
            _ = s.deleteAndLeak(self.disposableHandle());
        }
        self.detachFromParent();
        self.deinit();
        allocator.destroy(self);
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
        while (self.first_child) |child| {
            child.destroy();
        }
        while (self.owned.pop()) |entry| entry.dispose(self.allocator, entry.instance, entry.dispose_target);
        self.owned.deinit(self.allocator);
        pending = self.delayed.valueIterator();
        while (pending.next()) |entry| {
            entry.*.listeners.deinit(self.allocator);
            self.allocator.destroy(entry.*);
        }
        self.delayed.deinit(self.allocator);
    }

    pub fn getDelayed(self: *InstantiationService, comptime Id: type) !DelayedService(Id) {
        if (self.disposed) return error.ServiceDisposed;
        const found = self.findEntry(Id.key) orelse return error.UnknownService;
        if (found.entry.value_type != Id.value_type) return error.ServiceTypeMismatch;
        return switch (found.entry.value) {
            .instance => |instance| .{
                .owner = found.service,
                .state = .{ .instance = @ptrCast(@alignCast(instance)) },
            },
            .descriptor => |descriptor| {
                if (descriptor.supports_delayed_instantiation) {
                    const pending = try found.service.delay(Id.key);
                    return .{
                        .owner = found.service,
                        .state = .{ .pending = pending },
                    };
                }
                const instance = try found.service.activateOrInstantiate(Id.key, descriptor);
                return .{
                    .owner = found.service,
                    .state = .{ .instance = @ptrCast(@alignCast(instance)) },
                };
            },
        };
    }

    fn delay(self: *InstantiationService, key: ServiceKey) !*Delayed {
        if (self.delayed.get(key)) |pending| return pending;
        const pending = try self.allocator.create(Delayed);
        errdefer self.allocator.destroy(pending);
        pending.* = .{
            .owner = self,
            .key = key,
            .task = .{ .queue = self.idle_queue, .idle = true, .context = pending, .run = Delayed.run },
        };
        try self.delayed.put(self.allocator, key, pending);
        pending.task.schedule(std.math.maxInt(i64));
        return pending;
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
        self.serial +%= 1;
        const scope = Scope{ .serial = self.serial, .previous = self.current };
        self.current = &scope;
        defer self.current = scope.previous;
        return @call(.auto, func, .{ServicesAccessor{ .service = self, .scope = scope.serial }} ++ args);
    }

    fn hasActiveScope(self: *const InstantiationService, serial: usize) bool {
        var scope = self.current;
        while (scope) |frame| : (scope = frame.previous) {
            if (frame.serial == serial) return true;
        }
        return false;
    }

    pub fn resolveScoped(self: *InstantiationService, serial: usize, key: ServiceKey, value_type: TypeId) anyerror!*anyopaque {
        if (self.disposed) return error.ServiceDisposed;
        if (!self.hasActiveScope(serial)) return error.AccessorOutsideInvocation;
        return self.getOrCreate(key, value_type);
    }

    pub fn getDelayedScoped(self: *InstantiationService, serial: usize, comptime Id: type) !DelayedService(Id) {
        if (self.disposed) return error.ServiceDisposed;
        if (!self.hasActiveScope(serial)) return error.AccessorOutsideInvocation;
        return self.getDelayed(Id);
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
        try self.ensureDependencies(descriptor.dependencies);
        self.serial +%= 1;
        const scope = Scope{ .serial = self.serial, .previous = self.current };
        self.current = &scope;
        defer self.current = scope.previous;
        return descriptor.create(self.allocator, .{ .service = self, .scope = scope.serial });
    }

    fn findEntry(self: *InstantiationService, key: ServiceKey) ?Found {
        var current: ?*InstantiationService = self;
        while (current) |svc| : (current = svc.parent) {
            if (svc.services.entries.getPtr(key)) |entry| {
                return .{ .service = svc, .entry = entry };
            }
        }
        return null;
    }

    fn getOrCreate(self: *InstantiationService, key: ServiceKey, value_type: TypeId) anyerror!*anyopaque {
        const found = self.findEntry(key) orelse return error.UnknownService;
        if (found.entry.value_type != value_type) return error.ServiceTypeMismatch;
        return switch (found.entry.value) {
            .instance => |instance| instance,
            .descriptor => |descriptor| found.service.activateOrInstantiate(key, descriptor),
        };
    }

    fn activateOrInstantiate(self: *InstantiationService, key: ServiceKey, descriptor: descriptors.Descriptor) anyerror!*anyopaque {
        if (self.delayed.get(key)) |pending| return pending.activate();
        return self.instantiate(key, descriptor);
    }

    fn invokeDescriptor(self: *InstantiationService, descriptor: descriptors.Descriptor) anyerror!*anyopaque {
        self.serial +%= 1;
        const scope = Scope{ .serial = self.serial, .previous = self.current };
        self.current = &scope;
        defer self.current = scope.previous;
        return descriptor.create(self.allocator, .{ .service = self, .scope = scope.serial });
    }

    fn instantiate(self: *InstantiationService, key: ServiceKey, descriptor: descriptors.Descriptor) anyerror!*anyopaque {
        var active = self.active_instantiations;
        while (active) |frame| : (active = frame.previous) {
            if (ServiceKey.eql(frame.key, key)) return error.CyclicServiceDependency;
        }
        const active_frame = ActiveInstantiation{ .key = key, .previous = self.active_instantiations };
        self.active_instantiations = &active_frame;
        defer self.active_instantiations = active_frame.previous;

        try self.ensureDependencies(descriptor.dependencies);

        const instance = try self.invokeDescriptor(descriptor);
        errdefer descriptor.dispose(self.allocator, instance);

        try self.owned.ensureUnusedCapacity(self.allocator, 1);
        const entry = self.services.entries.getPtr(key) orelse return error.UnknownService;
        const previous_entry = entry.value;
        entry.value = .{ .instance = instance };
        errdefer if (self.services.entries.getPtr(key)) |current_entry| {
            current_entry.value = previous_entry;
        };

        const delayed = self.delayed.get(key);
        if (delayed) |pending| {
            pending.instance = instance;
        }
        errdefer if (delayed) |pending| {
            pending.instance = null;
            pending.detachListeners();
        };

        if (delayed) |pending| try pending.attachListeners(instance);

        self.owned.appendAssumeCapacity(.{
            .instance = instance,
            .dispose = descriptor.dispose_fn,
            .dispose_target = descriptor.dispose_target,
        });
        return instance;
    }

    /// Eager dependencies are ready before the consumer. Injection of a
    /// delayed dependency schedules it in the descriptor owner's scope.
    fn ensureDependencies(self: *InstantiationService, deps: []const descriptors.Dependency) !void {
        for (deps) |dependency| {
            const dep_key = dependency.serviceKey();
            const found = self.findEntry(dep_key) orelse {
                if (self.strict) return error.UnknownService;
                continue;
            };
            if (found.entry.value_type != dependency.value_type) {
                return error.ServiceTypeMismatch;
            }
            switch (found.entry.value) {
                .instance => {},
                .descriptor => |dependency_descriptor| {
                    if (dependency_descriptor.supports_delayed_instantiation) {
                        _ = try found.service.delay(dep_key);
                        continue;
                    }
                    _ = try found.service.activateOrInstantiate(dep_key, dependency_descriptor);
                },
            }
        }
    }
};
