// Port of src/vs/platform/theme/browser/defaultStyles.ts (defaultMenuStyles).
// The terminal resolves CSS variables to cell colors. The popup has no
// box shadow, selection outline or separate scrollbar paint layer.
const ui = @import("ui");
const IColorTheme = @import("../common/themeService.zig").IColorTheme;

fn color(theme: IColorTheme, id: []const u8, fallback: ui.Color) ui.Color {
    const value = theme.getColor(id, true) orelse return fallback;
    return .{ .r = value.r, .g = value.g, .b = value.b };
}

pub fn defaultMenuStyles(theme: ?IColorTheme) ui.ContextMenuTheme {
    var styles = ui.ContextMenuTheme{};
    const colors = theme orelse return styles;
    styles.background = color(colors, "menu.background", styles.background);
    styles.foreground = color(colors, "menu.foreground", styles.foreground);
    styles.border = color(colors, "menu.border", color(colors, "editorWidget.border", styles.border));
    styles.separator = color(colors, "menu.separatorBackground", styles.separator);
    styles.selection_background = color(colors, "list.hoverBackground", styles.selection_background);
    styles.selection_foreground = color(colors, "list.hoverForeground", styles.selection_foreground);
    styles.disabled = color(colors, "disabledForeground", styles.disabled);
    return styles;
}
