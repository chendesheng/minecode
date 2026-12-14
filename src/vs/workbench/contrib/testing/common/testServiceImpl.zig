// Port of controller registration and resolved run orchestration from
// src/vs/workbench/contrib/testing/common/testServiceImpl.ts.
// The window owns separate collection, profile and result services. A host
// callback represents the local extension-host controller transport.
const std = @import("std");
const types = @import("testTypes.zig");
const contracts = @import("testService.zig");
const Collection = @import("mainThreadTestCollection.zig").MainThreadTestCollection;
const Profiles = @import("testProfileService.zig").TestProfileService;
const Results = @import("testResultService.zig").TestResultService;
const LiveTestResult = @import("testResult.zig").LiveTestResult;
const Window = @import("../../../../base/common/windowDispatch.zig").Queue;
const Emitter = @import("../../../../base/common/event.zig").Emitter;
const Allocator = std.mem.Allocator;
const cancellation = @import("../../../../base/common/cancellation.zig");
const Value = types.Value;
const observableModule = @import("../../../../base/common/observableInternal/observables/observableValue.zig");

const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const platformObservable = @import("../../../../platform/observable/common/platformObservableUtils.zig");

const CapabilityContext = struct {
    service: *TestService,
    mask: i64,
    fn compute(self: @This(), reader: *@import("../../../../base/common/observableInternal/base.zig").IReader) anyerror!keys.ContextKeyValue {
        const observable = try self.service.controllerCapabilitiesObservable();
        return .{ .boolean = (reader.read(i64, observable) & self.mask) != 0 };
    }
};

const ProviderCountContext = struct {
    service: *TestService,
    fn compute(self: @This(), reader: *@import("../../../../base/common/observableInternal/base.zig").IReader) anyerror!keys.ContextKeyValue {
        const observable = try self.service.controllerCountObservable();
        return .{ .number = @floatFromInt(reader.read(usize, observable)) };
    }
};

pub const TestService = struct {
    allocator: Allocator,
    collection: Collection,
    profiles: Profiles,
    results: Results,
    controllers: std.StringArrayHashMapUnmanaged(Controller) = .empty,
    controller_count_observable: ?*observableModule.ObservableValue(usize, void) = null,
    controller_capabilities_observable: ?*observableModule.ObservableValue(i64, void) = null,
    on_did_change: Emitter(void),
    host: ?Host = null,
    run_requests: std.Io.Group = .init,
    run_window: ?*Window = null,
    // Like upstream uiRunningTests, keep a cancellation source for each
    // in-flight resolved controller call, in addition to the run tracker.
    ui_running_tests: std.StringHashMapUnmanaged(*cancellation.CancellationTokenSource) = .empty,
    refresh_requests: std.Io.Group = .init,
    refresh_window: ?*Window = null,
    refreshing_count: usize = 0,
    on_did_change_refreshing: Emitter(void),
    provider_count_binding: ?*platformObservable.BoundContextKey(ProviderCountContext) = null,
    can_refresh_binding: ?*platformObservable.BoundContextKey(CapabilityContext) = null,
    can_related_code_binding: ?*platformObservable.BoundContextKey(CapabilityContext) = null,
    can_related_test_binding: ?*platformObservable.BoundContextKey(CapabilityContext) = null,
    refreshing: ?keys.IContextKey = null,

    pub const Host = struct {
        context: *anyopaque,
        run: *const fn (*anyopaque, Allocator, Value, cancellation.CancellationToken) anyerror!Value,
        notify: *const fn (*anyopaque, []const u8, []const Value) anyerror!void,
        refresh: *const fn (*anyopaque, Allocator, []const u8) anyerror!void,
    };

    pub const Controller = struct {
        arena: std.heap.ArenaAllocator,
        id: []const u8,
        label: []const u8,
        capabilities: i64,
    };

    pub fn init(a: Allocator, io: std.Io) TestService {
        return .{
            .allocator = a,
            .collection = .init(a),
            .profiles = .init(a),
            .results = .init(a, io),
            .on_did_change = .init(a),
            .on_did_change_refreshing = .init(a),
        };
    }

    pub fn bindContextKeys(self: *TestService, service: keys.IContextKeyService) !void {
        self.disposeContextKeys();
        errdefer self.disposeContextKeys();
        self.provider_count_binding = try platformObservable.bindContextKey(
            self.allocator,
            service,
            "testing.providerCount",
            .{ .number = 0 },
            ProviderCountContext{ .service = self },
            ProviderCountContext.compute,
        );
        const bindCapability = struct {
            fn bind(allocator: std.mem.Allocator, context_service: keys.IContextKeyService, key: []const u8, test_service: *TestService, mask: i64) !*platformObservable.BoundContextKey(CapabilityContext) {
                return platformObservable.bindContextKey(allocator, context_service, key, .{ .boolean = false }, CapabilityContext{ .service = test_service, .mask = mask }, CapabilityContext.compute);
            }
        }.bind;
        self.can_refresh_binding = try bindCapability(self.allocator, service, "testing.canRefresh", self, 1 << 1);
        self.can_related_code_binding = try bindCapability(self.allocator, service, "testing.canGoToRelatedCode", self, 1 << 2);
        self.can_related_test_binding = try bindCapability(self.allocator, service, "testing.canGoToRelatedTest", self, 1 << 3);
        self.refreshing = try service.createKey("testing.isRefreshing", .{ .boolean = false });
        self.refreshing.?.set(.{ .boolean = self.refreshing_count > 0 });
    }

    pub fn disposeContextKeys(self: *TestService) void {
        if (self.provider_count_binding) |binding| binding.destroy();
        if (self.can_refresh_binding) |binding| binding.destroy();
        if (self.can_related_code_binding) |binding| binding.destroy();
        if (self.can_related_test_binding) |binding| binding.destroy();
        if (self.refreshing) |key| key.dispose();
        self.provider_count_binding = null;
        self.can_refresh_binding = null;
        self.can_related_code_binding = null;
        self.can_related_test_binding = null;
        self.refreshing = null;
    }

    pub fn deinit(self: *TestService) void {
        self.cancelScheduledRuns();
        self.cancelRefreshTests();
        self.ui_running_tests.deinit(self.allocator);
        self.disposeContextKeys();
        self.on_did_change_refreshing.deinit();
        if (self.controller_count_observable) |count| count.destroy();
        if (self.controller_capabilities_observable) |capabilities| capabilities.destroy();
        for (self.controllers.values()) |*controller| controller.arena.deinit();
        self.controllers.deinit(self.allocator);
        self.on_did_change.deinit();
        self.results.deinit();
        self.profiles.deinit();
        self.collection.deinit();
    }

    fn publishControllerCount(self: *TestService) void {
        if (self.controller_count_observable) |count| count.set(self.controllers.count(), null, null);
        if (self.controller_capabilities_observable) |observable| {
            var capabilities: i64 = 0;
            for (self.controllers.values()) |controller| capabilities |= controller.capabilities;
            observable.set(capabilities, null, null);
        }
    }

    /// Lazily created so the service constructor stays infallible.
    pub fn controllerCountObservable(self: *TestService) !@import("../../../../base/common/observableInternal/base.zig").Observable(usize) {
        if (self.controller_count_observable == null) {
            self.controller_count_observable = try observableModule.observableValue(usize, void, self.allocator, "TestService.controllerCount", self.controllers.count(), null);
        }
        return self.controller_count_observable.?.observable();
    }

    /// Bitwise OR of all registered controller capabilities, mirroring the
    /// aggregate used by upstream's `bindCapability` context keys.
    pub fn controllerCapabilitiesObservable(self: *TestService) !@import("../../../../base/common/observableInternal/base.zig").Observable(i64) {
        if (self.controller_capabilities_observable == null) {
            var capabilities: i64 = 0;
            for (self.controllers.values()) |controller| capabilities |= controller.capabilities;
            self.controller_capabilities_observable = try observableModule.observableValue(i64, void, self.allocator, "TestService.controllerCapabilities", capabilities, null);
        }
        return self.controller_capabilities_observable.?.observable();
    }

    pub fn interface(self: *TestService) contracts.ITestService {
        return .{ .context = self, .collection = &self.collection, .register_fn = registerController, .update_fn = updateController, .unregister_fn = unregisterController, .publish_fn = publishDiff };
    }

    fn registerController(context: *anyopaque, id: []const u8, label: []const u8, capabilities: i64) !void {
        const self: *TestService = @ptrCast(@alignCast(context));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const owned_id = try a.dupe(u8, id);
        const owned_label = try a.dupe(u8, label);
        const controller: Controller = .{ .arena = arena, .id = owned_id, .label = owned_label, .capabilities = capabilities };
        const entry = try self.controllers.getOrPut(self.allocator, id);
        if (entry.found_existing) entry.value_ptr.arena.deinit();
        entry.key_ptr.* = controller.id;
        entry.value_ptr.* = controller;
        self.publishControllerCount();
        self.on_did_change.fire({}) catch {};
    }

    fn updateController(context: *anyopaque, id: []const u8, patch: Value) !void {
        const self: *TestService = @ptrCast(@alignCast(context));
        const controller = self.controllers.get(id) orelse return;
        try registerController(self, id, types.string(patch, "label") orelse controller.label, types.integer(patch, "capabilities") orelse controller.capabilities);
        self.publishControllerCount();
    }

    fn unregisterController(context: *anyopaque, id: []const u8) void {
        const self: *TestService = @ptrCast(@alignCast(context));
        const entry = self.controllers.fetchOrderedRemove(id) orelse return;
        self.publishControllerCount();
        var controller = entry.value;
        defer controller.arena.deinit();
        self.profiles.remove(controller.id, null);
        self.collection.removeController(controller.id);
        self.on_did_change.fire({}) catch {};
    }

    pub fn detachHost(self: *TestService) void {
        self.cancelScheduledRuns();
        self.cancelRefreshTests();
        self.host = null;
        while (self.controllers.count() > 0) unregisterController(self, self.controllers.keys()[self.controllers.count() - 1]);
    }

    fn publishDiff(context: *anyopaque, controller: []const u8, diff: []const Value) !void {
        const self: *TestService = @ptrCast(@alignCast(context));
        if (!self.controllers.contains(controller)) return error.UnknownTestController;
        try self.collection.publishDiff(controller, diff);
    }

    fn cancelScheduledRuns(self: *TestService) void {
        if (self.run_window) |window| self.run_requests.cancel(window.io);
        self.run_window = null;
    }

    pub fn scheduleRun(self: *TestService, window: *@import("../../../../base/common/windowDispatch.zig").Queue, value: Value) !void {
        const request = try self.allocator.create(RunRequest);
        errdefer self.allocator.destroy(request);
        request.* = .{ .owner = self, .arena = .init(self.allocator), .value = undefined };
        errdefer request.arena.deinit();
        request.value = try types.clone(request.arena.allocator(), value);
        self.run_window = window;
        try self.run_requests.concurrent(window.io, RunRequest.run, .{request});
    }

    const RunRequest = struct {
        owner: *TestService,
        arena: std.heap.ArenaAllocator,
        value: Value,
        fn run(self: *RunRequest) void {
            defer {
                self.arena.deinit();
                self.owner.allocator.destroy(self);
            }
            _ = self.owner.runResolvedTests(self.arena.allocator(), self.value) catch |err| {
                if (err != error.Canceled and err != error.CancellationError) std.log.scoped(.testing).warn("Test run failed: {s}", .{@errorName(err)});
            };
        }
    };

    pub fn runResolvedTests(self: *TestService, arena: Allocator, request: Value) !*LiveTestResult {
        const host = self.host orelse return error.ExtensionHostUnavailable;
        const targets = types.field(request, "targets");
        if (targets != .array) return error.InvalidTestRun;
        const result = try self.results.createResolvedRun(request);
        defer self.results.complete(result) catch {};
        var source = try cancellation.CancellationTokenSource.init(self.allocator);
        defer source.deinit();
        try self.ui_running_tests.put(self.allocator, result.id, &source);
        defer _ = self.ui_running_tests.remove(result.id);
        const token = try source.token();
        var requests = std.json.Array.init(arena);
        const excludes = types.field(request, "exclude");
        for (targets.array.items) |target| {
            var entry: std.json.ObjectMap = .empty;
            const controller = types.string(target, "controllerId") orelse return error.InvalidTestRun;
            if (!self.controllers.contains(controller)) continue;
            try entry.put(arena, "runId", .{ .string = result.id });
            try entry.put(arena, "controllerId", .{ .string = controller });
            try entry.put(arena, "profileId", types.field(target, "profileId"));
            try entry.put(arena, "testIds", types.field(target, "testIds"));
            try entry.put(arena, "excludeExtIds", if (excludes == .array) excludes else .{ .array = std.json.Array.init(arena) });
            try requests.append(.{ .object = entry });
        }
        const response = try host.run(host.context, arena, .{ .array = requests }, token);
        if (response == .array) for (response.array.items) |entry| {
            if (types.string(entry, "error")) |message| std.log.scoped(.testing).warn("Test run error: {s}", .{message});
        };
        return result;
    }

    pub fn expand(self: *TestService, id: []const u8, levels: i64) !void {
        const host = self.host orelse return error.ExtensionHostUnavailable;
        try host.notify(host.context, "$expandTest", &.{ .{ .string = id }, .{ .integer = levels } });
    }

    pub fn refresh(self: *TestService, window: *Window, controller: []const u8) !void {
        if (self.host == null) return error.ExtensionHostUnavailable;
        const request = try self.allocator.create(RefreshRequest);
        errdefer self.allocator.destroy(request);
        request.* = .{ .owner = self, .arena = .init(self.allocator), .controller = undefined };
        errdefer request.arena.deinit();
        request.controller = try request.arena.allocator().dupe(u8, controller);
        self.refresh_window = window;
        self.refreshing_count += 1;
        if (self.refreshing) |key| key.set(.{ .boolean = self.refreshing_count > 0 });
        self.on_did_change_refreshing.fire({}) catch {};
        errdefer self.finishRefresh();
        try self.refresh_requests.concurrent(window.io, RefreshRequest.run, .{request});
    }

    pub fn cancelRefreshTests(self: *TestService) void {
        if (self.refresh_window) |window| self.refresh_requests.cancel(window.io);
        self.refresh_window = null;
    }

    fn finishRefresh(self: *TestService) void {
        self.refreshing_count -= 1;
        if (self.refreshing) |key| key.set(.{ .boolean = self.refreshing_count > 0 });
        self.on_did_change_refreshing.fire({}) catch {};
    }

    const RefreshRequest = struct {
        owner: *TestService,
        arena: std.heap.ArenaAllocator,
        controller: []const u8,

        fn run(self: *RefreshRequest) void {
            defer {
                const owner = self.owner;
                self.arena.deinit();
                owner.allocator.destroy(self);
                owner.finishRefresh();
            }
            const host = self.owner.host orelse return;
            host.refresh(host.context, self.arena.allocator(), self.controller) catch |err| {
                if (err != error.Canceled) std.log.scoped(.testing).warn("Test refresh failed: {s}", .{@errorName(err)});
            };
        }
    };

    pub fn cancel(self: *TestService, id: []const u8) !void {
        const host = self.host orelse return error.ExtensionHostUnavailable;
        try host.notify(host.context, "$cancelExtensionTestRun", &.{.{ .string = id }});
        // The run handler receives the original RPC cancellation token, not
        // just the tracker-created TestRun token. Both are canceled upstream.
        if (self.ui_running_tests.get(id)) |source| source.cancel();
    }
};

test "test service publishes the observable controller count and capabilities" {
    var service = TestService.init(std.testing.allocator, std.testing.io);
    defer service.deinit();
    const count = try service.controllerCountObservable();
    try std.testing.expectEqual(@as(usize, 0), count.get());
    const capabilities = try service.controllerCapabilitiesObservable();
    try std.testing.expectEqual(@as(i64, 0), capabilities.get());
    try service.interface().registerTestController("controller", "Controller", 1 << 1 | 1 << 3);
    try std.testing.expectEqual(@as(usize, 1), count.get());
    try std.testing.expectEqual(@as(i64, 1 << 1 | 1 << 3), capabilities.get());
    service.interface().unregisterTestController("controller");
    try std.testing.expectEqual(@as(usize, 0), count.get());
    try std.testing.expectEqual(@as(i64, 0), capabilities.get());
}
