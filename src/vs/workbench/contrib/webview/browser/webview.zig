// Port of the webview find context keys from
// `src/vs/workbench/contrib/webview/browser/webview.ts`.
//
// The terminal has no per-webview scoped context key service; the active
// preview's find state is projected into the shared workbench context key
// service by the webview host (see the Markdown preview manager).
const std = @import("std");

pub const KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_VISIBLE = "webviewFindWidgetVisible";
pub const KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_FOCUSED = "webviewFindWidgetFocused";
pub const KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_ENABLED = "webviewFindWidgetEnabled";

test "webview context keys match upstream ids" {
    try std.testing.expectEqualStrings("webviewFindWidgetVisible", KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_VISIBLE);
    try std.testing.expectEqualStrings("webviewFindWidgetFocused", KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_FOCUSED);
    try std.testing.expectEqualStrings("webviewFindWidgetEnabled", KEYBINDING_CONTEXT_WEBVIEW_FIND_WIDGET_ENABLED);
}
