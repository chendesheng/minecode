// Port of `src/vs/workbench/services/themes/test/common/workbenchThemeService.test.ts`.
//
// Terminal adaptation: the browser test's `TestConfigurationService` is
// replaced by a small in-memory service exposing the ported
// `IConfigurationService` interface; `TestHostColorSchemeService` keeps the
// mutable `dark`/`highContrast` fields the upstream test drives.
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const configuration = @import("../../../../../platform/configuration/common/configuration.zig");
const configuration_registry = @import("../../../../../platform/configuration/common/configurationRegistry.zig");
const theme_mod = @import("../../../../../platform/theme/common/theme.zig");
const workbench_theme_service = @import("../../browser/workbenchThemeService.zig");
const host_color_scheme_service = @import("../../common/hostColorSchemeService.zig");
const theme_configuration = @import("../../common/themeConfiguration.zig");
const color_utils = @import("../../../../../platform/theme/common/colorUtils.zig");
const extensions_registry = @import("../../../extensions/common/extensionsRegistry.zig");

const IConfigurationService = configuration.IConfigurationService;
const Value = configuration.Value;
const IHostColorSchemeService = host_color_scheme_service.IHostColorSchemeService;
const ThemeConfiguration = theme_configuration.ThemeConfiguration;
const ThemeSettings = workbench_theme_service.ThemeSettings;
const ThemeSettingDefaults = workbench_theme_service.ThemeSettingDefaults;
const ThemeSettingTarget = workbench_theme_service.ThemeSettingTarget;
const ConfigurationScope = configuration.ConfigurationScope;

const TestHostColorSchemeService = struct {
    dark: bool = false,
    high_contrast: bool = false,

    fn isDark(context: *anyopaque) bool {
        return @as(*TestHostColorSchemeService, @ptrCast(@alignCast(context))).dark;
    }

    fn isHighContrast(context: *anyopaque) bool {
        return @as(*TestHostColorSchemeService, @ptrCast(@alignCast(context))).high_contrast;
    }

    fn interface(self: *TestHostColorSchemeService) IHostColorSchemeService {
        return .{
            .context = self,
            .is_dark = isDark,
            .is_high_contrast = isHighContrast,
        };
    }
};

const TestConfigurationService = struct {
    allocator: Allocator,
    values: std.StringHashMap(*Value),
    workspace_values: std.StringHashMap(*Value),
    writes: std.ArrayList(WriteRecord) = .empty,

    const WriteRecord = struct {
        key: []u8,
        value: Value,
        target: ThemeSettingTarget,
    };

    fn init(allocator: Allocator) TestConfigurationService {
        return .{
            .allocator = allocator,
            .values = std.StringHashMap(*Value).init(allocator),
            .workspace_values = std.StringHashMap(*Value).init(allocator),
        };
    }

    fn deinit(self: *TestConfigurationService) void {
        for ([_]*std.StringHashMap(*Value){ &self.values, &self.workspace_values }) |map| {
            var iterator = map.valueIterator();
            while (iterator.next()) |value| self.allocator.destroy(value.*);
            map.deinit();
        }
        for (self.writes.items) |record| self.allocator.free(record.key);
        self.writes.deinit(self.allocator);
    }

    fn setString(self: *TestConfigurationService, key: []const u8, value: []const u8) !void {
        try setStringIn(&self.values, self.allocator, key, value);
    }

    fn setWorkspaceString(self: *TestConfigurationService, key: []const u8, value: []const u8) !void {
        try setStringIn(&self.workspace_values, self.allocator, key, value);
    }

    fn setStringIn(map: *std.StringHashMap(*Value), allocator: Allocator, key: []const u8, value: []const u8) !void {
        if (map.get(key)) |existing| {
            existing.* = .{ .string = value };
            return;
        }
        const stored = try allocator.create(Value);
        stored.* = .{ .string = value };
        try map.put(key, stored);
    }

    fn setBool(self: *TestConfigurationService, key: []const u8, value: bool) !void {
        if (self.values.get(key)) |existing| {
            existing.* = .{ .bool = value };
            return;
        }
        const stored = try self.allocator.create(Value);
        stored.* = .{ .bool = value };
        try self.values.put(key, stored);
    }

    fn getValue(context: *anyopaque, key: []const u8) ?*const Value {
        const self: *TestConfigurationService = @ptrCast(@alignCast(context));
        return self.values.get(key);
    }

    fn inspect(context: *anyopaque, key: []const u8, _: configuration.Overrides) configuration.ConfigurationValue {
        const self: *TestConfigurationService = @ptrCast(@alignCast(context));
        return .{ .user = self.values.get(key), .workspace = self.workspace_values.get(key) };
    }

    fn recordWrite(context: *anyopaque, key: []const u8, value: Value, target: ThemeSettingTarget) anyerror!void {
        const self: *TestConfigurationService = @ptrCast(@alignCast(context));
        const key_copy = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(key_copy);
        try self.writes.append(self.allocator, .{ .key = key_copy, .value = value, .target = target });
    }

    fn writer(self: *TestConfigurationService) theme_configuration.ValueWriter {
        return .{ .context = self, .write = recordWrite };
    }

    fn interface(self: *TestConfigurationService) IConfigurationService {
        return .{ .context = self, .get_value = getValue, .inspect_fn = inspect };
    }
};

test "migrateThemeSettingsId: migrates Default-prefixed theme ids" {
    const expected = [_][]const u8{ "Dark Modern", "Light Modern", "Dark+", "Light+" };
    const input = [_][]const u8{ "Default Dark Modern", "Default Light Modern", "Default Dark+", "Default Light+" };
    for (input, expected) |settings_id, expected_id| {
        try testing.expectEqualStrings(expected_id, workbench_theme_service.migrateThemeSettingsId(settings_id));
    }
}

test "migrateThemeSettingsId: migrates Experimental theme ids to VS Code themes" {
    const expected = [_][]const u8{
        workbench_theme_service.ThemeSettingDefaults.COLOR_THEME_DARK,
        workbench_theme_service.ThemeSettingDefaults.COLOR_THEME_LIGHT,
        workbench_theme_service.ThemeSettingDefaults.COLOR_THEME_DARK,
        workbench_theme_service.ThemeSettingDefaults.COLOR_THEME_LIGHT,
    };
    const input = [_][]const u8{ "Experimental Dark", "Experimental Light", "VS Code Dark", "VS Code Light" };
    for (input, expected) |settings_id, expected_id| {
        try testing.expectEqualStrings(expected_id, workbench_theme_service.migrateThemeSettingsId(settings_id));
    }
}

test "migrateThemeSettingsId: returns unknown ids unchanged" {
    const ids = [_][]const u8{ "Dark Modern", "Dark 2026", "Some Custom Theme", "" };
    for (ids) |settings_id| {
        try testing.expectEqualStrings(settings_id, workbench_theme_service.migrateThemeSettingsId(settings_id));
    }
}

test "ThemeConfiguration: restores only for preferred color scheme changes" {
    var configuration_service = TestConfigurationService.init(testing.allocator);
    defer configuration_service.deinit();
    try configuration_service.setBool(ThemeSettings.DETECT_COLOR_SCHEME, false);
    try configuration_service.setBool(ThemeSettings.DETECT_HC, true);

    var host_color_service = TestHostColorSchemeService{};
    const configuration_model = ThemeConfiguration.init(
        configuration_service.interface(),
        host_color_service.interface(),
    );

    var results: [5]bool = undefined;
    host_color_service.dark = true;
    results[0] = configuration_model.isPreferredColorSchemeChange(.{ .dark = false, .highContrast = false });
    host_color_service.high_contrast = true;
    results[1] = configuration_model.isPreferredColorSchemeChange(.{ .dark = true, .highContrast = false });
    host_color_service.dark = false;
    results[2] = configuration_model.isPreferredColorSchemeChange(.{ .dark = true, .highContrast = true });
    host_color_service.high_contrast = false;
    results[3] = configuration_model.isPreferredColorSchemeChange(.{ .dark = false, .highContrast = true });

    try configuration_service.setBool(ThemeSettings.DETECT_COLOR_SCHEME, true);
    host_color_service.dark = true;
    results[4] = configuration_model.isPreferredColorSchemeChange(.{ .dark = false, .highContrast = false });

    try testing.expectEqual([5]bool{ false, true, true, true, true }, results);
}

test "ThemeConfiguration: registers the theme settings with upstream defaults" {
    var registry = try configuration_registry.ConfigurationRegistry.init(testing.allocator);
    defer registry.deinit();
    try theme_configuration.registerThemeConfigurationSchemas(registry);

    const properties = registry.getConfigurationProperties();

    const color_theme = properties.get(ThemeSettings.COLOR_THEME).?;
    try testing.expectEqualStrings("string", color_theme.value_type);
    try testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_DARK, color_theme.default.string);

    try testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_DARK, properties.get(ThemeSettings.PREFERRED_DARK_THEME).?.default.string);
    try testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_LIGHT, properties.get(ThemeSettings.PREFERRED_LIGHT_THEME).?.default.string);
    try testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_HC_DARK, properties.get(ThemeSettings.PREFERRED_HC_DARK_THEME).?.default.string);
    try testing.expectEqualStrings(ThemeSettingDefaults.COLOR_THEME_HC_LIGHT, properties.get(ThemeSettings.PREFERRED_HC_LIGHT_THEME).?.default.string);

    try testing.expectEqualStrings(ThemeSettingDefaults.FILE_ICON_THEME, properties.get(ThemeSettings.FILE_ICON_THEME).?.default.string);
    try testing.expectEqualStrings("string", properties.get(ThemeSettings.FILE_ICON_THEME).?.value_type);
    try testing.expectEqualStrings(ThemeSettingDefaults.PRODUCT_ICON_THEME, properties.get(ThemeSettings.PRODUCT_ICON_THEME).?.default.string);
    try testing.expectEqualStrings("string", properties.get(ThemeSettings.PRODUCT_ICON_THEME).?.value_type);

    try testing.expect(properties.get(ThemeSettings.COLOR_CUSTOMIZATIONS).?.default == .object);
    try testing.expect(!properties.get(ThemeSettings.DETECT_COLOR_SCHEME).?.default.bool);
    try testing.expect(properties.get(ThemeSettings.DETECT_HC).?.default.bool);
    try testing.expectEqual(ConfigurationScope.APPLICATION, properties.get(ThemeSettings.DETECT_HC).?.scope);
    try testing.expectEqual(ConfigurationScope.WINDOW, properties.get(ThemeSettings.COLOR_THEME).?.scope);

    // The token customizations live in the editor configuration node.
    try testing.expect(properties.contains(ThemeSettings.TOKEN_COLOR_CUSTOMIZATIONS));
    try testing.expect(properties.contains(ThemeSettings.SEMANTIC_TOKEN_COLOR_CUSTOMIZATIONS));
    try testing.expect(properties.get(ThemeSettings.TOKEN_COLOR_CUSTOMIZATIONS).?.default == .object);
}

test "ThemeConfiguration: resolves the preferred color scheme and setting id" {
    var configuration_service = TestConfigurationService.init(testing.allocator);
    defer configuration_service.deinit();
    try configuration_service.setBool(ThemeSettings.DETECT_COLOR_SCHEME, false);
    try configuration_service.setBool(ThemeSettings.DETECT_HC, false);
    var host_color_service = TestHostColorSchemeService{ .dark = true };
    const theme_config = ThemeConfiguration.init(
        configuration_service.interface(),
        host_color_service.interface(),
    );

    try testing.expect(theme_config.getPreferredColorScheme() == null);
    try testing.expectEqualStrings(ThemeSettings.COLOR_THEME, theme_config.getColorThemeSettingId());

    try configuration_service.setBool(ThemeSettings.DETECT_COLOR_SCHEME, true);
    try testing.expectEqual(theme_mod.ColorScheme.DARK, theme_config.getPreferredColorScheme().?);
    try testing.expectEqualStrings(ThemeSettings.PREFERRED_DARK_THEME, theme_config.getColorThemeSettingId());

    try configuration_service.setBool(ThemeSettings.DETECT_HC, true);
    host_color_service.high_contrast = true;
    try testing.expectEqual(theme_mod.ColorScheme.HIGH_CONTRAST_DARK, theme_config.getPreferredColorScheme().?);
    try testing.expectEqualStrings(ThemeSettings.PREFERRED_HC_DARK_THEME, theme_config.getColorThemeSettingId());

    host_color_service.dark = false;
    try testing.expectEqual(theme_mod.ColorScheme.HIGH_CONTRAST_LIGHT, theme_config.getPreferredColorScheme().?);
    try testing.expectEqualStrings(ThemeSettings.PREFERRED_HC_LIGHT_THEME, theme_config.getColorThemeSettingId());

    try configuration_service.setBool(ThemeSettings.DETECT_HC, false);
    host_color_service.high_contrast = false;
    try testing.expectEqual(theme_mod.ColorScheme.LIGHT, theme_config.getPreferredColorScheme().?);
    try testing.expectEqualStrings(ThemeSettings.PREFERRED_LIGHT_THEME, theme_config.getColorThemeSettingId());
}

test "ThemeConfiguration: reads the color theme from the active preferred setting" {
    var configuration_service = TestConfigurationService.init(testing.allocator);
    defer configuration_service.deinit();
    try configuration_service.setBool(ThemeSettings.DETECT_COLOR_SCHEME, true);
    try configuration_service.setString(ThemeSettings.PREFERRED_DARK_THEME, "My Dark Theme");
    var host_color_service = TestHostColorSchemeService{ .dark = true };
    const theme_config = ThemeConfiguration.init(
        configuration_service.interface(),
        host_color_service.interface(),
    );

    try testing.expectEqualStrings("My Dark Theme", theme_config.getColorTheme().?);
}

test "ThemeConfiguration: writes theme selections with upstream targets" {
    var configuration_service = TestConfigurationService.init(testing.allocator);
    defer configuration_service.deinit();
    try configuration_service.setBool(ThemeSettings.DETECT_COLOR_SCHEME, false);
    try configuration_service.setBool(ThemeSettings.DETECT_HC, false);
    var host_color_service = TestHostColorSchemeService{ .dark = true };
    var theme_config = ThemeConfiguration.init(configuration_service.interface(), host_color_service.interface());
    theme_config.writer = configuration_service.writer();

    try theme_config.setColorTheme("My Dark Theme", null);
    try theme_config.setColorTheme("My Dark Theme", .preview);
    try testing.expectEqual(@as(usize, 0), configuration_service.writes.items.len);

    try theme_config.setColorTheme("My Dark Theme", .auto);
    try testing.expectEqual(@as(usize, 1), configuration_service.writes.items.len);
    try testing.expectEqualStrings(ThemeSettings.COLOR_THEME, configuration_service.writes.items[0].key);
    try testing.expectEqual(ThemeSettingTarget.user, configuration_service.writes.items[0].target);
    try testing.expectEqualStrings("My Dark Theme", configuration_service.writes.items[0].value.string);

    // An existing workspace value makes the auto target the workspace setting.
    try configuration_service.setWorkspaceString(ThemeSettings.COLOR_THEME, "Workspace Theme");
    try theme_config.setColorTheme("My Dark Theme", .auto);
    try testing.expectEqual(@as(usize, 2), configuration_service.writes.items.len);
    try testing.expectEqual(ThemeSettingTarget.workspace, configuration_service.writes.items[1].target);

    // With system color mode detection the write goes to the preferred setting.
    try configuration_service.setBool(ThemeSettings.DETECT_COLOR_SCHEME, true);
    try theme_config.setColorTheme("Another Theme", .auto);
    try testing.expectEqual(@as(usize, 3), configuration_service.writes.items.len);
    try testing.expectEqualStrings(ThemeSettings.PREFERRED_DARK_THEME, configuration_service.writes.items[2].key);
    try testing.expectEqual(ThemeSettingTarget.user, configuration_service.writes.items[2].target);
}

test "ThemeConfiguration: file icon theme None writes an explicit null" {
    var configuration_service = TestConfigurationService.init(testing.allocator);
    defer configuration_service.deinit();
    var host_color_service = TestHostColorSchemeService{};
    var theme_config = ThemeConfiguration.init(configuration_service.interface(), host_color_service.interface());
    theme_config.writer = configuration_service.writer();

    try theme_config.setFileIconTheme(null, .auto);
    try testing.expectEqual(@as(usize, 1), configuration_service.writes.items.len);
    try testing.expectEqualStrings(ThemeSettings.FILE_ICON_THEME, configuration_service.writes.items[0].key);
    try testing.expect(configuration_service.writes.items[0].value == .null);

    try theme_config.setFileIconTheme("vs-seti", .auto);
    try testing.expectEqualStrings("vs-seti", configuration_service.writes.items[1].value.string);

    try theme_config.setFileIconTheme("vs-seti", .preview);
    try testing.expectEqual(@as(usize, 2), configuration_service.writes.items.len);
}

test "ThemeConfiguration: default product icon theme write" {
    var configuration_service = TestConfigurationService.init(testing.allocator);
    defer configuration_service.deinit();
    var host_color_service = TestHostColorSchemeService{};
    var theme_config = ThemeConfiguration.init(configuration_service.interface(), host_color_service.interface());
    theme_config.writer = configuration_service.writer();

    try theme_config.setProductIconTheme(ThemeSettingDefaults.PRODUCT_ICON_THEME, .auto);
    try testing.expectEqual(@as(usize, 1), configuration_service.writes.items.len);
    try testing.expectEqualStrings(ThemeSettings.PRODUCT_ICON_THEME, configuration_service.writes.items[0].key);
    try testing.expectEqualStrings(ThemeSettingDefaults.PRODUCT_ICON_THEME, configuration_service.writes.items[0].value.string);
}

test "ThemeService: lists theme metadata and skips path-less fallbacks" {
    const allocator = std.testing.allocator;
    var registry = color_utils.ColorRegistry.init(allocator);
    defer registry.deinit();
    const service = try workbench_theme_service.ThemeService.init(allocator, std.testing.io, &registry, null);
    defer service.deinit();

    try service.registerThemeFile("Alpha", "Alpha Theme", .DARK, "/themes", "alpha.json", "Alpha description", "example.themes");
    try service.registerThemeFile("Beta", "Beta Theme", .LIGHT, "/themes", "beta.json", "", null);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const themes = try service.getColorThemes(arena.allocator());
    try testing.expectEqual(@as(usize, 2), themes.len);
    var found_alpha = false;
    for (themes) |theme| {
        try testing.expect(!std.mem.eql(u8, theme.id, "vs-dark"));
        if (!std.mem.eql(u8, theme.id, "Alpha")) continue;
        found_alpha = true;
        try testing.expectEqualStrings("Alpha Theme", theme.label);
        try testing.expectEqualStrings("Alpha description", theme.description);
        try testing.expectEqualStrings("example.themes", theme.extension_id.?);
        try testing.expectEqual(theme_mod.ColorScheme.DARK, theme.theme_type);
    }
    try testing.expect(found_alpha);
}

test "ThemeService: file icon themes dedupe by id with the last registration winning" {
    const allocator = std.testing.allocator;
    const catalog_arena = std.heap.ArenaAllocator.init(allocator);
    var catalog = extensions_registry.Registry{
        .allocator = allocator,
        .arena = catalog_arena,
        .extensions = &.{},
        .languages = &.{},
        .grammars = &.{},
        .themes = &.{},
        .icon_themes = &.{
            .{ .id = "zeta-icons", .label = "Zeta Icons", .extension_id = "example.old" },
            .{ .id = "alpha-icons", .label = "Alpha Icons" },
            .{ .id = "zeta-icons", .label = "Zeta Icons Replaced", .extension_id = "example.icons" },
        },
        .snippets = &.{},
    };
    defer catalog.deinit();

    var color_registry = color_utils.ColorRegistry.init(allocator);
    defer color_registry.deinit();
    const service = try workbench_theme_service.ThemeService.init(allocator, std.testing.io, &color_registry, null);
    defer service.deinit();
    service.setFileIconThemeRegistry(&catalog);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const themes = try service.getFileIconThemes(arena.allocator());
    try testing.expectEqual(@as(usize, 2), themes.len);
    var found_zeta = false;
    var found_alpha = false;
    for (themes) |theme| {
        if (std.mem.eql(u8, theme.id, "zeta-icons")) {
            found_zeta = true;
            try testing.expectEqualStrings("Zeta Icons Replaced", theme.label);
            try testing.expectEqualStrings("example.icons", theme.extension_id.?);
        } else if (std.mem.eql(u8, theme.id, "alpha-icons")) {
            found_alpha = true;
            try testing.expectEqualStrings("Alpha Icons", theme.label);
        }
    }
    try testing.expect(found_zeta and found_alpha);
}
