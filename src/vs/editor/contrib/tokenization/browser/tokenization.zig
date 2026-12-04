// Port of src/vs/editor/contrib/tokenization/browser/tokenization.ts.
// The elapsed time is reported in the editor status instead of a browser console.
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const time = @import("../../../../base/common/timeCompat.zig");

pub const force_retokenize_action = EditorCommand.action(.{
    .id = "editor.action.forceRetokenize",
    .title = "Force Retokenize",
    .category = "Developer",
}, false, forceRetokenize);

fn forceRetokenize(editor: *Editor) !void {
    const model = editor.getModel() orelse return;
    model.resetTokenization();
    const start = time.milliTimestamp(editor.clockIo());
    model.forceTokenization(model.getLineCount());
    editor.setMessage("Tokenization took {d} ms", .{time.milliTimestamp(editor.clockIo()) - start});
}
