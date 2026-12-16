// Port of the desktop-side registration composition in
// `src/vs/workbench/workbench.desktop.main.ts`. Minecode's shared
// registrations live in `workbench.common.main.zig`; this module is the entry
// point a desktop window uses so shared and desktop-only registrations have
// their pinned owners without constructing a live window.
const std = @import("std");
const builtin = @import("builtin");
const ServiceCollection = @import("../platform/instantiation/common/serviceCollection.zig").ServiceCollection;
const CommandRegistry = @import("browser/commands.zig").CommandRegistry;
const InstantiationService = @import("../platform/instantiation/common/instantiationService.zig").InstantiationService;
const common = @import("workbench.common.main.zig");
const desktop_contribution = @import("electron-browser/desktop.contribution.zig");
const FocusHintsController = @import("contrib/hints/browser/focusHintsController.zig").Controller;
const desktop_keybindings = @import("electron-browser/desktopKeybindings.zig");

/// The shared service collection is the base of the desktop collection. Keep
/// this entry point even before desktop-only factories are split out.
pub fn createServices(allocator: std.mem.Allocator) !ServiceCollection {
    return common.createServices(allocator);
}

/// Registers the desktop-only actions after the shared workbench actions.
/// POSIX job control has no Windows console equivalent and must keep Ctrl+Z
/// for the editor's undo.
pub fn registerDesktopActions(commands: *CommandRegistry, instantiation: *InstantiationService, hints: *FocusHintsController) !void {
    try commands.registerAction(instantiation, desktop_contribution.quit_action);
    try commands.registerAction(instantiation, hints.focusHintsAction());
    if (builtin.os.tag != .windows) try commands.registerAction(instantiation, desktop_contribution.suspend_action);
}

/// Desktop workbench tab and global keybinding rules.
pub const global_keybinding_rules = desktop_keybindings.global_keybinding_rules;
