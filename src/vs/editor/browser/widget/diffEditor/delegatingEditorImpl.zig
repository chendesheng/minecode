// Port of `src/vs/editor/browser/widget/diffEditor/delegatingEditorImpl.ts`.
// Zig represents the abstract editor delegate with a context and target getter.
const browser = @import("../../editorBrowser.zig");

pub fn forTarget(context: *anyopaque, get_target: *const fn (*anyopaque) ?browser.ICodeEditor) browser.DelegatingEditor {
    return .{ .context = context, .get_target_editor = get_target };
}
