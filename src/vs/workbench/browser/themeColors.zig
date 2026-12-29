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
const codicons = @import("../../base/common/codicons.zig").Codicon;

/// Terminal projection of IThemeService.onDidColorThemeChange. Consumers
/// replace borrowed colors synchronously before the previous palette is freed.
pub const ColorChanges = @import("../../base/common/event.zig").Emitter(?*const ThemeColors);

/// Quick Access and window overlays use the picker surface, including its
/// default when the active theme has no quickInput.background.
pub fn quickInputBackground(palette: ?*const ThemeColors) ui.Color {
    const Styles = @import("../../platform/quickinput/browser/quickInputList.zig").Styles;
    const fallback = (Styles{}).background;
    return if (palette) |colors| colors.colorOr("quickInput.background", fallback) else fallback;
}

/// The embedded window surrounds the editor card with a single surface.
/// Match the sidebar even before a workspace or editor is open.
pub fn windowBackground(palette: ?*const ThemeColors) ui.Color {
    const fallback = ui.Color{ .r = 30, .g = 30, .b = 33 };
    return if (palette) |colors| colors.colorOr("sideBar.background", fallback) else fallback;
}

/// Terminal codicon labels are strings. Rebuild them when the product
/// theme or glyph mode changes, even when the color palette is unchanged.
pub const IconChanges = @import("../../base/common/event.zig").Emitter(?icon_presentation.IIconPresenter);
pub const IconSource = struct {
    palette: *const ?*ThemeColors,
    changes: *IconChanges,

    pub fn bindIcons(self: IconSource, target: anytype) !@import("../../base/common/event.zig").SignalSubscription {
        const Listener = struct {
            fn changed(icons: ?icon_presentation.IIconPresenter, owner: @TypeOf(target)) !void {
                owner.setIconPresenter(icons);
            }
        };
        const subscription = try self.changes.listenDisposable(target, Listener.changed);
        if (self.palette.*) |colors| target.setIconPresenter(colors.icons);
        return subscription;
    }
};

/// Themable's initial read followed by synchronous onThemeChange.
pub fn bind(changes: *ColorChanges, current: ?*const ThemeColors, target: anytype) !@import("../../base/common/event.zig").SignalSubscription {
    const Listener = struct {
        fn changed(palette: ?*const ThemeColors, owner: @TypeOf(target)) !void {
            owner.setThemeColors(palette);
        }
    };
    const subscription = try changes.listenDisposable(target, Listener.changed);
    target.setThemeColors(current);
    return subscription;
}

/// Platform consumers receive IColorTheme without importing the workbench palette.
pub fn bindColorTheme(changes: *ColorChanges, current: ?*const ThemeColors, target: anytype) !@import("../../base/common/event.zig").SignalSubscription {
    const Listener = struct {
        fn changed(palette: ?*const ThemeColors, owner: @TypeOf(target)) !void {
            owner.setColorTheme(if (palette) |colors| colors.interface() else null);
        }
    };
    const subscription = try changes.listenDisposable(target, Listener.changed);
    try Listener.changed(current, target);
    return subscription;
}

/// Copy feedback retains the native scheduler supplied at attachment.
pub fn updateCopyFeedback(palette: ?*const ThemeColors, support: *ui.text_selection.CopySupport) !void {
    if (support.feedback) |*feedback| feedback.colors = ThemeColors.flashColors(palette);
    support.selection_background = ThemeColors.selectionBackground(palette);
}

pub fn treeTwistie(palette: ?*const ThemeColors, expanded: bool) []const u8 {
    return icon_presentation.disclosureGlyph(if (palette) |colors| colors.icons else null, expanded);
}

/// Terminal checkbox artwork for Markdown previews and the settings toggle,
/// resolved through the palette's icon presenter.
pub fn checkboxTheme(palette: ?*const ThemeColors) ui.Checkbox.Theme {
    const checked = icon_presentation.checkboxIcon(true);
    const unchecked = icon_presentation.checkboxIcon(false);
    return .{
        .checked = if (palette) |colors| colors.icon(checked) else checked.fallback,
        .unchecked = if (palette) |colors| colors.icon(unchecked) else unchecked.fallback,
    };
}

/// Shared ScrollableElement scrollbar style resolved from the theme roles in
/// `platform/theme/common/colors/miscColors.ts`. The track is transparent by
/// default (`scrollbar.background` defaults to null), and the slider uses the
/// background/hover/active colors from `scrollbars.css`.
pub const ScrollbarStyle = struct {
    track: ?ui.Color = null,
    thumb: ui.Color = ui.scroll_view.default_thumb_color,
    hover: ?ui.Color = null,
    active: ?ui.Color = null,
};

pub fn scrollbarStyle(palette: ?*const ThemeColors) ScrollbarStyle {
    const colors = palette orelse return .{};
    return .{
        .track = null,
        .thumb = colors.colorOr("scrollbarSlider.background", ui.scroll_view.default_thumb_color),
        .hover = colors.colorOr("scrollbarSlider.hoverBackground", ui.scroll_view.default_hover_color),
        .active = colors.colorOr("scrollbarSlider.activeBackground", ui.scroll_view.default_active_color),
    };
}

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

    pub fn flashFeedback(palette: ?*const ThemeColors, window: ?*@import("../../base/common/windowDispatch.zig").Queue) ?ui.SelectionFlash.Feedback {
        const queue = window orelse return null;
        return .{ .host = queue.selectionFlashHost() orelse return null, .colors = flashColors(palette) };
    }

    pub fn flashColors(palette: ?*const ThemeColors) ui.SelectionFlash.Colors {
        const defaults: ui.SelectionFlash.Colors = .{};
        const colors = palette orelse return defaults;
        return .{
            .background = colors.colorOr("editor.copyHighlightBackground", defaults.background),
            .foreground = colors.colorOr("editor.copyHighlightForeground", defaults.foreground),
        };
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

    /// Resolves `id` when the active theme defines it, compositing alpha over
    /// the theme background. Returns null for color ids the theme leaves
    /// unset, for surfaces that own their fallback.
    pub fn colorOptional(self: ThemeColors, id: []const u8) ?ui.Color {
        const raw = resolve(self.theme, id) orelse return null;
        return self.composite(raw);
    }

    /// Resolves `id`, falling back to an already-resolved color.
    pub fn colorOr(self: ThemeColors, id: []const u8, fallback: ui.Color) ui.Color {
        const raw = resolve(self.theme, id) orelse return fallback;
        return self.composite(raw);
    }

    pub fn selectionBackground(palette: ?*const ThemeColors) ?ui.Color {
        const colors = palette orelse return null;
        return colors.colorOr("editor.selectionBackground", (ui.text_selection.Paint{ .range = .{ .start = 0, .end = 0 } }).background);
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
        .get_raw_color = interfaceGetRawColor,
        .icon_presenter = interfaceIconPresenter,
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

    fn interfaceGetRawColor(context: *anyopaque, id: []const u8) ?base_color.Color {
        const self: *ThemeColors = @ptrCast(@alignCast(context));
        return self.rawColor(id);
    }

    fn interfaceIconPresenter(context: *anyopaque) ?icon_presentation.IIconPresenter {
        const self: *ThemeColors = @ptrCast(@alignCast(context));
        return self.icons;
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
        return @import("../../editor/common/editorTheme.zig").hoverTheme(if (palette) |colors| colors.interface() else null);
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

    /// Resolves `id` and composites its alpha over `background` instead of the
    /// theme background. Surfaces that paint their own background (such as the
    /// title bar's toolbar hover) blend against that surface.
    pub fn colorOver(self: ThemeColors, id: []const u8, fallback: [3]u8, background: ui.Color) ui.Color {
        const raw = resolve(self.theme, id) orelse return .{ .r = fallback[0], .g = fallback[1], .b = fallback[2] };
        return compositeOver(raw, background);
    }

    /// Resolved foreground for plain text in the editor area.
    pub fn text(self: ThemeColors) ui.Color {
        return self.foreground;
    }

    fn composite(self: ThemeColors, value: base_color.Color) ui.Color {
        return compositeOver(value, self.background);
    }
};

fn mix(background: u8, foreground: u8, alpha: f32) u8 {
    const blended = @as(f32, @floatFromInt(foreground)) * alpha +
        @as(f32, @floatFromInt(background)) * (1 - alpha);
    return @intFromFloat(@round(std.math.clamp(blended, 0, 255)));
}

fn compositeOver(value: base_color.Color, background: ui.Color) ui.Color {
    const alpha: f32 = @floatCast(value.a);
    if (alpha >= 0.999) return .{ .r = value.r, .g = value.g, .b = value.b };
    if (alpha <= 0.001) return background;
    return .{
        .r = mix(background.r, value.r, alpha),
        .g = mix(background.g, value.g, alpha),
        .b = mix(background.b, value.b, alpha),
    };
}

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
        .{ "titleBar.activeBackground", "#303030" },
        .{ "toolbar.hoverBackground", "#ffffff80" },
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

    // A translucent surface color composites over that surface, not over the
    // editor background.
    const title_background = palette.color("titleBar.activeBackground", .{ 0, 0, 0 });
    const hover_over_title = palette.colorOver("toolbar.hoverBackground", .{ 0, 0, 0 }, title_background);
    const hover_over_editor = palette.color("toolbar.hoverBackground", .{ 0, 0, 0 });
    try std.testing.expectEqual(@as(u8, 0x98), hover_over_title.r);
    try std.testing.expect(hover_over_editor.r < hover_over_title.r);
}
