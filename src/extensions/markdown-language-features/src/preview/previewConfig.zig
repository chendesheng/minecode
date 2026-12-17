//! Terminal subset of
//! `vscode/extensions/markdown-language-features/src/preview/previewConfig.ts`.
//!
//! Font, line-height and CSS style settings have no terminal counterpart and
//! are intentionally absent. The booleans below drive the ported preview and
//! scroll-sync behavior.

const std = @import("std");
const IConfigurationService = @import("../../../../vs/platform/configuration/common/configuration.zig").IConfigurationService;

pub const MarkdownPreviewConfig = struct {
    scroll_preview_with_editor: bool = true,
    scroll_editor_with_preview: bool = true,
    mark_editor_selection: bool = true,
    preview_breaks: bool = false,
    math_enabled: bool = true,
    double_click_to_switch_to_editor: bool = true,

    fn boolean(service: IConfigurationService, resource: ?[]const u8, key: []const u8, fallback: bool) bool {
        const value = service.getValueWithOverrides(key, .{ .resource = resource }) orelse return fallback;
        return if (value.* == .bool) value.bool else fallback;
    }

    pub fn load(configuration: ?IConfigurationService, resource: ?[]const u8) MarkdownPreviewConfig {
        const service = configuration orelse return .{};
        return .{
            .scroll_preview_with_editor = boolean(service, resource, "markdown.preview.scrollPreviewWithEditor", true),
            .scroll_editor_with_preview = boolean(service, resource, "markdown.preview.scrollEditorWithPreview", true),
            .mark_editor_selection = boolean(service, resource, "markdown.preview.markEditorSelection", true),
            .math_enabled = boolean(service, resource, "markdown.math.enabled", true),
            .preview_breaks = boolean(service, resource, "markdown.preview.breaks", false),
            .double_click_to_switch_to_editor = boolean(service, resource, "markdown.preview.doubleClickToSwitchToEditor", true),
        };
    }

    pub fn eql(a: MarkdownPreviewConfig, b: MarkdownPreviewConfig) bool {
        return a.scroll_preview_with_editor == b.scroll_preview_with_editor and
            a.scroll_editor_with_preview == b.scroll_editor_with_preview and
            a.mark_editor_selection == b.mark_editor_selection and
            a.preview_breaks == b.preview_breaks and
            a.math_enabled == b.math_enabled and
            a.double_click_to_switch_to_editor == b.double_click_to_switch_to_editor;
    }
};

test "markdownPreviewConfig: defaults match VS Code" {
    const config = MarkdownPreviewConfig.load(null, null);
    try std.testing.expect(config.scroll_preview_with_editor);
    try std.testing.expect(config.scroll_editor_with_preview);
    try std.testing.expect(config.mark_editor_selection);
    try std.testing.expect(!config.preview_breaks);
    try std.testing.expect(config.double_click_to_switch_to_editor);
    try std.testing.expect(config.eql(.{}));
}

test "markdownPreviewConfig: use the source resource for workspace folder settings" {
    const config = @import("../../../../vs/platform/configuration/common/configuration.zig");
    const Settings = struct {
        value: config.Value = .{ .bool = false },

        fn global(_: *anyopaque, _: []const u8) ?*const config.Value {
            return null;
        }

        fn scoped(context: *anyopaque, key: []const u8, overrides: config.Overrides) ?*const config.Value {
            const self: *@This() = @ptrCast(@alignCast(context));
            const resource = overrides.resource orelse return null;
            if (std.mem.eql(u8, key, "markdown.preview.scrollPreviewWithEditor") and
                std.mem.eql(u8, resource, "/one/readme.md")) return &self.value;
            return null;
        }
    };
    var settings = Settings{};
    const service = config.IConfigurationService{ .context = &settings, .get_value = Settings.global, .get_value_with_overrides = Settings.scoped };
    try std.testing.expect(!MarkdownPreviewConfig.load(service, "/one/readme.md").scroll_preview_with_editor);
    try std.testing.expect(MarkdownPreviewConfig.load(service, "/two/readme.md").scroll_preview_with_editor);
}
