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
