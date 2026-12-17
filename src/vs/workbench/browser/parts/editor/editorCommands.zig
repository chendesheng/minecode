// Port of resource opening and registerEditorMoveCopyCommand from
// src/vs/workbench/browser/parts/editor/editorCommands.ts.
// The terminal has no separate auxiliary-window groups; tab and group
// movement use the mounted EditorGroupView and its model/transfer contracts.
// The resource commands handle editor URIs supplied by SCM providers in the
// active group. The terminal currently displays the diff title on the modified
// side and does not implement API column/options tuples or external opening here.
const std = @import("std");
const commands = @import("../../../../platform/commands/common/commands.zig");
const InstantiationService = @import("../../../../platform/instantiation/common/instantiationService.zig").InstantiationService;
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const editor_service = @import("../../../services/editor/common/editorService.zig");

pub const API_OPEN_EDITOR_COMMAND_ID = "_workbench.open";
pub const API_OPEN_DIFF_EDITOR_COMMAND_ID = "_workbench.diff";

pub fn registerApiEditorCommands(registry: *commands.CommandRegistry, instantiation: *InstantiationService) !void {
    inline for (.{ API_OPEN_EDITOR_COMMAND_ID, API_OPEN_DIFF_EDITOR_COMMAND_ID }, 0..) |id, index| {
        try registry.register(.{
            .id = id,
            .context = instantiation,
            .run = missingResource,
            .run_with_argument = struct {
                fn run(context: *anyopaque, argument: commands.CommandArgument) !void {
                    const service: *InstantiationService = @ptrCast(@alignCast(context));
                    const args = argument.as(std.json.Value) orelse return error.InvalidArgument;
                    if (args.* != .array or args.array.items.len <= index) return error.InvalidArgument;
                    try service.invokeFunction(openResource, .{ service.allocator, args.array.items, index == 1 });
                }
            }.run,
        });
    }
}

fn missingResource(_: *anyopaque) !void {
    return error.InvalidArgument;
}

fn resourceUri(allocator: std.mem.Allocator, value: std.json.Value) !std.Uri {
    const encoded = switch (value) {
        .string => |text| text,
        .object => try @import("../../../../base/common/stdUri.zig").encodedResourceFromJson(allocator, value),
        else => return error.InvalidArgument,
    };
    return std.Uri.parse(encoded);
}

fn openResource(accessor: ServicesAccessor, allocator: std.mem.Allocator, args: []const std.json.Value, diff: bool) !void {
    const editors = try accessor.get(editor_service.editor_service_id);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const resource = try resourceUri(a, args[0]);
    const label_arg = if (args.len > 2) args[2] else std.json.Value.null;
    const label: ?[]const u8 = switch (label_arg) {
        .string => |text| text,
        .object => |obj| if (obj.get("label")) |value| if (value == .string) value.string else null else null,
        else => null,
    };
    if (!diff) return editors.requestOpenResourceUri(resource, label orelse std.fs.path.basename(try resource.path.toRawMaybeAlloc(a)));
    const modified = try resourceUri(a, args[1]);
    return editors.openDiff(.{ .resource = resource }, if (label) |title|
        .{ .labeled_resource = .{ .resource = modified, .label = title } }
    else
        .{ .resource = modified });
}
const Tab = @import("editorPane.zig").Tab;
const GroupView = @import("editorGroupView.zig").EditorGroupView(*Tab);
const GroupActions = @import("editorActions.zig").GroupActions;
const EditorInput = @import("../../../common/editor/editorInput.zig").EditorInput;
const GroupIdentifier = @import("../../../common/editor.zig").GroupIdentifier;

const key_codes = @import("../../../../base/common/keyCodes.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const Expr = @import("../../../../platform/contextkey/common/contextkey.zig").Expr;
const in_modal = Expr{ .Defined = "editorPartModal" };
const no_suggestions = Expr{ .Not = "suggestWidgetVisible" };
const no_editor_focus = Expr{ .Not = "editorFocus" };
const editor_focus = Expr{ .Defined = "editorFocus" };
const close_when = Expr{ .And = @constCast(&[_]*const Expr{ &in_modal, &no_suggestions, &no_editor_focus }) };
const close_text_when = Expr{ .And = @constCast(&[_]*const Expr{ &in_modal, &no_suggestions, &editor_focus }) };
pub const CLOSE_MODAL_EDITOR_COMMAND_ID = @import("modalEditorPart.zig").CLOSE_MODAL_EDITOR_COMMAND_ID;
pub const MOVE_MODAL_EDITOR_TO_MAIN_COMMAND_ID = @import("modalEditorPart.zig").MOVE_MODAL_EDITOR_TO_MAIN_COMMAND_ID;
pub const TOGGLE_MODAL_EDITOR_MAXIMIZED_COMMAND_ID = @import("modalEditorPart.zig").TOGGLE_MODAL_EDITOR_MAXIMIZED_COMMAND_ID;

pub fn modalEditorCommands(groups: *GroupActions) [3]@import("../../../../platform/actions/common/actions.zig").Action2 {
    var close = groups.action(CLOSE_MODAL_EDITOR_COMMAND_ID, "Close Modal Editor", GroupActions.closeModalEditor, .{});
    close.command.precondition = &in_modal;
    close.keybindings = &.{
        .{ .id = CLOSE_MODAL_EDITOR_COMMAND_ID, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib) + 10, .when = &close_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape) } },
        .{ .id = CLOSE_MODAL_EDITOR_COMMAND_ID, .weight = @backingInt(bindings.KeybindingWeight.EditorContrib) - 1, .when = &close_text_when, .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape) } },
    };
    var toggle = groups.action(TOGGLE_MODAL_EDITOR_MAXIMIZED_COMMAND_ID, "Maximize Modal Editor", GroupActions.toggleModalEditorMaximized, .{});
    toggle.command.precondition = &in_modal;
    var move = groups.action(MOVE_MODAL_EDITOR_TO_MAIN_COMMAND_ID, "Open Modal Editor in Main Window", GroupActions.moveModalEditorToMain, .{});
    move.command.precondition = &in_modal;
    return .{ close, toggle, move };
}

pub const REOPEN_ACTIVE_EDITOR_WITH_COMMAND_ID = "reopenActiveEditorWith";

pub const ReopenActiveEditorWithArgs = struct {
    editor_id: []const u8,
    group_id: ?GroupIdentifier = null,
    editor_index: ?usize = null,
};

/// Port of reopenEditorWith for an explicit override from the editor-type
/// picker. The current text-backed override keeps the working copy and pane.
/// Interactive resolver prompts and non-text custom documents remain open.
pub fn registerReopenEditorWith(registry: *commands.CommandRegistry, instantiation: *InstantiationService) !void {
    try registry.register(.{
        .id = REOPEN_ACTIVE_EDITOR_WITH_COMMAND_ID,
        .context = instantiation,
        .run = struct {
            fn run(_: *anyopaque) !void {
                return error.InvalidArguments;
            }
        }.run,
        .run_with_argument = struct {
            fn run(context: *anyopaque, argument: commands.CommandArgument) !void {
                const service: *InstantiationService = @ptrCast(@alignCast(context));
                const args = argument.as(ReopenActiveEditorWithArgs) orelse return error.InvalidArguments;
                try service.invokeFunction(reopenEditorWith, .{ service.allocator, args.* });
            }
        }.run,
    });
}

fn reopenEditorWith(accessor: ServicesAccessor, allocator: std.mem.Allocator, args: ReopenActiveEditorWithArgs) !void {
    const groups = try accessor.get(@import("../../../services/editor/common/editorGroupsService.zig").editor_groups_service_id);
    const editors = try accessor.get(editor_service.editor_service_id);
    const group = (if (args.group_id) |id| groups.getGroup(id) else groups.activeGroup()) orelse return;
    const target = group.getEditorByIndex(args.editor_index orelse group.activeEditorIndex() orelse return) orelse return;
    // editorCommandsContext.getMultiSelectContext expands a selected tab
    // to the selection. An unselected context target acts on itself.
    const selected = try group.selectedEditors(allocator);
    defer allocator.free(selected);
    const inputs: []const *EditorInput = if (std.mem.indexOfScalar(*EditorInput, selected, target) != null) selected else &.{target};
    const replacements = try allocator.alloc(editor_service.EditorReplacement, inputs.len);
    defer allocator.free(replacements);
    for (inputs, replacements) |input, *item| {
        item.* = .{ .editor = input, .resource = input.resource orelse return, .options = .{ .override_editor_id = args.editor_id } };
    }
    try editors.replaceEditors(replacements, group.id);
}

pub const MOVE_ACTIVE_EDITOR_COMMAND_ID = "moveActiveEditor";
pub const OPEN_EDITOR_AT_INDEX_COMMAND_ID = "workbench.action.openEditorAtIndex";

/// The numbered actions bind a fixed index. The unsuffixed command
/// receives a zero-based index from executeCommand.
pub fn registerEditorGroupCommands(registry: *commands.CommandRegistry, groups: *GroupActions) !void {
    try registry.register(.{
        .id = OPEN_EDITOR_AT_INDEX_COMMAND_ID,
        .context = groups,
        .run = struct {
            fn run(_: *anyopaque) !void {}
        }.run,
        .run_with_argument = openEditorAtIndex,
    });
    try registry.register(.{
        .id = MOVE_ACTIVE_EDITOR_COMMAND_ID,
        .context = groups,
        .run = moveDefault,
        .run_with_argument = moveSelectedEditors,
    });
}

fn openEditorAtIndex(context: *anyopaque, argument: commands.CommandArgument) !void {
    const groups: *GroupActions = @ptrCast(@alignCast(context));
    const args = argument.jsonArguments() orelse return error.InvalidCommandArgument;
    if (args.len == 0 or args[0] != .integer) return;
    try groups.activateIndex(std.math.cast(usize, args[0].integer) orelse return);
}

fn moveDefault(context: *anyopaque) !void {
    try moveActiveEditor(@ptrCast(@alignCast(context)), "right", "tab", 1);
}

fn moveSelectedEditors(context: *anyopaque, argument: commands.CommandArgument) !void {
    const core = @import("../../../../editor/browser/coreCommands.zig");
    const args = argument.jsonArguments() orelse return error.InvalidCommandArgument;
    if (args.len == 0) return moveDefault(context);
    const object = core.commandObject(args) orelse return error.InvalidCommandArgument;
    const to = core.objectString(object, "to") orelse return error.InvalidCommandArgument;
    const by = if (object.contains("by")) core.objectString(object, "by") orelse return error.InvalidCommandArgument else "tab";
    const value = if (object.contains("value")) core.objectUsize(object, "value") orelse return error.InvalidCommandArgument else 1;
    try moveActiveEditor(@ptrCast(@alignCast(context)), to, by, value);
}

const MoveTo = enum { first, last, left, right, up, down, center, position, previous, next };

/// moveCopySelectedEditors: upstream argument defaults and selected-editor
/// ordering. This entry point backs moveActiveEditor from the extension API.
fn moveActiveEditor(groups: *GroupActions, to_arg: []const u8, by_arg: []const u8, value: usize) !void {
    const to = if (to_arg.len == 0) .right else std.meta.stringToEnum(MoveTo, to_arg) orelse return;
    const source = groups.part.activeView() orelse return;
    const selected = try source.group.model.selectedEditors(groups.part.allocator);
    defer groups.part.allocator.free(selected);
    if (selected.len == 0) return;
    if (by_arg.len == 0 or std.mem.eql(u8, by_arg, "tab")) {
        try moveTabs(source, selected, to, value);
    } else if (std.mem.eql(u8, by_arg, "group")) {
        try moveEditorsToGroup(groups, source, selected, to, value);
    }
}

fn moveTabs(group: *GroupView, editors: []*EditorInput, to: MoveTo, value: usize) !void {
    const first_index = group.group.model.indexOf(.{ .input = editors[0] }) orelse return;
    if (to == .first or to == .right or (to == .position and value < first_index))
        std.mem.reverse(*EditorInput, editors);
    for (editors) |input| try moveTab(group, input, to, value);
    group.syncActivePane();
}

fn moveTab(group: *GroupView, input: *EditorInput, to: MoveTo, value: usize) !void {
    const count = group.group.model.count();
    if (count == 0) return;
    const index = group.group.model.indexOf(.{ .input = input }) orelse return;
    const next = switch (to) {
        .first => 0,
        .last => count - 1,
        .left => index -| value,
        .right => @min(index +| value, count - 1),
        .center => (count + 1) / 2 - 1, // Math.round(count / 2) - 1
        .position => @min(value -| 1, count - 1),
        else => index,
    };
    _ = try group.group.model.moveEditor(input, @intCast(next));
}

fn moveEditorsToGroup(groups: *GroupActions, source: *GroupView, editors: []*EditorInput, to: MoveTo, value: usize) !void {
    const target: *GroupView = switch (to) {
        .center, .position => blk: {
            const ordered = try groups.part.orderedViews(groups.part.allocator);
            defer groups.part.allocator.free(ordered);
            const position = if (to == .center) @divFloor(ordered.len, 2) else value;
            if (to == .center and ordered.len % 2 != 0) return;
            if (position == 0 or position > ordered.len) return;
            break :blk ordered[position - 1];
        },
        else => try groups.resolveGroupTarget(source, std.meta.stringToEnum(GroupActions.GroupTarget, @tagName(to)) orelse return, true) orelse return,
    };
    if (target == source) {
        target.focus();
        return;
    }
    // prepareMoveCopyEditors: active selected editor first, then inactive
    // editors in inverse visual order. Opening inactive tabs to its right
    // preserves their original visual ordering.
    const active = source.group.model.activeEditor() orelse editors[0];
    const active_selected = if (std.mem.indexOfScalar(*EditorInput, editors, active) != null) active else editors[0];
    const moved_active = try moveOne(groups, source, target, active_selected, true);
    var index = editors.len;
    while (index > 0) {
        index -= 1;
        if (editors[index] == active_selected) continue;
        _ = try moveOne(groups, source, target, editors[index], false);
    }
    if (source.tabs.items.len == 0) groups.part.collapseGroup(source, groups.transfer);
    if (moved_active) |tab| try target.activateTab(tab);
    target.focus();
}

fn moveOne(groups: *GroupActions, source: *GroupView, target: *GroupView, input: *EditorInput, active: bool) !?*Tab {
    const tab = source.tabForInput(input) orelse return null;
    return try source.moveEditor(target, tab, .{
        .pinned = true,
        .sticky = source.group.model.isSticky(.{ .editor = input }),
        .active = active,
    }, groups.transfer.copy.lifecycle);
}
