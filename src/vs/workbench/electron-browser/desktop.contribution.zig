// Port of the quit registration in `src/vs/workbench/electron-browser/desktop.contribution.ts`.
// Minecode exposes quit in the palette and uses Alt+Q on every terminal.
// IHostService routes shutdown to the terminal window's vetoable lifecycle.
// `workbench.action.suspend` is TUI-only job control with no upstream
// counterpart: Ctrl+Z stops the process and the shell's `fg` resumes it.
const actions = @import("../../platform/actions/common/actions.zig");
const keys = @import("../../base/common/keyCodes.zig");
const bindings = @import("../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../platform/contextkey/common/contextkey.zig");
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

pub const suspend_id = "workbench.action.suspend";
/// A focused integrated terminal keeps Ctrl+Z for the process running in it,
/// matching the shell's own job control. Registered on POSIX only.
const not_terminal_focus = contextkey.Expr{ .Not = "terminalFocus" };
pub const suspend_action = actions.Action2{
    .command = .{ .id = suspend_id, .title = "Suspend" },
    .f1 = true,
    .keybindings = &.{.{ .id = suspend_id, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib), .when = &not_terminal_focus, .bindings = .{ .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyZ) } }},
    .context = @constCast(&{}),
    .run_fn = suspendToBackground,
};

fn suspendToBackground(_: *anyopaque, accessor: ServicesAccessor) !void {
    try (try accessor.get(host.host_service_id)).suspendToBackground();
}
