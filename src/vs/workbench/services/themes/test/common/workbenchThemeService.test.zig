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

const Io = std.Io;
const ui = @import("ui");
const file_icon = @import("../../browser/fileIconThemeData.zig");
const time_compat = @import("../../../../../base/common/timeCompat.zig");
const seedFile = window_fixture.seedFile;
const window_fixture = @import("../../../../test/browser/workbenchTestServices.zig");

pub fn MountedTests(comptime Desktop: type, comptime createView: anytype) type {
    const TestWindow = window_fixture.TestWindow(Desktop.TerminalWorkbench, createView);
    const Workbench = Desktop.TerminalWorkbench;
    return struct {
        test "Workbench: color theme settings load a registered theme palette" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();

            var theme_file = try tmp.dir.createFile(io, "theme.json", .{});
            try theme_file.writeStreamingAll(io,
                \\{ "colors": { "editor.background": "#ffffff", "editor.foreground": "#101010", "statusBar.background": "#eeeeee" } }
            );
            theme_file.close(io);
            var settings_file = try tmp.dir.createFile(io, "settings.json", .{});
            try settings_file.writeStreamingAll(io,
                \\{ "workbench.colorTheme": "Test Theme", "workbench.iconTheme": null }
            );
            settings_file.close(io);

            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &buffer);
            const root = try allocator.dupe(u8, buffer[0..root_len]);
            defer allocator.free(root);
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.init(allocator, io, &.{}, 60, 12);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.theme_controller.registerThemeSources(&.{
                .{
                    .root = root,
                    .id = "Test Theme",
                    .settings_id = "Test Theme",
                    .label = "Test Theme",
                    .ui_theme = "vs",
                    .path = "theme.json",
                },
            });
            try workbench.setUserSettingsPaths(&.{settings_path});
            workbench.theme_controller.applyThemeSettings();

            const service = workbench.theme_controller.theme_service.?;
            const theme = @import("../../../../../platform/theme/common/themeService.zig");
            const api = try workbench.instantiation.invokeFunction(struct {
                fn resolve(accessor: @import("../../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor) !*theme.IThemeService {
                    return accessor.get(theme.theme_service_id);
                }
            }.resolve, .{});
            try std.testing.expectEqual(@as(*anyopaque, service), api.context);
            try std.testing.expectEqual(&service.onDidColorThemeChange, api.on_did_color_theme_change);
            try std.testing.expectEqualStrings("Test Theme", service.getActiveThemeId());
            try std.testing.expect(service.getFileIconTheme().disabled);
            var changes: usize = 0;
            const listener = try service.onDidFileIconThemeChange.listen(&changes, struct {
                fn changed(data: file_icon.FileIconThemeData, count: *usize) !void {
                    try std.testing.expect(!data.disabled);
                    count.* += 1;
                }
            }.changed);
            defer service.onDidFileIconThemeChange.unlisten(listener);
            try workbench.setUserConfigurationValue("workbench.iconTheme", .{ .string = "vs-seti" });
            try std.testing.expect(!service.getFileIconTheme().disabled);
            try std.testing.expectEqual(@as(usize, 1), changes);
            try std.testing.expectEqualStrings("light", service.getFileIconTheme().variant);
            const palette = workbench.theme_controller.theme_palette.?;
            try std.testing.expectEqual(@as(u8, 0xff), palette.background.r);
            try std.testing.expectEqual(@as(u8, 0x10), palette.foreground.g);
            const status = palette.color("statusBar.background", .{ 0, 0, 0 });
            try std.testing.expectEqual(@as(u8, 0xee), status.r);

            // The service applies customizations through the configuration event
            // without an explicit host reload or a frame.
            var colors: std.json.ObjectMap = .empty;
            defer colors.deinit(allocator);
            try colors.put(allocator, "editor.background", .{ .string = "#123456" });
            try colors.put(allocator, "editorHoverWidget.background", .{ .string = "#730000" });
            try colors.put(allocator, "editor.copyHighlightBackground", .{ .string = "#480000" });
            try colors.put(allocator, "list.hoverBackground", .{ .string = "#420000" });
            try colors.put(allocator, "list.hoverForeground", .{ .string = "#00bb00" });
            try colors.put(allocator, "editorWidget.border", .{ .string = "#00006f" });
            try workbench.setUserConfigurationValue("workbench.colorCustomizations", .{ .object = colors });
            try std.testing.expectEqual(@as(u8, 0x12), workbench.theme_controller.theme_palette.?.background.r);
            const hover_css = @import("../../../../../editor/contrib/hover/browser/hover_css.zig");
            const hover_style = workbench.ui_window.document().classStyle(@backingInt(hover_css.Class.monaco_hover)).?;
            try std.testing.expectEqual(@as(u8, 0x73), hover_style.background.?.r);
            try std.testing.expectEqual(@as(u8, 0x48), workbench.copy_support.feedback.?.colors.background.r);
            const menu = workbench.context_menu_service.theme;
            try std.testing.expectEqual(@as(u8, 0x42), menu.selection_background.r);
            try std.testing.expectEqual(@as(u8, 0xbb), menu.selection_foreground.g);
            try std.testing.expectEqual(@as(u8, 0x6f), menu.border.b);
            try workbench.setUserConfigurationValue("workbench.colorCustomizations", null);
            try std.testing.expectEqual(@as(u8, 0xff), workbench.theme_controller.theme_palette.?.background.r);

            // The same live configuration event replaces the syntax theme
            // and removing the setting restores the original token colors.
            const syntax = &workbench.theme_controller.syntax_theme.theme;
            const scope = "keyword.operator.expression.await.cs";
            const original = syntax.getColorMap()[syntax._match(scope).getForeground()];
            var tokens = try std.json.parseFromSlice(std.json.Value, allocator,
                \\{"textMateRules":[{"scope":"keyword.operator.expression.await.cs","settings":{"foreground":"#0ae"}}]}
            , .{});
            defer tokens.deinit();
            try workbench.setUserConfigurationValue(ThemeSettings.TOKEN_COLOR_CUSTOMIZATIONS, tokens.value);
            const customized = syntax.getColorMap()[syntax._match(scope).getForeground()];
            try testing.expectEqual(@as(u8, 0xaa), customized.g);
            try testing.expectEqual(@as(u8, 0xee), customized.b);
            try workbench.setUserConfigurationValue(ThemeSettings.TOKEN_COLOR_CUSTOMIZATIONS, null);
            try testing.expectEqual(original, syntax.getColorMap()[syntax._match(scope).getForeground()]);
        }

        const PickerThemeSetup = struct {
            root: []u8,
            settings_path: []u8,
            themes: [3]extensions_registry.Theme,

            fn deinit(self: *PickerThemeSetup, allocator: Allocator) void {
                allocator.free(self.root);
                allocator.free(self.settings_path);
            }
        };

        /// Writes the three picker fixture themes plus a settings file and returns the
        /// absolute root, the settings path and the theme contributions.
        fn seedPickerThemes(allocator: Allocator, io: Io, tmp: *std.testing.TmpDir, settings_text: []const u8) !PickerThemeSetup {
            try tmp.dir.writeFile(io, .{ .sub_path = "settings.json", .data = settings_text });
            try tmp.dir.writeFile(io, .{ .sub_path = "test-dark.json", .data = "{\"colors\":{\"editor.background\":\"#111111\",\"editor.foreground\":\"#dddddd\"}}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "test-light.json", .data = "{\"colors\":{\"editor.background\":\"#ffffff\",\"editor.foreground\":\"#101010\"}}" });
            try tmp.dir.writeFile(io, .{ .sub_path = "test-hc.json", .data = "{\"colors\":{\"editor.background\":\"#000000\",\"editor.foreground\":\"#ffffff\"}}" });
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &buffer);
            const root = try allocator.dupe(u8, buffer[0..root_len]);
            errdefer allocator.free(root);
            const settings_path = try std.fmt.allocPrint(allocator, "{s}/settings.json", .{root});
            errdefer allocator.free(settings_path);
            return .{
                .root = root,
                .settings_path = settings_path,
                .themes = .{
                    .{ .root = root, .id = "Test Light", .settings_id = "Test Light", .label = "Test Light", .ui_theme = "vs", .path = "test-light.json" },
                    .{ .root = root, .id = "Test Dark", .settings_id = "Test Dark", .label = "Test Dark", .ui_theme = "vs-dark", .path = "test-dark.json" },
                    .{ .root = root, .id = "Test HC", .settings_id = "Test HC", .label = "Test HC", .ui_theme = "hc-black", .path = "test-hc.json" },
                },
            };
        }

        fn pickerItemIndex(picker: anytype, id: []const u8) ?usize {
            for (picker.items.items, 0..) |item, index| {
                if (item == .item and std.mem.eql(u8, item.item.id, id)) return index;
            }
            return null;
        }

        fn runThemePreviewDeadline(workbench: *Workbench, io: Io) void {
            const deadline = time_compat.milliTimestamp(io) + 1000;
            for (0..64) |_| {
                if (workbench.window_events.nextTimeout(deadline, 1) != 0) break;
                _ = workbench.window_events.dispatch(deadline);
            }
        }

        fn readSettingsFile(allocator: Allocator, io: Io, path: []const u8) ![]u8 {
            return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .unlimited);
        }

        test "Workbench: color theme picker previews, restores and persists" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var fixture = try seedPickerThemes(allocator, io, &tmp,
                \\{ "workbench.colorTheme": "Test Dark" }
            );
            defer fixture.deinit(allocator);

            const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 20, .{
                .initial_user_settings_paths = &.{fixture.settings_path},
            }, null);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.theme_controller.registerThemeSources(&fixture.themes);
            workbench.theme_controller.applyThemeSettings();
            try std.testing.expectEqual(@as(u8, 0x11), workbench.theme_controller.theme_palette.?.background.r);

            try workbench.commands.execute("workbench.action.selectTheme");
            try std.testing.expect(workbench.quick_access.isPickOpen());
            const picker = workbench.quick_access.inputService().pickerRef();
            try std.testing.expectEqualStrings("Test Dark", picker.activeItem().?.id);
            try std.testing.expect(pickerItemIndex(picker, "__install") != null);
            try std.testing.expect(pickerItemIndex(picker, "Test HC") != null);

            var down = ui.KeyEvent{ .key = .down };
            workbench.ui_window.document().dispatchEvent(&down);
            try std.testing.expectEqualStrings("Test HC", picker.activeItem().?.id);
            runThemePreviewDeadline(workbench, io);
            try std.testing.expectEqual(@as(u8, 0x00), workbench.theme_controller.theme_palette.?.background.r);
            {
                const settings = try readSettingsFile(allocator, io, fixture.settings_path);
                defer allocator.free(settings);
                try std.testing.expect(std.mem.indexOf(u8, settings, "Test Dark") != null);
                try std.testing.expect(std.mem.indexOf(u8, settings, "Test HC") == null);
            }

            var escape = ui.KeyEvent{ .key = .escape };
            workbench.ui_window.document().dispatchEvent(&escape);
            try std.testing.expect(!workbench.quick_access.isOpen());
            try std.testing.expectEqual(@as(u8, 0x11), workbench.theme_controller.theme_palette.?.background.r);

            try workbench.commands.execute("workbench.action.selectTheme");
            workbench.ui_window.document().dispatchEvent(&down);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(!workbench.quick_access.isOpen());
            try std.testing.expectEqual(@as(u8, 0x00), workbench.theme_controller.theme_palette.?.background.r);
            const accepted = try readSettingsFile(allocator, io, fixture.settings_path);
            defer allocator.free(accepted);
            try std.testing.expect(std.mem.indexOf(u8, accepted, "Test HC") != null);
        }

        test "Workbench: color theme picker writes the preferred setting when detection is enabled" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var fixture = try seedPickerThemes(allocator, io, &tmp,
                \\{ "window.autoDetectColorScheme": true, "workbench.preferredDarkColorTheme": "Test Dark" }
            );
            defer fixture.deinit(allocator);

            const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 20, .{
                .initial_user_settings_paths = &.{fixture.settings_path},
            }, null);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.theme_controller.registerThemeSources(&fixture.themes);
            workbench.theme_controller.applyThemeSettings();
            try std.testing.expectEqualStrings("Test Dark", workbench.theme_controller.theme_service.?.getActiveThemeId());

            try workbench.commands.execute("workbench.action.selectTheme");
            const picker = workbench.quick_access.inputService().pickerRef();
            try std.testing.expectEqualStrings("Select Color Theme for System Dark Mode", picker.placeholder);
            try std.testing.expectEqualStrings("Test Dark", picker.activeItem().?.id);

            var down = ui.KeyEvent{ .key = .down };
            workbench.ui_window.document().dispatchEvent(&down);
            try std.testing.expectEqualStrings("Test Light", picker.activeItem().?.id);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(!workbench.quick_access.isOpen());
            try std.testing.expectEqualStrings("Test Light", workbench.theme_controller.theme_service.?.getActiveThemeId());
            const settings = try readSettingsFile(allocator, io, fixture.settings_path);
            defer allocator.free(settings);
            try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.preferredDarkColorTheme") != null);
            try std.testing.expect(std.mem.indexOf(u8, settings, "Test Light") != null);
            try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.colorTheme") == null);
        }

        test "Workbench: file icon theme picker previews, persists and None writes null" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            try tmp.dir.createDirPath(io, "icons-ext");
            try tmp.dir.writeFile(io, .{ .sub_path = "icons-ext/package.json", .data =
                \\{
                \\  "name": "icons",
                \\  "version": "1.0.0",
                \\  "publisher": "example",
                \\  "engines": { "vscode": "*" },
                \\  "contributes": {
                \\    "iconThemes": [
                \\      { "id": "alpha-icons", "label": "Alpha Icons", "path": "./alpha.json" },
                \\      { "id": "beta-icons", "label": "Beta Icons", "path": "./beta.json" }
                \\    ]
                \\  }
                \\}
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "icons-ext/alpha.json", .data =
                \\{
                \\  "iconDefinitions": { "javascript": { "fontCharacter": "\\E60C" } },
                \\  "fileExtensions": { "txt": "javascript" }
                \\}
            });
            try tmp.dir.writeFile(io, .{ .sub_path = "icons-ext/beta.json", .data =
                \\{
                \\  "iconDefinitions": { "python": { "fontCharacter": "\\E606" } },
                \\  "fileExtensions": { "txt": "python" }
                \\}
            });
            var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const root_len = try tmp.dir.realPath(io, &buffer);
            const extension_root = try std.fmt.allocPrint(allocator, "{s}/icons-ext", .{buffer[0..root_len]});
            defer allocator.free(extension_root);
            const settings_path = try seedFile(allocator, io, &tmp, "icon-settings.json", "{\"workbench.iconTheme\":\"alpha-icons\"}");
            defer allocator.free(settings_path);

            var registry = try extensions_registry.scan(allocator, io, &.{extension_root});
            defer registry.deinit();

            const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 90, 20, .{
                .initial_user_settings_paths = &.{settings_path},
            }, null);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            workbench.setDeclarativeExtensions(&registry);
            workbench.theme_controller.applyThemeSettings();
            const service = workbench.theme_controller.theme_service.?;
            try std.testing.expectEqualStrings("alpha-icons", service.getFileIconTheme().settings_id.?);
            const alpha_glyph = service.getFileIconTheme().forFile("a.txt", "plaintext").?.glyph;
            try std.testing.expectEqual(@as(u21, 0xE60C), alpha_glyph);

            try workbench.commands.execute("workbench.action.selectIconTheme");
            try std.testing.expect(workbench.quick_access.isPickOpen());
            const picker = workbench.quick_access.inputService().pickerRef();
            try std.testing.expectEqualStrings("alpha-icons", picker.activeItem().?.id);
            try std.testing.expect(pickerItemIndex(picker, "__none") != null);

            var down = ui.KeyEvent{ .key = .down };
            workbench.ui_window.document().dispatchEvent(&down);
            try std.testing.expectEqualStrings("beta-icons", picker.activeItem().?.id);
            runThemePreviewDeadline(workbench, io);
            try std.testing.expectEqualStrings("beta-icons", service.getFileIconTheme().settings_id.?);
            try std.testing.expectEqual(@as(u21, 0xE606), service.getFileIconTheme().forFile("a.txt", "plaintext").?.glyph);
            {
                const settings = try readSettingsFile(allocator, io, settings_path);
                defer allocator.free(settings);
                try std.testing.expect(std.mem.indexOf(u8, settings, "alpha-icons") != null);
            }

            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(!workbench.quick_access.isOpen());
            {
                const settings = try readSettingsFile(allocator, io, settings_path);
                defer allocator.free(settings);
                try std.testing.expect(std.mem.indexOf(u8, settings, "beta-icons") != null);
            }

            // Selecting "None" persists an explicit JSON null, which disables icons.
            try workbench.commands.execute("workbench.action.selectIconTheme");
            const reopened = workbench.quick_access.inputService().pickerRef();
            const none_index = pickerItemIndex(reopened, "__none") orelse return error.TestUnexpectedResult;
            reopened.setActiveIndex(none_index);
            runThemePreviewDeadline(workbench, io);
            try std.testing.expect(service.getFileIconTheme().disabled);
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(service.getFileIconTheme().disabled);
            const settings = try readSettingsFile(allocator, io, settings_path);
            defer allocator.free(settings);
            try std.testing.expect(std.mem.indexOf(u8, settings, "\"workbench.iconTheme\"") != null);
            try std.testing.expect(std.mem.indexOf(u8, settings, "null") != null);
        }

        test "Workbench: product icon theme picker offers and persists Default" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            const settings_path = try seedFile(allocator, io, &tmp, "product-settings.json", "{}");
            defer allocator.free(settings_path);

            const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 90, 20, .{
                .initial_user_settings_paths = &.{settings_path},
            }, null);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            workbench.theme_controller.applyThemeSettings();

            try workbench.commands.execute("workbench.action.selectProductIconTheme");
            const picker = workbench.quick_access.inputService().pickerRef();
            try std.testing.expectEqualStrings("__default", picker.activeItem().?.id);
            try std.testing.expect(pickerItemIndex(picker, "__install") != null);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(!workbench.quick_access.isOpen());
            const settings = try readSettingsFile(allocator, io, settings_path);
            defer allocator.free(settings);
            try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.productIconTheme") != null);
            try std.testing.expect(std.mem.indexOf(u8, settings, "Default") != null);
        }

        test "Workbench: toggle light/dark themes follows the preferred setting" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var fixture = try seedPickerThemes(allocator, io, &tmp,
                \\{ "workbench.colorTheme": "Test Dark", "workbench.preferredLightColorTheme": "Test Light" }
            );
            defer fixture.deinit(allocator);

            const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 20, .{
                .initial_user_settings_paths = &.{fixture.settings_path},
            }, null);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.theme_controller.registerThemeSources(&fixture.themes);
            workbench.theme_controller.applyThemeSettings();

            try workbench.commands.execute("workbench.action.toggleLightDarkThemes");
            try std.testing.expectEqualStrings("Test Light", workbench.theme_controller.theme_service.?.getActiveThemeId());
            {
                const settings = try readSettingsFile(allocator, io, fixture.settings_path);
                defer allocator.free(settings);
                try std.testing.expect(std.mem.indexOf(u8, settings, "Test Light") != null);
            }

            // With system color mode detection the command explains instead of toggling.
            try workbench.setUserConfigurationValue("window.autoDetectColorScheme", .{ .bool = true });
            const active_before = try allocator.dupe(u8, workbench.theme_controller.theme_service.?.getActiveThemeId());
            defer allocator.free(active_before);
            const notifications_before = workbench.notification_service.model.notifications.items.len;
            try workbench.commands.execute("workbench.action.toggleLightDarkThemes");
            try std.testing.expectEqual(notifications_before + 1, workbench.notification_service.model.notifications.items.len);
            try std.testing.expectEqualStrings(active_before, workbench.theme_controller.theme_service.?.getActiveThemeId());
        }

        test "Workbench: try new default themes previews and persists defaults" {
            const allocator = std.testing.allocator;
            const io = std.testing.io;
            var tmp = std.testing.tmpDir(.{});
            defer tmp.cleanup();
            var fixture = try seedPickerThemes(allocator, io, &tmp,
                \\{ "workbench.colorTheme": "Dark 2026" }
            );
            defer fixture.deinit(allocator);
            const default_themes = [_]extensions_registry.Theme{
                .{ .root = fixture.root, .id = "Dark 2026", .settings_id = "Dark 2026", .label = "Dark 2026", .ui_theme = "vs-dark", .path = "test-dark.json" },
                .{ .root = fixture.root, .id = "Light 2026", .settings_id = "Light 2026", .label = "Light 2026", .ui_theme = "vs", .path = "test-light.json" },
            };

            const workbench_window = try TestWindow.initWithOptions(allocator, io, &.{}, 100, 20, .{
                .initial_user_settings_paths = &.{fixture.settings_path},
            }, null);
            const workbench = workbench_window.workbench;
            defer workbench_window.deinit();
            try workbench.theme_controller.registerThemeSources(&default_themes);
            workbench.theme_controller.applyThemeSettings();
            try std.testing.expectEqualStrings("Dark 2026", workbench.theme_controller.theme_service.?.getActiveThemeId());

            try workbench.commands.execute("workbench.action.tryNewDefaultThemes");
            try std.testing.expect(workbench.quick_access.isPickOpen());
            const picker = workbench.quick_access.inputService().pickerRef();
            try std.testing.expectEqual(@as(usize, 2), picker.items.items.len);
            try std.testing.expectEqualStrings("Dark 2026", picker.activeItem().?.id);

            var down = ui.KeyEvent{ .key = .down };
            workbench.ui_window.document().dispatchEvent(&down);
            var enter = ui.KeyEvent{ .key = .enter };
            workbench.ui_window.document().dispatchEvent(&enter);
            try std.testing.expect(!workbench.quick_access.isOpen());
            try std.testing.expectEqualStrings("Light 2026", workbench.theme_controller.theme_service.?.getActiveThemeId());
            const settings = try readSettingsFile(allocator, io, fixture.settings_path);
            defer allocator.free(settings);
            try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.preferredLightColorTheme") != null);
            try std.testing.expect(std.mem.indexOf(u8, settings, "workbench.preferredDarkColorTheme") != null);
        }
    };
}
