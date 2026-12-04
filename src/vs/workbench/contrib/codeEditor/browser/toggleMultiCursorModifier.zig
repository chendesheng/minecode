// Port of src/vs/workbench/contrib/codeEditor/browser/toggleMultiCursorModifier.ts.
// Configuration context expressions directly track the persisted modifier in
// the terminal's configuration context service; no separate DOM context is needed.
const std = @import("std");
const builtin = @import("builtin");
const actions = @import("../../../../platform/actions/common/actions.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

const setting = "editor.multiCursorModifier";
const is_ctrl = contextkey.Expr{ .Equals = .{ .key = "config." ++ setting, .value = .{ .string = "ctrlCmd" } } };
const is_alt = contextkey.Expr{ .NotEquals = .{ .key = "config." ++ setting, .value = .{ .string = "ctrlCmd" } } };

pub const action: actions.Action2 = .{
    .command = .{ .id = "workbench.action.toggleMultiCursorModifier", .title = "Toggle Multi-Cursor Modifier" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = toggle,
};

fn toggle(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(configuration.configuration_service_id);
    const old = service.getValue(setting);
    const ctrl = if (old) |value| value.* == .string and std.mem.eql(u8, value.string, "ctrlCmd") else false;
    try service.requestUpdateValue(setting, .{ .string = if (ctrl) "alt" else "ctrlCmd" }, .USER);
}

pub fn registerMenus(menus: *actions.MenuRegistry) !void {
    try menus.appendMenuItem(actions.menu_ids.MenubarSelectionMenu, .{
        .command = .{ .id = action.command.id, .title = "Switch to Alt+Click for Multi-Cursor" },
        .when = &is_ctrl,
        .group = "4_config",
        .order = 1,
    });
    try menus.appendMenuItem(actions.menu_ids.MenubarSelectionMenu, .{
        .command = .{ .id = action.command.id, .title = if (builtin.os.tag == .macos) "Switch to Cmd+Click for Multi-Cursor" else "Switch to Ctrl+Click for Multi-Cursor" },
        .when = &is_alt,
        .group = "4_config",
        .order = 1,
    });
}
