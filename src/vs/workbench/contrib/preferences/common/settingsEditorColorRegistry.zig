// Port of the row, heading and input colors in
// `src/vs/workbench/contrib/preferences/common/settingsEditorColorRegistry.ts`.
const colors = @import("../../../../platform/theme/common/colorUtils.zig");

pub const headerForeground = "settings.headerForeground";
pub const modifiedItemIndicator = "settings.modifiedItemIndicator";
pub const settingsTextInputBackground = "settings.textInputBackground";
pub const settingsTextInputForeground = "settings.textInputForeground";
pub const settingsNumberInputBackground = "settings.numberInputBackground";
pub const settingsNumberInputForeground = "settings.numberInputForeground";
pub const focusedRowBackground = "settings.focusedRowBackground";
pub const rowHoverBackground = "settings.rowHoverBackground";

const list_hover: colors.ColorValue = .{ .string = "list.hoverBackground" };
const focused: colors.ColorValue = .{ .transform = &colors.transparent(list_hover, 0.6) };
const hovered: colors.ColorValue = .{ .transform = &colors.transparent(list_hover, 0.3) };

pub fn register(registry: *colors.ColorRegistry) !void {
    _ = try registry.registerColor(headerForeground, .{
        .light = .{ .string = "#444444" },
        .dark = .{ .string = "#e7e7e7" },
        .hc_dark = .{ .string = "#ffffff" },
        .hc_light = .{ .string = "#292929" },
    }, null, "The foreground color for a section header or active title.", false);
    _ = try registry.registerColor(modifiedItemIndicator, .{
        .light = .{ .string = "#66AFE0" },
        .dark = .{ .string = "#0C7D9D" },
        .hc_dark = .{ .string = "#00497A" },
        .hc_light = .{ .string = "#66AFE0" },
    }, null, "The color of the modified setting indicator.", false);
    _ = try registry.registerColor(settingsTextInputBackground, null, .{ .string = "input.background" }, "Settings editor text input box background.", false);
    _ = try registry.registerColor(settingsTextInputForeground, null, .{ .string = "input.foreground" }, "Settings editor text input box foreground.", false);
    _ = try registry.registerColor(settingsNumberInputBackground, null, .{ .string = "input.background" }, "Settings editor number input box background.", false);
    _ = try registry.registerColor(settingsNumberInputForeground, null, .{ .string = "input.foreground" }, "Settings editor number input box foreground.", false);
    _ = try registry.registerColor(focusedRowBackground, .{ .light = focused, .dark = focused }, null, "The background color of a settings row when focused.", false);
    _ = try registry.registerColor(rowHoverBackground, .{ .light = hovered, .dark = hovered }, null, "The background color of a settings row when hovered.", false);
}
