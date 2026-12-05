// Port of the quit registration in `src/vs/workbench/electron-browser/desktop.contribution.ts`.
// Minecode exposes quit in the palette and uses Alt+Q on every terminal.
// IHostService routes shutdown to the terminal window's vetoable lifecycle.
const actions = @import("../../platform/actions/common/actions.zig");
const keys = @import("../../base/common/keyCodes.zig");
const bindings = @import("../../platform/keybinding/common/keybindingsRegistry.zig");
const ServicesAccessor = @import("../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const host = @import("../services/host/browser/host.zig");

pub const quit_id = "workbench.action.quit";
pub const quit_action = actions.Action2{
    .command = .{ .id = quit_id, .title = "Quit Minecode" },
    .f1 = true,
    .menus = &.{.{ .id = actions.menu_ids.MenubarFileMenu, .group = "z_Exit", .order = 1 }},
    .keybindings = &.{.{ .id = quit_id, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib), .bindings = .{ .primary = keys.KeyMod.Alt | @backingInt(keys.KeyCode.KeyQ) } }},
    .context = @constCast(&{}),
    .run_fn = quit,
};

fn quit(_: *anyopaque, accessor: ServicesAccessor) !void {
    try (try accessor.get(host.host_service_id)).shutdown();
}
