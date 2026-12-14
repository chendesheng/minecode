// Port of `src/vs/workbench/services/editor/common/editorPaneService.ts`.
const event = @import("../../../../base/common/event.zig");

pub const editor_pane_service_id = @import("../../../../platform/instantiation/common/instantiation.zig").ServiceIdentifier(IEditorPaneService, "editorPaneService");

pub const IEditorPaneService = struct {
    context: *anyopaque,
    on_will_instantiate_editor_pane: *event.Emitter([]const u8),
    did_instantiate: *const fn (*anyopaque, []const u8) bool,

    pub fn didInstantiateEditorPane(self: IEditorPaneService, id: []const u8) bool {
        return self.did_instantiate(self.context, id);
    }
};
