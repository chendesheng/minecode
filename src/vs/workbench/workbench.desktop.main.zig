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
const BuiltinExtensionHost = @import("api/browser/builtinExtensionHost.zig").BuiltinExtensionHost;
const VimRuntime = @import("../../extensions/vim/src/vimRuntime.zig").VimRuntime;
const HelixRuntime = @import("../../extensions/helix/src/helixRuntime.zig").HelixRuntime;
const common = @import("workbench.common.main.zig");
const desktop_contribution = @import("electron-browser/desktop.contribution.zig");
const FocusHintsController = @import("contrib/hints/browser/focusHintsController.zig").Controller;
const desktop_keybindings = @import("electron-browser/desktopKeybindings.zig");

/// Shared descriptors are installed first, followed by the desktop imports.
pub fn createServices(allocator: std.mem.Allocator) !ServiceCollection {
    var services = try common.createServices(allocator);
    errdefer services.deinit();
    var singletons = @import("../platform/instantiation/common/extensions.zig").SingletonRegistry.init(allocator);
    defer singletons.deinit();
    try @import("../platform/extensionResourceLoader/common/extensionResourceLoaderService.zig").registerSingleton(&singletons);
    try singletons.apply(&services);
    return services;
}

/// The embedded Markdown extension contributes its manifest settings
/// even before the first Markdown document activates its client.
pub fn registerConfigurations(registry: *@import("../platform/configuration/common/configurationRegistry.zig").ConfigurationRegistry) !void {
    try common.registerConfigurations(registry);
    try @import("../../extensions/markdown-language-features/src/extension.shared.zig").registerConfiguration(registry);
}

/// Registers the desktop-only actions after the shared workbench actions.
/// POSIX job control has no Windows console equivalent and must keep Ctrl+Z
/// for the editor's undo.
pub fn registerDesktopActions(commands: *CommandRegistry, instantiation: *InstantiationService, hints: *FocusHintsController) !void {
    try commands.registerAction(instantiation, desktop_contribution.quit_action);
    try commands.registerAction(instantiation, hints.focusHintsAction());
    if (builtin.os.tag != .windows) try commands.registerAction(instantiation, desktop_contribution.suspend_action);
}

/// Minecode compiles both modal extensions into the desktop. Register
/// their commands even when disabled. Activate after editor restoration
/// so the chosen extension can bind its initial selection and cursor.
pub const ModalExtensions = struct {
    vim: *VimRuntime,
    helix: *HelixRuntime,

    pub fn activate(host: *BuiltinExtensionHost) !ModalExtensions {
        const vim = try VimRuntime.init(host.allocator, host);
        errdefer vim.deinit();
        const helix = try HelixRuntime.init(host.allocator, host);
        errdefer helix.deinit();
        vim.setOnEnable(.{ .context = helix, .on_enable = HelixRuntime.disableOnVimEnable });
        helix.setOnEnable(.{ .context = vim, .on_enable = VimRuntime.disableOnHelixEnable });

        const workspace = host.context.workspace;
        const vim_enabled = workspace.getBool("vim.enabled", false);
        if (workspace.getBool("helix.enabled", false)) {
            if (vim_enabled) vim.setEnabledPersistent(false) catch {};
            try helix.enable();
            if (vim_enabled) {
                if (host.context.editors.activeTextEditor()) |editor| editor.setMessage("Only one modal mode can be active; Helix takes precedence");
            }
        } else if (vim_enabled) {
            try vim.enable();
        }
        return .{ .vim = vim, .helix = helix };
    }

    pub fn deinit(self: ModalExtensions) void {
        self.helix.deinit();
        self.vim.deinit();
    }
};

/// Desktop workbench tab and global keybinding rules.
pub const global_keybinding_rules = desktop_keybindings.global_keybinding_rules;
