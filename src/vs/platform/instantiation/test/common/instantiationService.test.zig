// Port of the service lifetime, descriptor and scoped-accessor cases from
// `src/vs/platform/instantiation/test/common/instantiationService.test.ts`.
const std = @import("std");
const instantiation = @import("../../common/instantiation.zig");
const ServiceCollection = @import("../../common/serviceCollection.zig").ServiceCollection;
const InstantiationService = @import("../../common/instantiationService.zig").InstantiationService;
const ServicesAccessor = instantiation.ServicesAccessor;
const Counter = struct { created: usize = 0, disposed: usize = 0 };
const counter_id = instantiation.ServiceIdentifier(Counter, "counter");
const Example = struct {
    counter: *Counter,
    fn create(allocator: std.mem.Allocator, accessor: ServicesAccessor) !*Example {
        const counter = try accessor.get(counter_id);
        const example = try allocator.create(Example);
        example.* = .{ .counter = counter };
        counter.created += 1;
        return example;
    }
    fn dispose(allocator: std.mem.Allocator, self: *Example) void {
        self.counter.disposed += 1;
        allocator.destroy(self);
    }
    fn get(accessor: ServicesAccessor) !*Example {
        return accessor.get(example_id);
    }
};
const example_id = instantiation.ServiceIdentifier(Example, "example");

test "service collection is live and children share the parent's singleton" {
    const allocator = std.testing.allocator;
    var parent_collection = ServiceCollection.init(allocator);
    defer parent_collection.deinit();
    var child_collection = ServiceCollection.init(allocator);
    defer child_collection.deinit();
    var counter: Counter = .{};
    var shadow: Counter = .{};
    var parent: InstantiationService = undefined;
    try parent.init(allocator, &parent_collection);
    defer parent.deinit();
    const child = try parent.createChild(&child_collection);
    _ = try parent_collection.setFactory(example_id, Example.create, Example.dispose);
    try std.testing.expectError(error.UnknownService, child.invokeFunction(Example.get, .{}));
    _ = try parent_collection.set(counter_id, &counter);
    _ = try child_collection.set(counter_id, &shadow);
    const service = try child.invokeFunction(Example.get, .{});
    try std.testing.expectEqual(service, try parent.invokeFunction(Example.get, .{}));
    try std.testing.expectEqual(@as(usize, 1), counter.created);
    try std.testing.expectEqual(@as(usize, 0), shadow.created);
    child.deinit();
    try std.testing.expectError(error.ServiceDisposed, child.invokeFunction(Example.get, .{}));
    try std.testing.expectEqual(@as(usize, 0), counter.disposed);
    parent.deinit();
    try std.testing.expectEqual(@as(usize, 1), counter.disposed);
}

test "keeping an accessor outside invokeFunction is rejected" {
    var collection = ServiceCollection.init(std.testing.allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(std.testing.allocator, &collection);
    defer service.deinit();
    var accessor: ServicesAccessor = undefined;
    try service.invokeFunction(struct {
        fn capture(scoped: ServicesAccessor, result: *ServicesAccessor) !void {
            result.* = scoped;
        }
    }.capture, .{&accessor});
    try std.testing.expectError(error.AccessorOutsideInvocation, accessor.get(counter_id));
}

test "cyclic service dependency leaves the descriptor available for retry" {
    const Factory = struct {
        fn cycle(_: std.mem.Allocator, accessor: ServicesAccessor) anyerror!*Example {
            return accessor.get(example_id);
        }
    };
    var collection = ServiceCollection.init(std.testing.allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(std.testing.allocator, &collection);
    defer service.deinit();
    _ = try collection.setFactory(example_id, Factory.cycle, Example.dispose);
    try std.testing.expectError(error.CyclicServiceDependency, service.invokeFunction(Example.get, .{}));
    try std.testing.expectError(error.CyclicServiceDependency, service.invokeFunction(Example.get, .{}));
}

// --- Ported descriptor, child and disposal cases from the upstream suite ---

const descriptors = @import("../../common/descriptors.zig");
const extensions = @import("../../common/extensions.zig");

const ConsumerService = struct { value: u8 = 7 };
const consumer_id = instantiation.ServiceIdentifier(ConsumerService, "consumerService");
fn createConsumer(allocator: std.mem.Allocator, _: ServicesAccessor) anyerror!*ConsumerService {
    const self = try allocator.create(ConsumerService);
    self.* = .{};
    return self;
}
fn disposeConsumer(allocator: std.mem.Allocator, self: *ConsumerService) void {
    allocator.destroy(self);
}

test "descriptor caches the instance and resolves declared eager dependencies" {
    const allocator = std.testing.allocator;
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(allocator, &collection);
    defer service.deinit();
    var counter: Counter = .{};
    _ = try collection.set(counter_id, &counter);
    _ = try collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });
    _ = try collection.setDescriptor(consumer_id, .{
        .create = createConsumer,
        .dispose = disposeConsumer,
        .dependencies = &.{descriptors.dependency(example_id)},
    });

    // The declared dependency is constructed before its consumer even though
    // the consumer factory never asks for it.
    try std.testing.expectEqual(@as(usize, 0), counter.created);
    _ = try service.invokeFunction(struct {
        fn get(accessor: ServicesAccessor) !*ConsumerService {
            return accessor.get(consumer_id);
        }
    }.get, .{});
    try std.testing.expectEqual(@as(usize, 1), counter.created);

    const first = try service.invokeFunction(Example.get, .{});
    const second = try service.invokeFunction(Example.get, .{});
    try std.testing.expectEqual(first, second);
    try std.testing.expectEqual(@as(usize, 1), counter.created);
}

test "a delayed dependency is created only when the consumer looks it up" {
    const allocator = std.testing.allocator;
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(allocator, &collection);
    defer service.deinit();
    var counter: Counter = .{};
    _ = try collection.set(counter_id, &counter);
    _ = try collection.setDescriptor(example_id, .{
        .create = Example.create,
        .dispose = Example.dispose,
        .supports_delayed_instantiation = true,
    });
    _ = try collection.setDescriptor(consumer_id, .{
        .create = createConsumer,
        .dispose = disposeConsumer,
        .dependencies = &.{descriptors.dependency(example_id)},
    });

    _ = try service.invokeFunction(struct {
        fn get(accessor: ServicesAccessor) !*ConsumerService {
            return accessor.get(consumer_id);
        }
    }.get, .{});
    try std.testing.expectEqual(@as(usize, 0), counter.created);

    _ = try service.invokeFunction(Example.get, .{});
    try std.testing.expectEqual(@as(usize, 1), counter.created);
}

test "delayed dependencies activate once on window idle in their owning scope" {
    const allocator = std.testing.allocator;
    var queue = @import("../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    var overrides = ServiceCollection.init(allocator);
    defer overrides.deinit();
    var counter: Counter = .{};
    var shadow: Counter = .{};
    var service: InstantiationService = undefined;
    try service.initWithOptions(allocator, &collection, .{ .idle_queue = &queue });
    defer service.deinit();
    const child = try service.createChild(&overrides);
    _ = try collection.set(counter_id, &counter);
    _ = try overrides.set(counter_id, &shadow);
    _ = try collection.setDescriptor(example_id, .{
        .create = Example.create,
        .dispose = Example.dispose,
        .supports_delayed_instantiation = true,
    });
    try std.testing.expect(queue.idle.first == null);
    for (0..2) |_| {
        const consumer = try child.createInstance(ConsumerService, .{
            .create = createConsumer,
            .dispose = disposeConsumer,
            .dependencies = &.{descriptors.dependency(example_id)},
        });
        disposeConsumer(allocator, consumer);
    }
    try std.testing.expectEqual(0, counter.created);
    try std.testing.expect(queue.idle.first != null);
    child.deinit();
    _ = try queue.dispatchChecked(0);
    try std.testing.expectEqual(1, counter.created);
    try std.testing.expectEqual(0, shadow.created);
    try std.testing.expect(queue.idle.first == null);
    _ = try service.invokeFunction(Example.get, .{});
    try std.testing.expectEqual(1, counter.created);
    service.deinit();
    try std.testing.expectEqual(1, counter.disposed);
}

test "first use or disposal cancels pending idle construction" {
    const allocator = std.testing.allocator;
    for ([_]bool{ true, false }) |use| {
        var queue = @import("../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
        var collection = ServiceCollection.init(allocator);
        defer collection.deinit();
        var counter: Counter = .{};
        var service: InstantiationService = undefined;
        try service.initWithOptions(allocator, &collection, .{ .idle_queue = &queue });
        defer service.deinit();
        _ = try collection.set(counter_id, &counter);
        _ = try collection.setDescriptor(example_id, .{
            .create = Example.create,
            .dispose = Example.dispose,
            .supports_delayed_instantiation = true,
        });
        const consumer = try service.createInstance(ConsumerService, .{
            .create = createConsumer,
            .dispose = disposeConsumer,
            .dependencies = &.{descriptors.dependency(example_id)},
        });
        defer disposeConsumer(allocator, consumer);
        try std.testing.expect(queue.idle.first != null);
        if (use) {
            _ = try service.invokeFunction(Example.get, .{});
            try std.testing.expect(queue.idle.first == null);
        }
        service.deinit();
        try std.testing.expect(queue.scheduled.first == null);
        try std.testing.expect(queue.idle.first == null);
        try std.testing.expectEqual(@as(usize, @intFromBool(use)), counter.created);
        try std.testing.expectEqual(counter.created, counter.disposed);
    }
}

const event = @import("../../../../base/common/event.zig");
const EventService = struct {
    on_did_do_it: event.Emitter(void),
    counter: *Counter,

    fn create(allocator: std.mem.Allocator, accessor: ServicesAccessor) !*EventService {
        const counter = try accessor.get(counter_id);
        const self = try allocator.create(EventService);
        self.* = .{ .on_did_do_it = .init(allocator), .counter = counter };
        counter.created += 1;
        return self;
    }

    fn dispose(allocator: std.mem.Allocator, self: *EventService) void {
        self.on_did_do_it.deinit();
        self.counter.disposed += 1;
        allocator.destroy(self);
    }

    fn listen(self: *EventService, count: *usize) !event.SignalSubscription {
        return self.on_did_do_it.listenDisposable(count, struct {
            fn fired(_: void, value: *usize) !void {
                value.* += 1;
            }
        }.fired);
    }

    fn doIt(self: *EventService) !void {
        try self.on_did_do_it.fire({});
    }
};
const event_id = instantiation.ServiceIdentifier(EventService, "eventService");
const EventRef = @import("../../common/instantiationService.zig").DelayedService(event_id);

fn captureEvent(accessor: ServicesAccessor) !EventRef {
    return accessor.getDelayed(event_id);
}

test "Delayed and events, capture before init and dispose an early listener" {
    const allocator = std.testing.allocator;
    for ([_]bool{ false, true }) |idle| {
        var queue = @import("../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
        var collection = ServiceCollection.init(allocator);
        defer collection.deinit();
        var counter: Counter = .{};
        var count: usize = 0;
        var service: InstantiationService = undefined;
        try service.initWithOptions(allocator, &collection, .{ .idle_queue = &queue });
        defer service.deinit();
        _ = try collection.set(counter_id, &counter);
        _ = try collection.setDescriptor(event_id, .{
            .create = EventService.create,
            .dispose = EventService.dispose,
            .supports_delayed_instantiation = true,
        });

        const captured = try service.invokeFunction(captureEvent, .{});
        const first = try captured.listen(&count, EventService.listen);
        const second = try captured.listen(&count, EventService.listen);
        try std.testing.expectEqual(0, counter.created);
        try std.testing.expectEqual(0, count);
        second.dispose();
        if (idle) {
            _ = try queue.dispatchChecked(0);
            try std.testing.expectEqual(1, counter.created);
        }
        try (try captured.get()).doIt();
        try std.testing.expectEqual(1, counter.created);
        try std.testing.expectEqual(1, count);
        const third = try captured.listen(&count, EventService.listen);
        try (try captured.get()).doIt();
        try std.testing.expectEqual(3, count);
        first.dispose();
        try (try captured.get()).doIt();
        try std.testing.expectEqual(4, count);
        third.dispose();
        try (try captured.get()).doIt();
        try std.testing.expectEqual(4, count);
        service.deinit();
        try std.testing.expectEqual(1, counter.disposed);
        try std.testing.expectError(error.ServiceDisposed, captured.get());
        try std.testing.expectError(error.ServiceDisposed, captured.listen(&count, EventService.listen));
    }
}

const CycleA = struct {};
const CycleB = struct {};
const cycle_a_id = instantiation.ServiceIdentifier(CycleA, "cycleA");
const cycle_b_id = instantiation.ServiceIdentifier(CycleB, "cycleB");
fn createCycleA(allocator: std.mem.Allocator, _: ServicesAccessor) anyerror!*CycleA {
    const value = try allocator.create(CycleA);
    value.* = .{};
    return value;
}
fn createCycleB(allocator: std.mem.Allocator, _: ServicesAccessor) anyerror!*CycleB {
    const value = try allocator.create(CycleB);
    value.* = .{};
    return value;
}
fn disposeCycle(comptime T: type) fn (std.mem.Allocator, *T) void {
    return struct {
        fn dispose(allocator: std.mem.Allocator, value: *T) void {
            allocator.destroy(value);
        }
    }.dispose;
}

test "cyclic declared dependencies are diagnosed" {
    var collection = ServiceCollection.init(std.testing.allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(std.testing.allocator, &collection);
    defer service.deinit();
    _ = try collection.setDescriptor(cycle_a_id, .{
        .create = createCycleA,
        .dispose = disposeCycle(CycleA),
        .dependencies = &.{descriptors.dependency(cycle_b_id)},
    });
    _ = try collection.setDescriptor(cycle_b_id, .{
        .create = createCycleB,
        .dispose = disposeCycle(CycleB),
        .dependencies = &.{descriptors.dependency(cycle_a_id)},
    });
    try std.testing.expectError(error.CyclicServiceDependency, service.invokeFunction(struct {
        fn get(accessor: ServicesAccessor) !*CycleA {
            return accessor.get(cycle_a_id);
        }
    }.get, .{}));
}

test "failed construction leaves the descriptor available for retry" {
    const Flaky = struct { attempts: usize };
    const flaky_id = instantiation.ServiceIdentifier(Flaky, "flaky");
    const Factory = struct {
        var calls: usize = 0;
        fn create(allocator: std.mem.Allocator, _: ServicesAccessor) anyerror!*Flaky {
            calls += 1;
            if (calls == 1) return error.Boom;
            const value = try allocator.create(Flaky);
            value.* = .{ .attempts = calls };
            return value;
        }
        fn dispose(allocator: std.mem.Allocator, value: *Flaky) void {
            allocator.destroy(value);
        }
        fn get(accessor: ServicesAccessor) !*Flaky {
            return accessor.get(flaky_id);
        }
    };
    Factory.calls = 0;
    var collection = ServiceCollection.init(std.testing.allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(std.testing.allocator, &collection);
    defer service.deinit();
    _ = try collection.setDescriptor(flaky_id, .{ .create = Factory.create, .dispose = Factory.dispose });
    try std.testing.expectError(error.Boom, service.invokeFunction(Factory.get, .{}));
    const value = try service.invokeFunction(Factory.get, .{});
    try std.testing.expectEqual(@as(usize, 2), value.attempts);
    try std.testing.expect(service.owned.items.len == 1);
}

test "disposed instantiation services refuse further use" {
    var collection = ServiceCollection.init(std.testing.allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(std.testing.allocator, &collection);
    var counter: Counter = .{};
    _ = try collection.set(counter_id, &counter);
    _ = try collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });
    _ = try service.invokeFunction(Example.get, .{});
    service.deinit();
    try std.testing.expectError(error.ServiceDisposed, service.invokeFunction(Example.get, .{}));
    var child_collection = ServiceCollection.init(std.testing.allocator);
    defer child_collection.deinit();
    try std.testing.expectError(error.ServiceDisposed, service.createChild(&child_collection));
    try std.testing.expectError(error.ServiceDisposed, service.createInstance(Example, .{ .create = Example.create, .dispose = Example.dispose }));
    try std.testing.expectEqual(@as(usize, 1), counter.disposed);
    service.deinit(); // repeated shutdown is a no-op
    try std.testing.expectEqual(@as(usize, 1), counter.disposed);
}

test "parent disposes children but a child does not dispose the parent" {
    const allocator = std.testing.allocator;
    var parent_collection = ServiceCollection.init(allocator);
    defer parent_collection.deinit();
    var child_collection = ServiceCollection.init(allocator);
    defer child_collection.deinit();
    var counter: Counter = .{};
    _ = try parent_collection.set(counter_id, &counter);
    _ = try parent_collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });
    var parent: InstantiationService = undefined;
    try parent.init(allocator, &parent_collection);
    defer parent.deinit();
    const child = try parent.createChild(&child_collection);
    _ = try child.invokeFunction(Example.get, .{});
    child.deinit();
    try std.testing.expectEqual(@as(usize, 0), counter.disposed);
    _ = try parent.invokeFunction(Example.get, .{});
    parent.deinit();
    try std.testing.expectEqual(@as(usize, 1), counter.disposed);
}

test "descriptor creation and cloning keep independent collections and windows" {
    const allocator = std.testing.allocator;
    var registry = extensions.SingletonRegistry.init(allocator);
    defer registry.deinit();
    try extensions.registerSingleton(&registry, example_id, .{
        .create = Example.create,
        .dispose = Example.dispose,
        .supports_delayed_instantiation = true,
    });
    try extensions.registerSingletonType(&registry, consumer_id, .delayed, createConsumer, disposeConsumer);
    try std.testing.expectEqual(@as(usize, 2), extensions.getSingletonServiceDescriptors(&registry).len);
    try std.testing.expect(extensions.getSingletonServiceDescriptors(&registry)[0].descriptor.supports_delayed_instantiation);
    try std.testing.expect(extensions.getSingletonServiceDescriptors(&registry)[1].descriptor.supports_delayed_instantiation);

    // Nothing is constructed by registering or applying the descriptors.
    var first_collection = ServiceCollection.init(allocator);
    defer first_collection.deinit();
    try registry.apply(&first_collection);
    var first_counter: Counter = .{};
    _ = try first_collection.set(counter_id, &first_counter);
    try std.testing.expectEqual(@as(usize, 0), first_counter.created);

    // Each window gets its own collection and therefore its own instance.
    var second_collection = try first_collection.clone();
    defer second_collection.deinit();
    var second_counter: Counter = .{};
    _ = try second_collection.set(counter_id, &second_counter);
    // Cloning before instantiation yields a third independent descriptor.
    var clone_storage = try second_collection.clone();
    defer clone_storage.deinit();
    var clone_counter: Counter = .{};
    _ = try clone_storage.set(counter_id, &clone_counter);
    var first: InstantiationService = undefined;
    try first.init(allocator, &first_collection);
    defer first.deinit();
    var second: InstantiationService = undefined;
    try second.init(allocator, &second_collection);
    defer second.deinit();
    var third: InstantiationService = undefined;
    try third.init(allocator, &clone_storage);
    defer third.deinit();
    const one = try first.invokeFunction(Example.get, .{});
    const two = try second.invokeFunction(Example.get, .{});
    const three = try third.invokeFunction(Example.get, .{});
    try std.testing.expect(one != two and two != three and one != three);
    try std.testing.expectEqual(one, try first.invokeFunction(Example.get, .{}));
    try std.testing.expectEqual(@as(usize, 1), first_counter.created);
    try std.testing.expectEqual(@as(usize, 1), second_counter.created);
    try std.testing.expectEqual(@as(usize, 1), clone_counter.created);
}

test "createInstance creates an unregistered descriptor with a live accessor" {
    var collection = ServiceCollection.init(std.testing.allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(std.testing.allocator, &collection);
    defer service.deinit();
    var counter: Counter = .{};
    _ = try collection.set(counter_id, &counter);
    const created = try service.createInstance(Example, .{ .create = Example.create, .dispose = Example.dispose });
    try std.testing.expectEqual(@as(usize, 1), counter.created);
    try std.testing.expectEqual(@as(usize, 0), counter.disposed);
    // Like upstream `createInstance`, ad-hoc construction is not added to the
    // service's owned bucket; the caller disposes the result.
    try std.testing.expectEqual(@as(usize, 0), service.owned.items.len);
    Example.dispose(std.testing.allocator, created);
    try std.testing.expectEqual(@as(usize, 1), counter.disposed);
}

test "service collection clone duplicates descriptor storage" {
    const allocator = std.testing.allocator;
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    var counter: Counter = .{};
    _ = try collection.set(counter_id, &counter);
    var dependencies = [_]descriptors.Dependency{descriptors.dependency(counter_id)};
    _ = try collection.setDescriptor(example_id, .{
        .create = Example.create,
        .dispose = Example.dispose,
        .dependencies = &dependencies,
    });
    // The caller may reuse its registration stack before the first lookup.
    dependencies[0] = descriptors.dependency(example_id);
    const original = collection.get(example_id).?.value.descriptor;
    try std.testing.expectEqualStrings(counter_id.id, original.dependencies[0].id);
    var cloned = try collection.clone();
    defer cloned.deinit();
    try std.testing.expect(original.dependencies.ptr != cloned.get(example_id).?.value.descriptor.dependencies.ptr);
    collection.deinit();
    collection = ServiceCollection.init(allocator);
    var service: InstantiationService = undefined;
    try service.init(allocator, &cloned);
    defer service.deinit();
    const value = try service.invokeFunction(Example.get, .{});
    try std.testing.expect(value.counter == &counter);
    try std.testing.expectEqual(@as(usize, 1), counter.created);
}

test "child collection shadows a parent descriptor without replacing the parent instance" {
    const allocator = std.testing.allocator;
    var parent_collection = ServiceCollection.init(allocator);
    defer parent_collection.deinit();
    var child_collection = ServiceCollection.init(allocator);
    defer child_collection.deinit();
    var parent_counter: Counter = .{};
    var child_counter: Counter = .{};
    _ = try parent_collection.set(counter_id, &parent_counter);
    _ = try child_collection.set(counter_id, &child_counter);
    _ = try parent_collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });
    _ = try child_collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });
    var parent: InstantiationService = undefined;
    try parent.init(allocator, &parent_collection);
    defer parent.deinit();
    const child = try parent.createChild(&child_collection);
    const from_parent = try parent.invokeFunction(Example.get, .{});
    const from_child = try child.invokeFunction(Example.get, .{});
    try std.testing.expect(from_parent != from_child);
    try std.testing.expectEqual(@as(usize, 1), parent_counter.created);
    try std.testing.expectEqual(@as(usize, 1), child_counter.created);
}

test "invokeFunction propagates errors and expires its accessor scope" {
    var collection = ServiceCollection.init(std.testing.allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(std.testing.allocator, &collection);
    defer service.deinit();
    var captured: ServicesAccessor = undefined;
    try std.testing.expectError(error.Boom, service.invokeFunction(struct {
        fn run(accessor: ServicesAccessor, out: *ServicesAccessor) anyerror!void {
            out.* = accessor;
            return error.Boom;
        }
    }.run, .{&captured}));
    try std.testing.expectError(error.AccessorOutsideInvocation, captured.get(counter_id));
}

test "createInstance resolves declared dependencies before construction" {
    const allocator = std.testing.allocator;
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    var service: InstantiationService = undefined;
    try service.init(allocator, &collection);
    defer service.deinit();
    var counter: Counter = .{};
    _ = try collection.set(counter_id, &counter);
    _ = try collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });
    const consumer = try service.createInstance(ConsumerService, .{
        .create = createConsumer,
        .dispose = disposeConsumer,
        .dependencies = &.{descriptors.dependency(example_id)},
    });
    defer disposeConsumer(allocator, consumer);
    try std.testing.expectEqual(@as(u8, 7), consumer.value);
    try std.testing.expectEqual(@as(usize, 1), counter.created);
}

test "service collection overwrite returns previous, has, remove, and detects type mismatch" {
    const allocator = std.testing.allocator;
    const OtherCounter = struct { value: usize = 42 };
    const colliding_id = instantiation.ServiceIdentifier(OtherCounter, "counter");

    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();

    var first: Counter = .{ .created = 1 };
    var second: Counter = .{ .created = 2 };
    var other: OtherCounter = .{};

    try std.testing.expect(!collection.has(counter_id));
    try std.testing.expectEqual(@as(?@import("../../common/serviceCollection.zig").Entry, null), try collection.set(counter_id, &first));
    try std.testing.expect(collection.has(counter_id));
    try std.testing.expect(collection.get(counter_id).?.matchesType(counter_id));
    try std.testing.expect(!collection.get(counter_id).?.matchesType(colliding_id));

    const previous = (try collection.set(counter_id, &second)).?;
    try std.testing.expectEqual(@as(*anyopaque, &first), previous.value.instance);
    try std.testing.expectEqual(@as(*anyopaque, &second), collection.get(counter_id).?.value.instance);

    try std.testing.expectError(error.ServiceTypeMismatch, collection.set(colliding_id, &other));
    try std.testing.expect(collection.remove(counter_id));
    try std.testing.expect(!collection.has(counter_id));
    try std.testing.expect(!collection.remove(counter_id));
}

test "strict mode rejects missing declared dependencies and type mismatch is always rejected" {
    const allocator = std.testing.allocator;
    const Wrong = struct { value: u32 = 1 };
    const wrong_example_id = instantiation.ServiceIdentifier(Wrong, "example");
    const Probe = struct {
        var called: usize = 0;
        fn create(alloc: std.mem.Allocator, _: ServicesAccessor) anyerror!*ConsumerService {
            called += 1;
            return createConsumer(alloc, undefined);
        }
    };

    // strict: true fails before the consumer factory runs.
    {
        Probe.called = 0;
        var collection = ServiceCollection.init(allocator);
        defer collection.deinit();
        var service: InstantiationService = undefined;
        try service.initWithOptions(allocator, &collection, .{ .strict = true });
        defer service.deinit();
        try std.testing.expectError(error.UnknownService, service.createInstance(ConsumerService, .{
            .create = Probe.create,
            .dispose = disposeConsumer,
            .dependencies = &.{descriptors.dependency(example_id)},
        }));
        try std.testing.expectEqual(@as(usize, 0), Probe.called);
    }

    // strict: false still rejects ServiceTypeMismatch in declared dependencies.
    {
        Probe.called = 0;
        var collection = ServiceCollection.init(allocator);
        defer collection.deinit();
        var wrong: Wrong = .{};
        _ = try collection.set(wrong_example_id, &wrong);
        var service: InstantiationService = undefined;
        try service.initWithOptions(allocator, &collection, .{ .strict = false });
        defer service.deinit();
        try std.testing.expectError(error.ServiceTypeMismatch, service.createInstance(ConsumerService, .{
            .create = Probe.create,
            .dispose = disposeConsumer,
            .dependencies = &.{descriptors.dependency(example_id)},
        }));
        try std.testing.expectEqual(@as(usize, 0), Probe.called);
    }
}

test "recursive instantiation of a shared dependency constructs it once (#105562)" {
    const allocator = std.testing.allocator;
    const S2 = struct {
        id: usize,
        var created: usize = 0;
        fn create(alloc: std.mem.Allocator, _: ServicesAccessor) anyerror!*@This() {
            created += 1;
            const self = try alloc.create(@This());
            self.* = .{ .id = created };
            return self;
        }
        fn dispose(alloc: std.mem.Allocator, self: *@This()) void {
            alloc.destroy(self);
        }
    };
    const s2_id = instantiation.ServiceIdentifier(S2, "issue105562.service2");
    const S1 = struct {
        s2: *S2,
        fn create(alloc: std.mem.Allocator, accessor: ServicesAccessor) anyerror!*@This() {
            const insta = try accessor.get(@import("../../common/instantiationService.zig").instantiation_service_id);
            const s2 = try insta.invokeFunction(struct {
                fn get(a: ServicesAccessor) !*S2 {
                    return a.get(s2_id);
                }
            }.get, .{});
            const self = try alloc.create(@This());
            self.* = .{ .s2 = s2 };
            return self;
        }
        fn dispose(alloc: std.mem.Allocator, self: *@This()) void {
            alloc.destroy(self);
        }
    };
    const s1_id = instantiation.ServiceIdentifier(S1, "issue105562.service1");
    const S21 = struct {
        s1: *S1,
        s2: *S2,
        fn create(alloc: std.mem.Allocator, accessor: ServicesAccessor) anyerror!*@This() {
            const self = try alloc.create(@This());
            self.* = .{
                .s1 = try accessor.get(s1_id),
                .s2 = try accessor.get(s2_id),
            };
            return self;
        }
        fn dispose(alloc: std.mem.Allocator, self: *@This()) void {
            alloc.destroy(self);
        }
    };
    const s21_id = instantiation.ServiceIdentifier(S21, "issue105562.service21");

    S2.created = 0;
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    _ = try collection.setDescriptor(s1_id, .{ .create = S1.create, .dispose = S1.dispose });
    _ = try collection.setDescriptor(s2_id, .{ .create = S2.create, .dispose = S2.dispose });
    _ = try collection.setDescriptor(s21_id, .{
        .create = S21.create,
        .dispose = S21.dispose,
        .dependencies = &.{ descriptors.dependency(s1_id), descriptors.dependency(s2_id) },
    });
    var service: InstantiationService = undefined;
    try service.init(allocator, &collection);
    defer service.deinit();

    const s21 = try service.invokeFunction(struct {
        fn get(accessor: ServicesAccessor) !*S21 {
            return accessor.get(s21_id);
        }
    }.get, .{});
    try std.testing.expectEqual(@as(usize, 1), S2.created);
    try std.testing.expectEqual(s21.s1.s2, s21.s2);
}

test "re-entrant get inside an early delayed listener returns the initialized instance" {
    const allocator = std.testing.allocator;
    const Context = struct {
        ref: EventRef,
        seen: ?*EventService = null,
        count: usize = 0,

        fn subscribe(svc: *EventService, self: *@This()) !event.SignalSubscription {
            self.seen = try self.ref.get();
            return svc.listen(&self.count);
        }
    };

    var queue = @import("../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    var counter: Counter = .{};
    _ = try collection.set(counter_id, &counter);
    _ = try collection.setDescriptor(event_id, .{
        .create = EventService.create,
        .dispose = EventService.dispose,
        .supports_delayed_instantiation = true,
    });
    var service: InstantiationService = undefined;
    try service.initWithOptions(allocator, &collection, .{ .idle_queue = &queue });
    defer service.deinit();

    const captured = try service.invokeFunction(captureEvent, .{});
    var ctx = Context{ .ref = captured };
    const sub = try captured.listen(&ctx, Context.subscribe);
    defer sub.dispose();

    const instance = try captured.get();
    try std.testing.expectEqual(instance, ctx.seen.?);
    try instance.doIt();
    try std.testing.expectEqual(@as(usize, 1), ctx.count);
}

test "delayed service idle failure is cached and surfaced on get and listen" {
    const allocator = std.testing.allocator;
    const Failing = struct {
        var calls: usize = 0;
        fn create(_: std.mem.Allocator, _: ServicesAccessor) anyerror!*@This() {
            calls += 1;
            return error.DelayedInitFailed;
        }
        fn dispose(alloc: std.mem.Allocator, self: *@This()) void {
            alloc.destroy(self);
        }
        fn subscribe(_: *@This(), _: *usize) !event.SignalSubscription {
            unreachable;
        }
    };
    const failing_id = instantiation.ServiceIdentifier(Failing, "failingDelayed");

    Failing.calls = 0;
    var queue = @import("../../../../base/common/windowDispatch.zig").Queue{ .io = std.testing.io };
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    _ = try collection.setDescriptor(failing_id, .{
        .create = Failing.create,
        .dispose = Failing.dispose,
        .supports_delayed_instantiation = true,
    });
    var service: InstantiationService = undefined;
    try service.initWithOptions(allocator, &collection, .{ .idle_queue = &queue });
    defer service.deinit();

    const ref = try service.getDelayed(failing_id);
    _ = try queue.dispatchChecked(0);
    try std.testing.expectEqual(@as(usize, 1), Failing.calls);
    try std.testing.expectError(error.DelayedInitFailed, ref.get());
    var dummy: usize = 0;
    try std.testing.expectError(error.DelayedInitFailed, ref.listen(&dummy, Failing.subscribe));
    try std.testing.expectEqual(@as(usize, 1), Failing.calls);
}

test "disposing service during invokeFunction rejects further accessor lookups" {
    const allocator = std.testing.allocator;
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    var counter: Counter = .{};
    _ = try collection.set(counter_id, &counter);
    var service: InstantiationService = undefined;
    try service.init(allocator, &collection);
    defer service.deinit();

    try service.invokeFunction(struct {
        fn run(accessor: ServicesAccessor, owner: *InstantiationService) !void {
            _ = try accessor.get(counter_id);
            owner.deinit();
            try std.testing.expectError(error.ServiceDisposed, accessor.get(counter_id));
            try std.testing.expectError(error.ServiceDisposed, accessor.getDelayed(counter_id));
        }
    }.run, .{&service});
}

test "nested invokeFunction expires only the inner accessor" {
    const allocator = std.testing.allocator;
    var collection = ServiceCollection.init(allocator);
    defer collection.deinit();
    var counter: Counter = .{};
    _ = try collection.set(counter_id, &counter);
    var service: InstantiationService = undefined;
    try service.init(allocator, &collection);
    defer service.deinit();

    var outer_captured: ServicesAccessor = undefined;
    var inner_captured: ServicesAccessor = undefined;
    try service.invokeFunction(struct {
        fn outer(accessor: ServicesAccessor, owner: *InstantiationService, out_outer: *ServicesAccessor, out_inner: *ServicesAccessor) !void {
            out_outer.* = accessor;
            try owner.invokeFunction(struct {
                fn inner(inner_accessor: ServicesAccessor, out: *ServicesAccessor) !void {
                    out.* = inner_accessor;
                    _ = try inner_accessor.get(counter_id);
                }
            }.inner, .{out_inner});
            try std.testing.expectError(error.AccessorOutsideInvocation, out_inner.get(counter_id));
            try std.testing.expectError(error.AccessorOutsideInvocation, out_inner.getDelayed(counter_id));
            _ = try accessor.get(counter_id);
        }
    }.outer, .{ &service, &outer_captured, &inner_captured });
    try std.testing.expectError(error.AccessorOutsideInvocation, outer_captured.get(counter_id));
}

test "parent disposes live children and child destroy detaches immediately" {
    const allocator = std.testing.allocator;
    var parent_collection = ServiceCollection.init(allocator);
    defer parent_collection.deinit();
    var parent: InstantiationService = undefined;
    try parent.init(allocator, &parent_collection);
    defer parent.deinit();

    // Creating and destroying short-lived children leaves no entries on parent.
    var ephemeral_counter: Counter = .{};
    var ephemeral_collection = ServiceCollection.init(allocator);
    defer ephemeral_collection.deinit();
    _ = try ephemeral_collection.set(counter_id, &ephemeral_counter);
    _ = try ephemeral_collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });
    const ephemeral = try parent.createChild(&ephemeral_collection);
    _ = try ephemeral.invokeFunction(Example.get, .{});
    try std.testing.expectEqual(@as(usize, 1), ephemeral_counter.created);
    try std.testing.expect(parent.first_child != null);
    ephemeral.destroy();
    try std.testing.expect(parent.first_child == null);
    try std.testing.expectEqual(@as(usize, 1), ephemeral_counter.disposed);

    // Live children remaining at parent.deinit() are disposed and freed with their owned services.
    var live_counter: Counter = .{};
    var live_collection = ServiceCollection.init(allocator);
    defer live_collection.deinit();
    _ = try live_collection.set(counter_id, &live_counter);
    _ = try live_collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });
    const live_child = try parent.createChild(&live_collection);
    _ = try live_child.invokeFunction(Example.get, .{});
    try std.testing.expectEqual(@as(usize, 0), live_counter.disposed);
    parent.deinit();
    try std.testing.expectEqual(@as(usize, 1), live_counter.disposed);
}

test "createChildWithStore handles both store-first and parent-first disposal" {
    const lifecycle = @import("../../../../base/common/lifecycle.zig");
    const allocator = std.testing.allocator;

    // Order A: store.dispose() runs before parent.deinit().
    {
        var parent_collection = ServiceCollection.init(allocator);
        defer parent_collection.deinit();
        var child_collection = ServiceCollection.init(allocator);
        defer child_collection.deinit();
        var counter: Counter = .{};
        _ = try child_collection.set(counter_id, &counter);
        _ = try child_collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });

        var parent: InstantiationService = undefined;
        try parent.init(allocator, &parent_collection);
        defer parent.deinit();
        var store = lifecycle.DisposableStore.init(allocator);
        defer store.deinit();

        const child = try parent.createChildWithStore(&child_collection, &store);
        _ = try child.invokeFunction(Example.get, .{});
        store.dispose();
        try std.testing.expectEqual(@as(usize, 1), counter.disposed);
        try std.testing.expect(parent.first_child == null);

        // Creating a child against an already-disposed store fails cleanly.
        try std.testing.expectError(error.ServiceDisposed, parent.createChildWithStore(&child_collection, &store));
    }

    // Order B: parent.deinit() runs before store.dispose().
    {
        var parent_collection = ServiceCollection.init(allocator);
        defer parent_collection.deinit();
        var child_collection = ServiceCollection.init(allocator);
        defer child_collection.deinit();
        var counter: Counter = .{};
        _ = try child_collection.set(counter_id, &counter);
        _ = try child_collection.setDescriptor(example_id, .{ .create = Example.create, .dispose = Example.dispose });

        var parent: InstantiationService = undefined;
        try parent.init(allocator, &parent_collection);
        var store = lifecycle.DisposableStore.init(allocator);
        defer store.deinit();

        const child = try parent.createChildWithStore(&child_collection, &store);
        _ = try child.invokeFunction(Example.get, .{});
        parent.deinit();
        try std.testing.expectEqual(@as(usize, 1), counter.disposed);
        try std.testing.expectEqual(@as(usize, 0), store.size());
        store.dispose();
    }
}

test "descriptor registration, cloning, and instantiation are OOM-safe" {
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        const run = struct {
            fn exec(a: std.mem.Allocator) !void {
                var registry = extensions.SingletonRegistry.init(a);
                defer registry.deinit();
                try registry.registerSingleton(example_id, .{
                    .create = Example.create,
                    .dispose = Example.dispose,
                    .dependencies = &.{descriptors.dependency(counter_id)},
                });
                try registry.registerSingleton(consumer_id, .{
                    .create = createConsumer,
                    .dispose = disposeConsumer,
                    .dependencies = &.{descriptors.dependency(example_id)},
                });
                var collection = ServiceCollection.init(a);
                defer collection.deinit();
                try registry.apply(&collection);
                var cloned = try collection.clone();
                defer cloned.deinit();
                var counter: Counter = .{};
                _ = try cloned.set(counter_id, &counter);
                var service: InstantiationService = undefined;
                try service.init(a, &cloned);
                defer service.deinit();
                _ = try service.invokeFunction(struct {
                    fn get(accessor: ServicesAccessor) !*ConsumerService {
                        return accessor.get(consumer_id);
                    }
                }.get, .{});
            }
        }.exec;
        if (run(alloc)) |_| {
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}
