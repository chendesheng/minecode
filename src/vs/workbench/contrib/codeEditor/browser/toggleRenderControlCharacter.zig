// Port of src/vs/workbench/contrib/codeEditor/browser/toggleRenderControlCharacter.ts.
const actions = @import("../../../../platform/actions/common/actions.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;

const setting = "editor.renderControlCharacters";
const checked = contextkey.Expr{ .Equals = .{ .key = "config." ++ setting, .value = .{ .boolean = true } } };

pub const action: actions.Action2 = .{
    .command = .{ .id = "editor.action.toggleRenderControlCharacter", .title = "Toggle Control Characters", .category = "View", .toggled = &checked },
    .f1 = true,
    .menus = &.{.{ .id = actions.menu_ids.MenubarAppearanceMenu, .group = "4_editor", .order = 5 }},
    .context = @constCast(&{}),
    .run_fn = toggle,
};

fn toggle(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(configuration.configuration_service_id);
    const old = service.getValue(setting);
    const enabled = if (old) |value| value.* == .bool and value.bool else true;
    try service.requestUpdateValue(setting, .{ .bool = !enabled }, .USER);
}
