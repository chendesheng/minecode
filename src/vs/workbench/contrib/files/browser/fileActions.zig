// Port of FocusFilesExplorer from src/vs/workbench/contrib/files/browser/fileActions.ts.
const actions = @import("../../../../platform/actions/common/actions.zig");
const Accessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const pane_composite = @import("../../../services/panecomposite/browser/panecomposite.zig");

pub const focus_files_explorer: actions.Action2 = .{
    .command = .{ .id = "workbench.files.action.focusFilesExplorer", .title = "Focus on Files Explorer", .category = "File" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = focus,
};

fn focus(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(pane_composite.pane_composite_part_service_id);
    _ = try service.openPaneComposite("explorer", .sidebar, true);
}

pub const show_active_file_in_explorer: actions.Action2 = .{
    .command = .{ .id = "workbench.files.action.showActiveFileInExplorer", .title = "Reveal Active File in Explorer View", .category = "File" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = showActive,
};

fn showActive(_: *anyopaque, accessor: Accessor) !void {
    const editors = try accessor.get(@import("../../../services/editor/common/editorService.zig").editor_service_id);
    const resource = @import("files.zig").originalResource(editors.activeEditor() orelse return) orelse return;
    try @import("fileCommands.zig").revealResource(accessor, resource);
}
