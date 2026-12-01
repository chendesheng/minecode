// Port of `src/vs/workbench/contrib/extensions/browser/extensionsList.ts`.
// The shared row data (extension codicon, pre-release bookmark glyph and
// theme colors) is consumed by the DOM template in `extensionsViews.zig`.
// The terminal row is three cells high for name/version, description and
// publisher/status/action; gallery install counts are shown when available.
// The generic extension codicon substitutes for per-extension icon assets; the
// pre-release bookmark occupies the cell below the icon rather than overlaying
// it. Browser hovers and full action bar styling are unported.
const std = @import("std");
const ui = @import("ui");
const theme_colors_mod = @import("../../../browser/themeColors.zig");

/// Codicon `extensions` (EAE6), available in the Nerd Font the terminal uses.
pub const extension_glyph: u21 = 0xEAE6;

pub const Colors = struct {
    background: ui.Color,
    foreground: ui.Color,
    dim: ui.Color,
    disabled: ui.Color,
    hover: ui.Color,
    active_selection: ui.Color,
    inactive_selection: ui.Color,
    selection_foreground: ui.Color,
    input_background: ui.Color,
    input_foreground: ui.Color,
    input_placeholder: ui.Color,
    icon_foreground: ui.Color,
    pre_release_foreground: ui.Color,
};

pub const ThemeGetter = struct {
    context: *anyopaque,
    get: *const fn (context: *anyopaque) ?*const theme_colors_mod.ThemeColors,

    pub fn palette(self: ThemeGetter) ?*const theme_colors_mod.ThemeColors {
        return self.get(self.context);
    }
};

pub fn colors(theme: ?*const theme_colors_mod.ThemeColors) Colors {
    var result = Colors{
        .background = .{ .r = 30, .g = 30, .b = 33 },
        .foreground = .{ .r = 190, .g = 190, .b = 190 },
        .dim = .{ .r = 150, .g = 150, .b = 150 },
        .disabled = .{ .r = 120, .g = 120, .b = 120 },
        .hover = .{ .r = 42, .g = 45, .b = 46 },
        .active_selection = .{ .r = 4, .g = 57, .b = 94 },
        .inactive_selection = .{ .r = 55, .g = 55, .b = 61 },
        .selection_foreground = .{ .r = 255, .g = 255, .b = 255 },
        .input_background = .{ .r = 60, .g = 60, .b = 60 },
        .input_foreground = .{ .r = 204, .g = 204, .b = 204 },
        .input_placeholder = .{ .r = 150, .g = 150, .b = 150 },
        .icon_foreground = .{ .r = 197, .g = 197, .b = 197 },
        .pre_release_foreground = .{ .r = 0x1d, .g = 0x92, .b = 0x71 },
    };
    if (theme) |palette| {
        result.background = palette.colorOr("sideBar.background", result.background);
        result.foreground = palette.colorOr("sideBar.foreground", result.foreground);
        result.dim = palette.colorOr("descriptionForeground", result.dim);
        result.disabled = palette.colorOr("disabledForeground", result.disabled);
        result.hover = palette.colorOr("list.hoverBackground", result.hover);
        result.active_selection = palette.colorOr("list.activeSelectionBackground", result.active_selection);
        result.inactive_selection = palette.colorOr("list.inactiveSelectionBackground", result.inactive_selection);
        result.selection_foreground = palette.colorOr("list.activeSelectionForeground", result.selection_foreground);
        result.input_background = palette.colorOr("input.background", result.input_background);
        result.input_foreground = palette.colorOr("input.foreground", result.input_foreground);
        result.input_placeholder = palette.colorOr("input.placeholderForeground", result.input_placeholder);
        result.icon_foreground = palette.colorOr("icon.foreground", result.icon_foreground);
        result.pre_release_foreground = palette.colorOr("extensionIcon.preReleaseForeground", result.pre_release_foreground);
    }
    return result;
}

pub const RowActions = struct {
    update_available: bool = false,
    restart_required: bool = false,
};
