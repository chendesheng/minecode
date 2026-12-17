// Port of the compatible input and active editor key in
// src/vs/workbench/contrib/customEditor/common/customEditor.ts.
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;

pub const CONTEXT_ACTIVE_CUSTOM_EDITOR_ID = "activeCustomEditorId";

pub fn isCustomEditorCompatibleInput(input: ?*const EditorInput) bool {
    const value = input orelse return false;
    return value.custom_editor_view_type != null and value.resource != null;
}
