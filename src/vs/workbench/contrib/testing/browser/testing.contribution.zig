// Port of the Testing view registration and actions from
// src/vs/workbench/contrib/testing/browser/testing.contribution.ts and
// testExplorerActions.ts. The views schedule painting on the shared UI window.
const std = @import("std");
const views = @import("../../../common/views.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");
const ViewsService = @import("../../../services/views/browser/viewsService.zig").ViewsService;
const views_api = @import("../../../services/views/common/viewsService.zig");
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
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

pub const TestingContribution = struct {
    allocator: std.mem.Allocator,
    service: *TestService,
    service_api: @import("../common/testService.zig").ITestService,
    views_service: *ViewsService,
    view: *explorer.TestingExplorerView,
    results_view: *TestResultsView,
    results_mounted: bool = false,
    mounted: bool = false,
    controller_listener: ?Subscription = null,
    result_listener: ?Subscription = null,
    profile_listener: ?Subscription = null,
    refresh_listener: ?Subscription = null,
    pub fn create(a: std.mem.Allocator, service: *TestService, views_service: *ViewsService, window: *Window, surface: *@import("ui").Window, registry: *commands.CommandRegistry) !*TestingContribution {
        const self = try a.create(TestingContribution);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .service = service, .service_api = service.interface(), .views_service = views_service, .view = try explorer.TestingExplorerView.create(a, service, window, surface, registry), .results_view = undefined };
        errdefer self.view.deinit();
        self.results_view = try TestResultsView.create(a, &service.results, surface);
        errdefer self.results_view.deinit();
        self.view.show_output = .{ .context = self, .run = showResultsFromExplorer };
        self.controller_listener = try service.on_did_change.listenSignal(self, controllerChanged);
        errdefer self.controller_listener.?.dispose();
        self.result_listener = try service.results.on_did_change.listenSignal(self, resultsChanged);
        errdefer self.result_listener.?.dispose();
        self.profile_listener = try service.profiles.on_did_change.listenSignal(self, refreshChanged);
        errdefer self.profile_listener.?.dispose();
        self.refresh_listener = try service.on_did_change_refreshing.listenSignal(self, refreshChanged);
        return self;
    }

    pub fn deinit(self: *TestingContribution) void {
        if (self.controller_listener) |listener| listener.dispose();
        if (self.result_listener) |listener| listener.dispose();
        if (self.profile_listener) |listener| listener.dispose();
        if (self.refresh_listener) |listener| listener.dispose();
        if (self.mounted) self.views_service.unmountContributedPane(container_id, explorer.TestingExplorerView.ID);
        if (self.results_mounted) self.views_service.unmountContributedPane(TestResultsView.container_id, TestResultsView.ID);
        self.results_view.deinit();
        self.view.deinit();
        self.allocator.destroy(self);
    }

    fn refreshChanged(self: *TestingContribution) !void {
        if (self.views_service.getViewPaneContainer(container_id)) |container| container.updateTitleArea();
        self.view.surface.requestPresentation();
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
        try self.refreshChanged();
    }
    fn showResultsFromExplorer(context: *anyopaque) !void {
        const self: *TestingContribution = @ptrCast(@alignCast(context));
        const view = (try self.views_service.interface().openView(TestResultsView, true)) orelse return;
        try view.showLatestRun();
    }

    fn resultsChanged(self: *TestingContribution) !void {
        try self.refreshChanged();
        const has_any = self.service.results.runs.count() > 0;
        self.views_service.view_descriptor_service.setViewAvailable(TestResultsView.ID, has_any);
        if (has_any and !self.results_mounted) {
            try self.views_service.mountContributedPane(TestResultsView.container_id, self.results_view.pane());
            self.results_mounted = true;
        } else if (!has_any and self.results_mounted) {
            self.views_service.unmountContributedPane(TestResultsView.container_id, TestResultsView.ID);
            self.results_mounted = false;
        }
    }
};

const has_provider: keys.Expr = .{ .Greater = .{ .key = "testing.providerCount", .value = .{ .number = 0 } } };
const has_results: keys.Expr = .{ .Defined = "testing.hasAnyResults" };
const is_refreshing: keys.Expr = .{ .Defined = "testing.isRefreshing" };
const is_running: keys.Expr = .{ .Defined = "testing.isRunning" };
fn action(comptime id: []const u8, comptime title: []const u8, precondition: *const keys.Expr) Action2 {
    return .{
        .command = .{ .id = id, .title = title, .category = "Test", .precondition = precondition },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: Accessor) !void {
                const service = try accessor.get(views_api.views_service_id);
                const view = service.getViewWithId(explorer.TestingExplorerView) orelse return;
                // Minecode also exposes Run Selected in the palette. That invocation
                // uses the selection, while ExecuteSelectedAction in the title runs
                // all visible tests, applying the current filter.
                if (comptime std.mem.eql(u8, id, "testing.runSelected")) {
                    const sidebar = try accessor.get(@import("../../../browser/parts/sidebar/sidebarPart.zig").sidebar_view_menus_id);
                    if (sidebar.action_anchor != null) return view.startVisible(.run, null);
                }
                try view.runAction(id);
            }
        }.run,
    };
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

const commands = @import("../../../../platform/commands/common/commands.zig");
const InstantiationService = @import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService;
const types = @import("../common/testTypes.zig");

pub fn registerCommands(registry: *commands.CommandRegistry, instantiation: *InstantiationService) !void {
    try registry.register(.{
        .id = "vscode.revealTest",
        .context = instantiation,
        .run = noTest,
        .run_with_argument = revealTestArgument,
    });
}

fn noTest(_: *anyopaque) !void {}

fn revealTestArgument(context: *anyopaque, argument: commands.CommandArgument) !void {
    const instantiation: *InstantiationService = @ptrCast(@alignCast(context));
    if (argument.as(explorer.RevealTestRequest)) |request| return instantiation.invokeFunction(revealTest, .{request.*});
    const args = argument.jsonArguments() orelse return;
    if (args.len == 0 or args[0] != .string) return;
    const options: std.json.Value = if (args.len > 1) args[1] else .null;
    try instantiation.invokeFunction(revealTest, .{explorer.RevealTestRequest{
        .id = args[0].string,
        .preserve_focus = types.boolean(options, "preserveFocus") orelse false,
        .open_to_side = types.boolean(options, "openToSide") orelse false,
    }});
}

/// The terminal has no testing decoration tracker or error peek yet. Use
/// the collection's original range start until those services are ported.
fn revealTest(accessor: Accessor, request: explorer.RevealTestRequest) !void {
    const tests = try accessor.get(@import("../common/testService.zig").test_service_id);
    const test_item = tests.collection.getItem(request.id) orelse return;
    const item = test_item.item();
    const uri = types.field(item, "uri");
    if (uri == .null) return;
    const registry = try accessor.get(@import("../../../browser/commands.zig").commands_id);
    const files = @import("../../../../platform/files/common/files.zig");
    const service = try accessor.get(files.file_service_id);
    const opener = try accessor.get(@import("../../../../platform/opener/common/opener.zig").opener_service_id);
    var scratch = std.heap.ArenaAllocator.init(registry.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const encoded = try @import("../../../../base/common/stdUri.zig").encodedResourceFromJson(arena, uri);
    var resource = try std.Uri.parse(encoded);
    const range = types.field(item, "range");
    const line = types.integer(range, "startLineNumber") orelse 0;
    const column = types.integer(range, "startColumn") orelse 0;
    if (service.stat(resource) catch null) |stat| {
        if (!files.FileType.isFile(stat.type)) {
            _ = try registry.platform.executeWithArgument("revealInExplorer", .from(std.Uri, &resource));
            return;
        }
    }
    if (line > 0 and column > 0) resource.fragment = .{ .raw = try std.fmt.allocPrint(arena, "L{d}:{d}", .{ line, column }) };
    try opener.openUrl(try std.fmt.allocPrint(arena, "{f}", .{resource}), .{
        .open_to_side = request.open_to_side,
        .editor_options = .{ .preserve_focus = request.preserve_focus },
    });
}
