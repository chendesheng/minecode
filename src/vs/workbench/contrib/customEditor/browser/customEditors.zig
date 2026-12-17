// Port of CustomEditorService.getActiveCustomEditorId in
// src/vs/workbench/contrib/customEditor/browser/customEditors.ts.
// The terminal mounts a static custom editor on a retained file pane.
// Its view type belongs to the pane, since other groups can show the source.
const custom = @import("../common/customEditor.zig");
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;

pub const active_custom_editor_context_key_provider = @import("../../../services/editor/common/editorGroupsService.zig").IEditorGroupContextKeyProvider{
    .context_key = custom.CONTEXT_ACTIVE_CUSTOM_EDITOR_ID,
    .default = .{ .string = "" },
    .get_group_context_key_value = groupValue,
};

fn groupValue(pane: ?@import("../../../common/editor.zig").IVisibleEditorPane) @import("../../../../platform/contextkey/common/contextkey.zig").ContextKeyValue {
    return .{ .string = if (pane) |p| getActiveCustomEditorId(p.input, p.custom_editor_view_type) else "" };
}

pub fn getActiveCustomEditorId(input: ?*const EditorInput, view_type: ?[]const u8) []const u8 {
    const active = input orelse return "";
    if (active.resource == null) return "";
    if (view_type) |id| return id;
    return if (custom.isCustomEditorCompatibleInput(active)) active.custom_editor_view_type.? else "";
}
