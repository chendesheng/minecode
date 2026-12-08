// Port of the Extensions view-container, view and command registrations in
// `src/vs/workbench/contrib/extensions/browser/extensions.contribution.ts`.
// The activity container retains the terminal's historic "extensions" alias;
// individual views use upstream IDs and query-driven availability.
const views = @import("../../../common/views.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");
const Action2 = @import("../../../../platform/actions/common/actions.zig").Action2;
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const pane_composite = @import("../../../services/panecomposite/browser/panecomposite.zig");
const views_service = @import("../../../services/views/common/viewsService.zig");
const model = @import("../common/extensions.zig");
const view_mod = @import("extensionsViews.zig");
const ExtensionsListView = view_mod.ExtensionsListView;
const workbench_service = @import("extensionsWorkbenchService.zig");

/// Codicon `extensions` (EAE6); the activity bar and container share it.
pub const extensions_glyph: u21 = 0xEAE6;

pub fn registerViewContainer(registry: *views.ViewContainersRegistry) !void {
    _ = try registry.register(.{
        .id = model.VIEW_ID,
        .title = "Extensions",
        .icon = terminal_icon.codicon(codicons.Codicon.extensions, "X"),
        .order = 4,
    }, .sidebar, .{});
}

pub fn registerViews(registry: *views.ViewsRegistry) !void {
    try @import("extensionsViewlet.zig").registerViews(registry);
}

pub const show_extensions_action: Action2 = .{
    .command = .{ .id = model.VIEWLET_ID, .title = "Show Extensions", .category = "View" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = showExtensions,
};

fn showExtensions(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(pane_composite.pane_composite_part_service_id);
    _ = try service.openPaneComposite(model.VIEW_ID, .sidebar, true);
}

pub const refresh_action: Action2 = .{
    .command = .{ .id = view_mod.refresh_action_id, .title = "Refresh", .category = model.EXTENSIONS_CATEGORY },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = refreshExtensions,
};

fn refreshExtensions(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(views_service.views_service_id);
    const view = service.getViewWithId(ExtensionsListView) orelse return;
    try view.refresh();
}

pub const clear_search_action: Action2 = .{
    .command = .{ .id = view_mod.clear_search_action_id, .title = "Clear Extensions Search Results", .category = model.EXTENSIONS_CATEGORY },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = clearSearch,
};

fn clearSearch(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(views_service.views_service_id);
    const view = service.getViewWithId(ExtensionsListView) orelse return;
    view.clearSearch();
}

pub const restart_extensions_action: Action2 = .{
    .command = .{ .id = "workbench.action.restartExtensionHost", .title = "Restart Extension Host", .category = "Developer" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = restartExtensions,
};

fn restartExtensions(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(workbench_service.extensions_workbench_service_id);
    try service.restartExtensions();
}

pub const install_vsix_action: Action2 = .{
    .command = .{ .id = "workbench.extensions.action.installVSIX", .title = "Install from VSIX...", .category = model.EXTENSIONS_CATEGORY },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = installVSIX,
};

fn installVSIX(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(workbench_service.extensions_workbench_service_id);
    try service.installFromVSIX();
}

pub const properties = [_]@import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{ .key = "extensions.verifySignature", .value_type = "boolean", .default = .{ .bool = true }, .scope = .APPLICATION },
    .{ .key = "extensions.autoUpdate", .value_type = "string", .default = .{ .string = "on" }, .enum_values = &.{ .{ .string = "on" }, .{ .string = "off" } }, .scope = .APPLICATION },
    .{ .key = "extensions.autoUpdateDelay", .value_type = "number", .default = .{ .integer = 12 }, .scope = .APPLICATION },
    .{ .key = "extensions.autoCheckUpdates", .value_type = "boolean", .default = .{ .bool = true }, .scope = .APPLICATION },
    .{ .key = "extensions.showRecommendationsOnlyOnDemand", .value_type = "boolean", .default = .{ .bool = false }, .scope = .APPLICATION },
};

pub const check_updates_action: Action2 = .{
    .command = .{ .id = "workbench.extensions.action.checkForUpdates", .title = "Check for Extension Updates", .category = model.EXTENSIONS_CATEGORY },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = checkUpdates,
};

fn checkUpdates(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(workbench_service.extensions_workbench_service_id);
    try service.checkForUpdates();
}

pub const actions = [_]Action2{
    show_extensions_action,
    refresh_action,
    clear_search_action,
    restart_extensions_action,
    install_vsix_action,
    check_updates_action,
};
