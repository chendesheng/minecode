// Port of the Settings search icons in src/vs/workbench/contrib/preferences/browser/preferencesIcons.ts.
const icons = @import("../../../../platform/theme/common/iconPresentation.zig");
const IconRegistry = @import("../../../../platform/theme/common/iconRegistry.zig").IconRegistry;
const Codicon = @import("../../../../base/common/codicons.zig").Codicon;

pub const preferencesClearInputIcon = icons.icon("preferences-clear-input", "×");
pub const preferencesFilterIcon = icons.icon("preferences-filter", "▽");

pub fn register(registry: *IconRegistry) !void {
    _ = try registry.registerIcon(preferencesClearInputIcon.theme_icon.id, .{ .theme_icon = Codicon.clearAll }, "Icon for clear input in the Settings and keybinding UI.");
    _ = try registry.registerIcon(preferencesFilterIcon.theme_icon.id, .{ .theme_icon = Codicon.filter }, "Icon for the button that suggests filters for the Settings UI.");
}
