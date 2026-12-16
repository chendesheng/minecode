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
