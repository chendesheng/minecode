// Port of the active-editor subset of src/vs/workbench/contrib/files/browser/fileCommands.ts.
// Save-as dialogs are not ported here. Native
// file inputs own their text-file save and revert implementations.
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
const clipboard = @import("../../../../platform/clipboard/common/clipboardService.zig");
const labels = @import("../../../../platform/label/common/label.zig");
const configuration = @import("../../../../platform/configuration/common/configuration.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const contextkey = @import("../../../../platform/contextkey/common/contextkey.zig");
const views = @import("../../../services/views/common/viewsService.zig");
const Sidebar = @import("views/explorerView.zig").Sidebar;
const editor_focus = contextkey.Expr{ .Defined = "editorFocus" };
const not_editor_focus = contextkey.Expr{ .Not = "editorFocus" };

fn decodeUri(allocator: std.mem.Allocator, argument: CommandArgument) !?std.Uri {
    if (argument.as(std.Uri)) |uri| return uri.*;
    const args = argument.as([]const std.json.Value) orelse return error.InvalidCommandArgument;
    if (args.len == 0 or args.*[0] == .null) return null;
    if (args.*[0] != .object) return error.InvalidCommandArgument;
    const encoded = try std_uri.encodedResourceFromJson(allocator, args.*[0]);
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
    const args = arg.as([]const std.json.Value) orelse return error.InvalidCommandArgument;
    const language = if (args.len > 0 and args.*[0] == .object) args.*[0].object.get("languageId") else null;
    try (try accessor.get(editor_service.editor_service_id)).newUntitled(if (language) |id| if (id == .string) id.string else null else null);
}

fn compareSavedResource(accessor: ServicesAccessor, explicit: ?std.Uri) !void {
    const resource = try files.getResourceForCommand(accessor, explicit) orelse return;
    if (!std.mem.eql(u8, resource.scheme, "file")) return;
    try (try accessor.get(editor_service.editor_service_id)).openDiff(.{ .saved = resource }, .{ .resource = resource });
}
