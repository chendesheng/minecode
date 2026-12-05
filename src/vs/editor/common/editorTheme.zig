const std = @import("std");
const themeService = @import("../../platform/theme/common/themeService.zig");
const IColorTheme = themeService.IColorTheme;
const ITokenStyle = themeService.ITokenStyle;
const Color = @import("../../base/common/color.zig").Color;
const ColorScheme = @import("../../platform/theme/common/theme.zig").ColorScheme;
const ui = @import("ui");

/// Terminal editor color lookups over the platform theme contract. A missing
/// id keeps the surface-local fallback, which upstream registers as a color
/// default instead.
pub fn resolveColor(theme: ?IColorTheme, id: []const u8, fallback: [3]u8) ui.Color {
    const resolved = if (theme) |value| value.getColor(id, false) else null;
    const value = resolved orelse return .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
    return .{ .r = value.r, .g = value.g, .b = value.b };
}

pub fn optionalColor(theme: IColorTheme, id: []const u8) ?ui.Color {
    const value = theme.getColor(id, false) orelse return null;
    return .{ .r = value.r, .g = value.g, .b = value.b };
}

pub fn resolveColorOr(theme: ?IColorTheme, id: []const u8, fallback: ui.Color) ui.Color {
    return resolveColor(theme, id, .{ fallback.r, fallback.g, fallback.b });
}

pub fn hoverTheme(theme: ?IColorTheme) @import("../../base/browser/ui/hover/hoverWidget.zig").Theme {
    if (theme == null) return .{};
    return .{
        .background = resolveColor(theme, "editorHoverWidget.background", .{ 37, 37, 38 }),
        .foreground = resolveColor(theme, "editorHoverWidget.foreground", .{ 204, 204, 204 }),
        .border = resolveColor(theme, "editorHoverWidget.border", .{ 69, 69, 69 }),
        .focused_border = resolveColor(theme, "focusBorder", .{ 96, 130, 200 }),
        .scrollbar = resolveColor(theme, "scrollbarSlider.background", .{ 90, 90, 90 }),
        .scrollbar_thumb = resolveColor(theme, "scrollbarSlider.hoverBackground", .{ 160, 160, 160 }),
        .status_background = resolveColorOr(theme, "editorHoverWidget.statusBarBackground", resolveColor(theme, "editorHoverWidget.background", .{ 37, 37, 38 })),
        .status_foreground = resolveColor(theme, "editorHoverWidget.foreground", .{ 225, 225, 225 }),
        .status_action = resolveColor(theme, "textLink.foreground", .{ 120, 180, 255 }),
        .status_disabled = resolveColor(theme, "disabledForeground", .{ 225, 225, 225 }),
    };
}

pub fn resolveForeground(theme: ?IColorTheme) ui.Color {
    return resolveColor(theme, "editor.foreground", .{ 204, 204, 204 });
}

pub fn resolveBackground(theme: ?IColorTheme) ui.Color {
    return resolveColor(theme, "editor.background", .{ 30, 30, 33 });
}

pub const EditorTheme = struct {
    _theme: IColorTheme,

    pub fn init(theme: IColorTheme) EditorTheme {
        return .{ ._theme = theme };
    }

    pub fn getType(self: *const EditorTheme) ColorScheme {
        return self._theme.theme_type;
    }

    pub fn value(self: *const EditorTheme) *const IColorTheme {
        return &self._theme;
    }

    pub fn update(self: *EditorTheme, theme: IColorTheme) void {
        self._theme = theme;
    }

    pub fn getColor(self: *const EditorTheme, color: []const u8) ?Color {
        return self._theme.getColor(color, true);
    }
};

test "editorTheme: updates and delegates to the color theme" {
    const TestTheme = struct {
        fn getColor(context: *anyopaque, color: []const u8, useDefault: bool) ?Color {
            _ = context;
            _ = useDefault;
            if (std.mem.eql(u8, color, "foreground")) {
                return .{ .r = 10, .g = 20, .b = 30, .a = 1 };
            }
            return null;
        }

        fn defines(context: *anyopaque, color: []const u8) bool {
            _ = context;
            return std.mem.eql(u8, color, "foreground");
        }

        fn getTokenStyleMetadata(
            context: *anyopaque,
            token_type: []const u8,
            modifiers: []const []const u8,
            modelLanguage: []const u8,
        ) ?ITokenStyle {
            _ = context;
            _ = token_type;
            _ = modifiers;
            _ = modelLanguage;
            return null;
        }

        const vtable = IColorTheme.VTable{
            .getColor = getColor,
            .defines = defines,
            .getTokenStyleMetadata = getTokenStyleMetadata,
        };
    };

    var context: u8 = 0;
    const dark = IColorTheme.init(.DARK, "Dark", &context, &TestTheme.vtable);
    var theme = EditorTheme.init(dark);

    try std.testing.expectEqual(ColorScheme.DARK, theme.getType());
    const color = theme.getColor("foreground").?;
    try std.testing.expectEqual(@as(u8, 10), color.r);

    const light = IColorTheme.init(.LIGHT, "Light", &context, &TestTheme.vtable);
    theme.update(light);
    try std.testing.expectEqual(ColorScheme.LIGHT, theme.getType());
    try std.testing.expectEqualStrings("Light", theme.value().label);
    try std.testing.expect(theme.getColor("missing") == null);
}
