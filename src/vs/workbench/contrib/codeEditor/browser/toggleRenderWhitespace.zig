// Port of src/vs/workbench/contrib/codeEditor/browser/toggleRenderWhitespace.ts.
const std = @import("std");
const actions = @import("../../../../platform/actions/common/actions.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

const setting = "editor.renderWhitespace";

fn setAction(comptime mode: []const u8, comptime label: []const u8, comptime order: f64) actions.Action2 {
    const State = struct {
        const checked = contextkey.Expr{ .Equals = .{ .key = "config." ++ setting, .value = .{ .string = mode } } };
        fn run(_: *anyopaque, accessor: Accessor) !void {
            const service = try accessor.get(configuration.configuration_service_id);
            try service.requestUpdateValue(setting, .{ .string = mode }, .USER);
        }
    };
    return .{
        .command = .{ .id = "editor.action.renderWhitespace." ++ mode, .title = "Set Render Whitespace to " ++ label, .category = "View", .toggled = &State.checked },
        .menus = &.{.{ .id = actions.menu_ids.EditorRenderWhitespaceSubmenu, .group = "1_config", .order = order }},
        .context = @constCast(&{}),
        .run_fn = State.run,
    };
}

fn toggle(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(configuration.configuration_service_id);
    const value = service.getValue(setting);
    const is_none = if (value) |v| v.* == .string and std.mem.eql(u8, v.string, "none") else false;
    try service.requestUpdateValue(setting, .{ .string = if (is_none) "all" else "none" }, .USER);
}

pub const render_actions = [_]actions.Action2{
    setAction("none", "None", 1),
    setAction("boundary", "Boundary", 2),
    setAction("selection", "Selection", 3),
    setAction("trailing", "Trailing", 4),
    setAction("all", "All", 5),
    .{
        .command = .{ .id = "editor.action.toggleRenderWhitespace", .title = "Toggle Render Whitespace", .category = "View" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = toggle,
    },
};

pub fn registerMenus(menus: *actions.MenuRegistry) !void {
    try menus.appendSubmenuItem(actions.menu_ids.MenubarAppearanceMenu, .{
        .title = "Render Whitespace",
        .submenu = actions.menu_ids.EditorRenderWhitespaceSubmenu,
        .group = "4_editor",
        .order = 4,
    });
}
