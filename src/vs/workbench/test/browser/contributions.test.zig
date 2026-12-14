// Port of src/vs/workbench/test/browser/contributions.test.ts.
// A native dispatch queue makes the two idle turns deterministic.
const std = @import("std");
const testing = std.testing;
const allocator = testing.allocator;
const Registry = @import("../../common/contributions.zig").WorkbenchContributions;
const LifecycleService = @import("../../services/lifecycle/common/lifecycleService.zig").LifecycleService;
const lifecycle = @import("../../services/lifecycle/common/lifecycle.zig");
const pane = @import("../../services/editor/common/editorPaneService.zig");
const EditorPaneService = @import("../../services/editor/browser/editorPaneService.zig").EditorPaneService;
const ServiceCollection = @import("../../../platform/instantiation/common/serviceCollection.zig").ServiceCollection;
const InstantiationService = @import("../../../platform/instantiation/common/instantiationService.zig").InstantiationService;
const Accessor = @import("../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Queue = @import("../../../base/common/windowDispatch.zig").Queue;

const Fixture = struct {
    registry: Registry = .init(allocator),
    phases: LifecycleService = .init(allocator),
    phase_api: lifecycle.ILifecycleService = undefined,
    panes: EditorPaneService = .init(allocator),
    pane_api: pane.IEditorPaneService = undefined,
    services: ServiceCollection = .init(allocator),
    instantiation: InstantiationService = undefined,
    window: Queue = .{ .io = testing.io },

    fn init(self: *Fixture) !void {
        self.phase_api = self.phases.interface();
        self.pane_api = self.panes.interface();
        _ = try self.services.set(lifecycle.lifecycle_service_id, &self.phase_api);
        _ = try self.services.set(pane.editor_pane_service_id, &self.pane_api);
        try self.instantiation.init(allocator, &self.services);
        self.registry.attachWindow(&self.window);
    }
    fn deinit(self: *Fixture) void {
        self.registry.deinit();
        self.window.deinitWindowEvents();
        self.instantiation.deinit();
        self.services.deinit();
        self.panes.deinit();
        self.phases.deinit();
    }
    fn start(self: *Fixture) !void {
        try self.instantiation.invokeFunction(startRegistry, .{&self.registry});
    }
    fn startRegistry(accessor: Accessor, registry: *Registry) !void {
        try registry.start(accessor);
    }
};

const Probe = struct {
    created: usize = 0,
    disposed: usize = 0,
    fail: bool = false,
    fn create(accessor: Accessor, probe: **Probe) !Registry.IDisposable {
        _ = try accessor.get(lifecycle.lifecycle_service_id);
        const self = probe.*;
        self.created += 1;
        if (self.fail) return error.ExpectedFailure;
        return .from(Probe, self, dispose);
    }
    fn dispose(self: *Probe) void {
        self.disposed += 1;
    }
};

test "Contributions: lazy and explicit lookups return one instance and release it once" {
    var f = Fixture{};
    try f.init();
    defer f.deinit();
    var a = Probe{};
    var b = Probe{};
    const r = &f.registry;
    try r.registerWorkbenchContribution2("a", Probe.create, &a, .lazy);
    try r.registerWorkbenchContribution2("b", Probe.create, &b, .{ .phase = .eventually });
    try testing.expectError(error.WorkbenchContributionsNotStarted, r.getWorkbenchContribution("a"));
    try f.start();
    try testing.expectEqual(0, a.created);
    const instance = try r.getWorkbenchContribution("a");
    try testing.expectEqual(instance, try r.getWorkbenchContribution("a"));
    try testing.expectEqual(1, a.created);
    try testing.expectError(error.DuplicateWorkbenchContribution, r.registerWorkbenchContribution2("a", Probe.create, &a, .lazy));
    _ = try r.getWorkbenchContribution("b");
    try f.phases.setPhase(.Restored);
    try f.phases.setPhase(.Eventually);
    _ = f.window.dispatch(0);
    _ = f.window.dispatch(0);
    try testing.expectEqual(1, b.created);
    f.phases.shutdown(.quit);
    r.dispose();
    try testing.expectEqual(1, a.disposed);
    try testing.expectEqual(1, b.disposed);
    try testing.expectError(error.WorkbenchContributionsDisposed, r.getWorkbenchContribution("a"));
}

test "Contributions: startup phases, failed factory, late registration and ordered idle phases" {
    var f = Fixture{};
    try f.init();
    defer f.deinit();
    var fail = Probe{ .fail = true };
    var early = Probe{};
    var ready = Probe{};
    var late = Probe{};
    var restored = Probe{};
    var last = Probe{};
    const r = &f.registry;
    try r.registerWorkbenchContribution2("fail", Probe.create, &fail, .{ .phase = .block_startup });
    try r.registerWorkbenchContribution2("early", Probe.create, &early, .{ .phase = .block_startup });
    try r.registerWorkbenchContribution2("ready", Probe.create, &ready, .{ .phase = .block_restore });
    try r.registerWorkbenchContribution2("last", Probe.create, &last, .{ .phase = .eventually });
    try r.registerWorkbenchContribution2("restored", Probe.create, &restored, .{ .phase = .after_restored });
    try f.start();
    try testing.expectEqual(1, fail.created);
    try testing.expectEqual(1, early.created);
    try testing.expectEqual(0, ready.created);
    try f.phases.setPhase(.Ready);
    try testing.expectEqual(1, ready.created);
    try r.registerWorkbenchContribution2("late", Probe.create, &late, .{ .phase = .block_restore });
    try testing.expectEqual(1, late.created);
    try f.phases.setPhase(.Restored);
    try f.phases.setPhase(.Eventually);
    try testing.expectEqual(0, restored.created);
    _ = f.window.dispatch(0);
    try testing.expectEqual(1, restored.created);
    try testing.expectEqual(0, last.created);
    _ = f.window.dispatch(0);
    try testing.expectEqual(1, last.created);
    f.phases.shutdown(.quit);
    try testing.expectEqual(0, fail.disposed);
    try testing.expectEqual(1, last.disposed);
}

test "Contributions: existing and future editor panes, shutdown cancels idle work" {
    var f = Fixture{};
    try f.init();
    defer f.deinit();
    var a = Probe{};
    var b = Probe{};
    var pending = Probe{};
    const r = &f.registry;
    try f.panes.instantiated.put(allocator, "existing", {});
    try r.registerWorkbenchContribution2("a", Probe.create, &a, .{ .editor_type_id = "existing" });
    try r.registerWorkbenchContribution2("b", Probe.create, &b, .{ .editor_type_id = "new" });
    try r.registerWorkbenchContribution2("pending", Probe.create, &pending, .{ .phase = .after_restored });
    try f.phases.setPhase(.Restored);
    try f.start();
    try testing.expectEqual(1, a.created);
    try testing.expectEqual(0, b.created);
    try f.panes.on_will_instantiate_editor_pane.fire("new");
    try f.panes.on_will_instantiate_editor_pane.fire("new");
    try testing.expectEqual(1, b.created);
    f.phases.shutdown(.quit);
    _ = f.window.dispatch(0);
    try testing.expectEqual(0, pending.created);
    try testing.expect(r.idle_phase == null and !r.eventually_pending);
    try testing.expectEqual(0, f.panes.on_will_instantiate_editor_pane.listenerCount());
}
