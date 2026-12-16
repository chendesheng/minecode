// Port of the command metadata and configuration types from
// `src/vs/editor/contrib/dropOrPasteInto/browser/dropIntoEditorContribution.ts`.
//
// The terminal keeps the existing palette entry for the selector.
// The shared editor composition supplies the per-editor registry.
const controller = @import("dropIntoEditorController.zig");
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;

pub fn registerEditorContribution(editor: anytype) !void {
    try editor.registerEditorContribution(controller.DropIntoEditorController, .before_first_interaction);
}

pub const changeDropTypeAction = EditorCommand.action(.{
    .id = controller.changeDropTypeCommandId,
    .title = "Show Drop Options...",
}, false, changeDropType);

fn changeDropType(editor: ICodeEditor) !void {
    const contribution = editor.getContribution(controller.DropIntoEditorController) orelse return;
    if (contribution.session) |*session| session.changeDropType();
}

/// Upstream `PreferredDropConfiguration` is a hierarchical kind string.
pub const PreferredDropConfiguration = []const u8;
