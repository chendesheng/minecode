// Port of the Testing view registration and actions from
// src/vs/workbench/contrib/testing/browser/testing.contribution.ts and
// testExplorerActions.ts. The window supplies only native navigation/rendering.
const std = @import("std");
const views = @import("../../../common/views.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");
const ViewsService = @import("../../../services/views/browser/viewsService.zig").ViewsService;
const views_api = @import("../../../services/views/common/viewsService.zig");
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const platformObservable = @import("../../../../platform/observable/common/platformObservableUtils.zig");
const Action2 = @import("../../../../platform/actions/common/actions.zig").Action2;
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const Window = @import("../../../../base/common/windowDispatch.zig").Queue;
const TestService = @import("../common/testServiceImpl.zig").TestService;
const explorer = @import("testingExplorerView.zig");
const TestResultsView = @import("testingOutputPeek.zig").TestResultsView;
pub const container_id = "workbench.view.extension.test";

pub fn registerViewContainer(registry: *views.ViewContainersRegistry) !void {
    _ = try registry.register(.{ .id = container_id, .title = "Testing", .icon = terminal_icon.codicon(codicons.Codicon.beaker, "T"), .order = 6, .hide_if_empty = true }, .sidebar, .{});
    _ = try registry.register(.{ .id = TestResultsView.container_id, .title = "Test Results", .icon = terminal_icon.codicon(codicons.Codicon.checklist, "R"), .order = 3, .hide_if_empty = true, .lazy_mount = true }, .panel, .{ .do_not_register_open_command = true });
}
pub fn registerViews(registry: *views.ViewsRegistry) !void {
    try registry.registerViews(&.{.{ .id = explorer.TestingExplorerView.ID, .name = "Test Explorer", .available = false, .can_toggle_visibility = false }}, container_id);
    try registry.registerViews(&.{.{ .id = TestResultsView.ID, .name = "Test Results", .available = false, .can_toggle_visibility = false, .can_move = false }}, TestResultsView.container_id);
}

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

pub const TestingContribution = struct {
    allocator: std.mem.Allocator,
    service: *TestService,
    views_service: *ViewsService,
    view: *explorer.TestingExplorerView,
    results_view: *TestResultsView,
    results_mounted: bool = false,
    mounted: bool = false,
    controller_listener: ?Subscription = null,
    result_listener: ?Subscription = null,
    refresh_listener: ?Subscription = null,
    provider_count_binding: ?*platformObservable.BoundContextKey(ProviderCountContext) = null,
    can_refresh_binding: ?*platformObservable.BoundContextKey(CapabilityContext) = null,
    can_related_code_binding: ?*platformObservable.BoundContextKey(CapabilityContext) = null,
    can_related_test_binding: ?*platformObservable.BoundContextKey(CapabilityContext) = null,
    has_results: ?keys.IContextKey = null,
    running: ?keys.IContextKey = null,
    refreshing: ?keys.IContextKey = null,

    pub fn create(a: std.mem.Allocator, service: *TestService, views_service: *ViewsService, window: *Window, host: explorer.Host) !*TestingContribution {
        const self = try a.create(TestingContribution);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .service = service, .views_service = views_service, .view = try explorer.TestingExplorerView.create(a, service, window, host), .results_view = undefined };
        errdefer self.view.deinit();
        self.results_view = try TestResultsView.create(a, &service.results, .{ .context = host.context, .changed = host.changed });
        errdefer self.results_view.deinit();
        self.view.show_output = .{ .context = self, .run = showResultsFromExplorer };
        self.controller_listener = try service.on_did_change.listenSignal(self, controllerChanged);
        errdefer self.controller_listener.?.dispose();
        self.result_listener = try service.results.on_did_change.listenSignal(self, resultsChanged);
        errdefer self.result_listener.?.dispose();
        self.refresh_listener = try service.on_did_change_refreshing.listenSignal(self, refreshChanged);
        return self;
    }

    pub fn deinit(self: *TestingContribution) void {
        if (self.controller_listener) |listener| listener.dispose();
        if (self.result_listener) |listener| listener.dispose();
        if (self.refresh_listener) |listener| listener.dispose();
        if (self.provider_count_binding) |binding| binding.destroy();
        if (self.can_refresh_binding) |binding| binding.destroy();
        if (self.can_related_code_binding) |binding| binding.destroy();
        if (self.can_related_test_binding) |binding| binding.destroy();
        if (self.has_results) |key| key.dispose();
        if (self.running) |key| key.dispose();
        if (self.refreshing) |key| key.dispose();
        if (self.mounted) self.views_service.unmountContributedPane(container_id, explorer.TestingExplorerView.ID);
        if (self.results_mounted) self.views_service.unmountContributedPane(TestResultsView.container_id, TestResultsView.ID);
        self.results_view.deinit();
        self.view.deinit();
        self.allocator.destroy(self);
    }

    pub fn bindContextKeys(self: *TestingContribution, service: keys.IContextKeyService) !void {
        if (self.provider_count_binding) |binding| binding.destroy();
        if (self.can_refresh_binding) |binding| binding.destroy();
        if (self.can_related_code_binding) |binding| binding.destroy();
        if (self.can_related_test_binding) |binding| binding.destroy();
        self.provider_count_binding = try platformObservable.bindContextKey(
            self.allocator,
            service,
            "testing.providerCount",
            .{ .number = 0 },
            ProviderCountContext{ .service = self.service },
            ProviderCountContext.compute,
        );
        const bindCapability = struct {
            fn bind(allocator: std.mem.Allocator, context_service: keys.IContextKeyService, key: []const u8, test_service: *TestService, mask: i64) !*platformObservable.BoundContextKey(CapabilityContext) {
                return platformObservable.bindContextKey(allocator, context_service, key, .{ .boolean = false }, CapabilityContext{ .service = test_service, .mask = mask }, CapabilityContext.compute);
            }
        }.bind;
        self.can_refresh_binding = try bindCapability(self.allocator, service, "testing.canRefresh", self.service, 1 << 1);
        self.can_related_code_binding = try bindCapability(self.allocator, service, "testing.canGoToRelatedCode", self.service, 1 << 2);
        self.can_related_test_binding = try bindCapability(self.allocator, service, "testing.canGoToRelatedTest", self.service, 1 << 3);
        const results = try service.createKey("testing.hasAnyResults", .{ .boolean = false });
        errdefer results.dispose();
        const running = try service.createKey("testing.isRunning", .{ .boolean = false });
        errdefer running.dispose();
        const refreshing = try service.createKey("testing.isRefreshing", .{ .boolean = false });
        self.refreshing = refreshing;
        self.has_results = results;
        self.running = running;
        try self.resultsChanged();
        try self.refreshChanged();
    }

    fn refreshChanged(self: *TestingContribution) !void {
        if (self.refreshing) |key| key.set(.{ .boolean = self.service.refreshing_count > 0 });
        if (self.views_service.getViewPaneContainer(container_id)) |container| container.updateTitleArea();
        self.view.host.changed(self.view.host.context);
    }

    fn controllerChanged(self: *TestingContribution) !void {
        const count = self.service.controllers.count();
        const visible = count > 0;
        self.views_service.view_descriptor_service.setViewAvailable(explorer.TestingExplorerView.ID, visible);
        if (visible and !self.mounted) {
            try self.views_service.mountContributedPane(container_id, self.view.pane());
            self.mounted = true;
        } else if (!visible and self.mounted) {
            self.views_service.unmountContributedPane(container_id, explorer.TestingExplorerView.ID);
            self.mounted = false;
        }
        self.view.host.changed(self.view.host.context);
    }
    fn showResultsFromExplorer(context: *anyopaque) !void {
        const self: *TestingContribution = @ptrCast(@alignCast(context));
        const view = (try self.views_service.interface().openView(TestResultsView, true)) orelse return;
        try view.showLatestRun();
    }

    fn resultsChanged(self: *TestingContribution) !void {
        const has_any = self.service.results.runs.count() > 0;
        if (self.has_results) |key| key.set(.{ .boolean = has_any });
        self.views_service.view_descriptor_service.setViewAvailable(TestResultsView.ID, has_any);
        if (has_any and !self.results_mounted) {
            try self.views_service.mountContributedPane(TestResultsView.container_id, self.results_view.pane());
            self.results_mounted = true;
        } else if (!has_any and self.results_mounted) {
            self.views_service.unmountContributedPane(TestResultsView.container_id, TestResultsView.ID);
            self.results_mounted = false;
        }
        if (self.running) |key| {
            var running = false;
            for (self.service.results.runs.values()) |run| if (run.completed_at == null) {
                running = true;
                break;
            };
            key.set(.{ .boolean = running });
        }
    }
};

const has_provider: keys.Expr = .{ .Greater = .{ .key = "testing.providerCount", .value = .{ .number = 0 } } };
const has_results: keys.Expr = .{ .Defined = "testing.hasAnyResults" };
const is_refreshing: keys.Expr = .{ .Defined = "testing.isRefreshing" };
const is_running: keys.Expr = .{ .Defined = "testing.isRunning" };
fn action(comptime id: []const u8, comptime title: []const u8, precondition: *const keys.Expr) Action2 {
    return .{ .command = .{ .id = id, .title = title, .category = "Test", .precondition = precondition }, .f1 = true, .context = @constCast(&{}), .run_fn = struct {
        fn run(_: *anyopaque, accessor: Accessor) !void {
            const service = try accessor.get(views_api.views_service_id);
            const view = service.getViewWithId(explorer.TestingExplorerView) orelse return;
            try view.runAction(id);
        }
    }.run };
}
fn runUsingProfile(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(views_api.views_service_id);
    const view = service.getViewWithId(explorer.TestingExplorerView) orelse return;
    try view.runAction("testing.runUsing");
}
fn show(_: *anyopaque, accessor: Accessor) !void {
    _ = try (try accessor.get(views_api.views_service_id)).openView(explorer.TestingExplorerView, true);
}
fn showMostRecentOutput(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(views_api.views_service_id);
    const view = (try service.openView(TestResultsView, true)) orelse return;
    try view.showLatestRun();
}

pub const view_actions = [_]Action2{
    .{ .command = .{ .id = container_id, .title = "Show Testing", .category = "View", .precondition = &has_provider }, .f1 = true, .context = @constCast(&{}), .run_fn = show },
    action("testing.runAll", "Run All Tests", &has_provider),
    action("testing.runSelected", "Run Selected Tests", &has_provider),
    .{ .command = .{ .id = "testing.runUsing", .title = "Execute Using Profile...", .category = "Test", .precondition = &has_provider }, .f1 = false, .context = @constCast(&{}), .run_fn = runUsingProfile },
    action("testing.reRunFailedFromLastRun", "Rerun Failed Tests from Last Run", &has_results),
    action("testing.reRunFailTests", "Rerun Failed Tests", &has_results),
    action("testing.refreshTests", "Refresh Tests", &has_provider),
    action("testing.cancelTestRefresh", "Cancel Test Refresh", &is_refreshing),
    action("testing.cancelRun", "Cancel Test Run", &is_running),
    .{ .command = .{ .id = "testing.showMostRecentOutput", .title = "Show Output", .category = "Test", .precondition = &has_results }, .f1 = true, .context = @constCast(&{}), .run_fn = showMostRecentOutput },
    action("testing.collapseAll", "Collapse All Tests", &has_provider),
};
