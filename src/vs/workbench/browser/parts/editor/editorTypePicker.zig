// Port of `src/vs/workbench/browser/parts/editor/editorTypePicker.ts`.
//
// Determines the editor types available for the active editor's resource and
// builds the actions shown in the breadcrumbs editor-type dropdown and the
// "Reopen Editor With" submenu.

const std = @import("std");
const Allocator = std.mem.Allocator;
const actions_mod = @import("../../../../base/common/actions.zig");
const Action = actions_mod.Action;
const IAction = actions_mod.IAction;
const Separator = actions_mod.Separator;
const SubmenuAction = actions_mod.SubmenuAction;
const DEFAULT_EDITOR_ASSOCIATION = @import("../../../common/editor.zig").DEFAULT_EDITOR_ASSOCIATION;
const resolver_mod = @import("../../../services/editor/common/editorResolverService.zig");
const EditorMatches = resolver_mod.EditorMatches;
const IEditorResolverService = resolver_mod.IEditorResolverService;
const RegisteredEditorInfo = resolver_mod.RegisteredEditorInfo;

pub const ActiveEditorInfo = struct {
    resource: ?[]const u8 = null,
    editor_id: ?[]const u8 = null,
    is_diff_editor: bool = false,
    original_resource: ?[]const u8 = null,
    modified_resource: ?[]const u8 = null,
    is_untitled: bool = false,
    has_text_model: bool = true,
    is_singleton: bool = false,
    can_open_to_side: bool = true,
};

pub const AvailableEditorTypes = struct {
    resource: []const u8,
    is_diff_editor: bool,
    original_resource: ?[]const u8,
    modified_resource: ?[]const u8,
    current_id: []const u8,
    editor_matches: EditorMatches,
    editors: []const RegisteredEditorInfo,

    pub fn deinit(self: *AvailableEditorTypes) void {
        self.editor_matches.deinit();
    }
};

/// The menu owns the resource and editor IDs. Re-resolve the group when
/// invoking an action since the user may have switched editors meanwhile.
pub const EditorTypeActions = struct {
    const commands = @import("../../../../platform/commands/common/commands.zig");
    const editor_commands = @import("editorCommands.zig");
    const Tab = @import("editorPane.zig").Tab;
    const Group = @import("editorGroupView.zig").EditorGroupView(*Tab);

    part: *@import("editorPart.zig").EditorPart(Group),
    group_id: @import("../../../common/editor.zig").GroupIdentifier,
    editor_index: ?usize,
    source: *const @import("../../../common/editor/editorInput.zig").EditorInput,
    resource: []const u8,
    resolver: IEditorResolverService,
    editors: *const @import("../../../services/editor/common/editorService.zig").IEditorService,
    registry: *const commands.CommandRegistry,
    layout: *const @import("../../../services/layout/browser/layoutService.zig").IWorkbenchLayoutService,

    pub fn host(self: *@This()) ActionHost {
        return .{ .context = self, .reopen_active_editor_with = reopen, .open_to_side = openToSide, .set_default_editor = setDefault, .open_resource = openResource };
    }

    pub fn focusOnHide(ptr: *anyopaque) void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        self.layout.focusPart(.editor);
    }

    fn reopen(ptr: *anyopaque, editor_id: []const u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        const args = editor_commands.ReopenActiveEditorWithArgs{
            .editor_id = editor_id,
            .group_id = self.group_id,
            .editor_index = self.editor_index,
        };
        _ = try self.registry.executeWithArgument(editor_commands.REOPEN_ACTIVE_EDITOR_WITH_COMMAND_ID, commands.CommandArgument.from(editor_commands.ReopenActiveEditorWithArgs, &args));
    }

    fn openToSide(ptr: *anyopaque, editor_id: []const u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        const group = self.part.service.getGroup(self.group_id) orelse return error.GroupNotFound;
        const view = self.part.viewForGroup(group) orelse return error.GroupNotFound;
        self.part.service.activateGroup(group);
        var options = @import("../../../services/editor/common/editorService.zig").OpenOptions{
            .pinned = true,
            .preserve_focus = false,
            .override_editor_id = editor_id,
        };
        if (self.editor_index) |index| {
            if (group.model.getEditorByIndex(index)) |input| {
                if (input == self.source) {
                    const restored = try @import("editor.zig").fillActiveEditorSelection(self.part.allocator, view, input, .{});
                    if (restored.selection) |selection| {
                        options.selection_model = @import("../../../../editor/common/core/range.zig").Range.fromPositions(selection.getStartPosition(), selection.getEndPosition());
                    }
                }
            }
        }
        try self.editors.requestOpenEditor(self.resource, options, .side);
    }

    fn setDefault(ptr: *anyopaque, resource: []const u8, editor_id: []const u8, for_diff_editor: bool) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        try self.resolver.setDefaultEditor(resource, editor_id, for_diff_editor);
    }

    fn openResource(ptr: *anyopaque, resource: []const u8) anyerror!void {
        const self: *@This() = @ptrCast(@alignCast(ptr));
        try self.editors.requestOpenEditor(resource, .{}, .active);
    }
};

pub const ActionHost = struct {
    context: *anyopaque,
    reopen_active_editor_with: *const fn (*anyopaque, editor_id: []const u8) anyerror!void,
    open_to_side: *const fn (*anyopaque, editor_id: []const u8) anyerror!void,
    set_default_editor: *const fn (*anyopaque, resource: []const u8, editor_id: []const u8, for_diff_editor: bool) anyerror!void,
    open_resource: ?*const fn (*anyopaque, resource: []const u8) anyerror!void = null,
};

/// Mirrors `canSwitchUntitledEditor` in `src/vs/workbench/common/contextkeys.ts`.
pub fn canSwitchUntitledEditor(info: ActiveEditorInfo) bool {
    if (!info.is_untitled) return true;
    const current_id = info.editor_id orelse DEFAULT_EDITOR_ASSOCIATION.id;
    return std.mem.eql(u8, current_id, DEFAULT_EDITOR_ASSOCIATION.id) or info.has_text_model;
}

/// Determines the editors available for the given active editor's resource.
/// Returns `null` when there is nothing meaningful to switch between: no
/// resource, only the default text editor, an exclusive editor, or an untitled
/// file whose contents a custom editor took over without a text model.
pub fn getAvailableEditorTypes(
    allocator: Allocator,
    active_editor: ?ActiveEditorInfo,
    editor_resolver_service: IEditorResolverService,
    hidden_editor_ids: []const []const u8,
) !?AvailableEditorTypes {
    const active = active_editor orelse return null;
    if (!canSwitchUntitledEditor(active)) return null;

    const resource = (if (active.is_diff_editor) active.modified_resource else null) orelse active.resource orelse return null;
    const current_id = active.editor_id orelse DEFAULT_EDITOR_ASSOCIATION.id;

    var editor_matches = try editor_resolver_service.getEditorMatches(allocator, resource, .{
        .is_diff_editor = active.is_diff_editor,
    });
    errdefer editor_matches.deinit();

    const arena = editor_matches.arena.allocator();
    var editors: std.ArrayList(RegisteredEditorInfo) = .empty;
    for (editor_matches.matches) |match| {
        if (resolver_mod.isUnconfiguredUniversalOptionalEditorMatch(match) and
            !std.mem.eql(u8, match.editor.id, current_id))
        {
            continue;
        }
        const is_hidden = for (hidden_editor_ids) |hidden_id| {
            if (std.mem.eql(u8, match.editor.id, hidden_id)) break true;
        } else false;
        if (is_hidden and !std.mem.eql(u8, match.editor.id, current_id)) {
            continue;
        }
        try editors.append(arena, match.editor);
    }

    if (editor_matches.has_exclusive_match or editors.items.len <= 1) {
        editor_matches.deinit();
        return null;
    }

    return .{
        .resource = try arena.dupe(u8, resource),
        .is_diff_editor = active.is_diff_editor,
        .original_resource = if (active.is_diff_editor and active.original_resource != null) try arena.dupe(u8, active.original_resource.?) else null,
        .modified_resource = if (active.is_diff_editor and active.modified_resource != null) try arena.dupe(u8, active.modified_resource.?) else null,
        .current_id = try arena.dupe(u8, current_id),
        .editor_matches = editor_matches,
        .editors = try editors.toOwnedSlice(arena),
    };
}

/// The label to show for an editor type. In a diff context the default text
/// editor is presented as "Text Diff Editor" to match how it actually opens.
pub fn editorTypeDisplayLabel(editor: RegisteredEditorInfo, is_diff_editor: bool) []const u8 {
    if (is_diff_editor and std.mem.eql(u8, editor.id, DEFAULT_EDITOR_ASSOCIATION.id)) {
        return "Text Diff Editor";
    }
    return editor.label;
}

fn labelWithSource(arena: Allocator, editor: RegisteredEditorInfo, is_diff_editor: bool) ![]const u8 {
    const label = editorTypeDisplayLabel(editor, is_diff_editor);
    if (editor.detail) |detail| {
        if (detail.len > 0 and !std.mem.eql(u8, detail, DEFAULT_EDITOR_ASSOCIATION.provider_display_name)) {
            return std.fmt.allocPrint(arena, "{s} - {s}", .{ label, detail });
        }
    }
    return arena.dupe(u8, label);
}

const ReopenCallbackContext = struct {
    host: ActionHost,
    editor_id: []const u8,

    fn run(ptr: *anyopaque, _: ?*const anyopaque) anyerror!void {
        const self: *ReopenCallbackContext = @ptrCast(@alignCast(ptr));
        try self.host.reopen_active_editor_with(self.host.context, self.editor_id);
    }
};

const OpenToSideCallbackContext = struct {
    host: ActionHost,
    editor_id: []const u8,

    fn run(ptr: *anyopaque, _: ?*const anyopaque) anyerror!void {
        const self: *OpenToSideCallbackContext = @ptrCast(@alignCast(ptr));
        try self.host.open_to_side(self.host.context, self.editor_id);
    }
};

const SetDefaultCallbackContext = struct {
    host: ActionHost,
    resource: []const u8,
    editor_id: []const u8,
    is_diff_editor: bool,

    fn run(ptr: *anyopaque, _: ?*const anyopaque) anyerror!void {
        const self: *SetDefaultCallbackContext = @ptrCast(@alignCast(ptr));
        try self.host.set_default_editor(self.host.context, self.resource, self.editor_id, self.is_diff_editor);
        try self.host.reopen_active_editor_with(self.host.context, self.editor_id);
    }
};

const OpenResourceCallbackContext = struct {
    host: ActionHost,
    resource: []const u8,

    fn run(ptr: *anyopaque, _: ?*const anyopaque) anyerror!void {
        const self: *OpenResourceCallbackContext = @ptrCast(@alignCast(ptr));
        const open_fn = self.host.open_resource orelse return;
        try open_fn(self.host.context, self.resource);
    }
};

/// Builds the actions that let the user switch between the editor types
/// available for a resource: one "reopen with" action per available editor (the
/// current one checked, with an Alt-mode "(Open to the Side)" alternative), a
/// "Set Default" submenu for persisting the choice, and — for diffs — actions
/// to open either side as a standalone editor. All actions are allocated in `arena`.
pub fn createEditorTypeActions(
    arena: Allocator,
    available: *const AvailableEditorTypes,
    is_singleton: bool,
    can_open_to_side: bool,
    host: ActionHost,
) ![]const IAction {
    const default_rule = available.editor_matches.defaultRule();
    const glob = default_rule.association_pattern;
    const owned_resource = try arena.dupe(u8, available.resource);

    var actions: std.ArrayList(IAction) = .empty;

    // Reopen the active editor with the chosen editor type. The currently active type is checked.
    for (available.editors) |editor| {
        const owned_id = try arena.dupe(u8, editor.id);
        const label = try labelWithSource(arena, editor, available.is_diff_editor);
        const is_current = std.mem.eql(u8, editor.id, available.current_id);

        var alt_iface: ?*const IAction = null;
        if (!(is_current and is_singleton)) {
            const alt_ctx = try arena.create(OpenToSideCallbackContext);
            alt_ctx.* = .{ .host = host, .editor_id = owned_id };
            const alt_action = try arena.create(Action);
            alt_action.* = try actions_mod.toAction(arena, .{
                .id = try std.fmt.allocPrint(arena, "editorType.openToSide.{s}", .{owned_id}),
                .label = try std.fmt.allocPrint(arena, "{s} (Open to the Side)", .{label}),
                .enabled = can_open_to_side,
                .callback = OpenToSideCallbackContext.run,
                .callback_context = alt_ctx,
            });
            const iface_ptr = try arena.create(IAction);
            iface_ptr.* = alt_action.interface();
            alt_iface = iface_ptr;
        }

        const reopen_ctx = try arena.create(ReopenCallbackContext);
        reopen_ctx.* = .{ .host = host, .editor_id = owned_id };
        const action = try arena.create(Action);
        action.* = try actions_mod.toAction(arena, .{
            .id = owned_id,
            .label = label,
            .checked = is_current,
            .alt = alt_iface,
            .callback = ReopenCallbackContext.run,
            .callback_context = reopen_ctx,
        });
        try actions.append(arena, action.interface());
    }

    const sep = try arena.create(Separator);
    sep.* = .{};
    try actions.append(arena, sep.interface());

    // Persist the chosen editor as the default for this file type.
    var set_default_actions: std.ArrayList(IAction) = .empty;
    for (available.editors) |editor| {
        const owned_id = try arena.dupe(u8, editor.id);
        const set_ctx = try arena.create(SetDefaultCallbackContext);
        set_ctx.* = .{
            .host = host,
            .resource = owned_resource,
            .editor_id = owned_id,
            .is_diff_editor = available.is_diff_editor,
        };
        const action = try arena.create(Action);
        action.* = try actions_mod.toAction(arena, .{
            .id = try std.fmt.allocPrint(arena, "setDefault.{s}", .{owned_id}),
            .label = try labelWithSource(arena, editor, available.is_diff_editor),
            .checked = std.mem.eql(u8, editor.id, default_rule.editor.id),
            .callback = SetDefaultCallbackContext.run,
            .callback_context = set_ctx,
        });
        try set_default_actions.append(arena, action.interface());
    }

    const submenu_label = if (available.is_diff_editor)
        try std.fmt.allocPrint(arena, "Set Default (Diff Only) for '{s}'", .{glob})
    else
        try std.fmt.allocPrint(arena, "Set Default for '{s}'", .{glob});
    const set_default_submenu = try arena.create(SubmenuAction);
    set_default_submenu.* = .{
        .id = "editorType.setDefault",
        .label = submenu_label,
        .actions = try set_default_actions.toOwnedSlice(arena),
    };
    try actions.append(arena, set_default_submenu.interface());

    // For diffs, offer to open either side as a standalone editor.
    if (available.is_diff_editor and host.open_resource != null) {
        const diff_sep = try arena.create(Separator);
        diff_sep.* = .{};
        try actions.append(arena, diff_sep.interface());
        if (available.original_resource) |original| {
            const ctx = try arena.create(OpenResourceCallbackContext);
            ctx.* = .{ .host = host, .resource = try arena.dupe(u8, original) };
            const action = try arena.create(Action);
            action.* = try actions_mod.toAction(arena, .{
                .id = "editorType.openOriginal",
                .label = "Open Original",
                .callback = OpenResourceCallbackContext.run,
                .callback_context = ctx,
            });
            try actions.append(arena, action.interface());
        }
        if (available.modified_resource) |modified| {
            const ctx = try arena.create(OpenResourceCallbackContext);
            ctx.* = .{ .host = host, .resource = try arena.dupe(u8, modified) };
            const action = try arena.create(Action);
            action.* = try actions_mod.toAction(arena, .{
                .id = "editorType.openModified",
                .label = "Open Modified",
                .callback = OpenResourceCallbackContext.run,
                .callback_context = ctx,
            });
            try actions.append(arena, action.interface());
        }
    }

    return actions.toOwnedSlice(arena);
}
