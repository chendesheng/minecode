// Port of the Debug Console panel registration in
// `src/vs/workbench/contrib/debug/browser/debug.contribution.ts`.
//
// The upstream contribution also registers the Run and Debug side-bar viewlet,
// debug commands, menus, configuration and colors. Only the panel container,
// its REPL view registration input and the view open command are in scope
// here; interactive debugging remains unported. `CONTEXT_DEBUGGERS_AVAILABLE`
// is not modeled because Minecode bundles no debugger, so the container is
// shown like a VS Code install that has a debugger extension available.
const std = @import("std");
const views = @import("../../../common/views.zig");
const codicons = @import("../../../../base/common/codicons.zig");
const terminal_icon = @import("../../../../platform/theme/common/iconPresentation.zig");
const actions = @import("../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const views_service = @import("../../../services/views/common/viewsService.zig");
const Repl = @import("repl.zig").Repl;

/// Upstream `DEBUG_PANEL_ID` (`debug/common/debug.ts`).
pub const DEBUG_PANEL_ID = "workbench.panel.repl";

pub fn registerViews(registry: *views.ViewsRegistry) !void {
    try registry.registerViews(&.{.{ .id = Repl.ID, .name = "Debug Console" }}, DEBUG_PANEL_ID);
}

pub fn registerViewContainer(registry: *views.ViewContainersRegistry) !void {
    _ = try registry.register(.{
        .id = DEBUG_PANEL_ID,
        .title = "Debug Console",
        .icon = terminal_icon.codicon(codicons.Codicon.debugConsole, "▣"),
        .hide_if_empty = true,
        .order = 2,
        .storage_id = DEBUG_PANEL_ID,
    }, .panel, .{ .do_not_register_open_command = true });
}

pub const view_actions = [_]actions.Action2{
    .{
        .command = .{ .id = "workbench.debug.action.toggleRepl", .title = "Toggle Debug Console", .category = "View" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = toggle,
    },
};

fn toggle(_: *anyopaque, accessor: ServicesAccessor) !void {
    const api = (try accessor.get(views_service.views_service_id)).*;
    if (api.isViewVisible(Repl.ID)) try api.closeView(Repl.ID) else _ = try api.openView(Repl, true);
}

test "debug contribution: Debug Console panel container and toggle action" {
    const allocator = std.testing.allocator;
    var registry = views.ViewContainersRegistry.init(allocator);
    defer registry.deinit();
    try registerViewContainer(&registry);

    const container = registry.get(DEBUG_PANEL_ID) orelse return error.MissingDebugPanel;
    try std.testing.expectEqualStrings("Debug Console", container.title);
    try std.testing.expectEqual(views.ViewContainerLocation.panel, container.location);
    try std.testing.expect(container.hide_if_empty);
    try std.testing.expectEqual(@as(usize, 2), container.order);
    try std.testing.expect(container.do_not_register_open_command);
    try std.testing.expectEqualStrings(DEBUG_PANEL_ID, container.storage_id.?);
    try std.testing.expectEqualStrings(codicons.Codicon.debugConsole.id, container.icon.?.theme_icon.id);
    try std.testing.expectEqualStrings(Repl.ID, "workbench.panel.repl.view");

    const action = view_actions[0];
    try std.testing.expectEqualStrings("workbench.debug.action.toggleRepl", action.command.id);
    try std.testing.expectEqualStrings("Toggle Debug Console", action.command.title);
    try std.testing.expectEqualStrings("View", action.command.category.?);
    try std.testing.expect(action.f1);
}
