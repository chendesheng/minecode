// Port of the terminal-supported list commands in
// src/vs/workbench/browser/actions/listCommands.ts. The existing palette
// metadata is retained while the actual target follows IListService.
const actions = @import("../../../platform/actions/common/actions.zig");
const ServicesAccessor = @import("../../../platform/instantiation/common/instantiation.zig").ServicesAccessor;
const lists = @import("../../../platform/list/browser/listService.zig");
const contextkey = @import("../../../platform/contextkey/common/contextkey.zig");
const key_codes = @import("../../../base/common/keyCodes.zig");
const keybindings = @import("../../../platform/keybinding/common/keybindingsRegistry.zig");

const list_focus = contextkey.Expr{ .Defined = "listFocus" };
const no_input_focus = contextkey.Expr{ .Not = "inputFocus" };
const has_selection_or_focus = contextkey.Expr{ .Defined = "listHasSelectionOrFocus" };
const supports_multiselect = contextkey.Expr{ .Defined = "listSupportsMultiselect" };
const clear_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &list_focus, &no_input_focus, &has_selection_or_focus }) };
const select_all_when = contextkey.Expr{ .And = @constCast(&[_]*const contextkey.Expr{ &list_focus, &supports_multiselect }) };
const list_weight = @backingInt(keybindings.KeybindingWeight.WorkbenchContrib);

const focus_any_down_binding: keybindings.IKeybindingRule = .{
    .id = "list.focusAnyDown",
    .weight = list_weight,
    .when = &list_focus,
    .bindings = .{
        .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.DownArrow),
        .mac = .{
            .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.DownArrow),
            .secondary = &.{key_codes.KeyMod.WinCtrl | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyN)},
        },
    },
};
const focus_any_up_binding: keybindings.IKeybindingRule = .{
    .id = "list.focusAnyUp",
    .weight = list_weight,
    .when = &list_focus,
    .bindings = .{
        .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.UpArrow),
        .mac = .{
            .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.UpArrow),
            .secondary = &.{key_codes.KeyMod.WinCtrl | key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.KeyP)},
        },
    },
};
const focus_any_first_binding: keybindings.IKeybindingRule = .{
    .id = "list.focusAnyFirst",
    .weight = list_weight,
    .when = &list_focus,
    .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.Home) },
};
const focus_any_last_binding: keybindings.IKeybindingRule = .{
    .id = "list.focusAnyLast",
    .weight = list_weight,
    .when = &list_focus,
    .bindings = .{ .primary = key_codes.KeyMod.Alt | @backingInt(key_codes.KeyCode.End) },
};
const collapse_all_binding: keybindings.IKeybindingRule = .{
    .id = "list.collapseAll",
    .weight = list_weight,
    .when = &list_focus,
    .bindings = .{
        .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.LeftArrow),
        .mac = .{
            .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.LeftArrow),
            .secondary = &.{key_codes.KeyMod.CtrlCmd | key_codes.KeyMod.Shift | @backingInt(key_codes.KeyCode.UpArrow)},
        },
    },
};
const select_all_binding: keybindings.IKeybindingRule = .{
    .id = "list.selectAll",
    .weight = list_weight,
    .when = &select_all_when,
    .bindings = .{ .primary = key_codes.KeyMod.CtrlCmd | @backingInt(key_codes.KeyCode.KeyA) },
};

fn listAction(comptime id: []const u8, title: []const u8, comptime operation: lists.Navigation) actions.Action2 {
    return .{
        .command = .{ .id = id, .title = title, .category = "List" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = struct {
            fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
                const service = try accessor.get(lists.list_service_id);
                const widget = service.lastFocusedList() orelse return;
                const uses_update_focus = switch (operation) {
                    .focus_previous,
                    .focus_next,
                    .focus_first,
                    .focus_last,
                    .focus_previous_page,
                    .focus_next_page,
                    .collapse,
                    .expand,
                    .focus_parent,
                    => true,
                    .toggle_expand, .select, .select_preserve_focus => false,
                };
                if (uses_update_focus) {
                    try service.navigate(operation);
                } else {
                    try widget.run(widget.context, operation);
                }
            }
        }.run,
    };
}

fn listActionWithMeta(
    comptime id: []const u8,
    title: []const u8,
    comptime operation: lists.Navigation,
    precondition: ?*const contextkey.Expr,
    comptime bindings: []const keybindings.IKeybindingRule,
) actions.Action2 {
    var result = listAction(id, title, operation);
    result.command.precondition = precondition;
    result.keybindings = bindings;
    return result;
}

/// Upstream `list.triggerTypeNavigation` (the deprecated
/// `list.toggleKeyboardNavigation` alias points here). The terminal host owns
/// the visible input; unsupported lists simply have no `type_navigation`.
pub const trigger_type_navigation: actions.Action2 = .{
    .command = .{ .id = "list.triggerTypeNavigation", .title = "Trigger Type Navigation", .category = "List" },
    .context = @constCast(&{}),
    .run_fn = struct {
        fn run(_: *anyopaque, accessor: ServicesAccessor) !void {
            const service = try accessor.get(lists.list_service_id);
            const widget = service.lastFocusedList() orelse return;
            const search = try accessor.get(lists.list_search_service_id);
            try search.start(widget);
        }
    }.run,
};

pub const list_actions = [_]actions.Action2{
    trigger_type_navigation,
    clear_selection,
    listAction("list.focusUp", "Focus Previous Item", .focus_previous),
    listAction("list.focusDown", "Focus Next Item", .focus_next),
    listAction("list.focusFirst", "Focus First Item", .focus_first),
    listAction("list.focusLast", "Focus Last Item", .focus_last),
    listAction("list.focusPageUp", "Focus Previous Page", .focus_previous_page),
    listAction("list.focusPageDown", "Focus Next Page", .focus_next_page),
    listAction("list.collapse", "Collapse", .collapse),
    listAction("list.expand", "Expand", .expand),
    listAction("list.toggleExpand", "Toggle Expand", .toggle_expand),
    listAction("list.select", "Select", .select),
    listActionWithMeta("list.selectAndPreserveFocus", "Select and Preserve Focus", .select_preserve_focus, &list_focus, &.{}),
    select_all,
    listActionWithMeta("list.focusAnyDown", "Focus Next Item (Any)", .focus_next, &list_focus, &.{focus_any_down_binding}),
    listActionWithMeta("list.focusAnyUp", "Focus Previous Item (Any)", .focus_previous, &list_focus, &.{focus_any_up_binding}),
    listActionWithMeta("list.focusAnyFirst", "Focus First Item (Any)", .focus_first, &list_focus, &.{focus_any_first_binding}),
    listActionWithMeta("list.focusAnyLast", "Focus Last Item (Any)", .focus_last, &list_focus, &.{focus_any_last_binding}),
    listActionWithMeta("list.focusParent", "Focus Parent", .focus_parent, &list_focus, &.{}),
    collapse_all,
    .{
        .command = .{ .id = "list.collapseAllToFocus", .title = "Collapse All to Focus", .category = "List", .precondition = &list_focus },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = collapseAllToFocus,
    },
    .{
        .command = .{ .id = "tree.toggleStickyScroll", .title = "Toggle Tree Sticky Scroll", .category = "View" },
        .f1 = true,
        .context = @constCast(&{}),
        .run_fn = toggleStickyScroll,
    },
};

pub const select_all: actions.Action2 = .{
    .command = .{ .id = "list.selectAll", .title = "Select All", .category = "List", .precondition = &select_all_when },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = selectAllList,
    .keybindings = &.{select_all_binding},
};

pub const collapse_all: actions.Action2 = .{
    .command = .{ .id = "list.collapseAll", .title = "Collapse All", .category = "List", .precondition = &list_focus },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = collapseAllList,
    .keybindings = &.{collapse_all_binding},
};

pub const clear_selection: actions.Action2 = .{
    .command = .{
        .id = "list.clear",
        .title = "Clear List Selection",
        .category = "List",
        .precondition = &clear_when,
    },
    .f1 = true,
    .context = @constCast(&{}),
    .run_fn = clearListSelection,
    .keybindings = &.{.{
        .id = "list.clear",
        .weight = @backingInt(keybindings.KeybindingWeight.WorkbenchContrib),
        .bindings = .{ .primary = @backingInt(key_codes.KeyCode.Escape) },
    }},
};

fn clearListSelection(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    service.clearSelection();
}

fn selectAllList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    if (!widget.multiple_selection_support) return;
    if (widget.select_all) |select_all_fn| select_all_fn(widget.context);
}

fn collapseAllList(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    if (widget.collapse_all) |collapse| collapse(widget.context);
}

fn collapseAllToFocus(_: *anyopaque, accessor: ServicesAccessor) !void {
    const service = try accessor.get(lists.list_service_id);
    const widget = service.lastFocusedList() orelse return;
    if (widget.collapse_all_to_focus) |collapse| collapse(widget.context);
}

fn toggleStickyScroll(_: *anyopaque, accessor: ServicesAccessor) !void {
    const configuration = @import("../../../platform/configuration/common/configuration.zig");
    const config = try accessor.get(configuration.configuration_service_id);
    const key = "workbench.tree.enableStickyScroll";
    try config.requestUpdateValue(key, .{ .bool = !config.getBool(key, true) }, .USER);
}
