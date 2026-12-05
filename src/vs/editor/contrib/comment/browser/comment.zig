const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const std = @import("std");
// Port of the portable comment actions and helpers from `src/vs/editor/contrib/comment/browser/comment.ts`.
const language_configuration_registry = @import("../../../common/languages/languageConfigurationRegistry.zig");
const ICommentsConfiguration = language_configuration_registry.ICommentsConfiguration;
const LanguageService = @import("../../../common/services/languageService.zig").LanguageService;

/// Resolves the comment configuration for `languageId` from the model language
/// service. The full upstream `ILanguageConfigurationService` is not ported;
/// this is the portable subset the comment commands need.
pub fn commentsFor(language_service: *LanguageService, language_id: []const u8) ?ICommentsConfiguration {
    const config = language_service.getLanguageConfiguration(language_id) orelse return null;
    return language_configuration_registry.ResolvedLanguageConfiguration._handleComments(config);
}

const ActionEditor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ActionCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const action_registry = @import("../../../../platform/actions/common/actions.zig");

pub const editor_actions = [_]action_registry.Action2{
    ActionCommand.action(.{ .id = "editor.action.commentLine", .title = "Toggle Line Comment", .category = "Editor", .precondition = &ActionCommand.writable }, true, toggleLineComment),
    lineCommentAction("editor.action.addCommentLine", "Add Line Comment", .ForceAdd, .KeyC),
    lineCommentAction("editor.action.removeCommentLine", "Remove Line Comment", .ForceRemove, .KeyU),
    ActionCommand.action(.{ .id = "editor.action.blockComment", .title = "Toggle Block Comment", .category = "Editor", .precondition = &ActionCommand.writable }, true, toggleBlockComment),
};

const codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const context = @import("../../../../platform/contextkey/common/contextkey.zig");
const text_focus = context.Expr{ .Defined = "editorTextFocus" };
const CommentType = @import("lineCommentCommand.zig").Type;

fn lineCommentAction(comptime id: []const u8, comptime title: []const u8, comptime mode: CommentType, comptime key: codes.KeyCode) action_registry.Action2 {
    var action = ActionCommand.action(.{ .id = id, .title = title, .category = "Editor", .precondition = &ActionCommand.writable }, true, struct {
        fn run(editor: ICodeEditor) !void {
            try lineComment(editor, mode);
        }
    }.run);
    action.keybindings = &.{.{
        .id = id,
        .weight = @backingInt(bindings.KeybindingWeight.EditorContrib),
        .when = &text_focus,
        .bindings = .{ .primary = codes.KeyChord(codes.KeyMod.CtrlCmd | @backingInt(codes.KeyCode.KeyK), codes.KeyMod.CtrlCmd | @backingInt(key)) },
    }};
    return action;
}

const LineCommentCommand = @import("lineCommentCommand.zig").LineCommentCommand;
const BlockCommentCommand = @import("blockCommentCommand.zig").BlockCommentCommand;
const ICommand = @import("../../../common/editorCommon.zig").ICommand;

pub fn toggleLineComment(self: ICodeEditor) !void {
    try lineComment(self, .Toggle);
}

pub fn lineComment(self: ICodeEditor, comment_type: CommentType) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    const rule = self.commentRule() orelse {
        const message = try std.fmt.allocPrint(self.allocator, "No comment configuration for {s}", .{(self.getModel() orelse return).getLanguageId()});
        defer self.allocator.free(message);
        self.setMessage(message);
        return;
    };
    if (rule.lineComment == null and rule.blockComment == null) {
        const message = try std.fmt.allocPrint(self.allocator, "Comments are not supported for {s}", .{(self.getModel() orelse return).getLanguageId()});
        defer self.allocator.free(message);
        self.setMessage(message);
        return;
    }

    self.closeTypingGroup();
    const selections = try self.getSelections();
    defer self.allocator.free(selections);

    const commands = try self.allocator.alloc(LineCommentCommand, selections.len);
    defer self.allocator.free(commands);
    const interfaces = try self.allocator.alloc(?ICommand, selections.len);
    defer self.allocator.free(interfaces);

    for (selections, 0..) |selection, i| {
        commands[i] = LineCommentCommand.init(
            self.allocator,
            (self.getDocument() orelse return).language_service,
            selection,
            self.cursorConfiguration().indentSize,
            comment_type,
            true,
            true,
            false,
        );
        interfaces[i] = commands[i].interface();
    }

    try self.executeEditorCommands(interfaces);
}

pub fn toggleBlockComment(self: ICodeEditor) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    const rule = self.commentRule() orelse {
        const message = try std.fmt.allocPrint(self.allocator, "No comment configuration for {s}", .{(self.getModel() orelse return).getLanguageId()});
        defer self.allocator.free(message);
        self.setMessage(message);
        return;
    };
    if (rule.blockComment == null) {
        const message = try std.fmt.allocPrint(self.allocator, "Block comments are not supported for {s}", .{(self.getModel() orelse return).getLanguageId()});
        defer self.allocator.free(message);
        self.setMessage(message);
        return;
    }

    self.closeTypingGroup();
    const selections = try self.getSelections();
    defer self.allocator.free(selections);

    const commands = try self.allocator.alloc(BlockCommentCommand, selections.len);
    defer self.allocator.free(commands);
    const interfaces = try self.allocator.alloc(?ICommand, selections.len);
    defer self.allocator.free(interfaces);

    for (selections, 0..) |selection, i| {
        commands[i] = BlockCommentCommand.init(self.allocator, selection, true, (self.getDocument() orelse return).language_service);
        interfaces[i] = commands[i].interface();
    }

    try self.executeEditorCommands(interfaces);
}

pub const shortcuts = [_]ActionEditor.ShortcutAction{
    ActionEditor.ShortcutAction.init("editor.action.commentLine", toggleLineComment),
    ActionEditor.ShortcutAction.init("editor.action.blockComment", toggleBlockComment),
};
