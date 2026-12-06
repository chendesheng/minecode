// Port of the portable label computation of
// `src/vs/workbench/contrib/preferences/browser/settingsEditorSettingIndicators.ts`.
//
// The browser class owns a DOM label with hover cards and clickable scope
// links. The terminal keeps the same indicator precedence and text in one
// compact suffix beside the setting name.
// Trust, sync and policy indicators are omitted with the services that own
// them; scope/language/preview/experimental/advanced
// indicators are preserved.
const std = @import("std");
const Allocator = std.mem.Allocator;
const preferences = @import("../../../services/preferences/common/preferences.zig");
const treeModels = @import("./settingsTreeModels.zig");

pub const SettingsTreeIndicatorsLabel = struct {
    /// Builds the suffix shown beside a setting's title, for example
    /// `Preview (Modified in User)`. The caller owns the returned slice.
    pub fn label(allocator: Allocator, element: *const treeModels.SettingsTreeElement) ![]const u8 {
        const setting = element.setting orelse return "";
        var parts: std.ArrayList([]const u8) = .empty;
        defer parts.deinit(allocator);
        if (treeModels.hasTag(setting, "preview")) {
            try parts.append(allocator, "Preview");
        } else if (treeModels.hasTag(setting, "experimental")) {
            try parts.append(allocator, "Experimental");
        }
        if (treeModels.hasTag(setting, "advanced")) try parts.append(allocator, "Advanced");
        var scope_label: ?[]u8 = null;
        defer if (scope_label) |text| allocator.free(text);
        if (element.overridden_scope_list.len == 1 and element.overridden_languages.len == 0) {
            const scope = switch (element.overridden_scope_list[0]) {
                .USER_LOCAL, .USER => "User",
                .WORKSPACE => "Workspace",
                .WORKSPACE_FOLDER => "Folder",
                else => "Remote",
            };
            scope_label = try std.fmt.allocPrint(allocator, "({s} {s})", .{ if (element.is_configured) "Also modified in" else "Modified in", scope });
            try parts.append(allocator, scope_label.?);
        } else if (element.overridden_scope_list.len > 0 or element.overridden_languages.len > 0) {
            try parts.append(allocator, if (element.is_configured) "(Also modified elsewhere)" else "(Modified elsewhere)");
        }
        return std.mem.join(allocator, " ", parts.items);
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
    try std.testing.expectEqualStrings("Preview Advanced (Also modified elsewhere)", label);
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
    try std.testing.expectEqualStrings("(Modified elsewhere)", label);
}
