// Port of the command metadata and configuration types from
// `src/vs/editor/contrib/dropOrPasteInto/browser/copyPasteContribution.ts`.
//
// The terminal keeps the existing palette entry for the selector.
// The shared editor composition supplies the per-editor registry.
const controller = @import("copyPasteController.zig");
const ICodeEditor = @import("../../../browser/editorBrowser.zig").ICodeEditor;
const EditorCommand = @import("../../../browser/editorExtensions.zig").EditorCommand;

pub fn registerEditorContribution(editor: anytype) !void {
    try editor.registerEditorContribution(controller.CopyPasteController, .eager);
}

pub const changePasteTypeAction = EditorCommand.action(.{
    .id = controller.changePasteTypeCommandId,
    .title = "Show Paste Options...",
}, false, changePasteType);

fn changePasteType(editor: ICodeEditor) !void {
    const contribution = editor.getContribution(controller.CopyPasteController) orelse return;
    if (contribution.session) |*session| session.changePasteType();
}

pub const pasteAsCommandId = "editor.action.pasteAs";

/// Upstream `PreferredPasteConfiguration` is a hierarchical kind string.
pub const PreferredPasteConfiguration = []const u8;
