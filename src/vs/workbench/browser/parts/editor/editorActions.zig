// Port of the portable editor actions in `src/vs/workbench/browser/parts/editor/editorActions.ts`.
const actions = @import("../../../../platform/actions/common/actions.zig");
const bindings = @import("../../../../platform/keybinding/common/keybindingsRegistry.zig");
const key_codes = @import("../../../../base/common/keyCodes.zig");
const ServicesAccessor = @import("../../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const layout = @import("../../../services/layout/browser/layoutService.zig");
const groups = @import("../../../services/editor/common/editorGroupsService.zig");

fn focusGroupAction(comptime id: []const u8, title: []const u8, comptime scope: ?groups.IFindGroupScope, comptime binding: ?u32) actions.Action2 {
    return .{
        .command = .{ .id = id, .title = title, .category = "View" },
        .f1 = true,
        .keybindings = if (binding) |primary| &.{.{ .id = id, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib), .bindings = .{ .primary = primary } }} else &.{},
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) anyerror!void {
                const service = try accessor.get(groups.editor_groups_service_id);
                const active = service.activeGroup() orelse return;
                const target = if (scope) |find| try service.findGroup(find, active, true) orelse return else active;
                target.focus();
            }
        }.run,
    };
}

fn chord(comptime arrow: key_codes.KeyCode) u32 {
    const modifier = key_codes.KeyMod.CtrlCmd;
    return key_codes.KeyChord(modifier | @backingInt(key_codes.KeyCode.KeyK), modifier | @backingInt(arrow));
}

pub const focus_group_actions = [_]actions.Action2{
    focusGroupAction("workbench.action.focusActiveEditorGroup", "Focus Active Editor Group", null, null),
    focusGroupAction("workbench.action.focusFirstEditorGroup", "Focus First Editor Group", .{ .location = .first }, key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.Digit1)),
    focusGroupAction("workbench.action.focusLastEditorGroup", "Focus Last Editor Group", .{ .location = .last }, null),
    focusGroupAction("workbench.action.focusNextGroup", "Focus Next Editor Group", .{ .location = .next }, null),
    focusGroupAction("workbench.action.focusPreviousGroup", "Focus Previous Editor Group", .{ .location = .previous }, null),
    focusGroupAction("workbench.action.focusLeftGroup", "Focus Left Editor Group", .{ .direction = .LEFT }, chord(.LeftArrow)),
    focusGroupAction("workbench.action.focusRightGroup", "Focus Right Editor Group", .{ .direction = .RIGHT }, chord(.RightArrow)),
    focusGroupAction("workbench.action.focusAboveGroup", "Focus Editor Group Above", .{ .direction = .UP }, chord(.UpArrow)),
    focusGroupAction("workbench.action.focusBelowGroup", "Focus Editor Group Below", .{ .direction = .DOWN }, chord(.DownArrow)),
};

// The palette retains these existing terminal labels and IDs.
pub const navigate_between_groups_action = focusGroupAction("workbench.action.navigateEditorGroups", "Cycle Editor Groups", .{ .location = .next }, null);

pub const reset_group_sizes_action: actions.Action2 = .{
    .command = .{ .id = "workbench.action.evenEditorWidths", .title = "Reset Editor Group Sizes", .category = "View" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = resetGroupSizes,
};

fn resetGroupSizes(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(groups.editor_groups_service_id);
    service.arrangeGroups(.EVEN);
}

// AbstractCreateEditorGroupAction: the new group becomes active, but a
// focused sidebar/list stays focused so it can open an input in that group.
fn newGroupAction(comptime id: []const u8, title: []const u8, comptime direction: groups.GroupDirection) actions.Action2 {
    return .{
        .command = .{ .id = id, .title = title, .category = "View" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                const service = try accessor.get(groups.editor_groups_service_id);
                const layout_service = try accessor.get(layout.layout_service_id);
                const focus_new_group = layout_service.hasFocus(.editor);
                const source = service.activeGroup() orelse return;
                const group = try service.addGroup(source, direction);
                service.activateGroup(group);
                if (focus_new_group) group.focus();
            }
        }.run,
    };
}

pub const new_group_actions = [_]actions.Action2{
    newGroupAction("workbench.action.newGroupLeft", "New Editor Group to the Left", .LEFT),
    newGroupAction("workbench.action.newGroupRight", "New Editor Group to the Right", .RIGHT),
    newGroupAction("workbench.action.newGroupAbove", "New Editor Group Above", .UP),
    newGroupAction("workbench.action.newGroupBelow", "New Editor Group Below", .DOWN),
};

fn moveGroupAction(comptime id: []const u8, title: []const u8, comptime direction: groups.GroupDirection, comptime arrow: key_codes.KeyCode) actions.Action2 {
    return .{
        .command = .{ .id = id, .title = title, .category = "View" },
        .f1 = true,
        .keybindings = &.{.{ .id = id, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib), .bindings = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), @backingInt(arrow)) } }},
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                const service = try accessor.get(groups.editor_groups_service_id);
                const source = service.activeGroup() orelse return;
                const directions: [3]groups.GroupDirection = switch (direction) {
                    .LEFT, .RIGHT => .{ direction, .UP, .DOWN },
                    .UP, .DOWN => .{ direction, .LEFT, .RIGHT },
                };
                for (directions) |candidate| {
                    const target = try service.findGroup(.{ .direction = candidate }, source, false) orelse continue;
                    if (target.id == source.id) continue;
                    const moved = try service.moveGroup(source, target, direction);
                    service.activateGroup(moved);
                    return;
                }
            }
        }.run,
    };
}

pub const move_group_actions = [_]actions.Action2{
    moveGroupAction("workbench.action.moveActiveEditorGroupLeft", "Move Editor Group Left", .LEFT, .LeftArrow),
    moveGroupAction("workbench.action.moveActiveEditorGroupRight", "Move Editor Group Right", .RIGHT, .RightArrow),
    moveGroupAction("workbench.action.moveActiveEditorGroupUp", "Move Editor Group Up", .UP, .UpArrow),
    moveGroupAction("workbench.action.moveActiveEditorGroupDown", "Move Editor Group Down", .DOWN, .DownArrow),
};

const std = @import("std");
const dialogs = @import("../../../../platform/dialogs/common/dialogs.zig");
const file_dialogs = @import("../../../services/dialogs/browser/abstractFileDialogService.zig");
const Tab = @import("editorPane.zig").Tab;
const GroupView = @import("editorGroupView.zig").EditorGroupView(*Tab);
const EditorPart = @import("editorPart.zig").EditorPart(GroupView);

const HistoryService = @import("../../../services/history/browser/historyService.zig").HistoryService;
const history_service_id = @import("../../../services/history/common/history.zig").history_service_id;
const Capabilities = @import("../../../common/editor.zig").EditorInputCapabilities;

/// Port of AbstractCloseAllAction's default file-confirmation bucket,
/// revealEditorsToConfirm, revertEditors and doCloseAll. Native callbacks
/// dispose mounted panes and restore focus. Autosave-on-focus and custom
/// async-confirm buckets are not yet ported.
pub const AbstractCloseAllAction = struct {
    const Mode = enum { all, all_groups, others, other_groups, same_editor };
    const Target = struct { pane: *GroupView, tab: *Tab, confirm: bool };

    allocator: std.mem.Allocator,
    part: *EditorPart,
    host: EditorPart.CloseContext,
    targets: []Target,
    history: ?*HistoryService = null,
    collapse_host: ?EditorPart.TransferHost = null,
    refs: usize = 1,
    next_save: usize = 0,
    waiting_save: bool = false,
    advancing_save: bool = false,
    save_failed: bool = false,

    fn run(part: *EditorPart, dialog_service: dialogs.IDialogService, host: EditorPart.CloseContext, mode: Mode, history: ?*HistoryService, collapse_host: ?EditorPart.TransferHost) !void {
        if (dialog_service.hasDialog()) return;
        const active = part.activeView();
        const active_tab = if (active) |pane| pane.activeTab() else null;
        const except = if (mode == .others) active_tab else null;
        if ((mode == .others or mode == .same_editor) and active_tab == null) return;

        var targets: std.ArrayList(Target) = .empty;
        defer targets.deinit(part.allocator);
        var names: std.ArrayList([]const u8) = .empty;
        defer names.deinit(part.allocator);
        // groupsToClose: reverse grid appearance keeps the top-left group.
        const ordered = try part.orderedViews(part.allocator);
        defer part.allocator.free(ordered);
        var index = ordered.len;
        while (index > 0) {
            index -= 1;
            const pane = ordered[index];
            if (mode == .others and pane != active) continue;
            if (mode == .other_groups and pane == active) continue;
            const editors = try pane.group.model.getEditors(part.allocator, .SEQUENTIAL, mode != .same_editor and mode != .all_groups);
            defer part.allocator.free(editors);
            for (editors) |input| {
                if (input.hasCapability(Capabilities.CannotClose)) continue;
                const tab = pane.tabForInput(input) orelse continue;
                if (tab == except) continue;
                if (mode == .same_editor and !input.matches(.{ .input = active_tab.?.input })) continue;
                const confirm = if (input.close_handler) |handler|
                    handler.show_confirm(handler.context)
                else
                    input.isDirty() and !input.isSaving();
                try targets.append(part.allocator, .{ .pane = pane, .tab = tab, .confirm = confirm });
                if (confirm) try names.append(part.allocator, input.getName());
            }
        }
        if (targets.items.len == 0 and mode != .all_groups) return;

        var state = AbstractCloseAllAction{
            .allocator = part.allocator,
            .part = part,
            .host = host,
            .targets = targets.items,
            .history = history,
            .collapse_host = collapse_host,
        };
        if (names.items.len == 0) {
            try state.doCloseAll();
            return;
        }

        host.prepareDialog();
        // Reveal the first affected editor in each group, not every dirty tab.
        var reveal_pane: ?*GroupView = null;
        for (targets.items) |target| {
            if (!target.confirm or target.pane == reveal_pane) continue;
            try target.pane.activateTab(target.tab);
            reveal_pane = target.pane;
        }
        if (reveal_pane) |pane| part.service.activateGroup(pane.group);
        if (part.activeView()) |pane| if (pane.activeTab()) |tab| try tab.ensureControllers();
        host.restoreFocus();

        const pending = try part.allocator.create(AbstractCloseAllAction);
        errdefer part.allocator.destroy(pending);
        state.targets = try targets.toOwnedSlice(part.allocator);
        errdefer part.allocator.free(state.targets);
        pending.* = state;
        _ = try file_dialogs.showSaveConfirm(part.allocator, dialog_service, names.items, .{
            .context = pending,
            .complete = complete,
            .dispose = dispose,
        });
    }

    fn complete(context: *anyopaque, result: dialogs.ConfirmResult) void {
        const self: *AbstractCloseAllAction = @ptrCast(@alignCast(context));
        self.resolve(result) catch |err| self.host.reportError(err);
    }

    fn dispose(context: *anyopaque) void {
        const self: *AbstractCloseAllAction = @ptrCast(@alignCast(context));
        self.release();
    }

    fn release(self: *AbstractCloseAllAction) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.allocator.free(self.targets);
        self.allocator.destroy(self);
    }

    fn resolve(self: *AbstractCloseAllAction, result: dialogs.ConfirmResult) !void {
        const host = self.host;
        if (result == .CANCEL) {
            host.restoreFocus();
            return;
        }
        if (result == .SAVE) return self.saveNext();
        for (self.targets) |target| {
            if (!target.confirm or !host.isAlive(target.pane, target.tab)) continue;
            const tab = target.tab;
            if (!tab.input.isDirty() and tab.input.close_handler == null) continue;
            tab.input.revert(target.pane.group.id) catch {};
        }
        try self.doCloseAll();
    }

    fn saveNext(self: *AbstractCloseAllAction) !void {
        if (self.advancing_save) return;
        self.advancing_save = true;
        defer self.advancing_save = false;
        while (!self.waiting_save and !self.save_failed and self.next_save < self.targets.len) {
            const target = self.targets[self.next_save];
            self.next_save += 1;
            if (!target.confirm or !self.host.isAlive(target.pane, target.tab)) continue;
            const tab = target.tab;
            if (!tab.input.isDirty() and tab.input.close_handler == null) continue;
            self.waiting_save = true;
            self.refs += 1;
            tab.input.requestSave(target.pane.group.id, .{ .context = self, .complete = saveCompleted }) catch |err| saveCompleted(self, err);
        }
        if (!self.waiting_save and !self.save_failed) try self.doCloseAll();
    }

    fn saveCompleted(context: *anyopaque, result: anyerror!bool) void {
        const self: *AbstractCloseAllAction = @ptrCast(@alignCast(context));
        defer self.release();
        self.waiting_save = false;
        const target = self.targets[self.next_save - 1];
        if (self.host.isAlive(target.pane, target.tab)) {
            const tab = target.tab;
            const saved = result catch |err| blk: {
                tab.editor.setMessage("Unable to save {s}: {s}", .{ tab.input.getName(), @errorName(err) });
                break :blk false;
            };
            if (!saved or tab.input.isDirty()) {
                self.save_failed = true;
                self.revealFailure(target.pane, tab) catch |err| self.host.reportError(err);
                return;
            }
        } else if (result) |_| {} else |_| {
            self.save_failed = true;
            return;
        }
        self.saveNext() catch |err| self.host.reportError(err);
    }

    fn revealFailure(self: *AbstractCloseAllAction, pane: *GroupView, tab: *Tab) !void {
        self.part.service.activateGroup(pane.group);
        try pane.activateTab(tab);
        try tab.ensureControllers();
        self.host.restoreFocus();
    }

    fn doCloseAll(self: *AbstractCloseAllAction) !void {
        if (self.history) |history| history.beginClosedBatch();
        defer if (self.history) |history| history.endClosedBatch();
        for (self.targets) |target| {
            if (!self.host.isAlive(target.pane, target.tab)) continue;
            try self.host.closeTab(target.pane, target.tab);
        }
        if (self.collapse_host) |host| {
            const ordered = try self.part.orderedViews(self.allocator);
            defer self.allocator.free(ordered);
            var index = ordered.len;
            while (index > 0) {
                index -= 1;
                const pane = ordered[index];
                if (pane.group.model.count() != 0 or self.part.count() <= 1) continue;
                // As in mergeGroup, transfer active-group ownership before
                // firing removal events and releasing the pane.
                if (self.part.activeView() == pane) {
                    for (self.part.group_views.items) |candidate| {
                        if (candidate == pane) continue;
                        self.part.service.activateGroup(candidate.group);
                        break;
                    }
                }
                self.part.collapseGroup(pane, host);
            }
        }
        self.host.restoreFocus();
    }
};

/// Action context for the terminal editor groups. The upstream actions use
/// IEditorGroupsService; the native group adapter carries the same part and
/// explicit view ownership hooks while the transfer vtable is being ported.
pub const GroupActions = struct {
    part: *EditorPart,
    transfer: EditorPart.TransferHost,
    configuration: @import("../../../../platform/configuration/common/configuration.zig").IConfigurationService,
    dialog_service: *const dialogs.IDialogService,
    history: *HistoryService,

    pub fn closeContext(self: *const GroupActions) EditorPart.CloseContext {
        return .{ .part = self.part, .transfer = &self.transfer };
    }

    pub const GroupTarget = enum { first, last, previous, next, left, right, up, down };

    pub fn preferredSideBySideDirection(self: *GroupActions) groups.GroupDirection {
        return groups.preferredSideBySideGroupDirection(self.configuration);
    }

    fn focusPane(pane: *GroupView) !void {
        if (pane.activeTab()) |tab| try tab.ensureControllers();
        pane.focus();
    }

    fn splitPreferred(self: *GroupActions) !void {
        try self.splitActiveInDirection(self.preferredSideBySideDirection());
    }

    fn splitOrthogonal(self: *GroupActions) !void {
        try self.splitActiveInDirection(if (self.preferredSideBySideDirection() == .RIGHT) .DOWN else .RIGHT);
    }

    pub fn action(self: *GroupActions, id: []const u8, title: []const u8, comptime run: anytype, comptime args: anytype) actions.Action2 {
        return self.actionWithOptions(id, title, run, args, true);
    }

    fn hiddenAction(self: *GroupActions, id: []const u8, title: []const u8, comptime run: anytype, comptime args: anytype) actions.Action2 {
        return self.actionWithOptions(id, title, run, args, false);
    }

    fn actionWithOptions(self: *GroupActions, id: []const u8, title: []const u8, comptime run: anytype, comptime args: anytype, f1: bool) actions.Action2 {
        return .{
            .command = .{ .id = id, .title = title, .category = "View" },
            .f1 = f1,
            .context = self,
            .run_fn = struct {
                fn invoke(context: *anyopaque, accessor: ServicesAccessor) !void {
                    const service: *GroupActions = @ptrCast(@alignCast(context));
                    const result: anyerror!void = @call(.auto, run, .{service} ++ args);
                    result catch |err| switch (err) {
                        error.SplitUnsupported => {
                            const statusbar = try accessor.get(@import("../../../services/statusbar/browser/statusbar.zig").statusbar_service_id);
                            statusbar.showHint("Split Editor is unavailable for this editor type");
                        },
                        else => return err,
                    };
                }
            }.invoke,
        };
    }

    /// Port of `workbench.action.newGroupLeft/Right/Above/Below`: add an empty
    /// group and activate it.
    pub fn newEmptyGroup(self: *GroupActions, direction: groups.GroupDirection) !*GroupView {
        const source = self.part.activeView() orelse return error.NoActivePane;
        const view = try self.part.addGroup(source, direction);
        try focusPane(view);
        return view;
    }

    fn preferredOppositeDirection(self: *GroupActions) groups.GroupDirection {
        return if (self.preferredSideBySideDirection() == .RIGHT) .LEFT else .UP;
    }

    /// Resolves the target group for move/copy-editor commands. Directional
    /// commands create the missing group, matching `moveCopyEditorsToGroup`.
    pub fn resolveGroupTarget(
        self: *GroupActions,
        source: *GroupView,
        target: GroupTarget,
        create: bool,
    ) !?*GroupView {
        switch (target) {
            .left, .right, .up, .down => {
                const direction: groups.GroupDirection = switch (target) {
                    .left => .LEFT,
                    .right => .RIGHT,
                    .up => .UP,
                    else => .DOWN,
                };
                if (try self.part.findGroup(.{ .direction = direction }, source, false)) |pane| return pane;
                if (!create) return null;
                return try self.newEmptyGroup(direction);
            },
            .first, .last, .previous, .next => {
                const location: groups.GroupLocation = switch (target) {
                    .first => .first,
                    .last => .last,
                    .previous => .previous,
                    .next => .next,
                    else => unreachable,
                };
                if (try self.part.findGroup(.{ .location = location }, source, false)) |view| return view;
                if (!create) return null;
                return try self.newEmptyGroup(if (location == .next) self.preferredSideBySideDirection() else self.preferredOppositeDirection());
            },
        }
    }

    /// Removes the active empty group. This is the empty-group path of
    /// `workbench.action.closeGroup` and the fallback `closeActiveEditor`
    /// uses when its group has no tabs.
    pub fn closeEmptyActiveGroup(self: *GroupActions) !void {
        self.part.cancelSashDrag();
        const source = self.part.activeView() orelse return;
        if (source.tabs.items.len != 0 or self.part.count() <= 1) return;
        const ordered_groups = try self.part.service.getGroups(self.part.allocator, .MOST_RECENTLY_ACTIVE);
        defer self.part.allocator.free(ordered_groups);
        var destination: ?*GroupView = null;
        for (ordered_groups) |group| {
            if (group == source.group) continue;
            if (self.part.viewForGroup(group)) |pane| {
                destination = pane;
                break;
            }
        }
        const target = destination orelse return;
        try self.part.mergeGroup(source, target, self.transfer);
    }

    /// Port of upstream `workbench.action.closeEditorsAndGroup`: close every
    /// editor in the active group with the normal confirmation flow. Closing
    /// the last tab empties the group; the editor part removes it when another
    /// non-empty group remains.
    pub fn closeEditorsAndGroup(self: *GroupActions) !void {
        try self.closeEditorsAndGroupWithOptions(.{});
    }

    /// `closeEditorsAndGroup` with a completion delivered when the operation
    /// settles, including cancellation or dialog disposal.
    pub fn closeEditorsAndGroupWithOptions(self: *GroupActions, options: GroupView.CloseEditorsOptions) !void {
        const pane = self.part.activeView() orelse return;
        if (pane.tabs.items.len == 0) return self.closeEmptyActiveGroup();
        try pane.closeEditorsWithOptions(pane.tabs.items, self.dialog_service.*, self.closeContext(), options);
    }

    /// `workbench.action.closeGroup`: remove an empty group, otherwise close
    /// its editors through the closeEditorsAndGroup path.
    pub fn closeGroup(self: *GroupActions) !void {
        const pane = self.part.activeView() orelse return;
        if (pane.tabs.items.len == 0) return self.closeEmptyActiveGroup();
        try self.closeEditorsAndGroup();
    }

    /// Port of `workbench.action.joinTwoGroups`: merge the active group into
    /// the nearest neighbour, searching right, down, left then up.
    pub fn joinTwoGroups(self: *GroupActions) !void {
        const source = self.part.activeView() orelse return;
        const directions = [_]groups.GroupDirection{ .RIGHT, .DOWN, .LEFT, .UP };
        for (directions) |direction| {
            if (try self.part.findGroup(.{ .direction = direction }, source, false)) |target| {
                try self.part.mergeGroup(source, target, self.transfer);
                return;
            }
        }
    }

    /// Port of `workbench.action.duplicateActiveEditorGroupLeft/Right/Up/Down`:
    /// create a group beside the active one and copy every editor into it.
    pub fn duplicateActiveGroup(self: *GroupActions, direction: groups.GroupDirection) !void {
        const source = self.part.activeView() orelse return;
        _ = try self.part.copyGroup(source, direction, self.transfer);
    }

    /// Port of `moveActiveEditor`/`copyActiveEditor` with `by: 'group'`, used
    /// by the moveEditorTo*Group and splitEditorTo*Group commands.
    pub fn moveOrSplitActiveEditor(self: *GroupActions, target: GroupTarget, copy: bool) !void {
        const source = self.part.activeView() orelse return;
        const tab = source.activeTab() orelse return;
        const destination = try self.resolveGroupTarget(source, target, true) orelse return;
        if (destination == source) return;
        if (copy) {
            _ = try destination.copyEditor(tab, .{ .pinned = true, .active = true }, self.transfer.copy);
        } else {
            _ = try source.moveEditor(destination, tab, .{ .pinned = true, .active = true }, self.transfer.copy.lifecycle);
            if (source.tabs.items.len == 0) self.part.collapseGroup(source, self.transfer);
        }
        try focusPane(destination);
    }

    /// Port of `workbench.action.joinAllGroups`: move every tab into the
    /// active group, then drop the empty groups.
    pub fn joinAllGroups(self: *GroupActions) !void {
        const target = self.part.activeView() orelse return;
        try self.part.mergeAllGroups(target, self.transfer);
    }

    /// Port of upstream `splitEditor(editorGroupsService, direction, context)`:
    /// create a group beside the active one and copy the active editor into it.
    /// The original tab stays open; both panes share the document/model and
    /// keep independent view state.
    pub fn splitActiveInDirection(self: *GroupActions, direction: groups.GroupDirection) !void {
        const source = self.part.activeView() orelse return;
        // editorCommands.ts splitEditor always adds and focuses the group.
        // A singleton (including a dynamic Markdown panel) stays in its group.
        if (source.activeTab()) |tab| {
            if (tab.input.hasCapability(Capabilities.Singleton)) {
                _ = try self.newEmptyGroup(direction);
                return;
            }
        }
        try self.part.splitEditor(source, direction, self.transfer);
    }

    /// AbstractNavigateEditorAction: resolve an editor within the active
    /// group first, then traverse adjacent nonempty groups in grid order.
    pub fn navigateEditor(self: *GroupActions, previous: bool) !void {
        const service = self.part.interface();
        const active = service.activeGroup() orelse return;
        const index = active.activeEditorIndex();
        if (previous) {
            if (index) |i| if (i > 0) return self.openEditorAt(active, i - 1, true);
        } else {
            const next = if (index) |i| i + 1 else 0;
            if (next < active.count()) return self.openEditorAt(active, next, true);
        }
        var current = active;
        while (true) {
            current = (try service.findGroup(.{ .location = if (previous) .previous else .next }, current, true)) orelse return;
            if (current.count() != 0) return self.openEditorAt(current, if (previous) current.count() - 1 else 0, true);
            if (current.id == active.id) return;
        }
    }

    /// Terminal :tabnext/:tabprevious remain within the current group.
    pub fn switchTab(self: *GroupActions, delta: isize) !void {
        const group = self.part.interface().activeGroup() orelse return;
        if (group.count() == 0) return;
        const current: isize = @intCast(group.activeEditorIndex() orelse 0);
        const count: isize = @intCast(group.count());
        try self.openEditorAt(group, @intCast(@mod(current + delta, count)), true);
    }

    fn openEditorAt(self: *GroupActions, group: groups.IEditorGroup, index: usize, record_history: bool) !void {
        const input = group.getEditorByIndex(index) orelse return;
        try group.openEditor(input);
        if (record_history) if (self.part.activeView()) |pane| {
            if (pane.activeTab()) |tab| if (tab.terminal_control == null) try self.history.add(tab.editor.path);
        };
    }

    pub fn activateIndex(self: *GroupActions, index: usize) !void {
        const group = self.part.interface().activeGroup() orelse return;
        try self.openEditorAt(group, index, true);
    }

    pub fn lastEditorInGroup(self: *GroupActions) !void {
        const group = self.part.interface().activeGroup() orelse return;
        if (group.count() != 0) try self.openEditorAt(group, group.count() - 1, false);
    }

    pub fn previousEditor(self: *GroupActions) !void {
        try self.navigateEditor(true);
    }

    pub fn closeEditor(self: *GroupActions, pane: *GroupView, tab: *Tab) !void {
        if (self.dialog_service.hasDialog() or tab.input.hasCapability(Capabilities.CannotClose)) return;
        try pane.handleCloseConfirmation(tab, self.dialog_service.*, self.closeContext());
    }

    pub fn closeModalEditor(self: *GroupActions) !void {
        const view = self.part.modal.view orelse return;
        if (view.tabs.items.len == 0) return self.part.collapseGroup(view, self.transfer);
        try view.closeEditors(view.tabs.items, self.dialog_service.*, self.closeContext());
    }

    pub fn toggleModalEditorMaximized(self: *GroupActions) !void {
        if (self.part.modal.view != null) self.part.modal.toggleMaximized();
    }

    pub fn moveModalEditorToMain(self: *GroupActions) !void {
        const view = self.part.modal.view orelse return;
        const main = self.part.viewForGroup(self.part.service.mainGroup()) orelse return;
        try self.part.mergeGroup(view, main, self.transfer);
    }

    pub fn closeActiveEditor(self: *GroupActions) !void {
        self.closeContext().prepareDialog();
        const pane = self.part.activeView() orelse return;
        if (pane.tabs.items.len == 0) return self.closeEmptyActiveGroup();
        const tab = pane.activeTab() orelse return;
        try self.closeEditor(pane, tab);
    }

    /// Minecode's modal extensions can explicitly discard the active editor
    /// or group. Skip confirmation, preserving normal removal and focus.
    pub fn forceCloseActive(self: *GroupActions) !void {
        try self.forceClose(false);
    }

    pub fn forceCloseActiveGroup(self: *GroupActions) !void {
        try self.forceClose(true);
    }

    fn forceClose(self: *GroupActions, all_in_group: bool) !void {
        self.part.cancelSashDrag();
        self.transfer.drop_target.clearTabDrag(false);
        const pane = self.part.activeView() orelse return;
        const count = if (all_in_group) pane.tabs.items.len else 1;
        for (0..count) |_| {
            // Closing the last tab can remove the group and focus its neighbor.
            if (self.part.activeView() != pane) break;
            const tab = pane.activeTab() orelse break;
            try self.closeContext().closeTab(pane, tab);
        }
    }

    pub fn revertAndCloseActiveEditor(self: *GroupActions) !void {
        const pane = self.part.activeView() orelse return;
        const tab = pane.activeTab() orelse return;
        if (self.dialog_service.hasDialog() or tab.input.hasCapability(Capabilities.CannotClose)) return;
        self.closeContext().prepareDialog();
        // Normal revert first, soft-revert/close fallback when the disk
        // resource cannot be reloaded, matching RevertAndCloseEditorAction.
        tab.input.revert(pane.group.id) catch {
            try self.closeContext().closeTab(pane, tab);
            return;
        };
        try self.closeEditor(pane, tab);
    }

    fn reopenLastClosedEditor(_: *anyopaque, accessor: ServicesAccessor) !void {
        const history = try accessor.get(history_service_id);
        _ = history.reopenLastClosedEditor();
    }

    pub fn closeAndReopenActions(self: *GroupActions) [3]actions.Action2 {
        return .{
            self.action("workbench.action.closeActiveEditor", "Close Editor", closeActiveEditor, .{}),
            self.hiddenAction("workbench.action.closeEditorsAndGroup", "Close Editors and Group", closeEditorsAndGroup, .{}),
            .{
                .command = .{ .id = "workbench.action.reopenClosedEditor", .title = "Reopen Closed Editor", .category = "View" },
                .f1 = true,
                .context = @constCast(&{}),
                .run_fn = reopenLastClosedEditor,
                .keybindings = &.{.{
                    .id = "workbench.action.reopenClosedEditor",
                    .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib),
                    .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyT) },
                }},
            },
        };
    }

    const nav_keys = @import("../../../../platform/contextkey/common/contextkey.zig");
    const GoFilter = @import("../../../services/history/common/history.zig").GoFilter;
    const navigate_back = nav_keys.Expr{ .Defined = "canNavigateBack" };
    const navigate_forward = nav_keys.Expr{ .Defined = "canNavigateForward" };

    fn historyAction(comptime id: []const u8, comptime title: []const u8, comptime direction: HistoryService.NavigationDirection, comptime filter: GoFilter) actions.Action2 {
        const binding: ?bindings.IKeybindings = comptime if (filter == .NONE and direction == .back) .{
            .win = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.LeftArrow), .secondary = &.{@backingInt(key_codes.KeyCode.BrowserBack)} },
            .mac = .{ .primary = key_codes.KeyMod.WinCtrl | @backingInt(key_codes.KeyCode.Minus), .secondary = &.{@backingInt(key_codes.KeyCode.BrowserBack)} },
            .linux = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Minus), .secondary = &.{@backingInt(key_codes.KeyCode.BrowserBack)} },
        } else if (filter == .NONE and direction == .forward) .{
            .win = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.RightArrow), .secondary = &.{@backingInt(key_codes.KeyCode.BrowserForward)} },
            .mac = .{ .primary = key_codes.KeyMod.WinCtrl | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Minus), .secondary = &.{@backingInt(key_codes.KeyCode.BrowserForward)} },
            .linux = .{ .primary = key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.Minus), .secondary = &.{@backingInt(key_codes.KeyCode.BrowserForward)} },
        } else if (filter == .EDITS and direction == .last) .{ .primary = chord(.KeyQ) } else null;
        return .{
            .command = .{
                .id = id,
                .title = title,
                .precondition = if (filter == .NONE and direction == .back) &navigate_back else if (filter == .NONE and direction == .forward) &navigate_forward else null,
            },
            .f1 = true,
            .menus = comptime if (filter == .NONE and (direction == .back or direction == .forward)) &.{.{ .id = actions.menu_ids.MenubarGoMenu, .group = "1_history_nav", .order = if (direction == .back) 1 else 2 }} else &.{},
            .keybindings = comptime if (binding) |value| &.{.{ .id = id, .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib), .bindings = value }} else &.{},
            .context = @constCast(&{}),
            .run_fn = struct {
                fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                    const history_service = try accessor.get(history_service_id);
                    _ = switch (direction) {
                        .back => history_service.goBack(filter),
                        .forward => history_service.goForward(filter),
                        .previous => history_service.goPrevious(filter),
                        .last => history_service.goLast(filter),
                    };
                }
            }.run,
        };
    }

    pub fn historyActions() [9]actions.Action2 {
        return .{
            historyAction("workbench.action.navigateBack", "Go Back", .back, .NONE),
            historyAction("workbench.action.navigateForward", "Go Forward", .forward, .NONE),
            historyAction("workbench.action.navigateLast", "Go Previous", .previous, .NONE),
            historyAction("workbench.action.navigateToLastEditLocation", "Go to Last Edit Location", .last, .EDITS),
            historyAction("workbench.action.navigateBackInEditLocations", "Go Back in Edit Locations", .back, .EDITS),
            historyAction("workbench.action.navigateForwardInEditLocations", "Go Forward in Edit Locations", .forward, .EDITS),
            historyAction("workbench.action.navigatePreviousInEditLocations", "Go Previous in Edit Locations", .previous, .EDITS),
            historyAction("workbench.action.navigateBackInNavigationLocations", "Go Back in Navigation Locations", .back, .NAVIGATION),
            historyAction("workbench.action.navigateForwardInNavigationLocations", "Go Forward in Navigation Locations", .forward, .NAVIGATION),
        };
    }

    pub fn navigationActions(self: *GroupActions) [16]actions.Action2 {
        return .{
            self.action("workbench.action.lastEditorInGroup", "Last Editor in Group", lastEditorInGroup, .{}),
            self.action("workbench.action.previousEditor", "Open Previous Editor", previousEditor, .{}),
            self.action("workbench.action.nextEditor", "Open Next Editor", navigateEditor, .{false}),
            self.action("workbench.action.nextEditorInGroup", "Open Next Editor in Group", switchTab, .{1}),
            self.action("workbench.action.previousEditorInGroup", "Open Previous Editor in Group", switchTab, .{-1}),
            self.action("workbench.action.firstEditorInGroup", "Open First Editor in Group", activateIndex, .{0}),
            self.action("workbench.action.openEditorAtIndex1", "Open Editor 1", activateIndex, .{0}),
            self.hiddenAction("workbench.action.openEditorAtIndex2", "Open Editor 2", activateIndex, .{1}),
            self.hiddenAction("workbench.action.openEditorAtIndex3", "Open Editor 3", activateIndex, .{2}),
            self.hiddenAction("workbench.action.openEditorAtIndex4", "Open Editor 4", activateIndex, .{3}),
            self.hiddenAction("workbench.action.openEditorAtIndex5", "Open Editor 5", activateIndex, .{4}),
            self.hiddenAction("workbench.action.openEditorAtIndex6", "Open Editor 6", activateIndex, .{5}),
            self.hiddenAction("workbench.action.openEditorAtIndex7", "Open Editor 7", activateIndex, .{6}),
            self.hiddenAction("workbench.action.openEditorAtIndex8", "Open Editor 8", activateIndex, .{7}),
            self.hiddenAction("workbench.action.openEditorAtIndex9", "Open Editor 9", activateIndex, .{8}),
            self.action("workbench.action.revertAndCloseActiveEditor", "Revert and Close Editor", revertAndCloseActiveEditor, .{}),
        };
    }

    pub fn closeAllEditors(self: *GroupActions) !void {
        try AbstractCloseAllAction.run(self.part, self.dialog_service.*, self.closeContext(), .all, self.history, null);
    }

    pub fn closeAllGroups(self: *GroupActions) !void {
        try AbstractCloseAllAction.run(self.part, self.dialog_service.*, self.closeContext(), .all_groups, self.history, self.transfer);
    }

    pub fn closeOtherEditors(self: *GroupActions) !void {
        try AbstractCloseAllAction.run(self.part, self.dialog_service.*, self.closeContext(), .others, self.history, null);
    }

    pub const TabOperation = enum { close_others, close_left, close_right, close_saved, close_all, keep, pin, unpin };

    pub fn runTabOperation(self: *GroupActions, pane: *GroupView, tabs: []const *Tab, operation: TabOperation) !void {
        if (tabs.len == 0 or pane.indexOfTab(tabs[0]) == null) return;
        const model = &pane.group.model;
        const allocator = self.part.allocator;
        switch (operation) {
            .keep, .pin, .unpin => {
                for (tabs) |tab| {
                    if (pane.indexOfTab(tab) == null) continue;
                    _ = switch (operation) {
                        .keep => try model.pin(tab.input),
                        .pin => try model.stick(tab.input),
                        .unpin => try model.unstick(tab.input),
                        else => unreachable,
                    };
                }
                return;
            },
            else => {},
        }
        if (operation == .close_others) for (tabs) |selected| {
            if (pane.indexOfTab(selected) != null) _ = try model.pin(selected.input);
        };
        if (operation == .close_right or operation == .close_left) if (pane.activeTab()) |tab| {
            _ = try model.pin(tab.input);
        };
        const directional = operation == .close_left or operation == .close_right;
        const inputs = try model.getEditors(allocator, if (directional or operation == .close_others) .SEQUENTIAL else .MOST_RECENTLY_ACTIVE, true);
        defer allocator.free(inputs);
        const index = model.indexOfExact(tabs[0].input) orelse return;
        const sticky_count = model.stickyCount();
        var candidates: std.ArrayList(*Tab) = .empty;
        defer candidates.deinit(allocator);
        for (inputs, 0..) |input, i| {
            if (operation == .close_right and i + sticky_count <= index) continue;
            if (operation == .close_left and i + sticky_count >= index) continue;
            if (operation == .close_saved and input.isDirty() and !input.isSaving()) continue;
            if (input.hasCapability(Capabilities.CannotClose)) continue;
            const tab = pane.tabForInput(input) orelse continue;
            if (operation == .close_others and std.mem.indexOfScalar(*Tab, tabs, tab) != null) continue;
            try candidates.append(allocator, tab);
        }
        try pane.closeEditors(candidates.items, self.dialog_service.*, self.closeContext());
    }

    fn runActiveTabOperation(self: *GroupActions, operation: TabOperation) !void {
        const pane = self.part.activeView() orelse return;
        const tab = pane.activeTab() orelse return;
        try self.runTabOperation(pane, &.{tab}, operation);
    }

    fn closeInOtherGroups(self: *GroupActions) !void {
        try AbstractCloseAllAction.run(self.part, self.dialog_service.*, self.closeContext(), .other_groups, self.history, null);
    }

    fn closeInAllGroups(self: *GroupActions) !void {
        try AbstractCloseAllAction.run(self.part, self.dialog_service.*, self.closeContext(), .same_editor, self.history, null);
    }

    fn moveTab(self: *GroupActions, to: enum { left, right, first, last }) !void {
        const pane = self.part.activeView() orelse return;
        const tab = pane.activeTab() orelse return;
        const model = &pane.group.model;
        const old = model.indexOfExact(tab.input) orelse return;
        const target = switch (to) {
            .left => old -| 1,
            .right => @min(old + 1, model.count() - 1),
            .first => 0,
            .last => model.count() - 1,
        };
        _ = try model.moveEditor(tab.input, @intCast(target));
    }

    fn lockGroup(self: *GroupActions, locked: ?bool) !void {
        const pane = self.part.activeView() orelse return;
        try pane.group.model.lock(locked orelse !pane.group.model.isLocked());
    }

    fn toggleMaximizeGroup(self: *GroupActions) !void {
        const pane = self.part.activeView() orelse return;
        self.part.toggleExpandGroup(pane);
    }

    pub fn tabActions(self: *GroupActions) [16]actions.Action2 {
        return .{
            self.action("workbench.action.pinEditor", "Pin Editor", runActiveTabOperation, .{TabOperation.pin}),
            self.action("workbench.action.unpinEditor", "Unpin Editor", runActiveTabOperation, .{TabOperation.unpin}),
            self.action("workbench.action.keepEditor", "Keep Editor", runActiveTabOperation, .{TabOperation.keep}),
            self.action("workbench.action.closeEditorsToTheRight", "Close Editors to the Right in Group", runActiveTabOperation, .{TabOperation.close_right}),
            self.action("workbench.action.closeEditorsToTheLeft", "Close Editors to the Left in Group", runActiveTabOperation, .{TabOperation.close_left}),
            self.action("workbench.action.closeUnmodifiedEditors", "Close Saved Editors in Group", runActiveTabOperation, .{TabOperation.close_saved}),
            self.action("workbench.action.closeEditorsInGroup", "Close All Editors in Group", runActiveTabOperation, .{TabOperation.close_all}),
            self.action("workbench.action.closeEditorsInOtherGroups", "Close Editors in Other Groups", closeInOtherGroups, .{}),
            self.action("workbench.action.closeEditorInAllGroups", "Close Editor in All Groups", closeInAllGroups, .{}),
            self.action("workbench.action.moveEditorLeftInGroup", "Move Editor Left", moveTab, .{.left}),
            self.action("workbench.action.moveEditorRightInGroup", "Move Editor Right", moveTab, .{.right}),
            self.action("workbench.action.moveEditorToStart", "Move Editor to Start", moveTab, .{.first}),
            self.action("workbench.action.moveEditorToEnd", "Move Editor to End", moveTab, .{.last}),
            self.action("workbench.action.toggleMaximizeEditorGroup", "Toggle Maximize Editor Group", toggleMaximizeGroup, .{}),
            self.action("workbench.action.toggleEditorGroupLock", "Toggle Editor Group Lock", lockGroup, .{@as(?bool, null)}),
            self.action("workbench.action.lockEditorGroup", "Lock Editor Group", lockGroup, .{@as(?bool, true)}),
        };
    }

    pub fn unlockGroupAction(self: *GroupActions) actions.Action2 {
        return self.action("workbench.action.unlockEditorGroup", "Unlock Editor Group", lockGroup, .{@as(?bool, false)});
    }

    const close_all_groups_keybindings = [_]bindings.IKeybindingRule{.{
        .id = "workbench.action.closeAllGroups",
        .weight = @backingInt(bindings.KeybindingWeight.WorkbenchContrib),
        .bindings = .{ .primary = key_codes.KeyChord(key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyK), key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.KeyW)) },
    }};

    pub fn closeEditorsActions(self: *GroupActions) [3]actions.Action2 {
        var close_all_groups = self.action("workbench.action.closeAllGroups", "Close All Editor Groups", closeAllGroups, .{});
        close_all_groups.keybindings = &close_all_groups_keybindings;
        return .{
            self.action("workbench.action.closeAllEditors", "Close All Editors", closeAllEditors, .{}),
            close_all_groups,
            self.action("workbench.action.closeOtherEditors", "Close Other Editors", closeOtherEditors, .{}),
        };
    }

    pub fn splitActions(self: *GroupActions) [6]actions.Action2 {
        return .{
            self.action("workbench.action.splitEditor", "Split Editor", splitPreferred, .{}),
            self.action("workbench.action.splitEditorOrthogonal", "Split Editor Orthogonal", splitOrthogonal, .{}),
            self.action("workbench.action.splitEditorLeft", "Split Editor Left", splitActiveInDirection, .{.LEFT}),
            self.action("workbench.action.splitEditorRight", "Split Editor Right", splitActiveInDirection, .{.RIGHT}),
            self.action("workbench.action.splitEditorUp", "Split Editor Up", splitActiveInDirection, .{.UP}),
            self.action("workbench.action.splitEditorDown", "Split Editor Down", splitActiveInDirection, .{.DOWN}),
        };
    }

    pub fn joinActions(self: *GroupActions) [2]actions.Action2 {
        return .{
            self.action("workbench.action.closeGroup", "Close Editor Group", closeGroup, .{}),
            self.action("workbench.action.joinTwoGroups", "Join Editor Group with Next Group", joinTwoGroups, .{}),
        };
    }

    pub fn transferActions(self: *GroupActions) [20]actions.Action2 {
        return .{
            self.action("workbench.action.duplicateActiveEditorGroupLeft", "Duplicate Editor Group Left", duplicateActiveGroup, .{.LEFT}),
            self.action("workbench.action.duplicateActiveEditorGroupRight", "Duplicate Editor Group Right", duplicateActiveGroup, .{.RIGHT}),
            self.action("workbench.action.duplicateActiveEditorGroupUp", "Duplicate Editor Group Up", duplicateActiveGroup, .{.UP}),
            self.action("workbench.action.duplicateActiveEditorGroupDown", "Duplicate Editor Group Down", duplicateActiveGroup, .{.DOWN}),
            self.action("workbench.action.moveEditorToPreviousGroup", "Move Editor into Previous Group", moveOrSplitActiveEditor, .{ .previous, false }),
            self.action("workbench.action.moveEditorToNextGroup", "Move Editor into Next Group", moveOrSplitActiveEditor, .{ .next, false }),
            self.action("workbench.action.moveEditorToAboveGroup", "Move Editor into Group Above", moveOrSplitActiveEditor, .{ .up, false }),
            self.action("workbench.action.moveEditorToBelowGroup", "Move Editor into Group Below", moveOrSplitActiveEditor, .{ .down, false }),
            self.action("workbench.action.moveEditorToLeftGroup", "Move Editor into Left Group", moveOrSplitActiveEditor, .{ .left, false }),
            self.action("workbench.action.moveEditorToRightGroup", "Move Editor into Right Group", moveOrSplitActiveEditor, .{ .right, false }),
            self.action("workbench.action.moveEditorToFirstGroup", "Move Editor into First Group", moveOrSplitActiveEditor, .{ .first, false }),
            self.action("workbench.action.moveEditorToLastGroup", "Move Editor into Last Group", moveOrSplitActiveEditor, .{ .last, false }),
            self.action("workbench.action.splitEditorToPreviousGroup", "Split Editor into Previous Group", moveOrSplitActiveEditor, .{ .previous, true }),
            self.action("workbench.action.splitEditorToNextGroup", "Split Editor into Next Group", moveOrSplitActiveEditor, .{ .next, true }),
            self.action("workbench.action.splitEditorToAboveGroup", "Split Editor into Group Above", moveOrSplitActiveEditor, .{ .up, true }),
            self.action("workbench.action.splitEditorToBelowGroup", "Split Editor into Group Below", moveOrSplitActiveEditor, .{ .down, true }),
            self.action("workbench.action.splitEditorToLeftGroup", "Split Editor into Left Group", moveOrSplitActiveEditor, .{ .left, true }),
            self.action("workbench.action.splitEditorToRightGroup", "Split Editor into Right Group", moveOrSplitActiveEditor, .{ .right, true }),
            self.action("workbench.action.splitEditorToFirstGroup", "Split Editor into First Group", moveOrSplitActiveEditor, .{ .first, true }),
            self.action("workbench.action.splitEditorToLastGroup", "Split Editor into Last Group", moveOrSplitActiveEditor, .{ .last, true }),
        };
    }

    pub fn joinAllAction(self: *GroupActions) actions.Action2 {
        return self.action("workbench.action.joinAllGroups", "Join All Editor Groups", joinAllGroups, .{});
    }
};

/// Terminal alias retained for the original palette inventory. The actual
/// group maximization is the EditorGroupsService arrangement operation.
pub const maximize_editor_action: actions.Action2 = .{
    .command = .{ .id = "workbench.action.maximizeEditor", .title = "Maximize Editor Group", .category = "View" },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = maximizeEditorGroup,
};

fn maximizeEditorGroup(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(groups.editor_groups_service_id);
    service.arrangeGroups(.MAXIMIZE);
}

pub fn clearRecentFilesAction(allocator: *std.mem.Allocator) actions.Action2 {
    var action = actions.paletteAction("File", "workbench.action.clearRecentFiles", "Clear Recently Opened...", clearRecentFiles, null, null);
    action.context = allocator;
    return action;
}

fn clearRecentFiles(context: *anyopaque, accessor: ServicesAccessor) !void {
    const workspaces = @import("../../../../platform/workspaces/common/workspaces.zig");
    const Callback = struct {
        allocator: std.mem.Allocator,
        global: workspaces.IWorkspacesService,
        history: @import("../../../services/history/common/history.zig").IHistoryService,

        fn complete(ctx: *anyopaque, result: dialogs.IConfirmationResult) void {
            if (!result.confirmed) return;
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.global.clearRecentlyOpened();
            self.history.clearRecentlyOpened();
        }

        fn dispose(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.allocator.destroy(self);
        }
    };
    const dialog_service = try accessor.get(dialogs.dialog_service_id);
    const allocator: *std.mem.Allocator = @ptrCast(@alignCast(context));
    const state = try allocator.create(Callback);
    errdefer allocator.destroy(state);
    state.* = .{
        .allocator = allocator.*,
        .global = (try accessor.get(workspaces.workspaces_service_id)).*,
        .history = (try accessor.get(history_service_id)).*,
    };
    _ = try dialog_service.confirm(.{
        .message = "Do you want to clear all recently opened files and workspaces?",
        .detail = "This action is irreversible!",
        .primary_button = "Clear",
    }, .{ .context = state, .complete = Callback.complete, .dispose = Callback.dispose });
}
