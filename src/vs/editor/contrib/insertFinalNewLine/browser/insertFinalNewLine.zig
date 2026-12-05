// Port of the action registration from `src/vs/editor/contrib/insertFinalNewLine/browser/insertFinalNewLine.ts`.

const ActionEditor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const ActionCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const action_registry = @import("../../../../platform/actions/common/actions.zig");

pub const editor_actions = [_]action_registry.Action2{
    ActionCommand.action(.{ .id = "editor.action.insertFinalNewLine", .title = "Insert Final New Line", .category = "Editor", .precondition = &ActionCommand.writable }, true, insertFinalNewLine),
};

const InsertFinalNewLineCommand = @import("insertFinalNewLineCommand.zig").InsertFinalNewLineCommand;
const ICommand = @import("../../../common/editorCommon.zig").ICommand;

pub fn insertFinalNewLine(self: *ActionEditor) !void {
    if (self.read_only) return error.ReadOnly;
    const selection = self.modelSelection();
    self.closeTypingGroup();

    var command = InsertFinalNewLineCommand.init(selection);
    try self.executeCommands(&[_]?ICommand{command.interface()});
}
