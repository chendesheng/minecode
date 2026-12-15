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
const markers = @import("../common/markers.zig");
const MarkersView = @import("markersView.zig").MarkersView;

const tree_view_mode: contextkey.Expr = .{ .Equals = .{ .key = markers.MARKERS_VIEW_MODE_CONTEXT_KEY, .value = .{ .string = "tree" } } };
const table_view_mode: contextkey.Expr = .{ .Equals = .{ .key = markers.MARKERS_VIEW_MODE_CONTEXT_KEY, .value = .{ .string = "table" } } };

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
