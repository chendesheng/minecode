// Port of `src/vs/editor/contrib/stickyScroll/browser/stickyScrollContribution.ts`.
// The editor owns the controller. The native overlay attaches with the view.
const Editor = @import("../../../browser/widget/codeEditor/codeEditorWidgetTerminal.zig").Editor;
const StickyScrollController = @import("stickyScrollController.zig").StickyScrollController;

pub fn install(editor: *Editor) !void {
    try editor.registerEditorContribution(StickyScrollController, .after_first_render);
}
