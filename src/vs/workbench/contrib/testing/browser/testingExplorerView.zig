// Port of the Test Explorer tree and run/refresh interactions from
// src/vs/workbench/contrib/testing/browser/testingExplorerView.ts.
// The shared ObjectTree supplies selection, collapse, scrolling and pointer
// behavior. Rows are mounted as reusable DOM templates through the shared
// tree row host (`renderDomBody`); the legacy cell renderer is unused.
const std = @import("std");
const ui = @import("ui");
const codicons = @import("../../../../base/common/codicons.zig");
const icon_presentation = @import("../../../../platform/theme/common/iconPresentation.zig");
const types = @import("../common/testTypes.zig");
const test_id = @import("../common/testId.zig");
const TestService = @import("../common/testServiceImpl.zig").TestService;
const projection = @import("explorerProjections/treeProjection.zig");
const Pane = @import("../../../browser/parts/views/viewPaneContainer.zig").Pane;
const list = @import("../../../../base/browser/ui/list/list.zig");
const ViewBody = @import("../../../../base/browser/ui/viewBody.zig").ViewBody;
const views = @import("../../../common/views.zig");
const Subscription = @import("../../../../base/common/event.zig").SignalSubscription;
const Window = @import("../../../../base/common/windowDispatch.zig").Queue;
const Allocator = std.mem.Allocator;
const Value = types.Value;
const quick_input = @import("../../../../platform/quickinput/common/quickInput.zig");
const TestProfileService = @import("../common/testProfileService.zig").TestProfileService;
const Profile = TestProfileService.Profile;
const list_service = @import("../../../../platform/list/browser/listService.zig");
const abstract_tree_mod = @import("../../../../base/browser/ui/tree/abstractTree.zig");

const row_background = ui.Color{ .r = 30, .g = 30, .b = 33 };
const focused_selection_background = ui.Color{ .r = 4, .g = 57, .b = 94 };
const unfocused_selection_background = ui.Color{ .r = 55, .g = 55, .b = 61 };
const hover_background = ui.Color{ .r = 42, .g = 45, .b = 46 };
const text_foreground = ui.Color{ .r = 204, .g = 204, .b = 204 };
const passed_foreground = ui.Color{ .r = 89, .g = 196, .b = 102 };
const failed_foreground = ui.Color{ .r = 242, .g = 109, .b = 109 };
const pending_foreground = ui.Color{ .r = 170, .g = 170, .b = 170 };

const CommandRegistry = @import("../../../../platform/commands/common/commands.zig").CommandRegistry;
pub const RevealTestRequest = struct {
    id: []const u8,
    preserve_focus: bool = false,
    open_to_side: bool = false,
};

pub const TestingExplorerView = struct {
    pub const ID = "workbench.view.testing";
    allocator: Allocator,
    service: *TestService,
    window: *Window,
    surface: *ui.Window,
    commands: *CommandRegistry,
    tree: *projection.Tree,
    list_focus: list_service.ListFocus,
    projection: projection.TreeProjection,
    collection_listener: ?Subscription = null,
    result_listener: ?Subscription = null,
    profile_listener: ?Subscription = null,
    quick_input_service: ?quick_input.IQuickInputService = null,
    profile_picker: ?*ProfilePicker = null,
    show_output: ?struct { context: *anyopaque, run: *const fn (*anyopaque) anyerror!void } = null,
    /// Retained body surface for the virtualized tree body.
    body: ViewBody = .{},
    icons: ?icon_presentation.IIconPresenter = null,

    pub fn setIconPresenter(self: *TestingExplorerView, icons: ?icon_presentation.IIconPresenter) void {
        self.icons = icons;
    }

    fn iconText(self: *const TestingExplorerView, value: icon_presentation.Icon) []const u8 {
        return if (self.icons) |icons| icons.resolveIcon(value) else value.fallback;
    }

    pub fn create(a: Allocator, service: *TestService, window: *Window, surface: *ui.Window, commands: *CommandRegistry) !*TestingExplorerView {
        const self = try a.create(TestingExplorerView);
        errdefer a.destroy(self);
        self.* = .{ .allocator = a, .service = service, .window = window, .surface = surface, .commands = commands, .tree = undefined, .list_focus = .init(a), .projection = .{ .allocator = a } };
        errdefer self.list_focus.deinit();
        self.tree = try projection.Tree.init(a, ID, false, .{});
        errdefer {
            self.tree.deinit();
            self.projection.deinit();
        }
        self.tree.view.setActivateHandler(self, activate);
        self.tree.setDomRenderer(testingExplorerDomRenderer(self));
        self.tree.view.widget.selection_context = self;
        self.tree.view.widget.on_selection = onListSelection;
        self.tree.view.widget.view.setScrollObserver(.{ .context = self, .callback = onListScroll });
        self.collection_listener = try service.collection.on_did_change.listenSignal(self, collectionChanged);
        errdefer self.collection_listener.?.dispose();
        self.result_listener = try service.results.on_did_change.listenSignal(self, resultsChanged);
        errdefer self.result_listener.?.dispose();
        self.profile_listener = try service.profiles.on_did_change.listenSignal(self, resultsChanged);
        errdefer self.profile_listener.?.dispose();
        try self.projection.apply(self.tree, &service.collection);
        return self;
    }

    pub fn deinit(self: *TestingExplorerView) void {
        if (self.profile_picker) |picker| picker.owner = null;
        if (self.profile_listener) |listener| listener.dispose();
        if (self.collection_listener) |listener| listener.dispose();
        if (self.result_listener) |listener| listener.dispose();
        self.list_focus.deinit();
        self.body.deinit();
        self.tree.deinit();
        self.projection.deinit();
        self.allocator.destroy(self);
    }

    fn collectionChanged(self: *TestingExplorerView) !void {
        try self.projection.apply(self.tree, &self.service.collection);
        self.surface.requestPresentation();
    }

    fn resultsChanged(self: *TestingExplorerView) !void {
        self.surface.requestPresentation();
    }

    pub fn pane(self: *TestingExplorerView) Pane {
        return .{
            .id = ID,
            .title = "Test Explorer",
            .context = self,
            .mount = mountBody,
            .render_body = renderBody,
            .handle_key = handleKey,
            .handle_mouse = handleMouse,
            .set_focused = setFocused,
            .set_body_visible = setBodyVisible,
            .title_actions = titleActions,
            .run_title_action = runTitleAction,
        };
    }

    fn setFocused(context: *anyopaque, focused: bool) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.setFocus(focused);
        self.list_focus.setFocused(focused);
    }

    pub fn registerList(self: *TestingExplorerView, service: *list_service.ListService) !void {
        try service.register(.{
            .context = self,
            .focus = &self.list_focus,
            .run = runListCommand,
            .update_tree_options = applyTreeOptions,
            .list_widget = &self.tree.view.widget,
            .selection_count = listSelectionCount,
            .multiple_selection_support = true,
            .supports_find = false,
            .scroll_boundary = listScrollBoundary,
            .tree_element_state = treeElementState,
            .clear_selection = clearListSelection,
            .has_focus = hasListFocus,
            .sticky_scroll_focused = stickyScrollFocused,
            .on_did_change_sticky_scroll_focused = &self.tree.view.on_did_change_sticky_scroll_focused,
            .focus_index = listFocusIndex,
            .selection_indices = listSelectionIndices,
            .set_selection_indices = setListSelectionIndices,
            .focus_parent = focusParentList,
            .collapse_all = collapseAllList,
            .collapse_all_to_focus = collapseAllToFocusList,
            .select_all = selectAllList,
            .sticky_scroll_collapse = stickyScrollCollapseList,
            .sticky_scroll_select = stickyScrollSelectList,
            .sticky_scroll_toggle_expand = stickyScrollToggleExpandList,
        });
    }

    fn applyTreeOptions(context: *anyopaque, update: abstract_tree_mod.OptionsUpdate) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.updateOptions(update);
    }

    fn listSelectionCount(context: *anyopaque) usize {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.widget.getSelection().len;
    }

    fn listFocusIndex(context: *anyopaque) ?usize {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.focusIndex();
    }

    fn listSelectionIndices(context: *anyopaque) []const usize {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.widget.getSelection();
    }

    fn setListSelectionIndices(context: *anyopaque, indices: []const usize) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.setSelectionIndices(indices);
    }

    fn focusParentList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.focusParent();
    }

    fn collapseAllList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.collapseAll();
    }

    fn collapseAllToFocusList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.collapseAllToFocus();
    }

    fn selectAllList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.selectAll();
    }

    fn stickyScrollCollapseList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.stickyScrollCollapseFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn stickyScrollSelectList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.stickyScrollSelectFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn stickyScrollToggleExpandList(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.stickyScrollToggleExpandFocused();
        self.list_focus.notifySelectionChanged();
    }

    fn onListSelection(context: ?*anyopaque, _: ?usize) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context.?));
        self.list_focus.notifySelectionChanged();
    }

    fn listScrollBoundary(context: *anyopaque) list_service.ListScrollBoundary {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const view = &self.tree.view.widget.view;
        return list_service.scrollBoundaryFor(view.scroll_top, view.scrollHeight(), view.viewport_height);
    }

    fn onListScroll(context: *anyopaque) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.list_focus.notifyScrollChanged();
    }

    fn treeElementState(context: *anyopaque) ?list_service.TreeElementState {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return list_service.treeElementStateFromNode(self.tree.view.focusedNode());
    }

    fn hasListFocus(context: *anyopaque) bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.focusedNode() != null;
    }

    fn stickyScrollFocused(context: *anyopaque) bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        return self.tree.view.stickyScrollFocused();
    }

    fn clearListSelection(context: *anyopaque, use_selection_navigation: bool) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.tree.view.clearSelection(use_selection_navigation);
        self.list_focus.notifySelectionChanged();
    }

    fn runListCommand(context: *anyopaque, operation: list_service.Navigation) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        defer self.list_focus.notifySelectionChanged();
        _ = self.tree.handleKey(&.{ .key = operation.key() });
    }

    fn setBodyVisible(context: *anyopaque, visible: bool) void {
        if (!visible) return;
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        for (self.service.collection.items.keys()) |id| {
            if (test_id.parent(id) != null) continue;
            const item = self.service.collection.getItem(id) orelse continue;
            if (item.expand == .expandable) self.service.expand(id, 0) catch {};
        }
    }

    fn mountBody(context: *anyopaque, parent: *ui.Node) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        try self.body.mount(parent);
    }

    fn renderBody(context: *anyopaque, rect: ui.Rect, _: bool) !void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        try self.renderDomBody(rect);
    }

    fn maybeExpand(self: *TestingExplorerView, previous: ?*projection.Element, was_collapsed: bool) void {
        const element = previous orelse return;
        if (!was_collapsed or self.tree.isCollapsed(element)) return;
        const item = self.service.collection.getItem(element.id) orelse return;
        if (item.expand == .expandable) self.service.expand(element.id, 0) catch {};
    }

    fn handleKey(context: *anyopaque, event: *ui.KeyEvent) !bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        if (event.key == .char and event.key.char == ' ') {
            if (self.tree.view.selectedElement()) |element| try self.startRun(.selected, element.id);
            return true;
        }
        const previous = self.tree.view.selectedElement();
        const was_collapsed = if (previous) |element| self.tree.isCollapsed(element) else false;
        const consumed = self.tree.handleKey(event);
        self.maybeExpand(previous, was_collapsed);
        return consumed;
    }

    fn handleMouse(context: *anyopaque, event: *const ui.MouseEvent, _: ui.Rect) !bool {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const previous = self.tree.view.selectedElement();
        const was_collapsed = if (previous) |element| self.tree.isCollapsed(element) else false;
        const consumed = self.tree.handleMouse(event);
        self.maybeExpand(previous, was_collapsed);
        return consumed;
    }

    fn activate(context: ?*anyopaque, element: *projection.Element) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context orelse return));
        const item = self.service.collection.getItem(element.id) orelse return;
        const node = self.tree.model.getNode(element) catch return;
        if (node.children.items.len == 0 and types.field(item.item(), "uri") != .null) {
            const request = RevealTestRequest{ .id = element.id, .preserve_focus = true };
            _ = self.commands.executeWithArgument("vscode.revealTest", .from(RevealTestRequest, &request)) catch return;
        } else if (self.tree.isCollapsed(element)) {
            _ = self.tree.setCollapsed(element, false, false) catch false;
            self.maybeExpand(element, true);
        }
    }

    // The container consumes these slices after the callback returns. Keep
    // icon-bearing actions in static storage, not a temporary runtime array.
    const refreshing_actions = [_]views.TitleAction{
        .{ .id = "testing.runAll", .label = "Run All Tests", .icon = icon_presentation.codicon(codicons.Codicon.runAll, "▶") },
        .{ .id = "testing.cancelTestRefresh", .label = "Cancel Test Refresh", .icon = icon_presentation.codicon(codicons.Codicon.debugStop, "■") },
        .{ .id = "testing.cancelRun", .label = "Cancel Test Run", .icon = icon_presentation.codicon(codicons.Codicon.debugStop, "■") },
        .{ .id = "testing.showMostRecentOutput", .label = "Show Output", .icon = icon_presentation.codicon(codicons.Codicon.output, "O") },
        .{ .id = "testing.collapseAll", .label = "Collapse All", .icon = icon_presentation.codicon(codicons.Codicon.collapseAll, "⊟") },
    };
    const profile_actions = [_]views.TitleAction{
        .{ .id = "testing.runAll", .label = "Run All Tests", .icon = icon_presentation.codicon(codicons.Codicon.runAll, "▶") },
        .{ .id = "testing.runUsing", .label = "Execute Using Profile...", .icon = icon_presentation.codicon(codicons.Codicon.settingsGear, "P") },
        .{ .id = "testing.refreshTests", .label = "Refresh Tests", .icon = icon_presentation.codicon(codicons.Codicon.refresh, "↻") },
        .{ .id = "testing.cancelRun", .label = "Cancel Test Run", .icon = icon_presentation.codicon(codicons.Codicon.debugStop, "■") },
        .{ .id = "testing.showMostRecentOutput", .label = "Show Output", .icon = icon_presentation.codicon(codicons.Codicon.output, "O") },
        .{ .id = "testing.collapseAll", .label = "Collapse All", .icon = icon_presentation.codicon(codicons.Codicon.collapseAll, "⊟") },
    };
    const default_actions = [_]views.TitleAction{
        .{ .id = "testing.runAll", .label = "Run All Tests", .icon = icon_presentation.codicon(codicons.Codicon.runAll, "▶") },
        .{ .id = "testing.refreshTests", .label = "Refresh Tests", .icon = icon_presentation.codicon(codicons.Codicon.refresh, "↻") },
        .{ .id = "testing.cancelRun", .label = "Cancel Test Run", .icon = icon_presentation.codicon(codicons.Codicon.debugStop, "■") },
        .{ .id = "testing.showMostRecentOutput", .label = "Show Output", .icon = icon_presentation.codicon(codicons.Codicon.output, "O") },
        .{ .id = "testing.collapseAll", .label = "Collapse All", .icon = icon_presentation.codicon(codicons.Codicon.collapseAll, "⊟") },
    };

    fn titleActions(context: *anyopaque) []const views.TitleAction {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        if (self.service.refreshing_count > 0) return &refreshing_actions;
        for (self.service.profiles.profiles.items) |profile| {
            if (profile.group == .run and !profile.is_default) return &profile_actions;
        }
        return &default_actions;
    }

    fn runTitleAction(context: *anyopaque, id: []const u8) void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        self.runAction(id) catch |err| std.log.scoped(.testing).warn("Testing action failed: {s}", .{@errorName(err)});
    }

    pub fn runAction(self: *TestingExplorerView, id: []const u8) !void {
        if (std.mem.eql(u8, id, "testing.showMostRecentOutput")) {
            if (self.show_output) |callback| try callback.run(callback.context);
            return;
        }
        if (std.mem.eql(u8, id, "testing.runUsing")) return self.chooseProfile();
        if (std.mem.eql(u8, id, "testing.runAll")) return self.startRun(.all, null);
        if (std.mem.eql(u8, id, "testing.runSelected") or std.mem.eql(u8, id, "testing.run")) {
            if (self.tree.view.selectedElement()) |element| try self.startRun(.selected, element.id);
            return;
        }
        if (std.mem.eql(u8, id, "testing.reRunFailedFromLastRun") or std.mem.eql(u8, id, "testing.reRunFailTests")) return self.startRun(.failed, null);
        if (std.mem.eql(u8, id, "testing.refreshTests")) {
            for (self.service.controllers.values()) |controller| {
                if (controller.capabilities & 2 != 0) try self.service.refresh(self.window, controller.id);
            }
        } else if (std.mem.eql(u8, id, "testing.cancelTestRefresh")) {
            self.service.cancelRefreshTests();
        } else if (std.mem.eql(u8, id, "testing.cancelRun")) {
            for (self.service.results.runs.values()) |run| if (run.completed_at == null) try self.service.cancel(run.id);
        } else if (std.mem.eql(u8, id, "testing.collapseAll")) {
            for (self.service.collection.items.keys()) |test_key| {
                if (test_id.parent(test_key) != null) continue;
                if (self.projection.nodes.get(test_key)) |element| _ = try self.tree.setCollapsed(element, true, true);
            }
        }
        self.surface.requestPresentation();
    }

    const ProfilePicker = struct {
        owner: ?*TestingExplorerView,
        allocator: Allocator,
        arena: std.heap.ArenaAllocator,
        test_id_value: []const u8,

        fn dispose(self: *ProfilePicker) void {
            self.arena.deinit();
            self.allocator.destroy(self);
        }

        fn selected(context: *anyopaque, item: ?*const quick_input.Item) !void {
            const self: *ProfilePicker = @ptrCast(@alignCast(context));
            defer self.dispose();
            const owner = self.owner orelse return;
            owner.profile_picker = null;
            const choice = item orelse return;
            const profile_id = try std.fmt.parseInt(i64, choice.id, 10);
            const profile = owner.service.profiles.get(test_id.root(self.test_id_value), profile_id) orelse return;
            if (!owner.canUseProfile(profile, self.test_id_value)) return;
            var arena = std.heap.ArenaAllocator.init(owner.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var ids = std.json.Array.init(a);
            try ids.append(.{ .string = self.test_id_value });
            var targets = std.json.Array.init(a);
            try appendTarget(a, &targets, profile, ids);
            try owner.scheduleTargets(a, profile.group, targets);
        }
    };

    fn canUseProfile(self: *TestingExplorerView, profile: *const Profile, id: []const u8) bool {
        if (profile.group != .run) return false;
        const item = self.service.collection.getItem(id) orelse return false;
        return TestProfileService.canUseProfileWithTest(profile, id, item.item());
    }

    // Port of RunUsingProfileAction / vscode.pickTestProfile. Non-debug
    // run profiles are exposed through the native Testing title action.
    fn chooseProfile(self: *TestingExplorerView) !void {
        const input = self.quick_input_service orelse return;
        if (self.profile_picker != null) return;
        const element = self.tree.view.selectedElement() orelse return;
        const session = try self.allocator.create(ProfilePicker);
        session.* = .{ .owner = self, .allocator = self.allocator, .arena = .init(self.allocator), .test_id_value = undefined };
        var adopted = false;
        defer if (!adopted) session.dispose();
        const a = session.arena.allocator();
        session.test_id_value = try a.dupe(u8, element.id);
        var items: std.ArrayList(quick_input.QuickPickItem) = .empty;
        for (self.service.profiles.profiles.items) |*profile| {
            if (!self.canUseProfile(profile, element.id)) continue;
            try items.append(a, .{ .item = .{ .id = try std.fmt.allocPrint(a, "{d}", .{profile.id}), .label = try a.dupe(u8, profile.label) } });
        }
        if (items.items.len == 0) return;
        self.profile_picker = session;
        errdefer self.profile_picker = null;
        try input.pick(items.items, .{ .placeholder = "Select a test profile" }, ProfilePicker.selected, session);
        adopted = true;
    }

    fn appendTarget(a: Allocator, targets: *std.json.Array, profile: *const Profile, ids: std.json.Array) !void {
        var target: std.json.ObjectMap = .empty;
        try target.put(a, "controllerId", .{ .string = try a.dupe(u8, profile.controller_id) });
        try target.put(a, "profileId", .{ .integer = profile.id });
        try target.put(a, "testIds", .{ .array = ids });
        try targets.append(.{ .object = target });
    }

    fn scheduleTargets(self: *TestingExplorerView, a: Allocator, group: types.TestRunProfileBitset, targets: std.json.Array) !void {
        if (targets.items.len == 0) return;
        var value: std.json.ObjectMap = .empty;
        try value.put(a, "group", .{ .integer = @backingInt(group) });
        try value.put(a, "targets", .{ .array = targets });
        try value.put(a, "exclude", .{ .array = std.json.Array.init(a) });
        try self.service.scheduleRun(self.window, .{ .object = value });
    }

    const RunKind = enum { all, selected, failed };
    fn startRun(self: *TestingExplorerView, kind: RunKind, selected: ?[]const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var targets = std.json.Array.init(a);
        for (self.service.controllers.keys()) |controller| {
            const profile = self.service.profiles.defaultFor(controller, .run) orelse continue;
            var ids = std.json.Array.init(a);
            switch (kind) {
                .all => try ids.append(.{ .string = try a.dupe(u8, controller) }),
                .selected => {
                    const selected_id = selected orelse continue;
                    if (!std.mem.eql(u8, controller, test_id.root(selected_id))) continue;
                    try ids.append(.{ .string = try a.dupe(u8, selected_id) });
                },
                .failed => {
                    const runs = self.service.results.runs.values();
                    if (runs.len == 0) continue;
                    const last = runs[runs.len - 1];
                    for (last.items.values()) |item| {
                        if (item.own != .failed and item.own != .errored) continue;
                        if (!std.mem.eql(u8, test_id.root(item.id), controller)) continue;
                        if (!self.service.collection.items.contains(item.id)) continue;
                        try ids.append(.{ .string = try a.dupe(u8, item.id) });
                    }
                },
            }
            if (ids.items.len == 0) continue;
            try appendTarget(a, &targets, profile, ids);
        }
        try self.scheduleTargets(a, .run, targets);
    }

    /// Builds the shared tree's visible rows through its DOM row host. The
    /// tree owns virtualization, row template reuse, sticky rows, selection,
    /// focus, hover and hit testing; this view only supplies the row template.
    fn renderDomBody(self: *TestingExplorerView, rect: ui.Rect) !void {
        const width = rect.w.snap();
        const height = rect.h.snap();
        if (width == 0 or height == 0) return;
        const root = try self.body.layout(rect.x.snap(), rect.y.snap(), width, height, row_background);
        try self.tree.renderDom(root.ownerDocument(), root, rect, row_background);
    }

    const TestingExplorerDomTemplate = struct {
        surface: *ui.Node,
        indent: *ui.Node,
        twistie: *ui.Node,
        glyph: *ui.Node,
        label: *ui.Node,
    };

    fn testingExplorerDomRenderer(self: *TestingExplorerView) list.DomRenderer {
        return .{
            .context = self,
            .template_id = 0,
            .render_template = renderExplorerTemplate,
            .render_element = renderExplorerElement,
            .dispose_template = disposeExplorerTemplate,
        };
    }

    fn disposeExplorerTemplate(_: *anyopaque, template_ptr: *anyopaque) void {
        const template: *TestingExplorerDomTemplate = @ptrCast(@alignCast(template_ptr));
        template.surface.ownerDocument().allocator.destroy(template);
    }

    fn renderExplorerTemplate(_: *anyopaque, container: *ui.Node) anyerror!*anyopaque {
        const doc = container.ownerDocument();
        const template = try doc.allocator.create(TestingExplorerDomTemplate);
        errdefer doc.allocator.destroy(template);
        const surface = try doc.createElement(.div);
        try surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
        });
        _ = try container.appendChild(surface);

        const indent = try createDomRun(doc, surface);
        const twistie = try createDomRun(doc, surface);
        const glyph = try createDomRun(doc, surface);
        const label = try createDomRun(doc, surface);
        template.* = .{
            .surface = surface,
            .indent = indent,
            .twistie = twistie,
            .glyph = glyph,
            .label = label,
        };
        return @ptrCast(template);
    }

    /// Updates one tree row: indent guides, twistie, result glyph and label.
    /// Positions reproduce the previous cell renderer (one leading cell, then
    /// two cells per depth level, twistie, glyph and label).
    fn renderExplorerElement(
        context: *anyopaque,
        element: list.Element,
        _: usize,
        template_ptr: *anyopaque,
        details: list.DomRowDetails,
    ) anyerror!void {
        const self: *TestingExplorerView = @ptrCast(@alignCast(context));
        const template: *TestingExplorerDomTemplate = @ptrCast(@alignCast(template_ptr));
        const node: *const projection.Tree.Model.Node = @ptrCast(@alignCast(element));
        const element_data = node.element orelse return;
        const item = self.service.collection.getItem(element_data.id) orelse return;

        const sticky_highlight = details.sticky and (details.sticky_hovered or details.sticky_focused);
        var background = row_background;
        var bold = false;
        if (details.sticky) {
            if (sticky_highlight) {
                background = hover_background;
                bold = details.sticky_focused;
            }
        } else if (details.selected) {
            background = if (details.focused) focused_selection_background else unfocused_selection_background;
        } else if (details.hovered) {
            background = hover_background;
        }
        try template.surface.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 0 },
            .top = .{ .cells = 0 },
            .width = .{ .percent = 100 },
            .height = .{ .percent = 100 },
            .overflow = .hidden,
            .background = background,
            .color = text_foreground,
            .bold = bold,
            .underline = details.sticky and details.sticky_last,
        });

        const tree_indent = self.tree.view.options.indent;
        const indent_width = (node.depth -| 1) * tree_indent;
        var indent_text: std.ArrayList(u8) = .empty;
        defer indent_text.deinit(self.allocator);
        for (0..indent_width) |cell| {
            if (details.render_indent_guides and cell % tree_indent == 0) {
                try indent_text.appendSlice(self.allocator, "│");
            } else {
                try indent_text.append(self.allocator, ' ');
            }
        }
        try template.indent.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = 1 },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        try setDomRunText(template.indent, indent_text.items);

        try template.twistie.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(1 + indent_width) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
        });
        const twistie_text = if (node.collapsible)
            self.iconText(icon_presentation.disclosureIcon(!node.collapsed))
        else
            " ";
        try setDomRunText(template.twistie, twistie_text);

        const state = self.service.results.stateById(element_data.id);
        const glyph: []const u8 = switch (state) {
            .passed => self.iconText(icon_presentation.codicon(codicons.Codicon.pass, "✓")),
            .failed => self.iconText(icon_presentation.codicon(codicons.Codicon.@"error", "×")),
            .errored => self.iconText(icon_presentation.codicon(codicons.Codicon.warning, "×")),
            .running => self.iconText(icon_presentation.codicon(codicons.Codicon.play, "▶")),
            .queued => self.iconText(icon_presentation.codicon(codicons.Codicon.clock, "◷")),
            .skipped => self.iconText(icon_presentation.codicon(codicons.Codicon.debugStepOver, "−")),
            .unset => self.iconText(icon_presentation.codicon(codicons.Codicon.circle, "○")),
        };
        const glyph_color: ui.Color = switch (state) {
            .passed => passed_foreground,
            .failed, .errored => failed_foreground,
            else => pending_foreground,
        };
        try template.glyph.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(1 + indent_width + 2) },
            .top = .{ .cells = 0 },
            .width = .{ .cells = 1 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .color = glyph_color,
        });
        try setDomRunText(template.glyph, glyph);

        try template.label.setStyle(.{
            .position = .absolute,
            .left = .{ .cells = @floatFromInt(1 + indent_width + 4) },
            .top = .{ .cells = 0 },
            .height = .{ .cells = 1 },
            .white_space = .pre,
            .overflow = .hidden,
            .pointer = .pointer,
        });
        try self.setRowText(template.label, item.label);
    }

    /// Test labels are single-line text; the previous cell renderer mapped
    /// line breaks and tabs to a space before writing cells.
    fn setRowText(self: *TestingExplorerView, node: *ui.Node, text: []const u8) !void {
        var value: std.ArrayList(u8) = .empty;
        defer value.deinit(self.allocator);
        var index: usize = 0;
        while (index < text.len) {
            const decoded = ui.dom.decodeAt(text, index);
            if (decoded.len == 0) break;
            index += decoded.len;
            const cp: u21 = switch (decoded.cp) {
                '\n', '\r', '\t' => ' ',
                else => decoded.cp,
            };
            var buffer: [4]u8 = undefined;
            const length = std.unicode.utf8Encode(cp, &buffer) catch continue;
            try value.appendSlice(self.allocator, buffer[0..length]);
        }
        if (node.firstChild()) |text_node| {
            try text_node.setTextContent(value.items);
        } else {
            try node.setTextContent(value.items);
        }
    }
};

fn createDomRun(doc: *ui.Document, parent: *ui.Node) !*ui.Node {
    const span = try doc.createElement(.span);
    _ = try span.appendChild(try doc.createText(""));
    _ = try parent.appendChild(span);
    return span;
}

fn setDomRunText(span: *ui.Node, text: []const u8) !void {
    if (span.firstChild()) |text_node| {
        try text_node.setTextContent(text);
    } else {
        try span.setTextContent(text);
    }
}

test "View: test explorer sidebar toolbar retains valid actions in every state" {
    const allocator = std.testing.allocator;
    var service = TestService.init(allocator, std.testing.io);
    defer service.deinit();
    var window: Window = .{ .io = std.testing.io };
    var ui_window = try ui.Window.init(allocator, .{ .cols = 40, .rows = 3 });
    defer ui_window.deinit();
    var registry = CommandRegistry.init(allocator);
    defer registry.deinit();
    const view = try TestingExplorerView.create(allocator, &service, &window, &ui_window, &registry);
    defer view.deinit();

    const sidebar = @import("../../../browser/parts/sidebar/sidebarPart.zig");
    const doc = ui_window.document();
    doc.setRoot(try doc.createElement(.div));
    var part = sidebar.SidebarPart.init(allocator, std.testing.io);
    defer part.deinit();
    try part.base.create(doc.root.?);
    try part.pane.addPaneComposite(.{ .id = "testing", .name = "Testing", .order = 0 });
    part.visible = true;
    _ = try part.pane.openPaneComposite("testing", true);

    const pane = view.pane();
    const check = struct {
        fn toolbar(p: Pane, bar: *sidebar.SidebarPart, expected: []const []const u8) !void {
            const actions = p.title_actions(p.context);
            try std.testing.expectEqual(expected.len, actions.len);
            for (actions, expected) |action, id| {
                try std.testing.expectEqual(id.len, action.id.len);
                try std.testing.expectEqualStrings(id, action.id);
                try std.testing.expect(action.icon != null);
            }
            try bar.pane.setTitleActions(actions, &.{});
            try sidebar.renderTitle(bar, ui.Rect.fromFloats(0, 0, 40, 1), null);
            for (bar.pane.primary_actions.items, expected) |action, id| {
                try std.testing.expectEqualStrings(id, action.id);
            }
        }
    }.toolbar;

    try check(pane, &part, &.{ "testing.runAll", "testing.refreshTests", "testing.cancelRun", "testing.showMostRecentOutput", "testing.collapseAll" });
    service.refreshing_count = 1;
    defer service.refreshing_count = 0;
    try check(pane, &part, &.{ "testing.runAll", "testing.cancelTestRefresh", "testing.cancelRun", "testing.showMostRecentOutput", "testing.collapseAll" });
    service.refreshing_count = 0;
    const profile = try std.json.parseFromSlice(Value, allocator,
        \\{"controllerId":"fixture","profileId":1,"group":2,"label":"Run","isDefault":false}
    , .{});
    defer profile.deinit();
    try service.profiles.upsert(profile.value);
    try check(pane, &part, &.{ "testing.runAll", "testing.runUsing", "testing.refreshTests", "testing.cancelRun", "testing.showMostRecentOutput", "testing.collapseAll" });
}

test "View: test explorer paints DOM rows, selection, hover and guides" {
    const allocator = std.testing.allocator;
    var service = TestService.init(allocator, std.testing.io);
    defer service.deinit();
    var window: Window = .{ .io = std.testing.io };
    var ui_window = try ui.Window.init(allocator, .{ .cols = 32, .rows = 6 });
    defer ui_window.deinit();
    const parent = try ui_window.document().createElement(.div);
    ui_window.document().setRoot(parent);
    var registry = CommandRegistry.init(allocator);
    defer registry.deinit();
    const view = try TestingExplorerView.create(allocator, &service, &window, &ui_window, &registry);
    defer view.deinit();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const additions = try std.json.parseFromSliceLeaky(Value, a,
        \\[{"op":0,"item":{"expand":3,"item":{"extId":"fixture","label":"Fixture"}}},{"op":0,"item":{"expand":0,"item":{"extId":"fixture\u0000a","label":"Alpha"}}}]
    , .{});
    try service.collection.publishDiff("fixture", additions.array.items);
    view.tree.setFocus(true);

    const rect = ui.Rect.fromFloats(0, 0, 32, 6);
    try view.body.mount(parent);
    try TestingExplorerView.renderBody(view, rect, true);
    try ui_window.paintFrame();

    const root_row = try ui_window.grid().rowText(allocator, 0);
    defer allocator.free(root_row);
    try std.testing.expectEqualStrings(" ▾ ○ Fixture", std.mem.trimEnd(u8, root_row, " "));
    const child_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(child_row);
    try std.testing.expectEqualStrings("     ○ Alpha", std.mem.trimEnd(u8, child_row, " "));
    try std.testing.expectEqual(ui.cell.packColor(focused_selection_background), ui_window.grid().bg[ui_window.grid().index(0, 0)]);
    try std.testing.expectEqual(ui.cell.packColor(row_background), ui_window.grid().bg[ui_window.grid().index(0, 1)]);

    // DOM structure: body root -> row host -> scroll view -> viewport ->
    // content -> rows. The shared tree owns the row host and its templates.
    const content = explorerContent(view.body.element.?);
    try std.testing.expectEqual(@as(usize, 2), contentChildren(content));
    try std.testing.expectEqual(ui.Pointer.pointer, firstRowLabel(content).style().pointer.?);
    const held_row = content.firstChild().?;

    // Pointer hover stays owned by the tree: the row repaints with the hover
    // background and `onHover` indent guides become visible. Re-rendering
    // reuses the row host and its materialized row template.
    var move = ui.MouseEvent{ .kind = .move, .x = 2, .y = 1 };
    try std.testing.expect(try TestingExplorerView.handleMouse(view, &move, rect));
    try TestingExplorerView.renderBody(view, rect, true);
    try ui_window.paintFrame();
    try std.testing.expect(held_row == explorerContent(view.body.element.?).firstChild().?);
    try std.testing.expectEqual(ui.cell.packColor(hover_background), ui_window.grid().bg[ui_window.grid().index(0, 1)]);
    try std.testing.expectEqual(@as(u32, '│'), ui_window.grid().cluster[ui_window.grid().index(1, 1)]);
    const hovered_row = try ui_window.grid().rowText(allocator, 1);
    defer allocator.free(hovered_row);
    try std.testing.expectEqualStrings(" │   ○ Alpha", std.mem.trimEnd(u8, hovered_row, " "));
    try std.testing.expectEqual(ui.Pointer.pointer, firstRowLabel(explorerContent(view.body.element.?)).style().pointer.?);
}

/// `body root -> row host -> scroll view root -> viewport -> content`.
fn explorerContent(root: *ui.Node) *ui.Node {
    return root.firstChild().?.firstChild().?.firstChild().?.firstChild().?;
}

fn firstRowLabel(content: *ui.Node) *ui.Node {
    return content.firstChild().?.firstChild().?.lastChild().?;
}

fn contentChildren(node: *const ui.Node) usize {
    var count: usize = 0;
    var child = node.firstChild();
    while (child) |current| : (child = current.next) count += 1;
    return count;
}
