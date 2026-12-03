//! Terminal palette bridge over the ported color-theme data.
//!
//! The `ui` library paints cells with direct `Style` values; VS Code paints
//! through CSS variables resolved from the active `ColorThemeData`. This module
//! resolves the color ids the terminal surfaces use and converts them to
//! `ui.Color`, compositing alpha over the theme's `editor.background` because
//! terminal cells have no alpha channel.
//!
//! Callers pass the palette their current literal as a fallback, so a theme
//! that does not define an id keeps the terminal's established look instead of
//! turning black. The fallback table is deliberately local to each surface;
//! the upstream color-id registrations for defaults are not ported yet.
const std = @import("std");
const ui = @import("ui");
const color_theme = @import("../services/themes/common/colorThemeData.zig");
const base_color = @import("../../base/common/color.zig");
const theme_service = @import("../../platform/theme/common/themeService.zig");
const icon_presentation = @import("../../platform/theme/common/iconPresentation.zig");

pub const ThemeColors = struct {
    theme: *color_theme.ColorThemeData,
    background: ui.Color,
    foreground: ui.Color,
    /// Terminal icon resolver. Null means plain presentation, which renders
    /// each control's fallback text (and keeps standalone tests unchanged).
    icons: ?icon_presentation.IIconPresenter = null,

    pub fn init(theme: *color_theme.ColorThemeData) ThemeColors {
        const background: ui.Color = if (resolve(theme, "editor.background")) |c|
            .{ .r = c.r, .g = c.g, .b = c.b }
        else
            .{ .r = 30, .g = 30, .b = 33 };
        const foreground: ui.Color = if (resolve(theme, "editor.foreground")) |c|
            .{ .r = c.r, .g = c.g, .b = c.b }
        else
            .{ .r = 204, .g = 204, .b = 204 };
        return .{ .theme = theme, .background = background, .foreground = foreground };
    }

    /// Returns a copy of this palette that resolves icons through `presenter`.
    pub fn withIcons(self: ThemeColors, presenter: icon_presentation.IIconPresenter) ThemeColors {
        var copy = self;
        copy.icons = presenter;
        return copy;
    }

    /// Resolves a contribution's icon for the cell renderer. A palette without
    /// a presenter is plain presentation.
    pub fn icon(self: ThemeColors, value: icon_presentation.Icon) []const u8 {
        const presenter = self.icons orelse return value.fallback;
        return presenter.resolveIcon(value);
    }

    /// Resolves `id`, falling back to the surface's current literal.
    pub fn color(self: ThemeColors, id: []const u8, fallback: [3]u8) ui.Color {
        const raw = resolve(self.theme, id) orelse return .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
        return self.composite(raw);
    }

    /// Resolves `id`, falling back to an already-resolved color.
    pub fn colorOr(self: ThemeColors, id: []const u8, fallback: ui.Color) ui.Color {
        const raw = resolve(self.theme, id) orelse return fallback;
        return self.composite(raw);
    }

    /// Adapter for editor views, which consume the platform color-theme
    /// contract instead of this workbench class.
    pub fn interface(self: *const ThemeColors) theme_service.IColorTheme {
        return .{
            .theme_type = self.theme.theme_type,
            .label = self.theme.label,
            .semanticHighlighting = self.theme.semantic_highlighting,
            .context = @constCast(self),
            .vtable = &vtable,
        };
    }

    /// Recovers the workbench palette at a host boundary after a
    /// platform-contract call. Returns null for a foreign implementation.
    pub fn fromInterface(theme: theme_service.IColorTheme) ?*const ThemeColors {
        if (theme.vtable != &vtable) return null;
        return @ptrCast(@alignCast(theme.context));
    }

    const vtable = theme_service.IColorTheme.VTable{
        .getColor = interfaceGetColor,
        .defines = interfaceDefines,
        .getTokenStyleMetadata = interfaceGetTokenStyleMetadata,
        .resolve_icon = interfaceResolveIcon,
    };

    fn interfaceGetColor(context: *anyopaque, id: []const u8, use_default: bool) ?base_color.Color {
        _ = use_default;
        const self: *ThemeColors = @ptrCast(@alignCast(context));
        const raw = self.rawColor(id) orelse return null;
        const composited = self.compositeColor(raw);
        return .{ .r = composited.r, .g = composited.g, .b = composited.b, .a = 1 };
    }

    fn interfaceDefines(context: *anyopaque, id: []const u8) bool {
        const self: *ThemeColors = @ptrCast(@alignCast(context));
        return self.rawColor(id) != null;
    }

    fn interfaceGetTokenStyleMetadata(context: *anyopaque, token_type: []const u8, modifiers: []const []const u8, model_language: []const u8) ?theme_service.ITokenStyle {
        const self: *ThemeColors = @ptrCast(@alignCast(context));
        return self.theme.getTokenStyleMetadata(token_type, modifiers, model_language);
    }

    fn interfaceResolveIcon(context: *anyopaque, value: icon_presentation.Icon) []const u8 {
        const self: *ThemeColors = @ptrCast(@alignCast(context));
        return self.icon(value);
    }

    /// Whether the active theme defines `id`.
    pub fn hasColor(self: ThemeColors, id: []const u8) bool {
        return resolve(self.theme, id) != null;
    }

    pub fn sashHoverBorder(self: ThemeColors) ui.Color {
        const fallback: [3]u8 = switch (self.theme.theme_type) {
            .DARK => .{ 0x00, 0x7f, 0xd4 },
            .LIGHT => .{ 0x00, 0x90, 0xf1 },
            .HIGH_CONTRAST_DARK => .{ 0xf3, 0x85, 0x18 },
            .HIGH_CONTRAST_LIGHT => .{ 0x00, 0x6b, 0xbd },
        };
        return self.colorOr("sash.hoverBorder", self.color("focusBorder", fallback));
    }

    pub fn hoverTheme(palette: ?*const ThemeColors) @import("../../base/browser/ui/hover/hoverWidget.zig").Theme {
        const colors = palette orelse return .{};
        return .{
            .background = colors.color("editorHoverWidget.background", .{ 37, 37, 38 }),
            .foreground = colors.color("editorHoverWidget.foreground", .{ 204, 204, 204 }),
            .border = colors.color("editorHoverWidget.border", .{ 69, 69, 69 }),
            .focused_border = colors.color("focusBorder", .{ 96, 130, 200 }),
            .scrollbar = colors.color("scrollbarSlider.background", .{ 90, 90, 90 }),
            .scrollbar_thumb = colors.color("scrollbarSlider.hoverBackground", .{ 160, 160, 160 }),
            .status_background = colors.colorOr("editorHoverWidget.statusBarBackground", colors.color("editorHoverWidget.background", .{ 37, 37, 38 })),
            .status_foreground = colors.color("editorHoverWidget.foreground", .{ 225, 225, 225 }),
            .status_action = colors.color("textLink.foreground", .{ 120, 180, 255 }),
            .status_disabled = colors.color("disabledForeground", .{ 225, 225, 225 }),
        };
    }

    pub fn inlayHintsTheme(palette: ?*const ThemeColors) @import("../../editor/contrib/inlayHints/browser/inlayHintsContribution.zig").Theme {
        const colors = palette orelse return .{};
        const foreground = colors.color("editorInlayHint.foreground", .{ 170, 170, 170 });
        const background = colors.color("editorInlayHint.background", .{ 48, 48, 48 });
        return .{ .foreground = foreground, .background = background, .type_foreground = colors.colorOr("editorInlayHint.typeForeground", foreground), .type_background = colors.colorOr("editorInlayHint.typeBackground", background), .parameter_foreground = colors.colorOr("editorInlayHint.parameterForeground", foreground), .parameter_background = colors.colorOr("editorInlayHint.parameterBackground", background) };
    }

    pub fn renameTheme(palette: ?*const ThemeColors) @import("../../editor/contrib/rename/browser/renameWidget_css.zig").Colors {
        const colors = palette orelse return .{};
        return .{ .background = colors.color("editorWidget.background", .{ 37, 37, 38 }), .foreground = colors.color("editorWidget.foreground", .{ 204, 204, 204 }), .input_background = colors.color("input.background", .{ 30, 30, 30 }), .input_foreground = colors.color("input.foreground", .{ 204, 204, 204 }), .border = colors.color("editorWidget.border", .{ 69, 69, 69 }) };
    }

    pub fn parameterHintsTheme(palette: ?*const ThemeColors) @import("../../editor/contrib/parameterHints/browser/parameterHints_css.zig").Colors {
        const colors = palette orelse return .{};
        const hover = hoverTheme(palette);
        return .{ .background = hover.background, .foreground = hover.foreground, .border = hover.border, .highlight = colors.color("editorHoverWidget.highlightForeground", .{ 75, 160, 230 }) };
    }

    pub fn lightBulbTheme(palette: ?*const ThemeColors) @import("../../editor/contrib/codeAction/browser/lightBulbWidget_css.zig").Colors {
        const colors = palette orelse return .{};
        const normal = colors.color("editorLightBulb.foreground", .{ 235, 200, 62 });
        return .{
            .normal = normal,
            .preferred = colors.colorOr("editorLightBulbAutoFix.foreground", normal),
            .ai = colors.colorOr("editorLightBulbAi.foreground", colors.colorOr("icon.foreground", colors.foreground)),
        };
    }

    pub fn messageTheme(palette: ?*const ThemeColors) @import("../../editor/contrib/message/browser/messageController_css.zig").Colors {
        const colors = palette orelse return .{};
        return .{
            .foreground = colors.color("editorHoverWidget.foreground", .{ 204, 204, 204 }),
            .background = colors.color("editorHoverWidget.background", .{ 37, 37, 38 }),
            .border = colors.color("inputValidation.infoBorder", .{ 0, 122, 204 }),
        };
    }

    /// Raw theme color, including its alpha. Surfaces that need to know
    /// whether a color was defined at all (for example the bracket-highlight
    /// pool, which skips transparent entries like upstream's `ColorProvider`)
    /// use this instead of `color`.
    pub fn rawColor(self: ThemeColors, id: []const u8) ?base_color.Color {
        return resolve(self.theme, id);
    }

    /// Composites an already-resolved color over the theme background.
    pub fn compositeColor(self: ThemeColors, value: base_color.Color) ui.Color {
        return self.composite(value);
    }

    /// Resolved foreground for plain text in the editor area.
    pub fn text(self: ThemeColors) ui.Color {
        return self.foreground;
    }

    pub fn paint(self: ThemeColors, id: []const u8, fallback: [3]u8) ui.cell.PaintStyle {
        return .{ .fg = ui.cell.packColor(self.color(id, fallback)) };
    }

    fn composite(self: ThemeColors, value: base_color.Color) ui.Color {
        const alpha: f32 = @floatCast(value.a);
        if (alpha >= 0.999) return .{ .r = value.r, .g = value.g, .b = value.b };
        if (alpha <= 0.001) return self.background;
        return .{
            .r = mix(self.background.r, value.r, alpha),
            .g = mix(self.background.g, value.g, alpha),
            .b = mix(self.background.b, value.b, alpha),
        };
    }

    fn mix(background: u8, foreground: u8, alpha: f32) u8 {
        const blended = @as(f32, @floatFromInt(foreground)) * alpha +
            @as(f32, @floatFromInt(background)) * (1 - alpha);
        return @intFromFloat(@round(std.math.clamp(blended, 0, 255)));
    }
};

fn resolve(theme: *color_theme.ColorThemeData, id: []const u8) ?base_color.Color {
    return theme.getColor(id, true);
}

test "ThemeColors: resolves theme colors, composits alpha and falls back" {
    const allocator = std.testing.allocator;
    const color_utils = @import("../../platform/theme/common/colorUtils.zig");
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const theme = try color_theme.ColorThemeData.createUnloadedTheme(allocator, &registry, "test", &.{
        .{ "editor.background", "#101010" },
        .{ "editor.foreground", "#e0e0e0" },
        .{ "editor.selectionBackground", "#ff000080" }, // #RRGGBBAA: half-transparent red
    });
    defer theme.deinit();

    const palette = ThemeColors.init(theme);
    try std.testing.expect(palette.hasColor("editor.background"));
    try std.testing.expect(!palette.hasColor("editor.findMatchBackground"));
    try std.testing.expectEqual(@as(u8, 0x10), palette.background.r);
    try std.testing.expectEqual(@as(u8, 0xe0), palette.foreground.g);

    const missing = palette.color("editor.findMatchBackground", .{ 1, 2, 3 });
    try std.testing.expectEqual(@as(u8, 1), missing.r);
    try std.testing.expectEqual(@as(u8, 2), missing.g);

    const selection = palette.color("editor.selectionBackground", .{ 0, 0, 0 });
    try std.testing.expect(selection.r > 0x80 and selection.g < 0x20);
}
