// Port of src/vs/workbench/contrib/customEditor/test/browser/customEditorService.test.ts.
const std = @import("std");
const EditorInput = @import("../../../../common/editor/editorInput.zig").EditorInput;
const activeCustomEditorId = @import("../../browser/customEditors.zig").getActiveCustomEditorId;

test "activeCustomEditorId reports built-in editors that replaced a custom editor" {
    var input = EditorInput.init(std.testing.allocator, "testEditor");
    defer input.deinit();
    input.editor_id = "testEditor";
    input.resource = "/test/readme.md";
    try std.testing.expectEqualStrings("", activeCustomEditorId(&input, null));
    try std.testing.expectEqualStrings("test.preview", activeCustomEditorId(&input, "test.preview"));
    input.custom_editor_view_type = "test.replacedCustomEditor";
    try std.testing.expectEqualStrings("test.replacedCustomEditor", activeCustomEditorId(&input, null));
    input.resource = null;
    try std.testing.expectEqualStrings("", activeCustomEditorId(&input, null));
    try std.testing.expectEqualStrings("", activeCustomEditorId(null, null));
}
