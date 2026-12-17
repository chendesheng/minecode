// Port of extensions/markdown-language-features/src/commands/reopenAsPreview.ts.
// Native manifest registrations use Action2. The terminal's text editor
// supplies editorLangId and a static preview supplies activeCustomEditorId.
const actions = @import("../../../../vs/platform/actions/common/actions.zig");
const commands = @import("../../../../vs/platform/commands/common/commands.zig");
const Expr = @import("../../../../vs/platform/contextkey/common/contextkey.zig").Expr;
const keys = @import("../../../../vs/base/common/keyCodes.zig");
const ServicesAccessor = @import("../../../../vs/platform/instantiation/common/instantiation.zig").ServicesAccessor;
const editor_commands = @import("../../../../vs/workbench/browser/parts/editor/editorCommands.zig");
const DEFAULT_EDITOR_ASSOCIATION = @import("../../../../vs/workbench/common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;
const Manager = @import("../preview/previewManager.zig").MarkdownPreviewManager;

const language = Expr{ .Regex = .{ .key = "editorLangId", .source = "^(markdown|prompt|instructions|chatagent|skill)$", .flags = "" } };
const resource_language = Expr{ .Regex = .{ .key = "resourceLangId", .source = "^(markdown|prompt|instructions|chatagent|skill)$", .flags = "" } };
const preview = Expr{ .Equals = .{ .key = "activeCustomEditorId", .value = .{ .string = Manager.custom_editor_view_type } } };
const source = Expr{ .And = @constCast(&[_]*const Expr{ &language, &.{ .Not = "activeCustomEditorId" } }) };
pub const source_focus = Expr{ .And = @constCast(&[_]*const Expr{ &.{ .Defined = "editorFocus" }, &language, &.{ .Not = "notebookEditorFocused" } }) };
const can_toggle = Expr{ .Or = @constCast(&[_]*const Expr{ &source_focus, &preview }) };
const toggle_when = Expr{ .And = @constCast(&[_]*const Expr{ &.{ .Not = "terminalFocus" }, &can_toggle }) };
pub const side_title = Expr{ .And = @constCast(&[_]*const Expr{ &language, &.{ .Not = "notebookEditorFocused" }, &.{ .Not = "hasCustomMarkdownPreview" } }) };
const reopen_title = Expr{ .And = @constCast(&[_]*const Expr{
    &.{ .Equals = .{ .key = "activeEditor", .value = .{ .string = "workbench.editors.files.textFileEditor" } } },
    &resource_language,
    &.{ .Not = "notebookEditorFocused" },
    &.{ .Not = "hasCustomMarkdownPreview" },
    &.{ .Not = "isSessionsWindow" },
}) };
const source_title = Expr{ .And = @constCast(&[_]*const Expr{ &preview, &.{ .Not = "activeCustomEditorTextDiff" }, &.{ .Not = "isSessionsWindow" } }) };
pub const panel_title = Expr{ .Equals = .{ .key = "activeWebviewPanelId", .value = .{ .string = "markdown.preview" } } };
const toggle_id = "markdown.togglePreview";

pub fn descriptors(manager: *Manager) [3]actions.Action2 {
    return .{
        .{
            .context = manager,
            .run_fn = reopenAsPreview,
            .command = .{ .id = "markdown.reopenAsPreview", .title = "Open as Preview", .category = "Markdown", .icon = "preview" },
            .menus = &.{
                .{ .id = actions.menu_ids.CommandPalette, .when = &source, .group = "navigation" },
                .{ .id = actions.menu_ids.EditorTitle, .when = &reopen_title, .group = "navigation", .order = 3 },
            },
        },
        .{
            .context = manager,
            .run_fn = reopenAsSource,
            .command = .{ .id = "markdown.reopenAsSource", .title = "Reopen as source file", .category = "Markdown", .icon = "file-code" },
            .menus = &.{
                .{ .id = actions.menu_ids.CommandPalette, .when = &preview, .group = "navigation" },
                .{ .id = actions.menu_ids.EditorTitle, .when = &source_title, .group = "navigation", .order = 3 },
            },
        },
        .{
            .context = manager,
            .run_fn = togglePreview,
            .command = .{ .id = toggle_id, .title = "Toggle Preview", .category = "Markdown" },
            .f1 = true,
            .keybindings = &.{.{ .id = toggle_id, .weight = 200, .when = &toggle_when, .bindings = .{ .primary = keys.KeyMod.CtrlCmd | keys.KeyMod.Shift | @backingInt(keys.KeyCode.KeyV) } }},
        },
    };
}

fn reopen(manager: *Manager, editor_id: []const u8) !void {
    const args = editor_commands.ReopenActiveEditorWithArgs{ .editor_id = editor_id };
    _ = try manager.link_host.commands.executeWithArgument(editor_commands.REOPEN_ACTIVE_EDITOR_WITH_COMMAND_ID, commands.CommandArgument.from(editor_commands.ReopenActiveEditorWithArgs, &args));
}

fn reopenAsPreview(context: *anyopaque, _: ServicesAccessor) anyerror!void {
    try reopen(@ptrCast(@alignCast(context)), Manager.custom_editor_view_type);
}

fn reopenAsSource(context: *anyopaque, _: ServicesAccessor) anyerror!void {
    try reopen(@ptrCast(@alignCast(context)), DEFAULT_EDITOR_ASSOCIATION.id);
}

fn togglePreview(context: *anyopaque, _: ServicesAccessor) anyerror!void {
    const manager: *Manager = @ptrCast(@alignCast(context));
    const pane = manager.part.activeView() orelse return;
    const tab = pane.activeTab() orelse return;
    if (tab.markdown_panel != null) return;
    if (!tab.isMarkdown()) {
        tab.editor.setMessage("Markdown preview is available for Markdown files only.", .{});
        return;
    }
    try reopen(manager, if (tab.markdown_preview == null) Manager.custom_editor_view_type else DEFAULT_EDITOR_ASSOCIATION.id);
}
