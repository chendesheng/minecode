// Port of src/vs/editor/contrib/inlineCompletions/browser/controller/commands.ts.
// The terminal binds the visible editor to one provider transport. Commands
// still resolve their controller through the focused code editor.
const Controller = @import("inlineCompletionsController.zig").InlineCompletionsController;
const keys = @import("inlineCompletionContextKeys.zig");
const EditorCommand = @import("../../../../browser/editorExtensions.zig").EditorCommand;
const ICodeEditor = @import("../../../../browser/editorBrowser.zig").ICodeEditor;
const actions = @import("../../../../../platform/actions/common/actions.zig");
const menu = actions.menu_ids;

pub const trigger = EditorCommand.action(.{
    .id = "editor.action.inlineSuggest.trigger",
    .title = "Trigger Inline Suggestion",
    .category = "Editor",
    .precondition = &EditorCommand.writable,
}, true, triggerSuggestion);

fn triggerSuggestion(editor: ICodeEditor) !void {
    const controller = editor.getContribution(Controller) orelse return;
    try controller.trigger();
}

pub const accept = blk: {
    var action = EditorCommand.action(.{
        .id = "editor.action.inlineSuggest.commit",
        .title = "Accept Inline Suggestion",
        .category = "Editor",
        .precondition = &keys.visible,
    }, false, acceptSuggestion);
    action.menus = &.{
        .{ .id = menu.InlineSuggestionToolbar, .group = "primary", .order = 2 },
        .{ .id = menu.InlineEditsActions, .group = "primary", .order = 2 },
    };
    break :blk action;
};

fn acceptSuggestion(editor: ICodeEditor) !void {
    const controller = editor.getInstantiatedContribution(Controller) orelse return;
    _ = try controller.accept();
}

pub const hide = blk: {
    var action = EditorCommand.action(.{
        .id = "editor.action.inlineSuggest.hide",
        .title = "Hide Inline Suggestion",
        .category = "Editor",
        .precondition = &keys.visible,
    }, false, hideSuggestion);
    action.menus = &.{.{ .id = menu.InlineEditsActions, .group = "primary", .order = 3 }};
    break :blk action;
};

fn hideSuggestion(editor: ICodeEditor) !void {
    const controller = editor.getInstantiatedContribution(Controller) orelse return;
    controller.dismiss();
}

pub const jump = blk: {
    var action = EditorCommand.action(.{
        .id = "editor.action.inlineSuggest.jump",
        .title = "Jump to next inline edit",
        .category = "Editor",
        .precondition = &keys.edit_visible,
    }, false, jumpToNextEdit);
    action.menus = &.{.{ .id = menu.InlineEditsActions, .group = "primary", .order = 1, .when = &keys.not_at_edit }};
    break :blk action;
};

fn jumpToNextEdit(editor: ICodeEditor) !void {
    const controller = editor.getInstantiatedContribution(Controller) orelse return;
    _ = try controller.jump();
}
