// Port of src/vs/editor/contrib/inlineCompletions/browser/controller/commands.ts.
// The terminal binds the visible editor to one provider transport. Commands
// still resolve their controller through the focused code editor.
const Controller = @import("inlineCompletionsController.zig").InlineCompletionsController;
const keys = @import("inlineCompletionContextKeys.zig");
const EditorCommand = @import("../../../../browser/editorExtensions.zig").EditorCommand;
const ICodeEditor = @import("../../../../browser/editorBrowser.zig").ICodeEditor;
const actions = @import("../../../../../platform/actions/common/actions.zig");
const menu = actions.menu_ids;
const Expr = @import("../../../../../platform/contextkey/common/contextkey.zig").Expr;
const KeyCode = @import("../../../../../base/common/keyCodes.zig").KeyCode;
const Weight = @import("../../../../../platform/keybinding/common/keybindingsRegistry.zig").KeybindingWeight;

// The terminal resolver shares a window context. Scope these bindings to
// editor text, leaving Tab and Escape to a focused widget or snippet.
const text_focus = Expr{ .Defined = "editorTextFocus" };
const no_snippet = Expr{ .Not = "inSnippetMode" };
const no_suggest = Expr{ .Not = "suggestWidgetVisible" };
const no_hover = Expr{ .Not = "hoverFocused" };
const tab_inserts = Expr{ .Not = "editorTabMovesFocus" };
const editor_scope = Expr{ .And = @constCast(&[_]*const Expr{ &text_focus, &no_snippet, &no_suggest, &no_hover }) };
const tab_scope = Expr{ .And = @constCast(&[_]*const Expr{ &editor_scope, &tab_inserts }) };
const accept_text = Expr{ .And = @constCast(&[_]*const Expr{ &keys.suggestion_visible, &keys.no_selection, &keys.short_indent }) };
const accept_edit = Expr{ .And = @constCast(&[_]*const Expr{ &keys.edit_visible, &keys.tab_accept }) };
const accept_either = Expr{ .Or = @constCast(&[_]*const Expr{ &accept_text, &accept_edit }) };
const accept_when = Expr{ .And = @constCast(&[_]*const Expr{ &tab_scope, &accept_either }) };
const jump_when = Expr{ .And = @constCast(&[_]*const Expr{ &tab_scope, &keys.tab_jump }) };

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
    action.keybindings = &.{.{
        .id = action.command.id,
        .weight = 200,
        .when = &accept_when,
        .bindings = .{ .primary = @backingInt(KeyCode.Tab) },
    }};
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
    action.keybindings = &.{.{
        .id = action.command.id,
        .weight = @backingInt(Weight.EditorContrib) + 90,
        .when = &editor_scope,
        .bindings = .{ .primary = @backingInt(KeyCode.Escape) },
    }};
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
    action.keybindings = &.{.{
        .id = action.command.id,
        .weight = 201,
        .when = &jump_when,
        .bindings = .{ .primary = @backingInt(KeyCode.Tab) },
    }};
    action.menus = &.{.{ .id = menu.InlineEditsActions, .group = "primary", .order = 1, .when = &keys.not_at_edit }};
    break :blk action;
};

fn jumpToNextEdit(editor: ICodeEditor) !void {
    const controller = editor.getInstantiatedContribution(Controller) orelse return;
    _ = try controller.jump();
}
