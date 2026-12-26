// Port of `src/vs/workbench/browser/workbench.zenMode.contribution.ts`.
//
// The toggle action, Appearance menu item and Escape Escape keybinding use
// IWorkbenchLayoutService. Layout owns the transition and emits the event
// after restoring focus.
//
// Terminal adaptations:
// - `workbench.zenMode.contribution.ts` has no tests; the portable values and
//   the command metadata are tested here and through the workbench shell tests.
//   The configuration is registered as typed properties (`properties`) so the
//   Settings editor catalog renders the same Zen Mode section and metadata.
// - `zenMode.fullScreen` has no terminal equivalent: the TUI cannot full-screen
//   its host terminal window. `zenMode.centerLayout` activates the ported
//   `CenteredViewLayout` in `EditorPart`; its sashes resize the centered
//   editor on both borders, with whole-cell geometry. The notification
//   service honors
//   zenMode.silentNotifications with the upstream exit-info ownership rule.
// - Workspace layout storage preserves zen mode and its exit information.

const std = @import("std");
const configuration = @import("../../platform/configuration/common/configuration.zig");
const configuration_registry = @import("../../platform/configuration/common/configurationRegistry.zig");
const layout_service = @import("../services/layout/browser/layoutService.zig");

pub const EditorTabsMode = layout_service.EditorTabsMode;
pub const ZenModeSettings = layout_service.ZenModeSettings;

const actions = @import("../../platform/actions/common/actions.zig");
const key_codes = @import("../../base/common/keyCodes.zig");
const bindings = @import("../../platform/keybinding/common/keybindingsRegistry.zig");
const Expr = @import("../../platform/contextkey/common/contextkey.zig").Expr;
const ServicesAccessor = @import("../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const in_zen_mode = Expr{ .Defined = "inZenMode" };

pub const toggle_action = actions.Action2{
    .command = .{ .id = toggle_zen_mode_id, .title = toggle_zen_mode_label, .category = category, .toggled = &in_zen_mode, .precondition = &.{ .Not = "isAuxiliaryWindowFocusedContext" } },
    .f1 = true,
    .menus = &.{.{ .id = actions.menu_ids.MenubarAppearanceMenu, .group = "1_toggle_view", .order = 2, .when = &.{ .Not = "isSessionsWindow" } }},
    .keybindings = &.{.{ .id = toggle_zen_mode_id, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib), .bindings = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), @backingInt(key_codes.KeyCode.KeyZ)) } }},
    .context = @constCast(&{}),
    .run_fn = toggle,
};

pub const exit_action = actions.Action2{
    .command = .{ .id = exit_zen_mode_id, .title = exit_zen_mode_label, .category = category },
    .keybindings = &.{.{ .id = exit_zen_mode_id, .weight = @backingInt(bindings.KeybindingWeight.EditorContrib) - 1000, .when = &in_zen_mode, .bindings = .{ .primary = key_codes.KeyChord(@backingInt(key_codes.KeyCode.Escape), @backingInt(key_codes.KeyCode.Escape)) } }},
    .context = @constCast(&{}),
    .run_fn = exit,
};

fn toggle(_: *anyopaque, accessor: ServicesAccessor) anyerror!void {
    const layout = try accessor.get(layout_service.layout_service_id);
    try layout.toggleZenMode();
}

fn exit(_: *anyopaque, accessor: ServicesAccessor) anyerror!void {
    const layout = try accessor.get(layout_service.layout_service_id);
    if (layout.is_zen_mode_active(layout.context)) try layout.toggleZenMode();
}

/// Port of the configuration registered by
/// `registerZenModeConfiguration` in `workbench.zenMode.contribution.ts`.
pub const properties = [_]configuration_registry.PropertySchema{
    .{
        .key = ZenModeSettings.full_screen,
        .value_type = "boolean",
        .default = .{ .bool = true },
        .description = "Controls whether turning on Zen Mode also puts the workbench into full screen mode.",
    },
    .{
        .key = ZenModeSettings.center_layout,
        .value_type = "boolean",
        .default = .{ .bool = true },
        .description = "Controls whether turning on Zen Mode also centers the layout.",
    },
    .{
        .key = ZenModeSettings.show_tabs,
        .value_type = "string",
        .enum_values = &.{ .{ .string = "multiple" }, .{ .string = "single" }, .{ .string = "none" } },
        .enum_descriptions = &.{
            "Each editor is displayed as a tab in the editor title area.",
            "The active editor is displayed as a single large tab in the editor title area.",
            "The editor title area is not displayed.",
        },
        .default = .{ .string = "multiple" },
        .description = "Controls whether turning on Zen Mode should show multiple editor tabs, a single editor tab, or hide the editor title area completely.",
    },
    .{
        .key = ZenModeSettings.hide_status_bar,
        .value_type = "boolean",
        .default = .{ .bool = true },
        .description = "Controls whether turning on Zen Mode also hides the status bar at the bottom of the workbench.",
    },
    .{
        .key = ZenModeSettings.hide_activity_bar,
        .value_type = "boolean",
        .default = .{ .bool = true },
        .description = "Controls whether turning on Zen Mode also hides the activity bar either at the left or right of the workbench.",
    },
    .{
        .key = ZenModeSettings.hide_line_numbers,
        .value_type = "boolean",
        .default = .{ .bool = true },
        .description = "Controls whether turning on Zen Mode also hides the editor line numbers.",
    },
    .{
        .key = ZenModeSettings.restore,
        .value_type = "boolean",
        .default = .{ .bool = true },
        .description = "Controls whether a window should restore to Zen Mode if it was exited in Zen Mode.",
    },
    .{
        .key = ZenModeSettings.silent_notifications,
        .value_type = "boolean",
        .default = .{ .bool = true },
        .description = "Controls whether notifications do not disturb mode should be enabled while in Zen Mode. If true, only error notifications will pop out.",
    },
};

/// Port of `registerZenModeConfiguration` in
/// `workbench.zenMode.contribution.ts`.
pub fn registerZenModeConfiguration(registry: *configuration_registry.ConfigurationRegistry) !void {
    try registry.registerConfigurationNode(.{
        .id = "zenMode",
        .title = "Zen Mode",
        .order = 9,
        .properties = &properties,
    });
}

/// Port of the toggle action's id/label/category
/// (`workbench.action.toggleZenMode`).
pub const toggle_zen_mode_id = "workbench.action.toggleZenMode";
pub const toggle_zen_mode_label = "Toggle Zen Mode";
pub const category = "View";

/// Port of the exit command registered with
/// `KeybindingsRegistry.registerCommandAndKeybindingRule`.
pub const exit_zen_mode_id = "workbench.action.exitZenMode";
pub const exit_zen_mode_label = "Exit Zen Mode";

/// Port of the zen-mode editor-tabs `AbstractSetShowTabsAction` classes in
/// `actions/layoutActions.ts` and their use in
/// `workbench.zenMode.contribution.ts`.
pub const zen_hide_editor_tabs_id = "workbench.action.zenHideEditorTabs";
pub const zen_hide_editor_tabs_label = "Hide Editor Tabs in Zen Mode";
pub const zen_hide_editor_tabs_description = "Hide Tab Bar in Zen Mode";

pub const zen_show_multiple_editor_tabs_id = "workbench.action.zenShowMultipleEditorTabs";
pub const zen_show_multiple_editor_tabs_label = "Show Multiple Editor Tabs in Zen Mode";
pub const zen_show_multiple_editor_tabs_description = "Show Tab Bar in Zen Mode";

pub const zen_show_single_editor_tab_id = "workbench.action.zenShowEditorTab";
pub const zen_show_single_editor_tab_label = "Show Single Editor Tab in Zen Mode";
pub const zen_show_single_editor_tab_description = "Show Tab Bar in Zen Mode with one Tab";

/// Port of `getZenModeConfiguration` (`type ZenModeConfiguration` in
/// `layout.ts`). Values are read from the effective configuration; a folder
/// resource selects that folder's `.minecode/settings.json` layer.
pub const ZenModeConfiguration = struct {
    center_layout: bool = true,
    full_screen: bool = true,
    hide_activity_bar: bool = true,
    hide_line_numbers: bool = true,
    hide_status_bar: bool = true,
    show_tabs: EditorTabsMode = .multiple,
    restore: bool = true,
    silent_notifications: bool = true,
};

pub fn load(configuration_service: ?configuration.IConfigurationService, resource: ?[]const u8) ZenModeConfiguration {
    var values = ZenModeConfiguration{};
    const config = configuration_service orelse return values;
    const overrides: configuration.Overrides = if (resource) |path| .{ .resource = path } else .{};
    if (readValue(config, ZenModeSettings.center_layout, overrides)) |value| {
        if (value.* == .bool) values.center_layout = value.bool;
    }
    if (readValue(config, ZenModeSettings.full_screen, overrides)) |value| {
        if (value.* == .bool) values.full_screen = value.bool;
    }
    if (readValue(config, ZenModeSettings.hide_activity_bar, overrides)) |value| {
        if (value.* == .bool) values.hide_activity_bar = value.bool;
    }
    if (readValue(config, ZenModeSettings.hide_line_numbers, overrides)) |value| {
        if (value.* == .bool) values.hide_line_numbers = value.bool;
    }
    if (readValue(config, ZenModeSettings.hide_status_bar, overrides)) |value| {
        if (value.* == .bool) values.hide_status_bar = value.bool;
    }
    if (readValue(config, ZenModeSettings.restore, overrides)) |value| {
        if (value.* == .bool) values.restore = value.bool;
    }
    if (readValue(config, ZenModeSettings.silent_notifications, overrides)) |value| {
        if (value.* == .bool) values.silent_notifications = value.bool;
    }
    if (readValue(config, ZenModeSettings.show_tabs, overrides)) |value| {
        values.show_tabs = layout_service.editorTabsMode(value.*, .multiple);
    }
    return values;
}

fn readValue(
    config: configuration.IConfigurationService,
    key: []const u8,
    overrides: configuration.Overrides,
) ?*const configuration.Value {
    return config.getValueWithOverrides(key, overrides);
}

/// Upstream `EditorTabsMode` string values, used when a zen-tabs action writes
/// `zenMode.showTabs`.
pub fn showTabsValue(mode: EditorTabsMode) []const u8 {
    return switch (mode) {
        .multiple => "multiple",
        .single => "single",
        .none => "none",
    };
}

test "zen mode contribution: schema and defaults match the upstream configuration" {
    const allocator = std.testing.allocator;
    const registry = try configuration_registry.ConfigurationRegistry.init(allocator);
    defer registry.deinit();
    try registerZenModeConfiguration(registry);

    const schema = registry.getConfigurationProperties();
    try std.testing.expectEqual(@as(usize, 8), schema.count());
    var entries = schema.valueIterator();
    while (entries.next()) |property| {
        try std.testing.expectEqualStrings("zenMode", property.section_id.?);
        try std.testing.expectEqualStrings("Zen Mode", property.section_title.?);
        try std.testing.expectEqual(@as(?i64, 9), property.section_order);
    }
    const show_tabs = schema.get(ZenModeSettings.show_tabs).?;
    try std.testing.expectEqualStrings("string", show_tabs.value_type);
    try std.testing.expectEqualStrings("multiple", show_tabs.default.string);
    try std.testing.expectEqualStrings(
        "Controls whether turning on Zen Mode should show multiple editor tabs, a single editor tab, or hide the editor title area completely.",
        show_tabs.description.?,
    );
    try std.testing.expectEqual(@as(usize, 3), show_tabs.enum_values.?.len);
    for ([_][]const u8{ "multiple", "single", "none" }, show_tabs.enum_values.?) |expected, value| {
        try std.testing.expectEqualStrings(expected, value.string);
    }
    try std.testing.expectEqual(@as(usize, 3), show_tabs.enum_descriptions.?.len);
    try std.testing.expectEqualStrings(
        "The active editor is displayed as a single large tab in the editor title area.",
        show_tabs.enum_descriptions.?[1],
    );
    const full_screen = schema.get(ZenModeSettings.full_screen).?;
    try std.testing.expectEqualStrings("boolean", full_screen.value_type);
    try std.testing.expect(full_screen.default.bool);
    try std.testing.expectEqualStrings(
        "Controls whether turning on Zen Mode also puts the workbench into full screen mode.",
        full_screen.description.?,
    );

    var model = try registry.buildDefaultModel(allocator);
    defer model.deinit();

    try std.testing.expect(model.getValue("zenMode.fullScreen").?.bool);
    try std.testing.expect(model.getValue("zenMode.centerLayout").?.bool);
    try std.testing.expectEqualStrings("multiple", model.getValue("zenMode.showTabs").?.string);
    try std.testing.expect(model.getValue("zenMode.hideStatusBar").?.bool);
    try std.testing.expect(model.getValue("zenMode.hideActivityBar").?.bool);
    try std.testing.expect(model.getValue("zenMode.hideLineNumbers").?.bool);
    try std.testing.expect(model.getValue("zenMode.restore").?.bool);
    try std.testing.expect(model.getValue("zenMode.silentNotifications").?.bool);

    const defaults = load(null, null);
    try std.testing.expectEqual(EditorTabsMode.multiple, defaults.show_tabs);
    try std.testing.expect(defaults.center_layout);
    try std.testing.expectEqualStrings("single", showTabsValue(.single));
}
