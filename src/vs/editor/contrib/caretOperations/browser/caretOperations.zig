// Port of the action metadata from
// `src/vs/editor/contrib/caretOperations/browser/caretOperations.ts`.
const editor_extensions = @import("../../../browser/editorExtensions.zig");
const EditorAction = editor_extensions.EditorAction;

pub const MoveCaretLeftAction = struct {
    pub const id = "editor.action.moveCarretLeftAction";
    pub const label = "Move Selected Text Left";
    pub const description = "Move Selected Text Left";

    pub fn action(context: *anyopaque, run: *const fn (*anyopaque) anyerror!void) EditorAction {
        return EditorAction.init(.{ .id = id, .label = label, .description = description, .context = context, .run = run });
    }
};

pub const MoveCaretRightAction = struct {
    pub const id = "editor.action.moveCarretRightAction";
    pub const label = "Move Selected Text Right";
    pub const description = "Move Selected Text Right";

    pub fn action(context: *anyopaque, run: *const fn (*anyopaque) anyerror!void) EditorAction {
        return EditorAction.init(.{ .id = id, .label = label, .description = description, .context = context, .run = run });
    }
};

const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorCommand = editor_extensions.EditorCommand;
const actions = @import("../../../../platform/actions/common/actions.zig");
const ICommand = @import("../../../common/editorCommon.zig").ICommand;
const MoveCaretCommand = @import("moveCaretCommand.zig").MoveCaretCommand;

fn move(comptime left: bool) fn (*Editor) anyerror!void {
    return struct {
        fn run(editor: *Editor) !void {
            const selections = try editor.getSelections();
            defer editor.allocator.free(selections);
            const commands = try editor.allocator.alloc(MoveCaretCommand, selections.len);
            defer editor.allocator.free(commands);
            const interfaces = try editor.allocator.alloc(?ICommand, selections.len);
            defer editor.allocator.free(interfaces);
            for (selections, commands, interfaces) |selection, *command, *iface| {
                command.* = MoveCaretCommand.init(selection, left);
                iface.* = command.interface();
            }
            try editor.executeEditorCommands(interfaces);
        }
    }.run;
}

pub const editor_actions = [_]actions.Action2{
    EditorCommand.action(.{ .id = MoveCaretLeftAction.id, .title = MoveCaretLeftAction.label, .precondition = &EditorCommand.writable }, true, move(true)),
    EditorCommand.action(.{ .id = MoveCaretRightAction.id, .title = MoveCaretRightAction.label, .precondition = &EditorCommand.writable }, true, move(false)),
};
