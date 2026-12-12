// Port of src/vs/workbench/services/editor/common/editorGroupFinder.ts.
// The terminal mounts a group view synchronously. Its single-window group
// service owns both the split grid and the temporary modal group.
const std = @import("std");
const editor = @import("editorService.zig");
const IConfigurationService = @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService;

pub fn findGroup(groups: anytype, configuration: ?*IConfigurationService, options: editor.OpenOptions) !void {
    const part = groups.part;
    const preferred = options.preferred_group;
    if (preferred == .source) return;
    const setting = if (configuration) |config| config.getString(editor.USE_MODAL_EDITOR_SETTING) else null;
    const mode = setting orelse "some";
    const all = std.mem.eql(u8, mode, "all");
    if ((preferred == .modal and !std.mem.eql(u8, mode, "off")) or (preferred == .active and all)) {
        part.modal.use_modal_for_all = all;
        const view = try part.createModalEditorPart();
        part.service.activateGroup(view.group);
        return;
    }
    if (part.modal.view != null) {
        if (options.preserve_focus) {
            part.service.activateGroup(part.service.mainGroup());
        } else {
            try groups.closeModalEditor();
            if (part.modal.view != null) return error.EditorCloseCancelled;
        }
    }
    if (preferred == .side) {
        const direction = groups.preferredSideBySideDirection();
        const source = part.activeView() orelse return error.GroupPaneMissing;
        const destination = try part.findGroup(.{ .direction = direction }, source, false) orelse try groups.newEmptyGroup(direction);
        part.service.activateGroup(destination.group);
    }
}
