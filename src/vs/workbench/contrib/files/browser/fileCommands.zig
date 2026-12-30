// Port of the active-editor and Explorer command subset of
// src/vs/workbench/contrib/files/browser/fileCommands.ts.
// Save-as dialogs are not ported here. Native file inputs own their
// text-file save and revert implementations.
//
// Explorer additions: Open to the Side, Select for Compare, Compare Selected,
// Compare with Selected, Open With..., Add/Remove Folder from Workspace.
// Terminal adaptations: Open With uses the quick picker; Add Folder prompts for
// a folder path (the terminal file dialog only opens workspaces/files in the
// main flow); Remove Folder falls back to a workspace-folder picker. Reveal in
// OS is omitted because the terminal host has no native reveal-in-file-manager
// boundary.
const actions = @import("../../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const editor_service = @import("../../../services/editor/common/editorService.zig");
const editor_groups = @import("../../../services/editor/common/editorGroupsService.zig");

pub const editor_actions = [_]actions.Action2{
    .{
        .command = .{ .id = "workbench.action.files.save", .title = "Save", .category = "File" },
        .f1 = true,
        .context = @constCast(&{}),
        .keybindings = &.{.{
            .id = "workbench.action.files.save",
            .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib),
            .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyS) },
        }},
        .run_fn = save,
        .run_async_fn = saveAsync,
    },
    .{ .command = .{ .id = "workbench.action.files.revert", .title = "Revert File", .category = "File" }, .f1 = true, .context = @constCast(&{}), .run_fn = revert },
    copyPathAction(false),
    copyPathAction(true),
    .{ .command = .{ .id = "revealInExplorer", .title = "Reveal in Explorer View" }, .context = @constCast(&{}), .run_fn = revealDefault, .run_with_argument_fn = revealArgument },
};

fn save(_: *anyopaque, accessor: ServicesAccessor) !void {
    const editors = try accessor.get(editor_service.editor_service_id);
    const groups = try accessor.get(editor_groups.editor_groups_service_id);
    const input = editors.activeEditor() orelse return error.NoActiveEditor;
    const group = groups.activeGroup() orelse return error.NoActiveEditor;
    try input.requestSave(group.id, null);
}

/// Awaitable form of `save`, like upstream `saveSelectedEditors`: completes
/// after the write settles so `runCommands` and command completions sequence it.
fn saveAsync(_: *anyopaque, accessor: ServicesAccessor, _: []const std.json.Value, done: commands_common.Completion) !void {
    const editors = try accessor.get(editor_service.editor_service_id);
    const groups = try accessor.get(editor_groups.editor_groups_service_id);
    const input = editors.activeEditor() orelse return error.NoActiveEditor;
    const group = groups.activeGroup() orelse return error.NoActiveEditor;
    const workspace = try accessor.get(workspace_service.workspace_context_service_id);
    const allocator = workspace.allocator;
    const pending = try allocator.create(SaveCompletionContext);
    errdefer allocator.destroy(pending);
    pending.* = .{ .allocator = allocator, .done = done };
    try input.requestSave(group.id, .{ .context = pending, .complete = SaveCompletionContext.complete });
}

const SaveCompletionContext = struct {
    allocator: std.mem.Allocator,
    done: commands_common.Completion,

    fn complete(context: *anyopaque, result: anyerror!bool) void {
        const self: *SaveCompletionContext = @ptrCast(@alignCast(context));
        const allocator = self.allocator;
        const done = self.done;
        allocator.destroy(self);
        const saved = result catch |err| {
            done.finish(done.context, err);
            return;
        };
        done.finish(done.context, if (saved) null else error.SaveFailed);
    }
};

fn revert(_: *anyopaque, accessor: ServicesAccessor) !void {
    const editors = try accessor.get(editor_service.editor_service_id);
    const groups = try accessor.get(editor_groups.editor_groups_service_id);
    const input = editors.activeEditor() orelse return error.NoActiveEditor;
    const group = groups.activeGroup() orelse return error.NoActiveEditor;
    try input.revert(group.id);
}

const std = @import("std");
const files = @import("files.zig");
const workspace_service = @import("../../../services/workspaces/common/workspaceContextService.zig");
const std_uri = @import("../../../../base/common/stdUri.zig");
const CommandArgument = @import("../../../../platform/commands/common/commands.zig").CommandArgument;
const commands_common = @import("../../../../platform/commands/common/commands.zig");
const clipboard = @import("../../../../platform/clipboard/common/clipboardService.zig");
const labels = @import("../../../../platform/label/common/label.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const files_mod = @import("../../../../platform/files/common/files.zig");
const quick = @import("../../../../platform/quickinput/common/quickInput.zig");
const notifications = @import("../../../../platform/notification/common/notification.zig");
const editor_resolver = @import("../../../services/editor/common/editorResolverService.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const views = @import("../../../services/views/common/viewsService.zig");
const Sidebar = @import("views/explorerView.zig").Sidebar;
const editor_focus = contextkey.Expr{ .Defined = "editorFocus" };
const not_editor_focus = contextkey.Expr{ .Not = "editorFocus" };
const folders_view_visible = contextkey.Expr{ .Defined = "foldersViewVisible" };
const explorer_viewlet_focus = contextkey.Expr{ .Defined = "explorerViewletFocus" };
const not_input_focus = contextkey.Expr{ .Not = "inputFocus" };
const explorer_focus_condition = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &folders_view_visible, &explorer_viewlet_focus, &not_input_focus }) };

pub const explorer_actions = [_]actions.Action2{
    .{
        .command = .{ .id = "explorer.openToSide", .title = "Open to the Side" },
        .f1 = false,
        .keybindings = &.{.{
            .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib),
            .when = &explorer_focus_condition,
            .bindings = .{
                .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Enter),
                .mac = .{ .primary = key_codes.KeyMod.WinCtrl | @backingInt(key_codes.KeyCode.Enter) },
            },
        }},
        .context = @constCast(&{}),
        .run_fn = openToSide,
    },
    .{ .command = .{ .id = "selectForCompare", .title = "Select for Compare" }, .f1 = false, .context = @constCast(&{}), .run_fn = selectForCompare },
    .{ .command = .{ .id = "compareSelected", .title = "Compare Selected" }, .f1 = false, .context = @constCast(&{}), .run_fn = compareSelected },
    .{ .command = .{ .id = "compareFiles", .title = "Compare with Selected" }, .f1 = false, .context = @constCast(&{}), .run_fn = compareFiles },
    .{ .command = .{ .id = "explorer.openWith", .title = "Open With..." }, .f1 = false, .context = @constCast(&{}), .run_fn = openWith },
    .{ .command = .{ .id = "addRootFolder", .title = "Add Folder to Workspace..." }, .f1 = false, .context = @constCast(&{}), .run_fn = addRootFolder },
    .{ .command = .{ .id = "removeRootFolder", .title = "Remove Folder from Workspace" }, .f1 = false, .context = @constCast(&{}), .run_fn = removeRootFolder },
};

fn openToSide(_: *anyopaque, accessor: ServicesAccessor) !void {
    const ws = try accessor.get(workspace_service.workspace_context_service_id);
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resources = try files.getMultiSelectedResources(a, accessor, null);
    const editors = try accessor.get(editor_service.editor_service_id);
    const file_service = try accessor.get(files_mod.file_service_id);
    for (resources) |resource| {
        if (std.mem.eql(u8, resource.scheme, "untitled")) {
            try editors.openEditor("untitled:", .{ .pinned = true, .preferred_group = .side });
            continue;
        }
        if (!std.mem.eql(u8, resource.scheme, "file")) continue;
        const stat = file_service.stat(resource) catch continue;
        if (files_mod.FileType.isDirectory(stat.type)) continue;
        const path = try std_uri.fsPath(resource, a);
        try editors.requestOpenEditor(path, .{ .pinned = true, .preferred_group = .side }, .side);
    }
}

fn explorerSidebar(accessor: ServicesAccessor) !?*Sidebar {
    const service = try accessor.get(views.views_service_id);
    return service.getViewWithId(Sidebar);
}

fn selectForCompare(_: *anyopaque, accessor: ServicesAccessor) !void {
    const ws = try accessor.get(workspace_service.workspace_context_service_id);
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resource = try files.getResourceForCommand(accessor, null) orelse return;
    if (!std.mem.eql(u8, resource.scheme, "file")) return;
    const path = try std_uri.fsPath(resource, a);
    const sidebar = try explorerSidebar(accessor) orelse return;
    const copy = try sidebar.allocator.dupe(u8, path);
    if (sidebar.compare_resource) |previous| sidebar.allocator.free(previous);
    sidebar.compare_resource = copy;
    if (sidebar.context_keys) |keys| keys.resource_selected_for_compare.set(.{ .boolean = true });
}

fn compareSelected(_: *anyopaque, accessor: ServicesAccessor) !void {
    const ws = try accessor.get(workspace_service.workspace_context_service_id);
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    defer arena.deinit();
    const resources = try files.getMultiSelectedResources(arena.allocator(), accessor, null);
    if (resources.len != 2) return;
    try (try accessor.get(editor_service.editor_service_id)).openDiff(.{ .resource = resources[0] }, .{ .resource = resources[1] });
}

fn compareFiles(_: *anyopaque, accessor: ServicesAccessor) !void {
    const right = try files.getResourceForCommand(accessor, null) orelse return;
    const sidebar = try explorerSidebar(accessor) orelse return;
    const left_path = sidebar.compare_resource orelse return;
    const left: std.Uri = .{ .scheme = "file", .path = .{ .raw = left_path } };
    try (try accessor.get(editor_service.editor_service_id)).openDiff(.{ .resource = left }, .{ .resource = right });
}

const OpenWithPicker = struct {
    allocator: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    editors: editor_service.IEditorService,
    path: []const u8,
    ids: []const []const u8,

    fn destroy(self: *OpenWithPicker) void {
        const allocator = self.allocator;
        self.arena.deinit();
        allocator.destroy(self);
    }

    fn selected(context: *anyopaque, item: ?*const quick.Item) !void {
        const self: *OpenWithPicker = @ptrCast(@alignCast(context));
        defer self.destroy();
        const picked = item orelse return;
        try self.editors.openEditor(self.path, .{ .pinned = true, .override_editor_id = picked.id });
    }
};

fn openWith(_: *anyopaque, accessor: ServicesAccessor) !void {
    const ws = try accessor.get(workspace_service.workspace_context_service_id);
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resource = try files.getResourceForCommand(accessor, null) orelse return;
    if (!std.mem.eql(u8, resource.scheme, "file")) return;
    const path = try std_uri.fsPath(resource, a);
    const resolver = try accessor.get(editor_resolver.editor_resolver_service_id);
    var matches = resolver.getEditorMatches(a, path, .{}) catch return;
    defer matches.deinit();
    if (matches.has_exclusive_match or matches.matches.len == 0) return;
    const state = try ws.allocator.create(OpenWithPicker);
    errdefer ws.allocator.destroy(state);
    state.arena = .init(ws.allocator);
    errdefer state.arena.deinit();
    const state_a = state.arena.allocator();
    state.allocator = ws.allocator;
    state.editors = (try accessor.get(editor_service.editor_service_id)).*;
    state.path = try state_a.dupe(u8, path);
    const ids = try state_a.alloc([]const u8, matches.matches.len);
    var items: std.ArrayList(quick.QuickPickItem) = .empty;
    for (matches.matches, 0..) |match, index| {
        ids[index] = try state_a.dupe(u8, match.editor.id);
        const item = quick.Item{
            .id = ids[index],
            .label = try state_a.dupe(u8, match.editor.label),
            .detail = if (match.editor.detail) |detail| try state_a.dupe(u8, detail) else "",
        };
        try items.append(state_a, .{ .item = item });
    }
    state.ids = ids;
    const input = try accessor.get(quick.quick_input_service_id);
    try input.pick(items.items, .{ .placeholder = "Select editor for the file" }, OpenWithPicker.selected, state);
}

const AddFolderPrompt = struct {
    allocator: std.mem.Allocator,
    workspace: *workspace_service.WorkspaceContextService,

    fn selected(context: *anyopaque, value: ?[]const u8) !void {
        const self: *AddFolderPrompt = @ptrCast(@alignCast(context));
        defer self.allocator.destroy(self);
        const raw = value orelse return;
        const path = std.mem.trim(u8, raw, " \t\r\n");
        if (path.len == 0) return;
        try self.workspace.addFolder(path);
    }
};

fn addRootFolder(_: *anyopaque, accessor: ServicesAccessor) !void {
    const ws = try accessor.get(workspace_service.workspace_context_service_id);
    const input = try accessor.get(quick.quick_input_service_id);
    const state = try ws.allocator.create(AddFolderPrompt);
    errdefer ws.allocator.destroy(state);
    state.* = .{ .allocator = ws.allocator, .workspace = ws };
    try input.input("Folder path to add to workspace", AddFolderPrompt.selected, state);
}

const RemoveFolderPicker = struct {
    allocator: std.mem.Allocator,
    workspace: *workspace_service.WorkspaceContextService,

    fn selected(context: *anyopaque, item: ?*const quick.Item) !void {
        const self: *RemoveFolderPicker = @ptrCast(@alignCast(context));
        defer self.allocator.destroy(self);
        const picked = item orelse return;
        try self.workspace.removeFolder(picked.id);
    }
};

fn removeRootFolder(_: *anyopaque, accessor: ServicesAccessor) !void {
    const ws = try accessor.get(workspace_service.workspace_context_service_id);
    var arena = std.heap.ArenaAllocator.init(ws.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resources = try files.getMultiSelectedResources(a, accessor, null);
    var removed_any = false;
    for (resources) |resource| {
        if (!std.mem.eql(u8, resource.scheme, "file")) continue;
        const path = std_uri.fsPath(resource, a) catch continue;
        for (ws.getWorkspace().folders.items) |folder| {
            if (std.mem.eql(u8, folder.resource, path)) {
                try ws.removeFolder(folder.resource);
                removed_any = true;
                break;
            }
        }
    }
    if (removed_any) return;
    const folders = ws.getWorkspace().folders.items;
    if (folders.len == 0) return;
    var items: std.ArrayList(quick.QuickPickItem) = .empty;
    for (folders) |folder| {
        try items.append(a, .{ .item = .{
            .id = folder.resource,
            .label = folder.name,
            .description = folder.resource,
        } });
    }
    const input = try accessor.get(quick.quick_input_service_id);
    const state = try ws.allocator.create(RemoveFolderPicker);
    errdefer ws.allocator.destroy(state);
    state.* = .{ .allocator = ws.allocator, .workspace = ws };
    try input.pick(items.items, .{ .placeholder = "Select folder to remove from workspace" }, RemoveFolderPicker.selected, state);
}

fn decodeUri(allocator: std.mem.Allocator, argument: CommandArgument) !?std.Uri {
    if (argument.as(std.Uri)) |uri| return uri.*;
    const args = argument.jsonArguments() orelse return error.InvalidCommandArgument;
    if (args.len == 0 or args[0] == .null) return null;
    if (args[0] != .object) return error.InvalidCommandArgument;
    const encoded = try std_uri.encodedResourceFromJson(allocator, args[0]);
    return try std.Uri.parse(encoded);
}

fn copyPathAction(comptime relative: bool) actions.Action2 {
    const id = if (relative) "copyRelativeFilePath" else "copyFilePath";
    const primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyC) | if (relative) key_codes.KeyMod.Shift else @as(u32, 0);
    const chord = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), primary);
    const win = if (relative) key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyC)) else key_codes.KeyMod.Shift | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyC);
    return .{
        .command = .{ .id = id, .title = if (relative) "Copy Relative Path of Active File" else "Copy Path of Active File", .category = "File" },
        .f1 = true,
        .context = @constCast(&{}),
        .keybindings = comptime &.{
            .{ .id = id, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib), .when = &not_editor_focus, .bindings = .{ .primary = primary, .win = .{ .primary = win } } },
            .{ .id = id, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib), .when = &editor_focus, .bindings = .{ .primary = chord, .win = .{ .primary = win } } },
        },
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                try copyResources(accessor, relative, null);
            }
        }.run,
        .run_with_argument_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor, argument: CommandArgument) !void {
                const workspace = try accessor.get(workspace_service.workspace_context_service_id);
                var arena = std.heap.ArenaAllocator.init(workspace.allocator);
                defer arena.deinit();
                try copyResources(accessor, relative, try decodeUri(arena.allocator(), argument));
            }
        }.run,
    };
}

fn copyResources(accessor: ServicesAccessor, relative: bool, explicit: ?std.Uri) !void {
    const workspace = try accessor.get(workspace_service.workspace_context_service_id);
    var arena = std.heap.ArenaAllocator.init(workspace.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resources = try files.getMultiSelectedResources(a, accessor, explicit);
    if (resources.len == 0) return;
    const label_service = try accessor.get(labels.label_service_id);
    const config = try accessor.get(configuration.configuration_service_id);
    const key = if (relative) "explorer.copyRelativePathSeparator" else "explorer.copyPathSeparator";
    const value = config.getValue(key);
    const separator: ?u8 = if (value) |v| if (v.* == .string and v.string.len == 1 and (v.string[0] == '/' or v.string[0] == '\\')) v.string[0] else null else null;
    var paths: std.ArrayList([]const u8) = .empty;
    for (resources) |resource| {
        const path = try label_service.getUriLabel(a, resource, .{ .relative = relative, .noPrefix = true, .separator = separator });
        try paths.append(a, path);
    }
    const delimiter = if (@import("builtin").os.tag == .windows) "\r\n" else "\n";
    const service = try accessor.get(clipboard.clipboard_service_id);
    try service.writeText(try std.mem.join(a, delimiter, paths.items));
}

pub fn revealResource(accessor: ServicesAccessor, uri: std.Uri) !void {
    if (!std.mem.eql(u8, uri.scheme, "file")) return;
    const workspace = try accessor.get(workspace_service.workspace_context_service_id);
    var arena = std.heap.ArenaAllocator.init(workspace.allocator);
    defer arena.deinit();
    const path = try std_uri.fsPath(uri, arena.allocator());
    if (!workspace.isInsideWorkspace(path)) return;
    const service = try accessor.get(views.views_service_id);
    const sidebar = try service.openView(Sidebar, true) orelse return;
    try sidebar.revealPath(path);
}

fn revealDefault(_: *anyopaque, accessor: ServicesAccessor) !void {
    if (try files.getResourceForCommand(accessor, null)) |uri| try revealResource(accessor, uri);
}

fn revealArgument(_: *anyopaque, accessor: ServicesAccessor, argument: CommandArgument) !void {
    const workspace = try accessor.get(workspace_service.workspace_context_service_id);
    var arena = std.heap.ArenaAllocator.init(workspace.allocator);
    defer arena.deinit();
    if (try files.getResourceForCommand(accessor, try decodeUri(arena.allocator(), argument))) |uri| try revealResource(accessor, uri);
}

const action = @import("../../../../platform/actions/common/actions.zig").paletteAction;
pub const new_untitled = blk: {
    var descriptor = action("File", "workbench.action.files.newUntitledFile", "New Untitled Text File", newUntitled, null, .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyN) });
    descriptor.run_with_argument_fn = newUntitledArgument;
    break :blk descriptor;
};
pub const compare_saved = blk: {
    var descriptor = action("File", "workbench.files.action.compareWithSaved", "Compare Active File with Saved", compareSaved, null, .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), @backingInt(key_codes.KeyCode.KeyD)) });
    descriptor.run_with_argument_fn = compareSavedArgument;
    break :blk descriptor;
};

fn newUntitled(_: *anyopaque, accessor: ServicesAccessor) !void {
    try (try accessor.get(editor_service.editor_service_id)).newUntitled(null);
}
fn compareSaved(_: *anyopaque, accessor: ServicesAccessor) !void {
    try compareSavedResource(accessor, null);
}

fn compareSavedArgument(_: *anyopaque, accessor: ServicesAccessor, arg: CommandArgument) !void {
    var arena = std.heap.ArenaAllocator.init((try accessor.get(workspace_service.workspace_context_service_id)).allocator);
    defer arena.deinit();
    try compareSavedResource(accessor, try decodeUri(arena.allocator(), arg));
}

fn newUntitledArgument(_: *anyopaque, accessor: ServicesAccessor, arg: CommandArgument) !void {
    const args = arg.jsonArguments() orelse return error.InvalidCommandArgument;
    const language = if (args.len > 0 and args[0] == .object) args[0].object.get("languageId") else null;
    try (try accessor.get(editor_service.editor_service_id)).newUntitled(if (language) |id| if (id == .string) id.string else null else null);
}

fn compareSavedResource(accessor: ServicesAccessor, explicit: ?std.Uri) !void {
    const resource = try files.getResourceForCommand(accessor, explicit) orelse return;
    if (!std.mem.eql(u8, resource.scheme, "file")) return;
    try (try accessor.get(editor_service.editor_service_id)).openDiff(.{ .saved = resource }, .{ .resource = resource });
}
