// Port of src/vs/editor/contrib/tokenization/browser/tokenization.ts.
// The elapsed time is reported in the editor status instead of a browser console.
const std = @import("std");
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;
const time = @import("../../../../base/common/timeCompat.zig");

pub const force_retokenize_action = EditorCommand.action(.{
    .id = "editor.action.forceRetokenize",
    .title = "Force Retokenize",
    .category = "Developer",
}, false, forceRetokenize);

fn forceRetokenize(editor: ICodeEditor) !void {
    const model = editor.getModel() orelse return;
    model.resetTokenization();
    const start = time.milliTimestamp(editor.clockIo());
    model.forceTokenization(model.getLineCount());
    var message: [80]u8 = undefined;
    editor.setMessage(try std.fmt.bufPrint(&message, "Tokenization took {d} ms", .{time.milliTimestamp(editor.clockIo()) - start}));
}
