// Port of src/vs/workbench/services/editor/common/editorGroupFinder.ts.
// The terminal mounts a group view synchronously. Its single-window group
// service owns both the split grid and the temporary modal group.
const std = @import("std");
const editor = @import("editorService.zig");
const EditorGroup = @import("editorGroupsService.zig").EditorGroup;
const IConfigurationService = @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService;

/// Resolves the preferred target group. `null` means the caller should use
/// the current active group (the modal/active branches leave it in place).
pub fn findGroup(groups: anytype, configuration: ?*IConfigurationService, options: editor.OpenOptions) !?*EditorGroup {
    const part = groups.part;
    const preferred = options.preferred_group;
    if (preferred == .source) return null;
    const setting = if (configuration) |config| config.getString(editor.USE_MODAL_EDITOR_SETTING) else null;
    const mode = setting orelse "some";
    const all = std.mem.eql(u8, mode, "all");
    if ((preferred == .modal and !std.mem.eql(u8, mode, "off")) or (preferred == .active and all)) {
        const view = try part.createModalEditorPart();
        part.service.activateGroup(view.group);
        return view.group;
    }
    // A numeric preferred group takes precedence over revealIfOpen, even
    // when the same input is currently visible in a different group.
    var specific = if (preferred == .specific) part.service.getGroup(preferred.specific) else null;
    if (part.modal.view) |modal| {
        if (preferred == .specific and all) return specific;
        if (specific == modal.group) specific = part.service.mainGroup();
        if (options.preserve_focus) {
            part.service.activateGroup(part.service.mainGroup());
        } else {
            try groups.closeModalEditor();
            if (part.modal.view != null) return error.EditorCloseCancelled;
        }
    }
    if (preferred == .specific) return specific;
    if (preferred == .side) {
        const direction = groups.preferredSideBySideDirection();
        const source = part.activeView() orelse return error.GroupPaneMissing;
        const destination = if (try part.findGroup(.{ .direction = direction }, source, false)) |existing| existing else if (options.preserve_focus) blk: {
            // `GroupActions.newEmptyGroup` focuses the new pane. Preserving
            // focus must not: create the view directly and keep the source
            // group active. The caller passes this target explicitly to
            // EditorGroupsService.openEditor, which skips activation.
            const view = try part.addGroupInactive(source, direction);
            break :blk view;
        } else try groups.newEmptyGroup(direction);
        if (!options.preserve_focus) part.service.activateGroup(destination.group);
        return destination.group;
    }
    return null;
}
