// Port of the portable label computation of
// `src/vs/workbench/contrib/preferences/browser/settingsEditorSettingIndicators.ts`.
//
// The browser class owns a DOM label with hover cards and clickable scope
// links. The terminal keeps the same indicator precedence and text in one
// compact suffix, because rows have a single description line and no hover.
// Trust, sync and policy indicators are omitted with the services that own
// them; modified/scope/language/preview/experimental/advanced/deprecation
// indicators are preserved.
const std = @import("std");
const Allocator = std.mem.Allocator;
const preferences = @import("../../../services/preferences/common/preferences.zig");
const treeModels = @import("./settingsTreeModels.zig");

pub const SettingsTreeIndicatorsLabel = struct {
    /// Builds the suffix shown after a setting's description, for example
    /// `Preview · Modified in User`. The caller owns the returned slice.
    pub fn label(allocator: Allocator, element: *const treeModels.SettingsTreeElement) ![]const u8 {
        const setting = element.setting orelse return "";
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(allocator);
        if (treeModels.hasTag(setting, "experimental")) {
            try parts.append(allocator, "Experimental");
        } else if (treeModels.hasTag(setting, "preview")) {
            try parts.append(allocator, "Preview");
        }
        if (treeModels.hasTag(setting, "advanced")) try parts.append(allocator, "Advanced");
        if (element.is_configured) try parts.append(allocator, "Modified");
        for (element.overridden_scope_list) |scope| {
            try parts.append(allocator, switch (scope) {
                .USER_LOCAL, .USER => "In User",
                .WORKSPACE => "In Workspace",
                .WORKSPACE_FOLDER => "In Folder",
                else => "Overridden",
            });
        }
        if (element.overridden_languages.len > 0) try parts.append(allocator, "Language Override");
        if (setting.deprecation_message != null) try parts.append(allocator, "Deprecated");
        if (parts.items.len == 0) return "";

        var result: std.ArrayList(u8) = .empty;
        errdefer result.deinit(allocator);
        for (parts.items, 0..) |part, index| {
            if (index > 0) try result.appendSlice(allocator, " · ");
            try result.appendSlice(allocator, part);
        }
        return result.toOwnedSlice(allocator);
    }
};

test "indicators: modified, preview and scope labels" {
    const allocator = std.testing.allocator;
    const setting = preferences.ISetting{
        .key = "editor.fontSize",
        .tags = &.{ "preview", "advanced" },
    };
    const element = treeModels.SettingsTreeElement{
        .id = "editor.fontSize",
        .label = "editor.fontSize",
        .kind = .setting,
        .setting = &setting,
        .is_configured = true,
        .overridden_scope_list = &.{ .WORKSPACE, .WORKSPACE_FOLDER },
    };
    const label = try SettingsTreeIndicatorsLabel.label(allocator, &element);
    defer allocator.free(label);
    try std.testing.expectEqualStrings("Preview · Advanced · Modified · In Workspace · In Folder", label);
}

test "indicators: deprecation and language overrides" {
    const allocator = std.testing.allocator;
    const setting = preferences.ISetting{
        .key = "old.setting",
        .deprecation_message = "Use another setting.",
    };
    const element = treeModels.SettingsTreeElement{
        .id = "old.setting",
        .label = "old.setting",
        .kind = .setting,
        .setting = &setting,
        .overridden_languages = &.{"typescript"},
    };
    const label = try SettingsTreeIndicatorsLabel.label(allocator, &element);
    defer allocator.free(label);
    try std.testing.expectEqualStrings("Language Override · Deprecated", label);
}
