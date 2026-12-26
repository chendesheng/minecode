// Port of the default values and the read subset of
// `src/vs/workbench/contrib/terminal/common/terminalConfiguration.ts`.
//
// The settings registry is JSON-driven here; the workbench composition root
// registers `defaults_json` next to the search defaults. Settings that only
// affect browser/xterm rendering (font, GPU, smooth scrolling) are not part of
// this slice. Terminal images need no setting: they inherit the host
// terminal's capability from the window image runtime.

const std = @import("std");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const terminal = @import("../../../../platform/terminal/common/terminal.zig");

const ConfigurationService = @import("../../../services/configuration/browser/configurationService.zig").ConfigurationService;

pub const defaults_json =
    \\{
    \\  "terminal": {
    \\    "integrated": {
    \\      "tabs": {
    \\        "enabled": true,
    \\        "location": "right",
    \\        "focusMode": "doubleClick",
    \\        "showActiveTerminal": "singleTerminalOrNarrow",
    \\        "showActions": "singleTerminalOrNarrow",
    \\        "title": "${process}",
    \\        "description": "${task}${separator}${local}${separator}${cwdFolder}",
    \\        "separator": " - ",
    \\        "hideCondition": "singleTerminal"
    \\      },
    \\      "allowChords": true,
    \\      "sendKeybindingsToShell": false,
    \\      "commandsToSkipShell": [],
    \\      "scrollback": 1000,
    \\      "enableImages": null,
    \\      "cursorStyle": "block",
    \\      "cursorStyleInactive": "outline",
    \\      "cursorBlinking": false,
    \\      "defaultLocation": "view",
    \\      "cwd": null,
    \\      "env": {
    \\        "linux": {},
    \\        "osx": {},
    \\        "windows": {}
    \\      },
    \\      "inheritEnv": true,
    \\      "enableBell": false,
    \\      "enableVisualBell": false,
    \\      "hideOnStartup": "never",
    \\      "hideOnLastClosed": true,
    \\      "defaultProfile": {
    \\        "linux": null,
    \\        "osx": null,
    \\        "windows": null
    \\      },
    \\      "shellIntegration": {
    \\        "enabled": true
    \\      }
    \\    }
    \\  }
    \\}
;

pub const Config = struct {
    pub const HideCondition = enum { never, singleTerminal, singleGroup };
    pub const HideOnStartup = enum { never, whenEmpty, always };
    pub const Location = enum { left, right };
    pub const Show = enum { always, singleTerminal, singleTerminalOrNarrow, never };
    pub const FocusMode = enum { singleClick, doubleClick };
    pub const SplitCwd = enum { workspaceRoot, initial, inherited };

    split_cwd: SplitCwd = .inherited,
    tabs_enabled: bool = true,
    tabs_hide_condition: HideCondition = .singleTerminal,
    tabs_location: Location = .right,
    tabs_show_active_terminal: Show = .singleTerminalOrNarrow,
    tabs_show_actions: Show = .singleTerminalOrNarrow,
    tabs_focus_mode: FocusMode = .doubleClick,
    title: []const u8 = "${process}",
    description: []const u8 = "${task}${separator}${local}${separator}${cwdFolder}",
    separator: []const u8 = " - ",
    scrollback: usize = 1000,
    /// `terminal.integrated.enableImages`. Null inherits the host terminal's
    /// image capability (the window image runtime), matching Minecode's TUI
    /// architecture; true/false explicitly enables or disables the view.
    enable_images: ?bool = null,
    cursor_style: []const u8 = "block",
    cursor_style_inactive: []const u8 = "outline",
    cursor_blinking: bool = false,
    default_location: []const u8 = "view",
    cwd: ?[]const u8 = null,
    inherit_env: bool = true,
    enable_bell: bool = false,
    enable_visual_bell: bool = false,
    hide_on_startup: HideOnStartup = .never,
    hide_on_last_closed: bool = true,
    default_profile_name: ?[]const u8 = null,
    shell_integration_enabled: bool = true,

    pub fn load(service: ?*ConfigurationService) Config {
        const config = service orelse return .{};
        var result: Config = .{};
        result.split_cwd = enumValue(SplitCwd, config, "terminal.integrated.splitCwd") orelse result.split_cwd;
        result.tabs_enabled = boolValue(config, "terminal.integrated.tabs.enabled") orelse result.tabs_enabled;
        result.tabs_hide_condition = enumValue(HideCondition, config, "terminal.integrated.tabs.hideCondition") orelse result.tabs_hide_condition;
        result.tabs_location = enumValue(Location, config, "terminal.integrated.tabs.location") orelse result.tabs_location;
        result.tabs_show_active_terminal = enumValue(Show, config, "terminal.integrated.tabs.showActiveTerminal") orelse result.tabs_show_active_terminal;
        result.tabs_show_actions = enumValue(Show, config, "terminal.integrated.tabs.showActions") orelse result.tabs_show_actions;
        result.tabs_focus_mode = enumValue(FocusMode, config, "terminal.integrated.tabs.focusMode") orelse result.tabs_focus_mode;
        if (stringValue(config, "terminal.integrated.tabs.title")) |found| result.title = found;
        if (stringValue(config, "terminal.integrated.tabs.description")) |found| result.description = found;
        if (stringValue(config, "terminal.integrated.tabs.separator")) |found| result.separator = found;
        if (numberValue(config, "terminal.integrated.scrollback")) |found| result.scrollback = found;
        result.enable_images = boolValue(config, "terminal.integrated.enableImages");
        if (stringValue(config, "terminal.integrated.cursorStyle")) |found| result.cursor_style = found;
        if (stringValue(config, "terminal.integrated.cursorStyleInactive")) |found| result.cursor_style_inactive = found;
        if (boolValue(config, "terminal.integrated.cursorBlinking")) |found| result.cursor_blinking = found;
        if (stringValue(config, "terminal.integrated.defaultLocation")) |found| result.default_location = found;
        if (stringValue(config, "terminal.integrated.cwd")) |found| result.cwd = found;
        if (boolValue(config, "terminal.integrated.inheritEnv")) |found| result.inherit_env = found;
        if (boolValue(config, "terminal.integrated.enableBell")) |found| result.enable_bell = found;
        if (boolValue(config, "terminal.integrated.enableVisualBell")) |found| result.enable_visual_bell = found;
        result.hide_on_startup = enumValue(HideOnStartup, config, "terminal.integrated.hideOnStartup") orelse result.hide_on_startup;
        if (boolValue(config, "terminal.integrated.hideOnLastClosed")) |found| result.hide_on_last_closed = found;
        if (boolValue(config, "terminal.integrated.shellIntegration.enabled")) |found| result.shell_integration_enabled = found;
        const os = terminal.currentOperatingSystem();
        if (stringValue(config, terminal.defaultProfileSettingId(os))) |found| result.default_profile_name = found;
        return result;
    }
};

fn enumValue(comptime T: type, service: *ConfigurationService, section: []const u8) ?T {
    return std.meta.stringToEnum(T, stringValue(service, section) orelse return null);
}

fn value(service: *ConfigurationService, section: []const u8) ?*const configuration.Value {
    return service.getValue(section, .{});
}

fn stringValue(service: *ConfigurationService, section: []const u8) ?[]const u8 {
    const found = value(service, section) orelse return null;
    return switch (found.*) {
        .string => |text| text,
        else => null,
    };
}

fn boolValue(service: *ConfigurationService, section: []const u8) ?bool {
    const found = value(service, section) orelse return null;
    return switch (found.*) {
        .bool => |flag| flag,
        else => null,
    };
}

fn numberValue(service: *ConfigurationService, section: []const u8) ?usize {
    const found = value(service, section) orelse return null;
    return switch (found.*) {
        .integer => |number| if (number > 0) @intCast(number) else null,
        else => null,
    };
}

test "terminalConfiguration: defaults parse and load without a service" {
    const config = Config.load(null);
    try std.testing.expectEqualStrings("${process}", config.title);
    try std.testing.expectEqual(@as(usize, 1000), config.scrollback);
    try std.testing.expectEqual(@as(?bool, null), config.enable_images);
    try std.testing.expect(std.mem.indexOf(u8, defaults_json, "\"enableImages\": null") != null);
    try std.testing.expectEqual(Config.HideOnStartup.never, config.hide_on_startup);
    try std.testing.expect(config.inherit_env);
}

/// Port of the Settings editor schemas for the terminal settings the
/// terminal workbench evaluates. Browser/xterm-only fields (font, GPU,
/// images, smooth scrolling) remain unregistered.
pub const properties = [_]@import("../../../../platform/configuration/common/configurationRegistry.zig").PropertySchema{
    .{
        .key = "terminal.integrated.splitCwd",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "workspaceRoot" }, .{ .string = "initial" }, .{ .string = "inherited" } },
        .enum_descriptions = &.{
            "A new terminal will use the workspace root as the initial working directory.",
            "A new terminal will use the current terminal's initial working directory.",
            "A new terminal will inherit the working directory of its parent terminal.",
        },
        .description = "Controls the working directory a split terminal starts with.",
        .default = .{ .string = "inherited" },
    },
    .{
        .key = "terminal.integrated.tabs.enabled",
        .value_type = "boolean",
        .description = "Controls whether terminal tabs are shown.",
        .default = .{ .bool = true },
    },
    .{
        .key = "terminal.integrated.tabs.hideCondition",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "never" }, .{ .string = "singleTerminal" }, .{ .string = "singleGroup" } },
        .description = "Controls when terminal tabs are hidden.",
        .default = .{ .string = "singleTerminal" },
    },
    .{
        .key = "terminal.integrated.tabs.location",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "left" }, .{ .string = "right" } },
        .description = "Controls the location of the terminal tabs.",
        .default = .{ .string = "right" },
    },
    .{
        .key = "terminal.integrated.tabs.showActiveTerminal",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "always" }, .{ .string = "singleTerminal" }, .{ .string = "singleTerminalOrNarrow" }, .{ .string = "never" } },
        .description = "Controls whether the terminal title is shown in the tab strip.",
        .default = .{ .string = "singleTerminalOrNarrow" },
    },
    .{
        .key = "terminal.integrated.tabs.showActions",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "always" }, .{ .string = "singleTerminal" }, .{ .string = "singleTerminalOrNarrow" }, .{ .string = "never" } },
        .description = "Controls whether terminal actions are shown in the tab strip.",
        .default = .{ .string = "singleTerminalOrNarrow" },
    },
    .{
        .key = "terminal.integrated.tabs.focusMode",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "singleClick" }, .{ .string = "doubleClick" } },
        .description = "Controls how terminal tabs are focused.",
        .default = .{ .string = "doubleClick" },
    },
    .{ .key = "terminal.integrated.tabs.title", .value_type = "string", .description = "Controls the terminal title template.", .default = .{ .string = "${process}" } },
    .{ .key = "terminal.integrated.tabs.description", .value_type = "string", .description = "Controls the terminal description template.", .default = .{ .string = "${task}${separator}${local}${separator}${cwdFolder}" } },
    .{ .key = "terminal.integrated.tabs.separator", .value_type = "string", .description = "Controls the separator between terminal description variables.", .default = .{ .string = " - " } },
    .{ .key = "terminal.integrated.allowChords", .value_type = "boolean", .default = .{ .bool = true }, .description = "Allow chord keybindings in the terminal. Disable to send chord prefixes such as Ctrl+K to the shell." },
    .{ .key = "terminal.integrated.sendKeybindingsToShell", .value_type = "boolean", .default = .{ .bool = false }, .description = "Send most keybindings to the shell, overriding terminal.integrated.commandsToSkipShell." },
    .{ .key = "terminal.integrated.commandsToSkipShell", .value_type = "array", .items_json = "{\"type\":\"string\"}", .default_json = "[]", .description = "Commands handled by the workbench when the terminal has focus. Prefix a command ID with '-' to send its shortcut to the shell." },
    .{ .key = "terminal.integrated.scrollback", .value_type = "number", .description = "Controls the maximum amount of lines the terminal keeps in its buffer.", .default = .{ .integer = 1000 } },
    .{
        // Upstream defaults this to false because the image addon needs the
        // WebGL renderer. Minecode has one cell renderer and inherits the
        // host terminal's probed image capability instead; an explicit
        // boolean overrides that inherited capability.
        .key = "terminal.integrated.enableImages",
        .value_type = "boolean",
        .value_types = &.{ "boolean", "null" },
        .description = "Enables image support in the terminal. When null, inherits whether the host terminal supports images; true or false overrides that capability.",
        .default = .null,
        .restricted = true,
    },
    .{
        .key = "terminal.integrated.cursorStyle",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "block" }, .{ .string = "underline" }, .{ .string = "bar" } },
        .description = "Controls the terminal cursor style.",
        .default = .{ .string = "block" },
    },
    .{
        .key = "terminal.integrated.cursorStyleInactive",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "outline" }, .{ .string = "block" }, .{ .string = "underline" }, .{ .string = "bar" } },
        .description = "Controls the terminal cursor style while the terminal is not focused.",
        .default = .{ .string = "outline" },
    },
    .{ .key = "terminal.integrated.cursorBlinking", .value_type = "boolean", .description = "Controls whether the terminal cursor blinks.", .default = .{ .bool = false } },
    .{
        .key = "terminal.integrated.defaultLocation",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "view" }, .{ .string = "editor" } },
        .description = "Controls where newly created terminals will appear.",
        .default = .{ .string = "view" },
    },
    .{ .key = "terminal.integrated.inheritEnv", .value_type = "boolean", .description = "Controls whether the terminal inherits the environment of the parent process.", .default = .{ .bool = true } },
    .{ .key = "terminal.integrated.enableBell", .value_type = "boolean", .description = "Controls whether the terminal bell is enabled.", .default = .{ .bool = false } },
    .{ .key = "terminal.integrated.enableVisualBell", .value_type = "boolean", .description = "Controls whether the terminal shows a visual bell.", .default = .{ .bool = false } },
    .{
        .key = "terminal.integrated.hideOnStartup",
        .value_type = "string",
        .enum_values = &.{ .{ .string = "never" }, .{ .string = "whenEmpty" }, .{ .string = "always" } },
        .enum_descriptions = &.{
            "Never hide the terminal view on startup.",
            "Only hide the terminal when there are no persistent sessions restored.",
            "Always hide the terminal, even when there are persistent sessions restored.",
        },
        .description = "Whether to hide the terminal view on startup, avoiding creating a terminal when there are no persistent sessions.",
        .default = .{ .string = "never" },
    },
    .{ .key = "terminal.integrated.hideOnLastClosed", .value_type = "boolean", .description = "Controls whether the terminal panel is hidden when the last terminal is closed.", .default = .{ .bool = true } },
    .{ .key = "terminal.integrated.shellIntegration.enabled", .value_type = "boolean", .description = "Controls whether shell integration is enabled for the terminal.", .default = .{ .bool = true } },
};
