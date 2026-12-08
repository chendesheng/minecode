// Port of the Explorer and comparison actions from src/vs/workbench/contrib/files/browser/fileActions.ts.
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
const Expr = @import("../../../../platform/contextkey/common/contextkey.zig").Expr;
const active: Expr = .{ .Defined = "activeEditor" };
const has_folder: Expr = .{ .Greater = .{ .key = "workspaceFolderCount", .value = .{ .number = 0 } } };
const can_toggle: Expr = .{ .Defined = "activeEditorCanToggleReadonly" };
const not_sessions: Expr = .{ .Not = "isSessionsWindow" };

const fileAction = actions.paletteAction;

pub const file_actions = [_]actions.Action2{
    fileAction("File", "workbench.files.action.compareWithClipboard", "Compare Active File with Clipboard", compareClipboard, &not_sessions, .{ .primary = keys.KeyChord(keys.KeyMod.CtrlCmd | @backingInt(keys.KeyCode.KeyK), @backingInt(keys.KeyCode.KeyC)) }),
    fileAction("File", "workbench.files.action.compareFileWith", "Compare Active File With...", compareWith, &active, null),
    fileAction("File", "workbench.files.action.compareNewUntitledTextFiles", "Compare New Untitled Text Files", compareUntitled, &not_sessions, null),
    fileAction("File", "explorer.newFile", "New File...", newFile, &has_folder, null),
    fileAction("File", "explorer.newFolder", "New Folder...", newFolder, &has_folder, null),
    fileAction("File", "workbench.action.files.showOpenedFileInNewWindow", "Open Active Editor in New Empty Workspace", openInNewWindow, &not_sessions, null),
    fileAction("File", "workbench.action.files.resetActiveEditorReadonlyInSession", "Reset Active Editor Read-only in Session", resetReadonly, &can_toggle, null),
};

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
    const dialogs = try accessor.get(@import("../../../../platform/dialogs/common/dialogs.zig").dialog_service_id);
    _ = try dialogs.prompt(.{ .message = "The active editor must contain an openable resource.", .buttons = &.{"OK"} }, .{ .context = @constCast(&{}), .complete = struct {
        fn done(_: *anyopaque, _: ?usize) void {}
    }.done });
}

fn resetReadonly(_: *anyopaque, accessor: Accessor) !void {
    const editors = try accessor.get(editor.editor_service_id);
    const resource = files.originalResource(editors.activeEditor() orelse return) orelse return;
    try (try accessor.get(@import("../../../services/filesConfiguration/common/filesConfigurationService.zig").service_id)).updateReadonly(resource, null);
}

const bulk = @import("../../../../editor/browser/services/bulkEditService.zig");
const views = @import("../../../services/views/common/viewsService.zig");
const Sidebar = @import("views/explorerView.zig").Sidebar;
const notify = @import("../../../../platform/notification/common/notification.zig");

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
    var parent = roots[0].resource;
    if (sidebar) |view| if (view.selectedNode()) |node| {
        parent = if (node.is_directory) node.resource else if (node.parent) |p| p.resource else parent;
    };
    const state = try ws.allocator.create(CreateItem);
    errdefer ws.allocator.destroy(state);
    state.* = .{ .arena = .init(ws.allocator), .parent = parent, .folder = folder, .editors = editors, .views = view_service, .edits = try accessor.get(bulk.bulk_edit_service_id), .notifications = try accessor.get(notify.notification_service_id) };
    errdefer state.arena.deinit();
    state.parent = try state.arena.allocator().dupe(u8, parent);
    try (try accessor.get(quick.quick_input_service_id)).input(if (folder) "Folder name" else "File name", CreateItem.accept, state);
}

const CreateItem = struct {
    arena: std.heap.ArenaAllocator,
    parent: []const u8,
    folder: bool,
    path: []const u8 = "",
    editors: *editor.IEditorService,
    views: *views.IViewsService,
    edits: *bulk.IBulkEditService,
    notifications: *notify.INotificationService,

    fn destroy(self: *@This()) void {
        const a = self.arena.child_allocator;
        self.arena.deinit();
        a.destroy(self);
    }

    fn accept(ctx: *anyopaque, value: ?[]const u8) !void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const raw = value orelse return self.destroy();
        errdefer self.destroy();
        const name = std.mem.trim(u8, raw, "\t");
        if (name.len == 0 or std.mem.trim(u8, name, " ").len == 0 or std.fs.path.isAbsolute(name) or name[0] == '\\' or name[0] == '/') return error.InvalidFileName;
        self.folder = self.folder or name[name.len - 1] == '/';
        const a = self.arena.allocator();
        var parts: std.ArrayList([]const u8) = .empty;
        try parts.append(a, self.parent);
        var segments = std.mem.tokenizeAny(u8, name, "/\\");
        while (segments.next()) |segment| {
            if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..") or !@import("../../../../base/common/extpath.zig").isValidBasename(segment)) return error.InvalidFileName;
            try parts.append(a, segment);
        }
        self.path = try std.fs.path.join(a, parts.items);
        const resource: std.Uri = .{ .scheme = "file", .path = .{ .raw = self.path } };
        const label = try std.fmt.allocPrint(a, "Create {s}", .{name});
        _ = try self.edits.apply(.{ .edits = &.{.{ .file = .{ .new_resource = resource, .options = .{ .folder = self.folder } } }} }, .{ .label = label, .confirm_before_undo = true }, .{ .context = self, .complete = complete });
    }

    fn complete(ctx: *anyopaque, reply: anyerror!bulk.IBulkEditResult) void {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        defer self.destroy();
        self.finish(reply) catch |err| self.notifications.err(.{ .text = @errorName(err) });
    }

    fn finish(self: *@This(), reply: anyerror!bulk.IBulkEditResult) !void {
        if (!(try reply).is_applied) return;
        if (self.views.getActiveViewWithId(Sidebar)) |view| {
            try view.refreshCreatedResource(self.path, self.folder);
            if (self.folder) try view.revealPath(self.path);
        }
        if (!self.folder) try self.editors.requestOpenEditor(self.path, .{}, .active);
    }
};
