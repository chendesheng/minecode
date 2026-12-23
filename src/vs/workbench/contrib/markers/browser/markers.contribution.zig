// Port of the Problems view registration and toggle action from
// src/vs/workbench/contrib/markers/browser/markers.contribution.ts.
// The terminal retains its original command-palette labels and exposure.
const actions = @import("../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const views = @import("../../../common/views.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");
const views_service = @import("../../../services/views/common/viewsService.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const markers = @import("../common/markers.zig");
const MarkersView = @import("markersView.zig").MarkersView;

/// Port of ActivityUpdater. A terminal badge keeps the existing error and
/// warning glyphs. The fixed Problems view maps directly to its container.
pub const ActivityUpdater = struct {
    const MarkerService = @import("../../../../platform/markers/common/markerService.zig").MarkerService;
    const MarkerChangeEvent = @import("../../../../platform/markers/common/markerService.zig").MarkerChangeEvent;
    const ActivityService = @import("../../../services/activity/browser/activityService.zig").ActivityService;
    const container_id = markers.Markers.MARKERS_CONTAINER_ID;
    const id = markers.Markers.MARKERS_VIEW_ID;

    pub const Dependencies = struct {
        instance: *ActivityUpdater,
        activities: *ActivityService,
    };

    activities: ?*ActivityService = null,
    service: ?*MarkerService = null,
    listener: ?@import("../../../../base/common/event.zig").SignalSubscription = null,
    text: [64]u8 = undefined,
    published: bool = false,

    pub fn createContribution(accessor: ServicesAccessor, args: *Dependencies) !@import("../../../../base/common/lifecycle.zig").IDisposable {
        const self = args.instance;
        self.activities = args.activities;
        errdefer self.dispose();
        const service = try accessor.get(@import("../../../../platform/markers/common/markerService.zig").marker_service_id);
        self.service = service;
        self.listener = try service.on_marker_changed.listenDisposable(self, onMarkerChanged);
        try self.updateBadge();
        return .from(ActivityUpdater, self, dispose);
    }

    fn onMarkerChanged(_: MarkerChangeEvent, self: *ActivityUpdater) !void {
        try self.updateBadge();
    }

    fn updateBadge(self: *ActivityUpdater) !void {
        const stats = self.service.?.getStatistics();
        if (stats.errors + stats.warnings + stats.infos == 0) return self.clear();
        const text = try @import("std").fmt.bufPrint(&self.text, "✖ {d} ⚠ {d}", .{ stats.errors, stats.warnings });
        self.published = true;
        try self.activities.?.setViewContainerActivity(container_id, .{ .id = id, .badge = .{ .description = text } });
    }

    fn clear(self: *ActivityUpdater) void {
        if (!self.published) return;
        self.published = false;
        self.activities.?.removeActivity(container_id, id);
    }

    fn dispose(self: *ActivityUpdater) void {
        if (self.listener) |listener| listener.dispose();
        self.clear();
        self.* = .{};
    }
};

const markers_tree_mode: contextkey.Expr = .{ .Equals = .{ .key = markers.MARKERS_VIEW_MODE_CONTEXT_KEY, .value = .{ .string = "tree" } } };
const markers_table_mode: contextkey.Expr = .{ .Equals = .{ .key = markers.MARKERS_VIEW_MODE_CONTEXT_KEY, .value = .{ .string = "table" } } };
// Terminal palette entries remain available for an empty or filtered view.
// problemsVisibility belongs to the tree, not to its enclosing view.
const view_filter_submenu = @import("../../../browser/parts/views/viewFilter.zig").view_filter_submenu;
const in_markers_view: contextkey.Expr = .{ .Equals = .{ .key = "view", .value = .{ .string = markers.Markers.MARKERS_VIEW_ID } } };
const tree_view_mode: contextkey.Expr = .{ .And = @constCast(&[_]*const contextkey.Expr{ &in_markers_view, &markers_tree_mode }) };
const table_view_mode: contextkey.Expr = .{ .And = @constCast(&[_]*const contextkey.Expr{ &in_markers_view, &markers_table_mode }) };
const problems_visible: contextkey.Expr = .{ .Defined = "view." ++ markers.Markers.MARKERS_VIEW_ID ++ ".visible" };
const filter_focused: contextkey.Expr = .{ .Equals = .{ .key = markers.MARKERS_VIEW_FILTER_FOCUS_CONTEXT_KEY, .value = .{ .boolean = true } } };
const show_errors: contextkey.Expr = .{ .Equals = .{ .key = markers.MARKERS_FILTER_ERRORS_CONTEXT_KEY, .value = .{ .boolean = true } } };
const show_warnings: contextkey.Expr = .{ .Equals = .{ .key = markers.MARKERS_FILTER_WARNINGS_CONTEXT_KEY, .value = .{ .boolean = true } } };
const show_infos: contextkey.Expr = .{ .Equals = .{ .key = markers.MARKERS_FILTER_INFO_CONTEXT_KEY, .value = .{ .boolean = true } } };
const show_active_file: contextkey.Expr = .{ .Equals = .{ .key = markers.MARKERS_FILTER_ACTIVE_FILE_CONTEXT_KEY, .value = .{ .boolean = true } } };
const show_excluded_files: contextkey.Expr = .{ .Not = markers.MARKERS_FILTER_EXCLUDED_FILES_CONTEXT_KEY };
const focused_problems_view: contextkey.Expr = .{ .Equals = .{ .key = "focusedView", .value = .{ .string = "workbench.panel.markers.view" } } };

pub const properties = [_]@import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{ .key = "problems.sortOrder", .value_type = "string", .default = .{ .string = "severity" }, .enum_values = &.{ .{ .string = "severity" }, .{ .string = "position" } } },
    .{
        .key = markers.MARKERS_VIEW_MODE_SETTING,
        .value_type = "string",
        .description = "Show problems in the default view mode.",
        .default = .{ .string = "tree" },
        .enum_values = &.{ .{ .string = "table" }, .{ .string = "tree" } },
    },
};

pub fn registerViews(registry: *views.ViewsRegistry) !void {
    try registry.registerViews(&.{.{ .id = markers.Markers.MARKERS_VIEW_ID, .name = "Problems" }}, markers.Markers.MARKERS_CONTAINER_ID);
}

pub fn registerViewContainer(registry: *views.ViewContainersRegistry) !void {
    _ = try registry.register(.{
        .id = markers.Markers.MARKERS_CONTAINER_ID,
        .title = markers.PROBLEMS_TITLE,
        .icon = terminal_icon.codicon(codicons.Codicon.warning, "!"),
        .hide_if_empty = true,
        .order = 0,
        .storage_id = markers.Markers.MARKERS_VIEW_STORAGE_ID,
    }, .panel, .{ .do_not_register_open_command = true });
}

pub const view_actions = [_]actions.Action2{
    .{ .command = .{ .id = markers.Markers.SHOW_MARKERS_VIEW_ACTION_ID, .title = "Show Problems", .category = "View" }, .f1 = true, .context = @constCast(&{}), .run_fn = showAction },
    .{ .command = .{ .id = markers.Markers.TOGGLE_MARKERS_VIEW_ACTION_ID, .title = "Toggle Problems", .category = "View" }, .f1 = true, .context = @constCast(&{}), .run_fn = toggleAction },
    .{
        .command = .{ .id = markers.Markers.MARKERS_VIEW_AS_TREE_ACTION_ID, .title = "View as Tree", .icon = codicons.Codicon.listTree.id },
        .menus = &.{.{ .id = actions.menu_ids.ViewTitle, .when = &table_view_mode, .group = "navigation", .order = 3 }},
        .context = @constCast(&{}),
        .run_fn = viewAsTreeAction,
    },
    .{
        .command = .{ .id = markers.Markers.MARKERS_VIEW_AS_TABLE_ACTION_ID, .title = "View as Table", .icon = codicons.Codicon.listFlat.id },
        .menus = &.{.{ .id = actions.menu_ids.ViewTitle, .when = &tree_view_mode, .group = "navigation", .order = 3 }},
        .context = @constCast(&{}),
        .run_fn = viewAsTableAction,
    },
    .{
        .command = .{ .id = markers.Markers.MARKERS_VIEW_TOGGLE_ERRORS_ACTION_ID, .title = "Show Errors", .category = "Problems", .precondition = &problems_visible, .toggled = &show_errors },
        .menus = &.{.{ .id = view_filter_submenu, .when = &in_markers_view, .group = "1_filter", .order = 1 }},
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = toggleErrorsAction,
    },
    .{
        .command = .{ .id = markers.Markers.MARKERS_VIEW_TOGGLE_WARNINGS_ACTION_ID, .title = "Show Warnings", .category = "Problems", .precondition = &problems_visible, .toggled = &show_warnings },
        .menus = &.{.{ .id = view_filter_submenu, .when = &in_markers_view, .group = "1_filter", .order = 2 }},
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = toggleWarningsAction,
    },
    .{
        .command = .{ .id = markers.Markers.MARKERS_VIEW_TOGGLE_INFOS_ACTION_ID, .title = "Show Infos", .category = "Problems", .precondition = &problems_visible, .toggled = &show_infos },
        .menus = &.{.{ .id = view_filter_submenu, .when = &in_markers_view, .group = "1_filter", .order = 3 }},
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = toggleInfosAction,
    },
    .{
        .command = .{ .id = markers.Markers.MARKERS_VIEW_TOGGLE_ACTIVE_FILE_ACTION_ID, .title = "Show Active File Only", .category = "Problems", .precondition = &problems_visible, .toggled = &show_active_file },
        .menus = &.{.{ .id = view_filter_submenu, .when = &in_markers_view, .group = "2_filter", .order = 1 }},
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = toggleActiveFileAction,
    },
    .{
        .command = .{ .id = markers.Markers.MARKERS_VIEW_TOGGLE_EXCLUDED_FILES_ACTION_ID, .title = "Show Excluded Files", .category = "Problems", .precondition = &problems_visible, .toggled = &show_excluded_files },
        .menus = &.{.{ .id = view_filter_submenu, .when = &in_markers_view, .group = "2_filter", .order = 2 }},
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = toggleExcludedFilesAction,
    },
    .{
        .command = .{ .id = markers.Markers.MARKERS_VIEW_FOCUS_FILTER, .title = "Focus problems filter", .precondition = &problems_visible },
        .f1 = true,
        .context = @constCast(&{}),
        .keybindings = &.{.{
            .id = markers.Markers.MARKERS_VIEW_FOCUS_FILTER,
            .weight = 200,
            .when = &focused_problems_view,
            .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyF) },
        }},
        .run_fn = focusFilterAction,
    },
    .{
        .command = .{ .id = markers.Markers.MARKERS_VIEW_CLEAR_FILTER_TEXT, .title = "Clear filters text", .category = "Problems", .precondition = &problems_visible },
        .f1 = true,
        .context = @constCast(&{}),
        .keybindings = &.{.{
            .id = markers.Markers.MARKERS_VIEW_CLEAR_FILTER_TEXT,
            .weight = 200,
            .when = &filter_focused,
            .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape) },
        }},
        .run_fn = clearFilterAction,
    },
    .{
        .command = .{ .id = markers.Markers.FOCUS_PROBLEMS_FROM_FILTER, .title = "Focus problems view", .precondition = &filter_focused },
        .f1 = true,
        .context = @constCast(&{}),
        .keybindings = &.{.{
            .id = markers.Markers.FOCUS_PROBLEMS_FROM_FILTER,
            .weight = 200,
            .when = &filter_focused,
            .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.DownArrow) },
        }},
        .run_fn = focusProblemsFromFilterAction,
    },
    .{
        .command = .{ .id = markers.Markers.MARKER_SHOW_QUICK_FIX, .title = "Show Quick Fixes", .category = "Problems", .precondition = &focused_problems_view },
        .f1 = true,
        .context = @constCast(&{}),
        .keybindings = &.{.{
            .id = markers.Markers.MARKER_SHOW_QUICK_FIX,
            .weight = 200,
            .when = &focused_problems_view,
            .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Period) },
        }},
        .run_fn = showQuickFixesAction,
    },
};

pub fn show(views_api: views_service.IViewsService) !void {
    _ = try views_api.openView(MarkersView, true);
}

pub fn toggle(views_api: views_service.IViewsService) !void {
    if (views_api.isViewVisible(MarkersView.ID)) {
        try views_api.closeView(MarkersView.ID);
    } else try show(views_api);
}

fn showAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    try show((try accessor.get(views_service.views_service_id)).*);
}

fn toggleAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    try toggle((try accessor.get(views_service.views_service_id)).*);
}

fn viewAsTreeAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    try setViewMode(accessor, .tree);
}

fn viewAsTableAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    try setViewMode(accessor, .table);
}

fn setViewMode(accessor: ServicesAccessor, mode: markers.MarkersViewMode) !void {
    const views_api = (try accessor.get(views_service.views_service_id)).*;
    const view = views_api.getActiveViewWithId(MarkersView) orelse return;
    view.setViewMode(mode);
}

fn activeMarkersView(accessor: ServicesAccessor) !?*MarkersView {
    const views_api = (try accessor.get(views_service.views_service_id)).*;
    return views_api.getActiveViewWithId(MarkersView);
}

fn toggleErrorsAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    const view = (try activeMarkersView(accessor)) orelse return;
    try view.filters.toggle(.show_errors);
}

fn toggleWarningsAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    const view = (try activeMarkersView(accessor)) orelse return;
    try view.filters.toggle(.show_warnings);
}

fn toggleInfosAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    const view = (try activeMarkersView(accessor)) orelse return;
    try view.filters.toggle(.show_infos);
}

fn toggleActiveFileAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    const view = (try activeMarkersView(accessor)) orelse return;
    try view.filters.toggle(.active_file);
}

fn toggleExcludedFilesAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    const view = (try activeMarkersView(accessor)) orelse return;
    try view.filters.toggle(.excluded_files);
}

fn focusFilterAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    const view = (try activeMarkersView(accessor)) orelse return;
    view.focusFilter();
}

fn clearFilterAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    const view = (try activeMarkersView(accessor)) orelse return;
    try view.clearFilterText();
}

fn focusProblemsFromFilterAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    const view = (try activeMarkersView(accessor)) orelse return;
    view.focusProblemsFromFilter();
}

fn showQuickFixesAction(_: *anyopaque, accessor: ServicesAccessor) !void {
    const view = (try activeMarkersView(accessor)) orelse return;
    const marker = view.selectedMarker() orelse return;
    view.showQuickFixes(marker);
}
