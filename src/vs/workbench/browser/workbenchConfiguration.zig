// Port of the Activity Bar, layout and editor tips defaults registered by
// `src/vs/workbench/browser/workbench.contribution.ts`
// (`LayoutSettings` in `services/layout/browser/layoutService.ts`).
//
// The terminal configuration registry takes JSON default fragments and the
// workbench composition root registers this one next to the search, terminal
// and theme defaults. Registering the keys is what lets the side bar part read
// them from workspace settings as well: unregistered keys fall back to the
// user scope in the configuration service. Policy, remote and language-override
// scopes are not ported.

/// Port of the Settings editor configuration fields registered by
/// `workbench.contribution.ts` and
/// `contrib/preferences/common/preferencesContribution.ts`. The terminal keeps
/// the same ids, types, enum values, defaults and scopes.
/// Port of the Activity Bar, layout, notifications and tips fields
/// registered by `src/vs/workbench/browser/workbench.contribution.ts`.
/// Editor-tab and group settings read by the terminal workbench.
pub const editor_layout_properties = [_]@import("../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{
        .key = "workbench.editor.useModal",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "off" }, .{ .string = "some" }, .{ .string = "all" } },
        .enum_descriptions = &.{
            "Editors never open in a modal overlay.",
            "Certain editors such as Settings and Keyboard Shortcuts may open in a centered modal overlay.",
            "All editors open in a centered modal overlay.",
        },
        .description = "Controls whether editors open in a modal overlay.",
        .default = .{ .string = "some" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.editor.showTabs",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "multiple" }, .{ .string = "single" }, .{ .string = "none" } },
        .enum_descriptions = &.{
            "Show tabs for multiple editors.",
            "Show a single tab for the active editor.",
            "Do not show editor tabs.",
        },
        .description = "Controls whether opened editors show as tabs.",
        .default = .{ .string = "multiple" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.editor.tabSizing",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "fit" }, .{ .string = "shrink" }, .{ .string = "fixed" } },
        .description = "Controls the sizing of editor tabs.",
        .default = .{ .string = "fit" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.editor.tabCloseButton",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "right" }, .{ .string = "left" }, .{ .string = "off" } },
        .description = "Controls the position of the editor tab close button or hides it.",
        .default = .{ .string = "right" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.editor.decorations.colors",
        .value_type = "boolean",
        .description = "Controls whether editor file decorations should use colors.",
        .default = .{ .bool = true },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.editor.labelFormat",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "default" }, .{ .string = "short" }, .{ .string = "medium" }, .{ .string = "long" } },
        .description = "Controls the format of the tab labels.",
        .default = .{ .string = "default" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.editor.openSideBySideDirection",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "right" }, .{ .string = "down" } },
        .description = "Controls the direction in which editors open when opened to the side.",
        .default = .{ .string = "right" },
        .scope = .WINDOW,
    },
    .{ .key = "workbench.editor.centered", .value_type = "boolean", .description = "Controls whether the editor is centered in the workbench.", .default = .{ .bool = false }, .scope = .WINDOW },
    .{ .key = "workbench.editor.sharedViewState", .value_type = "boolean", .description = "Controls whether editors in different groups share their view state.", .default = .{ .bool = false }, .scope = .WINDOW },
    .{ .key = "workbench.editor.splitOnDragAndDrop", .value_type = "boolean", .description = "Controls whether dragging an editor onto an editor group splits it.", .default = .{ .bool = true }, .scope = .WINDOW },
    .{ .key = "workbench.editor.closeEmptyGroups", .value_type = "boolean", .description = "Controls whether an editor group is automatically closed when it becomes empty.", .default = .{ .bool = true }, .scope = .WINDOW },
    .{
        .key = "workbench.editor.navigationScope",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "default" }, .{ .string = "editor" }, .{ .string = "editorGroup" } },
        .description = "Controls the scope of editor history navigation.",
        .default = .{ .string = "default" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.sideBar.location",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "left" }, .{ .string = "right" } },
        .description = "Controls the location of the primary side bar.",
        .default = .{ .string = "left" },
        .scope = .WINDOW,
    },
    .{ .key = "workbench.panel.showLabels", .value_type = "boolean", .description = "Controls whether activity items in the panel title are shown as label or icon.", .default = .{ .bool = true }, .scope = .WINDOW },
    .{
        .key = "workbench.panel.defaultLocation",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "bottom" }, .{ .string = "top" }, .{ .string = "left" }, .{ .string = "right" } },
        .description = "Controls the default location of the panel.",
        .default = .{ .string = "bottom" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.panel.opensMaximized",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "always" }, .{ .string = "never" }, .{ .string = "preserve" } },
        .description = "Controls whether the panel opens maximized.",
        .default = .{ .string = "preserve" },
        .scope = .WINDOW,
    },
    .{ .key = "workbench.tree.indent", .value_type = "number", .description = "Controls the tree indentation in cells.", .default = .{ .integer = 2 }, .scope = .WINDOW },
    .{
        .key = "workbench.tree.renderIndentGuides",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "none" }, .{ .string = "onHover" }, .{ .string = "always" } },
        .description = "Controls whether the tree renders indentation guides.",
        .default = .{ .string = "onHover" },
        .scope = .WINDOW,
    },
    .{ .key = "workbench.tree.enableStickyScroll", .value_type = "boolean", .description = "Controls whether sticky scroll is enabled in trees.", .default = .{ .bool = true }, .scope = .WINDOW },
    .{ .key = "workbench.tree.stickyScrollMaxItemCount", .value_type = "number", .description = "Controls the maximum number of sticky scroll items in a tree.", .default = .{ .integer = 7 }, .scope = .WINDOW },
    .{
        .key = "workbench.list.multiSelectModifier",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "ctrlCmd" }, .{ .string = "alt" } },
        .markdown_enum_descriptions = &.{
            "Maps to `Control` on Windows and Linux and to `Command` on macOS.",
            "Maps to `Alt` on Windows and Linux and to `Option` on macOS.",
        },
        .description = "The modifier to be used to add an item in trees and lists to a multi-selection with the mouse. The 'Open to Side' mouse gestures - if supported - will adapt such that they do not conflict with the multiselect modifier.",
        .default = .{ .string = "ctrlCmd" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.list.openMode",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "singleClick" }, .{ .string = "doubleClick" } },
        .description = "Controls how to open items in trees and lists using the mouse (if supported). Note that some trees and lists might choose to ignore this setting if it is not applicable.",
        .default = .{ .string = "singleClick" },
        .scope = .WINDOW,
    },
    .{ .key = "workbench.list.horizontalScrolling", .value_type = "boolean", .description = "Controls whether lists and trees support horizontal scrolling in the workbench. Warning: turning on this setting has a performance implication.", .default = .{ .bool = false }, .scope = .WINDOW },
    .{ .key = "workbench.list.scrollByPage", .value_type = "boolean", .description = "Controls whether clicks in the scrollbar scroll page by page.", .default = .{ .bool = false }, .scope = .WINDOW },
    .{ .key = "workbench.list.smoothScrolling", .value_type = "boolean", .description = "Controls whether lists and trees have smooth scrolling.", .default = .{ .bool = false }, .scope = .WINDOW },
    .{ .key = "workbench.list.mouseWheelScrollSensitivity", .value_type = "number", .markdown_description = "A multiplier to be used on the `deltaX` and `deltaY` of mouse wheel scroll events.", .default = .{ .integer = 1 }, .scope = .WINDOW },
    .{ .key = "workbench.list.fastScrollSensitivity", .value_type = "number", .markdown_description = "Scrolling speed multiplier when pressing `Alt`.", .default = .{ .integer = 5 }, .scope = .WINDOW },
    .{
        .key = "workbench.list.defaultFindMode",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "highlight" }, .{ .string = "filter" } },
        .enum_descriptions = &.{
            "Highlight elements when searching. Further up and down navigation will traverse only the highlighted elements.",
            "Filter elements when searching.",
        },
        .description = "Controls the default find mode for lists and trees in the workbench.",
        .default = .{ .string = "highlight" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.list.keyboardNavigation",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "simple" }, .{ .string = "highlight" }, .{ .string = "filter" } },
        .enum_descriptions = &.{
            "Simple keyboard navigation focuses elements which match the keyboard input. Matching is done only on prefixes.",
            "Highlight keyboard navigation highlights elements which match the keyboard input. Further up and down navigation will traverse only the highlighted elements.",
            "Filter keyboard navigation will filter out and hide all the elements which do not match the keyboard input.",
        },
        .description = "Controls the keyboard navigation style for lists and trees in the workbench. Can be simple, highlight and filter.",
        .default = .{ .string = "highlight" },
        .deprecation_message = "Please use 'workbench.list.defaultFindMode' and 'workbench.list.typeNavigationMode' instead.",
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.list.defaultFindMatchType",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "fuzzy" }, .{ .string = "contiguous" } },
        .enum_descriptions = &.{
            "Use fuzzy matching when searching.",
            "Use contiguous matching when searching.",
        },
        .description = "Controls the type of matching used when searching lists and trees in the workbench.",
        .default = .{ .string = "fuzzy" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.tree.expandMode",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "singleClick" }, .{ .string = "doubleClick" } },
        .description = "Controls how tree folders are expanded when clicking the folder names. Note that some trees and lists might choose to ignore this setting if it is not applicable.",
        .default = .{ .string = "singleClick" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.list.typeNavigationMode",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "automatic" }, .{ .string = "trigger" } },
        .markdown_description = "Controls how type navigation works in lists and trees in the workbench. When set to `trigger`, type navigation begins once the `list.triggerTypeNavigation` command is run.",
        .default = .{ .string = "automatic" },
        .scope = .WINDOW,
    },
};

pub const layout_properties = [_]@import("../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{
        .key = "workbench.activityBar.location",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "default" }, .{ .string = "top" }, .{ .string = "bottom" }, .{ .string = "hidden" } },
        .enum_descriptions = &.{
            "Show the Activity Bar on the side of the Primary Side Bar and on top of the Secondary Side Bar.",
            "Show the Activity Bar on top of the Primary and Secondary Side Bars.",
            "Show the Activity Bar at the bottom of the Primary and Secondary Side Bars.",
            "Hide the Activity Bar in the Primary and Secondary Side Bars.",
        },
        .markdown_description = "Controls the location of the Activity Bar relative to the Primary and Secondary Side Bars.",
        .default = .{ .string = "default" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.activityBar.autoHide",
        .value_type = "boolean",
        .markdown_description = "Controls whether the Activity Bar is automatically hidden when there is only one view container to show.",
        .default = .{ .bool = false },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.activityBar.compact",
        .value_type = "boolean",
        .markdown_description = "Controls whether the Activity Bar uses a compact layout with smaller icons and reduced width.",
        .default = .{ .bool = false },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.statusBar.visible",
        .value_type = "boolean",
        .description = "Controls the visibility of the status bar at the bottom of the workbench.",
        .default = .{ .bool = true },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.tips.enabled",
        .value_type = "boolean",
        .description = "When enabled, will show the watermark tips when no editor is open.",
        .default = .{ .bool = true },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.notifications.position",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "bottom-right" }, .{ .string = "bottom-left" }, .{ .string = "top-right" } },
        .description = "Controls the position of the notification toasts.",
        .default = .{ .string = "bottom-right" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.notifications.showInTitleBar",
        .value_type = "boolean",
        .description = "Controls the visibility of the Notifications button in the title bar.",
        .default = .{ .bool = true },
        .scope = .WINDOW,
    },
};

pub const settings_editor_properties = [_]@import("../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{
        .key = "workbench.settings.openDefaultSettings",
        .value_type = "boolean",
        .description = "Controls whether opening settings also opens an editor showing all default settings.",
        .default = .{ .bool = false },
    },
    .{
        .key = "workbench.settings.useSplitJSON",
        .value_type = "boolean",
        .markdown_description = "Controls whether to use the split JSON editor when editing settings as JSON.",
        .default = .{ .bool = false },
    },
    .{
        .key = "workbench.settings.openDefaultKeybindings",
        .value_type = "boolean",
        .description = "Controls whether opening keybinding settings also opens an editor showing all default keybindings.",
        .default = .{ .bool = false },
    },
    .{
        .key = "workbench.settings.alwaysShowAdvancedSettings",
        .value_type = "boolean",
        .description = "Controls whether advanced settings are always shown in the settings editor without requiring the `@tag:advanced` filter.",
        .default = .{ .bool = false },
    },
    .{
        .key = "workbench.settings.editor",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "ui" }, .{ .string = "json" } },
        .enum_descriptions = &.{ "Use the settings UI editor.", "Use the JSON file editor." },
        .description = "Determines which Settings editor to use by default.",
        .default = .{ .string = "ui" },
        .scope = .WINDOW,
    },
    .{
        .key = "workbench.settings.enableNaturalLanguageSearch",
        .value_type = "boolean",
        .description = "Controls whether to enable the natural language search mode for settings. The natural language search is provided by a Microsoft online service.",
        .default = .{ .bool = true },
        .scope = .WINDOW,
        .tags = &.{"usesOnlineServices"},
    },
    .{
        .key = "workbench.settings.settingsSearchTocBehavior",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "hide" }, .{ .string = "filter" } },
        .enum_descriptions = &.{
            "Hide the Table of Contents while searching.",
            "Filter the Table of Contents to just categories that have matching settings. Clicking on a category will filter the results to that category.",
        },
        .description = "Controls the behavior of the Settings editor Table of Contents while searching. If this setting is being changed in the Settings editor, the setting will take effect after the search query is modified.",
        .default = .{ .string = "filter" },
        .scope = .WINDOW,
    },
};

pub const defaults_json =
    \\{
    \\  "workbench": {
    \\    "tips": { "enabled": true },
    \\    "notifications": { "position": "bottom-right", "showInTitleBar": true },
    \\    "activityBar": {
    \\      "location": "default",
    \\      "autoHide": false,
    \\      "compact": false
    \\    }
    \\  }
    \\}
;

test "workbench configuration: list settings match the upstream defaults" {
    const std = @import("std");
    const expected = [_]struct { key: []const u8, default: std.json.Value }{
        .{ .key = "workbench.list.multiSelectModifier", .default = .{ .string = "ctrlCmd" } },
        .{ .key = "workbench.list.openMode", .default = .{ .string = "singleClick" } },
        .{ .key = "workbench.list.horizontalScrolling", .default = .{ .bool = false } },
        .{ .key = "workbench.list.scrollByPage", .default = .{ .bool = false } },
        .{ .key = "workbench.list.smoothScrolling", .default = .{ .bool = false } },
        .{ .key = "workbench.list.mouseWheelScrollSensitivity", .default = .{ .integer = 1 } },
        .{ .key = "workbench.list.fastScrollSensitivity", .default = .{ .integer = 5 } },
        .{ .key = "workbench.list.defaultFindMode", .default = .{ .string = "highlight" } },
        .{ .key = "workbench.list.keyboardNavigation", .default = .{ .string = "highlight" } },
        .{ .key = "workbench.list.defaultFindMatchType", .default = .{ .string = "fuzzy" } },
        .{ .key = "workbench.tree.expandMode", .default = .{ .string = "singleClick" } },
        .{ .key = "workbench.list.typeNavigationMode", .default = .{ .string = "automatic" } },
    };
    for (expected) |item| {
        const schema = for (editor_layout_properties) |schema| {
            if (std.mem.eql(u8, schema.key, item.key)) break schema;
        } else return error.MissingListSetting;
        try std.testing.expect(schema.default != null);
        switch (item.default) {
            .string => |expected_text| try std.testing.expectEqualStrings(expected_text, schema.default.?.string),
            .bool => |expected_bool| try std.testing.expectEqual(expected_bool, schema.default.?.bool),
            .integer => |expected_int| try std.testing.expectEqual(expected_int, schema.default.?.integer),
            else => return error.UnexpectedListSettingDefault,
        }
    }
}
