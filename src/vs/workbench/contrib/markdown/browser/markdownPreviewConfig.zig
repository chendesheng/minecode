// Port of `vscode/extensions/markdown-language-features/src/preview/previewConfig.ts`.
//
// The preview config is shared by the browser editor pane and the markdown
// contribution, so the type lives in `workbench/common/editor`. This module
// re-exports it for the existing contribution imports.

const std = @import("std");

pub const MarkdownPreviewConfig = @import("../../../common/editor/markdownPreviewConfig.zig").MarkdownPreviewConfig;

test "markdownPreviewConfig: defaults match VS Code" {
    const config = MarkdownPreviewConfig.load(null);
    try std.testing.expect(config.scroll_preview_with_editor);
    try std.testing.expect(config.scroll_editor_with_preview);
    try std.testing.expect(config.mark_editor_selection);
    try std.testing.expect(!config.preview_breaks);
    try std.testing.expect(config.double_click_to_switch_to_editor);
    try std.testing.expect(config.eql(.{}));
}
