// Port of the Explorer and comparison actions from
// src/vs/workbench/contrib/files/browser/fileActions.ts and the Explorer
// context-menu registrations from fileActions.contribution.ts.
//
// Cut/copy/paste use the in-memory resource clipboard contract added to
// IClipboardService; paste operates on clipboard resources (native FileList
// paste is a browser-only host feature). `incrementFileName` ports the simple
// and smart naming suites. When `explorer.incrementalNaming` is `disabled` an
// existing destination is overwritten directly instead of prompting through a
// dialog; the rest of the paste path mirrors upstream bulk edits and cut-state
// clearing. Context-menu clipboard/dialog behavior stays in the command
// handlers rather than the native host adapter. Minecode adds the Explorer
// center-selection action for its zz keybinding.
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

const std = @import("std");
const files = @import("files.zig");
const editor = @import("../../../services/editor/common/editorService.zig");
const workspace = @import("../../../services/workspaces/common/workspaceContextService.zig");
const quick = @import("../../../../platform/quickinput/common/quickInput.zig");
const keys = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");
const notify = @import("../../../../platform/notification/common/notification.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const bulk = @import("../../../../editor/browser/services/bulkEditService.zig");
const languages = @import("../../../../editor/common/languages.zig");
const views = @import("../../../services/views/common/viewsService.zig");
const Sidebar = @import("views/explorerView.zig").Sidebar;
const explorer_model = @import("../common/explorerModel.zig");
const ExplorerItem = explorer_model.ExplorerItem;
const files_mod = @import("../../../../platform/files/common/files.zig");
const working_copy_file = @import("../../../services/workingCopy/common/workingCopyFileService.zig");
const files_configuration_mod = @import("../../../services/filesConfiguration/common/filesConfigurationService.zig");
const clipboard_mod = @import("../../../../platform/clipboard/common/clipboardService.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const platform = @import("../../../../base/common/platform.zig");
const extpath = @import("../../../../base/common/extpath.zig");
const strings = @import("../../../../base/common/strings.zig");
const severity_mod = @import("../../../../base/common/severity.zig");
const workbench_views = @import("../../../common/views.zig");
const Expr = @import("../../../../platform/contextkey/common/contextkey.zig").Expr;
const active: Expr = .{ .Defined = "activeEditor" };
const has_folder: Expr = .{ .Greater = .{ .key = "workspaceFolderCount", .value = .{ .number = 0 } } };
const can_toggle: Expr = .{ .Defined = "activeEditorCanToggleReadonly" };
const not_sessions: Expr = .{ .Not = "isSessionsWindow" };
const new_file_precondition: Expr = .{ .And = @constCast(&[_]*const Expr{ &has_folder, &not_sessions }) };
const folders_view_visible: Expr = .{ .Defined = "foldersViewVisible" };
const files_explorer_focus: Expr = .{ .Defined = "filesExplorerFocus" };
const no_input_focus: Expr = .{ .Not = "inputFocus" };
const not_explorer_root: Expr = .{ .Not = "explorerResourceIsRoot" };
const explorer_is_root: Expr = .{ .Defined = "explorerResourceIsRoot" };
const explorer_is_folder: Expr = .{ .Defined = "explorerResourceIsFolder" };
const not_explorer_folder: Expr = .{ .Not = "explorerResourceIsFolder" };
const not_readonly: Expr = .{ .Not = "explorerResourceReadonly" };
const parent_not_readonly: Expr = .{ .Not = "explorerResourceParentReadonly" };
const moveable_to_trash: Expr = .{ .Defined = "explorerResourceMoveableToTrash" };
const not_moveable_to_trash: Expr = .{ .Not = "explorerResourceMoveableToTrash" };
const files_explorer_focus_condition: Expr = .{ .And = @constCast(&[_]*const Expr{ &folders_view_visible, &files_explorer_focus, &no_input_focus }) };
const rename_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &files_explorer_focus_condition, &not_explorer_root, &not_readonly }) };
const move_to_trash_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &files_explorer_focus_condition, &moveable_to_trash }) };
const delete_default_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &files_explorer_focus_condition, &not_moveable_to_trash }) };
const create_folder_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &explorer_is_folder, &not_readonly }) };
const create_file_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_explorer_folder, &parent_not_readonly }) };
const can_create_when: Expr = .{ .Or = @constCast(&[_]*const Expr{ &create_folder_when, &create_file_when }) };
const explorer_view_title_when: Expr = .{ .Equals = .{ .key = "view", .value = .{ .string = "workbench.explorer.fileView" } } };
const explorer_context_menu_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_explorer_root, &moveable_to_trash }) };
const explorer_context_delete_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_explorer_root, &not_moveable_to_trash }) };
const explorer_commands_weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib) + 10;
const explorer_resource_set: Expr = .{ .Defined = "resourceSet" };
const is_file_system_resource: Expr = .{ .Defined = "isFileSystemResource" };
const explorer_resource_cut: Expr = .{ .Defined = "explorerResourceCut" };
const file_copied: Expr = .{ .Defined = "fileCopied" };
const resource_selected_for_compare: Expr = .{ .Defined = "resourceSelectedForCompare" };
const explorer_available_editor_ids: Expr = .{ .Defined = "explorerResourceAvailableEditorIds" };
const list_double_selection: Expr = .{ .Defined = "listDoubleSelection" };
const not_list_double_selection: Expr = .{ .Not = "listDoubleSelection" };
const workbench_state_workspace: Expr = .{ .Equals = .{ .key = "workbenchState", .value = .{ .string = "workspace" } } };
const enter_multi_root_support: Expr = .{ .Defined = "enterMultiRootWorkspaceSupport" };
const workspace_root_support: Expr = .{ .Or = @constCast(&[_]*const Expr{ &enter_multi_root_support, &workbench_state_workspace }) };
const workspace_folder_count_nonzero: Expr = .{ .Greater = .{ .key = "workspaceFolderCount", .value = .{ .number = 0 } } };
const cut_menu_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_explorer_root, &not_readonly }) };
const copy_menu_when: Expr = .{ .And = @constCast(&[_]*const Expr{&not_explorer_root}) };
const paste_precondition: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_readonly, &file_copied }) };
const cut_keybinding_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &files_explorer_focus_condition, &not_explorer_root, &not_readonly }) };
const copy_keybinding_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &files_explorer_focus_condition, &not_explorer_root }) };
const paste_keybinding_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &files_explorer_focus_condition, &not_readonly }) };
const cancel_cut_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &files_explorer_focus_condition, &explorer_resource_cut }) };
const open_to_side_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_explorer_folder, &explorer_resource_set }) };
const open_with_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_explorer_folder, &explorer_available_editor_ids }) };
const compare_files_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_explorer_folder, &explorer_resource_set, &resource_selected_for_compare, &not_list_double_selection }) };
const select_for_compare_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_explorer_folder, &explorer_resource_set, &not_list_double_selection }) };
const compare_selected_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &not_explorer_folder, &explorer_resource_set, &list_double_selection }) };
const add_root_folder_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &explorer_is_root, &workspace_root_support }) };
const remove_root_folder_when: Expr = .{ .And = @constCast(&[_]*const Expr{ &explorer_is_root, &explorer_is_folder, &workspace_folder_count_nonzero, &workspace_root_support }) };

const fileAction = actions.paletteAction;

pub const file_actions = [_]actions.Action2{
    fileAction("File", "workbench.files.action.compareWithClipboard", "Compare Active File with Clipboard", compareClipboard, &not_sessions, .{ .primary = keys.KeyChord(keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyK), @backingInt(keys.KeyCode.KeyC)) }),
    fileAction("File", "workbench.files.action.compareFileWith", "Compare Active File With...", compareWith, &active, null),
    fileAction("File", "workbench.files.action.compareNewUntitledTextFiles", "Compare New Untitled Text Files", compareUntitled, &not_sessions, null),
    fileAction("File", "explorer.newFile", "New File...", newFile, &new_file_precondition, null),
    fileAction("File", "explorer.newFolder", "New Folder...", newFolder, &new_file_precondition, null),
    fileAction("File", "workbench.action.files.showOpenedFileInNewWindow", "Open Active Editor in New Empty Workspace", openInNewWindow, &not_sessions, null),
    fileAction("File", "workbench.action.files.resetActiveEditorReadonlyInSession", "Reset Active Editor Read-only in Session", resetReadonly, &can_toggle, null),
};

pub const rename_file_action: actions.Action2 = .{
    .command = .{ .id = "renameFile", .title = "Rename...", .precondition = &not_readonly },
    .f1 = false,
    .menus = &.{.{ .id = actions.menu_ids.ExplorerContext, .group = "7_modification", .order = 10, .when = &not_explorer_root }},
    .keybindings = &.{.{
        .weight = explorer_commands_weight,
        .when = &rename_when,
        .bindings = .{
            .primary = @backingInt(keys.KeyCode.F2),
            .mac = .{ .primary = @backingInt(keys.KeyCode.Enter) },
        },
    }},
    .context = @constCast(&{}),
    .run_fn = renameHandler,
};

pub const move_file_to_trash_action: actions.Action2 = .{
    .command = .{ .id = "moveFileToTrash", .title = "Delete" },
    .f1 = false,
    .menus = &.{.{
        .id = actions.menu_ids.ExplorerContext,
        .group = "7_modification",
        .order = 20,
        .when = &explorer_context_menu_when,
        .alt = .{ .id = "deleteFile", .title = "Delete Permanently" },
    }},
    .keybindings = &.{.{
        .weight = explorer_commands_weight,
        .when = &move_to_trash_when,
        .bindings = .{
            .primary = @backingInt(keys.KeyCode.Delete),
            .mac = .{
                .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.Backspace),
                .secondary = &.{@backingInt(keys.KeyCode.Delete)},
            },
        },
    }},
    .context = @constCast(&{}),
    .run_fn = moveFileToTrashHandler,
};

pub const delete_file_action: actions.Action2 = .{
    .command = .{ .id = "deleteFile", .title = "Delete Permanently" },
    .f1 = false,
    .menus = &.{.{
        .id = actions.menu_ids.ExplorerContext,
        .group = "7_modification",
        .order = 20,
        .when = &explorer_context_delete_when,
    }},
    .keybindings = &.{
        .{
            .weight = explorer_commands_weight,
            .when = &files_explorer_focus_condition,
            .bindings = .{
                .primary = keys.KeyMod.Shift | @backingInt(keys.KeyCode.Delete),
                .mac = .{ .primary = keys.KeyMod.CtrlCmd | keys.KeyMod.Alt | @backingInt(keys.KeyCode.Backspace) },
            },
        },
        .{
            .weight = explorer_commands_weight,
            .when = &delete_default_when,
            .bindings = .{
                .primary = @backingInt(keys.KeyCode.Delete),
                .mac = .{ .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.Backspace) },
            },
        },
    },
    .context = @constCast(&{}),
    .run_fn = deleteFileHandler,
};

pub const cut_file_action: actions.Action2 = .{
    .command = .{ .id = "filesExplorer.cut", .title = "Cut" },
    .f1 = false,
    .keybindings = &.{.{
        .weight = explorer_commands_weight,
        .when = &cut_keybinding_when,
        .bindings = .{ .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyX) },
    }},
    .context = @constCast(&{}),
    .run_fn = cutFileHandler,
};

pub const copy_file_action: actions.Action2 = .{
    .command = .{ .id = "filesExplorer.copy", .title = "Copy" },
    .f1 = false,
    .keybindings = &.{.{
        .weight = explorer_commands_weight,
        .when = &copy_keybinding_when,
        .bindings = .{ .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyC) },
    }},
    .context = @constCast(&{}),
    .run_fn = copyFileHandler,
};

pub const paste_file_action: actions.Action2 = .{
    .command = .{ .id = "filesExplorer.paste", .title = "Paste" },
    .f1 = false,
    .context = @constCast(&{}),
    .run_fn = pasteFileHandler,
};

pub const cancel_cut_action: actions.Action2 = .{
    .command = .{ .id = "filesExplorer.cancelCut", .title = "Cancel Cut" },
    .f1 = false,
    .keybindings = &.{.{
        .weight = explorer_commands_weight,
        .when = &cancel_cut_when,
        .bindings = .{ .primary = @backingInt(keys.KeyCode.Escape) },
    }},
    .context = @constCast(&{}),
    .run_fn = cancelCutHandler,
};

fn createFileFromExplorerAction(_: *anyopaque, accessor: Accessor) !void {
    try newFile(@constCast(&{}), accessor);
}

fn createFolderFromExplorerAction(_: *anyopaque, accessor: Accessor) !void {
    try newFolder(@constCast(&{}), accessor);
}

pub const create_file_from_explorer_action: actions.Action2 = .{
    .command = .{ .id = "workbench.files.action.createFileFromExplorer", .title = "New File...", .precondition = &can_create_when },
    .f1 = false,
    .menus = &.{.{ .id = actions.menu_ids.ViewTitle, .group = "navigation", .order = 10, .when = &explorer_view_title_when }},
    .context = @constCast(&{}),
    .run_fn = createFileFromExplorerAction,
};

pub const create_folder_from_explorer_action: actions.Action2 = .{
    .command = .{ .id = "workbench.files.action.createFolderFromExplorer", .title = "New Folder...", .precondition = &can_create_when },
    .f1 = false,
    .menus = &.{.{ .id = actions.menu_ids.ViewTitle, .group = "navigation", .order = 20, .when = &explorer_view_title_when }},
    .context = @constCast(&{}),
    .run_fn = createFolderFromExplorerAction,
};

pub const explorer_command_actions = [_]actions.Action2{
    .{
        .command = .{ .id = "explorer.centerSelection", .title = "Center Selection", .precondition = &files_explorer_focus_condition },
        .f1 = false,
        .context = @constCast(&{}),
        .run_fn = centerSelection,
    },
    create_file_from_explorer_action,
    create_folder_from_explorer_action,
    rename_file_action,
    move_file_to_trash_action,
    delete_file_action,
    cut_file_action,
    copy_file_action,
    paste_file_action,
    cancel_cut_action,
};

fn centerSelection(_: *anyopaque, accessor: Accessor) !void {
    const service = try accessor.get(views.views_service_id);
    const sidebar = service.getViewWithId(Sidebar) orelse return;
    sidebar.centerSelection();
}

/// Explorer context-menu entries matching `fileActions.contribution.ts`.
/// Rename/Delete entries are contributed by their Action2 descriptors above;
/// web-only Download/Upload are omitted because the browser file
/// import/export/remote layers are not ported.
pub fn registerExplorerMenus(menus: *actions.MenuRegistry) !void {
    const context = actions.menu_ids.ExplorerContext;
    try menus.appendMenuItem(context, .{
        .group = "navigation",
        .order = 4,
        .when = &explorer_is_folder,
        .command = .{ .id = "explorer.newFile", .title = "New File...", .precondition = &not_readonly },
    });
    try menus.appendMenuItem(context, .{
        .group = "navigation",
        .order = 6,
        .when = &explorer_is_folder,
        .command = .{ .id = "explorer.newFolder", .title = "New Folder...", .precondition = &not_readonly },
    });
    try menus.appendMenuItem(context, .{
        .group = "navigation",
        .order = 10,
        .when = &open_to_side_when,
        .command = .{ .id = "explorer.openToSide", .title = "Open to the Side" },
    });
    try menus.appendMenuItem(context, .{
        .group = "navigation",
        .order = 20,
        .when = &open_with_when,
        .command = .{ .id = "explorer.openWith", .title = "Open With..." },
    });
    try menus.appendMenuItem(context, .{
        .group = "3_compare",
        .order = 20,
        .when = &compare_files_when,
        .command = .{ .id = "compareFiles", .title = "Compare with Selected" },
    });
    try menus.appendMenuItem(context, .{
        .group = "3_compare",
        .order = 30,
        .when = &select_for_compare_when,
        .command = .{ .id = "selectForCompare", .title = "Select for Compare" },
    });
    try menus.appendMenuItem(context, .{
        .group = "3_compare",
        .order = 30,
        .when = &compare_selected_when,
        .command = .{ .id = "compareSelected", .title = "Compare Selected" },
    });
    try menus.appendMenuItem(context, .{
        .group = "5_cutcopypaste",
        .order = 8,
        .when = &cut_menu_when,
        .command = .{ .id = "filesExplorer.cut", .title = "Cut" },
    });
    try menus.appendMenuItem(context, .{
        .group = "5_cutcopypaste",
        .order = 10,
        .when = &copy_menu_when,
        .command = .{ .id = "filesExplorer.copy", .title = "Copy" },
    });
    try menus.appendMenuItem(context, .{
        .group = "5_cutcopypaste",
        .order = 20,
        .when = &explorer_is_folder,
        .command = .{ .id = "filesExplorer.paste", .title = "Paste", .precondition = &paste_precondition },
    });
    try menus.appendMenuItem(context, .{
        .group = "6_copypath",
        .order = 10,
        .when = &is_file_system_resource,
        .command = .{ .id = "copyFilePath", .title = "Copy Path" },
    });
    try menus.appendMenuItem(context, .{
        .group = "6_copypath",
        .order = 20,
        .when = &is_file_system_resource,
        .command = .{ .id = "copyRelativeFilePath", .title = "Copy Relative Path" },
    });
    try menus.appendMenuItem(context, .{
        .group = "2_workspace",
        .order = 10,
        .when = &add_root_folder_when,
        .command = .{ .id = "addRootFolder", .title = "Add Folder to Workspace..." },
    });
    try menus.appendMenuItem(context, .{
        .group = "2_workspace",
        .order = 30,
        .when = &remove_root_folder_when,
        .command = .{ .id = "removeRootFolder", .title = "Remove Folder from Workspace" },
    });
}

/// `^filesExplorer.paste`: the caret keeps the Explorer binding from
/// bubbling into the focused editor (upstream `registerKeybindingRule`).
pub fn registerExplorerKeybindings(registry: *bindings.KeybindingsRegistry) !void {
    _ = try registry.registerKeybindingRule(.{
        .id = "^filesExplorer.paste",
        .weight = explorer_commands_weight,
        .when = &paste_keybinding_when,
        .bindings = .{ .primary = keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyV) },
    });
}

fn compareClipboard(_: *anyopaque, accessor: Accessor) !void {
    const editors = try accessor.get(editor.editor_service_id);
    const resource = files.originalResource(editors.activeEditor() orelse return) orelse return;
    if (!std.mem.eql(u8, resource.scheme, "file") and !std.mem.eql(u8, resource.scheme, "untitled")) return;
    const a = (try accessor.get(workspace.workspace_context_service_id)).allocator;
    const clip = try (try accessor.get(@import("../../../../platform/clipboard/common/clipboardService.zig").clipboard_service_id)).readText(a);
    defer a.free(clip);
    try editors.openDiff(.{ .clipboard = .{ .resource = resource, .text = clip } }, .{ .resource = resource });
}

fn compareUntitled(_: *anyopaque, accessor: Accessor) !void {
    try (try accessor.get(editor.editor_service_id)).openDiff(.untitled, .untitled);
}

const ComparePick = struct {
    arena: std.heap.ArenaAllocator,
    original: std.Uri,
    editors: *editor.IEditorService,

    fn complete(context: *anyopaque, path: ?[]const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(context));
        const a = self.arena.child_allocator;
        defer a.destroy(self);
        defer self.arena.deinit();
        if (path) |p| try self.editors.openDiff(.{ .resource = self.original }, .{ .resource = .{ .scheme = "file", .path = .{ .raw = p } } });
    }
};

fn compareWith(_: *anyopaque, accessor: Accessor) !void {
    const editors = try accessor.get(editor.editor_service_id);
    const resource = files.originalResource(editors.activeEditor() orelse return) orelse return;
    const models = try accessor.get(@import("../../../../editor/common/services/resolverService.zig").text_model_service_id);
    if (!models.canHandleResource(resource)) return;
    const a = (try accessor.get(workspace.workspace_context_service_id)).allocator;
    const pending = try a.create(ComparePick);
    errdefer a.destroy(pending);
    pending.arena = .init(a);
    errdefer pending.arena.deinit();
    pending.original = try @import("../../../../base/common/stdUri.zig").clone(pending.arena.allocator(), resource);
    pending.editors = editors;
    try (try accessor.get(quick.quick_input_service_id)).quick_access.pickFile(.{ .context = pending, .complete = ComparePick.complete });
}

fn newFile(_: *anyopaque, accessor: Accessor) !void {
    try createExplorerItem(accessor, false);
}
fn newFolder(_: *anyopaque, accessor: Accessor) !void {
    try createExplorerItem(accessor, true);
}

fn openInNewWindow(_: *anyopaque, accessor: Accessor) !void {
    const editors = try accessor.get(editor.editor_service_id);
    const host = try accessor.get(@import("../../../services/host/browser/host.zig").host_service_id);
    if (editors.activeEditor()) |input| if (files.originalResource(input)) |resource| {
        if (std.mem.eql(u8, resource.scheme, "file")) {
            var arena = std.heap.ArenaAllocator.init((try accessor.get(workspace.workspace_context_service_id)).allocator);
            defer arena.deinit();
            return host.openWindow(.{ .file = try @import("../../../../base/common/stdUri.zig").fsPath(resource, arena.allocator()) });
        }
    };
    const dialog_service = try accessor.get(@import("../../../../platform/dialogs/common/dialogs.zig").dialog_service_id);
    _ = try dialog_service.prompt(.{ .message = "The active editor must contain an openable resource.", .buttons = &.{"OK"} }, .{ .context = @constCast(&{}), .complete = struct {
        fn done(_: *anyopaque, _: ?usize) void {}
    }.done });
}

fn resetReadonly(_: *anyopaque, accessor: Accessor) !void {
    const editors = try accessor.get(editor.editor_service_id);
    const resource = files.originalResource(editors.activeEditor() orelse return) orelse return;
    try (try accessor.get(@import("../../../services/filesConfiguration/common/filesConfigurationService.zig").service_id)).updateReadonly(resource, null);
}

const max_undo_file_size: usize = 5000000;
const confirm_delete_setting_key = "explorer.confirmDelete";

pub const FileNameValidation = struct {
    content: []u8,
    severity: severity_mod.Severity,

    pub fn deinit(self: FileNameValidation, allocator: std.mem.Allocator) void {
        allocator.free(self.content);
    }
};

/// The subset of `ExplorerItem` consumed by upstream `validateFileName`.
pub const FileNameTarget = struct {
    parent: ?*ExplorerItem,
    existing: ?*ExplorerItem,
    existing_name: []const u8,
    resource: []const u8,
};

fn getWellFormedFileName(raw: []const u8) []const u8 {
    var name = std.mem.trim(u8, raw, "\t");
    while (name.len > 0 and name[name.len - 1] == '/') name = name[0 .. name.len - 1];
    while (name.len > 0 and name[name.len - 1] == '\\') name = name[0 .. name.len - 1];
    return name;
}

fn utf16Length(value: []const u8) usize {
    var length: usize = 0;
    var offset: usize = 0;
    while (offset < value.len) {
        const bytes = std.unicode.utf8ByteSequenceLength(value[offset]) catch 1;
        const end = @min(offset + bytes, value.len);
        const scalar = std.unicode.utf8Decode(value[offset..end]) catch 0xfffd;
        length += if (scalar > 0xffff) 2 else 1;
        offset = end;
    }
    return length;
}

fn trimLongName(allocator: std.mem.Allocator, name: []const u8, escaped: bool) ![]u8 {
    var escaped_buffer: std.ArrayList(u8) = .empty;
    defer escaped_buffer.deinit(allocator);
    var source = name;
    if (escaped) {
        for (name) |byte| {
            if (byte == '*') try escaped_buffer.appendSlice(allocator, "\\*") else try escaped_buffer.append(allocator, byte);
        }
        source = escaped_buffer.items;
    }
    if (utf16Length(source) <= 255) return allocator.dupe(u8, source);
    var end: usize = 0;
    var units: usize = 0;
    var offset: usize = 0;
    while (offset < source.len) {
        const bytes = std.unicode.utf8ByteSequenceLength(source[offset]) catch 1;
        const next = @min(offset + bytes, source.len);
        const scalar = std.unicode.utf8Decode(source[offset..next]) catch 0xfffd;
        const width: usize = if (scalar > 0xffff) 2 else 1;
        if (units + width > 255) break;
        units += width;
        end = next;
        offset = next;
    }
    return std.fmt.allocPrint(allocator, "{s}...", .{source[0..end]});
}

/// Port of `validateFileName` from
/// `src/vs/workbench/contrib/files/browser/fileActions.ts`.
pub fn validateFileName(
    allocator: std.mem.Allocator,
    target: FileNameTarget,
    raw_name: ?[]const u8,
    os: platform.OperatingSystem,
) !?FileNameValidation {
    const name = getWellFormedFileName(raw_name orelse "");

    if (name.len == 0 or strings.trimJsWhitespace(name).len == 0) {
        return .{ .content = try allocator.dupe(u8, "A file or folder name must be provided."), .severity = .Error };
    }

    if (name[0] == '/' or name[0] == '\\') {
        return .{ .content = try allocator.dupe(u8, "A file or folder name cannot start with a slash."), .severity = .Error };
    }

    if (!std.mem.eql(u8, name, target.existing_name)) {
        if (target.parent) |parent| {
            if (parent.getChild(name)) |child| {
                if (child != target.existing) {
                    return .{
                        .content = try std.fmt.allocPrint(allocator, "A file or folder **{s}** already exists at this location. Please choose a different name.", .{name}),
                        .severity = .Error,
                    };
                }
            }
        }
    }

    var names = std.mem.tokenizeAny(u8, name, "/\\");
    while (names.next()) |segment| {
        if (!extpath.isValidBasename(segment, os == .Windows)) {
            const escaped = try trimLongName(allocator, name, true);
            defer allocator.free(escaped);
            return .{
                .content = try std.fmt.allocPrint(allocator, "The name **{s}** is not valid as a file or folder name. Please choose a different name.", .{escaped}),
                .severity = .Error,
            };
        }
    }

    var warning_names = std.mem.tokenizeAny(u8, name, "/\\");
    while (warning_names.next()) |segment| {
        if (strings.trimJsWhitespace(segment).len != segment.len) {
            return .{ .content = try allocator.dupe(u8, "Leading or trailing whitespace detected in file or folder name."), .severity = .Warning };
        }
    }
    return null;
}

fn itemIsEqualOrParent(resource: []const u8, other: []const u8) bool {
    const ignore_case = explorer_model.ignore_path_case;
    return files_mod.pathEqual(resource, other, ignore_case) or files_mod.isParent(resource, other, ignore_case);
}

fn pathSeparatorForJoin() []const u8 {
    return if (std.fs.path.sep == '\\') "/\\" else "/";
}

fn trimBasePath(base: []const u8) []const u8 {
    var end = base.len;
    while (end > 1) {
        const ch = base[end - 1];
        if (ch != '/' and !(std.fs.path.sep == '\\' and ch == '\\')) break;
        if (std.fs.path.sep == '\\' and end == 3 and base.len >= 2 and base[1] == ':') break;
        end -= 1;
    }
    return base[0..end];
}

/// Upstream `resources.joinPath` on the terminal's canonical path strings.
fn joinExplorerPath(allocator: std.mem.Allocator, base: []const u8, value: []const u8) ![]u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(allocator);
    try parts.append(allocator, trimBasePath(base));
    var segments = std.mem.tokenizeAny(u8, value, pathSeparatorForJoin());
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".")) continue;
        if (std.mem.eql(u8, segment, "..")) {
            if (parts.items.len > 1) _ = parts.pop();
            continue;
        }
        try parts.append(allocator, segment);
    }
    return std.fs.path.join(allocator, parts.items);
}

fn findExplorerItem(view: *Sidebar, path: []const u8) ?*ExplorerItem {
    for (view.model.roots.items) |root| {
        if (root.find(path)) |item| return item;
    }
    return null;
}

fn createExplorerItem(accessor: Accessor, folder: bool) !void {
    const ws = try accessor.get(workspace.workspace_context_service_id);
    const editors = try accessor.get(editor.editor_service_id);
    const view_service = try accessor.get(views.views_service_id);
    const sidebar = try view_service.openView(Sidebar, true);
    const roots = ws.getWorkspace().folders.items;
    if (roots.len == 0) {
        if (folder) return error.OpenFolderOrWorkspaceFirst;
        return editors.newUntitled(null);
    }
    const view = sidebar orelse return error.ExplorerViewUnavailable;

    var parent_folder: ?*ExplorerItem = null;
    if (view.tree.focusedElement()) |node| {
        parent_folder = if (node.is_directory) node else node.parent;
    }
    if (parent_folder == null) {
        if (view.model.roots.items.len == 0) return error.ExplorerRootMissing;
        parent_folder = view.model.roots.items[0];
    }
    const folder_item = parent_folder.?;
    const files_configuration = try accessor.get(files_configuration_mod.service_id);
    if (files_configuration.isReadonly(.{ .scheme = "file", .path = .{ .raw = folder_item.resource } })) {
        return error.ParentFolderIsReadonly;
    }

    const state = try ws.allocator.create(CreateState);
    state.* = .{
        .arena = .init(ws.allocator),
        .parent_folder = folder_item,
        .new_item = null,
        .folder = folder,
        .editors = editors,
        .views = view_service,
        .edits = try accessor.get(bulk.bulk_edit_service_id),
        .notifications = try accessor.get(notify.notification_service_id),
    };
    errdefer state.destroy();

    const new_item = try explorer_model.NewExplorerItem.create(ws.allocator, folder_item, folder);
    folder_item.addChild(new_item) catch |err| {
        new_item.destroy();
        return err;
    };
    state.new_item = new_item;
    folder_item.sortChildren(view.sort_order);

    const editable: workbench_views.IEditableData = .{
        .context = state,
        .validation_message = CreateState.validationMessage,
        .on_finish = CreateState.onFinish,
    };
    view.setEditable(new_item, editable) catch |err| {
        if (new_item.parent) |parent| parent.removeChild(new_item);
        state.new_item = null;
        new_item.destroy();
        return err;
    };
}

const CreateState = struct {
    arena: std.heap.ArenaAllocator,
    parent_folder: *ExplorerItem,
    new_item: ?*ExplorerItem,
    folder: bool,
    editors: *editor.IEditorService,
    views: *views.IViewsService,
    edits: *bulk.IBulkEditService,
    notifications: *notify.INotificationService,
    validation_buffer: [4096]u8 = undefined,
    effective_folder: bool = false,
    path: []const u8 = "",
    value: []const u8 = "",
    label: []const u8 = "",

    fn destroy(self: *CreateState) void {
        if (self.new_item) |item| {
            if (item.parent) |parent| parent.removeChild(item);
            item.destroy();
            self.new_item = null;
        }
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn validationMessage(context: *anyopaque, value: []const u8) ?workbench_views.EditableMessage {
        const self: *CreateState = @ptrCast(@alignCast(context));
        const item = self.new_item orelse return null;
        var fba = std.heap.FixedBufferAllocator.init(self.validation_buffer[0..]);
        const target: FileNameTarget = .{
            .parent = item.parent,
            .existing = item,
            .existing_name = item.name,
            .resource = item.resource,
        };
        const result = validateFileName(fba.allocator(), target, value, platform.OS) catch return null;
        if (result) |message| {
            return .{ .content = message.content, .severity = message.severity };
        }
        return null;
    }

    fn onFinish(context: *anyopaque, raw_value: []const u8, success: bool) void {
        const self: *CreateState = @ptrCast(@alignCast(context));
        const view = self.views.getViewWithId(Sidebar);
        if (self.new_item) |item| {
            if (item.parent) |parent| parent.removeChild(item);
            if (view) |sidebar| {
                if (sidebar.isEditable(item)) sidebar.setEditable(item, null) catch {};
            }
            self.new_item = null;
            item.destroy();
        }
        if (!success) {
            self.destroy();
            return;
        }
        const a = self.arena.allocator();
        self.value = a.dupe(u8, raw_value) catch {
            self.destroy();
            return;
        };
        self.effective_folder = self.folder or std.mem.endsWith(u8, self.value, "/");
        self.path = joinExplorerPath(a, self.parent_folder.resource, self.value) catch {
            self.destroy();
            return;
        };
        self.label = std.fmt.allocPrint(a, "Create {s}", .{self.value}) catch {
            self.destroy();
            return;
        };
        self.perform();
    }

    fn perform(self: *CreateState) void {
        const resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = self.path } };
        const edit_items = [_]languages.WorkspaceResourceEdit{.{ .file = .{
            .new_resource = resource,
            .options = .{ .folder = self.effective_folder },
        } }};
        const applied = self.edits.apply(
            .{ .edits = &edit_items },
            .{ .label = self.label, .code = "undoredo.explorerOperation", .confirm_before_undo = true },
            .{ .context = self, .complete = complete },
        ) catch |err| {
            self.onError(err);
            return;
        };
        _ = applied;
    }

    fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
        const self: *CreateState = @ptrCast(@alignCast(context));
        if (reply) |result| {
            if (!result.is_applied) {
                self.destroy();
                return;
            }
            self.finish() catch |err| {
                self.onError(err);
                return;
            };
            self.destroy();
        } else |err| {
            self.onError(err);
        }
    }

    fn finish(self: *CreateState) !void {
        if (self.views.getViewWithId(Sidebar)) |view| {
            try view.refreshCreatedResource(self.path, self.effective_folder);
            if (self.effective_folder) try view.revealPath(self.path);
        }
        if (!self.effective_folder) try self.editors.requestOpenEditor(self.path, .{ .pinned = true }, .active);
    }

    fn onError(self: *CreateState, err: anyerror) void {
        const choice = notify.IPromptChoice{
            .label = "Retry",
            .context = self,
            .run_fn = retry,
        };
        _ = self.notifications.prompt(
            .Error,
            .{ .text = @errorName(err) },
            &.{choice},
            .{ .on_cancel = .{ .context = self, .run_fn = onCancelNotification } },
        );
    }

    fn retry(context: *anyopaque) void {
        const self: *CreateState = @ptrCast(@alignCast(context));
        self.perform();
    }

    fn onCancelNotification(context: *anyopaque) void {
        const self: *CreateState = @ptrCast(@alignCast(context));
        self.destroy();
    }
};

fn renameHandler(_: *anyopaque, accessor: Accessor) !void {
    const ws = try accessor.get(workspace.workspace_context_service_id);
    const view_service = try accessor.get(views.views_service_id);
    const sidebar = view_service.getViewWithId(Sidebar) orelse return;
    const stat = sidebar.tree.focusedElement() orelse return;
    if (stat.parent == null) return;

    const state = try ws.allocator.create(RenameState);
    state.* = .{
        .arena = .init(ws.allocator),
        .stat = stat,
        .old_path = "",
        .old_name = "",
        .parent = "",
        .views = view_service,
        .edits = try accessor.get(bulk.bulk_edit_service_id),
        .notifications = try accessor.get(notify.notification_service_id),
        .configuration = try accessor.get(configuration.configuration_service_id),
    };
    errdefer state.destroy();
    const a = state.arena.allocator();
    state.old_path = try a.dupe(u8, stat.resource);
    state.old_name = try a.dupe(u8, stat.name);
    state.parent = try a.dupe(u8, stat.parent.?.resource);

    const editable: workbench_views.IEditableData = .{
        .context = state,
        .validation_message = RenameState.validationMessage,
        .on_finish = RenameState.onFinish,
    };
    sidebar.setEditable(stat, editable) catch |err| {
        state.destroy();
        return err;
    };
}

const RenameState = struct {
    arena: std.heap.ArenaAllocator,
    stat: *ExplorerItem,
    old_path: []const u8,
    old_name: []const u8,
    parent: []const u8,
    views: *views.IViewsService,
    edits: *bulk.IBulkEditService,
    notifications: *notify.INotificationService,
    configuration: *configuration.IConfigurationService,
    validation_buffer: [4096]u8 = undefined,
    value: []const u8 = "",
    target_path: []const u8 = "",
    label: []const u8 = "",

    fn destroy(self: *RenameState) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn validationMessage(context: *anyopaque, value: []const u8) ?workbench_views.EditableMessage {
        const self: *RenameState = @ptrCast(@alignCast(context));
        var fba = std.heap.FixedBufferAllocator.init(self.validation_buffer[0..]);
        const target: FileNameTarget = .{
            .parent = self.stat.parent,
            .existing = self.stat,
            .existing_name = self.old_name,
            .resource = self.old_path,
        };
        const result = validateFileName(fba.allocator(), target, value, platform.OS) catch return null;
        if (result) |message| {
            return .{ .content = message.content, .severity = message.severity };
        }
        return null;
    }

    fn clearEditable(self: *RenameState) void {
        const view = self.views.getViewWithId(Sidebar) orelse return;
        if (view.isEditable(self.stat)) view.setEditable(self.stat, null) catch {};
    }

    fn onFinish(context: *anyopaque, raw_value: []const u8, success: bool) void {
        const self: *RenameState = @ptrCast(@alignCast(context));
        if (!success) {
            self.clearEditable();
            self.destroy();
            return;
        }
        const a = self.arena.allocator();
        self.value = a.dupe(u8, raw_value) catch {
            self.clearEditable();
            self.destroy();
            return;
        };
        self.target_path = joinExplorerPath(a, self.parent, self.value) catch {
            self.clearEditable();
            self.destroy();
            return;
        };
        if (std.mem.eql(u8, self.target_path, self.old_path)) {
            self.clearEditable();
            self.destroy();
            return;
        }
        self.label = std.fmt.allocPrint(a, "Rename {s} to {s}", .{ self.old_name, self.value }) catch {
            self.clearEditable();
            self.destroy();
            return;
        };
        const old_resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = self.old_path } };
        const new_resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = self.target_path } };
        const edit_items = [_]languages.WorkspaceResourceEdit{.{ .file = .{
            .old_resource = old_resource,
            .new_resource = new_resource,
        } }};
        const confirm_before_undo = if (self.configuration.getString("explorer.confirmUndo")) |level|
            std.mem.eql(u8, level, "verbose")
        else
            false;
        const applied = self.edits.apply(
            .{ .edits = &edit_items },
            .{ .label = self.label, .code = "undoredo.explorerOperation", .confirm_before_undo = confirm_before_undo },
            .{ .context = self, .complete = complete },
        ) catch |err| {
            self.notifications.err(.{ .text = @errorName(err) });
            self.clearEditable();
            self.destroy();
            return;
        };
        _ = applied;
    }

    fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
        const self: *RenameState = @ptrCast(@alignCast(context));
        defer self.destroy();
        const view = self.views.getViewWithId(Sidebar);
        if (reply) |result| {
            if (view) |sidebar| {
                if (sidebar.isEditable(self.stat)) sidebar.setEditable(self.stat, null) catch {};
            }
            if (!result.is_applied) return;
            const sidebar = view orelse return;
            if (std.mem.indexOfAny(u8, self.value, "/\\") != null) {
                sidebar.applyRenamedResourcePath(self.old_path, self.target_path) catch |err| {
                    self.notifications.err(.{ .text = @errorName(err) });
                };
            } else {
                sidebar.applyRenamedResource(self.old_path, self.value) catch |err| {
                    self.notifications.err(.{ .text = @errorName(err) });
                };
            }
        } else |err| {
            self.notifications.err(.{ .text = @errorName(err) });
            self.clearEditable();
        }
    }
};

const DeleteElement = struct {
    resource: std.Uri,
    path: []const u8,
    name: []const u8,
    is_directory: bool,
    is_symbolic_link: bool,
    is_unknown: bool,
};

const DeleteMessage = struct {
    message: []const u8,
    detail: []const u8,
};

fn resourceBasename(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0 and (path[end - 1] == '/' or path[end - 1] == '\\')) end -= 1;
    var start = end;
    while (start > 0 and path[start - 1] != '/' and path[start - 1] != '\\') start -= 1;
    return path[start..end];
}

const DeleteState = struct {
    arena: std.heap.ArenaAllocator,
    elements: []const DeleteElement,
    dialogs: *dialogs.IDialogService,
    configuration: *configuration.IConfigurationService,
    files_configuration: *files_configuration_mod.FilesConfigurationService,
    working_copies: *working_copy_file.IWorkingCopyFileService,
    bulk_edits: *bulk.IBulkEditService,
    views: *views.IViewsService,
    notifications: *notify.INotificationService,
    use_trash: bool,
    skip_confirm: bool = false,
    ignore_if_not_exists: bool = false,
    delete_detail: []const u8 = "",

    fn destroy(self: *DeleteState) void {
        const allocator = self.arena.child_allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn initElements(self: *DeleteState, items: []const *ExplorerItem) !void {
        const a = self.arena.allocator();
        const elements = try a.alloc(DeleteElement, items.len);
        for (items, elements) |item, *element| {
            const path = try a.dupe(u8, item.resource);
            element.* = .{
                .resource = .{ .scheme = "file", .path = .{ .raw = path } },
                .path = path,
                .name = try a.dupe(u8, item.name),
                .is_directory = item.is_directory,
                .is_symbolic_link = item.is_symbolic_link,
                .is_unknown = item.unknown,
            };
        }
        self.elements = elements;
    }

    fn start(self: *DeleteState) void {
        self.checkDirty() catch |err| self.fail(err);
    }

    fn fail(self: *DeleteState, err: anyerror) void {
        self.notifications.err(.{ .text = @errorName(err) });
        self.destroy();
    }

    fn trashButton(self: *const DeleteState) []const u8 {
        _ = self;
        return if (platform.isWindows()) "Move to Recycle Bin" else "Move to Trash";
    }

    fn primaryButton(self: *const DeleteState) []const u8 {
        return if (self.use_trash) self.trashButton() else "Delete";
    }

    fn checkDirty(self: *DeleteState) !void {
        const a = self.arena.allocator();
        var scratch = std.heap.ArenaAllocator.init(self.arena.child_allocator);
        defer scratch.deinit();
        var seen = std.AutoHashMap(*const @import("../../../services/workingCopy/common/workingCopy.zig").IWorkingCopy, void).init(scratch.allocator());
        var dirty_count: usize = 0;
        for (self.elements) |element| {
            const dirty = try self.working_copies.getDirty(scratch.allocator(), element.resource);
            for (dirty) |copy| {
                if (seen.contains(copy)) continue;
                try seen.put(copy, {});
                dirty_count += 1;
            }
        }
        if (dirty_count == 0) {
            try self.afterDirty();
            return;
        }
        const message = if (self.elements.len > 1)
            try a.dupe(u8, "You are deleting files with unsaved changes. Do you want to continue?")
        else if (self.elements[0].is_directory) blk: {
            if (dirty_count == 1) {
                break :blk try std.fmt.allocPrint(a, "You are deleting a folder {s} with unsaved changes in 1 file. Do you want to continue?", .{self.elements[0].name});
            }
            break :blk try std.fmt.allocPrint(a, "You are deleting a folder {s} with unsaved changes in {d} files. Do you want to continue?", .{ self.elements[0].name, dirty_count });
        } else try std.fmt.allocPrint(a, "You are deleting {s} with unsaved changes. Do you want to continue?", .{self.elements[0].name});
        _ = try self.dialogs.confirm(.{
            .message = message,
            .detail = "Your changes will be lost if you don't save them.",
            .primary_button = self.primaryButton(),
        }, .{ .context = self, .complete = onDirtyConfirmed });
    }

    fn onDirtyConfirmed(context: *anyopaque, result: dialogs.IConfirmationResult) void {
        const self: *DeleteState = @ptrCast(@alignCast(context));
        if (!result.confirmed) {
            self.destroy();
            return;
        }
        self.skip_confirm = true;
        self.afterDirty() catch |err| self.fail(err);
    }

    fn afterDirty(self: *DeleteState) !void {
        const a = self.arena.allocator();
        if (!self.skip_confirm) {
            var readonly_count: usize = 0;
            var first_readonly: ?DeleteElement = null;
            for (self.elements) |element| {
                if (!self.files_configuration.isReadonly(element.resource)) continue;
                if (first_readonly == null) first_readonly = element;
                readonly_count += 1;
            }
            if (readonly_count > 0) {
                const message = if (readonly_count > 1)
                    try a.dupe(u8, "You are deleting files that are configured to be read-only. Do you want to continue?")
                else if (first_readonly.?.is_directory)
                    try std.fmt.allocPrint(a, "You are deleting a folder {s} that is configured to be read-only. Do you want to continue?", .{self.elements[0].name})
                else
                    try std.fmt.allocPrint(a, "You are deleting a file {s} that is configured to be read-only. Do you want to continue?", .{self.elements[0].name});
                _ = try self.dialogs.confirm(.{
                    .message = message,
                    .detail = "The read-only protection will be overridden if you continue.",
                    .primary_button = "Continue",
                }, .{ .context = self, .complete = onReadonlyConfirmed });
                return;
            }
        }
        try self.afterReadonly();
    }

    fn onReadonlyConfirmed(context: *anyopaque, result: dialogs.IConfirmationResult) void {
        const self: *DeleteState = @ptrCast(@alignCast(context));
        if (!result.confirmed) {
            self.destroy();
            return;
        }
        self.afterReadonly() catch |err| self.fail(err);
    }

    fn afterReadonly(self: *DeleteState) !void {
        const a = self.arena.allocator();
        var irreversible = false;
        for (self.elements) |element| {
            if (element.is_directory or element.is_unknown) irreversible = true;
        }
        if (irreversible) {
            self.delete_detail = "This action is irreversible!";
        } else if (self.elements.len > 1) {
            self.delete_detail = "You can restore these files using the Undo command.";
        } else {
            self.delete_detail = "You can restore this file using the Undo command.";
        }

        if (self.skip_confirm or !self.configuration.getBool(confirm_delete_setting_key, true)) {
            self.performDelete();
            return;
        }

        if (self.use_trash) {
            const message = try self.moveToTrashMessage();
            const restore = if (self.elements.len > 1)
                if (platform.isWindows()) "You can restore these files from the Recycle Bin." else "You can restore these files from the Trash."
            else if (platform.isWindows())
                "You can restore this file from the Recycle Bin."
            else
                "You can restore this file from the Trash.";
            const detail = if (message.detail.len > 0)
                try std.fmt.allocPrint(a, "{s}\n{s}", .{ message.detail, restore })
            else
                restore;
            _ = try self.dialogs.confirm(.{
                .message = message.message,
                .detail = detail,
                .primary_button = self.trashButton(),
            }, .{ .context = self, .complete = onDeleteConfirmed });
        } else {
            const message = try self.deleteMessage();
            const detail = if (message.detail.len > 0)
                try std.fmt.allocPrint(a, "{s}\n{s}", .{ message.detail, self.delete_detail })
            else
                self.delete_detail;
            _ = try self.dialogs.confirm(.{
                .message = message.message,
                .detail = detail,
                .primary_button = "Delete",
            }, .{ .context = self, .complete = onDeleteConfirmed });
        }
    }

    fn onDeleteConfirmed(context: *anyopaque, result: dialogs.IConfirmationResult) void {
        const self: *DeleteState = @ptrCast(@alignCast(context));
        if (!result.confirmed) {
            self.destroy();
            return;
        }
        self.performDelete();
    }

    fn containsBothDirectoryAndFile(self: *const DeleteState) bool {
        var directory = false;
        var file = false;
        for (self.elements) |element| {
            if (element.is_directory) directory = true else file = true;
        }
        return directory and file;
    }

    fn namesDetail(self: *DeleteState) ![]const u8 {
        const a = self.arena.allocator();
        const names = try a.alloc([]const u8, self.elements.len);
        for (self.elements, names) |element, *name| name.* = resourceBasename(element.path);
        return dialogs.getFileNamesMessage(a, names);
    }

    fn moveToTrashMessage(self: *DeleteState) !DeleteMessage {
        const a = self.arena.allocator();
        if (self.containsBothDirectoryAndFile()) {
            return .{
                .message = try std.fmt.allocPrint(a, "Are you sure you want to delete the following {d} files/directories and their contents?", .{self.elements.len}),
                .detail = try self.namesDetail(),
            };
        }
        if (self.elements.len > 1) {
            if (self.elements[0].is_directory) {
                return .{
                    .message = try std.fmt.allocPrint(a, "Are you sure you want to delete the following {d} directories and their contents?", .{self.elements.len}),
                    .detail = try self.namesDetail(),
                };
            }
            return .{
                .message = try std.fmt.allocPrint(a, "Are you sure you want to delete the following {d} files?", .{self.elements.len}),
                .detail = try self.namesDetail(),
            };
        }
        if (self.elements[0].is_directory and !self.elements[0].is_symbolic_link) {
            return .{
                .message = try std.fmt.allocPrint(a, "Are you sure you want to delete '{s}' and its contents?", .{self.elements[0].name}),
                .detail = "",
            };
        }
        return .{
            .message = try std.fmt.allocPrint(a, "Are you sure you want to delete '{s}'?", .{self.elements[0].name}),
            .detail = "",
        };
    }

    fn deleteMessage(self: *DeleteState) !DeleteMessage {
        const a = self.arena.allocator();
        if (self.containsBothDirectoryAndFile()) {
            return .{
                .message = try std.fmt.allocPrint(a, "Are you sure you want to permanently delete the following {d} files/directories and their contents?", .{self.elements.len}),
                .detail = try self.namesDetail(),
            };
        }
        if (self.elements.len > 1) {
            if (self.elements[0].is_directory) {
                return .{
                    .message = try std.fmt.allocPrint(a, "Are you sure you want to permanently delete the following {d} directories and their contents?", .{self.elements.len}),
                    .detail = try self.namesDetail(),
                };
            }
            return .{
                .message = try std.fmt.allocPrint(a, "Are you sure you want to permanently delete the following {d} files?", .{self.elements.len}),
                .detail = try self.namesDetail(),
            };
        }
        if (self.elements[0].is_directory) {
            return .{
                .message = try std.fmt.allocPrint(a, "Are you sure you want to permanently delete '{s}' and its contents?", .{self.elements[0].name}),
                .detail = "",
            };
        }
        return .{
            .message = try std.fmt.allocPrint(a, "Are you sure you want to permanently delete '{s}'?", .{self.elements[0].name}),
            .detail = "",
        };
    }

    fn performDelete(self: *DeleteState) void {
        const a = self.arena.allocator();
        const edits = a.alloc(languages.WorkspaceResourceEdit, self.elements.len) catch |err| {
            self.fail(err);
            return;
        };
        for (self.elements, edits) |element, *edit| {
            edit.* = .{ .file = .{
                .old_resource = element.resource,
                .new_resource = null,
                .options = .{
                    .recursive = true,
                    .folder = element.is_directory,
                    .ignore_if_not_exists = self.ignore_if_not_exists,
                    .skip_trash_bin = !self.use_trash,
                    .max_size = max_undo_file_size,
                },
            } };
        }
        const label = if (self.elements.len > 1)
            std.fmt.allocPrint(a, "Delete {d} files", .{self.elements.len}) catch |err| {
                self.fail(err);
                return;
            }
        else
            std.fmt.allocPrint(a, "Delete {s}", .{self.elements[0].name}) catch |err| {
                self.fail(err);
                return;
            };
        const applied = self.bulk_edits.apply(
            .{ .edits = edits },
            .{ .label = label, .code = "undoredo.explorerOperation" },
            .{ .context = self, .complete = onDeleteComplete },
        ) catch |err| {
            self.onDeleteFailure(err);
            return;
        };
        _ = applied;
    }

    fn onDeleteComplete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
        const self: *DeleteState = @ptrCast(@alignCast(context));
        if (reply) |result| {
            if (result.is_applied) self.finishSuccess();
            self.destroy();
        } else |err| {
            self.onDeleteFailure(err);
        }
    }

    fn finishSuccess(self: *DeleteState) void {
        const view = self.views.getViewWithId(Sidebar) orelse return;
        const a = self.arena.allocator();
        const paths = a.alloc([]const u8, self.elements.len) catch return;
        for (self.elements, paths) |element, *path| path.* = element.path;
        view.applyDeletedResources(paths);
    }

    fn onDeleteFailure(self: *DeleteState, err: anyerror) void {
        if (self.use_trash) {
            const message = if (platform.isWindows())
                "Failed to delete using the Recycle Bin. Do you want to permanently delete instead?"
            else
                "Failed to delete using the Trash. Do you want to permanently delete instead?";
            _ = self.dialogs.confirm(.{
                .message = message,
                .detail = self.delete_detail,
                .primary_button = "Delete Permanently",
            }, .{ .context = self, .complete = onTrashFailedConfirmed }) catch |confirm_err| self.fail(confirm_err);
        } else {
            _ = self.dialogs.confirm(.{
                .message = @errorName(err),
                .primary_button = "Retry",
            }, .{ .context = self, .complete = onRetryConfirmed }) catch |confirm_err| self.fail(confirm_err);
        }
    }

    fn onTrashFailedConfirmed(context: *anyopaque, result: dialogs.IConfirmationResult) void {
        const self: *DeleteState = @ptrCast(@alignCast(context));
        if (!result.confirmed) {
            self.destroy();
            return;
        }
        self.use_trash = false;
        self.skip_confirm = true;
        self.ignore_if_not_exists = true;
        self.performDelete();
    }

    fn onRetryConfirmed(context: *anyopaque, result: dialogs.IConfirmationResult) void {
        const self: *DeleteState = @ptrCast(@alignCast(context));
        if (!result.confirmed) {
            self.destroy();
            return;
        }
        self.skip_confirm = true;
        self.ignore_if_not_exists = true;
        self.performDelete();
    }
};

fn deleteFileHandler(_: *anyopaque, accessor: Accessor) !void {
    try deleteSelected(accessor, false);
}

/// Port of `copyFileHandler` / `cutFileHandler` from `fileActions.ts`.
fn setExplorerToCopy(accessor: Accessor, cut: bool) !void {
    const ws = try accessor.get(workspace.workspace_context_service_id);
    const view_service = try accessor.get(views.views_service_id);
    const sidebar = view_service.getViewWithId(Sidebar) orelse return;
    const items = try sidebar.getContext(ws.allocator, true);
    defer ws.allocator.free(items);
    if (items.len == 0) return;
    const clipboard = (try accessor.get(clipboard_mod.clipboard_service_id)).*;
    const resources = try ws.allocator.alloc(std.Uri, items.len);
    defer ws.allocator.free(resources);
    for (items, resources) |item, *resource| {
        resource.* = .{ .scheme = "file", .path = .{ .raw = item.resource } };
    }
    try clipboard.writeResources(resources);
    sidebar.itemsCopied(items, cut, null);
}

fn copyFileHandler(_: *anyopaque, accessor: Accessor) !void {
    try setExplorerToCopy(accessor, false);
}

fn cutFileHandler(_: *anyopaque, accessor: Accessor) !void {
    try setExplorerToCopy(accessor, true);
}

fn cancelCutHandler(_: *anyopaque, accessor: Accessor) !void {
    const view_service = try accessor.get(views.views_service_id);
    const sidebar = view_service.getViewWithId(Sidebar);
    const clipboard = (try accessor.get(clipboard_mod.clipboard_service_id)).*;
    try clipboard.writeResources(&.{});
    if (sidebar) |view| {
        view.itemsCopied(&.{}, false, null);
        view.paste_should_move = false;
    }
}

const PasteState = struct {
    allocator: std.mem.Allocator,
    sidebar: *Sidebar,
    notifications: notify.INotificationService,
    clipboard: clipboard_mod.IClipboardService,
    editors: editor.IEditorService,
    targets: []const []u8,
    first_is_file: bool,
    was_move: bool,

    fn destroy(self: *PasteState) void {
        for (self.targets) |target| self.allocator.free(target);
        self.allocator.free(self.targets);
        self.allocator.destroy(self);
    }

    fn complete(context: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
        const self: *PasteState = @ptrCast(@alignCast(context));
        const was_move = self.was_move;
        const sidebar = self.sidebar;
        const clipboard = self.clipboard;
        defer {
            if (was_move) {
                clipboard.writeResources(&.{}) catch {};
                sidebar.itemsCopied(&.{}, false, null);
            }
            self.destroy();
        }
        const result = reply catch |err| {
            self.notifications.err(.{ .text = @errorName(err) });
            return;
        };
        if (!result.is_applied or self.targets.len == 0) return;
        sidebar.revealPath(self.targets[0]) catch {};
        if (self.targets.len == 1 and self.first_is_file) {
            self.editors.openEditor(self.targets[0], .{ .pinned = true, .preserve_focus = true }) catch {};
        }
    }
};

/// Port of `pasteFileHandler` for clipboard resources from `fileActions.ts`.
/// Native `FileList` paste is not part of the terminal host contract.
fn pasteFileHandler(_: *anyopaque, accessor: Accessor) !void {
    const clipboard = (try accessor.get(clipboard_mod.clipboard_service_id)).*;
    const ws = try accessor.get(workspace.workspace_context_service_id);
    const view_service = try accessor.get(views.views_service_id);
    const sidebar = view_service.getViewWithId(Sidebar) orelse return;
    if (sidebar.isEditable(null)) return;
    const file_service = try accessor.get(files_mod.file_service_id);
    const notifications = (try accessor.get(notify.notification_service_id)).*;
    const editors = (try accessor.get(editor.editor_service_id)).*;
    const configuration_service = try accessor.get(configuration.configuration_service_id);
    const bulk_edits = try accessor.get(bulk.bulk_edit_service_id);
    const a = ws.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const temp = arena.allocator();

    const resources = clipboard.readResources(temp) catch return;
    if (resources.len == 0) return;
    const context = try sidebar.getContext(temp, false);
    const element: *ExplorerItem = if (context.len > 0)
        context[0]
    else if (sidebar.model.roots.items.len > 0)
        sidebar.model.roots.items[0]
    else
        return;
    const target_folder = if (element.is_directory) element else element.parent orelse return;
    const setting = configuration_service.getString("explorer.incrementalNaming") orelse "simple";
    const naming: IncrementalNaming = if (std.mem.eql(u8, setting, "smart"))
        .smart
    else if (std.mem.eql(u8, setting, "disabled"))
        .disabled
    else
        .simple;
    const was_move = sidebar.paste_should_move;

    var edits: std.ArrayList(languages.WorkspaceResourceEdit) = .empty;
    var targets: std.ArrayList([]const u8) = .empty;
    var first_is_file = false;
    for (resources) |source| {
        if (!std.mem.eql(u8, source.scheme, "file")) continue;
        const source_path = std_uri.fsPath(source, temp) catch continue;
        if (itemIsEqualOrParent(element.resource, source_path)) {
            notifications.err(.{ .text = "Cannot paste a folder into itself." });
            return;
        }
        const stat = file_service.stat(source) catch continue;
        const is_directory = files_mod.FileType.isDirectory(stat.type);
        if (std.mem.eql(u8, target_folder.resource, source_path)) continue;
        var name = resourceBasename(source_path);
        var target_path = try joinExplorerPath(temp, target_folder.resource, name);
        while (true) {
            const exists = sidebar.model.findClosest(target_path) != null or
                file_service.exists(.{ .scheme = "file", .path = .{ .raw = target_path } });
            if (!exists or naming == .disabled or was_move) break;
            name = try incrementFileName(temp, name, is_directory, naming);
            target_path = try joinExplorerPath(temp, target_folder.resource, name);
        }
        // A move can overwrite the original destination conflict only when
        // incremental naming is disabled; otherwise a fresh name is found
        // above. Copy edits follow upstream's `{ copy: true }`.
        try edits.append(temp, .{ .file = .{
            .old_resource = source,
            .new_resource = .{ .scheme = "file", .path = .{ .raw = target_path } },
            .options = .{
                .copy = !was_move,
                .overwrite = naming == .disabled,
            },
        } });
        try targets.append(temp, target_path);
        if (edits.items.len == 1) first_is_file = !is_directory;
    }
    if (edits.items.len == 0) return;

    const state = try a.create(PasteState);
    errdefer a.destroy(state);
    const owned_targets = try a.alloc([]u8, targets.items.len);
    var initialized: usize = 0;
    errdefer {
        for (owned_targets[0..initialized]) |target| a.free(target);
        a.free(owned_targets);
    }
    for (targets.items, owned_targets) |target, *slot| {
        slot.* = try a.dupe(u8, target);
        initialized += 1;
    }
    state.* = .{
        .allocator = a,
        .sidebar = sidebar,
        .notifications = notifications,
        .clipboard = clipboard,
        .editors = editors,
        .targets = owned_targets,
        .first_is_file = first_is_file,
        .was_move = was_move,
    };
    const label = if (targets.items.len > 1)
        try std.fmt.allocPrint(temp, "Paste {d} files", .{targets.items.len})
    else
        try std.fmt.allocPrint(temp, "Paste {s}", .{resourceBasename(targets.items[0])});
    _ = bulk_edits.apply(
        .{ .edits = edits.items },
        .{ .label = label, .code = "undoredo.explorerOperation", .confirm_before_undo = true },
        .{ .context = state, .complete = PasteState.complete },
    ) catch |err| {
        state.destroy();
        notifications.err(.{ .text = @errorName(err) });
        return;
    };
}

pub const IncrementalNaming = enum { simple, smart, disabled };

const max_safe_small_integer: u64 = 1 << 30;

fn jsExtname(name: []const u8) []const u8 {
    if (name.len == 0) return "";
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return "";
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    if (dot == 0) {
        // ".test" has no extension; "..test" keeps ".test".
        var later: ?usize = null;
        for (name[1..], 1..) |ch, index| {
            if (ch == '.') later = index;
        }
        if (later) |index| {
            if (index == name.len - 1 and index == 1 and name.len == 2) return "";
            return name[index..];
        }
        return "";
    }
    return name[dot..];
}

fn parseSmallNumber(digits: []const u8) ?u64 {
    if (digits.len == 0) return null;
    var value: u64 = 0;
    for (digits) |ch| {
        if (ch < '0' or ch > '9') return null;
        value = value * 10 + (ch - '0');
        if (value > max_safe_small_integer) return null;
    }
    return value;
}

fn formatPaddedNumber(allocator: std.mem.Allocator, value: u64, width: usize) ![]u8 {
    const decimal = try std.fmt.allocPrint(allocator, "{d}", .{value});
    defer allocator.free(decimal);
    if (decimal.len >= width) return allocator.dupe(u8, decimal);
    const out = try allocator.alloc(u8, width);
    const pad = width - decimal.len;
    @memset(out[0..pad], '0');
    @memcpy(out[pad..], decimal);
    return out;
}

pub fn incrementFileName(
    allocator: std.mem.Allocator,
    name: []const u8,
    is_folder: bool,
    strategy: IncrementalNaming,
) ![]u8 {
    if (strategy == .disabled) return allocator.dupe(u8, name);
    if (strategy == .simple) return incrementSimpleFileName(allocator, name, is_folder);
    return incrementSmartFileName(allocator, name, is_folder);
}

fn incrementSimpleFileName(allocator: std.mem.Allocator, name: []const u8, is_folder: bool) ![]u8 {
    const extension = if (is_folder) "" else jsExtname(name);
    const prefix = name[0 .. name.len - extension.len];
    var group1: ?[]const u8 = null;
    var copy_digits: []const u8 = "";
    if (std.mem.endsWith(u8, prefix, " copy") and prefix.len > 5) {
        group1 = prefix;
    } else if (prefix.len > 6) {
        var digits_start = prefix.len;
        while (digits_start > 0 and prefix[digits_start - 1] >= '0' and prefix[digits_start - 1] <= '9') digits_start -= 1;
        if (digits_start < prefix.len and digits_start > 0 and prefix[digits_start - 1] == ' ') {
            const candidate = prefix[0 .. digits_start - 1];
            if (candidate.len > 5 and std.mem.endsWith(u8, candidate, " copy")) {
                group1 = candidate;
                copy_digits = prefix[digits_start..];
            }
        }
    }
    const g1 = group1 orelse return std.fmt.allocPrint(allocator, "{s} copy{s}", .{ prefix, extension });
    const number = if (copy_digits.len == 0)
        @as(?u64, 1)
    else
        parseSmallNumber(copy_digits);
    if (number) |value| {
        if (value == 0) return std.fmt.allocPrint(allocator, "{s}{s}", .{ g1, extension });
        if (value < max_safe_small_integer) return std.fmt.allocPrint(allocator, "{s} {d}{s}", .{ g1, value + 1, extension });
    }
    return std.fmt.allocPrint(allocator, "{s} {s} copy{s}", .{ g1, copy_digits, extension });
}

fn replaceSuffixVersion(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    digits: []const u8,
    suffix: []const u8,
) ![]u8 {
    if (parseSmallNumber(digits)) |number| {
        const next = try formatPaddedNumber(allocator, number + 1, digits.len);
        defer allocator.free(next);
        return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prefix, next, suffix });
    }
    return std.fmt.allocPrint(allocator, "{s}{s}.1{s}", .{ prefix, digits, suffix });
}

fn isVersionSeparator(ch: u8) bool {
    return ch == '.' or ch == '-' or ch == '_';
}

fn incrementSmartFileName(allocator: std.mem.Allocator, name: []const u8, is_folder: bool) ![]u8 {
    if (!is_folder) {
        // (.*[.\-_])(\d+)(\..*)$
        var dot_index = name.len;
        while (dot_index > 0) {
            dot_index -= 1;
            if (name[dot_index] != '.') continue;
            var digits_start = dot_index;
            while (digits_start > 0 and name[digits_start - 1] >= '0' and name[digits_start - 1] <= '9') digits_start -= 1;
            if (digits_start == dot_index or digits_start == 0) continue;
            if (!isVersionSeparator(name[digits_start - 1])) continue;
            return replaceSuffixVersion(allocator, name[0..digits_start], name[digits_start..dot_index], name[dot_index..]);
        }
        // (\d+)([.\-_].*)(\..*)$
        var leading_len: usize = 0;
        while (leading_len < name.len and name[leading_len] >= '0' and name[leading_len] <= '9') leading_len += 1;
        if (leading_len > 0 and leading_len < name.len and isVersionSeparator(name[leading_len])) {
            const rest = name[leading_len..];
            if (std.mem.lastIndexOfScalar(u8, rest, '.')) |dot| {
                if (dot > 0 and dot < rest.len) {
                    const digits = name[0..leading_len];
                    if (parseSmallNumber(digits)) |number| {
                        const next = try formatPaddedNumber(allocator, number + 1, digits.len);
                        defer allocator.free(next);
                        return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ next, rest[0..dot], rest[dot..] });
                    }
                    return std.fmt.allocPrint(allocator, "{s}.1{s}", .{ name[0 .. leading_len + dot], rest[dot..] });
                }
            }
        }
        // (\d+)(\..*)$
        if (leading_len > 0 and leading_len < name.len and name[leading_len] == '.') {
            const digits = name[0..leading_len];
            const suffix = name[leading_len..];
            if (parseSmallNumber(digits)) |number| {
                const next = try formatPaddedNumber(allocator, number + 1, digits.len);
                defer allocator.free(next);
                return std.fmt.allocPrint(allocator, "{s}{s}", .{ next, suffix });
            }
            return std.fmt.allocPrint(allocator, "{s}.1{s}", .{ digits, suffix });
        }
        // file.txt => file.1.txt
        if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| {
            return std.fmt.allocPrint(allocator, "{s}.1{s}", .{ name[0..dot], name[dot..] });
        }
        // 123 => 124, file1 => file2, file => file1
        var digits_start = name.len;
        while (digits_start > 0 and name[digits_start - 1] >= '0' and name[digits_start - 1] <= '9') digits_start -= 1;
        if (digits_start < name.len) {
            const digits = name[digits_start..];
            if (parseSmallNumber(digits)) |number| {
                const next = try formatPaddedNumber(allocator, number + 1, digits.len);
                defer allocator.free(next);
                return std.fmt.allocPrint(allocator, "{s}{s}", .{ name[0..digits_start], next });
            }
            return std.fmt.allocPrint(allocator, "{s}.1", .{name});
        }
        return std.fmt.allocPrint(allocator, "{s}1", .{name});
    }

    // Folder names
    var trailing_start = name.len;
    while (trailing_start > 0 and name[trailing_start - 1] >= '0' and name[trailing_start - 1] <= '9') trailing_start -= 1;
    if (trailing_start < name.len) {
        const digits = name[trailing_start..];
        if (parseSmallNumber(digits)) |number| {
            const next = try formatPaddedNumber(allocator, number + 1, digits.len);
            defer allocator.free(next);
            return std.fmt.allocPrint(allocator, "{s}{s}", .{ name[0..trailing_start], next });
        }
        return std.fmt.allocPrint(allocator, "{s}.1", .{name});
    }
    var leading_len: usize = 0;
    while (leading_len < name.len and name[leading_len] >= '0' and name[leading_len] <= '9') leading_len += 1;
    if (leading_len > 0 and leading_len < name.len) {
        const digits = name[0..leading_len];
        if (parseSmallNumber(digits)) |number| {
            const next = try formatPaddedNumber(allocator, number + 1, digits.len);
            defer allocator.free(next);
            return std.fmt.allocPrint(allocator, "{s}{s}", .{ next, name[leading_len..] });
        }
        return std.fmt.allocPrint(allocator, "{s}.1", .{name});
    }
    return std.fmt.allocPrint(allocator, "{s}.1", .{name});
}

fn moveFileToTrashHandler(_: *anyopaque, accessor: Accessor) !void {
    try deleteSelected(accessor, true);
}

fn deleteSelected(accessor: Accessor, use_trash: bool) !void {
    const ws = try accessor.get(workspace.workspace_context_service_id);
    const view_service = try accessor.get(views.views_service_id);
    const sidebar = view_service.getViewWithId(Sidebar) orelse return;
    const selected = try sidebar.selectedItems(ws.allocator);
    defer ws.allocator.free(selected);

    var elements: std.ArrayList(*ExplorerItem) = .empty;
    defer elements.deinit(ws.allocator);
    for (selected) |item| {
        if (item.parent != null) try elements.append(ws.allocator, item);
    }
    if (elements.items.len == 0) return;

    var distinct: std.ArrayList(*ExplorerItem) = .empty;
    defer distinct.deinit(ws.allocator);
    for (elements.items, 0..) |candidate, index| {
        var covered = false;
        for (elements.items, 0..) |other, other_index| {
            if (index == other_index) continue;
            if (itemIsEqualOrParent(candidate.resource, other.resource)) {
                covered = true;
                break;
            }
        }
        if (!covered) try distinct.append(ws.allocator, candidate);
    }
    if (distinct.items.len == 0) return;

    const dialog_service = try accessor.get(dialogs.dialog_service_id);
    const config_service = try accessor.get(configuration.configuration_service_id);
    const files_configuration = try accessor.get(files_configuration_mod.service_id);
    const working_copies = try accessor.get(working_copy_file.working_copy_file_service_id);
    const bulk_edits = try accessor.get(bulk.bulk_edit_service_id);
    const notifications = try accessor.get(notify.notification_service_id);

    const state = try ws.allocator.create(DeleteState);
    state.* = .{
        .arena = .init(ws.allocator),
        .elements = &.{},
        .dialogs = dialog_service,
        .configuration = config_service,
        .files_configuration = files_configuration,
        .working_copies = working_copies,
        .bulk_edits = bulk_edits,
        .views = view_service,
        .notifications = notifications,
        .use_trash = use_trash,
    };
    errdefer state.destroy();
    try state.initElements(distinct.items);
    state.start();
}
