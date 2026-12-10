// Port of the portable subset of
// `src/vs/workbench/services/themes/common/themeConfiguration.ts`.
//
// Terminal adaptations: the static settings schemas are registered
// (`registerThemeConfigurationSchemas`), but the extension points that fill the
// color-theme enum values are not ported (the terminal registers themes
// explicitly, see `browser/workbenchThemeService.zig`). The `fontSize` ->
// `lineHeight` compatibility rewrite of `tokenColorCustomizations` is not
// applied; the stored value is returned unchanged. Selection writes keep the
// upstream target rules (`auto` resolves against the workspace and user
// values), but the JSONC writer in this port treats a `null` value as "remove
// the property"; theme settings whose schema allows `null` (the file-icon
// theme's `None`) are therefore written through an injected writer so the
// literal null survives.
const std = @import("std");
const Allocator = std.mem.Allocator;

const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const configuration_registry = @import("../../../../platform/configuration/common/configurationRegistry.zig");
const theme_mod = @import("../../../../platform/theme/common/theme.zig");
const window_mod = @import("../../../../platform/window/common/window.zig");
const workbench_theme_service = @import("../browser/workbenchThemeService.zig");
const host_color_scheme_service = @import("./hostColorSchemeService.zig");

const IConfigurationService = configuration.IConfigurationService;
const Value = configuration.Value;
const ConfigurationTarget = configuration.ConfigurationTarget;
const ColorScheme = theme_mod.ColorScheme;
const IColorScheme = window_mod.IColorScheme;
const IHostColorSchemeService = host_color_scheme_service.IHostColorSchemeService;
const ThemeSettings = workbench_theme_service.ThemeSettings;
const ThemeSettingDefaults = workbench_theme_service.ThemeSettingDefaults;
const ThemeSettingTarget = workbench_theme_service.ThemeSettingTarget;
const ConfigurationRegistry = configuration_registry.ConfigurationRegistry;
const PropertySchema = configuration_registry.PropertySchema;

/// Upstream tags every color-theme setting with this configuration tag.
pub const COLOR_THEME_CONFIGURATION_SETTINGS_TAG = "colorThemeConfiguration";

/// The default color theme for the terminal (upstream uses the light theme on
/// the web; the terminal is a desktop host).
pub fn defaultColorTheme() []const u8 {
    return ThemeSettingDefaults.COLOR_THEME_DARK;
}

/// Defaults for the color-theme settings. The terminal registers these as a
/// configuration defaults fragment (it has no settings editor to project the
/// full schema); `registerThemeConfigurationSchemas` remains available for
/// hosts that want the typed registry entries.
pub const defaults_json =
    \\{
    \\  "workbench": {
    \\    "colorTheme": "Dark 2026",
    \\    "iconMode": "nerd",
    \\    "iconTheme": "vs-seti",
    \\    "productIconTheme": "Default",
    \\    "preferredDarkColorTheme": "Dark 2026",
    \\    "preferredLightColorTheme": "Light 2026",
    \\    "preferredHighContrastColorTheme": "Default High Contrast",
    \\    "preferredHighContrastLightColorTheme": "Default High Contrast Light"
    \\  },
    \\  "window": { "autoDetectColorScheme": false, "autoDetectHighContrast": true }
    \\}
;

/// Port of the configuration-schema contribution of `themeConfiguration.ts`.
///
/// Terminal adaptation: the theme enum values that upstream fills from the
/// registered color, file-icon and product-icon theme registries are not
/// contributed (the terminal registers themes explicitly at runtime). The
/// settings, defaults and scopes match upstream so the configuration service
/// can read them.
pub fn registerThemeConfigurationSchemas(registry: *ConfigurationRegistry) !void {
    try registry.registerConfiguration("workbench", &.{
        .{
            .key = ThemeSettings.COLOR_THEME,
            .value_type = "string",
            .default = .{ .string = defaultColorTheme() },
        },
        .{
            .key = ThemeSettings.ICON_MODE,
            .value_type = "string",
            .default = .{ .string = "nerd" },
        },
        .{
            .key = ThemeSettings.FILE_ICON_THEME,
            .value_type = "string",
            .value_types = &.{ "string", "null" },
            .default = .{ .string = ThemeSettingDefaults.FILE_ICON_THEME },
        },
        .{
            .key = ThemeSettings.PRODUCT_ICON_THEME,
            .value_type = "string",
            .value_types = &.{ "string", "null" },
            .default = .{ .string = ThemeSettingDefaults.PRODUCT_ICON_THEME },
        },
        .{
            .key = ThemeSettings.PREFERRED_DARK_THEME,
            .value_type = "string",
            .default = .{ .string = ThemeSettingDefaults.COLOR_THEME_DARK },
        },
        .{
            .key = ThemeSettings.PREFERRED_LIGHT_THEME,
            .value_type = "string",
            .default = .{ .string = ThemeSettingDefaults.COLOR_THEME_LIGHT },
        },
        .{
            .key = ThemeSettings.PREFERRED_HC_DARK_THEME,
            .value_type = "string",
            .default = .{ .string = ThemeSettingDefaults.COLOR_THEME_HC_DARK },
        },
        .{
            .key = ThemeSettings.PREFERRED_HC_LIGHT_THEME,
            .value_type = "string",
            .default = .{ .string = ThemeSettingDefaults.COLOR_THEME_HC_LIGHT },
        },
        .{
            .key = ThemeSettings.COLOR_CUSTOMIZATIONS,
            .value_type = "object",
        },
        .{
            .key = ThemeSettings.DETECT_COLOR_SCHEME,
            .value_type = "boolean",
            .default = .{ .bool = false },
        },
        .{
            .key = ThemeSettings.DETECT_HC,
            .value_type = "boolean",
            .default = .{ .bool = true },
            .scope = .APPLICATION,
        },
    });

    try registry.registerConfiguration("editor", &.{
        .{
            .key = ThemeSettings.TOKEN_COLOR_CUSTOMIZATIONS,
            .value_type = "object",
        },
        .{
            .key = ThemeSettings.SEMANTIC_TOKEN_COLOR_CUSTOMIZATIONS,
            .value_type = "object",
        },
    });
}

/// Terminal adaptation for theme selection writes. The browser configuration
/// service writes `null` as a JSON value; this port's generic write path treats
/// `null` as "remove the property", so the theme owner injects a writer that
/// can preserve it for nullable theme settings.
pub const ValueWriter = struct {
    context: *anyopaque,
    write: *const fn (
        context: *anyopaque,
        key: []const u8,
        value: Value,
        target: ThemeSettingTarget,
    ) anyerror!void,
};

pub const ThemeConfiguration = struct {
    configuration_service: IConfigurationService,
    host_color_service: IHostColorSchemeService,
    writer: ?ValueWriter = null,

    pub fn init(
        configuration_service: IConfigurationService,
        host_color_service: IHostColorSchemeService,
    ) ThemeConfiguration {
        return .{
            .configuration_service = configuration_service,
            .host_color_service = host_color_service,
        };
    }

    pub fn getColorTheme(self: ThemeConfiguration) ?[]const u8 {
        return self.configuration_service.getString(self.getColorThemeSettingId());
    }

    pub fn getColorCustomizations(self: ThemeConfiguration) ?*const Value {
        return self.configuration_service.getValue(ThemeSettings.COLOR_CUSTOMIZATIONS);
    }

    pub fn getSemanticTokenColorCustomizations(self: ThemeConfiguration) ?*const Value {
        return self.configuration_service.getValue(ThemeSettings.SEMANTIC_TOKEN_COLOR_CUSTOMIZATIONS);
    }

    pub fn getPreferredColorScheme(self: ThemeConfiguration) ?ColorScheme {
        if (self.isDetectingHighContrast() and self.host_color_service.highContrast()) {
            return if (self.host_color_service.dark()) .HIGH_CONTRAST_DARK else .HIGH_CONTRAST_LIGHT;
        }
        if (self.isDetectingColorScheme()) {
            return if (self.host_color_service.dark()) .DARK else .LIGHT;
        }
        return null;
    }

    pub fn isDetectingHighContrast(self: ThemeConfiguration) bool {
        return self.configuration_service.getBool(ThemeSettings.DETECT_HC, false);
    }

    pub fn isDetectingColorScheme(self: ThemeConfiguration) bool {
        return self.configuration_service.getBool(ThemeSettings.DETECT_COLOR_SCHEME, false);
    }

    pub fn isPreferredColorSchemeChange(self: ThemeConfiguration, previous: IColorScheme) bool {
        const dark_changed = previous.dark != self.host_color_service.dark();
        if (self.isDetectingColorScheme() and dark_changed) {
            return true;
        }
        if (self.isDetectingHighContrast()) {
            return previous.highContrast != self.host_color_service.highContrast() or
                (self.host_color_service.highContrast() and dark_changed);
        }
        return false;
    }

    /// The setting id the active color theme is read from / written to.
    pub fn getColorThemeSettingId(self: ThemeConfiguration) []const u8 {
        const preferred_scheme = self.getPreferredColorScheme() orelse return ThemeSettings.COLOR_THEME;
        return switch (preferred_scheme) {
            .DARK => ThemeSettings.PREFERRED_DARK_THEME,
            .LIGHT => ThemeSettings.PREFERRED_LIGHT_THEME,
            .HIGH_CONTRAST_DARK => ThemeSettings.PREFERRED_HC_DARK_THEME,
            .HIGH_CONTRAST_LIGHT => ThemeSettings.PREFERRED_HC_LIGHT_THEME,
        };
    }

    /// Upstream `ThemeConfiguration.setColorTheme`.
    pub fn setColorTheme(self: ThemeConfiguration, settings_id: []const u8, target: ?ThemeSettingTarget) !void {
        return self.writeConfiguration(self.getColorThemeSettingId(), .{ .string = settings_id }, target);
    }

    /// Upstream `ThemeConfiguration.setFileIconTheme`; a null settings id
    /// writes the explicit JSON null that disables file icons.
    pub fn setFileIconTheme(self: ThemeConfiguration, settings_id: ?[]const u8, target: ?ThemeSettingTarget) !void {
        const value: Value = if (settings_id) |id| .{ .string = id } else .null;
        return self.writeConfiguration(ThemeSettings.FILE_ICON_THEME, value, target);
    }

    /// Upstream `ThemeConfiguration.setProductIconTheme`.
    pub fn setProductIconTheme(self: ThemeConfiguration, settings_id: []const u8, target: ?ThemeSettingTarget) !void {
        return self.writeConfiguration(ThemeSettings.PRODUCT_ICON_THEME, .{ .string = settings_id }, target);
    }

    fn writeConfiguration(self: ThemeConfiguration, key: []const u8, value: Value, target: ?ThemeSettingTarget) !void {
        const destination = target orelse return;
        if (destination == .preview) return;
        const resolved: ConfigurationTarget = switch (destination) {
            .auto => self.autoConfigurationTarget(key),
            .user => .USER,
            .workspace => .WORKSPACE,
            .preview => unreachable,
        };
        if (self.writer) |writer| {
            return writer.write(writer.context, key, value, switch (resolved) {
                .WORKSPACE => .workspace,
                else => .user,
            });
        }
        // Read-only/test configuration services have no explicit-null path;
        // the generic interface matches upstream for the color-theme writes.
        return self.configuration_service.updateResourceValue(key, value, .{}, resolved);
    }

    /// Upstream `findAutoConfigurationTarget` projected onto the terminal's
    /// user/workspace stores. The port has no current-resource folder target,
    /// so a workspace-folder-only value falls back to the user settings.
    fn autoConfigurationTarget(self: ThemeConfiguration, key: []const u8) ConfigurationTarget {
        const inspected = self.configuration_service.inspect(key, .{});
        if (inspected.workspace != null) return .WORKSPACE;
        return .USER;
    }
};
