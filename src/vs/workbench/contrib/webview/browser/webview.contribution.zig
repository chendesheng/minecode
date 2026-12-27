// Port of the default `WebviewContext` menu registrations from
// `src/vs/workbench/contrib/webview/browser/webview.contribution.ts`.
// The link entries are a TUI adaptation: terminal markdown pages expose an
// anchor's target to the same menu so it can be opened or copied.
const actions = @import("../../../../platform/actions/common/actions.zig");
const clipboard = @import("../../../../editor/contrib/clipboard/browser/clipboard.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const webview_context = @import("webviewContext.zig");

const show_default_items: contextkey.Expr = .{ .Not = webview_context.prevent_default_context_menu_items_context };
const has_link: contextkey.Expr = .{ .Defined = webview_context.link_context };

pub fn registerMenus(registry: *actions.MenuRegistry) !void {
    try registry.appendMenuItem(actions.menu_ids.WebviewContext, .{
        .command = .{ .id = webview_context.open_link_command_id, .title = "Open Link" },
        .group = "navigation",
        .order = 1,
        .when = &has_link,
    });
    try registry.appendMenuItem(actions.menu_ids.WebviewContext, .{
        .command = .{ .id = webview_context.copy_link_command_id, .title = "Copy Link" },
        .group = "navigation",
        .order = 2,
        .when = &has_link,
    });
    try registry.appendMenuItem(actions.menu_ids.WebviewContext, .{
        .command = .{ .id = clipboard.CutAction.id, .title = clipboard.CutAction.label },
        .group = "5_cutcopypaste",
        .order = 1,
        .when = &show_default_items,
    });
    try registry.appendMenuItem(actions.menu_ids.WebviewContext, .{
        .command = .{ .id = clipboard.CopyAction.id, .title = clipboard.CopyAction.label },
        .group = "5_cutcopypaste",
        .order = 2,
        .when = &show_default_items,
    });
    try registry.appendMenuItem(actions.menu_ids.WebviewContext, .{
        .command = .{ .id = clipboard.PasteAction.id, .title = clipboard.PasteAction.label },
        .group = "5_cutcopypaste",
        .order = 3,
        .when = &show_default_items,
    });
}
