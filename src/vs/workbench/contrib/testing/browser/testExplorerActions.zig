// Port of src/vs/workbench/contrib/testing/browser/testExplorerActions.ts.
// The terminal toolbar uses adjacent commands for the two parts of a split
// button. Inline actions resolve against a TestItem context per row.
const actions = @import("../../../../platform/actions/common/actions.zig");
const keys = @import("../../../../platform/contextkey/common/contextkey.zig");
const sidebar = @import("../../../browser/parts/sidebar/sidebarPart.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const views = @import("../../../services/views/common/viewsService.zig");
const View = @import("testingExplorerView.zig").TestingExplorerView;
const Group = @import("../common/testTypes.zig").TestRunProfileBitset;
const Codicon = @import("../../../../base/common/codicons.zig").Codicon;
const icons = @import("../../../../platform/theme/common/iconPresentation.zig");
const TitleAction = @import("../../../common/views.zig").TitleAction;
const in_view = keys.Expr{ .Equals = .{ .key = "view", .value = .{ .string = View.ID } } };

pub const GroupActions = struct {
    group: Group,
    capability: []const u8,
    row: TitleAction,
    title: TitleAction,
    dropdown: TitleAction,
};

pub const groups = [_]GroupActions{
    .{
        .group = .run,
        .capability = "testing.hasRunnableTests",
        .row = .{ .id = "testing.run", .label = "Run Test", .icon = icons.codicon(Codicon.run, "▶") },
        .title = .{ .id = "testing.runSelected", .label = "Run Tests", .icon = icons.codicon(Codicon.runAll, "▶") },
        .dropdown = .{ .id = "testing.runProfiles", .label = "Run Profiles", .icon = icons.disclosureIcon(true) },
    },
    .{
        .group = .debug,
        .capability = "testing.hasDebuggableTests",
        .row = .{ .id = "testing.debug", .label = "Debug Test", .icon = icons.codicon(Codicon.debugAltSmall, "D") },
        .title = .{ .id = "testing.debugSelected", .label = "Debug Tests", .icon = icons.codicon(Codicon.debugAltSmall, "D") },
        .dropdown = .{ .id = "testing.debugProfiles", .label = "Debug Profiles", .icon = icons.disclosureIcon(true) },
    },
    .{
        .group = .coverage,
        .capability = "testing.hasCoverableTests",
        .row = .{ .id = "testing.coverage", .label = "Run Test with Coverage", .icon = icons.codicon(Codicon.runCoverage, "C") },
        .title = .{ .id = "testing.coverageSelected", .label = "Run Tests with Coverage", .icon = icons.codicon(Codicon.runAllCoverage, "C") },
        .dropdown = .{ .id = "testing.coverageProfiles", .label = "Coverage Profiles", .icon = icons.disclosureIcon(true) },
    },
};
pub const refresh = TitleAction{ .id = "testing.refreshTests", .label = "Refresh Tests", .icon = icons.codicon(Codicon.refresh, "↻") };
pub const cancel_refresh = TitleAction{ .id = "testing.cancelTestRefresh", .label = "Cancel Test Refresh", .icon = icons.codicon(Codicon.stop, "■") };
pub const more = TitleAction{ .id = "testing.moreActions", .label = "More Actions", .icon = icons.codicon(Codicon.ellipsis, "…") };

fn command(comptime id: []const u8, title: []const u8) actions.Action2 {
    return .{ .command = .{ .id = id, .title = title, .category = "Test" }, .f1 = false, .context = @constCast(&{}), .run_fn = struct {
        fn run(_: *anyopaque, accessor: Accessor) !void {
            const view = (try accessor.get(views.views_service_id)).getViewWithId(View) orelse return;
            try view.runAction(id);
        }
    }.run };
}

fn filter(comptime name: []const u8, title: []const u8, comptime order: comptime_int) actions.Action2 {
    const id = "testing.filter." ++ name;
    var result = command(id, title);
    result.command.toggled = &.{ .Defined = id };
    result.menus = &.{.{ .id = @import("../../../browser/parts/views/viewFilter.zig").view_filter_submenu, .when = &in_view, .group = if (order == 5) "2_fuzzy" else "1_filter", .order = order }};
    return result;
}

fn secondary(comptime name: []const u8, title: []const u8, comptime group: []const u8, comptime order: comptime_int) actions.Action2 {
    const id = "testing." ++ name;
    var result = command(id, title);
    result.command.toggled = &.{ .Defined = id };
    result.menus = &.{.{ .id = actions.menu_ids.ViewTitle, .when = &in_view, .group = group, .order = order }};
    return result;
}

fn row(comptime index: usize) actions.Action2 {
    const data = groups[index];
    var result = command(data.row.id, data.row.label);
    result.command.icon = data.row.icon.?.theme_icon.id;
    result.menus = &.{.{ .id = actions.menu_ids.TestItem, .group = "inline", .order = 11 + index, .when = &.{ .Defined = data.capability } }};
    return result;
}

pub const registrations = [_]actions.Action2{
    sidebar.viewMenuAction(more.id, more.label, View.ID),
    row(0),
    row(1),
    row(2),
    command("testing.debugSelected", "Debug Tests"),
    command("testing.coverageSelected", "Run Tests with Coverage"),
    command("testing.runProfiles", "Run Profiles"),
    command("testing.debugProfiles", "Debug Profiles"),
    command("testing.coverageProfiles", "Coverage Profiles"),
    filter("failed", "Show Only Failed Tests", 1),
    filter("executed", "Show Only Executed Tests", 2),
    filter("doc", "Show in Active File Only", 3),
    filter("openedFiles", "Show in Opened Files Only", 4),
    filter("fuzzy", "Fuzzy Match", 5),
    secondary("viewAsList", "View as List", "viewAs", 18),
    secondary("viewAsTree", "View as Tree", "viewAs", 18),
    secondary("sortByStatus", "Sort by Status", "sortBy", 19),
    secondary("sortByLocation", "Sort by Location", "sortBy", 19),
    secondary("sortByDuration", "Sort by Duration", "sortBy", 19),
};

pub fn registerMenus(registry: *actions.MenuRegistry) !void {
    try registry.appendMenuItem(actions.menu_ids.ViewTitle, .{ .command = .{ .id = "testing.collapseAll", .title = "Collapse All Tests" }, .when = &in_view, .group = "displayAction", .order = 16 });
}
