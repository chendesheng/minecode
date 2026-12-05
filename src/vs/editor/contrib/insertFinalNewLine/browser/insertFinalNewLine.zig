// Port of the action registration from `src/vs/editor/contrib/insertFinalNewLine/browser/insertFinalNewLine.ts`.

const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const ActionCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const action_registry = @import("../../../../platform/actions/common/actions.zig");

pub const editor_actions = [_]action_registry.Action2{
    ActionCommand.action(.{ .id = "editor.action.insertFinalNewLine", .title = "Insert Final New Line", .category = "Editor", .precondition = &ActionCommand.writable }, true, insertFinalNewLine),
};

const InsertFinalNewLineCommand = @import("insertFinalNewLineCommand.zig").InsertFinalNewLineCommand;
const ICommand = @import("../../../common/editorCommon.zig").ICommand;

pub fn insertFinalNewLine(self: ICodeEditor) !void {
    if (self.isReadOnly()) return error.ReadOnly;
    const selection = self.getSelection();
    self.closeTypingGroup();

    var command = InsertFinalNewLineCommand.init(selection);
    try self.executeEditorCommands(&[_]?ICommand{command.interface()});
}
